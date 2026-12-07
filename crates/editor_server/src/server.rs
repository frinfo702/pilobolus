//! Headless workspace server managing CRDT documents, views, scroll windows, and diffs.

use crate::diff::compute_line_ops;
use anyhow::{Context, Result, anyhow};
use editor_core::{
    Actor, Command, Dialect, Document, EditCommand, HelixDialect, HistoryCommand, KeyCode,
    KeyEvent, Mode,
};
use editor_protocol::{
    ClientMessage, DocumentId, InputEvent, LinePatchOp, PROTOCOL_VERSION, SemanticSpan,
    ServerMessage, SpanKind, TextPoint, ViewDiff, ViewId, ViewSelection, ViewportSize,
    ViewportState, VisibleLine, byte_col_to_visual_pos, editor_rows, text_area_width,
    visual_row_count,
};
use rope::{Point, Rope};
use rustc_hash::FxHashMap;
use std::ops::Range;
use std::path::{Path, PathBuf};

struct ManagedDocument {
    id: DocumentId,
    path: Option<PathBuf>,
    title: String,
    doc: Document,
}

#[derive(Clone, Debug)]
struct SentViewSnapshot {
    lines: Vec<VisibleLine>,
    title: String,
}

struct ViewSession {
    id: ViewId,
    document_id: DocumentId,
    dialect: HelixDialect,
    size: ViewportSize,
    top_line: u32,
    sub_line_row_offset: u16,
    revision: u64,
    ack_seq: u64,
    sent_state: Option<SentViewSnapshot>,
}

/// Result of processing a single [`ClientMessage`].
#[derive(Debug, Default)]
pub struct HandleOutcome {
    pub direct_replies: Vec<ServerMessage>,
    pub attached_view: Option<ViewId>,
    pub detached_view: Option<ViewId>,
    pub should_shutdown: bool,
}

impl HandleOutcome {
    pub fn none() -> Self {
        Self::default()
    }

    pub fn reply(msg: ServerMessage) -> Self {
        Self {
            direct_replies: vec![msg],
            ..Self::default()
        }
    }

    pub fn replies(direct_replies: Vec<ServerMessage>) -> Self {
        Self {
            direct_replies,
            ..Self::default()
        }
    }

    pub fn error(view_id: Option<ViewId>, message: impl Into<String>) -> Self {
        Self::reply(ServerMessage::Error {
            view_id,
            message: message.into(),
        })
    }
}

/// Headless single-workspace editor server hosting documents and registered views.
pub struct WorkspaceServer {
    next_doc_id: u64,
    next_view_id: u64,
    documents: FxHashMap<DocumentId, ManagedDocument>,
    path_index: FxHashMap<PathBuf, DocumentId>,
    views: FxHashMap<ViewId, ViewSession>,
}

impl Default for WorkspaceServer {
    fn default() -> Self {
        Self::new()
    }
}

impl WorkspaceServer {
    pub fn new() -> Self {
        Self {
            next_doc_id: 1,
            next_view_id: 1,
            documents: FxHashMap::default(),
            path_index: FxHashMap::default(),
            views: FxHashMap::default(),
        }
    }

    /// Opens an in-memory scratch document with `initial_text`.
    pub fn open_scratch_document(&mut self, initial_text: impl Into<String>) -> DocumentId {
        let id = DocumentId(self.next_doc_id);
        self.next_doc_id += 1;
        self.documents.insert(
            id,
            ManagedDocument {
                id,
                path: None,
                title: "[scratch]".to_owned(),
                doc: Document::new(initial_text),
            },
        );
        id
    }

    /// Opens a file from disk (or creates an empty buffer bound to `path` if it does not exist yet).
    pub fn open_file(&mut self, path: &Path) -> Result<DocumentId> {
        let canonical = canonicalize_or_normalize(path);
        if let Some(&existing) = self.path_index.get(&canonical) {
            return Ok(existing);
        }

        let initial_text = match std::fs::read_to_string(&canonical) {
            Ok(s) => s,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => String::new(),
            Err(e) => {
                return Err(e).with_context(|| format!("failed to read {}", canonical.display()));
            }
        };

        let title = canonical
            .file_name()
            .and_then(|n| n.to_str())
            .map_or_else(|| canonical.display().to_string(), str::to_owned);

        let id = DocumentId(self.next_doc_id);
        self.next_doc_id += 1;
        self.documents.insert(
            id,
            ManagedDocument {
                id,
                path: Some(canonical.clone()),
                title,
                doc: Document::new(initial_text),
            },
        );
        self.path_index.insert(canonical, id);
        Ok(id)
    }

    /// Returns the live text of `doc_id` if present.
    pub fn document_text(&self, doc_id: DocumentId) -> Option<String> {
        self.documents.get(&doc_id).map(|m| m.doc.text())
    }

    /// Returns a reference to the underlying [`Document`] if present.
    pub fn document(&self, doc_id: DocumentId) -> Option<&Document> {
        self.documents.get(&doc_id).map(|m| &m.doc)
    }

    /// Saves `doc_id` to its bound file path and updates its CRDT disk branch.
    pub fn save_document(&mut self, doc_id: DocumentId) -> Result<()> {
        let managed = self
            .documents
            .get_mut(&doc_id)
            .ok_or_else(|| anyhow!("unknown document {doc_id}"))?;
        let path = managed
            .path
            .as_ref()
            .ok_or_else(|| anyhow!("scratch buffer {doc_id} has no file path"))?;
        if let Some(parent) = path.parent()
            && !parent.as_os_str().is_empty()
        {
            std::fs::create_dir_all(parent).with_context(|| {
                format!("failed to create parent directory {}", parent.display())
            })?;
        }
        std::fs::write(path, managed.doc.text())
            .with_context(|| format!("failed to write {}", path.display()))?;
        managed.doc.reset_disk_snapshot_to_buffer();
        Ok(())
    }

    /// Merges an external disk rewrite into `doc_id` under `Actor::External` and returns
    /// an incremental [`ViewDiff`] update for its attached view, if any.
    pub fn apply_external_write(
        &mut self,
        doc_id: DocumentId,
        new_disk_text: &str,
    ) -> Option<ViewDiff> {
        let managed = self.documents.get_mut(&doc_id)?;
        managed.doc.apply_external_disk_write(new_disk_text)?;
        self.build_diff_for_document(doc_id)
    }

    /// Undoes the most recent external-actor transaction on `doc_id` and diffs its attached view.
    pub fn undo_external(&mut self, doc_id: DocumentId) -> Option<ViewDiff> {
        let managed = self.documents.get_mut(&doc_id)?;
        if !managed.doc.undo_actor(Actor::External) {
            return None;
        }
        self.build_diff_for_document(doc_id)
    }

    /// Redoes the most recently undone external-actor transaction on `doc_id` and diffs its attached view.
    pub fn redo_external(&mut self, doc_id: DocumentId) -> Option<ViewDiff> {
        let managed = self.documents.get_mut(&doc_id)?;
        if !managed.doc.redo_actor(Actor::External) {
            return None;
        }
        self.build_diff_for_document(doc_id)
    }

    /// Removes an active view session and resets any abandoned modal state / open insert
    /// transaction back to `Mode::Normal` before the next view attaches.
    pub fn detach_view(&mut self, view_id: ViewId) -> bool {
        let Some(mut view) = self.views.remove(&view_id) else {
            return false;
        };
        if let Some(managed) = self.documents.get_mut(&view.document_id) {
            // Bounded exit: a pending prefix in Select mode (e.g. `vg`) can require two Escapes.
            for _ in 0..4 {
                if view.dialect.mode() == Mode::Normal {
                    break;
                }
                let cmds = view.dialect.on_key(KeyEvent::key(KeyCode::Escape));
                managed.doc.execute_all(cmds);
            }
            if managed.doc.mode() != Mode::Normal {
                managed.doc.execute_all([
                    Command::SetMode(Mode::Normal),
                    Command::History(HistoryCommand::CommitTransaction),
                ]);
            }
        }
        true
    }

    /// Returns the number of currently active views across all documents.
    pub fn active_view_count(&self) -> usize {
        self.views.len()
    }

    /// Returns the [`DocumentId`] a view is attached to.
    pub fn view_document(&self, view_id: ViewId) -> Option<DocumentId> {
        self.views.get(&view_id).map(|v| v.document_id)
    }

    /// Computes a full [`ViewDiff`] snapshot for `view_id` without mutating incremental diff state.
    pub fn full_view_diff(&self, view_id: ViewId) -> Result<ViewDiff> {
        let view = self
            .views
            .get(&view_id)
            .ok_or_else(|| anyhow!("unknown view {view_id}"))?;
        let managed = self
            .documents
            .get(&view.document_id)
            .ok_or_else(|| anyhow!("unknown document {}", view.document_id))?;

        let mut top_line = view.top_line;
        let mut sub_line_row_offset = view.sub_line_row_offset;
        let snapshot =
            compute_view_snapshot(managed, view.size, &mut top_line, &mut sub_line_row_offset);

        Ok(ViewDiff {
            view_id: view.id,
            document_id: managed.id,
            revision: view.revision,
            ack_seq: view.ack_seq,
            is_full: true,
            viewport: ViewportState {
                top_line,
                sub_line_row_offset,
                total_lines: snapshot.total_lines,
                size: view.size,
            },
            mode: managed.doc.mode(),
            dirty: managed.doc.is_dirty(),
            has_external_edits: managed.doc.has_unreviewed_external_edits(),
            title: Some(managed.title.clone()),
            line_ops: vec![LinePatchOp::Splice {
                index: 0,
                delete_count: 0,
                insert: snapshot.visible_lines,
            }],
            selections: snapshot.selections,
            prompt: None,
            status_message: None,
        })
    }

    /// Processes a single [`ClientMessage`] and produces direct replies for the sender.
    pub fn handle_client_message(&mut self, msg: ClientMessage) -> HandleOutcome {
        match msg {
            ClientMessage::Hello {
                protocol_version, ..
            } => {
                if protocol_version != PROTOCOL_VERSION {
                    return HandleOutcome::error(
                        None,
                        format!(
                            "protocol version mismatch: client={protocol_version}, server={PROTOCOL_VERSION}"
                        ),
                    );
                }
                HandleOutcome::reply(ServerMessage::Welcome {
                    protocol_version: PROTOCOL_VERSION,
                })
            }
            ClientMessage::AttachView { document, size } => self.handle_attach_view(document, size),
            ClientMessage::Input {
                view_id,
                seq,
                event,
            } => self.handle_input(view_id, seq, event),
            ClientMessage::Resize { view_id, size } => self.handle_resize(view_id, size),
            ClientMessage::RequestFullSync { view_id } => self.handle_full_sync(view_id),
            ClientMessage::Save { view_id } => self.handle_save(view_id),
            ClientMessage::DetachView { view_id } => {
                // Phase 1 supports a single active client per document and removes sessions
                // immediately on detach rather than retaining detached ViewSessions.
                HandleOutcome {
                    detached_view: self.detach_view(view_id).then_some(view_id),
                    ..HandleOutcome::default()
                }
            }
            ClientMessage::Shutdown => HandleOutcome {
                direct_replies: vec![ServerMessage::ShutdownAck],
                should_shutdown: true,
                ..HandleOutcome::default()
            },
        }
    }

    fn handle_attach_view(
        &mut self,
        document: Option<String>,
        size: ViewportSize,
    ) -> HandleOutcome {
        let clamped_size = ViewportSize::new(size.width.max(1), size.height.max(1));

        let doc_id = match document {
            Some(path_str) => match self.open_file(Path::new(&path_str)) {
                Ok(id) => id,
                Err(e) => return HandleOutcome::error(None, e.to_string()),
            },
            None => {
                if let Some(&first_id) = self.documents.keys().min() {
                    first_id
                } else {
                    self.open_scratch_document("")
                }
            }
        };

        // Phase 1 keeps mode/selections on Document, so only one active view may attach per doc.
        if let Some(existing_vid) = self
            .views
            .values()
            .find(|v| v.document_id == doc_id)
            .map(|v| v.id)
        {
            return HandleOutcome::error(
                None,
                format!("document {doc_id} already has an active view ({existing_vid})"),
            );
        }

        let vid = ViewId(self.next_view_id);
        self.next_view_id += 1;

        self.views.insert(
            vid,
            ViewSession {
                id: vid,
                document_id: doc_id,
                dialect: HelixDialect::new(),
                size: clamped_size,
                top_line: 0,
                sub_line_row_offset: 0,
                revision: 0,
                ack_seq: 0,
                sent_state: None,
            },
        );

        let diff = match self.build_view_diff(vid) {
            Ok(d) => d,
            Err(e) => return HandleOutcome::error(Some(vid), e.to_string()),
        };

        HandleOutcome {
            direct_replies: vec![
                ServerMessage::ViewAttached {
                    view_id: vid,
                    document_id: doc_id,
                },
                ServerMessage::ViewUpdate(Box::new(diff)),
            ],
            attached_view: Some(vid),
            ..HandleOutcome::default()
        }
    }

    fn handle_input(&mut self, view_id: ViewId, seq: u64, event: InputEvent) -> HandleOutcome {
        let Some(doc_id) = self.views.get(&view_id).map(|v| v.document_id) else {
            return HandleOutcome::error(Some(view_id), format!("unknown view {view_id}"));
        };

        {
            let Some(view) = self.views.get_mut(&view_id) else {
                return HandleOutcome::error(Some(view_id), format!("unknown view {view_id}"));
            };
            let Some(managed) = self.documents.get_mut(&doc_id) else {
                return HandleOutcome::error(Some(view_id), format!("unknown document {doc_id}"));
            };
            view.ack_seq = seq;
            match event {
                InputEvent::Key(key) => {
                    let cmds = view.dialect.on_key(key);
                    managed.doc.execute_all(cmds);
                }
                InputEvent::Paste(text) => {
                    if !text.is_empty() {
                        if view.dialect.mode() == Mode::Insert {
                            managed
                                .doc
                                .execute(editor_core::Command::Edit(EditCommand::InsertText(text)));
                        } else {
                            managed.doc.execute_all([
                                editor_core::Command::History(HistoryCommand::BeginTransaction),
                                editor_core::Command::Edit(EditCommand::InsertText(text)),
                                editor_core::Command::History(HistoryCommand::CommitTransaction),
                            ]);
                        }
                    }
                }
            }
        }

        match self.build_view_diff(view_id) {
            Ok(diff) => HandleOutcome::reply(ServerMessage::ViewUpdate(Box::new(diff))),
            Err(e) => HandleOutcome::error(Some(view_id), e.to_string()),
        }
    }

    fn handle_resize(&mut self, view_id: ViewId, size: ViewportSize) -> HandleOutcome {
        let Some(view) = self.views.get_mut(&view_id) else {
            return HandleOutcome::error(Some(view_id), format!("unknown view {view_id}"));
        };
        view.size = ViewportSize::new(size.width.max(1), size.height.max(1));
        match self.build_view_diff(view_id) {
            Ok(diff) => HandleOutcome::reply(ServerMessage::ViewUpdate(Box::new(diff))),
            Err(e) => HandleOutcome::error(Some(view_id), e.to_string()),
        }
    }

    fn handle_full_sync(&mut self, view_id: ViewId) -> HandleOutcome {
        let Some(view) = self.views.get_mut(&view_id) else {
            return HandleOutcome::error(Some(view_id), format!("unknown view {view_id}"));
        };
        view.sent_state = None;
        match self.build_view_diff(view_id) {
            Ok(diff) => HandleOutcome::reply(ServerMessage::ViewUpdate(Box::new(diff))),
            Err(e) => HandleOutcome::error(Some(view_id), e.to_string()),
        }
    }

    fn handle_save(&mut self, view_id: ViewId) -> HandleOutcome {
        let Some(doc_id) = self.views.get(&view_id).map(|v| v.document_id) else {
            return HandleOutcome::error(Some(view_id), format!("unknown view {view_id}"));
        };
        if let Err(e) = self.save_document(doc_id) {
            return HandleOutcome::error(Some(view_id), e.to_string());
        }
        match self.build_view_diff(view_id) {
            Ok(diff) => HandleOutcome::replies(vec![
                ServerMessage::Saved {
                    document_id: doc_id,
                },
                ServerMessage::ViewUpdate(Box::new(diff)),
            ]),
            Err(e) => HandleOutcome::error(Some(view_id), e.to_string()),
        }
    }

    fn build_diff_for_document(&mut self, doc_id: DocumentId) -> Option<ViewDiff> {
        let view_id = self
            .views
            .values()
            .find(|v| v.document_id == doc_id)
            .map(|v| v.id)?;
        self.build_view_diff(view_id).ok()
    }

    fn build_view_diff(&mut self, view_id: ViewId) -> Result<ViewDiff> {
        let view = self
            .views
            .get_mut(&view_id)
            .ok_or_else(|| anyhow!("unknown view {view_id}"))?;
        let managed = self
            .documents
            .get(&view.document_id)
            .ok_or_else(|| anyhow!("unknown document {}", view.document_id))?;

        let snapshot = compute_view_snapshot(
            managed,
            view.size,
            &mut view.top_line,
            &mut view.sub_line_row_offset,
        );

        view.revision += 1;
        let (is_full, line_ops, title) = match &view.sent_state {
            None => (
                true,
                vec![LinePatchOp::Splice {
                    index: 0,
                    delete_count: 0,
                    insert: snapshot.visible_lines.clone(),
                }],
                Some(managed.title.clone()),
            ),
            Some(prev) => {
                let ops = compute_line_ops(&prev.lines, &snapshot.visible_lines);
                let title = (prev.title != managed.title).then(|| managed.title.clone());
                (false, ops, title)
            }
        };

        view.sent_state = Some(SentViewSnapshot {
            lines: snapshot.visible_lines,
            title: managed.title.clone(),
        });

        Ok(ViewDiff {
            view_id: view.id,
            document_id: managed.id,
            revision: view.revision,
            ack_seq: view.ack_seq,
            is_full,
            viewport: ViewportState {
                top_line: view.top_line,
                sub_line_row_offset: view.sub_line_row_offset,
                total_lines: snapshot.total_lines,
                size: view.size,
            },
            mode: managed.doc.mode(),
            dirty: managed.doc.is_dirty(),
            has_external_edits: managed.doc.has_unreviewed_external_edits(),
            title,
            line_ops,
            selections: snapshot.selections,
            prompt: None,
            status_message: None,
        })
    }
}

struct ComputedViewSnapshot {
    total_lines: u32,
    visible_lines: Vec<VisibleLine>,
    selections: Vec<ViewSelection>,
}

fn compute_view_snapshot(
    managed: &ManagedDocument,
    size: ViewportSize,
    top_line: &mut u32,
    sub_line_row_offset: &mut u16,
) -> ComputedViewSnapshot {
    let doc = &managed.doc;
    let rope = doc.rope();
    let total_lines = rope.max_point().row + 1;
    let ed_rows = editor_rows(size.height);
    let text_w = text_area_width(total_lines, size.width);

    let sel_set = doc.selections();
    let primary_ix = sel_set.primary_index();
    let mut selections = Vec::with_capacity(sel_set.len());
    let mut primary_cursor = TextPoint::new(0, 0);
    for (ix, r) in sel_set.ranges().iter().enumerate() {
        let s = rope.offset_to_point(r.from());
        let e = rope.offset_to_point(r.to());
        let c = rope.offset_to_point(r.cursor(rope));
        let is_primary = ix == primary_ix;
        let cursor_pt = TextPoint::new(c.row, c.column);
        if is_primary {
            primary_cursor = cursor_pt;
        }
        selections.push(ViewSelection {
            start: TextPoint::new(s.row, s.column),
            end: TextPoint::new(e.row, e.column),
            cursor: cursor_pt,
            is_primary,
        });
    }

    let mut scratch_line = String::new();
    scroll_into_view(
        rope,
        total_lines,
        text_w,
        ed_rows,
        primary_cursor,
        top_line,
        sub_line_row_offset,
        &mut scratch_line,
    );

    let ext_ranges: Vec<Range<Point>> = doc.external_edited_ranges();
    let mut visible_lines = Vec::new();
    let mut acc_visual_rows: u32 = 0;
    let mut row = *top_line;
    while row < total_lines && acc_visual_rows < u32::from(ed_rows) {
        read_line_string(rope, row, &mut scratch_line);
        let vrows = visual_row_count(&scratch_line, text_w);
        let shown = if row == *top_line {
            vrows.saturating_sub(u32::from(*sub_line_row_offset))
        } else {
            vrows
        };
        acc_visual_rows = acc_visual_rows.saturating_add(shown);

        let line_len = scratch_line.len() as u32;
        let spans = spans_for_line(row, line_len, &ext_ranges);
        visible_lines.push(VisibleLine {
            text: scratch_line.clone(),
            spans,
        });
        row += 1;
    }

    ComputedViewSnapshot {
        total_lines,
        visible_lines,
        selections,
    }
}

fn canonicalize_or_normalize(path: &Path) -> PathBuf {
    std::fs::canonicalize(path).unwrap_or_else(|_| {
        if path.is_absolute() {
            path.to_path_buf()
        } else if let Ok(cwd) = std::env::current_dir() {
            cwd.join(path)
        } else {
            path.to_path_buf()
        }
    })
}

fn read_line_string(rope: &Rope, row: u32, out: &mut String) {
    out.clear();
    let start = rope.point_to_offset(Point::new(row, 0));
    let len = rope.line_len(row) as usize;
    for chunk in rope.chunks_in_range(start..start + len) {
        out.push_str(chunk);
    }
}

fn spans_for_line(row: u32, line_len: u32, ext_ranges: &[Range<Point>]) -> Vec<SemanticSpan> {
    let mut spans = Vec::new();
    for r in ext_ranges {
        if r.end.row < row || r.start.row > row {
            continue;
        }
        let start_byte = if r.start.row < row {
            0
        } else {
            r.start.column.min(line_len)
        };
        let end_byte = if r.end.row > row {
            line_len
        } else {
            r.end.column.min(line_len)
        };
        if start_byte < end_byte {
            spans.push(SemanticSpan {
                start_byte,
                end_byte,
                kind: SpanKind::ExternalEdit,
            });
        }
    }
    spans
}

#[allow(clippy::too_many_arguments)]
fn scroll_into_view(
    rope: &Rope,
    total_lines: u32,
    text_w: u16,
    ed_rows: u16,
    cursor: TextPoint,
    top_line: &mut u32,
    sub_line_row_offset: &mut u16,
    scratch: &mut String,
) {
    let max_line = total_lines.saturating_sub(1);
    *top_line = (*top_line).min(max_line);
    read_line_string(rope, *top_line, scratch);
    let top_vrows = visual_row_count(scratch, text_w);
    if u32::from(*sub_line_row_offset) >= top_vrows {
        *sub_line_row_offset = top_vrows.saturating_sub(1) as u16;
    }

    read_line_string(rope, cursor.line, scratch);
    let (cursor_sub_row, _) = byte_col_to_visual_pos(scratch, cursor.column_byte, text_w);

    if cursor.line < *top_line
        || (cursor.line == *top_line && cursor_sub_row < *sub_line_row_offset)
    {
        *top_line = cursor.line;
        *sub_line_row_offset = cursor_sub_row;
        return;
    }

    // Check forward distance from current scroll anchor; stop as soon as we exceed `ed_rows`.
    let max_rows = u32::from(ed_rows.max(1));
    let mut visual_dist: u32 = 0;
    let mut fits = true;
    if cursor.line == *top_line {
        visual_dist = u32::from(cursor_sub_row - *sub_line_row_offset);
        if visual_dist >= max_rows {
            fits = false;
        }
    } else if cursor.line - *top_line >= max_rows {
        // Each logical line takes >= 1 visual row, so cursor is guaranteed below viewport.
        fits = false;
    } else {
        let mut r = *top_line;
        while r < cursor.line {
            read_line_string(rope, r, scratch);
            let cnt = visual_row_count(scratch, text_w);
            let rem_on_r = if r == *top_line {
                cnt.saturating_sub(u32::from(*sub_line_row_offset))
            } else {
                cnt
            };
            visual_dist = visual_dist.saturating_add(rem_on_r);
            if visual_dist >= max_rows {
                fits = false;
                break;
            }
            r += 1;
        }
        if fits && visual_dist.saturating_add(u32::from(cursor_sub_row)) >= max_rows {
            fits = false;
        }
    }

    if fits {
        return;
    }

    // Walk backwards from (cursor.line, cursor_sub_row) by `ed_rows - 1` visual rows.
    let mut rem = max_rows - 1;
    if u32::from(cursor_sub_row) >= rem {
        *top_line = cursor.line;
        *sub_line_row_offset = cursor_sub_row - rem as u16;
        return;
    }
    rem -= u32::from(cursor_sub_row);
    let mut r = cursor.line;
    while r > 0 {
        r -= 1;
        read_line_string(rope, r, scratch);
        let cnt = visual_row_count(scratch, text_w);
        if cnt >= rem {
            *top_line = r;
            *sub_line_row_offset = (cnt - rem) as u16;
            return;
        }
        rem -= cnt;
    }
    *top_line = 0;
    *sub_line_row_offset = 0;
}

#[cfg(test)]
mod tests {
    use super::*;

    fn attach_scratch(server: &mut WorkspaceServer) -> ViewId {
        let out = server.handle_client_message(ClientMessage::AttachView {
            document: None,
            size: ViewportSize::new(30, 8),
        });
        out.attached_view.expect("view attached")
    }

    fn send_key(server: &mut WorkspaceServer, view_id: ViewId, seq: u64, key: KeyEvent) {
        let _ = server.handle_client_message(ClientMessage::Input {
            view_id,
            seq,
            event: InputEvent::Key(key),
        });
    }

    #[test]
    fn detach_during_insert_commits_transaction_and_resets_mode() {
        let mut server = WorkspaceServer::new();
        let doc_id = server.open_scratch_document("hello");
        let vid1 = attach_scratch(&mut server);

        send_key(&mut server, vid1, 1, KeyEvent::char('i'));
        send_key(&mut server, vid1, 2, KeyEvent::char('a'));
        send_key(&mut server, vid1, 3, KeyEvent::char('b'));
        send_key(&mut server, vid1, 4, KeyEvent::char('c'));
        assert_eq!(server.document_text(doc_id).as_deref(), Some("abchello"));
        assert_eq!(server.document(doc_id).expect("doc").mode(), Mode::Insert);

        let detach = server.handle_client_message(ClientMessage::DetachView { view_id: vid1 });
        assert_eq!(detach.detached_view, Some(vid1));
        assert_eq!(server.active_view_count(), 0);

        let reattach = server.handle_client_message(ClientMessage::AttachView {
            document: None,
            size: ViewportSize::new(30, 8),
        });
        let vid2 = reattach.attached_view.expect("reattached");
        let diff = reattach
            .direct_replies
            .into_iter()
            .find_map(|m| match m {
                ServerMessage::ViewUpdate(d) => Some(d),
                _ => None,
            })
            .expect("initial ViewUpdate");
        assert_eq!(diff.mode, Mode::Normal);

        // Normal-mode `A` + `!` + Esc works normally and starts its own undo transaction.
        send_key(&mut server, vid2, 1, KeyEvent::char('A'));
        send_key(&mut server, vid2, 2, KeyEvent::char('!'));
        send_key(&mut server, vid2, 3, KeyEvent::key(KeyCode::Escape));
        assert_eq!(server.document_text(doc_id).as_deref(), Some("abchello!"));

        // First `u` undoes only `!`, proving the abandoned insert was committed on detach.
        send_key(&mut server, vid2, 4, KeyEvent::char('u'));
        assert_eq!(server.document_text(doc_id).as_deref(), Some("abchello"));

        // Second `u` undoes the abandoned `abc` insert cleanly.
        send_key(&mut server, vid2, 5, KeyEvent::char('u'));
        assert_eq!(server.document_text(doc_id).as_deref(), Some("hello"));
    }

    #[test]
    fn detach_during_select_with_pending_prefix_resets_mode() {
        let mut server = WorkspaceServer::new();
        let doc_id = server.open_scratch_document("alpha\nbeta");
        let vid1 = attach_scratch(&mut server);

        send_key(&mut server, vid1, 1, KeyEvent::char('v'));
        send_key(&mut server, vid1, 2, KeyEvent::char('l'));
        send_key(&mut server, vid1, 3, KeyEvent::char('g'));
        assert_eq!(server.document(doc_id).expect("doc").mode(), Mode::Select);

        assert!(server.detach_view(vid1));
        assert_eq!(server.document(doc_id).expect("doc").mode(), Mode::Normal);

        let reattach = server.handle_client_message(ClientMessage::AttachView {
            document: None,
            size: ViewportSize::new(30, 8),
        });
        let diff = reattach
            .direct_replies
            .into_iter()
            .find_map(|m| match m {
                ServerMessage::ViewUpdate(d) => Some(d),
                _ => None,
            })
            .expect("initial ViewUpdate");
        assert_eq!(diff.mode, Mode::Normal);
    }
}
