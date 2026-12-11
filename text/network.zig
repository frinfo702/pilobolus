//! Ported from zed-industries/zed@344bcda06a42124147911e689684d48a8853ef6b,
//! `crates/text/src/network.rs` (vendored here as `crates/text`). GPL-3.0-or-later.
//!
//! A simulated network for tests: it delivers each message one or more times, out of
//! order.

const std = @import("std");
const Allocator = std.mem.Allocator;
const st = @import("../sum_tree/sum_tree.zig");
const ReplicaId = @import("../clock/clock.zig").ReplicaId;

/// `T` declares `clone(gpa)` and `deinit(gpa)`.
pub fn Network(comptime T: type) type {
    return struct {
        /// By replica id, in order (Rust's `BTreeMap`).
        inboxes: std.ArrayList(Inbox) = .empty,
        rng: std.Random,

        const Self = @This();
        const Inbox = struct { id: ReplicaId, messages: std.ArrayList(T) = .empty };

        pub fn init(rng: std.Random) Self {
            return .{ .rng = rng };
        }

        pub fn deinit(n: *Self, gpa: Allocator) void {
            for (n.inboxes.items) |*inbox| {
                for (inbox.messages.items) |*m| m.deinit(gpa);
                inbox.messages.deinit(gpa);
            }
            n.inboxes.deinit(gpa);
        }

        fn inboxOf(n: *Self, id: ReplicaId) *Inbox {
            for (n.inboxes.items) |*i| if (i.id == id) return i;
            unreachable;
        }

        pub fn addPeer(n: *Self, gpa: Allocator, id: ReplicaId) void {
            var ix: usize = 0;
            while (ix < n.inboxes.items.len and n.inboxes.items[ix].id.int() < id.int()) ix += 1;
            n.inboxes.insert(gpa, ix, .{ .id = id }) catch st.oom();
        }

        pub fn isIdle(n: *const Self) bool {
            for (n.inboxes.items) |i| if (i.messages.items.len > 0) return false;
            return true;
        }

        /// Sends `messages` (borrowed) to every other peer, each one to four times, at random
        /// places in their inboxes, so they may arrive out of order.
        pub fn broadcast(n: *Self, gpa: Allocator, sender: ReplicaId, messages: []const T) void {
            for (n.inboxes.items) |*i| {
                if (i.id == sender) continue;
                for (messages) |*message| {
                    for (0..n.rng.intRangeLessThan(usize, 1, 4)) |_| {
                        const insertion_index = n.rng.uintLessThan(usize, i.messages.items.len + 1);
                        i.messages.insert(gpa, insertion_index, message.clone(gpa)) catch st.oom();
                    }
                }
            }
        }

        pub fn hasUnreceived(n: *Self, receiver: ReplicaId) bool {
            return n.inboxOf(receiver).messages.items.len > 0;
        }

        /// A random number of the oldest messages for `receiver`, which the caller owns.
        pub fn receive(n: *Self, gpa: Allocator, receiver: ReplicaId) []T {
            const i = n.inboxOf(receiver);
            const count = n.rng.uintLessThan(usize, i.messages.items.len + 1);
            const out = gpa.dupe(T, i.messages.items[0..count]) catch st.oom();
            i.messages.replaceRangeAssumeCapacity(0, count, &.{});
            return out;
        }
    };
}
