//! Replays `testdata/crdt/clock.jsonl`: versions built from the same timestamps must answer
//! every query, merge and format as the Rust `clock` crate did.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const testdata = @import("../testdata.zig");
const clock = @import("clock.zig");
const Global = clock.Global;
const Lamport = clock.Lamport;

test "clock matches the Rust fixtures" {
    const gpa = std.testing.allocator;
    var cases = testdata.lines(testdata.crdt_clock);
    var n: usize = 0;
    while (cases.next()) |line| : (n += 1) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const case = (try std.json.parseFromSliceLeaky(Value, arena.allocator(), line, .{})).object;
        checkCase(gpa, arena.allocator(), case) catch |err| {
            std.debug.print("case {d}: {s}\n", .{ n, line });
            return err;
        };
    }
    try std.testing.expectEqual(300, n);
}

fn checkCase(gpa: Allocator, arena: Allocator, case: std.json.ObjectMap) !void {
    const t = std.testing;
    var a = try Global.fromLamports(gpa, try lamports(arena, case.get("a_ops").?));
    defer a.deinit(gpa);
    var b = try Global.fromLamports(gpa, try lamports(arena, case.get("b_ops").?));
    defer b.deinit(gpa);
    try expectValues(case.get("a").?, &a);
    try expectValues(case.get("b").?, &b);

    var joined = try a.clone(gpa);
    defer joined.deinit(gpa);
    try joined.join(gpa, &b);
    try expectValues(case.get("join").?, &joined);
    var met = try a.clone(gpa);
    defer met.deinit(gpa);
    try met.meet(gpa, &b);
    try expectValues(case.get("meet").?, &met);
    var met_twice = try b.clone(gpa);
    defer met_twice.deinit(gpa);
    try met_twice.meet(gpa, &met);
    try expectValues(case.get("meet_twice").?, &met_twice);

    try t.expectEqual(case.get("observed_any").?.bool, a.observedAny(&b));
    try t.expectEqual(case.get("observed_all").?.bool, a.observedAll(&b));
    try t.expectEqual(case.get("changed_since").?.bool, a.changedSince(&b));
    try t.expectEqual(case.get("eq").?.bool, a.eql(&b));
    const want_recent = case.get("most_recent").?;
    if (a.mostRecent()) |got| {
        try t.expect(got.eql(lamport(want_recent)));
    } else try t.expectEqual(Value.null, want_recent);
    try t.expectFmt(case.get("debug").?.string, "{f}", .{&a});

    const probe = lamport(case.get("probe").?);
    try t.expectEqual(case.get("observed").?.bool, a.observed(probe));
    try t.expectFmt(case.get("probe_debug").?.string, "{f}", .{probe});
    var c: Lamport = .init(probe.replica_id);
    const a_ops = case.get("a_ops").?.array.items;
    c.observe(if (a_ops.len > 0) lamport(a_ops[0]) else Lamport.min);
    const ticked = c.tick();
    try t.expect(ticked.eql(lamport(case.get("ticked").?)));
    try t.expect(c.eql(lamport(case.get("clock").?)));
    try t.expectEqual(@as(u64, @intCast(case.get("as_u64").?.integer)), ticked.asU64());
    try t.expectEqualStrings(case.get("cmp").?.string, switch (probe.order(ticked)) {
        .lt => "Less",
        .eq => "Equal",
        .gt => "Greater",
    });
}

fn lamport(v: Value) Lamport {
    const pair = v.array.items;
    return .{ .replica_id = .init(@intCast(pair[0].integer)), .value = @intCast(pair[1].integer) };
}

fn lamports(arena: Allocator, v: Value) ![]Lamport {
    const out = try arena.alloc(Lamport, v.array.items.len);
    for (out, v.array.items) |*l, item| l.* = lamport(item);
    return out;
}

fn expectValues(want: Value, g: *const Global) !void {
    var got: std.ArrayList(u32) = .empty;
    defer got.deinit(std.testing.allocator);
    var it = g.iterator();
    while (it.next()) |l| try got.append(std.testing.allocator, l.value);
    try std.testing.expectEqual(want.array.items.len, got.items.len);
    for (want.array.items, got.items) |w, v| try std.testing.expectEqual(@as(u32, @intCast(w.integer)), v);
}
