//! A grid of terminal cells that keeps wide characters whole: the right half of a 2-cell
//! character is a continuation cell, always preceded by its left half.
//! Port of `crates/editor_tui/src/grid.rs`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const style_mod = @import("style.zig");
const CellStyle = style_mod.CellStyle;
const CursorShape = style_mod.CursorShape;

/// One cell's text: a grapheme cluster, or nothing for the right half of a wide one.
/// Short clusters are stored inline; a long one (many combining marks, a long emoji ZWJ
/// sequence) is allocated, and owned by the grid holding the cell.
const Glyph = struct {
    len: u32,
    data: union { small: [small_cap]u8, big: [*]u8 },

    const small_cap = 22;
    const continuation_len = std.math.maxInt(u32);

    const space: Glyph = .{ .len = 1, .data = .{ .small = .{' '} ++ @as([small_cap - 1]u8, @splat(0)) } };
    const continuation: Glyph = .{ .len = continuation_len, .data = .{ .small = @splat(0) } };

    fn init(gpa: Allocator, bytes: []const u8) Allocator.Error!Glyph {
        if (bytes.len <= small_cap) {
            var g: Glyph = .{ .len = @intCast(bytes.len), .data = .{ .small = @splat(0) } };
            @memcpy(g.data.small[0..bytes.len], bytes);
            return g;
        }
        const big = try gpa.dupe(u8, bytes);
        return .{ .len = @intCast(bytes.len), .data = .{ .big = big.ptr } };
    }

    fn deinit(g: *Glyph, gpa: Allocator) void {
        if (g.len != continuation_len and g.len > small_cap) gpa.free(g.data.big[0..g.len]);
        g.* = undefined;
    }

    fn text(g: *const Glyph) ?[]const u8 {
        if (g.len == continuation_len) return null;
        if (g.len <= small_cap) return g.data.small[0..g.len];
        return g.data.big[0..g.len];
    }
};

/// One cell of a `ScreenGrid`.
pub const Cell = struct {
    glyph: Glyph = .space,
    style: CellStyle = .{},

    /// The cell's grapheme cluster; `null` for the right half of a wide one.
    pub fn text(c: *const Cell) ?[]const u8 {
        return c.glyph.text();
    }

    pub fn isContinuation(c: *const Cell) bool {
        return c.glyph.len == Glyph.continuation_len;
    }

    pub fn eql(a: *const Cell, b: *const Cell) bool {
        if (!a.style.eql(b.style)) return false;
        const ta = a.text() orelse return b.isContinuation();
        const tb = b.text() orelse return false;
        return std.mem.eql(u8, ta, tb);
    }
};

pub const Pos = struct { row: u16, col: u16 };

/// A row of the grid that a row of an image is drawn over, from column `col`: blank cells
/// of `style` until something else (an overlay) is drawn on them.
pub const ImageRow = struct {
    row: u16,
    col: u16,
    /// Columns the image may take from `col`.
    cols: u16,
    id: u64,
    /// The image's row drawn here, of `rows`.
    image_row: u16,
    rows: u16,
    style: CellStyle,
};

/// A `width × height` grid of cells, with where the cursor is and its shape.
pub const ScreenGrid = struct {
    gpa: Allocator,
    width: u16,
    height: u16,
    cells: []Cell,
    cursor_pos: ?Pos = null,
    cursor_shape: CursorShape = .block,
    /// The rows images are drawn over, top to bottom.
    images: std.ArrayList(ImageRow) = .empty,

    /// A blank grid of spaces, at least 1×1.
    pub fn init(gpa: Allocator, width: u16, height: u16) Allocator.Error!ScreenGrid {
        const w = @max(width, 1);
        const h = @max(height, 1);
        const cells = try gpa.alloc(Cell, @as(usize, w) * h);
        @memset(cells, .{});
        return .{ .gpa = gpa, .width = w, .height = h, .cells = cells };
    }

    pub fn deinit(g: *ScreenGrid) void {
        for (g.cells) |*c| c.glyph.deinit(g.gpa);
        g.gpa.free(g.cells);
        g.images.deinit(g.gpa);
        g.* = undefined;
    }

    /// Resizes to at least 1×1, blanking every cell and hiding the cursor.
    pub fn resizeClear(g: *ScreenGrid, width: u16, height: u16) Allocator.Error!void {
        const w = @max(width, 1);
        const h = @max(height, 1);
        const len = @as(usize, w) * h;
        if (len != g.cells.len) {
            const cells = try g.gpa.alloc(Cell, len);
            for (g.cells) |*c| c.glyph.deinit(g.gpa);
            g.gpa.free(g.cells);
            g.cells = cells;
            @memset(g.cells, .{});
        } else {
            g.clear();
        }
        g.width = w;
        g.height = h;
        g.cursor_pos = null;
        g.images.clearRetainingCapacity();
    }

    /// Whether the cells of image row `r` are still as it left them: nothing was drawn
    /// over them since.
    pub fn imageRowClear(g: *const ScreenGrid, r: ImageRow, cols: u16) bool {
        var col = r.col;
        while (col < r.col +| cols) : (col += 1) {
            const c = g.cell(r.row, col) orelse return false;
            const t = c.text() orelse return false;
            if (!std.mem.eql(u8, t, " ") or !c.style.eql(r.style)) return false;
        }
        return true;
    }

    /// Blanks every cell.
    pub fn clear(g: *ScreenGrid) void {
        for (g.cells) |*c| {
            c.glyph.deinit(g.gpa);
            c.* = .{};
        }
    }

    fn index(g: *const ScreenGrid, row: u16, col: u16) ?usize {
        if (row >= g.height or col >= g.width) return null;
        return @as(usize, row) * g.width + col;
    }

    pub fn cell(g: *const ScreenGrid, row: u16, col: u16) ?*const Cell {
        return &g.cells[g.index(row, col) orelse return null];
    }

    /// Cells the character at `(row, col)` covers: 2 for a wide one, 1 otherwise, 0 for the
    /// right half of a wide one or out of bounds.
    pub fn cellWidth(g: *const ScreenGrid, row: u16, col: u16) u8 {
        const c = g.cell(row, col) orelse return 0;
        if (c.isContinuation()) return 0;
        if (col + 1 < g.width and g.cell(row, col + 1).?.isContinuation()) return 2;
        return 1;
    }

    fn setGlyph(g: *ScreenGrid, i: usize, glyph: Glyph, style: CellStyle) void {
        g.cells[i].glyph.deinit(g.gpa);
        g.cells[i] = .{ .glyph = glyph, .style = style };
    }

    /// Blanks the other half of a wide character covering `(row, col)`, so writing over one
    /// half never leaves the other orphaned.
    fn breakWidePairAt(g: *ScreenGrid, row: u16, col: u16) void {
        const i = g.index(row, col) orelse return;
        if (g.cells[i].isContinuation()) {
            if (col > 0) {
                g.cells[i - 1].glyph.deinit(g.gpa);
                g.cells[i - 1].glyph = .space;
            }
            g.cells[i].glyph = .space;
        } else if (col + 1 < g.width and g.cells[i + 1].isContinuation()) {
            g.cells[i + 1].glyph = .space;
        }
    }

    /// Writes `text`, already sanitized to `width` 1 or 2, at `(row, col)`. A wide character
    /// that would overhang the right edge becomes a space. Out of bounds writes nothing.
    pub fn putGrapheme(g: *ScreenGrid, row: u16, col: u16, text: []const u8, width: u8, style: CellStyle) Allocator.Error!void {
        const i = g.index(row, col) orelse return;
        const fits = width != 2 or col + 1 < g.width;
        // Allocate before changing anything, so a failure leaves the grid as it was.
        const glyph: Glyph = if (fits) try .init(g.gpa, text) else .space;
        g.breakWidePairAt(row, col);
        if (width == 2 and fits) {
            g.breakWidePairAt(row, col + 1);
            g.setGlyph(i, glyph, style);
            g.setGlyph(i + 1, .continuation, style);
        } else {
            g.setGlyph(i, glyph, style);
        }
    }

    /// Gives the cell at `(row, col)` (and the other half of a wide character there) the
    /// style `f` makes of its own, keeping its text.
    pub fn restyle(g: *ScreenGrid, row: u16, col: u16, f: anytype) void {
        var i = g.index(row, col) orelse return;
        if (g.cells[i].isContinuation() and col > 0) i -= 1;
        g.cells[i].style = f.apply(g.cells[i].style);
        if (i + 1 < g.cells.len and (i + 1) % g.width != 0 and g.cells[i + 1].isContinuation()) g.cells[i + 1].style = g.cells[i].style;
    }

    /// Fills `[row, row + h) × [col, col + w)`, clipped to the grid, with spaces of `style`.
    pub fn fillRect(g: *ScreenGrid, row: u16, col: u16, w: u16, h: u16, style: CellStyle) void {
        const r_end = @min(row +| h, g.height);
        const c_end = @min(col +| w, g.width);
        var r = row;
        while (r < r_end) : (r += 1) {
            var c = col;
            while (c < c_end) : (c += 1) {
                // A space is stored inline, so this cannot fail.
                g.putGrapheme(r, c, " ", 1, style) catch unreachable;
            }
        }
    }

    /// Makes `g` an exact copy of `src`, reusing `g`'s memory where it can.
    pub fn copyFrom(g: *ScreenGrid, src: *const ScreenGrid) Allocator.Error!void {
        if (g.cells.len != src.cells.len) {
            const cells = try g.gpa.alloc(Cell, src.cells.len);
            for (g.cells) |*c| c.glyph.deinit(g.gpa);
            g.gpa.free(g.cells);
            g.cells = cells;
            @memset(g.cells, .{});
        }
        for (g.cells, src.cells) |*d, *s| {
            const glyph: Glyph = if (s.text()) |t| try .init(g.gpa, t) else .continuation;
            d.glyph.deinit(g.gpa);
            d.* = .{ .glyph = glyph, .style = s.style };
        }
        g.width = src.width;
        g.height = src.height;
        g.cursor_pos = src.cursor_pos;
        g.cursor_shape = src.cursor_shape;
    }

    pub fn eql(a: *const ScreenGrid, b: *const ScreenGrid) bool {
        if (a.width != b.width or a.height != b.height) return false;
        if (!std.meta.eql(a.cursor_pos, b.cursor_pos) or a.cursor_shape != b.cursor_shape) return false;
        for (a.cells, b.cells) |*x, *y| if (!x.eql(y)) return false;
        return true;
    }

    /// Writes the grid in a border with its size, cursor and cursor shape, the format of
    /// Rust's `framed_snapshot` (so the same `.snap` fixtures check both). The right half of
    /// a wide character shows as `·`.
    pub fn writeFramedSnapshot(g: *const ScreenGrid, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("size={d}x{d} cursor=", .{ g.width, g.height });
        if (g.cursor_pos) |p| try w.print("Some(({d}, {d}))", .{ p.row, p.col }) else try w.writeAll("None");
        try w.print(" shape={s}\n", .{g.cursor_shape.debugName()});
        try writeBorder(w, g.width);
        try w.writeByte('\n');
        var r: u16 = 0;
        while (r < g.height) : (r += 1) {
            try w.writeByte('|');
            for (g.cells[@as(usize, r) * g.width ..][0..g.width]) |*c| try w.writeAll(c.text() orelse "·");
            try w.writeAll("|\n");
        }
        try writeBorder(w, g.width);
    }

    fn writeBorder(w: *std.Io.Writer, width: u16) std.Io.Writer.Error!void {
        try w.writeByte('+');
        try w.splatByteAll('-', width);
        try w.writeByte('+');
    }

    /// Panics unless every continuation cell follows the left half of its character.
    pub fn assertInvariants(g: *const ScreenGrid) void {
        var r: u16 = 0;
        while (r < g.height) : (r += 1) {
            var c: u16 = 0;
            while (c < g.width) : (c += 1) {
                if (!g.cell(r, c).?.isContinuation()) continue;
                if (c == 0) std.debug.panic("continuation at column 0 of row {d}", .{r});
                if (g.cell(r, c - 1).?.isContinuation()) std.debug.panic("continuation at ({d}, {d}) has no left half", .{ r, c });
            }
        }
    }
};

const testing = std.testing;

fn expectSnapshot(g: *const ScreenGrid, want: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try g.writeFramedSnapshot(&out.writer);
    try testing.expectEqualStrings(want, out.written());
}

test "wide characters stay whole when either half is overwritten" {
    var g: ScreenGrid = try .init(testing.allocator, 4, 1);
    defer g.deinit();
    try g.putGrapheme(0, 0, "日", 2, .{});
    try g.putGrapheme(0, 2, "本", 2, .{});
    try testing.expectEqual(2, g.cellWidth(0, 0));
    try testing.expectEqual(0, g.cellWidth(0, 1));
    try g.putGrapheme(0, 1, "x", 1, .{});
    try g.putGrapheme(0, 2, "y", 1, .{});
    g.assertInvariants();
    try expectSnapshot(&g,
        \\size=4x1 cursor=None shape=Block
        \\+----+
        \\| xy |
        \\+----+
    );
}

test "a wide character at the right edge becomes a space" {
    var g: ScreenGrid = try .init(testing.allocator, 3, 1);
    defer g.deinit();
    try g.putGrapheme(0, 1, "日", 2, .{});
    try g.putGrapheme(0, 2, "日", 2, .{ .attrs = .{ .bold = true } });
    g.cursor_pos = .{ .row = 0, .col = 2 };
    g.cursor_shape = .bar;
    try expectSnapshot(&g,
        \\size=3x1 cursor=Some((0, 2)) shape=Bar
        \\+---+
        \\|   |
        \\+---+
    );
    try testing.expect(g.cell(0, 2).?.style.attrs.bold);
}

test "long clusters are stored whole, copied, and freed" {
    var g: ScreenGrid = try .init(testing.allocator, 2, 2);
    defer g.deinit();
    const family = "👨\u{200D}👩\u{200D}👧\u{200D}👦";
    try g.putGrapheme(1, 0, family, 2, .{});
    var copy: ScreenGrid = try .init(testing.allocator, 1, 1);
    defer copy.deinit();
    try copy.copyFrom(&g);
    try testing.expect(copy.eql(&g));
    try testing.expectEqualStrings(family, copy.cell(1, 0).?.text().?);
    try g.putGrapheme(1, 1, "x", 1, .{});
    try testing.expect(!copy.eql(&g));
    try g.resizeClear(3, 1);
    try testing.expectEqualStrings(" ", g.cell(0, 2).?.text().?);
}

test "fills clip to the grid" {
    var g: ScreenGrid = try .init(testing.allocator, 3, 2);
    defer g.deinit();
    const red: CellStyle = .{ .bg = .{ .ansi = 1 } };
    g.fillRect(1, 1, std.math.maxInt(u16), 9, red);
    try testing.expect(g.cell(1, 2).?.style.eql(red));
    try testing.expect(!g.cell(0, 2).?.style.eql(red));
}
