//! Wire protocol, normalized input events, and shared display-width/layout geometry
//! connecting Pilobolus's headless server and terminal/GUI view clients.

pub mod codec;
pub mod events;
pub mod input;
pub mod layout;
pub mod query;
pub mod view;
pub mod width;

pub use codec::{
    MAX_FRAME_BYTES, MemoryEndpoint, MessageReceiver, MessageSender, StreamEndpoint,
    WriterEndpoint, memory_transport_pair, read_frame, write_frame,
};
pub use events::{
    CaptureEvent, CaptureRecord, DiagnosticItem, Event, FileEdits, Severity, TextEdit, Topic,
};
pub use input::{
    InputEvent, KeyCode, KeyEvent, Mode, Modifiers, parse_key_binding, parse_key_notation,
};
pub use layout::{
    LayoutOptions, PlacedGrapheme, WrappedRow, byte_col_to_visual_pos,
    byte_col_to_visual_pos_with_tab, editor_rows, editor_rows_for, gutter_width, gutter_width_for,
    has_statusline, has_statusline_for, text_area_width, text_area_width_for, visual_row_count,
    visual_row_count_with_tab, wrap_line, wrap_line_with_tab,
};
pub use query::{
    CaptureStatusReport, DepRecord, DepsDirection, EditorMessage, IndexStatusReport,
    LspStatusReport, MessageLevel, NameMatch, Query, QueryHit, QueryReply, QueryTarget,
    ResultSource, StatusReport,
};
pub use view::{
    ClientConfigSpec, ClientMessage, DocumentId, IndicatorLevel, LinePatchOp, MarkKind, MarkSpan,
    PROTOCOL_VERSION, PickerItem, PickerView, PopupView, PromptView, SemanticSpan, ServerMessage,
    SpanKind, StatusIndicator, TextPoint, ThemeWireSpec, ViewDiff, ViewId, ViewSelection,
    ViewportSize, ViewportState, VisibleLine, WireCellStyle, WireColor,
};
pub use width::{
    TAB_WIDTH, grapheme_clusters, grapheme_display_width, grapheme_display_width_with_tab,
    is_zero_width_scalar, sanitize_grapheme_for_display, str_display_width,
    str_display_width_with_tab, tab_width_at,
};
