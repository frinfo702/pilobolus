//! Checks the name table against the Rust one (`testdata/index/names.jsonl`, written by
//! `crates/editor_index/tests/zig_fixtures.rs`): bulk-built tables grown through the delta,
//! with the hits and scores of every search.

const std = @import("std");
const t = std.testing;
const Value = std.json.Value;
const testdata = @import("../testdata.zig");
const names = @import("names.zig");

fn optId(v: Value) ?u32 {
    return if (v == .null) null else @intCast(v.integer);
}

test "the name table answers as the Rust one" {
    const gpa = t.allocator;
    var lines = testdata.lines(testdata.index_names);
    var n: usize = 0;
    var searches: usize = 0;
    while (lines.next()) |line| : (n += 1) {
        const parsed = try std.json.parseFromSlice(Value, gpa, line, .{});
        defer parsed.deinit();
        const case = parsed.value.object;
        var b: names.Builder = .init(gpa);
        for (case.get("base").?.array.items) |e| b.push(@intCast(e.array.items[0].integer), e.array.items[1].string);
        var table = b.finish();
        defer table.deinit();
        for (case.get("steps").?.array.items, 0..) |step, i| {
            if (step == .string) {
                table.compact();
                continue;
            }
            const o = step.object;
            if (o.get("insert")) |ins| {
                const got = table.insert(ins.array.items[0].string, @intCast(ins.array.items[1].integer));
                try t.expectEqual(o.get("got").?.integer, got);
                continue;
            }
            searches += 1;
            const a = o.get("search").?.array.items;
            const mode = std.meta.stringToEnum(names.MatchMode, a[1].string).?;
            const hits = table.search(gpa, a[0].string, mode, a[2].bool, @intCast(a[3].integer));
            defer gpa.free(hits);
            const want = o.get("hits").?.array.items;
            errdefer std.debug.print("case {d} step {d}: {s} {s} {} {d}\n", .{ n, i, a[0].string, a[1].string, a[2].bool, a[3].integer });
            try t.expectEqual(want.len, hits.len);
            for (want, hits) |w, h| {
                try t.expectEqual(w.array.items[0].integer, h.id);
                try t.expectEqualStrings(w.array.items[1].string, h.name);
                try t.expectEqual(w.array.items[2].integer, h.score);
            }
            const g = o.get("get").?.array.items;
            try t.expectEqual(optId(g[1]), table.get(g[0].string));
        }
        try t.expectEqual(case.get("len").?.integer, @as(i64, @intCast(table.len())));
        try t.expectEqual(case.get("max_id").?.integer, table.max_id);
    }
    try t.expect(n == 60 and searches > 300);
}
