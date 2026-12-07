//! Semantic, cell-grid-free view protocol between the headless server and view clients.

use crate::input::{InputEvent, Mode};
use crate::layout::LayoutOptions;
use serde::{Deserialize, Serialize};
use std::fmt;

/// Wire protocol version negotiated during `Hello` / `Welcome`.
pub const PROTOCOL_VERSION: u32 = 2;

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
    Keyword,
    Function,
    Type,
    String,
    Number,
    Comment,
    Constant,
    Operator,
    Variable,
    Property,
    Attribute,
    Punctuation,
}

/// Wire color specification for theme customization.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Hash, Serialize, Deserialize)]
pub enum WireColor {
    #[default]
    Default,
    Ansi(u8),
    Ansi256(u8),
    Rgb(u8, u8, u8),
}

/// Partial cell style override transmitted over the protocol.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Hash, Serialize, Deserialize)]
pub struct WireCellStyle {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fg: Option<WireColor>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bg: Option<WireColor>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bold: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dim: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub italic: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub underline: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reverse: Option<bool>,
}

/// Theme overrides sent from server configuration to view clients.
#[derive(Clone, Debug, Default, Eq, PartialEq, Hash, Serialize, Deserialize)]
pub struct ThemeWireSpec {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub text: Option<WireCellStyle>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub gutter: Option<WireCellStyle>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub gutter_active: Option<WireCellStyle>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub eof_tilde: Option<WireCellStyle>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub selection_primary: Option<WireCellStyle>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub selection_secondary: Option<WireCellStyle>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cursor_secondary: Option<WireCellStyle>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub external_edit: Option<WireCellStyle>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub statusline: Option<WireCellStyle>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub statusline_normal: Option<WireCellStyle>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub statusline_select: Option<WireCellStyle>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub statusline_insert: Option<WireCellStyle>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub statusline_error: Option<WireCellStyle>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub keyword: Option<WireCellStyle>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub function: Option<WireCellStyle>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub type_name: Option<WireCellStyle>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub string: Option<WireCellStyle>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub number: Option<WireCellStyle>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub comment: Option<WireCellStyle>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub constant: Option<WireCellStyle>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub operator: Option<WireCellStyle>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub variable: Option<WireCellStyle>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub property: Option<WireCellStyle>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub attribute: Option<WireCellStyle>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub punctuation: Option<WireCellStyle>,
}

/// Client-side rendering options synced from server configuration.
#[derive(Clone, Debug, Eq, PartialEq, Hash, Serialize, Deserialize)]
pub struct ClientConfigSpec {
    pub layout: LayoutOptions,
    pub syntax_colors: bool,
    pub theme: ThemeWireSpec,
}

impl Default for ClientConfigSpec {
    fn default() -> Self {
        Self {
            layout: LayoutOptions::default(),
            syntax_colors: true,
            theme: ThemeWireSpec::default(),
        }
    }
}

/// Active statusline command (`:`) or search (`/`) prompt state.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct PromptView {
    pub prefix: char,
    pub input: String,
    pub cursor_byte: u32,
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
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub prompt: Option<PromptView>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub status_message: Option<String>,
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
    ClientConfig(Box<ClientConfigSpec>),
    ViewAttached {
        view_id: ViewId,
        document_id: DocumentId,
    },
    ViewDetached {
        view_id: ViewId,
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

/// One-line summary for logs. Pasted text is shown by length only; `{:?}` has the full message.
impl fmt::Display for ClientMessage {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Hello {
                protocol_version,
                client_name,
            } => write!(f, "hello client={client_name} protocol={protocol_version}"),
            Self::AttachView { document, size } => write!(
                f,
                "attach doc={} size={}x{}",
                document.as_deref().unwrap_or("<scratch>"),
                size.width,
                size.height
            ),
            Self::Input {
                view_id,
                seq,
                event: InputEvent::Key(key),
            } => write!(f, "key {view_id} seq={seq} {key}"),
            Self::Input {
                view_id,
                seq,
                event: InputEvent::Paste(text),
            } => write!(f, "paste {view_id} seq={seq} bytes={}", text.len()),
            Self::Resize { view_id, size } => {
                write!(f, "resize {view_id} size={}x{}", size.width, size.height)
            }
            Self::RequestFullSync { view_id } => write!(f, "full-sync {view_id}"),
            Self::Save { view_id } => write!(f, "save {view_id}"),
            Self::DetachView { view_id } => write!(f, "detach {view_id}"),
            Self::Shutdown => f.write_str("shutdown"),
        }
    }
}

/// One-line summary for logs. Line contents are left out; `{:?}` has the full message.
impl fmt::Display for ServerMessage {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Welcome { protocol_version } => write!(f, "welcome protocol={protocol_version}"),
            Self::ClientConfig(cfg) => write!(
                f,
                "client-config tab={} numbers={} rel={} status={} syntax_colors={}",
                cfg.layout.tab_width,
                cfg.layout.line_numbers,
                cfg.layout.relative_line_numbers,
                cfg.layout.statusline,
                cfg.syntax_colors,
            ),
            Self::ViewAttached {
                view_id,
                document_id,
            } => write!(f, "attached {view_id} {document_id}"),
            Self::ViewDetached { view_id } => write!(f, "detached {view_id}"),
            Self::ViewUpdate(d) => {
                let (deleted, inserted) = d.line_ops.iter().fold((0, 0), |(del, ins), op| {
                    let LinePatchOp::Splice {
                        delete_count,
                        insert,
                        ..
                    } = op;
                    (del + delete_count, ins + insert.len())
                });
                write!(
                    f,
                    "update {} rev={} ack={} {} lines=-{deleted}/+{inserted} top={} total={} mode={:?} sels={}{}",
                    d.view_id,
                    d.revision,
                    d.ack_seq,
                    if d.is_full { "full" } else { "delta" },
                    d.viewport.top_line,
                    d.viewport.total_lines,
                    d.mode,
                    d.selections.len(),
                    if d.dirty { " dirty" } else { "" },
                )
            }
            Self::Saved { document_id } => write!(f, "saved {document_id}"),
            Self::Error { view_id, message } => match view_id {
                Some(v) => write!(f, "error {v}: {message}"),
                None => write!(f, "error: {message}"),
            },
            Self::ShutdownAck => f.write_str("shutdown-ack"),
        }
    }
}
