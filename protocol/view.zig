//! The view protocol between the headless server and its clients: semantic, not a grid of
//! cells. Port of `crates/editor_protocol/src/view.rs`.

const std = @import("std");
const wire = @import("serde.zig");
const events = @import("events.zig");
const input = @import("input.zig");
const query = @import("query.zig");
const LayoutOptions = @import("layout.zig").LayoutOptions;

pub const protocol_version: u32 = 10;

pub const ViewId = enum(u64) { _ };
pub const DocumentId = enum(u64) { _ };

pub const ViewportSize = struct {
    width: u16,
    height: u16,
};

pub const TextPoint = struct {
    line: u32,
    column_byte: u32,

    /// Document order: by line, then by byte in the line.
    pub fn order(a: TextPoint, b: TextPoint) std.math.Order {
        return switch (std.math.order(a.line, b.line)) {
            .eq => std.math.order(a.column_byte, b.column_byte),
            else => |o| o,
        };
    }

    /// Whether `start <= p < end`.
    pub fn within(p: TextPoint, start: TextPoint, end: TextPoint) bool {
        return p.order(start) != .lt and p.order(end) == .lt;
    }
};

pub const ViewSelection = struct {
    start: TextPoint,
    end: TextPoint,
    cursor: TextPoint,
    is_primary: bool,
};

pub const SpanKind = enum {
    keyword,
    function,
    type,
    string,
    number,
    comment,
    constant,
    operator,
    variable,
    property,
    attribute,
    punctuation,
};

pub const WireColor = union(enum) {
    default,
    ansi: u8,
    ansi256: u8,
    rgb: [3]u8,
};

pub const WireCellStyle = struct {
    fg: ?WireColor = null,
    bg: ?WireColor = null,
    bold: ?bool = null,
    dim: ?bool = null,
    italic: ?bool = null,
    underline: ?bool = null,
    reverse: ?bool = null,

    pub const serde: wire.Options = .{ .skip_all_empty = true };
};

pub const ThemeWireSpec = struct {
    text: ?WireCellStyle = null,
    gutter: ?WireCellStyle = null,
    gutter_active: ?WireCellStyle = null,
    cell_selected: ?WireCellStyle = null,
    eof_tilde: ?WireCellStyle = null,
    selection_primary: ?WireCellStyle = null,
    selection_secondary: ?WireCellStyle = null,
    cursor_secondary: ?WireCellStyle = null,
    statusline: ?WireCellStyle = null,
    statusline_normal: ?WireCellStyle = null,
    statusline_select: ?WireCellStyle = null,
    statusline_insert: ?WireCellStyle = null,
    statusline_error: ?WireCellStyle = null,
    keyword: ?WireCellStyle = null,
    function: ?WireCellStyle = null,
    type_name: ?WireCellStyle = null,
    string: ?WireCellStyle = null,
    number: ?WireCellStyle = null,
    comment: ?WireCellStyle = null,
    constant: ?WireCellStyle = null,
    operator: ?WireCellStyle = null,
    variable: ?WireCellStyle = null,
    property: ?WireCellStyle = null,
    attribute: ?WireCellStyle = null,
    punctuation: ?WireCellStyle = null,
    /// The theme the styles above are laid over (`quiet` when null).
    preset: ?ThemePreset = null,
    /// Whether a line shows its diagnostic's message after its text.
    diagnostic_text: ?bool = null,
    cursorline: ?WireCellStyle = null,
    statusline_path: ?WireCellStyle = null,
    statusline_title: ?WireCellStyle = null,
    statusline_dirty: ?WireCellStyle = null,
    statusline_info: ?WireCellStyle = null,
    statusline_position: ?WireCellStyle = null,
    prompt: ?WireCellStyle = null,
    diagnostic_error: ?WireCellStyle = null,
    diagnostic_warning: ?WireCellStyle = null,
    diagnostic_info: ?WireCellStyle = null,
    diagnostic_hint: ?WireCellStyle = null,
    diagnostic_text_error: ?WireCellStyle = null,
    diagnostic_text_warning: ?WireCellStyle = null,
    diagnostic_text_info: ?WireCellStyle = null,
    diagnostic_text_hint: ?WireCellStyle = null,
    picker: ?WireCellStyle = null,
    picker_border: ?WireCellStyle = null,
    picker_title: ?WireCellStyle = null,
    picker_selected: ?WireCellStyle = null,
    picker_match: ?WireCellStyle = null,
    picker_dir: ?WireCellStyle = null,
    picker_detail: ?WireCellStyle = null,
    popup: ?WireCellStyle = null,
    popup_border: ?WireCellStyle = null,
    tab_bar: ?WireCellStyle = null,
    tab_active: ?WireCellStyle = null,
    tab_inactive: ?WireCellStyle = null,
    breadcrumb: ?WireCellStyle = null,
    indicator_busy: ?WireCellStyle = null,
    indicator_error: ?WireCellStyle = null,
    wrap_indicator: ?WireCellStyle = null,
    whitespace: ?WireCellStyle = null,
    ruler: ?WireCellStyle = null,

    pub const serde: wire.Options = .{ .skip_all_empty = true };
};

/// A built-in theme to start from.
pub const ThemePreset = enum {
    /// Filled statusline, pill-shaped mode, cursorline, tinted floats.
    quiet,
    /// The same layout with no filled surfaces: text on the terminal's background.
    bare,
    /// Light surfaces and the palette of Zed's One Light theme.
    zed,

    pub const serde: wire.Options = .{ .case = .lower };
};

/// Which of the configured themes the client uses (`theme.mode`). When null, the client
/// uses one static theme (`theme`).
pub const ThemeMode = enum {
    /// Always use `theme_light`.
    light,
    /// Always use `theme_dark`.
    dark,
    /// Follow the terminal's dark or light color scheme.
    system,

    pub const serde: wire.Options = .{ .case = .lower };
};

pub const ClientConfigSpec = struct {
    layout: LayoutOptions,
    syntax_colors: bool,
    theme: ThemeWireSpec,
    display: ?DisplaySpec = null,
    /// The environment variables plugins asked for (`permissions.client_env`): the client
    /// answers with `client_env`. Nothing else of its environment is sent.
    client_env: []const []const u8 = &.{},
    /// `theme.mode`: when set, the client selects the theme for the terminal's appearance
    /// (or the fixed `light`/`dark` choice) instead of always using `theme`.
    theme_mode: ?ThemeMode = null,
    /// `theme.light` / `theme.dark`: the themes for the two terminal appearances.
    theme_light: ?ThemeWireSpec = null,
    theme_dark: ?ThemeWireSpec = null,

    pub const default: ClientConfigSpec = .{
        .layout = .default,
        .syntax_colors = true,
        .theme = .{},
    };

    pub const serde: wire.Options = .{ .skip_if_empty = &.{ "display", "client_env", "theme_mode", "theme_light", "theme_dark" } };
};

pub const PromptView = struct {
    /// What the prompt is for: `:`, `/`, `?`, `select:`, `split:`.
    prefix: []const u8,
    input: []const u8,
    cursor_byte: u32,
    /// What the input could complete to (command names after `:`), best first.
    completions: []const PickerItem = &.{},
    /// The completion `Tab` last put in the input, while cycling through them.
    completion_selected: ?u32 = null,

    pub const serde: wire.Options = .{ .skip_if_empty = &.{ "completions", "completion_selected" } };
};

pub const SemanticSpan = struct {
    start_byte: u32,
    end_byte: u32,
    kind: SpanKind,
};

pub const MarkKind = union(enum) {
    diagnostic: events.Severity,

    pub const serde: wire.Options = .{ .case = .snake };
};

pub const MarkSpan = struct {
    start_byte: u32,
    end_byte: u32,
    kind: MarkKind,
};

/// The diagnostic a line shows after its text: the most severe one that starts on it.
pub const LineDiagnostic = struct {
    severity: events.Severity,
    message: []const u8,
};

/// How a block line is drawn.
pub const BlockStyle = enum {
    normal,
    muted,
    @"error",
    /// The bottom edge of the cell above (no text).
    frame,

    pub const serde: wire.Options = .{ .case = .lower };
};

/// What a line is in a document shown as cells.
pub const CellLine = struct {
    part: Part,
    /// The line's number in its cell (of a body line).
    number: u32 = 0,

    pub const Part = enum {
        /// The top edge; the line's text is the cell's label, not the document's.
        head,
        body,
        /// Between two cells.
        gap,

        pub const serde: wire.Options = .{ .case = .lower };
    };
};

/// A virtual row under a document line (cell output and the like): shown, never part of
/// the text, and the cursor passes over it.
pub const BlockLine = struct {
    text: []const u8,
    style: BlockStyle = .normal,
    /// Row `row` of an image drawn over the block's rows (`ServerMessage.block_image`); the
    /// row has no text then.
    image: ?BlockImage = null,

    pub const serde: wire.Options = .{ .skip_if_empty = &.{"image"} };
};

/// An image a block shows in `rows` rows of `cols` columns from the text's left edge,
/// fitted to them without stretching. Rows of a terminal that draws no images
/// (`ClientMessage.graphics`) get the block's text for it instead.
pub const BlockImage = struct {
    /// Names the image in `ServerMessage.block_image`, unique on the server.
    id: u64,
    row: u16,
    rows: u16,
    cols: u16,
};

pub const VisibleLine = struct {
    text: []const u8,
    spans: []const SemanticSpan,
    marks: []const MarkSpan = &.{},
    gutter: ?events.Severity = null,
    diagnostic: ?LineDiagnostic = null,
    /// Rows drawn under the line's own.
    below: []const BlockLine = &.{},
    /// Set on every line of a document shown as cells.
    cell: ?CellLine = null,

    pub const serde: wire.Options = .{ .skip_if_empty = &.{ "marks", "gutter", "diagnostic", "below", "cell" } };
};

/// How many diagnostics of each severity the whole document has.
pub const DiagnosticCounts = struct {
    errors: u32 = 0,
    warnings: u32 = 0,
    info: u32 = 0,
    hints: u32 = 0,
};

/// The icon drawn before a picker item's label. A theme supplies its glyph (one or two
/// terminal cells) and foreground color; an icon without a color takes the row's.
pub const PickerIcon = struct {
    glyph: []const u8,
    color: ?WireColor = null,

    pub const serde: wire.Options = .{ .skip_if_empty = &.{"color"} };
};

pub const PickerItem = struct {
    label: []const u8,
    detail: []const u8,
    /// Null when the item has no icon or no icon theme is active.
    icon: ?PickerIcon = null,

    pub const serde: wire.Options = .{ .skip_if_empty = &.{"icon"} };
};

pub const PickerView = struct {
    title: []const u8,
    query: []const u8,
    cursor_byte: u32,
    items: []const PickerItem,
    offset: u32,
    selected: u32,
    total: u32,
    /// Rows the list takes, whatever `items` holds: the box keeps its shape as the query
    /// filters. Null (left out, as older servers do) sizes the list by `items`.
    rows: ?u32 = null,
    loading: bool,
    /// What the selected item points at. Empty, not null, when previews are on but there is
    /// nothing to show (no match, still loading), so the box keeps its shape.
    preview: ?PickerPreview = null,

    pub const serde: wire.Options = .{ .skip_if_empty = &.{ "rows", "preview" } };
};

/// Lines of the file (or buffer) a picker item points at, around the place it names.
pub const PickerPreview = struct {
    /// The 0-based line number of `lines[0]`.
    first_line: u32 = 0,
    lines: []const []const u8 = &.{},
    /// Syntax spans for each line, parallel to `lines`; empty when there is nothing
    /// highlighted.
    spans: []const []const SemanticSpan = &.{},
    /// The index in `lines` of the line the item points at.
    focus: ?u32 = null,
    /// Said instead of lines when there are none to show (a binary file, an unreadable one).
    message: ?[]const u8 = null,

    pub const serde: wire.Options = .{ .skip_if_empty = &.{ "focus", "message", "spans" } };
};

pub const PopupView = struct {
    anchor: TextPoint,
    lines: []const []const u8,
    /// Syntax spans per line, parallel to `lines`; empty when nothing is highlighted.
    spans: []const []const SemanticSpan = &.{},

    pub const serde: wire.Options = .{ .skip_if_empty = &.{"spans"} };
};

/// One key the waiting key sequence can continue with, and what it does.
pub const KeyHint = struct {
    /// In key notation, without the brackets of a plain named key (`f`, `space`, `<C-s>`).
    key: []const u8,
    label: []const u8,
};

/// What the next key can do while a key sequence waits (after space).
pub const KeyHintsView = struct {
    /// The keys typed so far.
    title: []const u8,
    hints: []const KeyHint,
};

/// One completion entry: its label, signature and documentation.
pub const CompletionItem = struct {
    label: []const u8,
    detail: []const u8 = "",
    documentation: []const u8 = "",
};

/// The code completion menu anchored at the cursor.
pub const CompletionView = struct {
    anchor: TextPoint,
    items: []const CompletionItem,
    selected: u32 = 0,
};

/// A tab in the top strip.
pub const TabView = struct {
    title: []const u8,
    active: bool,
    dirty: bool = false,
};

pub const IndicatorLevel = enum {
    normal,
    busy,
    @"error",

    pub const serde: wire.Options = .{ .case = .lower };
};

pub const StatusIndicator = struct {
    text: []const u8,
    level: IndicatorLevel,
};

pub const LinePatchOp = union(enum) {
    splice: struct {
        index: u32,
        delete_count: u32,
        insert: []const VisibleLine,
    },
};

pub const ViewportState = struct {
    top_line: u32,
    sub_line_row_offset: u16,
    total_lines: u32,
    size: ViewportSize,
    /// The document's tab width, when it is not the layout's.
    tab_width: ?u8 = null,
    /// Set when the document's lines do not wrap: the columns scrolled off to the left.
    left_col: ?u32 = null,
    /// Columns (1-based) the document draws a ruler at.
    rulers: []const u16 = &.{},

    pub const serde: wire.Options = .{ .skip_if_empty = &.{ "tab_width", "left_col", "rulers" } };
};

/// How the client draws text, beyond the layout: each field is left out (and means off)
/// unless set.
pub const DisplaySpec = struct {
    /// Drawn at the start of a wrapped line's continuation rows.
    wrap_indicator: ?[]const u8 = null,
    /// Drawn in the first cell of a tab.
    whitespace_tab: ?[]const u8 = null,
    /// Drawn for each space.
    whitespace_space: ?[]const u8 = null,
    /// Drawn for each space or tab after a line's last other character.
    whitespace_trailing: ?[]const u8 = null,
    /// Drawn after a line's last character.
    whitespace_eol: ?[]const u8 = null,
    /// Report mouse clicks and the wheel.
    mouse: ?bool = null,

    pub const serde: wire.Options = .{ .skip_all_empty = true };
};

pub const ViewDiff = struct {
    view_id: ViewId,
    document_id: DocumentId,
    revision: u64,
    ack_seq: u64,
    is_full: bool,
    viewport: ViewportState,
    mode: input.Mode,
    dirty: bool,
    title: ?[]const u8,
    line_ops: []const LinePatchOp,
    selections: []const ViewSelection,
    prompt: ?PromptView = null,
    status_message: ?[]const u8 = null,
    picker: ?PickerView = null,
    popup: ?PopupView = null,
    completion: ?CompletionView = null,
    key_hints: ?KeyHintsView = null,
    tabs: []const TabView = &.{},
    breadcrumb: ?[]const u8 = null,
    indicators: []const StatusIndicator = &.{},
    read_only: bool = false,
    /// The document's diagnostic counts; null when it has none.
    diagnostics: ?DiagnosticCounts = null,
    /// The name of the plugin mode on top of normal mode.
    mode_label: ?[]const u8 = null,
    /// The lines that mode acts on, highlighted like the cursor's.
    section: ?LineRange = null,
    /// Set when the view's keys give `Ctrl+S` a meaning of their own (Emacs search), so the
    /// client sends it as a key instead of saving.
    ctrl_s_is_key: ?bool = null,

    pub const serde: wire.Options = .{
        .skip_if_empty = &.{ "ctrl_s_is_key", "mode_label", "section", "prompt", "status_message", "picker", "popup", "completion", "key_hints", "tabs", "breadcrumb", "indicators", "diagnostics" },
    };
};

/// A picture a plugin shows beside the text (`ui.show_image`). The client gives it the right
/// part of the terminal, draws it with the kitty graphics protocol, and tells the server the
/// size left for the view.
pub const ImageView = struct {
    /// The PNG file, base64-encoded.
    png_base64: []const u8,
    /// The share of the terminal's columns it takes, in percent (10 to 90).
    width_percent: u8 = 50,
};

/// Lines `start` to `end`, both included.
pub const LineRange = struct { start: u32, end: u32 };

pub const EnvVar = struct { name: []const u8, value: []const u8 };

pub const ClientMessage = union(enum) {
    hello: struct { protocol_version: u32, client_name: []const u8 },
    attach_view: struct {
        document: ?[]const u8,
        size: ViewportSize,
        /// Start on this open document id instead of opening a path (used for virtual buffers
        /// opened in a split pane).
        document_id: ?DocumentId = null,
        /// Start on this view's buffer, cursor and scroll position (a split) when `document`
        /// is null.
        beside: ?ViewId = null,
        /// Show the picker or popup of this view instead of a document, and take its input.
        /// The view is detached when that closes.
        float_of: ?ViewId = null,
        /// Show the image beside this view (`ServerMessage.image`), filling the terminal,
        /// instead of a document. The view is detached when the image goes away.
        image_of: ?ViewId = null,

        pub const serde: wire.Options = .{ .skip_if_empty = &.{ "document_id", "beside", "float_of", "image_of" } };
    },
    /// What `ClientConfigSpec.client_env` asked for, as far as it is set.
    client_env: struct { view_id: ViewId, vars: []const EnvVar },
    /// Whether the client's terminal draws images (kitty graphics protocol). Until it says,
    /// the server takes it that it does.
    graphics: struct { view_id: ViewId, supported: bool },
    input: struct { view_id: ViewId, seq: u64, event: input.InputEvent },
    resize: struct { view_id: ViewId, size: ViewportSize },
    request_full_sync: struct { view_id: ViewId },
    save: struct { view_id: ViewId },
    detach_view: struct { view_id: ViewId },
    shutdown,
    query: struct { id: u64, query: query.Query },
    subscribe: struct { topics: []const events.Topic },
    post_message: struct { level: query.MessageLevel, source: []const u8, text: []const u8 },
    capture: events.CaptureEvent,
    lsp_request: struct { id: u64, path: []const u8, method: []const u8, params: std.json.Value },
};

pub const ServerMessage = union(enum) {
    welcome: struct { protocol_version: u32 },
    client_config: ClientConfigSpec,
    view_attached: struct { view_id: ViewId, document_id: DocumentId },
    view_detached: struct { view_id: ViewId },
    view_update: ViewDiff,
    saved: struct { document_id: DocumentId },
    @"error": struct { view_id: ?ViewId, message: []const u8 },
    shutdown_ack,
    query_result: struct { id: u64, reply: query.QueryReply },
    query_error: struct { id: u64, message: []const u8 },
    event: events.Event,
    /// Put `text` on the system clipboard (the client writes OSC 52 to its terminal).
    set_clipboard: struct { text: []const u8 },
    /// Leave this server for the one reached through `command` (its stdin and stdout carry
    /// the protocol, as `pb proxy` does), and attach to `document` there. Sent for a plugin's
    /// `editor.reconnect`.
    reconnect: struct {
        command: []const []const u8,
        document: ?[]const u8 = null,

        pub const serde: wire.Options = .{ .skip_if_empty = &.{"document"} };
    },
    /// Show `image` beside the view's text, in place of the one shown; null takes it away.
    image: struct {
        view_id: ViewId,
        image: ?ImageView = null,

        pub const serde: wire.Options = .{ .skip_if_empty = &.{"image"} };
    },
    /// The PNG of a block's image (`BlockImage.id`), sent to a view once, before or after the
    /// first update that shows it. Null: it is gone, and the client may forget it.
    block_image: struct {
        view_id: ViewId,
        id: u64,
        png_base64: ?[]const u8 = null,

        pub const serde: wire.Options = .{ .skip_if_empty = &.{"png_base64"} };
    },
    lsp_response: struct {
        id: u64,
        result: ?std.json.Value = null,
        @"error": ?[]const u8 = null,

        pub const serde: wire.Options = .{ .skip_all_empty = true };
    },
};
