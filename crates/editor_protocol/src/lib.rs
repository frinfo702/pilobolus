//! Wire protocol, normalized input events, and shared display-width/layout geometry
//! connecting Galaxy Editor's headless server and terminal/GUI view clients.

pub mod codec;
pub mod input;
pub mod layout;
pub mod view;
pub mod width;

pub use codec::{
    MAX_FRAME_BYTES, MemoryEndpoint, MessageReceiver, MessageSender, StreamEndpoint,
    WriterEndpoint, memory_transport_pair, read_frame, write_frame,
};
pub use input::{InputEvent, KeyCode, KeyEvent, Mode, Modifiers, parse_key_notation};
pub use layout::{
    PlacedGrapheme, WrappedRow, byte_col_to_visual_pos, editor_rows, gutter_width, has_statusline,
    text_area_width, visual_row_count, wrap_line,
};
pub use view::{
    ClientMessage, DocumentId, LinePatchOp, PROTOCOL_VERSION, SemanticSpan, ServerMessage,
    SpanKind, TextPoint, ViewDiff, ViewId, ViewSelection, ViewportSize, ViewportState, VisibleLine,
};
pub use width::{
    TAB_WIDTH, grapheme_clusters, grapheme_display_width, is_zero_width_scalar,
    sanitize_grapheme_for_display, str_display_width, tab_width_at,
};
