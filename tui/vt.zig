//! An in-memory terminal that understands what `AnsiRenderer` writes, laying it out on a
//! `ScreenGrid` with the protocol's width rules, so tests can check the screen without a PTY.
//! Port of `crates/editor_tui/src/vt.rs`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const protocol = @import("../protocol/root.zig");
const width = protocol.width;
const num = @import("num.zig");
const grid_mod = @import("grid.zig");
const ScreenGrid = grid_mod.ScreenGrid;
const Pos = grid_mod.Pos;
const style_mod = @import("style.zig");
const CellStyle = style_mod.CellStyle;
const CellAttrs = style_mod.CellAttrs;
const CursorShape = style_mod.CursorShape;

const replacement: u21 = 0xFFFD;

pub const VirtualTerminal = struct {
    gpa: Allocator,
    grid: ScreenGrid,
    cursor: Pos = .{ .row = 0, .col = 0 },
    /// At the right edge after a write: the next character goes to the next row.
    pending_wrap: bool = false,
    cursor_visible: bool = true,
    cursor_shape: CursorShape = .block,
    current_style: CellStyle = .{},
    sync_output_active: bool = false,
    alt_screen: bool = false,
    kitty_keyboard_enabled: bool = false,
    bracketed_paste_enabled: bool = false,
    /// The cell a following combining character joins.
    last_written_cell: ?Pos = null,
    utf8: Utf8 = .{},
    esc_state: enum { ground, escape, csi } = .ground,
    csi_buf: std.ArrayList(u8) = .empty,
    /// Scratch for joining a character onto the previous cluster.
    joined: std.ArrayList(u8) = .empty,

    pub fn init(gpa: Allocator, w: u16, h: u16) Allocator.Error!VirtualTerminal {
        return .{ .gpa = gpa, .grid = try .init(gpa, w, h) };
    }

    pub fn deinit(vt: *VirtualTerminal) void {
        vt.grid.deinit();
        vt.csi_buf.deinit(vt.gpa);
        vt.joined.deinit(vt.gpa);
        vt.* = undefined;
    }

    /// Resizes to at least 1×1, clearing the screen, as the renderer redraws after a resize.
    pub fn resize(vt: *VirtualTerminal, w: u16, h: u16) Allocator.Error!void {
        const nw = @max(w, 1);
        const nh = @max(h, 1);
        if (nw == vt.grid.width and nh == vt.grid.height) return;
        try vt.grid.resizeClear(nw, nh);
        vt.cursor = .{
            .row = @min(vt.cursor.row, vt.grid.height - 1),
            .col = @min(vt.cursor.col, vt.grid.width - 1),
        };
        vt.pending_wrap = false;
        vt.last_written_cell = null;
    }

    pub fn feed(vt: *VirtualTerminal, bytes: []const u8) Allocator.Error!void {
        for (bytes) |b| try vt.processByte(b);
        vt.grid.cursor_pos = vt.visibleCursor();
        vt.grid.cursor_shape = vt.cursor_shape;
    }

    pub fn visibleCursor(vt: *const VirtualTerminal) ?Pos {
        return if (vt.cursor_visible) vt.cursor else null;
    }

    fn processByte(vt: *VirtualTerminal, byte: u8) Allocator.Error!void {
        switch (vt.esc_state) {
            .ground => {
                if (byte == 0x1b) {
                    vt.esc_state = .escape;
                    vt.last_written_cell = null;
                    return;
                }
                var out: [2]u21 = undefined;
                for (vt.utf8.advance(byte, &out)) |cp| try vt.handleCodepoint(cp);
            },
            .escape => {
                vt.esc_state = if (byte == '[') .csi else .ground;
                vt.csi_buf.clearRetainingCapacity();
            },
            .csi => {
                if (byte >= 0x40 and byte <= 0x7E) {
                    vt.esc_state = .ground;
                    try vt.handleCsi(vt.csi_buf.items, byte);
                } else {
                    try vt.csi_buf.append(vt.gpa, byte);
                }
            },
        }
    }

    fn lineFeed(vt: *VirtualTerminal) void {
        vt.cursor.row = @min(vt.cursor.row + 1, vt.grid.height - 1);
    }

    /// Moves past a character of `w` cells written at `at`, entering the pending-wrap state
    /// at the right edge.
    fn advancePast(vt: *VirtualTerminal, at: Pos, w: u16) void {
        if (at.col + w >= vt.grid.width) {
            vt.cursor = .{ .row = at.row, .col = vt.grid.width - 1 };
            vt.pending_wrap = true;
        } else {
            vt.cursor = .{ .row = at.row, .col = at.col + w };
            vt.pending_wrap = false;
        }
    }

    fn handleCodepoint(vt: *VirtualTerminal, cp: u21) Allocator.Error!void {
        switch (cp) {
            '\n' => {
                vt.pending_wrap = false;
                vt.last_written_cell = null;
                vt.lineFeed();
                return;
            },
            '\r' => {
                vt.pending_wrap = false;
                vt.last_written_cell = null;
                vt.cursor.col = 0;
                return;
            },
            else => if (width.isControl(cp)) {
                vt.last_written_cell = null;
                return;
            },
        }

        // A combining mark, joiner, variation selector or second regional indicator extends
        // the cluster in the previous cell.
        if (vt.last_written_cell) |last| {
            const prev = vt.grid.cell(last.row, last.col).?;
            if (prev.text()) |prev_text| if (shouldJoinIntoPrev(prev_text, cp)) {
                return vt.joinIntoPrev(last, prev_text, prev.style, cp);
            };
        }

        if (vt.pending_wrap) {
            vt.pending_wrap = false;
            vt.cursor.col = 0;
            vt.lineFeed();
        }

        var buf: [4]u8 = undefined;
        var text: []const u8 = buf[0..encode(if (width.isZeroWidthScalar(cp)) replacement else cp, &buf)];
        var w: u16 = @intCast(width.clusterWidth(text, vt.cursor.col, width.tab_width));
        if (w == 2 and vt.cursor.col + 1 >= vt.grid.width) {
            if (vt.grid.width == 1) {
                text = "\u{2026}";
                w = 1;
            } else {
                vt.cursor.col = 0;
                vt.lineFeed();
            }
        }

        const at = vt.cursor;
        try vt.grid.putGrapheme(at.row, at.col, text, @intCast(w), vt.current_style);
        vt.last_written_cell = at;
        vt.advancePast(at, w);
    }

    fn joinIntoPrev(vt: *VirtualTerminal, at: Pos, prev_text: []const u8, style: CellStyle, cp: u21) Allocator.Error!void {
        const old_w: u16 = @max(vt.grid.cellWidth(at.row, at.col), 1);
        vt.joined.clearRetainingCapacity();
        try vt.joined.appendSlice(vt.gpa, prev_text);
        var buf: [4]u8 = undefined;
        try vt.joined.appendSlice(vt.gpa, buf[0..encode(cp, &buf)]);
        const new_w: u16 = @intCast(@max(width.clusterWidth(vt.joined.items, at.col, width.tab_width), 1));
        if (new_w == 2 and at.col + 1 >= vt.grid.width) {
            // No room to widen in the last column.
            return vt.grid.putGrapheme(at.row, at.col, vt.joined.items, 1, style);
        }
        try vt.grid.putGrapheme(at.row, at.col, vt.joined.items, @intCast(new_w), style);
        if (new_w > old_w) vt.advancePast(at, new_w);
    }

    fn handleCsi(vt: *VirtualTerminal, raw_params: []const u8, final: u8) Allocator.Error!void {
        vt.last_written_cell = null;
        const params: []const u8 = if (std.unicode.utf8ValidateSlice(raw_params)) raw_params else "";

        if (std.mem.startsWith(u8, params, "?")) {
            const enable = switch (final) {
                'h' => true,
                'l' => false,
                else => return,
            };
            var parts = std.mem.splitScalar(u8, params[1..], ';');
            while (parts.next()) |part| {
                if (std.mem.eql(u8, part, "25")) vt.cursor_visible = enable;
                if (std.mem.eql(u8, part, "1049")) vt.alt_screen = enable;
                if (std.mem.eql(u8, part, "2004")) vt.bracketed_paste_enabled = enable;
                if (std.mem.eql(u8, part, "2026")) vt.sync_output_active = enable;
            }
            return;
        }
        if (final == 'u' and std.mem.startsWith(u8, params, ">")) {
            vt.kitty_keyboard_enabled = true;
            return;
        }
        if (final == 'u' and std.mem.startsWith(u8, params, "<")) {
            vt.kitty_keyboard_enabled = false;
            return;
        }
        if (final == 'q' and std.mem.endsWith(u8, params, " ")) {
            vt.cursor_shape = switch (parseU16(params[0 .. params.len - 1]) orelse 0) {
                0...2 => .block,
                3, 4 => .underline,
                5, 6 => .bar,
                else => vt.cursor_shape,
            };
            return;
        }

        switch (final) {
            'H', 'f' => {
                var parts = std.mem.splitScalar(u8, params, ';');
                const row = @max(parseU16(parts.next() orelse "") orelse 1, 1);
                const col = @max(parseU16(parts.next() orelse "") orelse 1, 1);
                vt.cursor = .{
                    .row = @min(row - 1, vt.grid.height - 1),
                    .col = @min(col - 1, vt.grid.width - 1),
                };
                vt.pending_wrap = false;
            },
            'J' => {
                const mode = parseU16(params) orelse 0;
                if (mode == 2 or mode == 3) vt.grid.clear();
            },
            'K' => {
                var col = vt.cursor.col;
                while (col < vt.grid.width) : (col += 1) {
                    try vt.grid.putGrapheme(vt.cursor.row, col, " ", 1, .{});
                }
            },
            'm' => vt.applySgr(params),
            else => {},
        }
    }

    fn applySgr(vt: *VirtualTerminal, params: []const u8) void {
        const s = &vt.current_style;
        if (params.len == 0) {
            s.* = .{};
            return;
        }
        // An SGR from the renderer has at most 5 attributes and two 5-number colors.
        var nums_buf: [32]u16 = undefined;
        var n: usize = 0;
        var parts = std.mem.splitScalar(u8, params, ';');
        while (parts.next()) |p| : (n += 1) {
            if (n == nums_buf.len) break;
            nums_buf[n] = parseU16(p) orelse 0;
        }
        const nums = nums_buf[0..n];

        var i: usize = 0;
        while (i < nums.len) : (i += 1) {
            switch (nums[i]) {
                0 => s.* = .{},
                1 => s.attrs.bold = true,
                2 => s.attrs.dim = true,
                3 => s.attrs.italic = true,
                4 => s.attrs.underline = true,
                7 => s.attrs.reverse = true,
                22 => {
                    s.attrs.bold = false;
                    s.attrs.dim = false;
                },
                23 => s.attrs.italic = false,
                24 => s.attrs.underline = false,
                27 => s.attrs.reverse = false,
                30...37 => s.fg = .{ .ansi = @intCast(nums[i] - 30) },
                39 => s.fg = .default,
                40...47 => s.bg = .{ .ansi = @intCast(nums[i] - 40) },
                49 => s.bg = .default,
                90...97 => s.fg = .{ .ansi = @intCast(nums[i] - 90 + 8) },
                100...107 => s.bg = .{ .ansi = @intCast(nums[i] - 100 + 8) },
                38, 48 => {
                    const target = if (nums[i] == 38) &s.fg else &s.bg;
                    if (i + 2 < nums.len and nums[i + 1] == 5) {
                        target.* = .{ .ansi256 = @truncate(nums[i + 2]) };
                        i += 2;
                    } else if (i + 4 < nums.len and nums[i + 1] == 2) {
                        target.* = .{ .rgb = .{ @truncate(nums[i + 2]), @truncate(nums[i + 3]), @truncate(nums[i + 4]) } };
                        i += 4;
                    }
                },
                else => {},
            }
        }
    }
};

fn parseU16(s: []const u8) ?u16 {
    return num.decimal(u16, s);
}

fn encode(cp: u21, buf: *[4]u8) usize {
    return std.unicode.utf8Encode(cp, buf) catch std.unicode.utf8Encode(replacement, buf) catch unreachable;
}

const ri_first: u21 = 0x1F1E6;
const ri_last: u21 = 0x1F1FF;

/// Whether `next` continues the cluster `prev`, as far as the terminal is concerned.
fn shouldJoinIntoPrev(prev: []const u8, next: u21) bool {
    if (width.isZeroWidthScalar(next)) return true;
    if (std.mem.endsWith(u8, prev, "\u{200D}")) return true;
    if (next >= ri_first and next <= ri_last) {
        var regional: usize = 0;
        var it = (std.unicode.Utf8View.init(prev) catch return false).iterator();
        while (it.nextCodepoint()) |c| {
            if (c >= ri_first and c <= ri_last) regional += 1;
        }
        return regional == 1;
    }
    return false;
}

/// A streaming UTF-8 decoder: an invalid sequence decodes as U+FFFD, and the byte that
/// ended it starts over.
const Utf8 = struct {
    buf: [4]u8 = undefined,
    len: u3 = 0,
    need: u3 = 0,

    /// Feeds one byte; returns the code points it completes (at most 2).
    fn advance(u: *Utf8, byte: u8, out: *[2]u21) []const u21 {
        var n: usize = 0;
        if (u.need > 0) {
            if (byte & 0xC0 == 0x80) {
                u.buf[u.len] = byte;
                u.len += 1;
                if (u.len < u.need) return out[0..0];
                u.need = 0;
                out[0] = std.unicode.utf8Decode(u.buf[0..u.len]) catch replacement;
                return out[0..1];
            }
            u.need = 0;
            out[0] = replacement;
            n = 1;
        }
        const seq = std.unicode.utf8ByteSequenceLength(byte) catch {
            out[n] = replacement;
            return out[0 .. n + 1];
        };
        if (seq == 1) {
            out[n] = byte;
            return out[0 .. n + 1];
        }
        u.buf[0] = byte;
        u.len = 1;
        u.need = seq;
        return out[0..n];
    }
};

const testing = std.testing;

fn expectScreen(vt: *const VirtualTerminal, want: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try vt.grid.writeFramedSnapshot(&out.writer);
    try testing.expectEqualStrings(want, out.written());
}

test "wide characters wrap early and combining marks join the previous cell" {
    var vt: VirtualTerminal = try .init(testing.allocator, 3, 2);
    defer vt.deinit();
    try vt.feed("ab日e\u{0301}");
    try expectScreen(&vt,
        \\size=3x2 cursor=Some((1, 2)) shape=Block
        \\+---+
        \\|ab |
        \\|日·é|
        \\+---+
    );
}

test "regional indicators pair up and a ZWJ joins what follows" {
    var vt: VirtualTerminal = try .init(testing.allocator, 6, 1);
    defer vt.deinit();
    try vt.feed("\u{1F1EF}\u{1F1F5}\u{1F468}\u{200D}\u{1F469}");
    try testing.expectEqualStrings("\u{1F1EF}\u{1F1F5}", vt.grid.cell(0, 0).?.text().?);
    try testing.expectEqualStrings("\u{1F468}\u{200D}\u{1F469}", vt.grid.cell(0, 2).?.text().?);
    try testing.expectEqual(Pos{ .row = 0, .col = 4 }, vt.cursor);
}

test "SGR, cursor moves, modes and erase" {
    var vt: VirtualTerminal = try .init(testing.allocator, 4, 2);
    defer vt.deinit();
    try vt.feed("\x1b[?1049h\x1b[?2004h\x1b[>1u\x1b[2;2H\x1b[0;1;38;2;1;2;3;48;5;200mx\x1b[22;39mz\x1b[6 q\x1b[?25l");
    try testing.expect(vt.alt_screen and vt.bracketed_paste_enabled and vt.kitty_keyboard_enabled);
    const x = vt.grid.cell(1, 1).?;
    try testing.expectEqual(CellStyle{ .fg = .{ .rgb = .{ 1, 2, 3 } }, .bg = .{ .ansi256 = 200 }, .attrs = .{ .bold = true } }, x.style);
    try testing.expectEqual(CellStyle{ .bg = .{ .ansi256 = 200 } }, vt.grid.cell(1, 2).?.style);
    try testing.expectEqual(CursorShape.bar, vt.cursor_shape);
    try testing.expectEqual(null, vt.grid.cursor_pos);
    try vt.feed("\x1b[2;2H\x1b[K");
    try testing.expectEqualStrings(" ", vt.grid.cell(1, 2).?.text().?);
}

test "invalid UTF-8 shows a replacement character and resynchronizes" {
    var vt: VirtualTerminal = try .init(testing.allocator, 4, 1);
    defer vt.deinit();
    try vt.feed("\xE6\x97a\xFF");
    try testing.expectEqualStrings("\u{FFFD}", vt.grid.cell(0, 0).?.text().?);
    try testing.expectEqualStrings("a", vt.grid.cell(0, 1).?.text().?);
    try testing.expectEqualStrings("\u{FFFD}", vt.grid.cell(0, 2).?.text().?);
}
