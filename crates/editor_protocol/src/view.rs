//! Semantic, cell-grid-free view protocol between the headless server and view clients.

use crate::input::{InputEvent, Mode};
use serde::{Deserialize, Serialize};
use std::fmt;

/// Wire protocol version negotiated during `Hello` / `Welcome`.
pub const PROTOCOL_VERSION: u32 = 1;

/// Stable client view identifier assigned by the server.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash, Ord, PartialOrd, Serialize, Deserialize)]
pub struct ViewId(pub u64);

impl fmt::Display for ViewId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "view-{}", self.0)
    }
}

/// Stable open-document identifier assigned by the server.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash, Ord, PartialOrd, Serialize, Deserialize)]
pub struct DocumentId(pub u64);

impl fmt::Display for DocumentId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "doc-{}", self.0)
    }
}

/// Viewport dimensions in terminal character cells.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash, Serialize, Deserialize)]
pub struct ViewportSize {
    pub width: u16,
    pub height: u16,
}

impl ViewportSize {
    #[inline]
    pub const fn new(width: u16, height: u16) -> Self {
        Self { width, height }
    }
}

/// A 0-based logical `(line, column_byte)` position within a document.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash, Ord, PartialOrd, Serialize, Deserialize)]
pub struct TextPoint {
    pub line: u32,
    pub column_byte: u32,
}

impl TextPoint {
    #[inline]
    pub const fn new(line: u32, column_byte: u32) -> Self {
        Self { line, column_byte }
    }
}

/// A directional selection and its active block/bar cursor position.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct ViewSelection {
    pub start: TextPoint,
    pub end: TextPoint,
    pub cursor: TextPoint,
    pub is_primary: bool,
}

/// Semantic category for highlighted ranges within a [`VisibleLine`].
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash, Ord, PartialOrd, Serialize, Deserialize)]
pub enum SpanKind {
    ExternalEdit,
}

/// Byte-offset span within a single [`VisibleLine`]'s `text`.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash, Ord, PartialOrd, Serialize, Deserialize)]
pub struct SemanticSpan {
    pub start_byte: u32,
    pub end_byte: u32,
    pub kind: SpanKind,
}

/// One visible logical line of text (without trailing newline) and its semantic spans.
#[derive(Clone, Debug, Eq, PartialEq, Hash, Ord, PartialOrd, Serialize, Deserialize)]
pub struct VisibleLine {
    pub text: String,
    pub spans: Vec<SemanticSpan>,
}

impl VisibleLine {
    pub fn plain(text: impl Into<String>) -> Self {
        Self {
            text: text.into(),
            spans: Vec::new(),
        }
    }
}

/// Incremental patch operation over the client's cached `visible_lines` slice.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub enum LinePatchOp {
    Splice {
        index: u32,
        delete_count: u32,
        insert: Vec<VisibleLine>,
    },
}

/// Scroll anchor and viewport dimensions for a view.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct ViewportState {
    pub top_line: u32,
    pub sub_line_row_offset: u16,
    pub total_lines: u32,
    pub size: ViewportSize,
}

/// Incremental semantic update emitted by the server for a registered view.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct ViewDiff {
    pub view_id: ViewId,
    pub document_id: DocumentId,
    pub revision: u64,
    pub ack_seq: u64,
    pub is_full: bool,
    pub viewport: ViewportState,
    pub mode: Mode,
    pub dirty: bool,
    pub has_external_edits: bool,
    pub title: Option<String>,
    pub line_ops: Vec<LinePatchOp>,
    pub selections: Vec<ViewSelection>,
}

/// Messages sent from a view client to the headless server.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub enum ClientMessage {
    Hello {
        protocol_version: u32,
        client_name: String,
    },
    AttachView {
        document: Option<String>,
        size: ViewportSize,
    },
    Input {
        view_id: ViewId,
        seq: u64,
        event: InputEvent,
    },
    Resize {
        view_id: ViewId,
        size: ViewportSize,
    },
    RequestFullSync {
        view_id: ViewId,
    },
    Save {
        view_id: ViewId,
    },
    DetachView {
        view_id: ViewId,
    },
    Shutdown,
}

/// Messages sent from the headless server to a view client.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub enum ServerMessage {
    Welcome {
        protocol_version: u32,
    },
    ViewAttached {
        view_id: ViewId,
        document_id: DocumentId,
    },
    ViewUpdate(Box<ViewDiff>),
    Saved {
        document_id: DocumentId,
    },
    Error {
        view_id: Option<ViewId>,
        message: String,
    },
    ShutdownAck,
}
