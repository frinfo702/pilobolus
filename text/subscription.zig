//! Ported from zed-industries/zed@344bcda06a42124147911e689684d48a8853ef6b,
//! `crates/text/src/subscription.rs` (vendored here as `crates/text`). GPL-3.0-or-later.
//!
//! Rust shares each subscriber's patch as an `Arc<Mutex<Patch>>` that the topic holds weakly.
//! Here the topic and the subscription share a reference-counted cell, and the topic drops a
//! cell once it holds the only reference. Both sides must use the same allocator, which must
//! be thread-safe if they live on different threads.

const std = @import("std");
const Allocator = std.mem.Allocator;
const st = @import("../sum_tree/sum_tree.zig");
const patch_ = @import("patch.zig");
const Patch = patch_.Patch;
const Edit = patch_.Edit;

fn Shared(comptime T: type) type {
    return struct {
        lock: std.atomic.Mutex = .unlocked,
        refs: std.atomic.Value(u32) = .init(2),
        patch: Patch(T) = .empty,

        const Self = @This();

        fn acquire(s: *Self) void {
            while (!s.lock.tryLock()) std.atomic.spinLoopHint();
        }

        /// Drops one reference, freeing the cell with the last.
        fn release(s: *Self, gpa: Allocator) void {
            if (s.refs.fetchSub(1, .acq_rel) == 1) {
                s.patch.deinit(gpa);
                gpa.destroy(s);
            }
        }
    };
}

/// Publishes the edits of a text to every live subscription.
pub fn Topic(comptime T: type) type {
    return struct {
        subscriptions: std.ArrayList(*Shared(T)) = .empty,

        const Self = @This();

        pub const empty: Self = .{};

        pub fn deinit(t: *Self, gpa: Allocator) void {
            for (t.subscriptions.items) |s| s.release(gpa);
            t.subscriptions.deinit(gpa);
            t.* = undefined;
        }

        pub fn subscribe(t: *Self, gpa: Allocator) Subscription(T) {
            const shared = gpa.create(Shared(T)) catch st.oom();
            shared.* = .{};
            t.subscriptions.append(gpa, shared) catch st.oom();
            return .{ .shared = shared };
        }

        /// Composes `edits` onto the pending patch of every subscription still alive, and
        /// forgets the rest.
        pub fn publish(t: *Self, gpa: Allocator, edits: []const Edit(T)) void {
            var i: usize = 0;
            while (i < t.subscriptions.items.len) {
                const s = t.subscriptions.items[i];
                if (s.refs.load(.acquire) == 1) {
                    s.release(gpa);
                    _ = t.subscriptions.orderedRemove(i);
                    continue;
                }
                s.acquire();
                const composed = s.patch.compose(gpa, edits);
                s.patch.deinit(gpa);
                s.patch = composed;
                s.lock.unlock();
                i += 1;
            }
        }
    };
}

/// The edits published to a topic since the last `consume`.
pub fn Subscription(comptime T: type) type {
    return struct {
        shared: *Shared(T),

        const Self = @This();

        pub fn deinit(s: *Self, gpa: Allocator) void {
            s.shared.release(gpa);
            s.* = undefined;
        }

        /// Takes the pending patch, which the caller owns.
        pub fn consume(s: *Self) Patch(T) {
            s.shared.acquire();
            defer s.shared.lock.unlock();
            const patch = s.shared.patch;
            s.shared.patch = .empty;
            return patch;
        }
    };
}

const testing = std.testing;

test "subscriptions see the edits published after they subscribe" {
    const gpa = testing.allocator;
    var topic: Topic(usize) = .empty;
    defer topic.deinit(gpa);

    var early = topic.subscribe(gpa);
    defer early.deinit(gpa);
    topic.publish(gpa, &.{.init(0, 0, 0, 3)});

    var late = topic.subscribe(gpa);
    topic.publish(gpa, &.{.init(5, 6, 5, 5)});

    var p1 = early.consume();
    defer p1.deinit(gpa);
    try testing.expectEqualSlices(Edit(usize), &.{ .init(0, 0, 0, 3), .init(2, 3, 5, 5) }, p1.items());
    var p2 = late.consume();
    defer p2.deinit(gpa);
    try testing.expectEqualSlices(Edit(usize), &.{.init(5, 6, 5, 5)}, p2.items());
    var p3 = early.consume();
    defer p3.deinit(gpa);
    try testing.expect(p3.isEmpty());

    // A dropped subscription is forgotten at the next publish.
    late.deinit(gpa);
    topic.publish(gpa, &.{.init(0, 1, 0, 0)});
    try testing.expectEqual(1, topic.subscriptions.items.len);
}
