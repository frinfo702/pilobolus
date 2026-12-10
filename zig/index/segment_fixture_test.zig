//! Replays the trigram store operations `crates/editor_index/tests/zig_fixtures.rs` ran
//! against the Rust store (`testdata/index/segment.jsonl`) and checks the candidates of each
//! search, the live files and the counts after every step. The file formats differ; what is
//! stored must not.

const std = @import("std");
const t = std.testing;
const Value = std.json.Value;
const testdata = @import("../testdata.zig");
const trigram = @import("trigram.zig");
const segment = @import("segment.zig");
const IdSet = @import("idset.zig").IdSet;

/// A query as the generator writes it: `"all"`, `{"tri": n}`, `{"and": [...]}`, `{"or": [...]}`.
fn queryOf(arena: std.mem.Allocator, v: Value) !trigram.Query {
    if (v == .string) return .all;
    const o = v.object;
    if (o.get("tri")) |x| return .{ .tri = @intCast(x.integer) };
    const tag: std.meta.Tag(trigram.Query), const items = if (o.get("and")) |a| .{ .@"and", a.array.items } else .{ .@"or", o.get("or").?.array.items };
    const parts = try arena.alloc(trigram.Query, items.len);
    for (parts, items) |*p, item| p.* = try queryOf(arena, item);
    return if (tag == .@"and") .{ .@"and" = parts } else .{ .@"or" = parts };
}

fn expectIds(want: Value, got: *const IdSet) !void {
    try t.expectEqual(want.array.items.len, got.len());
    for (want.array.items, got.ids.items) |w, g| try t.expectEqual(w.integer, g);
}

test "the trigram store keeps what the Rust one keeps" {
    const gpa = t.allocator;
    var lines = testdata.lines(testdata.index_segment);
    var n: usize = 0;
    var scratch: trigram.Scratch = .init(gpa);
    defer scratch.deinit();
    while (lines.next()) |line| : (n += 1) {
        const parsed = try std.json.parseFromSlice(Value, gpa, line, .{});
        defer parsed.deinit();
        const case = parsed.value.object;
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const queries = case.get("queries").?.array.items;
        const composite = case.get("composite").?.array.items;
        const compiled = try arena.alloc(trigram.Query, queries.len + composite.len);
        for (compiled[0..queries.len], queries) |*c, q| c.* = .literal(arena, q.string);
        for (compiled[queries.len..], composite) |*c, q| c.* = try queryOf(arena, q);
        const flush_files: u64 = @intCast(case.get("flush_files").?.integer);

        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(t.io, ".", arena);
        var store = try segment.SegmentStore.open(gpa, t.io, root);
        defer store.deinit();
        store.setFlushFiles(flush_files);

        for (case.get("steps").?.array.items, 0..) |step, i| {
            errdefer std.debug.print("case {d} step {d}\n", .{ n, i });
            const op = step.object.get("op").?;
            if (op == .string) {
                if (std.mem.eql(u8, op.string, "clear")) {
                    try store.clear();
                } else {
                    store.deinit();
                    store = try segment.SegmentStore.open(gpa, t.io, root);
                    store.setFlushFiles(flush_files);
                }
            } else if (op.object.get("insert")) |a| {
                const text = a.array.items[1].string;
                store.insert(@intCast(a.array.items[0].integer), scratch.extract(text), text.len);
            } else if (op.object.get("remove")) |id| {
                store.remove(@intCast(id.integer));
            } else if (op.object.get("flush")) |should| {
                try t.expectEqual(should.bool, store.shouldFlush());
                try store.flush();
            } else {
                try t.expectEqual(op.object.get("merge").?.bool, try store.mergeStep());
            }
            try t.expectEqual(compiled.len, step.object.get("candidates").?.array.items.len);
            for (step.object.get("candidates").?.array.items, compiled) |want, *q| {
                var got = try store.candidates(gpa, q);
                defer got.deinit(gpa);
                try expectIds(want, &got);
            }
            var live = store.liveFiles(gpa);
            defer live.deinit(gpa);
            try expectIds(step.object.get("live").?, &live);
            const stats = store.stats();
            const want = step.object.get("stats").?.array.items;
            try t.expectEqual(want[0].integer, @as(i64, @intCast(stats.segments)));
            try t.expectEqual(want[1].integer, @as(i64, @intCast(stats.delta_files)));
            try t.expectEqual(want[2].integer, @as(i64, @intCast(stats.tombstones)));
        }
        try store.verify();
    }
    try t.expectEqual(30, n);
}
