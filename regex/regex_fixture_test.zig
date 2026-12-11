//! Checks the regular expressions against Rust's `regex::bytes::Regex`
//! (`testdata/index/regex.jsonl`, written by `crates/editor_index/tests/zig_fixtures.rs`):
//! which patterns compile, and the matches `find_iter` gives.

const std = @import("std");
const t = std.testing;
const Value = std.json.Value;
const testdata = @import("../testdata.zig");
const regex = @import("regex.zig");

fn textOf(gpa: std.mem.Allocator, v: Value) ![]u8 {
    if (v == .string) return gpa.dupe(u8, v.string);
    const out = try gpa.alloc(u8, v.array.items.len);
    for (v.array.items, out) |b, *o| o.* = @intCast(b.integer);
    return out;
}

test "the regular expressions match as Rust's" {
    const gpa = t.allocator;
    var scratch: regex.Scratch = .init(gpa);
    defer scratch.deinit();
    var lines = testdata.lines(testdata.index_regex);
    var n: usize = 0;
    var compiled: usize = 0;
    while (lines.next()) |line| : (n += 1) {
        const parsed = try std.json.parseFromSlice(Value, gpa, line, .{});
        defer parsed.deinit();
        const case = parsed.value.object;
        const pattern = case.get("pattern").?.string;
        const o = case.get("opts").?.array.items;
        const opts: regex.Options = .{
            .case_insensitive = o[0].bool,
            .multi_line = o[1].bool,
            .dot_matches_new_line = o[2].bool,
            .swap_greed = o[3].bool,
            .ignore_whitespace = o[4].bool,
        };
        errdefer std.debug.print("case {d}: pattern {s} opts {any}\n", .{ n, pattern, opts });
        if (!case.get("ok").?.bool) {
            try t.expectError(error.InvalidPattern, regex.Regex.compile(gpa, pattern, opts));
            continue;
        }
        var re = try regex.Regex.compile(gpa, pattern, opts);
        defer re.deinit();
        compiled += 1;
        for (case.get("texts").?.array.items) |pair| {
            const text = try textOf(gpa, pair.array.items[0]);
            defer gpa.free(text);
            errdefer std.debug.print("text {any}\n", .{text});
            var got: std.ArrayList([2]usize) = .empty;
            defer got.deinit(gpa);
            var it = re.findIter(&scratch, text);
            while (it.next()) |m| try got.append(gpa, .{ m.start, m.end });
            const want = pair.array.items[1].array.items;
            var want_spans = try gpa.alloc([2]usize, want.len);
            defer gpa.free(want_spans);
            for (want, 0..) |w, i| want_spans[i] = .{ @intCast(w.array.items[0].integer), @intCast(w.array.items[1].integer) };
            try t.expectEqualSlices([2]usize, want_spans, got.items);
        }
    }
    try t.expect(n > 1000 and compiled > 800);
}
