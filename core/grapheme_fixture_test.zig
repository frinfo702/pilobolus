//! Replays `testdata/core/grapheme.jsonl`: on texts of every kind of cluster and word class,
//! each `grapheme` function and selection operation must return what the Rust `editor_core`
//! returned. Cluster boundaries do not depend on how the rope splits its chunks, so this runs
//! in the small-chunk build too, where clusters cross chunks all the time.

const std = @import("std");
const t = std.testing;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const testdata = @import("../testdata.zig");
const Rope = @import("../rope/rope.zig").Rope;
const g = @import("grapheme.zig");
const command = @import("command.zig");
const selection = @import("selection.zig");
const SelectionRange = selection.SelectionRange;
const SelectionSet = selection.SelectionSet;

test "grapheme functions match the Rust fixtures" {
    const gpa = t.allocator;
    var cases = testdata.lines(testdata.core_grapheme);
    var n: usize = 0;
    while (cases.next()) |line| : (n += 1) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const case = (try std.json.parseFromSliceLeaky(Value, arena.allocator(), line, .{})).object;
        checkCase(gpa, case) catch |err| {
            std.debug.print("case {d}: {s}\n", .{ n, line[0..@min(line.len, 400)] });
            return err;
        };
    }
    try t.expectEqual(150, n);
}

fn int(comptime T: type, v: Value) T {
    return @intCast(v.integer);
}

fn optInt(comptime T: type, v: Value) ?T {
    return if (v == .null) null else int(T, v);
}

fn range(v: Value) ?command.ByteRange {
    if (v == .null) return null;
    return .{ .start = int(usize, v.array.items[0]), .end = int(usize, v.array.items[1]) };
}

fn dir(forward: Value) command.Direction {
    return if (forward.bool) .forward else .backward;
}

fn kind(long: Value) command.WordKind {
    return if (long.bool) .long_word else .word;
}

fn scope(around: Value) command.TextObjectScope {
    return if (around.bool) .around else .inside;
}

fn sel(v: Value) SelectionRange {
    const a = v.array.items;
    return .{ .anchor = int(usize, a[0]), .head = int(usize, a[1]), .goal_column = optInt(u32, a[2]) };
}

fn expectSel(want: Value, got: SelectionRange) !void {
    try t.expectEqual(sel(want), got);
}

fn expectSels(want: Value, got: []const SelectionRange) !void {
    try t.expectEqual(want.array.items.len, got.len);
    for (want.array.items, got) |w, r| try expectSel(w, r);
}

/// The offsets of `text` that start a character, and its end.
fn charOffsets(gpa: Allocator, text: []const u8) ![]usize {
    var out: std.ArrayList(usize) = .empty;
    for (text, 0..) |b, i| if (b & 0xC0 != 0x80) try out.append(gpa, i);
    try out.append(gpa, text.len);
    return out.toOwnedSlice(gpa);
}

fn checkCase(gpa: Allocator, case: std.json.ObjectMap) !void {
    const text = case.get("text").?.string;
    var rope = Rope.fromSlice(gpa, text);
    defer rope.deinit(gpa);
    const offs = try charOffsets(gpa, text);
    defer gpa.free(offs);

    for (0..text.len + 1) |o| {
        errdefer std.debug.print("offset {d}\n", .{o});
        try t.expectEqual(int(usize, case.get("next").?.array.items[o]), g.nextGraphemeBoundary(&rope, o));
        try t.expectEqual(int(usize, case.get("prev").?.array.items[o]), g.prevGraphemeBoundary(&rope, o));
        try t.expectEqual(int(usize, case.get("ensure_prev").?.array.items[o]), g.ensureGraphemeBoundaryPrev(&rope, o));
        try t.expectEqual(int(usize, case.get("ensure_next").?.array.items[o]), g.ensureGraphemeBoundaryNext(&rope, o));
    }
    for (case.get("nth").?.array.items) |v| {
        const q = v.array.items;
        try t.expectEqual(int(usize, q[2]), g.nthNextGraphemeBoundary(&rope, int(usize, q[0]), int(usize, q[1])));
        try t.expectEqual(int(usize, q[3]), g.nthPrevGraphemeBoundary(&rope, int(usize, q[0]), int(usize, q[1])));
    }
    for (case.get("columns").?.array.items, offs) |v, o| {
        errdefer std.debug.print("column at {d}\n", .{o});
        const q = v.array.items;
        try t.expectEqual(int(u32, q[0]), g.graphemeColumn(&rope, o));
        try t.expectEqual(int(u32, q[1]), g.displayColumn(&rope, o));
        try t.expectEqual(int(u32, q[2]), g.displayColumnWithTab(&rope, o, 8));
    }
    for (case.get("at_column").?.array.items) |v| {
        const q = v.array.items;
        const row = int(u32, q[0]);
        const col = int(u32, q[1]);
        errdefer std.debug.print("row {d} col {d}\n", .{ row, col });
        try t.expectEqual(optInt(usize, q[2]), g.offsetAtGraphemeColumn(&rope, row, col));
        try t.expectEqual(optInt(usize, q[3]), g.offsetAtDisplayColumnCovering(&rope, row, col));
        try t.expectEqual(optInt(usize, q[4]), g.offsetAtDisplayColumnCoveringWithTab(&rope, row, col, 2));
    }
    for (case.get("word_moves").?.array.items) |v| {
        const q = v.array.items;
        const k = kind(q[4]);
        const motion: g.WordMotion = switch (int(u8, q[3])) {
            0 => .{ .next_start = k },
            1 => .{ .next_end = k },
            2 => .{ .prev_start = k },
            else => .{ .prev_end = k },
        };
        const got = g.wordMoveStep(&rope, int(usize, q[0]), int(usize, q[1]), int(usize, q[2]), motion);
        errdefer std.debug.print("word move {f}\n", .{std.json.fmt(v, .{})});
        try t.expectEqual(int(usize, q[5]), got.anchor);
        try t.expectEqual(int(usize, q[6]), got.head);
    }
    for (case.get("find_chars").?.array.items) |v| {
        const q = v.array.items;
        errdefer std.debug.print("find char {f}\n", .{std.json.fmt(v, .{})});
        try t.expectEqual(optInt(usize, q[5]), g.findCharOffset(&rope, int(usize, q[0]), int(u21, q[1]), dir(q[2]), q[3].bool, int(usize, q[4])));
    }
    for (case.get("brackets").?.array.items, offs) |v, o| {
        errdefer std.debug.print("bracket at {d}\n", .{o});
        try t.expectEqual(optInt(usize, v), g.findMatchingBracket(&rope, o));
    }
    for (case.get("word_objects").?.array.items) |v| {
        const q = v.array.items;
        errdefer std.debug.print("word object {f}\n", .{std.json.fmt(v, .{})});
        try t.expectEqual(range(q[3]), g.wordTextObject(&rope, int(usize, q[0]), kind(q[1]), scope(q[2])));
    }
    for (case.get("pairs").?.array.items) |v| {
        const q = v.array.items;
        errdefer std.debug.print("pair {f}\n", .{std.json.fmt(v, .{})});
        try t.expectEqual(range(q[4]), g.surroundingPairTextObject(&rope, int(usize, q[0]), int(u21, q[1]), int(u21, q[2]), scope(q[3])));
    }
    for (case.get("paragraphs").?.array.items) |v| {
        const q = v.array.items;
        errdefer std.debug.print("paragraph {f}\n", .{std.json.fmt(v, .{})});
        try t.expectEqual(range(q[2]), g.paragraphTextObject(&rope, int(usize, q[0]), scope(q[1]), ""));
    }
    const targets = [_]command.VimWordTarget{ .next_start, .next_end, .prev_start, .prev_end };
    const ops = [_]?command.VimMotionOp{ null, .delete, .change, .yank };
    for (case.get("vim_words").?.array.items) |v| {
        const q = v.array.items;
        errdefer std.debug.print("vim word {f}\n", .{std.json.fmt(v, .{})});
        try t.expectEqual(int(usize, q[5]), g.vimWordMotionOffset(&rope, int(usize, q[0]), targets[int(usize, q[1])], kind(q[2]), int(usize, q[3]), ops[int(usize, q[4])]));
    }
    for (case.get("move_paragraphs").?.array.items) |v| {
        const q = v.array.items;
        errdefer std.debug.print("move paragraph {f}\n", .{std.json.fmt(v, .{})});
        try t.expectEqual(int(usize, q[3]), g.moveParagraphOffset(&rope, int(usize, q[0]), dir(q[1]), int(usize, q[2])));
    }
    for (case.get("searches").?.array.items) |v| {
        const q = v.array.items;
        errdefer std.debug.print("search {f}\n", .{std.json.fmt(v, .{})});
        try t.expectEqual(range(q[4]), g.searchLiteralNext(gpa, &rope, int(usize, q[0]), q[1].string, dir(q[2]), int(usize, q[3])));
    }
    for (case.get("ranges").?.array.items) |v| {
        const q = v.array.items;
        errdefer std.debug.print("range {f}\n", .{std.json.fmt(v, .{})});
        const r = sel(q[0]);
        const other = sel(q[1]);
        try t.expectEqual(int(usize, q[2]), r.cursor(&rope));
        try expectSel(q[5], r.putCursor(&rope, int(usize, q[3]), q[4].bool));
        try expectSel(q[6], r.graphemeAligned(&rope));
        try expectSel(q[7], r.minWidth1(&rope));
        try t.expectEqual(q[8].bool, r.overlaps(other));
        try expectSel(q[9], r.merge(other));
    }
    const modes = [_]command.Mode{ .normal, .select, .insert };
    for (case.get("sets").?.array.items) |v| {
        const q = v.array.items;
        errdefer std.debug.print("set {f}\n", .{std.json.fmt(v, .{})});
        const input = try gpa.alloc(SelectionRange, q[0].array.items.len);
        defer gpa.free(input);
        for (input, q[0].array.items) |*r, w| r.* = sel(w);
        var set = SelectionSet.init(gpa, input, int(usize, q[1]));
        defer set.deinit(gpa);
        try expectSels(q[3], set.items());
        try t.expectEqual(int(usize, q[4]), set.primary_index);
        set.ensureInvariants(&rope, modes[int(usize, q[2])]);
        try expectSels(q[5], set.items());
        try t.expectEqual(int(usize, q[6]), set.primary_index);
    }
}
