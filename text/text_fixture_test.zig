//! Replays `testdata/crdt/text.jsonl`: replicas of a buffer that edit, undo, redo and receive
//! each other's operations as the Rust `text` crate did must produce the same operations,
//! texts, anchors and versions, and resolve them the same way once they converge. That ran
//! without upstream's test-only 16-byte insertion limit, which shapes the operations, so this
//! runs only in the full-size test build.

const std = @import("std");
const t = std.testing;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const testdata = @import("../testdata.zig");
const clock = @import("../clock/clock.zig");
const text_ = @import("text.zig");
const Buffer = text_.Buffer;
const BufferSnapshot = text_.BufferSnapshot;
const Operation = text_.Operation;
const Anchor = text_.Anchor;
const Point = text_.Point;
const EditSpec = text_.EditSpec;
const dim = text_.dim;

test "text matches the Rust fixtures, at full size" {
    if (text_.max_insertion_len != std.math.maxInt(u32)) return error.SkipZigTest;
    const gpa = t.allocator;
    var cases = testdata.lines(testdata.crdt_text);
    var n: usize = 0;
    while (cases.next()) |line| : (n += 1) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const case = (try std.json.parseFromSliceLeaky(Value, arena.allocator(), line, .{})).object;
        checkCase(gpa, case) catch |err| {
            std.debug.print("case {d}\n", .{n});
            return err;
        };
    }
    try t.expectEqual(60, n);
}

fn int(comptime T: type, v: Value) T {
    return @intCast(v.integer);
}

fn point(v: Value) Point {
    return .init(int(u32, v.array.items[0]), int(u32, v.array.items[1]));
}

fn expectLamport(want: Value, got: clock.Lamport) !void {
    try t.expectEqual(int(u16, want.array.items[0]), got.replica_id.int());
    try t.expectEqual(int(u32, want.array.items[1]), got.value);
}

fn expectVersion(want: Value, got: *const clock.Global) !void {
    var it = got.iterator();
    for (want.array.items) |w| try expectLamport(w, it.next() orelse return error.TestExpectedEqual);
    try t.expect(it.next() == null);
}

fn expectOp(want: Value, got: *const Operation) !void {
    switch (got.*) {
        .edit => |*e| {
            const w = (want.object.get("edit") orelse return error.TestExpectedEqual).object;
            try expectLamport(w.get("timestamp").?, e.timestamp);
            try expectVersion(w.get("version").?, &e.version);
            const ranges = w.get("ranges").?.array.items;
            try t.expectEqual(ranges.len, e.ranges.len);
            for (ranges, e.ranges) |r, g| {
                try t.expectEqual(int(usize, r.array.items[0]), g.start);
                try t.expectEqual(int(usize, r.array.items[1]), g.end);
            }
            const new_text = w.get("new_text").?.array.items;
            try t.expectEqual(new_text.len, e.new_text.len);
            for (new_text, e.new_text) |s, g| try t.expectEqualStrings(s.string, g);
        },
        .undo => |*u| {
            const w = (want.object.get("undo") orelse return error.TestExpectedEqual).object;
            try expectLamport(w.get("timestamp").?, u.timestamp);
            try expectVersion(w.get("version").?, &u.version);
            // The Rust counts are a map, written sorted; compare them as a set.
            const counts = w.get("counts").?.array.items;
            try t.expectEqual(counts.len, u.counts.len);
            for (counts) |c| {
                const id = c.array.items[0].array.items;
                const found = for (u.counts) |g| {
                    if (g.edit_id.replica_id.int() == int(u16, id[0]) and g.edit_id.value == int(u32, id[1])) break g;
                } else return error.TestExpectedEqual;
                try t.expectEqual(int(u32, c.array.items[1]), found.count);
            }
        },
    }
}

fn expectText(gpa: Allocator, want: []const u8, s: *const BufferSnapshot) !void {
    const got = s.text(gpa);
    defer gpa.free(got);
    try t.expectEqualStrings(want, got);
}

const Taken = struct { replica: usize, snapshot: BufferSnapshot };

fn checkCase(gpa: Allocator, case: std.json.ObjectMap) !void {
    const replica_count = int(usize, case.get("replicas").?);
    const base = case.get("base").?.string;
    const buffer_id = try text_.BufferId.init(1);

    var buffers: std.ArrayList(Buffer) = .empty;
    defer {
        for (buffers.items) |*b| b.deinit(gpa);
        buffers.deinit(gpa);
    }
    for (0..replica_count) |i| {
        var b = Buffer.init(gpa, .init(@intCast(i)), buffer_id, base);
        b.setGroupInterval(0);
        try buffers.append(gpa, b);
    }
    var ops: std.ArrayList(Operation) = .empty;
    defer {
        for (ops.items) |*op| op.deinit(gpa);
        ops.deinit(gpa);
    }
    var anchors: std.ArrayList(Anchor) = .empty;
    defer anchors.deinit(gpa);
    var versions: std.ArrayList(Taken) = .empty;
    defer {
        for (versions.items) |*v| v.snapshot.deinit(gpa);
        versions.deinit(gpa);
    }

    for (case.get("steps").?.array.items, 0..) |step_value, step_ix| {
        errdefer std.debug.print("step {d}\n", .{step_ix});
        const step = step_value.object;
        const r = int(usize, step.get("replica").?);
        const b = &buffers.items[r];
        if (step.get("edit")) |edit_value| {
            const items = edit_value.array.items;
            const edits = try gpa.alloc(EditSpec, items.len);
            defer gpa.free(edits);
            for (edits, items) |*e, v| e.* = .{
                .start = int(usize, v.array.items[0]),
                .end = int(usize, v.array.items[1]),
                .text = v.array.items[2].string,
            };
            try ops.append(gpa, b.edit(gpa, edits));
            try expectOp(step.get("op").?, &ops.items[ops.items.len - 1]);
        } else if (step.get("undo") != null or step.get("redo") != null) {
            const result = if (step.get("undo") != null) b.undo(gpa) else b.redo(gpa);
            if (result) |res| {
                try ops.append(gpa, res.op);
                try expectOp(step.get("op") orelse return error.TestExpectedEqual, &ops.items[ops.items.len - 1]);
            } else try t.expect(step.get("op") == null);
        } else if (step.get("deliver")) |indices| {
            const delivered = try gpa.alloc(Operation, indices.array.items.len);
            defer gpa.free(delivered);
            for (delivered, indices.array.items) |*op, i| op.* = ops.items[int(usize, i)].clone(gpa);
            b.applyOps(gpa, delivered);
            try t.expectEqual(int(usize, step.get("deferred").?), b.deferredOpsLen());
        } else if (step.get("anchor")) |anchor_value| {
            const q = anchor_value.array.items;
            const anchor = b.snapshot.anchorAt(int(usize, q[0]), if (q[1].bool) .left else .right);
            const want = step.get("result").?.array.items;
            try expectLamport(want[0], anchor.timestamp);
            try t.expectEqual(int(u32, want[1]), anchor.offset);
            try t.expectEqual(want[2].bool, anchor.bias == .left);
            try anchors.append(gpa, anchor);
        } else if (step.get("version")) |version_value| {
            try expectVersion(version_value, &b.snapshot.version);
            try versions.append(gpa, .{ .replica = r, .snapshot = b.snapshot.clone(gpa) });
        } else return error.TestUnexpectedResult;
        try expectText(gpa, step.get("text").?.string, &b.snapshot);
        b.checkInvariants(gpa);
    }

    // Deliver everything everywhere: the replicas converge.
    const text = case.get("text").?.string;
    for (buffers.items) |*b| {
        const all = try gpa.alloc(Operation, ops.items.len);
        defer gpa.free(all);
        for (all, ops.items) |*op, *src| op.* = src.clone(gpa);
        b.applyOps(gpa, all);
        try expectText(gpa, text, &b.snapshot);
        try t.expectEqual(0, b.deferredOpsLen());
        b.checkInvariants(gpa);
    }

    const s0 = &buffers.items[0].snapshot;
    for (case.get("anchors").?.array.items, anchors.items) |want, *a| {
        try t.expectEqual(int(usize, want.array.items[0]), s0.offsetForAnchor(a));
        try t.expectEqual(point(want.array.items[1]), s0.summaryForAnchor(dim.Point, a));
    }

    for (case.get("versions").?.array.items, versions.items) |want_value, *taken| {
        const want = want_value.object;
        const s = &buffers.items[taken.replica].snapshot;
        const old = &taken.snapshot.version;
        {
            var it = s.editsSince(dim.Offset, gpa, old);
            defer it.deinit();
            for (want.get("edits").?.array.items) |w| {
                const e = it.next() orelse return error.TestExpectedEqual;
                const q = w.array.items;
                try t.expectEqual(int(usize, q[0]), e.old.start);
                try t.expectEqual(int(usize, q[1]), e.old.end);
                try t.expectEqual(int(usize, q[2]), e.new.start);
                try t.expectEqual(int(usize, q[3]), e.new.end);
            }
            try t.expect(it.next() == null);
        }
        {
            var it = s.editsSince(dim.Point, gpa, old);
            defer it.deinit();
            for (want.get("points").?.array.items) |w| {
                const e = it.next() orelse return error.TestExpectedEqual;
                const q = w.array.items;
                try t.expectEqual(point(q[0]), e.old.start);
                try t.expectEqual(point(q[1]), e.old.end);
                try t.expectEqual(point(q[2]), e.new.start);
                try t.expectEqual(point(q[3]), e.new.end);
            }
            try t.expect(it.next() == null);
        }
        try t.expectEqual(want.get("has_edits").?.bool, s.hasEditsSince(old));
        var old_rope = s.ropeForVersion(gpa, old);
        defer old_rope.deinit(gpa);
        const old_text = old_rope.toOwnedSlice(gpa);
        defer gpa.free(old_text);
        try t.expectEqualStrings(want.get("old_text").?.string, old_text);
    }
}
