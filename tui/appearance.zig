//! Whether the terminal is dark or light.
//!
//! The client asks with `OSC 11 ; ? ST` (the background color, which nearly every terminal
//! answers) and with `CSI ? 996 n` (DEC mode 2031's dark/light report). `CSI ? 2031 h`
//! subscribes to the report, so a terminal that changes between dark and light tells the
//! client again without polling. Terminals that answer neither fall back to `COLORFGBG`.

const std = @import("std");

pub const Appearance = enum { dark, light };

/// Sent to a terminal when `theme.mode = "system"`.
///
/// - `CSI ? 2031 h` enables unsolicited color-scheme reports (Contour's extension, also
///   implemented by Ghostty, kitty, foot, VTE, tmux and iTerm2).
/// - `CSI ? 996 n` asks for the current scheme (`CSI ? 997 ; 1 n` is dark, `; 2 n` light).
/// - `OSC 11 ; ? ST` asks for the background color, which xterm, Alacritty, WezTerm,
///   Terminal.app and most others answer as `OSC 11 ; rgb:RRRR/GGGG/BBBB ST`.
pub const query = "\x1b[?2031h\x1b[?996n\x1b]11;?\x1b\\";

/// Rec. 601 luma at or above this is a light background.
const light_luma = 128;

/// Whether an sRGB background color is light or dark, by its perceived brightness.
pub fn fromRgb(rgb: [3]u8) Appearance {
    const luma: u32 = 299 * @as(u32, rgb[0]) + 587 * @as(u32, rgb[1]) + 114 * @as(u32, rgb[2]);
    return if (luma >= light_luma * 1000) .light else .dark;
}

/// A color from an `OSC 10`/`OSC 11` reply or `#rrggbb`: `rgb:RR/GG/BB` with one to four
/// hex digits per channel (scaled to 8 bits), or `#rgb`, `#rrggbb`, `#rrrrggggbbbb`.
pub fn parseColor(spec_in: []const u8) ?[3]u8 {
    const spec = std.mem.trim(u8, spec_in, " \t\r\n");
    if (std.mem.startsWith(u8, spec, "rgb:")) {
        var it = std.mem.splitScalar(u8, spec[4..], '/');
        const r = parseChannel(it.next() orelse return null) orelse return null;
        const g = parseChannel(it.next() orelse return null) orelse return null;
        const b = parseChannel(it.next() orelse return null) orelse return null;
        if (it.next() != null) return null;
        return .{ r, g, b };
    }
    if (spec.len > 0 and spec[0] == '#') {
        const hex = spec[1..];
        if (hex.len == 3) {
            var out: [3]u8 = undefined;
            for (hex, 0..) |ch, i| {
                const v = std.fmt.charToDigit(ch, 16) catch return null;
                out[i] = @intCast(v * 17);
            }
            return out;
        }
        if (hex.len == 6 or hex.len == 12) {
            const width = hex.len / 3;
            var out: [3]u8 = undefined;
            for (0..3) |i| out[i] = parseChannel(hex[i * width ..][0..width]) orelse return null;
            return out;
        }
    }
    return null;
}

fn parseChannel(s: []const u8) ?u8 {
    if (s.len == 0 or s.len > 4) return null;
    const v = std.fmt.parseInt(u16, s, 16) catch return null;
    const max: u32 = (@as(u32, 1) << @intCast(4 * s.len)) - 1;
    return @intCast((@as(u32, v) * 255 + max / 2) / max);
}

/// The background color's appearance from `COLORFGBG`, whose last field is the background's
/// ANSI palette index (`15;0` is the usual dark default). Null when it is unset or not an
/// ANSI color index.
pub fn fromColorFgbg(value: []const u8) ?Appearance {
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0) return null;
    const bg = if (std.mem.lastIndexOfScalar(u8, trimmed, ';')) |sep| trimmed[sep + 1 ..] else trimmed;
    const index = std.fmt.parseInt(u8, std.mem.trim(u8, bg, " \t"), 10) catch return null;
    if (index >= ansi_rgb.len) return null;
    return fromRgb(ansi_rgb[index]);
}

/// The xterm defaults for ANSI colors 0–15.
const ansi_rgb = [16][3]u8{
    .{ 0x00, 0x00, 0x00 }, .{ 0x80, 0x00, 0x00 }, .{ 0x00, 0x80, 0x00 }, .{ 0x80, 0x80, 0x00 },
    .{ 0x00, 0x00, 0x80 }, .{ 0x80, 0x00, 0x80 }, .{ 0x00, 0x80, 0x80 }, .{ 0xc0, 0xc0, 0xc0 },
    .{ 0x80, 0x80, 0x80 }, .{ 0xff, 0x00, 0x00 }, .{ 0x00, 0xff, 0x00 }, .{ 0xff, 0xff, 0x00 },
    .{ 0x00, 0x00, 0xff }, .{ 0xff, 0x00, 0xff }, .{ 0x00, 0xff, 0xff }, .{ 0xff, 0xff, 0xff },
};

const testing = std.testing;

test "a background color's luminance decides dark or light" {
    try testing.expectEqual(Appearance.dark, fromRgb(.{ 0x00, 0x00, 0x00 }));
    try testing.expectEqual(Appearance.dark, fromRgb(.{ 0x1e, 0x1e, 0x2e }));
    try testing.expectEqual(Appearance.light, fromRgb(.{ 0xfa, 0xfa, 0xfa }));
    try testing.expectEqual(Appearance.light, fromRgb(.{ 0xff, 0xff, 0xff }));
    try testing.expectEqual(Appearance.dark, fromRgb(.{ 0x7f, 0x7f, 0x7f }));
    try testing.expectEqual(Appearance.light, fromRgb(.{ 0x80, 0x80, 0x80 }));
}

test "the OSC 11 color forms scale to 8-bit RGB" {
    try testing.expectEqual([3]u8{ 0x1e, 0x1e, 0x2e }, parseColor("rgb:1e1e/1e1e/2e2e").?);
    try testing.expectEqual([3]u8{ 0xfa, 0xfa, 0xfa }, parseColor("rgb:fa/fa/fa").?);
    try testing.expectEqual([3]u8{ 0xff, 0x00, 0xff }, parseColor("rgb:f/0/f").?);
    try testing.expectEqual([3]u8{ 0x12, 0x34, 0x56 }, parseColor("#123456").?);
    try testing.expectEqual([3]u8{ 0xaa, 0xbb, 0xcc }, parseColor("#abc").?);
    try testing.expectEqual([3]u8{ 0xfa, 0xfa, 0xfa }, parseColor(" #fafafa ").?);
    try testing.expectEqual(@as(?[3]u8, null), parseColor("rgb:12/34"));
    try testing.expectEqual(@as(?[3]u8, null), parseColor("rgb:zz/00/00"));
    try testing.expectEqual(@as(?[3]u8, null), parseColor("notacolor"));
}

test "COLORFGBG's background index names the appearance" {
    try testing.expectEqual(Appearance.dark, fromColorFgbg("15;0").?);
    try testing.expectEqual(Appearance.dark, fromColorFgbg("7;4").?);
    try testing.expectEqual(Appearance.light, fromColorFgbg("0;15").?);
    try testing.expectEqual(Appearance.light, fromColorFgbg("0;7").?);
    try testing.expectEqual(Appearance.dark, fromColorFgbg("0").?);
    try testing.expectEqual(@as(?Appearance, null), fromColorFgbg(""));
    try testing.expectEqual(@as(?Appearance, null), fromColorFgbg("15;not"));
    try testing.expectEqual(@as(?Appearance, null), fromColorFgbg("15;99"));
}
