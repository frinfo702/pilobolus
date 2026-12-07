//! Captured shell commands: one read-only `*capture*` buffer the records stream into, as
//!
//! ```text
//! $ cargo test
//! <output>
//! [exit 101]          (only for a failure or an unknown status)
//! ```
//!
//! It is an ordinary document otherwise: selection, search and yank work, `[p` / `]p` move
//! between commands, and `gf` resolves paths against the command's working directory. The
//! oldest records go when `capture.max_records` or `capture.max_bytes` is passed; nothing is
//! written to disk.

use super::{HandleOutcome, ManagedDocument, WorkspaceServer};
use crate::services::now_ms;
use anyhow::Result;
use editor_core::Document;
use editor_protocol::{
    CaptureEvent, CaptureRecord, CaptureStatusReport, DocumentId, Event, ServerMessage, ViewId,
};
use rope::Point;
use std::collections::VecDeque;
use std::path::PathBuf;

#[derive(Clone, Debug)]
struct RecordMeta {
    id: u64,
    command: String,
    cwd: Option<String>,
    /// Absolute offsets (see [`CaptureStore::evicted`]) of the header and of the output.
    start: usize,
    out_start: usize,
    exit_code: Option<i32>,
    finished: bool,
    started_ms: u64,
}

#[derive(Debug, Default)]
pub(crate) struct CaptureStore {
    doc: Option<DocumentId>,
    records: VecDeque<RecordMeta>,
    /// Bytes removed from the front of the buffer so far: offset `o` in the buffer is
    /// absolute offset `o + evicted`.
    evicted: usize,
}

impl CaptureStore {
    pub fn status(&self, bytes: usize) -> CaptureStatusReport {
        CaptureStatusReport {
            records: self.records.len() as u64,
            bytes: bytes as u64,
        }
    }
}

impl WorkspaceServer {
    pub(crate) fn capture_status(&self) -> Option<CaptureStatusReport> {
        if !self.config.capture.enabled {
            return None;
        }
        let bytes = self
            .capture
            .doc
            .and_then(|d| self.documents.get(&d))
            .map_or(0, |m| m.doc.len());
        Some(self.capture.status(bytes))
    }

    /// The capture buffer, created on first use.
    pub fn capture_document(&mut self) -> DocumentId {
        if let Some(d) = self.capture.doc
            && self.documents.contains_key(&d)
        {
            return d;
        }
        let id = self.open_scratch_document("");
        if let Some(m) = self.documents.get_mut(&id) {
            m.title = "*capture*".to_owned();
            m.read_only = true;
        }
        self.capture.doc = Some(id);
        id
    }

    pub(crate) fn is_capture_doc(&self, doc: DocumentId) -> bool {
        self.capture.doc == Some(doc)
    }

    fn append_capture(&mut self, doc: DocumentId, text: &str) -> Result<()> {
        if text.is_empty() {
            return Ok(());
        }
        let Some(m) = self.documents.get_mut(&doc) else {
            return Ok(());
        };
        let len = m.doc.len();
        let base = m.doc.snapshot().clone();
        m.doc
            .apply_external_edits(&base, [(len..len, text.to_owned())])?;
        m.doc.reset_disk_snapshot_to_buffer();
        Ok(())
    }

    /// Takes a part of a capture from a producer (`pb shell`, `pb run`, a host terminal).
    pub fn handle_capture(&mut self, ev: CaptureEvent) -> HandleOutcome {
        if !self.config.capture.enabled {
            return HandleOutcome::error(None, "capture is off (capture.enabled = false)");
        }
        let doc = self.capture_document();
        let result = match ev {
            CaptureEvent::Start { id, command, cwd } => {
                let start = self.capture_len(doc) + self.capture.evicted;
                let header = format!("$ {}\n", command.replace('\n', " "));
                let r = self.append_capture(doc, &header);
                self.capture.records.push_back(RecordMeta {
                    id,
                    command,
                    cwd,
                    start,
                    out_start: start + header.len(),
                    exit_code: None,
                    finished: false,
                    started_ms: now_ms(),
                });
                r
            }
            CaptureEvent::Output { id, text } => {
                if self
                    .capture
                    .records
                    .iter()
                    .any(|r| r.id == id && !r.finished)
                {
                    self.append_capture(doc, &text)
                } else {
                    Ok(())
                }
            }
            CaptureEvent::End { id, exit_code } => self.end_capture(doc, id, exit_code),
        };
        if let Err(e) = result {
            return HandleOutcome::error(None, format!("capture: {e:#}"));
        }
        self.evict_capture(doc);
        let views: Vec<ViewId> = self
            .views
            .values()
            .filter(|v| v.document_id == doc)
            .map(|v| v.id)
            .collect();
        let broadcasts = views
            .into_iter()
            .filter_map(|vid| {
                self.build_view_diff(vid)
                    .ok()
                    .map(|d| (vid, ServerMessage::ViewUpdate(Box::new(d))))
            })
            .collect();
        HandleOutcome {
            broadcasts,
            ..HandleOutcome::default()
        }
    }

    fn capture_len(&self, doc: DocumentId) -> usize {
        self.documents.get(&doc).map_or(0, |m| m.doc.len())
    }

    fn end_capture(&mut self, doc: DocumentId, id: u64, exit_code: Option<i32>) -> Result<()> {
        let Some(idx) = self
            .capture
            .records
            .iter()
            .position(|r| r.id == id && !r.finished)
        else {
            return Ok(());
        };
        let evicted = self.capture.evicted;
        let out_start = self.capture.records[idx].out_start.saturating_sub(evicted);
        let output = self.documents.get(&doc).map_or_else(String::new, |m| {
            let rope = m.doc.rope();
            let end = rope.len();
            rope.chunks_in_range(out_start.min(end)..end).collect()
        });
        if exit_code != Some(0) {
            let trailer = match exit_code {
                Some(c) => format!("[exit {c}]\n"),
                None => "[exit status unknown]\n".to_owned(),
            };
            self.append_capture(doc, &trailer)?;
        }
        let r = &mut self.capture.records[idx];
        r.finished = true;
        r.exit_code = exit_code;
        let record = CaptureRecord {
            id,
            command: r.command.clone(),
            output,
            exit_code,
            cwd: r.cwd.clone(),
            started_ms: r.started_ms,
            finished_ms: now_ms(),
        };
        self.messages.emit(Event::Capture(record));
        Ok(())
    }

    /// Drops the oldest records past the limits, down to 90% of the record cap and 75% of
    /// the byte cap so this happens rarely. The buffer is rebuilt from the text that stays:
    /// deleting would keep the removed text in the buffer's history.
    fn evict_capture(&mut self, doc: DocumentId) {
        let max_records = self.config.capture.max_records as usize;
        let max_bytes = usize::try_from(self.config.capture.max_bytes).unwrap_or(usize::MAX);
        let len = self.capture_len(doc);
        if self.capture.records.len() <= max_records && len <= max_bytes {
            return;
        }
        let keep_records = max_records - max_records / 10;
        let keep_bytes = max_bytes / 4 * 3;
        let evicted = self.capture.evicted;
        let mut cut = 0usize;
        while !self.capture.records.is_empty() {
            let over_count = self.capture.records.len() > keep_records;
            let over_bytes = len - cut > keep_bytes;
            if !over_count && !over_bytes {
                break;
            }
            if self.capture.records.len() == 1 {
                break;
            }
            self.capture.records.pop_front();
            cut = self
                .capture
                .records
                .front()
                .map_or(len, |r| r.start - evicted);
        }
        let Some(m) = self.documents.get(&doc) else {
            return;
        };
        let rope = m.doc.rope();
        if len - cut > keep_bytes {
            // One record bigger than the budget: drop the head of its output, at a line start.
            let target = len - keep_bytes;
            let row = rope.offset_to_point(target).row + 1;
            cut = rope.point_to_offset(Point::new(row.min(rope.max_point().row), 0));
            if let Some(r) = self.capture.records.front_mut() {
                r.start = r.start.max(cut + evicted);
                r.out_start = r.out_start.max(cut + evicted);
            }
        }
        if cut == 0 {
            return;
        }
        let rest: String = rope.chunks_in_range(cut..len).collect();
        self.capture.evicted += cut;
        self.replace_document(doc, &rest, cut);
    }

    /// Replaces a document's buffer with `text` (whose offset 0 was `shift` before), keeping
    /// each view's cursor on the same text.
    fn replace_document(&mut self, doc_id: DocumentId, text: &str, shift: usize) {
        let Some(m) = self.documents.get_mut(&doc_id) else {
            return;
        };
        let mut fresh = Document::new(text);
        fresh.set_tab_config(
            self.config.editor.tab_width,
            self.config.editor.insert_spaces,
        );
        let old = std::mem::replace(&mut m.doc, fresh);
        let ManagedDocument { doc, .. } = m;
        for view in self.views.values_mut().filter(|v| v.document_id == doc_id) {
            let at = old
                .selections_for(&view.view_ctx)
                .primary()
                .cursor(old.rope())
                .saturating_sub(shift)
                .min(doc.len());
            view.view_ctx = doc.new_view_context();
            doc.set_cursor_for(&mut view.view_ctx, at);
            view.top_line = 0;
            view.sub_line_row_offset = 0;
            view.sent_state = None;
        }
    }

    /// Header rows of the records in the capture buffer.
    fn prompt_rows(&self, doc: DocumentId) -> Vec<u32> {
        let Some(m) = self.documents.get(&doc) else {
            return Vec::new();
        };
        let rope = m.doc.rope();
        self.capture
            .records
            .iter()
            .filter_map(|r| r.start.checked_sub(self.capture.evicted))
            .filter(|&o| o <= rope.len())
            .map(|o| rope.offset_to_point(o).row)
            .collect()
    }

    /// The working directory of the command whose output holds `row` of `doc_id`.
    pub(crate) fn output_cwd_at(&self, doc_id: DocumentId, row: u32) -> Option<PathBuf> {
        if !self.is_capture_doc(doc_id) {
            return None;
        }
        let rows = self.prompt_rows(doc_id);
        let idx = rows.iter().rposition(|&r| r <= row)?;
        self.capture
            .records
            .get(idx)?
            .cwd
            .as_ref()
            .map(PathBuf::from)
    }

    /// `[p` / `]p`: to the previous / next command in the capture buffer.
    pub(crate) fn move_to_prompt(
        &mut self,
        view_id: ViewId,
        doc_id: DocumentId,
        at: Point,
        forward: bool,
    ) {
        if !self.is_capture_doc(doc_id) {
            if let Some(view) = self.views.get_mut(&view_id) {
                view.status_message = Some("no commands in this buffer (see :output)".to_owned());
            }
            return;
        }
        let rows = self.prompt_rows(doc_id);
        let target = if forward {
            rows.iter().copied().find(|&r| r > at.row)
        } else {
            rows.iter().copied().rev().find(|&r| r < at.row)
        };
        match target {
            Some(row) => self.jump_to(view_id, doc_id, Point::new(row, 0), false),
            None => {
                if let Some(view) = self.views.get_mut(&view_id) {
                    view.status_message = Some(
                        if forward {
                            "no later command"
                        } else {
                            "no earlier command"
                        }
                        .to_owned(),
                    );
                }
            }
        }
    }

    /// `:output`: shows the capture buffer in the view.
    pub(crate) fn show_capture(&mut self, view_id: ViewId) -> HandleOutcome {
        if !self.config.capture.enabled {
            return HandleOutcome::error(Some(view_id), "capture is off (capture.enabled = false)");
        }
        let doc = self.capture_document();
        let end = self.capture_len(doc);
        let end_point = self
            .documents
            .get(&doc)
            .map_or(Point::new(0, 0), |m| m.doc.rope().offset_to_point(end));
        self.jump_to(view_id, doc, Point::new(end_point.row, 0), true);
        self.reply_view_diff(view_id)
    }
}
