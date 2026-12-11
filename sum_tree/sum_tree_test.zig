//! Ported from zed-industries/zed@344bcda06a42124147911e689684d48a8853ef6b,
//! `crates/sum_tree/src/sum_tree.rs` (its tests). Apache-2.0.
//!
//! The randomized tests draw from Zig's PRNG, not Rust's `StdRng`, so they make different
//! trees than upstream with the same seeds; what they check is the same.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const st = @import("sum_tree.zig");
const Bias = st.Bias;

const IntegersSummary = struct {
    count: usize = 0,
    sum: usize = 0,
    contains_even: bool = false,
    max: u8 = 0,

    pub fn zero() IntegersSummary {
        return .{};
    }

    pub fn addSummary(s: *IntegersSummary, other: *const IntegersSummary) void {
        s.count += other.count;
        s.sum += other.sum;
        s.contains_even = s.contains_even or other.contains_even;
        s.max = @max(s.max, other.max);
    }
};

/// Upstream's `u8` item, whose key is the `u8` dimension: the largest item so far.
const Int = struct {
    v: u8,

    pub const Summary = IntegersSummary;
    pub const Key = Max;

    pub fn summary(i: Int) IntegersSummary {
        return .{ .count = 1, .sum = i.v, .contains_even = i.v & 1 == 0, .max = i.v };
    }

    pub fn sortKey(i: Int) u8 {
        return i.v;
    }
};

const Max = struct {
    pub const Value = u8;
    pub fn zero() u8 {
        return 0;
    }
    pub fn add(v: *u8, s: *const IntegersSummary) void {
        v.* = s.max;
    }
};

const Count = struct {
    n: usize = 0,

    pub fn zero() Count {
        return .{};
    }

    pub fn addSummary(c: *Count, s: *const IntegersSummary) void {
        c.n += s.count;
    }

    pub fn order(a: Count, b: Count) std.math.Order {
        return std.math.order(a.n, b.n);
    }

    /// Seeks both a `Count` and an `IntegersSummary` position.
    pub fn cmpSeek(c: *const Count, location: anytype) std.math.Order {
        return std.math.order(c.n, if (@TypeOf(location.*) == Count) location.n else location.count);
    }
};

const Sum = struct {
    n: usize = 0,

    pub fn zero() Sum {
        return .{};
    }

    pub fn addSummary(c: *Sum, s: *const IntegersSummary) void {
        c.n += s.sum;
    }
};

const Tree = st.SumTree(Int);

fn ints(gpa: Allocator, vs: []const u8) []Int {
    const out = gpa.alloc(Int, vs.len) catch unreachable;
    for (out, vs) |*o, v| o.* = .{ .v = v };
    return out;
}

fn fromValues(gpa: Allocator, vs: []const u8) Tree {
    const items = ints(gpa, vs);
    defer gpa.free(items);
    return .fromSlice(gpa, items, {});
}

fn extendValues(t: *Tree, gpa: Allocator, vs: []const u8) void {
    const items = ints(gpa, vs);
    defer gpa.free(items);
    t.extendSlice(gpa, items, {});
}

fn values(gpa: Allocator, t: *const Tree) []u8 {
    const items = t.items(gpa);
    defer gpa.free(items);
    const out = gpa.alloc(u8, items.len) catch unreachable;
    for (out, items) |*o, i| o.* = i.v;
    return out;
}

fn expectValues(gpa: Allocator, expected: []const u8, t: *const Tree) !void {
    const got = values(gpa, t);
    defer gpa.free(got);
    try testing.expectEqualSlices(u8, expected, got);
}

fn expectItem(expected: ?u8, got: ?*const Int) !void {
    if (expected) |e| {
        try testing.expectEqual(e, (got orelse return error.TestExpectedEqual).v);
    } else try testing.expectEqual(null, got);
}

fn range(gpa: Allocator, start: u8, end: u8) []u8 {
    const out = gpa.alloc(u8, end - start) catch unreachable;
    for (out, start..) |*o, v| o.* = @intCast(v);
    return out;
}

test "extend and push tree" {
    const gpa = testing.allocator;
    var tree1: Tree = .init(gpa, {});
    defer tree1.deinit(gpa);
    const a = range(gpa, 0, 20);
    defer gpa.free(a);
    extendValues(&tree1, gpa, a);

    var tree2: Tree = .init(gpa, {});
    const b = range(gpa, 50, 100);
    defer gpa.free(b);
    extendValues(&tree2, gpa, b);

    tree1.append(gpa, tree2, {});
    const expected = try std.mem.concat(gpa, u8, &.{ a, b });
    defer gpa.free(expected);
    try expectValues(gpa, expected, &tree1);
}

const EvenFilter = struct {
    pub fn matches(_: EvenFilter, s: *const IntegersSummary) bool {
        return s.contains_even;
    }
};

test "random" {
    const gpa = testing.allocator;
    const num_operations = 5;
    for (0..100) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const rng = prng.random();

        var tree: Tree = .init(gpa, {});
        defer tree.deinit(gpa);
        {
            const new = randomValues(gpa, rng, rng.uintLessThan(usize, 10));
            defer gpa.free(new);
            extendValues(&tree, gpa, new);
        }

        for (0..num_operations) |_| {
            const len = tree.extent(Count, gpa, {}).n;
            const splice_end = rng.uintAtMost(usize, len);
            const splice_start = rng.uintAtMost(usize, splice_end);
            const new_items = randomValues(gpa, rng, rng.uintLessThan(usize, 10));
            defer gpa.free(new_items);
            const tree_end = tree.extent(Count, gpa, {});

            const old = values(gpa, &tree);
            defer gpa.free(old);
            const reference = try std.mem.concat(gpa, u8, &.{ old[0..splice_start], new_items, old[splice_end..] });
            defer gpa.free(reference);

            {
                var cursor = tree.cursor(Count, gpa, {});
                defer cursor.deinit();
                var new_tree = cursor.slice(&Count{ .n = splice_start }, .right);
                extendValues(&new_tree, gpa, new_items);
                _ = cursor.seek(&Count{ .n = splice_end }, .right);
                new_tree.append(gpa, cursor.slice(&tree_end, .right), {});
                tree.deinit(gpa);
                tree = new_tree;
            }

            try expectValues(gpa, reference, &tree);
            {
                // The iterator and a cursor visit the same items.
                var it = tree.iter();
                var cursor = tree.cursor(st.Unit, gpa, {});
                defer cursor.deinit();
                while (it.next()) |item| try testing.expectEqual(item, @import("cursor.zig").cursorNextItem(&cursor).?);
                try testing.expectEqual(null, @import("cursor.zig").cursorNextItem(&cursor));
            }

            // The filter cursor stops at even items only, in either direction.
            {
                var filter_cursor = tree.filter(Count, gpa, {}, EvenFilter{});
                defer filter_cursor.deinit();
                var expected_filtered: std.ArrayList(struct { index: usize, item: u8 }) = .empty;
                defer expected_filtered.deinit(gpa);
                for (reference, 0..) |item, i| if (item & 1 == 0) try expected_filtered.append(gpa, .{ .index = i, .item = item });

                var item_ix: usize = if (rng.boolean()) blk: {
                    filter_cursor.next();
                    break :blk 0;
                } else blk: {
                    filter_cursor.prev();
                    break :blk expected_filtered.items.len -| 1;
                };
                while (item_ix < expected_filtered.items.len) {
                    const actual = filter_cursor.item().?;
                    const want = expected_filtered.items[item_ix];
                    try testing.expectEqual(want.item, actual.v);
                    try testing.expectEqual(want.index, filter_cursor.start().n);
                    filter_cursor.next();
                    item_ix += 1;

                    while (item_ix > 0 and rng.float(f64) < 0.2) {
                        filter_cursor.prev();
                        item_ix -= 1;
                        if (item_ix == 0 and rng.float(f64) < 0.2) {
                            filter_cursor.prev();
                            try testing.expectEqual(null, filter_cursor.item());
                            try testing.expectEqual(0, filter_cursor.start().n);
                            filter_cursor.next();
                        }
                    }
                }
                try testing.expectEqual(null, filter_cursor.item());
            }

            // Moving back and forth from a random position.
            {
                var before_start = false;
                var cursor = tree.cursor(Count, gpa, {});
                defer cursor.deinit();
                const start_pos = rng.uintAtMost(usize, reference.len);
                _ = cursor.seek(&Count{ .n = start_pos }, .right);
                var pos = rng.intRangeAtMost(usize, start_pos, reference.len);
                _ = cursor.seekForward(&Count{ .n = pos }, .right);

                for (0..10) |i| {
                    try testing.expectEqual(pos, cursor.start().n);
                    try expectItem(if (pos > 0) reference[pos - 1] else null, cursor.prevItem());
                    try expectItem(if (pos < reference.len and !before_start) reference[pos] else null, cursor.item());
                    if (before_start) {
                        try expectItem(if (reference.len > 0) reference[0] else null, cursor.nextItem());
                    } else {
                        try expectItem(if (pos + 1 < reference.len) reference[pos + 1] else null, cursor.nextItem());
                    }
                    if (i < 5) {
                        cursor.next();
                        if (pos < reference.len) {
                            pos += 1;
                            before_start = false;
                        }
                    } else {
                        cursor.prev();
                        if (pos == 0) before_start = true;
                        pos -|= 1;
                    }
                }
            }
        }

        // A slice and a summary over the same range agree.
        for (0..10) |_| {
            const end = rng.uintAtMost(usize, tree.extent(Count, gpa, {}).n);
            const start = rng.uintAtMost(usize, end);
            const start_bias: Bias = if (rng.boolean()) .left else .right;
            const end_bias: Bias = if (rng.boolean()) .left else .right;

            var cursor = tree.cursor(Count, gpa, {});
            defer cursor.deinit();
            _ = cursor.seek(&Count{ .n = start }, start_bias);
            var slice = cursor.slice(&Count{ .n = end }, end_bias);
            defer slice.deinit(gpa);
            _ = cursor.seek(&Count{ .n = start }, start_bias);
            const summary = cursor.summary(Sum, &Count{ .n = end }, end_bias);
            try testing.expectEqual(slice.summary().sum, summary.n);
        }
    }
}

fn randomValues(gpa: Allocator, rng: std.Random, n: usize) []u8 {
    const out = gpa.alloc(u8, n) catch unreachable;
    rng.bytes(out);
    return out;
}

test "cursor" {
    const gpa = testing.allocator;
    {
        // Empty tree
        var tree: Tree = .init(gpa, {});
        defer tree.deinit(gpa);
        var cursor = tree.cursor(IntegersSummary, gpa, {});
        defer cursor.deinit();
        var s = cursor.slice(&Count{ .n = 0 }, .right);
        try expectValues(gpa, &.{}, &s);
        s.deinit(gpa);
        try expectItem(null, cursor.item());
        try expectItem(null, cursor.prevItem());
        try expectItem(null, cursor.nextItem());
        try testing.expectEqual(0, cursor.start().sum);
        cursor.prev();
        try expectItem(null, cursor.item());
        try expectItem(null, cursor.prevItem());
        try expectItem(null, cursor.nextItem());
        try testing.expectEqual(0, cursor.start().sum);
        cursor.next();
        try expectItem(null, cursor.item());
        try expectItem(null, cursor.prevItem());
        try expectItem(null, cursor.nextItem());
        try testing.expectEqual(0, cursor.start().sum);
    }
    {
        // Single-element tree
        var tree: Tree = .init(gpa, {});
        defer tree.deinit(gpa);
        extendValues(&tree, gpa, &.{1});
        var cursor = tree.cursor(IntegersSummary, gpa, {});
        defer cursor.deinit();
        var s = cursor.slice(&Count{ .n = 0 }, .right);
        try expectValues(gpa, &.{}, &s);
        s.deinit(gpa);
        try expectItem(1, cursor.item());
        try expectItem(null, cursor.prevItem());
        try expectItem(null, cursor.nextItem());
        try testing.expectEqual(0, cursor.start().sum);

        cursor.next();
        try expectItem(null, cursor.item());
        try expectItem(1, cursor.prevItem());
        try expectItem(null, cursor.nextItem());
        try testing.expectEqual(1, cursor.start().sum);

        cursor.prev();
        try expectItem(1, cursor.item());
        try expectItem(null, cursor.prevItem());
        try expectItem(null, cursor.nextItem());
        try testing.expectEqual(0, cursor.start().sum);

        var c2 = tree.cursor(IntegersSummary, gpa, {});
        defer c2.deinit();
        s = c2.slice(&Count{ .n = 1 }, .right);
        try expectValues(gpa, &.{1}, &s);
        s.deinit(gpa);
        try expectItem(null, c2.item());
        try expectItem(1, c2.prevItem());
        try expectItem(null, c2.nextItem());
        try testing.expectEqual(1, c2.start().sum);

        _ = c2.seek(&Count{ .n = 0 }, .right);
        s = c2.slice(&tree.extent(Count, gpa, {}), .right);
        try expectValues(gpa, &.{1}, &s);
        s.deinit(gpa);
        try expectItem(null, c2.item());
        try expectItem(1, c2.prevItem());
        try expectItem(null, c2.nextItem());
        try testing.expectEqual(1, c2.start().sum);
    }
    {
        // Multiple-element tree
        var tree: Tree = .init(gpa, {});
        defer tree.deinit(gpa);
        extendValues(&tree, gpa, &.{ 1, 2, 3, 4, 5, 6 });
        var cursor = tree.cursor(IntegersSummary, gpa, {});
        defer cursor.deinit();

        var s = cursor.slice(&Count{ .n = 2 }, .right);
        try expectValues(gpa, &.{ 1, 2 }, &s);
        s.deinit(gpa);
        // (item, prev, next, start) after each step.
        const Step = struct { ?u8, ?u8, ?u8, usize };
        try expectSteps(&cursor, &.{Step{ 3, 2, 4, 3 }});
        cursor.next();
        try expectSteps(&cursor, &.{Step{ 4, 3, 5, 6 }});
        cursor.next();
        try expectSteps(&cursor, &.{Step{ 5, 4, 6, 10 }});
        cursor.next();
        try expectSteps(&cursor, &.{Step{ 6, 5, null, 15 }});
        cursor.next();
        cursor.next();
        try expectSteps(&cursor, &.{Step{ null, 6, null, 21 }});
        cursor.prev();
        try expectSteps(&cursor, &.{Step{ 6, 5, null, 15 }});
        cursor.prev();
        try expectSteps(&cursor, &.{Step{ 5, 4, 6, 10 }});
        cursor.prev();
        try expectSteps(&cursor, &.{Step{ 4, 3, 5, 6 }});
        cursor.prev();
        try expectSteps(&cursor, &.{Step{ 3, 2, 4, 3 }});
        cursor.prev();
        try expectSteps(&cursor, &.{Step{ 2, 1, 3, 1 }});
        cursor.prev();
        try expectSteps(&cursor, &.{Step{ 1, null, 2, 0 }});
        cursor.prev();
        try expectSteps(&cursor, &.{Step{ null, null, 1, 0 }});
        cursor.next();
        try expectSteps(&cursor, &.{Step{ 1, null, 2, 0 }});

        var c2 = tree.cursor(IntegersSummary, gpa, {});
        defer c2.deinit();
        s = c2.slice(&tree.extent(Count, gpa, {}), .right);
        try expectValues(gpa, &.{ 1, 2, 3, 4, 5, 6 }, &s);
        s.deinit(gpa);
        try expectSteps(&c2, &.{Step{ null, 6, null, 21 }});

        _ = c2.seek(&Count{ .n = 3 }, .right);
        s = c2.slice(&tree.extent(Count, gpa, {}), .right);
        try expectValues(gpa, &.{ 4, 5, 6 }, &s);
        s.deinit(gpa);
        try expectSteps(&c2, &.{Step{ null, 6, null, 21 }});

        // Seeking can bias left or right.
        _ = c2.seek(&Count{ .n = 1 }, .left);
        try expectItem(1, c2.item());
        _ = c2.seek(&Count{ .n = 1 }, .right);
        try expectItem(2, c2.item());

        // Slicing without resetting starts from where the cursor is parked.
        _ = c2.seek(&Count{ .n = 1 }, .right);
        inline for (.{ .{ 3, Bias.right, &[_]u8{ 2, 3 } }, .{ 6, Bias.left, &[_]u8{ 4, 5 } }, .{ 6, Bias.right, &[_]u8{6} } }) |case| {
            s = c2.slice(&Count{ .n = case[0] }, case[1]);
            try expectValues(gpa, case[2], &s);
            s.deinit(gpa);
        }
    }
}

fn expectSteps(cursor: anytype, steps: anytype) !void {
    inline for (steps) |step| {
        try expectItem(step[0], cursor.item());
        try expectItem(step[1], cursor.prevItem());
        try expectItem(step[2], cursor.nextItem());
        try testing.expectEqual(step[3], cursor.start().sum);
    }
}

fn edits(gpa: Allocator, comptime kinds: []const struct { bool, u8 }) []Tree.Edit {
    const out = gpa.alloc(Tree.Edit, kinds.len) catch unreachable;
    for (out, kinds) |*o, k| o.* = if (k[0]) .{ .insert = .{ .v = k[1] } } else .{ .remove = k[1] };
    return out;
}

fn expectRemoved(gpa: Allocator, expected: []const u8, removed: []Int) !void {
    defer gpa.free(removed);
    try testing.expectEqual(expected.len, removed.len);
    for (expected, removed) |e, r| try testing.expectEqual(e, r.v);
}

test "edit" {
    const gpa = testing.allocator;
    var tree: Tree = .init(gpa, {});
    defer tree.deinit(gpa);

    var e = edits(gpa, &.{ .{ true, 1 }, .{ true, 2 }, .{ true, 0 } });
    try expectRemoved(gpa, &.{}, tree.edit(gpa, e, {}));
    gpa.free(e);
    try expectValues(gpa, &.{ 0, 1, 2 }, &tree);
    for ([_]u8{ 0, 1, 2 }) |k| try expectItem(k, tree.get(gpa, &k, {}));
    try expectItem(null, tree.get(gpa, &4, {}));

    e = edits(gpa, &.{ .{ true, 2 }, .{ true, 4 }, .{ false, 0 } });
    try expectRemoved(gpa, &.{ 0, 2 }, tree.edit(gpa, e, {}));
    gpa.free(e);
    try expectValues(gpa, &.{ 1, 2, 4 }, &tree);
    try expectItem(null, tree.get(gpa, &0, {}));
    for ([_]u8{ 1, 2, 4 }) |k| try expectItem(k, tree.get(gpa, &k, {}));

    {
        // An edit of an empty tree packs its leaves as `fromSlice` does.
        var t: Tree = .init(gpa, {});
        defer t.deinit(gpa);
        e = edits(gpa, &.{ .{ true, 0 }, .{ true, 1 }, .{ true, 2 }, .{ true, 3 }, .{ true, 4 } });
        try expectRemoved(gpa, &.{}, t.edit(gpa, e, {}));
        gpa.free(e);
        var packed_tree = fromValues(gpa, &.{ 0, 1, 2, 3, 4 });
        defer packed_tree.deinit(gpa);
        try testing.expectEqualSlices(IntegersSummary, packed_tree.node.summaries(), t.node.summaries());
    }
    {
        // Each insert of a repeated key replaces one item, here in two different leaves.
        var t = fromValues(gpa, &.{ 1, 2, 3, 5, 5, 6, 7, 8 });
        defer t.deinit(gpa);
        e = edits(gpa, &.{ .{ true, 5 }, .{ true, 5 } });
        try expectRemoved(gpa, &.{ 5, 5 }, t.edit(gpa, e, {}));
        gpa.free(e);
        try expectValues(gpa, &.{ 1, 2, 3, 5, 5, 6, 7, 8 }, &t);
    }
}

/// Checks the invariants of a node and returns its height.
fn check(t: *const Tree, is_root: bool, may_underflow: bool) !u8 {
    const n = t.node;
    try testing.expect(is_root or may_underflow or n.len >= st.tree_base);
    try testing.expectEqual(Tree.sum(testing.allocator, n.summaries(), {}), n.summary);
    switch (n.children) {
        .leaf => {
            for (n.items(), n.summaries()) |item, s| try testing.expectEqual(item.summary(), s);
            return 0;
        },
        .internal => {
            for (n.trees(), n.summaries()) |*child, s| {
                try testing.expectEqual(child.summary().*, s);
                try testing.expectEqual(n.height, try check(child, false, may_underflow) + 1);
            }
            return n.height;
        },
    }
}

test "inserts in place" {
    const gpa = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0);
    const rng = prng.random();
    for (0..1000) |_| {
        // `edit` builds an empty tree with `fromIter`, so start with one item.
        const first = rng.int(u8);
        var tree: Tree = .fromItem(gpa, .{ .v = first }, {});
        defer tree.deinit(gpa);
        var expected = std.StaticBitSet(256).empty;
        expected.set(first);
        const Snapshot = struct { tree: Tree, expected: std.StaticBitSet(256) };
        var snapshots: std.ArrayList(Snapshot) = .empty;
        defer {
            for (snapshots.items) |*s| s.tree.deinit(gpa);
            snapshots.deinit(gpa);
        }
        // Removals slice the tree, which leaves nodes that underflow.
        const with_removals = rng.boolean();
        for (0..rng.intRangeLessThan(usize, 1, 10)) |_| {
            // A narrow range puts a whole batch in a few leaves.
            const start = rng.int(u8);
            const width: u8 = if (rng.boolean()) 8 else 255;
            var batch = std.StaticBitSet(256).empty;
            for (0..rng.intRangeLessThan(usize, 1, 40)) |_| batch.set(start +% rng.uintAtMost(u8, width));
            const remove = with_removals and rng.boolean();

            var batch_edits: std.ArrayList(Tree.Edit) = .empty;
            defer batch_edits.deinit(gpa);
            var it = batch.iterator(.{});
            while (it.next()) |v| try batch_edits.append(gpa, if (remove) .{ .remove = @intCast(v) } else .{ .insert = .{ .v = @intCast(v) } });
            rng.shuffle(Tree.Edit, batch_edits.items);

            const replaced: []Int = if (batch_edits.items.len == 1 and batch_edits.items[0] == .insert) blk: {
                const r = tree.insertOrReplace(gpa, batch_edits.items[0].insert, {});
                const out = try gpa.alloc(Int, @intFromBool(r != null));
                if (r) |item| out[0] = item;
                break :blk out;
            } else tree.edit(gpa, batch_edits.items, {});
            defer gpa.free(replaced);

            var want_replaced = batch.intersectWith(expected);
            var replaced_it = want_replaced.iterator(.{});
            for (replaced) |r| try testing.expectEqual(replaced_it.next().?, r.v);
            try testing.expectEqual(null, replaced_it.next());
            if (remove) expected = expected.differenceWith(batch) else expected.setUnion(batch);

            _ = try check(&tree, true, with_removals);
            try expectSet(&tree, expected);
            if (rng.boolean()) try snapshots.append(gpa, .{ .tree = tree.clone(gpa), .expected = expected });
            for (snapshots.items) |*s| try expectSet(&s.tree, s.expected);
        }
    }
}

fn expectSet(t: *const Tree, expected: std.StaticBitSet(256)) !void {
    var want = expected.iterator(.{});
    var it = t.iter();
    while (it.next()) |item| try testing.expectEqual(want.next().?, item.v);
    try testing.expectEqual(null, want.next());
}

test "from iter" {
    const gpa = testing.allocator;
    const r = range(gpa, 0, 100);
    defer gpa.free(r);
    var t = fromValues(gpa, r);
    defer t.deinit(gpa);
    try expectValues(gpa, r, &t);

    // An iterator that restarts after returning null still makes one item.
    const Restarting = struct {
        ix: u8 = 0,
        pub fn next(it: *@This()) ?Int {
            it.ix = (it.ix + 1) % 2;
            return if (it.ix == 1) .{ .v = 1 } else null;
        }
    };
    var it: Restarting = .{};
    var t2 = Tree.fromIter(gpa, &it, {});
    defer t2.deinit(gpa);
    try expectValues(gpa, &.{1}, &t2);
}

test "find, find exact and find with prev" {
    const gpa = testing.allocator;
    var t = fromValues(gpa, &.{ 10, 20, 30, 40, 50, 60, 70 });
    defer t.deinit(gpa);
    var f = t.find(Count, gpa, {}, &Count{ .n = 2 }, .right);
    try expectItem(30, f.item);
    try testing.expectEqual(2, f.start.n);
    try testing.expectEqual(3, f.end.n);
    f = t.find(Count, gpa, {}, &Count{ .n = 2 }, .left);
    try expectItem(20, f.item);
    f = t.find(Count, gpa, {}, &Count{ .n = 7 }, .right);
    try expectItem(null, f.item);
    try testing.expectEqual(7, f.start.n);
    // Only the item that ends exactly at the target.
    var e = t.findExact(Count, gpa, {}, &Count{ .n = 2 }, .right);
    try expectItem(20, e.item);
    e = t.findExact(Count, gpa, {}, &Count{ .n = 7 }, .left);
    try expectItem(70, e.item);
    var p = t.findWithPrev(Count, gpa, {}, &Count{ .n = 4 }, .right);
    try expectItem(40, p.item.?.prev);
    try expectItem(50, p.item.?.item);
    p = t.findWithPrev(Count, gpa, {}, &Count{ .n = 0 }, .right);
    try expectItem(null, p.item.?.prev);
    _ = &e;
}

test "update first and last" {
    const gpa = testing.allocator;
    const r = range(gpa, 1, 30);
    defer gpa.free(r);
    var t = fromValues(gpa, r);
    defer t.deinit(gpa);
    var shared = t.clone(gpa);
    defer shared.deinit(gpa);
    const set = struct {
        fn f(v: u8, item: *Int) void {
            item.v = v;
        }
    }.f;
    t.updateFirst(gpa, {}, @as(u8, 100), set);
    t.updateLast(gpa, {}, @as(u8, 200), set);
    try testing.expectEqual(100, t.first().?.v);
    try testing.expectEqual(200, t.last().?.v);
    try testing.expectEqual(200, t.summary().max);
    // The clone taken before is untouched.
    try expectValues(gpa, r, &shared);
    // `fromSlice` may leave the last node of each level underflowing.
    _ = try check(&t, true, true);
}

test "remove and insert or replace" {
    const gpa = testing.allocator;
    var t = fromValues(gpa, &.{ 1, 3, 5, 7, 9, 11 });
    defer t.deinit(gpa);
    try expectItem(5, if (t.remove(gpa, &5, {})) |*i| i else null);
    try testing.expectEqual(null, t.remove(gpa, &6, {}));
    try testing.expectEqual(null, t.insertOrReplace(gpa, .{ .v = 6 }, {}));
    try testing.expectEqual(Int{ .v = 6 }, t.insertOrReplace(gpa, .{ .v = 6 }, {}).?);
    try expectValues(gpa, &.{ 1, 3, 6, 7, 9, 11 }, &t);
}
