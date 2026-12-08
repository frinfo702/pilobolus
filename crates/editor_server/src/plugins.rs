//! What WebAssembly plugins see of the server: their `:<plugin>.<command>` commands and the
//! buffer API, by document id. The plugin runtime and the bridge that takes the server lock
//! for each host call live in `ipc`.

use super::{HandleOutcome, WorkspaceServer};
use crate::services::Job;
use anyhow::{Result, bail};
use editor_plugin::{BufferInfo, CommandContext, EditError, TextEdit};
use editor_protocol::{DocumentId, ServerMessage, ViewId};
use rope::{Point, Rope};

/// The byte offset of `line`:`col` in `rope`, if it is inside a line.
pub(super) fn offset_of(rope: &Rope, line: u32, col: u32) -> Option<usize> {
    (line <= rope.max_point().row && col <= rope.line_len(line))
        .then(|| rope.point_to_offset(Point::new(line, col)))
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
        let Some(view) = self.views.get(&view_id) else {
            return HandleOutcome::error(Some(view_id), format!("unknown view {view_id}"));
        };
        let Some(managed) = self.documents.get(&view.document_id) else {
            return HandleOutcome::error(Some(view_id), "the view has no document");
        };
        let rope = managed.doc.rope();
        let cursor = rope.offset_to_point(
            managed
                .doc
                .selections_for(&view.view_ctx)
                .primary()
                .cursor(rope),
        );
        let job = Job::Plugin {
            view: view_id,
            plugin: plugin.to_owned(),
            command: command.to_owned(),
            ctx: CommandContext {
                buffer: managed.id.0,
                args: args.to_owned(),
                cursor_line: cursor.row,
                cursor_col: cursor.column,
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
        let ranges = edits
            .iter()
            .map(|e| {
                let at = |line, col| {
                    offset_of(rope, line, col).ok_or_else(|| {
                        EditError::Invalid(format!(
                            "{}:{} is outside the buffer",
                            line + 1,
                            col + 1
                        ))
                    })
                };
                Ok((
                    at(e.start_line, e.start_col)?..at(e.end_line, e.end_col)?,
                    e.text.clone(),
                ))
            })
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
}
