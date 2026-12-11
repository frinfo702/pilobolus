//! Ported from zed-industries/zed@344bcda06a42124147911e689684d48a8853ef6b,
//! `crates/text/src/operation_queue.rs` (vendored here as `crates/text`). GPL-3.0-or-later.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Order = std.math.Order;
const st = @import("../sum_tree/sum_tree.zig");
const clock = @import("../clock/clock.zig");
const Lamport = clock.Lamport;

/// Operations waiting to be applied, ordered by timestamp, at most one per timestamp.
///
/// `T` declares `lamportTimestamp(self) Lamport` (Rust's `Operation` trait), and `clone`
/// and `deinit` if it owns memory.
pub fn OperationQueue(comptime T: type) type {
    return struct {
        tree: Tree,

        const Self = @This();

        const Item = struct {
            op: T,

            pub const Summary = OperationSummary;
            pub const Key = OperationKey;

            pub fn summary(i: *const Item) OperationSummary {
                return .{ .key = i.op.lamportTimestamp(), .len = 1 };
            }

            pub fn sortKey(i: *const Item) Lamport {
                return i.op.lamportTimestamp();
            }

            pub fn clone(i: *const Item, gpa: Allocator) Item {
                return .{ .op = st.cloneValue(T, gpa, &i.op) };
            }

            pub fn deinit(i: *Item, gpa: Allocator) void {
                st.deinitValue(T, gpa, &i.op);
            }
        };

        const Tree = st.SumTree(Item);

        pub fn init(gpa: Allocator) Self {
            return .{ .tree = .init(gpa, {}) };
        }

        pub fn deinit(q: *Self, gpa: Allocator) void {
            q.tree.deinit(gpa);
        }

        pub fn clone(q: *const Self, gpa: Allocator) Self {
            return .{ .tree = q.tree.clone(gpa) };
        }

        pub fn len(q: *const Self) usize {
            return q.tree.summary().len;
        }

        pub fn isEmpty(q: *const Self) bool {
            return q.len() == 0;
        }

        /// Queues `ops` (moved in; the slice stays the caller's). Of several operations with
        /// one timestamp, only one is kept, replacing any queued one.
        pub fn insert(q: *Self, gpa: Allocator, ops: []T) void {
            std.mem.sort(T, ops, {}, struct {
                fn lessThan(_: void, a: T, b: T) bool {
                    return a.lamportTimestamp().lessThan(b.lamportTimestamp());
                }
            }.lessThan);
            var edits: std.ArrayList(Tree.Edit) = .empty;
            defer edits.deinit(gpa);
            var last: ?Lamport = null;
            for (ops) |*op| {
                const timestamp = op.lamportTimestamp();
                if (last != null and last.?.eql(timestamp)) {
                    st.deinitValue(T, gpa, op);
                    continue;
                }
                last = timestamp;
                edits.append(gpa, .{ .insert = .{ .op = op.* } }) catch st.oom();
            }
            const removed = q.tree.edit(gpa, edits.items, {});
            for (removed) |*r| r.deinit(gpa);
            gpa.free(removed);
        }

        /// Empties the queue, returning what it held.
        pub fn drain(q: *Self, gpa: Allocator) Self {
            const drained = q.*;
            q.* = init(gpa);
            return drained;
        }

        pub fn iter(q: *const Self) Iter {
            return .{ .inner = q.tree.iter() };
        }

        pub const Iter = struct {
            inner: st.Iter(Item),

            pub fn next(it: *Iter) ?*const T {
                const item = it.inner.next() orelse return null;
                return &item.op;
            }
        };
    };
}

pub const OperationSummary = struct {
    key: Lamport,
    len: usize,

    pub fn zero() OperationSummary {
        return .{ .key = .min, .len = 0 };
    }

    pub fn addSummary(s: *OperationSummary, other: *const OperationSummary) void {
        std.debug.assert(s.key.lessThan(other.key));
        s.key = other.key;
        s.len += other.len;
    }
};

/// The timestamp of the last operation (Rust's `OperationKey`).
pub const OperationKey = struct {
    pub const Value = Lamport;

    pub fn zero() Lamport {
        return .min;
    }

    pub fn add(v: *Lamport, s: *const OperationSummary) void {
        std.debug.assert(v.order(s.key) != .gt);
        v.* = s.key;
    }
};

const testing = std.testing;

const TestOperation = struct {
    timestamp: Lamport,

    pub fn lamportTimestamp(op: TestOperation) Lamport {
        return op.timestamp;
    }
};

test "len" {
    const gpa = testing.allocator;
    var c = Lamport.init(.local);

    var queue = OperationQueue(TestOperation).init(gpa);
    defer queue.deinit(gpa);
    try testing.expectEqual(0, queue.len());

    var two = [_]TestOperation{ .{ .timestamp = c.tick() }, .{ .timestamp = c.tick() } };
    queue.insert(gpa, &two);
    try testing.expectEqual(2, queue.len());

    var one = [_]TestOperation{.{ .timestamp = c.tick() }};
    queue.insert(gpa, &one);
    try testing.expectEqual(3, queue.len());

    var drained = queue.drain(gpa);
    drained.deinit(gpa);
    try testing.expectEqual(0, queue.len());

    var another = [_]TestOperation{.{ .timestamp = c.tick() }};
    queue.insert(gpa, &another);
    try testing.expectEqual(1, queue.len());
}

test "insert orders by timestamp and drops duplicates" {
    const gpa = testing.allocator;
    var queue = OperationQueue(TestOperation).init(gpa);
    defer queue.deinit(gpa);
    const t = struct {
        fn at(v: u32) TestOperation {
            return .{ .timestamp = .{ .replica_id = .local, .value = v } };
        }
    }.at;
    var ops = [_]TestOperation{ t(5), t(2), t(5), t(9) };
    queue.insert(gpa, &ops);
    var more = [_]TestOperation{ t(2), t(7) };
    queue.insert(gpa, &more);

    var seen: std.ArrayList(u32) = .empty;
    defer seen.deinit(gpa);
    var it = queue.iter();
    while (it.next()) |op| try seen.append(gpa, op.timestamp.value);
    try testing.expectEqualSlices(u32, &.{ 2, 5, 7, 9 }, seen.items);
    try testing.expectEqual(4, queue.len());
}
