//! Replays `testdata/crdt/rope.jsonl`: a rope built by the same edits must hold the same text
//! and answer every query at the same positions as the Rust `rope` crate did. That ran with
//! full 128-byte chunks, and some answers depend on where chunks split (`clipPoint` finds
//! grapheme clusters within a chunk), so this runs only in the full-size test build.

const std = @import("std");
const t = std.testing;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const testdata = @import("../testdata.zig");
const rope_ = @import("rope.zig");
const Rope = rope_.Rope;
const Point = rope_.Point;
const PointUtf16 = rope_.PointUtf16;
const OffsetUtf16 = rope_.OffsetUtf16;
const TextSummary = rope_.TextSummary;
const Bias = rope_.Bias;
const dim = rope_.dim;

test "rope matches the Rust fixtures, at full size" {
    if (rope_.Bitmap != u128) return error.SkipZigTest;
    const gpa = t.allocator;
    var cases = testdata.lines(testdata.crdt_rope);
    var n: usize = 0;
    while (cases.next()) |line| : (n += 1) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const case = (try std.json.parseFromSliceLeaky(Value, arena.allocator(), line, .{})).object;
        checkCase(gpa, case) catch |err| {
            std.debug.print("case {d}: {s}\n", .{ n, line });
            return err;
        };
    }
    try t.expectEqual(120, n);
}

fn int(comptime T: type, v: Value) T {
    return @intCast(v.integer);
}

fn point(v: Value) Point {
    return .init(int(u32, v.array.items[0]), int(u32, v.array.items[1]));
}

fn pointUtf16(v: Value) PointUtf16 {
    return .init(int(u32, v.array.items[0]), int(u32, v.array.items[1]));
}

fn bias(left: Value) Bias {
    return if (left.bool) .left else .right;
}

fn checkCase(gpa: Allocator, case: std.json.ObjectMap) !void {
    var r = Rope.init(gpa);
    defer r.deinit(gpa);
    for (case.get("edits").?.array.items) |e| {
        const edit = e.array.items;
        r.replace(gpa, int(usize, edit[0]), int(usize, edit[1]), edit[2].string);
    }
    const text = r.toOwnedSlice(gpa);
    defer gpa.free(text);
    try t.expectEqualStrings(case.get("text").?.string, text);
    try expectSummary(case.get("summary").?, r.summary());

    for (case.get("line_lens").?.array.items, 0..) |want, row| {
        try t.expectEqual(int(u32, want), r.lineLen(@intCast(row)));
    }

    for (case.get("offsets").?.array.items) |v| {
        const q = v.array.items;
        const offset = int(usize, q[0]);
        try t.expectEqual(q[1].bool, r.isCharBoundary(offset));
        try t.expectEqual(int(usize, q[2]), r.clipOffset(offset, .left));
        try t.expectEqual(int(usize, q[3]), r.clipOffset(offset, .right));
        try t.expectEqual(point(q[4]), r.offsetToPoint(offset));
        try t.expectEqual(pointUtf16(q[5]), r.offsetToPointUtf16(offset));
        try t.expectEqual(OffsetUtf16.init(int(usize, q[6])), r.offsetToOffsetUtf16(offset));
    }

    for (case.get("points").?.array.items) |v| {
        const q = v.array.items;
        const p = point(q[0]);
        const left = r.clipPoint(p, .left);
        const right = r.clipPoint(p, .right);
        try t.expectEqual(point(q[1]), left);
        try t.expectEqual(point(q[2]), right);
        try t.expectEqual(int(usize, q[3]), r.pointToOffset(left));
        try t.expectEqual(pointUtf16(q[4]), r.pointToPointUtf16(right));
        try t.expectEqual(OffsetUtf16.init(int(usize, q[5])), r.pointToOffsetUtf16(left));
    }

    for (case.get("points_utf16").?.array.items) |v| {
        const q = v.array.items;
        const p = pointUtf16(q[0]);
        const clipped = r.clipPointUtf16(p, bias(q[1]));
        try t.expectEqual(pointUtf16(q[2]), clipped);
        try t.expectEqual(int(usize, q[3]), r.unclippedPointUtf16ToOffset(p));
        try t.expectEqual(point(q[4]), r.unclippedPointUtf16ToPoint(p));
        try t.expectEqual(point(q[5]), r.pointUtf16ToPoint(clipped));
        try t.expectEqual(int(usize, q[6]), r.pointUtf16ToOffset(clipped));
        try t.expectEqual(OffsetUtf16.init(int(usize, q[7])), r.pointUtf16ToOffsetUtf16(clipped));
    }

    for (case.get("offsets_utf16").?.array.items) |v| {
        const q = v.array.items;
        const clipped = r.clipOffsetUtf16(.init(int(usize, q[0])), bias(q[1]));
        try t.expectEqual(OffsetUtf16.init(int(usize, q[2])), clipped);
        try t.expectEqual(int(usize, q[3]), r.offsetUtf16ToOffset(clipped));
    }

    for (case.get("ranges").?.array.items) |v| {
        const q = v.array.items;
        var c = r.cursor(gpa, int(usize, q[0]));
        defer c.deinit();
        try expectSummary(q[2], c.summary(dim.TextSummary, int(usize, q[1])));
    }
}

fn expectSummary(want: Value, got: TextSummary) !void {
    const o = want.object;
    try t.expectEqual(int(usize, o.get("len").?), got.len);
    try t.expectEqual(int(usize, o.get("chars").?), got.chars);
    try t.expectEqual(int(usize, o.get("len_utf16").?), got.len_utf16.value);
    try t.expectEqual(point(o.get("lines").?), got.lines);
    try t.expectEqual(int(u32, o.get("first_line_chars").?), got.first_line_chars);
    try t.expectEqual(int(u32, o.get("last_line_chars").?), got.last_line_chars);
    try t.expectEqual(int(u32, o.get("last_line_len_utf16").?), got.last_line_len_utf16);
    try t.expectEqual(int(u32, o.get("longest_row").?), got.longest_row);
    try t.expectEqual(int(u32, o.get("longest_row_chars").?), got.longest_row_chars);
}
