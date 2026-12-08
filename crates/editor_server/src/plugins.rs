//! What WebAssembly plugins see of the server: their `:<plugin>.<command>` commands, the
//! buffer API by document id, and buffer events. The plugin runtime and the bridge that takes
//! the server lock for each host call live in `ipc`.

use super::{HandleOutcome, WorkspaceServer};
use crate::services::Job;
use anyhow::{Result, bail};
use editor_core::selection::{SelectionRange, SelectionSet};
use editor_plugin::{
    BufferChanged, BufferEvent, BufferFocused, BufferInfo, Change, CommandContext, EditError,
    Position, Range, Selection, TextEdit,
};
use editor_protocol::{DocumentId, ServerMessage, ViewId};
use rope::{Point, Rope};
use rustc_hash::FxHashMap;

/// Changes listed in one `changed` event; more are merged into one that covers them all.
const MAX_CHANGES: usize = 100;

/// The byte offset of `at` in `rope`, if it is inside a line and not inside a character.
pub(super) fn offset_of(rope: &Rope, at: Position) -> Option<usize> {
    let Position { line, col } = at;
    (line <= rope.max_point().row && col <= rope.line_len(line))
        .then(|| rope.point_to_offset(Point::new(line, col)))
        .filter(|&o| rope.is_char_boundary(o))
}

fn position(rope: &Rope, offset: usize) -> Position {
    let p = rope.offset_to_point(offset);
    Position {
        line: p.row,
        col: p.column,
    }
}

fn outside(at: Position) -> EditError {
    EditError::Invalid(format!(
        "{}:{} is outside the buffer or inside a character",
        at.line + 1,
        at.col + 1
    ))
}

/// What plugins were last told about the documents and views, so the next events say only
/// what happened since.
#[derive(Debug, Default)]
pub(crate) struct PluginEvents {
    enabled: bool,
    seen: FxHashMap<DocumentId, clock::Global>,
    saved: Vec<DocumentId>,
    focus: FxHashMap<ViewId, DocumentId>,
}

impl PluginEvents {
    pub fn note_saved(&mut self, doc: DocumentId) {
        if self.enabled {
            self.saved.push(doc);
        }
    }
}

/// The edits from `since` to `snapshot`, as plugins see them.
fn changes_since(snapshot: &text::BufferSnapshot, since: &clock::Global) -> Vec<Change> {
    let pos = |p: Point| Position {
        line: p.row,
        col: p.column,
    };
    let change = |old: std::ops::Range<Point>, new: std::ops::Range<Point>| Change {
        old: Range {
            start: pos(old.start),
            end: pos(old.end),
        },
        new: Range {
            start: pos(new.start),
            end: pos(new.end),
        },
    };
    let edits: Vec<_> = snapshot.edits_since::<Point>(since).collect();
    match (edits.first(), edits.last()) {
        (Some(first), Some(last)) if edits.len() > MAX_CHANGES => {
            vec![change(
                first.old.start..last.old.end,
                first.new.start..last.new.end,
            )]
        }
        _ => edits.into_iter().map(|e| change(e.old, e.new)).collect(),
    }
}

/// Lines as plugins count them: a final line break does not start another line.
fn line_count(rope: &Rope) -> u32 {
    let max = rope.max_point();
    if max.column == 0 {
        max.row
    } else {
        max.row + 1
    }
}

impl WorkspaceServer {
    /// Routes `:<plugin>.<command>` to `plugin`.
    pub fn register_plugin_command(&mut self, plugin: &str, command: &str) -> Result<()> {
        let name = format!("{plugin}.{command}");
        if !self.plugin_commands.insert(name.clone()) {
            bail!(":{name} is registered twice");
        }
        Ok(())
    }

    /// Records why `plugin`'s commands are not available (still loading, failed), or, with
    /// `None`, that they are.
    pub fn set_plugin_unavailable(&mut self, plugin: &str, reason: Option<String>) {
        match reason {
            Some(reason) => self.plugins_unavailable.insert(plugin.to_owned(), reason),
            None => self.plugins_unavailable.remove(plugin),
        };
    }

    /// Queues `:<plugin>.<command>` as a [`Job::Plugin`], or says why it cannot run.
    pub(super) fn queue_plugin_call(
        &mut self,
        view_id: ViewId,
        name: &str,
        args: &str,
    ) -> HandleOutcome {
        let Some((plugin, command)) = name
            .split_once('.')
            .filter(|_| self.plugin_commands.contains(name))
        else {
            let Some(status) = name.split_once('.').and_then(|(p, _)| {
                Some(format!("plugin {p} {}", self.plugins_unavailable.get(p)?))
            }) else {
                return HandleOutcome::error(Some(view_id), format!("unknown command: {name}"));
            };
            if let Some(view) = self.views.get_mut(&view_id) {
                view.status_message = Some(status);
            }
            return self.reply_view_diff(view_id);
        };
        let Some(version) = self
            .views
            .get(&view_id)
            .map(|v| v.document_id)
            .and_then(|doc| self.plugin_version(doc))
        else {
            return HandleOutcome::error(Some(view_id), "the view has no document");
        };
        let view = &self.views[&view_id];
        let managed = &self.documents[&view.document_id];
        let rope = managed.doc.rope();
        let set = managed.doc.selections_for(&view.view_ctx);
        let job = Job::Plugin {
            view: view_id,
            plugin: plugin.to_owned(),
            command: command.to_owned(),
            ctx: CommandContext {
                buffer: managed.id.0,
                view: view_id.0,
                args: args.to_owned(),
                version,
                cursor: position(rope, set.primary().cursor(rope)),
                selections: set
                    .ranges()
                    .iter()
                    .map(|r| Selection {
                        anchor: position(rope, r.anchor),
                        head: position(rope, r.head),
                    })
                    .collect(),
                primary: set.primary_index() as u32,
            },
        };
        let mut outcome = self.reply_view_diff(view_id);
        outcome.jobs.push(job);
        outcome
    }

    /// Shows what a plugin command returned in the status line of the view that ran it.
    pub fn finish_plugin_call(
        &mut self,
        view_id: ViewId,
        plugin: &str,
        result: Result<Option<String>, String>,
    ) -> Vec<(ViewId, ServerMessage)> {
        let Some(view) = self.views.get_mut(&view_id) else {
            return Vec::new();
        };
        view.status_message = match result {
            Ok(text) => text,
            Err(e) => Some(format!("{plugin}: {e}")),
        };
        self.build_view_diff(view_id)
            .map(|d| vec![(view_id, ServerMessage::ViewUpdate(Box::new(d)))])
            .unwrap_or_default()
    }

    /// The version plugins see for `doc_id`: bumped whenever the document changes.
    fn plugin_version(&mut self, doc_id: DocumentId) -> Option<u64> {
        let managed = self.documents.get_mut(&doc_id)?;
        let now = managed.doc.snapshot().version();
        if *now != managed.plugin_version.1 {
            managed.plugin_version = (managed.plugin_version.0 + 1, now.clone());
        }
        Some(managed.plugin_version.0)
    }

    pub fn plugin_buffer_info(&mut self, buffer: u64) -> Result<BufferInfo, String> {
        let doc_id = DocumentId(buffer);
        let version = self.plugin_version(doc_id).ok_or("no such buffer")?;
        let managed = &self.documents[&doc_id];
        Ok(BufferInfo {
            path: managed.path.as_ref().map(|p| p.display().to_string()),
            language: managed.doc.language().map(|l| l.name().to_owned()),
            version,
            line_count: line_count(managed.doc.rope()),
            dirty: managed.doc.is_dirty(),
        })
    }

    /// Lines `start..end` of `buffer`, clamped to it, without their line breaks.
    pub fn plugin_buffer_lines(
        &self,
        buffer: u64,
        start: u32,
        end: u32,
    ) -> Result<Vec<String>, String> {
        let managed = self
            .documents
            .get(&DocumentId(buffer))
            .ok_or("no such buffer")?;
        let rope = managed.doc.rope();
        Ok((start..end.min(line_count(rope)))
            .map(|row| {
                let from = rope.point_to_offset(Point::new(row, 0));
                rope.slice(from..from + rope.line_len(row) as usize)
                    .to_string()
            })
            .collect())
    }

    /// Applies a plugin's `edits` to `buffer` if it is still at `version`, as one outside-actor
    /// transaction (`:ext undo` takes it back, the human's undo skips it). Returns the new
    /// version and the updates for the views showing it.
    pub fn apply_plugin_buffer_edits(
        &mut self,
        buffer: u64,
        version: u64,
        edits: &[TextEdit],
    ) -> Result<(u64, Vec<(ViewId, ServerMessage)>), EditError> {
        let doc_id = DocumentId(buffer);
        let current = self
            .plugin_version(doc_id)
            .ok_or_else(|| EditError::Unavailable("no such buffer".to_owned()))?;
        let managed = self
            .documents
            .get_mut(&doc_id)
            .ok_or_else(|| EditError::Unavailable("no such buffer".to_owned()))?;
        if managed.read_only {
            return Err(EditError::Unavailable("the buffer is read-only".to_owned()));
        }
        if current != version {
            return Err(EditError::Stale(current));
        }
        let rope = managed.doc.rope();
        let at = |p: Position| offset_of(rope, p).ok_or_else(|| outside(p));
        let ranges = edits
            .iter()
            .map(|e| Ok((at(e.range.start)?..at(e.range.end)?, e.text.clone())))
            .collect::<Result<Vec<_>, EditError>>()?;
        let snapshot = managed.doc.snapshot().clone();
        managed
            .doc
            .apply_external_edits(&snapshot, ranges)
            .map_err(|e| EditError::Invalid(format!("{e:#}")))?;
        let version = self.plugin_version(doc_id).unwrap_or(current);
        let updates = self
            .build_diffs_for_document(doc_id)
            .into_iter()
            .map(|d| (d.view_id, ServerMessage::ViewUpdate(Box::new(d))))
            .collect();
        Ok((version, updates))
    }

    /// Replaces the selections of `view` if its buffer is still at `version`, and returns the
    /// view's update.
    pub fn plugin_select(
        &mut self,
        view: u64,
        buffer: u64,
        version: u64,
        selections: &[Selection],
        primary: u32,
    ) -> Result<Vec<(ViewId, ServerMessage)>, EditError> {
        let view_id = ViewId(view);
        let unavailable = |what: &str| EditError::Unavailable(format!("no such {what}"));
        let doc_id = self
            .views
            .get(&view_id)
            .ok_or_else(|| unavailable("view"))?
            .document_id;
        if doc_id.0 != buffer {
            return Err(EditError::Unavailable(
                "the view shows another buffer now".to_owned(),
            ));
        }
        let current = self
            .plugin_version(doc_id)
            .ok_or_else(|| unavailable("buffer"))?;
        if current != version {
            return Err(EditError::Stale(current));
        }
        if primary as usize >= selections.len() {
            return Err(EditError::Invalid(
                "primary must index one of the selections".to_owned(),
            ));
        }
        let managed = &self.documents[&doc_id];
        let rope = managed.doc.rope();
        let at = |p: Position| offset_of(rope, p).ok_or_else(|| outside(p));
        let ranges = selections
            .iter()
            .map(|s| Ok(SelectionRange::new(at(s.anchor)?, at(s.head)?)))
            .collect::<Result<Vec<_>, EditError>>()?;
        let view = self
            .views
            .get_mut(&view_id)
            .ok_or_else(|| unavailable("view"))?;
        managed.doc.set_selections_for(
            &mut view.view_ctx,
            SelectionSet::new(ranges.into_iter().collect(), primary as usize),
        );
        Ok(self
            .build_view_diff(view_id)
            .map(|d| vec![(view_id, ServerMessage::ViewUpdate(Box::new(d)))])
            .unwrap_or_default())
    }

    /// Starts tracking buffer events, for a plugin that asks for them. Returns what happened
    /// since the last call, for the plugins already listening, then what is open and shown
    /// now, for the newcomer.
    pub fn subscribe_plugin_events(&mut self) -> (Vec<BufferEvent>, Vec<BufferEvent>) {
        self.plugin_events.enabled = true;
        let pending = self.take_plugin_events();
        let now = self
            .plugin_events
            .seen
            .keys()
            .map(|id| BufferEvent::Opened(id.0));
        let shown = self.plugin_events.focus.iter().map(|(view, doc)| {
            BufferEvent::Focused(BufferFocused {
                view: view.0,
                buffer: doc.0,
            })
        });
        (pending, now.chain(shown).collect())
    }

    /// Buffer events since the last call: closes, opens, changes, saves, then views showing
    /// another buffer. Read-only buffers are left out. Costs a version comparison per open
    /// document and a lookup per view, and nothing until a plugin asks for events.
    pub fn take_plugin_events(&mut self) -> Vec<BufferEvent> {
        if !self.plugin_events.enabled {
            return Vec::new();
        }
        let mut out = Vec::new();
        let documents = &self.documents;
        let events = &mut self.plugin_events;
        events.seen.retain(|id, _| {
            let open = documents.get(id).is_some_and(|m| !m.read_only);
            if !open {
                out.push(BufferEvent::Closed(id.0));
            }
            open
        });
        let mut changed = Vec::new();
        for (id, managed) in documents.iter().filter(|(_, m)| !m.read_only) {
            let snapshot = managed.doc.snapshot();
            match events.seen.get_mut(id) {
                None => {
                    events.seen.insert(*id, snapshot.version().clone());
                    out.push(BufferEvent::Opened(id.0));
                }
                Some(seen) if seen != snapshot.version() => {
                    changed.push((*id, changes_since(snapshot, seen)));
                    *seen = snapshot.version().clone();
                }
                Some(_) => {}
            }
        }
        for (id, changes) in changed {
            if let Some(version) = self.plugin_version(id) {
                out.push(BufferEvent::Changed(BufferChanged {
                    buffer: id.0,
                    version,
                    changes,
                }));
            }
        }
        let events = &mut self.plugin_events;
        for id in std::mem::take(&mut events.saved) {
            if events.seen.contains_key(&id) {
                out.push(BufferEvent::Saved(id.0));
            }
        }
        events.focus.retain(|view, _| self.views.contains_key(view));
        for (view_id, view) in &self.views {
            let doc = view.document_id;
            if !events.seen.contains_key(&doc) {
                // A read-only buffer: forget the last one, so coming back says so.
                events.focus.remove(view_id);
            } else if events.focus.insert(*view_id, doc) != Some(doc) {
                out.push(BufferEvent::Focused(BufferFocused {
                    view: view_id.0,
                    buffer: doc.0,
                }));
            }
        }
        out
    }
}
