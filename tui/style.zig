//! Cell styles, cursor shapes, and the theme, whose defaults use the terminal's own ANSI
//! palette. Port of `crates/editor_tui/src/style.rs`.

const std = @import("std");
const protocol = @import("../protocol/root.zig");
const view = protocol.view;
const Severity = protocol.events.Severity;

/// A terminal color: the terminal's default, an index into its palette, or 24-bit RGB.
pub const Color = union(enum) {
    default,
    /// 0..=15: the 8 standard colors, then their bright variants.
    ansi: u8,
    ansi256: u8,
    rgb: [3]u8,

    pub fn fromWire(c: view.WireColor) Color {
        return switch (c) {
            .default => .default,
            .ansi => |n| .{ .ansi = n },
            .ansi256 => |n| .{ .ansi256 = n },
            .rgb => |v| .{ .rgb = v },
        };
    }
};

pub const CellAttrs = packed struct(u8) {
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    underline: bool = false,
    reverse: bool = false,
    _: u3 = 0,

    pub const none: CellAttrs = .{};

    pub fn bits(a: CellAttrs) u8 {
        return @bitCast(a);
    }

    pub fn @"union"(a: CellAttrs, b: CellAttrs) CellAttrs {
        return @bitCast(a.bits() | b.bits());
    }

    pub fn without(a: CellAttrs, b: CellAttrs) CellAttrs {
        return @bitCast(a.bits() & ~b.bits());
    }
};

/// Everything about how a cell looks except its text.
pub const CellStyle = struct {
    fg: Color = .default,
    bg: Color = .default,
    attrs: CellAttrs = .none,

    pub fn eql(a: CellStyle, b: CellStyle) bool {
        return std.meta.eql(a, b);
    }

    /// `self` with the parts `wire` sets replaced; an attribute set to `false` is cleared.
    pub fn applyWire(self: CellStyle, wire: view.WireCellStyle) CellStyle {
        var out = self;
        if (wire.fg) |c| out.fg = .fromWire(c);
        if (wire.bg) |c| out.bg = .fromWire(c);
        inline for (.{ "bold", "dim", "italic", "underline", "reverse" }) |name| {
            if (@field(wire, name)) |on| @field(out.attrs, name) = on;
        }
        return out;
    }
};

fn fgOnly(n: u8) CellStyle {
    return .{ .fg = .{ .ansi = n } };
}

fn fgBg(f: u8, b: u8, attrs: CellAttrs) CellStyle {
    return .{ .fg = .{ .ansi = f }, .bg = .{ .ansi = b }, .attrs = attrs };
}

fn rgb(r: u8, g: u8, b: u8) Color {
    return .{ .rgb = .{ r, g, b } };
}

/// The terminal hardware cursor's shape (`DECSCUSR`).
pub const CursorShape = enum {
    block,
    bar,
    underline,

    /// The name Rust's `Debug` prints, as `framed_snapshot` shows it.
    pub fn debugName(s: CursorShape) []const u8 {
        return switch (s) {
            .block => "Block",
            .bar => "Bar",
            .underline => "Underline",
        };
    }
};

const bold: CellAttrs = .{ .bold = true };
const underlined: CellAttrs = .{ .underline = true };
const italic: CellAttrs = .{ .italic = true };

/// What each part of the screen looks like. The defaults only name ANSI palette entries, so
/// the editor follows the terminal's color scheme.
///
/// The chrome styles (`statusline_*`, `picker_*`, `popup_border`, `prompt`, `cursorline`,
/// `diagnostic_text_*`) are laid over the surface they sit on with `over`: a color left at
/// `default` shows the surface's.
pub const Theme = struct {
    text: CellStyle = .{},
    gutter: CellStyle = fgOnly(8),
    gutter_active: CellStyle = .{ .attrs = bold },
    /// The frame of the cells a plugin mode acts on (`CELL`), in the color that names it.
    cell_selected: CellStyle = .{ .fg = .{ .ansi = 5 }, .attrs = bold },
    eof_tilde: CellStyle = fgOnly(8),
    cursorline: CellStyle = .{ .bg = .{ .ansi = 0 } },
    selection_primary: CellStyle = .{ .bg = .{ .ansi = 4 } },
    selection_secondary: CellStyle = .{ .bg = .{ .ansi = 8 } },
    cursor_secondary: CellStyle = .{ .attrs = .{ .reverse = true } },
    statusline: CellStyle = .{ .fg = .{ .ansi = 7 }, .bg = .{ .ansi = 0 } },
    statusline_normal: CellStyle = fgBg(0, 4, bold),
    statusline_select: CellStyle = fgBg(0, 5, bold),
    statusline_insert: CellStyle = fgBg(0, 2, bold),
    statusline_error: CellStyle = .{ .fg = .{ .ansi = 1 }, .attrs = bold },
    statusline_path: CellStyle = fgOnly(8),
    statusline_title: CellStyle = .{ .attrs = bold },
    statusline_dirty: CellStyle = fgOnly(3),
    statusline_info: CellStyle = fgOnly(8),
    statusline_position: CellStyle = .{},
    prompt: CellStyle = .{ .fg = .{ .ansi = 4 }, .attrs = bold },
    keyword: CellStyle = fgOnly(5),
    function: CellStyle = fgOnly(4),
    type_name: CellStyle = fgOnly(3),
    string: CellStyle = fgOnly(2),
    number: CellStyle = fgOnly(6),
    comment: CellStyle = .{ .fg = .{ .ansi = 8 }, .attrs = .{ .italic = true } },
    constant: CellStyle = fgOnly(6),
    operator: CellStyle = .{},
    variable: CellStyle = .{},
    property: CellStyle = fgOnly(6),
    attribute: CellStyle = fgOnly(3),
    punctuation: CellStyle = .{},
    diagnostic_error: CellStyle = .{ .fg = .{ .ansi = 1 }, .attrs = underlined },
    diagnostic_warning: CellStyle = .{ .fg = .{ .ansi = 3 }, .attrs = underlined },
    diagnostic_info: CellStyle = .{ .fg = .{ .ansi = 4 }, .attrs = underlined },
    diagnostic_hint: CellStyle = .{ .fg = .{ .ansi = 6 }, .attrs = underlined },
    diagnostic_text_error: CellStyle = .{ .fg = .{ .ansi = 1 }, .attrs = italic },
    diagnostic_text_warning: CellStyle = .{ .fg = .{ .ansi = 3 }, .attrs = italic },
    diagnostic_text_info: CellStyle = .{ .fg = .{ .ansi = 4 }, .attrs = italic },
    diagnostic_text_hint: CellStyle = .{ .fg = .{ .ansi = 6 }, .attrs = italic },
    picker: CellStyle = .{ .bg = .{ .ansi = 0 } },
    picker_border: CellStyle = fgOnly(8),
    picker_title: CellStyle = .{ .attrs = bold },
    picker_selected: CellStyle = .{ .bg = .{ .ansi = 8 }, .attrs = bold },
    picker_match: CellStyle = .{ .fg = .{ .ansi = 4 }, .attrs = bold },
    picker_dir: CellStyle = fgOnly(8),
    picker_detail: CellStyle = fgOnly(8),
    popup: CellStyle = .{ .bg = .{ .ansi = 0 } },
    popup_border: CellStyle = fgOnly(8),
    tab_bar: CellStyle = .{ .fg = .{ .ansi = 7 }, .bg = .{ .ansi = 0 } },
    tab_active: CellStyle = .{ .fg = .{ .ansi = 0 }, .bg = .{ .ansi = 7 }, .attrs = bold },
    tab_inactive: CellStyle = fgOnly(8),
    breadcrumb: CellStyle = fgOnly(8),
    indicator_busy: CellStyle = fgOnly(3),
    indicator_error: CellStyle = fgOnly(1),
    /// The wrap indicator, laid over the line's surface.
    wrap_indicator: CellStyle = fgOnly(8),
    /// Shown whitespace (`ui.whitespace`), laid over the text's style.
    whitespace: CellStyle = fgOnly(8),
    /// A ruler column, laid over whatever is in it.
    ruler: CellStyle = .{ .bg = .{ .ansi = 0 } },
    /// Whether a line shows its diagnostic's message after its text.
    diagnostic_text: bool = true,

    /// Quiet's layout with no filled surfaces: the statusline, floats and the current line
    /// sit on the terminal's own background, the mode is colored text, and lines keep only
    /// their gutter sign and underline for diagnostics.
    pub const bare: Theme = .{
        .cursorline = .{},
        .statusline = .{},
        .statusline_normal = .{ .fg = .{ .ansi = 4 }, .attrs = bold },
        .statusline_select = .{ .fg = .{ .ansi = 5 }, .attrs = bold },
        .statusline_insert = .{ .fg = .{ .ansi = 2 }, .attrs = bold },
        .picker = .{},
        .picker_selected = .{ .attrs = bold },
        .popup = .{},
        .tab_bar = .{},
        .tab_active = .{ .attrs = bold },
        .tab_inactive = .{},
        .breadcrumb = .{},
        .ruler = .{ .fg = .{ .ansi = 8 }, .attrs = underlined },
        .diagnostic_text = false,
    };

    /// Zed's One Light look: a near-white editor, light gray tabs and completion panes, and
    /// the One Light syntax colors.
    pub const zed: Theme = .{
        .text = .{ .fg = rgb(0x24, 0x25, 0x29), .bg = rgb(0xfa, 0xfa, 0xfa) },
        .gutter = .{ .fg = rgb(0x9a, 0x9b, 0xa0) },
        .gutter_active = .{ .fg = rgb(0x24, 0x25, 0x29), .attrs = bold },
        .cell_selected = .{ .fg = rgb(0xa2, 0x4b, 0xa7), .attrs = bold },
        .eof_tilde = .{ .fg = rgb(0xc4, 0xc5, 0xc9) },
        .cursorline = .{ .bg = rgb(0xef, 0xef, 0xf0) },
        .selection_primary = .{ .fg = rgb(0x24, 0x25, 0x29), .bg = rgb(0xcf, 0xe0, 0xff) },
        .selection_secondary = .{ .bg = rgb(0xdd, 0xdd, 0xe0) },
        .cursor_secondary = .{ .attrs = .{ .reverse = true } },
        .statusline = .{ .fg = rgb(0x5e, 0x5e, 0x61), .bg = rgb(0xfa, 0xfa, 0xfa) },
        .statusline_normal = .{ .fg = rgb(0x5c, 0x79, 0xdd), .attrs = bold },
        .statusline_select = .{ .fg = rgb(0xa2, 0x4b, 0xa7), .attrs = bold },
        .statusline_insert = .{ .fg = rgb(0x3c, 0x82, 0xb4), .attrs = bold },
        .statusline_error = .{ .fg = rgb(0xd0, 0x62, 0x53), .attrs = bold },
        .statusline_path = .{ .fg = rgb(0x9a, 0x9b, 0xa0) },
        .statusline_title = .{ .fg = rgb(0x24, 0x25, 0x29), .attrs = bold },
        .statusline_dirty = .{ .fg = rgb(0xa3, 0x88, 0x2f) },
        .statusline_info = .{ .fg = rgb(0x9a, 0x9b, 0xa0) },
        .statusline_position = .{ .fg = rgb(0x5e, 0x5e, 0x61) },
        .prompt = .{ .fg = rgb(0x5c, 0x79, 0xdd), .attrs = bold },
        .keyword = .{ .fg = rgb(0xa2, 0x4b, 0xa7) },
        .function = .{ .fg = rgb(0x5c, 0x79, 0xdd) },
        .type_name = .{ .fg = rgb(0x3c, 0x82, 0xb4) },
        .string = .{ .fg = rgb(0x4d, 0x8c, 0x3f) },
        .number = .{ .fg = rgb(0xb4, 0x99, 0x50) },
        .comment = .{ .fg = rgb(0x7c, 0x7e, 0x85) },
        .constant = .{ .fg = rgb(0xb4, 0x99, 0x50) },
        .operator = .{ .fg = rgb(0x5e, 0x5e, 0x61) },
        .variable = .{ .fg = rgb(0xd0, 0x62, 0x53) },
        .property = .{ .fg = rgb(0xd0, 0x62, 0x53) },
        .attribute = .{ .fg = rgb(0xa3, 0x88, 0x2f) },
        .punctuation = .{ .fg = rgb(0x5e, 0x5e, 0x61) },
        .diagnostic_error = .{ .fg = rgb(0xd0, 0x62, 0x53), .attrs = underlined },
        .diagnostic_warning = .{ .fg = rgb(0xa3, 0x88, 0x2f), .attrs = underlined },
        .diagnostic_info = .{ .fg = rgb(0x5c, 0x79, 0xdd), .attrs = underlined },
        .diagnostic_hint = .{ .fg = rgb(0x7c, 0x7e, 0x85), .attrs = underlined },
        .diagnostic_text_error = .{ .fg = rgb(0xd0, 0x62, 0x53), .bg = rgb(0xfa, 0xee, 0xec) },
        .diagnostic_text_warning = .{ .fg = rgb(0xa3, 0x88, 0x2f), .bg = rgb(0xfa, 0xf2, 0xe7) },
        .diagnostic_text_info = .{ .fg = rgb(0x5c, 0x79, 0xdd), .bg = rgb(0xec, 0xf1, 0xfb) },
        .diagnostic_text_hint = .{ .fg = rgb(0x7c, 0x7e, 0x85), .bg = rgb(0xef, 0xef, 0xf1) },
        .picker = .{ .fg = rgb(0x24, 0x25, 0x29), .bg = rgb(0xeb, 0xeb, 0xec) },
        .picker_border = .{ .fg = rgb(0xd0, 0xd1, 0xd3) },
        .picker_title = .{ .fg = rgb(0x2b, 0x2c, 0x30), .attrs = bold },
        .picker_selected = .{ .bg = rgb(0xca, 0xca, 0xca) },
        .picker_match = .{ .fg = rgb(0x5c, 0x79, 0xdd) },
        .picker_dir = .{ .fg = rgb(0x6e, 0x6e, 0x70) },
        .picker_detail = .{ .fg = rgb(0x6e, 0x6e, 0x70) },
        .popup = .{ .fg = rgb(0x2b, 0x2c, 0x30), .bg = rgb(0xeb, 0xeb, 0xec) },
        .popup_border = .{ .fg = rgb(0xd0, 0xd1, 0xd3) },
        .tab_bar = .{ .fg = rgb(0x6e, 0x6e, 0x70), .bg = rgb(0xeb, 0xeb, 0xec) },
        .tab_active = .{ .fg = rgb(0x2b, 0x2c, 0x30), .bg = rgb(0xfa, 0xfa, 0xfa) },
        .tab_inactive = .{ .fg = rgb(0x6e, 0x6e, 0x70), .bg = rgb(0xeb, 0xeb, 0xec) },
        .breadcrumb = .{ .fg = rgb(0x5e, 0x5e, 0x61), .bg = rgb(0xfa, 0xfa, 0xfa) },
        .indicator_busy = .{ .fg = rgb(0xa3, 0x88, 0x2f) },
        .indicator_error = .{ .fg = rgb(0xd0, 0x62, 0x53) },
        .wrap_indicator = .{ .fg = rgb(0xc4, 0xc5, 0xc9) },
        .whitespace = .{ .fg = rgb(0xc4, 0xc5, 0xc9) },
        .ruler = .{ .bg = rgb(0xef, 0xef, 0xf0) },
    };

    /// The preset the server names (Quiet by default) with its overrides laid over it.
    pub fn fromWire(spec: view.ThemeWireSpec) Theme {
        var theme: Theme = switch (spec.preset orelse .quiet) {
            .quiet => .{},
            .bare => bare,
            .zed => zed,
        };
        if (spec.diagnostic_text) |on| theme.diagnostic_text = on;
        inline for (@typeInfo(Theme).@"struct".field_names) |name| {
            if (@TypeOf(@field(theme, name)) != CellStyle) continue;
            if (@field(spec, name)) |w| @field(theme, name) = @field(theme, name).applyWire(w);
        }
        return theme;
    }

    /// `top` laid over `base`: `top`'s colors where they are set, `base`'s where they are
    /// `default`, and the attributes of both.
    pub fn over(base: CellStyle, top: CellStyle) CellStyle {
        return .{
            .fg = if (top.fg == .default) base.fg else top.fg,
            .bg = if (top.bg == .default) base.bg else top.bg,
            .attrs = base.attrs.@"union"(top.attrs),
        };
    }

    /// The style of the message a diagnostic of `severity` shows after its line.
    pub fn diagnosticText(t: *const Theme, severity: Severity) CellStyle {
        return switch (severity) {
            .@"error" => t.diagnostic_text_error,
            .warning => t.diagnostic_text_warning,
            .info => t.diagnostic_text_info,
            .hint => t.diagnostic_text_hint,
        };
    }

    /// What a diagnostic of `severity` lays over a cell: its color and an underline.
    pub fn diagnostic(t: *const Theme, severity: Severity) CellStyle {
        return switch (severity) {
            .@"error" => t.diagnostic_error,
            .warning => t.diagnostic_warning,
            .info => t.diagnostic_info,
            .hint => t.diagnostic_hint,
        };
    }

    /// The style for a syntax span of `kind`; `null` when syntax colors are off.
    pub fn styleForSpan(t: *const Theme, kind: view.SpanKind, syntax_colors: bool) ?CellStyle {
        if (!syntax_colors) return null;
        return switch (kind) {
            .keyword => t.keyword,
            .function => t.function,
            .type => t.type_name,
            .string => t.string,
            .number => t.number,
            .comment => t.comment,
            .constant => t.constant,
            .operator => t.operator,
            .variable => t.variable,
            .property => t.property,
            .attribute => t.attribute,
            .punctuation => t.punctuation,
        };
    }
};

const testing = std.testing;

test "the bare preset drops the fills and keeps the layout" {
    const t: Theme = .fromWire(.{ .preset = .bare, .keyword = .{ .fg = .{ .ansi = 2 } } });
    try testing.expectEqual(Color.default, t.statusline.bg);
    try testing.expectEqual(Color.default, t.statusline_normal.bg);
    try testing.expect(!t.diagnostic_text);
    try testing.expectEqual(Color{ .ansi = 2 }, t.keyword.fg);
    try testing.expect((Theme{}).diagnostic_text);
}

test "a chrome style shows its surface where its colors are default" {
    const bar: CellStyle = .{ .fg = .{ .ansi = 7 }, .bg = .{ .ansi = 0 } };
    const st = Theme.over(bar, .{ .fg = .{ .ansi = 3 }, .attrs = bold });
    try testing.expectEqual(CellStyle{ .fg = .{ .ansi = 3 }, .bg = .{ .ansi = 0 }, .attrs = bold }, st);
}

test "wire overrides set and clear attributes and leave the rest" {
    const t: Theme = .fromWire(.{
        .gutter_active = .{ .bold = false, .italic = true, .fg = .{ .rgb = .{ 1, 2, 3 } } },
    });
    try testing.expectEqual(CellStyle{ .fg = .{ .rgb = .{ 1, 2, 3 } }, .attrs = .{ .italic = true } }, t.gutter_active);
    try testing.expectEqual((Theme{}).gutter, t.gutter);
}

test "syntax colors can be switched off" {
    const t: Theme = .{};
    try testing.expectEqual(t.type_name, t.styleForSpan(.type, true).?);
    try testing.expectEqual(null, t.styleForSpan(.keyword, false));
}
