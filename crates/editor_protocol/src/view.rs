//! Semantic, cell-grid-free view protocol between the headless server and view clients.

use crate::events::{CaptureEvent, Event, FileEdits, Severity, Topic};
use crate::input::{InputEvent, Mode};
use crate::layout::LayoutOptions;
use crate::query::{MessageLevel, Query, QueryReply};
use serde::{Deserialize, Serialize};
use std::fmt;

/// Wire protocol version negotiated during `Hello` / `Welcome`.
pub const PROTOCOL_VERSION: u32 = 4;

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

/// What a [`MarkSpan`] marks. Marks are drawn over syntax colors (underline for diagnostics).
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash, Ord, PartialOrd, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MarkKind {
    Diagnostic(Severity),
}

/// A byte range of a [`VisibleLine`] carrying a mark. Unlike [`SemanticSpan`]s, marks may
/// overlap syntax spans and each other; an empty range marks the end of the line.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash, Ord, PartialOrd, Serialize, Deserialize)]
pub struct MarkSpan {
    pub start_byte: u32,
    pub end_byte: u32,
    pub kind: MarkKind,
}

/// One visible logical line of text (without trailing newline) and its semantic spans.
#[derive(Clone, Debug, Eq, PartialEq, Hash, Ord, PartialOrd, Serialize, Deserialize)]
pub struct VisibleLine {
    pub text: String,
    pub spans: Vec<SemanticSpan>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub marks: Vec<MarkSpan>,
    /// The most severe diagnostic on the line, for the gutter.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub gutter: Option<Severity>,
}

impl VisibleLine {
    pub fn plain(text: impl Into<String>) -> Self {
        Self {
            text: text.into(),
            spans: Vec::new(),
            marks: Vec::new(),
            gutter: None,
        }
    }

    pub fn with_spans(text: impl Into<String>, spans: Vec<SemanticSpan>) -> Self {
        Self {
            text: text.into(),
            spans,
            marks: Vec::new(),
            gutter: None,
        }
    }
}

/// One row of a [`PickerView`].
#[derive(Clone, Debug, Eq, PartialEq, Hash, Serialize, Deserialize)]
pub struct PickerItem {
    pub label: String,
    /// Shown dimmed after the label (a location, a kind).
    pub detail: String,
}

/// A floating list that filters as the user types (symbols, references, grep results).
#[derive(Clone, Debug, Eq, PartialEq, Hash, Serialize, Deserialize)]
pub struct PickerView {
    pub title: String,
    pub query: String,
    pub cursor_byte: u32,
    /// The rows around the selection; `offset` is the index of the first one.
    pub items: Vec<PickerItem>,
    pub offset: u32,
    pub selected: u32,
    pub total: u32,
    /// Results are still coming.
    pub loading: bool,
}

/// A floating box of text anchored at a buffer position (hover).
#[derive(Clone, Debug, Eq, PartialEq, Hash, Serialize, Deserialize)]
pub struct PopupView {
    pub anchor: TextPoint,
    pub lines: Vec<String>,
}

/// How a [`StatusIndicator`] is drawn.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum IndicatorLevel {
    Normal,
    Busy,
    Error,
}

/// A short piece of background state for the statusline (index progress, LSP state).
#[derive(Clone, Debug, Eq, PartialEq, Hash, Serialize, Deserialize)]
pub struct StatusIndicator {
    pub text: String,
    pub level: IndicatorLevel,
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
    pub title: Option<String>,
    pub line_ops: Vec<LinePatchOp>,
    pub selections: Vec<ViewSelection>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub prompt: Option<PromptView>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub status_message: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub picker: Option<PickerView>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub popup: Option<PopupView>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub indicators: Vec<StatusIndicator>,
    /// The document rejects edits (captured command output).
    #[serde(default)]
    pub read_only: bool,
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
    /// Asks a question of the index and language servers; answered by
    /// [`ServerMessage::QueryResult`] or [`ServerMessage::QueryError`] with the same `id`.
    Query {
        id: u64,
        query: Query,
    },
    /// Starts sending [`ServerMessage::Event`]s for these topics (replacing earlier ones).
    Subscribe {
        topics: Vec<Topic>,
    },
    /// Records a message from a tool or plugin in the server's message history.
    PostMessage {
        level: MessageLevel,
        source: String,
        text: String,
    },
    /// Streams a command capture into the server.
    Capture(CaptureEvent),
    /// Sends `method` with `params` to the language server for `path` (the plugin hook for
    /// completion, rename, code actions, formatting, …); answered by
    /// [`ServerMessage::LspResponse`].
    LspRequest {
        id: u64,
        path: String,
        method: String,
        params: serde_json::Value,
    },
    /// Applies edits to open buffers (opening them if needed) as one undo step each;
    /// answered by [`ServerMessage::EditsApplied`].
    ApplyEdits {
        id: u64,
        edits: Vec<FileEdits>,
    },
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
    QueryResult {
        id: u64,
        reply: QueryReply,
    },
    QueryError {
        id: u64,
        message: String,
    },
    Event(Box<Event>),
    LspResponse {
        id: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        result: Option<serde_json::Value>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        error: Option<String>,
    },
    EditsApplied {
        id: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        error: Option<String>,
    },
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
            Self::Query { id, query } => write!(f, "query #{id} {query:?}"),
            Self::Subscribe { topics } => write!(f, "subscribe {topics:?}"),
            Self::PostMessage {
                level,
                source,
                text,
            } => {
                write!(f, "post-message {level:?} {source} bytes={}", text.len())
            }
            Self::Capture(CaptureEvent::Start { id, .. }) => write!(f, "capture-start #{id}"),
            Self::Capture(CaptureEvent::Output { id, text }) => {
                write!(f, "capture-output #{id} bytes={}", text.len())
            }
            Self::Capture(CaptureEvent::End { id, exit_code }) => {
                write!(f, "capture-end #{id} exit={exit_code:?}")
            }
            Self::LspRequest {
                id, path, method, ..
            } => write!(f, "lsp-request #{id} {method} {path}"),
            Self::ApplyEdits { id, edits } => write!(f, "apply-edits #{id} files={}", edits.len()),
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
            Self::QueryResult { id, reply } => {
                let n = match reply {
                    QueryReply::Hits(v) => v.len(),
                    QueryReply::Deps(v) => v.len(),
                    QueryReply::Status(_) => 1,
                    QueryReply::Messages(v) => v.len(),
                };
                write!(f, "query-result #{id} items={n}")
            }
            Self::QueryError { id, message } => write!(f, "query-error #{id}: {message}"),
            Self::Event(e) => match e.as_ref() {
                Event::Message(m) => {
                    write!(f, "event message #{} {:?} {}", m.seq, m.level, m.source)
                }
                Event::Diagnostics { path, items } => {
                    write!(f, "event diagnostics {path} items={}", items.len())
                }
                Event::Capture(r) => write!(f, "event capture #{} exit={:?}", r.id, r.exit_code),
            },
            Self::LspResponse { id, error, .. } => match error {
                Some(e) => write!(f, "lsp-response #{id} error: {e}"),
                None => write!(f, "lsp-response #{id}"),
            },
            Self::EditsApplied { id, error } => match error {
                Some(e) => write!(f, "edits-applied #{id} error: {e}"),
                None => write!(f, "edits-applied #{id}"),
            },
        }
    }
}
