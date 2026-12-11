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
            .rgb => |rgb| .{ .rgb = rgb },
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

/// What each part of the screen looks like. The defaults only name ANSI palette entries, so
/// the editor follows the terminal's color scheme.
pub const Theme = struct {
    text: CellStyle = .{},
    gutter: CellStyle = fgOnly(8),
    gutter_active: CellStyle = .{ .fg = .{ .ansi = 7 }, .attrs = bold },
    eof_tilde: CellStyle = fgOnly(8),
    selection_primary: CellStyle = .{ .bg = .{ .ansi = 4 } },
    selection_secondary: CellStyle = .{ .bg = .{ .ansi = 8 } },
    cursor_secondary: CellStyle = .{ .attrs = .{ .reverse = true } },
    statusline: CellStyle = fgBg(15, 8, .none),
    statusline_normal: CellStyle = fgBg(0, 4, bold),
    statusline_select: CellStyle = fgBg(0, 5, bold),
    statusline_insert: CellStyle = fgBg(0, 2, bold),
    statusline_error: CellStyle = fgBg(15, 1, bold),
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
    picker: CellStyle = .{ .bg = .{ .ansi = 0 } },
    picker_border: CellStyle = fgBg(8, 0, .none),
    picker_selected: CellStyle = .{ .bg = .{ .ansi = 4 }, .attrs = bold },
    picker_detail: CellStyle = fgBg(8, 0, .none),
    popup: CellStyle = .{ .bg = .{ .ansi = 0 } },
    indicator_busy: CellStyle = fgBg(3, 8, .none),

    /// The default theme with the server's overrides laid over it. Every field of the wire
    /// spec names a field of `Theme`.
    pub fn fromWire(spec: view.ThemeWireSpec) Theme {
        var theme: Theme = .{};
        inline for (@typeInfo(view.ThemeWireSpec).@"struct".field_names) |name| {
            if (@field(spec, name)) |w| @field(theme, name) = @field(theme, name).applyWire(w);
        }
        return theme;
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
