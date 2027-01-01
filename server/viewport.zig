//! What a view shows of its document: the rows from its scroll position down, with their
//! highlights, and its selections; scrolled first to keep the primary cursor in sight. Port
//! of `compute_view_snapshot` and `scroll_into_view` in `crates/editor_server/src/server.rs`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Rope = @import("../rope/rope.zig").Rope;
const view = @import("../protocol/view.zig");
const layout = @import("../protocol/layout.zig");
const document = @import("../core/document.zig");
const Document = document.Document;
const ViewContext = document.ViewContext;
const syntax = @import("../core/syntax/syntax.zig");
const cells_ = @import("cells.zig");

pub const Snapshot = struct {
    total_lines: u32,
    /// Mutable so the server can put diagnostics' marks on the lines it showed.
    visible_lines: []view.VisibleLine,
    selections: []const view.ViewSelection,
};

/// Where a view is scrolled: the top line, how many of its wrapped rows are above the view,
/// and, when lines do not wrap, how many columns are left of it.
pub const Scroll = struct {
    top_line: u32 = 0,
    sub_line_row_offset: u16 = 0,
    left_col: u32 = 0,
};

/// How a view lays out its document's lines.
pub const Options = struct {
    layout: layout.LayoutOptions,
    /// Wrap long lines; off, they stay one row and the view scrolls sideways.
    soft_wrap: bool = true,
    /// Columns a wrapped line's continuation rows leave for the wrap indicator.
    wrap_indent: u16 = 0,
    /// Rows kept between the cursor and the top or bottom edge, where the document allows.
    scrolloff: u16 = 0,
};

/// Virtual rows under one document line.
pub const Block = struct {
    line: u32,
    rows: []const view.BlockLine,
    /// Shown as the label of the cell the line is in.
    badge: []const u8 = "",
};

/// The rows `ctx` shows of `doc` at `size`, after scrolling `scroll` to its primary cursor.
/// Everything returned is allocated in `arena`.
pub fn compute(
    arena: Allocator,
    doc: *const Document,
    ctx: *const ViewContext,
    size: view.ViewportSize,
    opts: Options,
    scroll: *Scroll,
    /// Sorted by line, one per line.
    under: []const Block,
    /// How the document is framed; none when it is shown as text.
    cells: []cells_.Cell,
) Snapshot {
    const rope = doc.rope();
    const total_lines = rope.maxPoint().row + 1;
    const ed_rows = layout.editorRowsForLayout(size.width, size.height, opts.layout);
    const text_w = layout.textAreaFor(total_lines, size.width, opts.layout.line_numbers, cells.len > 0).width;
    const blocks = if (cells.len > 0) cells_.frame(arena, cells, under) else under;
    const wrap = wrapOf(doc, size, opts, cells.len > 0);

    var sel = doc.selectionsFor(ctx);
    defer sel.deinit(doc.gpa);
    const selections = arena.alloc(view.ViewSelection, sel.items().len) catch oom();
    var primary_cursor: view.TextPoint = .{ .line = 0, .column_byte = 0 };
    for (sel.items(), selections, 0..) |r, *out, ix| {
        const cursor = textPoint(rope.offsetToPoint(if (ctx.mode == .insert) r.head else r.cursor(rope)));
        const is_primary = ix == sel.primary_index;
        if (is_primary) primary_cursor = cursor;
        out.* = .{
            .start = textPoint(rope.offsetToPoint(r.from())),
            .end = textPoint(rope.offsetToPoint(r.to())),
            .cursor = cursor,
            .is_primary = is_primary,
        };
    }

    var lines_: Lines = .{ .gpa = arena, .rope = rope, .total = total_lines, .wrap = wrap, .blocks = blocks, .cells = cells };
    scrollIntoView(&lines_, ed_rows, opts.scrolloff, primary_cursor, scroll);
    if (opts.soft_wrap) {
        scroll.left_col = 0;
    } else {
        const col = layout.byteColToVisualPosWith(lines_.read(primary_cursor.line), primary_cursor.column_byte, wrap).col;
        if (col < scroll.left_col) scroll.left_col = col;
        if (col >= scroll.left_col + text_w) scroll.left_col = col + 1 - @as(u32, text_w);
    }

    var rows: std.ArrayList([]const u8) = .empty;
    var acc_rows: u32 = 0;
    var row = scroll.top_line;
    while (row < total_lines and acc_rows < ed_rows) : (row += 1) {
        const text = lines_.read(row);
        const vrows = layout.visualRowCountWith(text, wrap) + @as(u32, @intCast(lines_.below(row).len));
        const shown = if (row == scroll.top_line) vrows -| scroll.sub_line_row_offset else vrows;
        acc_rows +|= shown;
        rows.append(arena, arena.dupe(u8, text) catch oom()) catch oom();
    }

    const spans = doc.highlightLines(scroll.top_line, row);
    defer syntax.freeLines(doc.gpa, spans);
    const lines = arena.alloc(view.VisibleLine, rows.items.len) catch oom();
    for (rows.items, lines, 0..) |text, *line, ix| {
        const line_row = scroll.top_line + @as(u32, @intCast(ix));
        line.* = .{ .text = text, .spans = &.{}, .below = lines_.below(line_row) };
        const cell = cells_.at(cells, line_row);
        if (cell) |c| line.cell = if (c.head == line_row)
            .{ .part = .head }
        else if (c.holds(line_row))
            .{ .part = .body, .number = line_row - c.first + 1 }
        else
            .{ .part = .gap };
        // The buffer's language says nothing about a plain cell.
        if (ix < spans.len and (cell == null or (line.cell.?.part == .body and !cell.?.plain)))
            line.spans = arena.dupe(view.SemanticSpan, spans[ix]) catch oom();
    }
    return .{ .total_lines = total_lines, .visible_lines = lines, .selections = selections };
}

/// How `compute` wraps `doc`'s lines at `size`: what `gj` and `gk` move by.
pub fn wrapOf(doc: *const Document, size: view.ViewportSize, opts: Options, framed: bool) layout.Wrap {
    const total_lines = doc.rope().maxPoint().row + 1;
    const text_w = layout.textAreaFor(total_lines, size.width, opts.layout.line_numbers, framed).width;
    return .of(text_w, @max(opts.layout.tab_width, 1), opts.wrap_indent, opts.soft_wrap);
}

fn textPoint(p: @import("../rope/rope.zig").Point) view.TextPoint {
    return .{ .line = p.row, .column_byte = p.column };
}

/// The document's lines as rows of the view.
const Lines = struct {
    gpa: Allocator,
    rope: *const Rope,
    total: u32,
    wrap: layout.Wrap,
    blocks: []const Block,
    cells: []const cells_.Cell,
    scratch: std.ArrayList(u8) = .empty,

    /// The block rows under line `row`.
    fn below(l: *const Lines, row: u32) []const view.BlockLine {
        const order = struct {
            fn f(want: u32, b: Block) std.math.Order {
                return std.math.order(want, b.line);
            }
        }.f;
        const i = std.sort.binarySearch(Block, l.blocks, row, order) orelse return &.{};
        return l.blocks[i].rows;
    }

    /// Line `row` without its newline (valid until the next `read`); a cell's label for
    /// its marker, cut to one row.
    fn read(l: *Lines, row: u32) []const u8 {
        l.scratch.clearRetainingCapacity();
        if (cells_.at(l.cells, row)) |c| if (c.head == row) {
            l.scratch.appendSlice(l.gpa, c.label) catch oom();
            if (c.title.len > 0) l.scratch.print(l.gpa, " {s}", .{c.title}) catch oom();
            while (layout.visualRowCountWith(l.scratch.items, l.wrap) > 1) {
                while (l.scratch.pop().? & 0xc0 == 0x80) {}
            }
            return l.scratch.items;
        };
        const start = l.rope.pointToOffset(.{ .row = row, .column = 0 });
        var chunks = l.rope.chunksInRange(start, start + l.rope.lineLen(row));
        while (chunks.next()) |chunk| l.scratch.appendSlice(l.gpa, chunk) catch oom();
        return l.scratch.items;
    }

    /// Visual rows line `row` takes, its block's included.
    fn rows(l: *Lines, row: u32) u32 {
        return layout.visualRowCountWith(l.read(row), l.wrap) + @as(u32, @intCast(l.below(row).len));
    }

    /// The row `n` visual rows above `p`, or the document's first.
    fn back(l: *Lines, p: Pos, n: u32) Pos {
        if (p.sub >= n) return .{ .line = p.line, .sub = p.sub - n };
        var rem = n - p.sub;
        var r = p.line;
        while (r > 0) {
            r -= 1;
            const k = l.rows(r);
            if (k >= rem) return .{ .line = r, .sub = k - rem };
            rem -= k;
        }
        return .{ .line = 0, .sub = 0 };
    }

    /// Visual rows from `top` down to `p` (at or after it), or `limit + 1` once past `limit`.
    fn between(l: *Lines, top: Pos, p: Pos, limit: u32) u32 {
        if (p.line == top.line) return p.sub -| top.sub;
        // Each line takes a row at least.
        if (p.line - top.line > limit) return limit +| 1;
        var dist: u32 = l.rows(top.line) -| top.sub;
        var r = top.line + 1;
        while (r < p.line and dist <= limit) : (r += 1) dist +|= l.rows(r);
        return dist +| p.sub;
    }

    /// Visual rows of the document after `p`'s, counted up to `limit`.
    fn after(l: *Lines, p: Pos, limit: u32) u32 {
        var n: u32 = l.rows(p.line) -| 1 -| p.sub;
        var r = p.line + 1;
        while (n < limit and r < l.total) : (r += 1) n +|= l.rows(r);
        return @min(n, limit);
    }
};

/// A visual row: a line and one of the rows it wraps onto.
const Pos = struct {
    line: u32,
    sub: u32,

    fn before(a: Pos, b: Pos) bool {
        return a.line < b.line or (a.line == b.line and a.sub < b.sub);
    }
};

/// Scrolls the least that puts `cursor` within the `ed_rows` visual rows from the top, with
/// `scrolloff` rows (at most half the view) between it and either edge where the document
/// has them.
fn scrollIntoView(lines: *Lines, ed_rows: u16, scrolloff: u16, cursor: view.TextPoint, scroll: *Scroll) void {
    scroll.top_line = @min(scroll.top_line, lines.total -| 1);
    const top_vrows = lines.rows(scroll.top_line);
    if (scroll.sub_line_row_offset >= top_vrows) scroll.sub_line_row_offset = @intCast(@min(top_vrows -| 1, std.math.maxInt(u16)));

    const cursor_sub_row = layout.byteColToVisualPosWith(lines.read(cursor.line), cursor.column_byte, lines.wrap).row;
    const cur: Pos = .{ .line = cursor.line, .sub = cursor_sub_row };
    const top: Pos = .{ .line = scroll.top_line, .sub = scroll.sub_line_row_offset };
    const max_rows: u32 = @max(ed_rows, 1);
    const margin: u32 = @min(scrolloff, (max_rows - 1) / 2);

    const new_top = blk: {
        // Rows above the cursor.
        const want = lines.back(cur, margin);
        if (want.before(top)) break :blk want;
        // Rows below it, as many as the document has up to the margin.
        const room = max_rows - 1 - lines.after(cur, margin);
        if (lines.between(top, cur, room) <= room) return;
        break :blk lines.back(cur, room);
    };
    scroll.top_line = new_top.line;
    scroll.sub_line_row_offset = @intCast(@min(new_top.sub, std.math.maxInt(u16)));
}

fn oom() noreturn {
    @panic("out of memory");
}
