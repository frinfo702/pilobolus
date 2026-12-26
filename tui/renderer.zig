//! Draws a `ScreenGrid` to a terminal with ANSI escapes, sending only the cells that changed
//! since the last frame, inside a `DECSET 2026` synchronized update.
//! Port of `crates/editor_tui/src/renderer.rs`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const grid_mod = @import("grid.zig");
const ScreenGrid = grid_mod.ScreenGrid;
const Pos = grid_mod.Pos;
const style_mod = @import("style.zig");
const CellStyle = style_mod.CellStyle;
const Color = style_mod.Color;

pub const Error = Allocator.Error || Writer.Error;

pub const AnsiRenderer = struct {
    /// One frame's escapes, built whole and written with one `writeAll`.
    buf: Writer.Allocating,
    /// The last frame drawn; `null` until the first one, and after `invalidate`.
    prev: ?ScreenGrid = null,
    /// Whether the last frame cleared the screen and drew every cell, which takes away
    /// what was drawn outside the grid (the client's image) too.
    last_full: bool = false,

    pub fn init(gpa: Allocator) AnsiRenderer {
        return .{ .buf = .init(gpa) };
    }

    pub fn deinit(r: *AnsiRenderer) void {
        r.buf.deinit();
        if (r.prev) |*p| p.deinit();
        r.* = undefined;
    }

    /// Makes the next frame redraw everything.
    pub fn invalidate(r: *AnsiRenderer) void {
        if (r.prev) |*p| p.deinit();
        r.prev = null;
    }

    /// Draws `next` to `out` and flushes it: every cell when `force_full`, after
    /// `invalidate`, or when the size changed; otherwise only what changed.
    pub fn renderFrame(r: *AnsiRenderer, next: *const ScreenGrid, force_full: bool, out: *Writer) Error!void {
        r.buf.clearRetainingCapacity();
        const w = &r.buf.writer;
        // Hide the cursor while cells change.
        try w.writeAll("\x1b[?2026h\x1b[?25l");

        const need_full = force_full or if (r.prev) |*p| p.width != next.width or p.height != next.height else true;
        const prev: ?*const ScreenGrid = if (need_full) null else &r.prev.?;
        r.last_full = need_full;

        var term_cursor: ?Pos = null;
        var active_style: ?CellStyle = null;
        if (need_full) {
            try w.writeAll("\x1b[0m\x1b[2J\x1b[H");
            term_cursor = .{ .row = 0, .col = 0 };
            active_style = .{};
        }

        var row: u16 = 0;
        while (row < next.height) : (row += 1) {
            var col: u16 = 0;
            while (col < next.width) {
                const cell = next.cell(row, col).?;
                if (cell.isContinuation()) {
                    col += 1;
                    continue;
                }
                const cell_w: u16 = @max(next.cellWidth(row, col), 1);
                const changed = if (prev) |p| changed: {
                    const left = !p.cell(row, col).?.eql(cell);
                    const right = cell_w == 2 and !p.cell(row, col + 1).?.eql(next.cell(row, col + 1).?);
                    break :changed left or right;
                } else !std.mem.eql(u8, cell.text().?, " ") or !cell.style.eql(.{});
                if (!changed) {
                    col += cell_w;
                    continue;
                }

                if (!std.meta.eql(term_cursor, Pos{ .row = row, .col = col })) {
                    try w.print("\x1b[{d};{d}H", .{ row + 1, col + 1 });
                }
                if (active_style == null or !active_style.?.eql(cell.style)) {
                    try writeSgr(w, cell.style);
                    active_style = cell.style;
                }
                try w.writeAll(cell.text().?);

                // At the right edge the terminal waits to wrap; the next cell needs its own CUP.
                term_cursor = if (col + cell_w >= next.width) null else .{ .row = row, .col = col + cell_w };
                col += cell_w;
            }
        }

        if (active_style == null or !active_style.?.eql(.{})) try w.writeAll("\x1b[0m");
        const shape_code: u8 = switch (next.cursor_shape) {
            .block => 2,
            .underline => 4,
            .bar => 6,
        };
        try w.print("\x1b[{d} q", .{shape_code});
        if (next.cursor_pos) |p| try w.print("\x1b[{d};{d}H\x1b[?25h", .{ p.row + 1, p.col + 1 });
        try w.writeAll("\x1b[?2026l");

        try out.writeAll(r.buf.written());
        try out.flush();

        if (r.prev == null) r.prev = try .init(next.gpa, 1, 1);
        try r.prev.?.copyFrom(next);
    }
};

/// Resets attributes and sets `style`'s, in one SGR sequence.
fn writeSgr(w: *Writer, style: CellStyle) Writer.Error!void {
    try w.writeAll("\x1b[0");
    if (style.attrs.bold) try w.writeAll(";1");
    if (style.attrs.dim) try w.writeAll(";2");
    if (style.attrs.italic) try w.writeAll(";3");
    if (style.attrs.underline) try w.writeAll(";4");
    if (style.attrs.reverse) try w.writeAll(";7");
    try writeColor(w, style.fg, 30, 90, 38);
    try writeColor(w, style.bg, 40, 100, 48);
    try w.writeByte('m');
}

/// `base` + n for the 8 standard colors, `bright` + n for the next 8, then 256-color and RGB.
fn writeColor(w: *Writer, color: Color, base: u16, bright: u16, extended: u16) Writer.Error!void {
    switch (color) {
        .default => {},
        .ansi => |n| if (n < 8) try w.print(";{d}", .{base + n}) else try w.print(";{d}", .{bright + (n - 8)}),
        .ansi256 => |n| try w.print(";{d};5;{d}", .{ extended, n }),
        .rgb => |c| try w.print(";{d};2;{d};{d};{d}", .{ extended, c[0], c[1], c[2] }),
    }
}

const testing = std.testing;

test "a second identical frame sends no cells" {
    var g: ScreenGrid = try .init(testing.allocator, 4, 1);
    defer g.deinit();
    try g.putGrapheme(0, 0, "a", 1, .{ .fg = .{ .ansi = 9 }, .attrs = .{ .bold = true } });
    g.cursor_pos = .{ .row = 0, .col = 1 };
    var r: AnsiRenderer = .init(testing.allocator);
    defer r.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    try r.renderFrame(&g, false, &out.writer);
    try testing.expectEqualStrings("\x1b[?2026h\x1b[?25l\x1b[0m\x1b[2J\x1b[H\x1b[0;1;91ma\x1b[0m\x1b[2 q\x1b[1;2H\x1b[?25h\x1b[?2026l", out.written());
    out.clearRetainingCapacity();
    try r.renderFrame(&g, false, &out.writer);
    try testing.expectEqualStrings("\x1b[?2026h\x1b[?25l\x1b[0m\x1b[2 q\x1b[1;2H\x1b[?25h\x1b[?2026l", out.written());
}
