//! Ported from zed-industries/zed@344bcda06a42124147911e689684d48a8853ef6b,
//! `crates/text/src/selection.rs` (vendored here as `crates/text`). GPL-3.0-or-later.

const std = @import("std");
const text = @import("text.zig");
const Range = @import("patch.zig").Range;

/// Where a cursor wants to be when it moves vertically.
pub const SelectionGoal = union(enum) {
    none,
    horizontal_position: f64,
    horizontal_range: struct { start: f64, end: f64 },
    wrapped_horizontal_position: struct { u32, f32 },

    pub fn eql(a: SelectionGoal, b: SelectionGoal) bool {
        return std.meta.eql(a, b);
    }
};

/// A selection from `start` to `end`, whose head (the end that moves) is `start` when
/// `reversed`. Positions are integers or types that declare `order`.
pub fn Selection(comptime T: type) type {
    return struct {
        id: usize,
        start: T,
        end: T,
        reversed: bool,
        goal: SelectionGoal,

        const Self = @This();

        fn order(a: T, b: T) std.math.Order {
            return if (comptime @typeInfo(T) == .int) std.math.order(a, b) else a.order(b);
        }

        /// The selection at `offset`, empty.
        pub fn fromOffset(offset: T) Self {
            return .{ .id = 0, .start = offset, .end = offset, .reversed = false, .goal = .none };
        }

        /// Where the selection stopped.
        pub fn head(s: *const Self) T {
            return if (s.reversed) s.start else s.end;
        }

        /// Where the selection started.
        pub fn tail(s: *const Self) T {
            return if (s.reversed) s.end else s.start;
        }

        /// The selection with `f` applied to both ends.
        pub fn map(s: *const Self, comptime S: type, context: anytype, comptime f: fn (@TypeOf(context), T) S) Selection(S) {
            return .{ .id = s.id, .start = f(context, s.start), .end = f(context, s.end), .reversed = s.reversed, .goal = s.goal };
        }

        pub fn collapseTo(s: *Self, point: T, new_goal: SelectionGoal) void {
            s.start = point;
            s.end = point;
            s.goal = new_goal;
            s.reversed = false;
        }

        pub fn isEmpty(s: *const Self) bool {
            return order(s.start, s.end) == .eq;
        }

        pub fn setHead(s: *Self, new_head: T, new_goal: SelectionGoal) void {
            if (order(new_head, s.tail()) == .lt) {
                if (!s.reversed) {
                    s.end = s.start;
                    s.reversed = true;
                }
                s.start = new_head;
            } else {
                if (s.reversed) {
                    s.start = s.end;
                    s.reversed = false;
                }
                s.end = new_head;
            }
            s.goal = new_goal;
        }

        pub fn setTail(s: *Self, new_tail: T, new_goal: SelectionGoal) void {
            if (order(new_tail, s.head()) != .gt) {
                if (s.reversed) {
                    s.end = s.start;
                    s.reversed = false;
                }
                s.start = new_tail;
            } else {
                if (!s.reversed) {
                    s.start = s.end;
                    s.reversed = true;
                }
                s.end = new_tail;
            }
            s.goal = new_goal;
        }

        pub fn setHeadTail(s: *Self, new_head: T, new_tail: T, new_goal: SelectionGoal) void {
            if (order(new_head, new_tail) == .lt) {
                s.reversed = true;
                s.start = new_head;
                s.end = new_tail;
            } else {
                s.reversed = false;
                s.start = new_tail;
                s.end = new_head;
            }
            s.goal = new_goal;
        }

        pub fn range(s: *const Self) Range(T) {
            return .init(s.start, s.end);
        }

        pub fn len(s: *const Self) T {
            return if (comptime @typeInfo(T) == .int) s.end - s.start else s.end.sub(s.start);
        }

        pub fn equals(s: *const Self, offset_range: Range(T)) bool {
            return order(s.start, offset_range.start) == .eq and order(s.end, offset_range.end) == .eq;
        }

        /// For anchor selections: the selection resolved in `snapshot`, measured in text
        /// dimension `D` (one of `rope.dim`).
        pub fn resolve(s: *const Self, comptime D: type, snapshot: *const text.BufferSnapshot) Selection(D.Value) {
            return .{
                .id = s.id,
                .start = snapshot.summaryForAnchor(D, &s.start),
                .end = snapshot.summaryForAnchor(D, &s.end),
                .reversed = s.reversed,
                .goal = s.goal,
            };
        }
    };
}

const testing = std.testing;

test "heads and tails" {
    var s = Selection(usize).fromOffset(5);
    s.setHead(8, .none);
    try testing.expectEqual(Range(usize).init(5, 8), s.range());
    try testing.expect(!s.reversed);
    s.setHead(2, .{ .horizontal_position = 3 });
    try testing.expectEqual(Range(usize).init(2, 5), s.range());
    try testing.expect(s.reversed);
    try testing.expectEqual(2, s.head());
    try testing.expectEqual(5, s.tail());
    s.setTail(9, .none);
    try testing.expectEqual(Range(usize).init(2, 9), s.range());
    try testing.expect(s.reversed);
    s.setTail(1, .none);
    try testing.expectEqual(Range(usize).init(1, 2), s.range());
    try testing.expectEqual(1, s.len());
    s.setHeadTail(4, 7, .none);
    try testing.expect(s.reversed);
    try testing.expectEqual(4, s.head());
    s.collapseTo(6, .none);
    try testing.expect(s.isEmpty() and !s.reversed);
    try testing.expect(s.equals(.init(6, 6)));
}
