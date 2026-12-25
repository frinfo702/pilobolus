//! Cells: how a format's sections are shown. The buffer keeps a marker line before each
//! cell; views draw it as the top of a frame around the cell's lines, and the cursor stays
//! off it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const Rope = @import("../rope/rope.zig").Rope;
const lineStartsWith = @import("../core/grapheme.zig").lineStartsWith;
const view = @import("../protocol/view.zig");
const viewport = @import("viewport.zig");
const PointEdit = @import("../core/document.zig").Document.PointEdit;
pub const Edit = @import("../text/text.zig").Edit(usize);

/// What a format says about its cells.
pub const Spec = struct {
    /// A line starting with this heads a cell; the rest of it is a tag and a title.
    marker: []const u8,
    /// Names a cell without a tag, until a block gives it a badge.
    label: []const u8 = "",
    /// Cells that are not in the buffer's language, by the tag after the marker.
    plain: []const Tag = &.{},
    /// Starts a comment in the buffer's language. The lines of those cells get it where
    /// the text goes without the format: in a file saved without it, and to language servers.
    comment: []const u8 = "",

    pub const Tag = struct { tag: []const u8, label: []const u8 };
};

pub const Cell = struct {
    /// The marker's line; null for lines above the first marker.
    head: ?u32,
    /// The body: the lines after the marker, less a blank one that sets the next cell
    /// apart. `last` is before `first` when there is none.
    first: u32,
    last: u32,
    plain: bool = false,
    label: []const u8,
    title: []const u8 = "",

    /// The line the frame's bottom is drawn under.
    pub fn bottom(c: Cell) u32 {
        return if (c.last +% 1 == c.first) c.head orelse c.first else c.last;
    }

    pub fn hasBody(c: Cell) bool {
        return c.last +% 1 != c.first;
    }

    pub fn holds(c: Cell, row: u32) bool {
        return c.hasBody() and row >= c.first and row <= c.last;
    }
};

/// The cells of a buffer, in order.
// ponytail: scans the buffer on every view update (outputs are not in it, so notebooks are
// short); cache by buffer version if that ever shows up in a profile.
pub fn find(arena: Allocator, rope: *const Rope, spec: *const Spec) []Cell {
    var out: std.ArrayList(Cell) = .empty;
    const rows = rope.maxPoint().row + 1;
    var row: u32 = 0;
    while (row < rows) {
        const marked = lineStartsWith(rope, row, spec.marker);
        var cell: Cell = .{ .head = if (marked) row else null, .first = row + @intFromBool(marked), .last = 0, .label = spec.label };
        if (marked) {
            const start = rope.pointToOffset(.{ .row = row, .column = 0 });
            var line: std.ArrayList(u8) = .empty;
            var chunks = rope.chunksInRange(start + spec.marker.len, start + rope.lineLen(row));
            while (chunks.next()) |chunk| line.appendSlice(arena, chunk) catch oom();
            cell.title = std.mem.trim(u8, line.items, " \t");
            for (spec.plain) |p| if (std.mem.startsWith(u8, cell.title, p.tag)) {
                cell.title = std.mem.trim(u8, cell.title[p.tag.len..], " \t");
                cell.label = p.label;
                cell.plain = true;
                break;
            };
        }
        row = cell.first;
        while (row < rows and !lineStartsWith(rope, row, spec.marker)) row += 1;
        cell.last = row -% 1;
        if (row >= cell.first + 2 and rope.lineLen(row - 1) == 0) cell.last -= 1;
        out.append(arena, cell) catch oom();
    }
    return out.items;
}

/// The cell whose marker or body `row` is, or that it sets apart from the next.
pub fn at(cells: []const Cell, row: u32) ?*const Cell {
    var i = cells.len;
    while (i > 0) {
        i -= 1;
        if ((cells[i].head orelse cells[i].first) <= row) return &cells[i];
    }
    return null;
}

/// The nearest line of a cell's body to `row`, looking `down` first; null when there is none.
pub fn nearest(cells: []const Cell, row: u32, down: bool) ?u32 {
    var before: ?u32 = null;
    var after: ?u32 = null;
    for (cells) |c| {
        if (!c.hasBody()) continue;
        if (c.holds(row)) return row;
        if (c.last < row) before = c.last;
        if (c.first > row and after == null) after = c.first;
    }
    return if (down) after orelse before else before orelse after;
}

/// The edits that give every cell a line to type in, and a blank line between it and the
/// next marker; without that blank, the next line typed would be read as it. Format plugins
/// drop that one blank line, so the saved file does not change.
pub fn fillEdits(arena: Allocator, rope: *const Rope, cells: []const Cell) []PointEdit {
    var edits: std.ArrayList(PointEdit) = .empty;
    for (cells, 0..) |c, i| {
        const head = c.head orelse continue;
        if (i + 1 == cells.len) {
            // The last cell ends with the text, where a line typed is not read as a blank.
            if (!c.hasBody()) edits.append(arena, .{
                .start = .{ .row = head, .column = rope.lineLen(head) },
                .end = .{ .row = head, .column = rope.lineLen(head) },
                .new_text = "\n",
            }) catch oom();
            continue;
        }
        const next = cells[i + 1].head.?;
        const rows = next - c.first;
        const blank = rows > 0 and rope.lineLen(next - 1) == 0;
        const text: []const u8 = if (rows == 0) "\n\n" else if (rows == 1 and blank) "\n" else if (!blank) "\n" else continue;
        edits.append(arena, .{ .start = .{ .row = next, .column = 0 }, .end = .{ .row = next, .column = 0 }, .new_text = text }) catch oom();
    }
    return edits.items;
}

/// Where a cursor an edit left on `row` belongs, when that is not a line of a cell: the
/// cell above it, as the line it is on was below that cell's text before the edit.
pub fn home(cells: []const Cell, row: u32) ?u32 {
    var i = cells.len;
    while (i > 0) {
        i -= 1;
        const c = cells[i];
        if ((c.head orelse c.first) > row) continue;
        if (c.holds(row)) return null;
        if (c.head == row and i > 0 and cells[i - 1].hasBody()) return cells[i - 1].last;
        return if (!c.hasBody()) null else if (row < c.first) c.first else c.last;
    }
    return null;
}

/// A marker line before an edit: where it starts, its length without the line break, and
/// where its cell ends.
pub const Mark = struct { start: usize, len: usize, end: usize };

pub fn marks(arena: Allocator, rope: *const Rope, cells: []const Cell) []Mark {
    var out: std.ArrayList(Mark) = .empty;
    for (cells, 0..) |c, i| {
        const head = c.head orelse continue;
        out.append(arena, .{
            .start = rope.pointToOffset(.{ .row = head, .column = 0 }),
            .len = rope.lineLen(head),
            .end = if (i + 1 < cells.len) rope.pointToOffset(.{ .row = cells[i + 1].head.?, .column = 0 }) else rope.len(),
        }) catch oom();
    }
    return out.items;
}

/// Whether `edits` (sorted, as `BufferSnapshot.editsSince` gives them) changed a marker or
/// joined it to another line, in `rope`, the text after them. Taking a whole cell is fine.
pub fn broken(rope: *const Rope, before: []const Mark, edits: []const Edit) bool {
    for (before) |mk| {
        var shift: isize = 0;
        const gone = for (edits) |e| {
            if (e.old.start < e.old.end and e.old.start <= mk.start and e.old.end >= mk.end) break true;
            if (e.old.start < mk.start + mk.len and e.old.end > mk.start) return true;
            if (e.old.end <= mk.start) shift += @as(isize, @intCast(e.new.end - e.new.start)) - @as(isize, @intCast(e.old.end - e.old.start));
        } else false;
        if (gone) continue;
        const p = rope.offsetToPoint(@intCast(@as(isize, @intCast(mk.start)) + shift));
        if (p.column != 0 or rope.lineLen(p.row) != mk.len) return true;
    }
    return false;
}

/// `below` (sorted by line) with each cell's bottom edge, its outputs under it. The cells
/// take the badges of their blocks.
pub fn frame(arena: Allocator, cells: []Cell, below: []const viewport.Block) []const viewport.Block {
    const out = arena.alloc(viewport.Block, cells.len) catch oom();
    var i: usize = 0;
    for (cells, out, 0..) |*cell, *dst, ix| {
        const end = if (ix + 1 < cells.len) cells[ix + 1].head.? else std.math.maxInt(u32);
        var rows: std.ArrayList(view.BlockLine) = .empty;
        rows.append(arena, .{ .text = "", .style = .frame }) catch oom();
        while (i < below.len and below[i].line < end) : (i += 1) {
            rows.appendSlice(arena, below[i].rows) catch oom();
            if (below[i].badge.len > 0 and !cell.plain) cell.label = below[i].badge;
        }
        dst.* = .{ .line = cell.bottom(), .rows = rows.items };
    }
    return out;
}

/// The edits that comment out the lines of plain cells, or bring them back.
pub fn commentEdits(arena: Allocator, rope: *const Rope, spec: *const Spec, out: bool) []PointEdit {
    var edits: std.ArrayList(PointEdit) = .empty;
    const bare = std.mem.trimEnd(u8, spec.comment, " ");
    if (bare.len == 0) return &.{};
    for (find(arena, rope, spec)) |c| {
        if (!c.plain or !c.hasBody()) continue;
        for (c.first..c.last + 1) |r| {
            const row: u32 = @intCast(r);
            const cut: usize = if (out) 0 else for ([_][]const u8{ spec.comment, bare }) |prefix| {
                if (lineStartsWith(rope, row, prefix)) break prefix.len;
            } else continue;
            edits.append(arena, .{
                .start = .{ .row = row, .column = 0 },
                .end = .{ .row = row, .column = @intCast(cut) },
                .new_text = if (!out) "" else if (rope.lineLen(row) > 0) spec.comment else bare,
            }) catch oom();
        }
    }
    return edits.items;
}

/// The text with the lines of plain cells made comments in place: what a language server
/// can read. Each line keeps its length, so positions stay the buffer's.
pub fn masked(gpa: Allocator, text: []u8, rope: *const Rope, spec: *const Spec) []u8 {
    if (spec.comment.len == 0) return text;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (find(arena.allocator(), rope, spec)) |c| {
        if (!c.plain or !c.hasBody()) continue;
        for (c.first..c.last + 1) |row| {
            if (rope.lineLen(@intCast(row)) == 0) continue;
            const start = rope.pointToOffset(.{ .row = @intCast(row), .column = 0 });
            const n = std.unicode.utf8ByteSequenceLength(text[start]) catch 1;
            @memset(text[start..][0..n], spec.comment[0]);
        }
    }
    return text;
}

const t = std.testing;

test "the lines of plain cells are commented out and back" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const spec: Spec = .{ .marker = "#!", .comment = "# ", .plain = &.{.{ .tag = "[md]", .label = "M" }} };
    const plain_text = "#! [md]\nえ (\n\nb\n\n#!\nx\n";
    var rope: Rope = .fromSlice(t.allocator, plain_text);
    defer rope.deinit(t.allocator);
    try t.expectEqualStrings("#! [md]\n### (\n\n#\n\n#!\nx\n", masked(t.allocator, try a.dupe(u8, plain_text), &rope, &spec));
    const out = commentEdits(a, &rope, &spec, true);
    try t.expectEqual(3, out.len);
    try t.expectEqualStrings("#", out[1].new_text);
    var commented: Rope = .fromSlice(t.allocator, "#! [md]\n# a\n#\n\n#!\n# x\n");
    defer commented.deinit(t.allocator);
    const back = commentEdits(a, &commented, &spec, false);
    try t.expectEqual(2, back.len);
    try t.expectEqual(2, back[0].end.column);
    try t.expectEqual(1, back[1].end.column);
}

test "every cell gets a line and a blank one before the next marker" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const spec: Spec = .{ .marker = "#!" };
    for ([_]struct { []const u8, []const u8 }{
        .{ "#!\n\n#!\nb\n", "#!\n\n\n#!\nb\n" },
        .{ "#!\n#!\nb\n", "#!\n\n\n#!\nb\n" },
        .{ "#!\na\n#!\nb\n", "#!\na\n\n#!\nb\n" },
        .{ "#!\na\n\n#!", "#!\na\n\n#!\n" },
        .{ "#!\na\n\n#!\nb\n", "#!\na\n\n#!\nb\n" },
    }) |case| {
        var rope: Rope = .fromSlice(t.allocator, case[0]);
        defer rope.deinit(t.allocator);
        const edits = fillEdits(a, &rope, find(a, &rope, &spec));
        std.mem.reverse(PointEdit, edits);
        for (edits) |e| {
            const at_ = rope.pointToOffset(e.start);
            rope.replace(t.allocator, at_, at_, e.new_text);
        }
        try t.expectEqualStrings(case[1], try std.fmt.allocPrint(a, "{f}", .{rope}));
    }

    var rope: Rope = .fromSlice(t.allocator, "#!\na\n\n#!\nb\n");
    defer rope.deinit(t.allocator);
    const cells = find(a, &rope, &spec);
    try t.expectEqual(1, home(cells, 0).?);
    try t.expectEqual(null, home(cells, 1));
    try t.expectEqual(1, home(cells, 2).?);
    try t.expectEqual(1, home(cells, 3).?);
    try t.expectEqual(null, home(cells, 4));
    try t.expectEqual(4, home(cells, 5).?);
}

test "an edit breaks a marker it changes or joins, but may take its whole cell" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const spec: Spec = .{ .marker = "#!" };
    var old: Rope = .fromSlice(t.allocator, "#!\na\n\n#!\nb\n");
    defer old.deinit(t.allocator);
    const before = marks(a, &old, find(a, &old, &spec));
    for ([_]struct { []const u8, Edit, bool }{
        // `3J` on `a`.
        .{ "#!\na #!\nb\n", .init(4, 6, 4, 5), true },
        // `dj` on the blank line.
        .{ "#!\na\nb\n", .init(5, 9, 5, 5), true },
        // Backspace at the start of `a`.
        .{ "#!a\n\n#!\nb\n", .init(2, 3, 2, 2), true },
        // `dd` on the blank line, and `dG` on `a`.
        .{ "#!\na\n#!\nb\n", .init(5, 6, 5, 5), false },
        .{ "#!\n", .init(3, 11, 3, 3), false },
    }) |case| {
        var new: Rope = .fromSlice(t.allocator, case[0]);
        defer new.deinit(t.allocator);
        try t.expectEqual(case[2], broken(&new, before, &.{case[1]}));
    }
}

test "cells leave out the markers and the blank lines between them" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const spec: Spec = .{ .marker = "#!", .label = "[ ]", .plain = &.{.{ .tag = "[md]", .label = "Markdown" }} };
    var rope: Rope = .fromSlice(t.allocator, "#!\na\n\n\n#! [md] t\nb\n\n#!\n\n");
    defer rope.deinit(t.allocator);
    const cells = find(arena.allocator(), &rope, &spec);
    try t.expectEqual(3, cells.len);
    try t.expectEqualDeep(Cell{ .head = 0, .first = 1, .last = 2, .label = "[ ]" }, cells[0]);
    try t.expectEqual(5, cells[1].last);
    try t.expect(cells[1].plain);
    try t.expectEqualStrings("t", cells[1].title);
    try t.expectEqualStrings("Markdown", cells[1].label);
    // An empty cell has an empty line.
    try t.expectEqual(8, cells[2].first);
    try t.expectEqual(8, cells[2].last);
    try t.expectEqual(5, nearest(cells, 4, true).?);
    try t.expectEqual(2, nearest(cells, 4, false).?);
    try t.expectEqual(1, nearest(cells, 0, false).?);
    try t.expectEqual(8, nearest(cells, 9, true).?);

    var bare: Rope = .fromSlice(t.allocator, "x\n#!");
    defer bare.deinit(t.allocator);
    const two = find(arena.allocator(), &bare, &spec);
    try t.expectEqual(null, two[0].head);
    try t.expectEqual(1, two[1].bottom());
    try t.expectEqual(0, nearest(two, 1, true).?);
}
