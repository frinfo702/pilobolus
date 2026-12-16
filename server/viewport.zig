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

pub const Snapshot = struct {
    total_lines: u32,
    /// Mutable so the server can put diagnostics' marks on the lines it showed.
    visible_lines: []view.VisibleLine,
    selections: []const view.ViewSelection,
};

/// Where a view is scrolled: the top line, and how many of its wrapped rows are above the
/// view.
pub const Scroll = struct {
    top_line: u32 = 0,
    sub_line_row_offset: u16 = 0,
};

/// The rows `ctx` shows of `doc` at `size`, after scrolling `scroll` to its primary cursor.
/// Everything returned is allocated in `arena`.
pub fn compute(
    arena: Allocator,
    doc: *const Document,
    ctx: *const ViewContext,
    size: view.ViewportSize,
    opts: layout.LayoutOptions,
    scroll: *Scroll,
) Snapshot {
    const rope = doc.rope();
    const total_lines = rope.maxPoint().row + 1;
    const ed_rows = layout.editorRowsForLayout(size.width, size.height, opts);
    const text_w = layout.textAreaWidthFor(total_lines, size.width, opts.line_numbers);
    const tab_size: u32 = @max(opts.tab_width, 1);

    var sel = doc.selectionsFor(ctx);
    defer sel.deinit(doc.gpa);
    const selections = arena.alloc(view.ViewSelection, sel.items().len) catch oom();
    var primary_cursor: view.TextPoint = .{ .line = 0, .column_byte = 0 };
    for (sel.items(), selections, 0..) |r, *out, ix| {
        const cursor = textPoint(rope.offsetToPoint(r.cursor(rope)));
        const is_primary = ix == sel.primary_index;
        if (is_primary) primary_cursor = cursor;
        out.* = .{
            .start = textPoint(rope.offsetToPoint(r.from())),
            .end = textPoint(rope.offsetToPoint(r.to())),
            .cursor = cursor,
            .is_primary = is_primary,
        };
    }

    var scratch: std.ArrayList(u8) = .empty;
    scrollIntoView(arena, rope, total_lines, text_w, tab_size, ed_rows, primary_cursor, scroll, &scratch);

    var rows: std.ArrayList([]const u8) = .empty;
    var acc_rows: u32 = 0;
    var row = scroll.top_line;
    while (row < total_lines and acc_rows < ed_rows) : (row += 1) {
        const text = readLine(arena, rope, row, &scratch);
        const vrows = layout.visualRowCount(text, text_w, tab_size);
        const shown = if (row == scroll.top_line) vrows -| scroll.sub_line_row_offset else vrows;
        acc_rows +|= shown;
        rows.append(arena, arena.dupe(u8, text) catch oom()) catch oom();
    }

    const spans = doc.highlightLines(scroll.top_line, row);
    defer syntax.freeLines(doc.gpa, spans);
    const lines = arena.alloc(view.VisibleLine, rows.items.len) catch oom();
    for (rows.items, lines, 0..) |text, *line, ix| {
        line.* = .{
            .text = text,
            .spans = if (ix < spans.len) arena.dupe(view.SemanticSpan, spans[ix]) catch oom() else &.{},
        };
    }
    return .{ .total_lines = total_lines, .visible_lines = lines, .selections = selections };
}

fn textPoint(p: @import("../rope/rope.zig").Point) view.TextPoint {
    return .{ .line = p.row, .column_byte = p.column };
}

/// Line `row` without its newline, read into `scratch` (valid until its next use).
fn readLine(gpa: Allocator, rope: *const Rope, row: u32, scratch: *std.ArrayList(u8)) []const u8 {
    scratch.clearRetainingCapacity();
    const start = rope.pointToOffset(.{ .row = row, .column = 0 });
    var chunks = rope.chunksInRange(start, start + rope.lineLen(row));
    while (chunks.next()) |chunk| scratch.appendSlice(gpa, chunk) catch oom();
    return scratch.items;
}

/// Scrolls the least that puts `cursor` within the `ed_rows` visual rows from the top.
fn scrollIntoView(
    gpa: Allocator,
    rope: *const Rope,
    total_lines: u32,
    text_w: u16,
    tab_size: u32,
    ed_rows: u16,
    cursor: view.TextPoint,
    scroll: *Scroll,
    scratch: *std.ArrayList(u8),
) void {
    scroll.top_line = @min(scroll.top_line, total_lines -| 1);
    const top_vrows = layout.visualRowCount(readLine(gpa, rope, scroll.top_line, scratch), text_w, tab_size);
    if (scroll.sub_line_row_offset >= top_vrows) scroll.sub_line_row_offset = @intCast(@min(top_vrows -| 1, std.math.maxInt(u16)));

    const cursor_sub_row = layout.byteColToVisualPos(readLine(gpa, rope, cursor.line, scratch), cursor.column_byte, text_w, tab_size).row;

    if (cursor.line < scroll.top_line or
        (cursor.line == scroll.top_line and cursor_sub_row < scroll.sub_line_row_offset))
    {
        scroll.* = .{ .top_line = cursor.line, .sub_line_row_offset = cursor_sub_row };
        return;
    }

    // The distance down from the top, given up as soon as it passes `ed_rows`.
    const max_rows: u32 = @max(ed_rows, 1);
    var fits = true;
    if (cursor.line == scroll.top_line) {
        if (cursor_sub_row - scroll.sub_line_row_offset >= max_rows) fits = false;
    } else if (cursor.line - scroll.top_line >= max_rows) {
        // Each line takes a row at least, so the cursor is below the view.
        fits = false;
    } else {
        var dist: u32 = 0;
        var r = scroll.top_line;
        while (r < cursor.line) : (r += 1) {
            const n = layout.visualRowCount(readLine(gpa, rope, r, scratch), text_w, tab_size);
            dist +|= if (r == scroll.top_line) n -| scroll.sub_line_row_offset else n;
            if (dist >= max_rows) {
                fits = false;
                break;
            }
        }
        if (fits and dist +| cursor_sub_row >= max_rows) fits = false;
    }
    if (fits) return;

    // Walk back `ed_rows - 1` visual rows from the cursor's.
    var rem = max_rows - 1;
    if (cursor_sub_row >= rem) {
        scroll.* = .{ .top_line = cursor.line, .sub_line_row_offset = @intCast(cursor_sub_row - rem) };
        return;
    }
    rem -= cursor_sub_row;
    var r = cursor.line;
    while (r > 0) {
        r -= 1;
        const n = layout.visualRowCount(readLine(gpa, rope, r, scratch), text_w, tab_size);
        if (n >= rem) {
            scroll.* = .{ .top_line = r, .sub_line_row_offset = @intCast(@min(n - rem, std.math.maxInt(u16))) };
            return;
        }
        rem -= n;
    }
    scroll.* = .{};
}

fn oom() noreturn {
    @panic("out of memory");
}
