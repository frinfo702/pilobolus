//! Replays `testdata/core/diff.jsonl`: line and slice diffs must come out as `similar` gave
//! them, op for op.

const std = @import("std");
const t = std.testing;
const testdata = @import("../testdata.zig");
const diff = @import("diff.zig");

test "diffs match the Rust fixtures" {
    const gpa = t.allocator;
    var cases = testdata.lines(testdata.core_diff);
    var n: usize = 0;
    var line_cases: usize = 0;
    while (cases.next()) |line| : (n += 1) {
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, line, .{});
        defer parsed.deinit();
        const case = parsed.value.object;
        const old = case.get("old").?.string;
        const new = case.get("new").?.string;
        const want, const ops = if (case.get("lines")) |w| blk: {
            line_cases += 1;
            break :blk .{ w, diff.diffLines(gpa, old, new) };
        } else .{
            case.get("slices").?,
            diff.captureDiff(gpa, diff.SliceEql(u8){ .old = old, .new = new }, old.len, new.len),
        };
        defer gpa.free(ops);
        errdefer std.debug.print("case {d}: {f} -> {f}\n", .{ n, std.json.fmt(old, .{}), std.json.fmt(new, .{}) });
        try t.expectEqual(want.array.items.len, ops.len);
        for (want.array.items, ops) |w, op| {
            const a = w.array.items;
            try t.expectEqualStrings(a[0].string, @tagName(op.tag));
            try t.expectEqual(@as(usize, @intCast(a[1].integer)), op.old_index);
            try t.expectEqual(@as(usize, @intCast(a[2].integer)), op.old_len);
            try t.expectEqual(@as(usize, @intCast(a[3].integer)), op.new_index);
            try t.expectEqual(@as(usize, @intCast(a[4].integer)), op.new_len);
        }
    }
    try t.expectEqual(401, n);
    try t.expectEqual(200, line_cases);
}
