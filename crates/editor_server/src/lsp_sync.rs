//! What language servers see of the server's documents, and the diagnostics they send back.
//!
//! [`WorkspaceServer::take_lsp_sync`] reports each document's opens, changes, saves and closes
//! since its last call as cheap snapshots; the language server threads turn them into
//! `didOpen`/`didChange`/… off the lock. Diagnostics are stored as anchors in the text they
//! were computed for, so they move with later edits (human, outside writes, undo) until the
//! server sends new ones.

use super::{ManagedDocument, WorkspaceServer};
use editor_lsp::{DocSync, FileDiagnostics};
use editor_protocol::{
    DiagnosticItem, DocumentId, MarkKind, MarkSpan, ServerMessage, Severity, ViewId,
};
use rope::Point;
use std::path::PathBuf;
use text::Anchor;

/// A diagnostic anchored in its document.
#[derive(Clone, Debug)]
pub(crate) struct StoredDiagnostic {
    start: Anchor,
    end: Anchor,
    severity: Severity,
}

/// Per-server record of what the language servers were last told.
#[derive(Debug, Default)]
pub(crate) struct LspTracking {
    pub enabled: bool,
    synced: rustc_hash::FxHashMap<DocumentId, (PathBuf, clock::Global)>,
    saved: Vec<DocumentId>,
}

impl LspTracking {
    pub fn note_saved(&mut self, doc: DocumentId) {
        if self.enabled {
            self.saved.push(doc);
        }
    }
}

impl WorkspaceServer {
    /// Starts (or stops) reporting document changes for language servers.
    pub fn set_lsp_tracking(&mut self, on: bool) {
        self.lsp.enabled = on;
        if !on {
            self.lsp.synced.clear();
            self.lsp.saved.clear();
        }
    }

    /// Opens, changes, saves and closes since the last call. Costs a version comparison per
    /// open document, and nothing when tracking is off.
    pub fn take_lsp_sync(&mut self) -> Vec<DocSync> {
        if !self.lsp.enabled {
            return Vec::new();
        }
        let mut out = Vec::new();
        let closed: Vec<DocumentId> = self
            .lsp
            .synced
            .iter()
            .filter(|(id, (path, _))| {
                self.documents
                    .get(id)
                    .is_none_or(|m| m.path.as_deref() != Some(path.as_path()))
            })
            .map(|(id, _)| *id)
            .collect();
        for id in closed {
            self.lsp.synced.remove(&id);
            out.push(DocSync::Close { doc: id.0 });
        }
        for (id, managed) in &self.documents {
            let (Some(path), Some(lang)) = (&managed.path, managed.doc.language()) else {
                continue;
            };
            if managed.read_only {
                continue;
            }
            let snapshot = managed.doc.snapshot();
            match self.lsp.synced.get_mut(id) {
                None => {
                    self.lsp
                        .synced
                        .insert(*id, (path.clone(), snapshot.version().clone()));
                    out.push(DocSync::Open {
                        doc: id.0,
                        path: path.clone(),
                        language: lang.name().to_owned(),
                        snapshot: snapshot.clone(),
                    });
                }
                Some((_, version)) if version != snapshot.version() => {
                    *version = snapshot.version().clone();
                    out.push(DocSync::Change {
                        doc: id.0,
                        snapshot: snapshot.clone(),
                    });
                }
                Some(_) => {}
            }
        }
        for id in std::mem::take(&mut self.lsp.saved) {
            if self.lsp.synced.contains_key(&id) {
                out.push(DocSync::Save { doc: id.0 });
            }
        }
        out
    }

    /// Replaces the diagnostics of the document at `d.path` (if open) and returns the
    /// updates for its views, and the event for subscribers.
    pub fn set_diagnostics(
        &mut self,
        source: &str,
        d: &FileDiagnostics,
    ) -> (Vec<(ViewId, ServerMessage)>, editor_protocol::Event) {
        let event = editor_protocol::Event::Diagnostics {
            path: d.path.to_string_lossy().into_owned(),
            items: d
                .items
                .iter()
                .map(|i| DiagnosticItem {
                    line: i.start.row,
                    col: i.start.column,
                    end_line: i.end.row,
                    end_col: i.end.column,
                    severity: i.severity,
                    message: i.message.clone(),
                    code: i.code.clone(),
                    source: i.source.clone().unwrap_or_else(|| source.to_owned()),
                })
                .collect(),
        };
        let Some(&doc_id) = self.path_index.get(&d.path) else {
            return (Vec::new(), event);
        };
        let Some(managed) = self.documents.get_mut(&doc_id) else {
            return (Vec::new(), event);
        };
        let current = managed.doc.snapshot();
        // Anchor in the text the points describe; a basis from another buffer (the document
        // was reopened) cannot anchor here, so fall back to the current text.
        let basis = d
            .basis
            .as_ref()
            .filter(|b| {
                b.remote_id() == current.remote_id()
                    && !b.version().changed_since(current.version())
            })
            .unwrap_or(current);
        let rope = basis.as_rope();
        let clamp = |p: Point| {
            let max = rope.max_point();
            if p.row > max.row {
                max
            } else {
                Point::new(p.row, p.column.min(rope.line_len(p.row)))
            }
        };
        let mut stored: Vec<StoredDiagnostic> = d
            .items
            .iter()
            .map(|i| StoredDiagnostic {
                start: basis.anchor_after(rope.point_to_offset(clamp(i.start))),
                end: basis.anchor_before(rope.point_to_offset(clamp(i.end))),
                severity: i.severity,
            })
            .collect();
        // Least severe first: the client draws later marks over earlier ones.
        stored.sort_by_key(|d| std::cmp::Reverse(d.severity));
        managed.diagnostics = stored;
        let views: Vec<ViewId> = self
            .views
            .values()
            .filter(|v| v.document_id == doc_id)
            .map(|v| v.id)
            .collect();
        let updates = views
            .into_iter()
            .filter_map(|vid| {
                self.build_view_diff(vid)
                    .ok()
                    .map(|diff| (vid, ServerMessage::ViewUpdate(Box::new(diff))))
            })
            .collect();
        (updates, event)
    }
}

/// Marks and gutter severity for rows `first..first + count` of `managed`.
pub(crate) fn diagnostic_marks(
    managed: &ManagedDocument,
    first: u32,
    count: usize,
) -> Vec<(Vec<MarkSpan>, Option<Severity>)> {
    let mut out = vec![(Vec::new(), None); count];
    if managed.diagnostics.is_empty() || count == 0 {
        return out;
    }
    let snapshot = managed.doc.snapshot();
    let rope = snapshot.as_rope();
    let last = first + count as u32 - 1;
    for d in &managed.diagnostics {
        if !snapshot.can_resolve(&d.start) || !snapshot.can_resolve(&d.end) {
            continue;
        }
        let s: Point = snapshot.summary_for_anchor(&d.start);
        let mut e: Point = snapshot.summary_for_anchor(&d.end);
        if e < s {
            e = s;
        }
        if e.row < first || s.row > last {
            continue;
        }
        let kind = MarkKind::Diagnostic(d.severity);
        for row in s.row.max(first)..=e.row.min(last) {
            let len = rope.line_len(row);
            let start = if row == s.row { s.column } else { 0 };
            let end = if row == e.row { e.column } else { len };
            let (marks, gutter) = &mut out[(row - first) as usize];
            marks.push(MarkSpan {
                start_byte: start.min(len),
                end_byte: end.min(len).max(start.min(len)),
                kind,
            });
            if gutter.is_none_or(|g: Severity| d.severity < g) {
                *gutter = Some(d.severity);
            }
        }
    }
    out
}
