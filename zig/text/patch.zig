//! Ported from zed-industries/zed@344bcda06a42124147911e689684d48a8853ef6b,
//! `crates/text/src/patch.rs` and `Edit` from `crates/text/src/text.rs` (vendored here as
//! `crates/text`). GPL-3.0-or-later.
//!
//! `Patch` takes integer positions only (Pilobolus composes byte offsets); `retain_mut` and
//! `Edit::flatten` are not ported, as nothing calls them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const st = @import("../sum_tree/sum_tree.zig");

/// A half-open range `start..end`.
pub fn Range(comptime T: type) type {
    return struct {
        start: T,
        end: T,

        pub fn init(start: T, end: T) @This() {
            return .{ .start = start, .end = end };
        }
    };
}

fn eqlValue(comptime T: type, a: T, b: T) bool {
    return if (comptime @typeInfo(T) == .int) a == b else a.eql(b);
}

fn subValue(comptime T: type, a: T, b: T) T {
    return if (comptime @typeInfo(T) == .int) a - b else a.sub(b);
}

/// A change from the `old` range of a text to the `new` range of its next version.
pub fn Edit(comptime D: type) type {
    return struct {
        old: Range(D),
        new: Range(D),

        const Self = @This();

        pub fn init(old_start: D, old_end: D, new_start: D, new_end: D) Self {
            return .{ .old = .init(old_start, old_end), .new = .init(new_start, new_end) };
        }

        pub fn isEmpty(e: Self) bool {
            return eqlValue(D, e.old.start, e.old.end) and eqlValue(D, e.new.start, e.new.end);
        }

        pub fn oldLen(e: Self) D {
            return subValue(D, e.old.end, e.old.start);
        }

        pub fn newLen(e: Self) D {
            return subValue(D, e.new.end, e.new.start);
        }

        pub fn eql(a: Self, b: Self) bool {
            return eqlValue(D, a.old.start, b.old.start) and eqlValue(D, a.old.end, b.old.end) and
                eqlValue(D, a.new.start, b.new.start) and eqlValue(D, a.new.end, b.new.end);
        }
    };
}

/// A sequence of disjoint edits, ordered by position, that turns one text into another.
pub fn Patch(comptime T: type) type {
    comptime std.debug.assert(@typeInfo(T) == .int);
    return struct {
        edits: std.ArrayList(E) = .empty,

        const Self = @This();
        pub const E = Edit(T);

        pub const empty: Self = .{};

        /// A patch of `edits` (copied), which must be ordered and disjoint.
        pub fn init(gpa: Allocator, edits: []const E) Self {
            if (std.debug.runtime_safety) {
                for (edits[0..edits.len -| 1], edits[@min(1, edits.len)..]) |last, edit| {
                    std.debug.assert(edit.old.start > last.old.end);
                    std.debug.assert(edit.new.start > last.new.end);
                }
            }
            var p: Self = .{};
            p.edits.appendSlice(gpa, edits) catch st.oom();
            return p;
        }

        pub fn deinit(p: *Self, gpa: Allocator) void {
            p.edits.deinit(gpa);
            p.* = undefined;
        }

        pub fn clone(p: *const Self, gpa: Allocator) Self {
            var copy: Self = .{};
            copy.edits.appendSlice(gpa, p.edits.items) catch st.oom();
            return copy;
        }

        pub fn items(p: *const Self) []const E {
            return p.edits.items;
        }

        /// Swaps each edit's old and new ranges.
        pub fn invert(p: *Self) *Self {
            for (p.edits.items) |*edit| std.mem.swap(Range(T), &edit.old, &edit.new);
            return p;
        }

        pub fn clear(p: *Self) void {
            p.edits.clearRetainingCapacity();
        }

        pub fn isEmpty(p: *const Self) bool {
            return p.edits.items.len == 0;
        }

        pub fn eql(a: *const Self, b: *const Self) bool {
            if (a.edits.items.len != b.edits.items.len) return false;
            for (a.edits.items, b.edits.items) |x, y| if (!x.eql(y)) return false;
            return true;
        }

        pub fn push(p: *Self, gpa: Allocator, edit: E) void {
            if (edit.isEmpty()) return;
            p.pushMaybeEmpty(gpa, edit);
        }

        /// Appends `edit`, merging it into the last edit if they touch.
        pub fn pushMaybeEmpty(p: *Self, gpa: Allocator, edit: E) void {
            if (p.edits.items.len > 0) {
                const last = &p.edits.items[p.edits.items.len - 1];
                if (last.old.end >= edit.old.start) {
                    last.old.end = edit.old.end;
                    last.new.end = edit.new.end;
                    return;
                }
            }
            p.edits.append(gpa, edit) catch st.oom();
        }

        /// The patch that has the effect of applying `p` and then `new_edits` (a patch of
        /// `p`'s new text). The caller owns it.
        pub fn compose(p: *const Self, gpa: Allocator, new_edits: []const E) Self {
            const old_edits = p.edits.items;
            var old_ix: usize = 0;
            var new_ix: usize = 0;
            // The edits at the heads of both sequences, which composing may trim from the
            // front (Rust's `peek_mut`).
            var old_head: ?E = if (old_edits.len > 0) old_edits[0] else null;
            var new_head: ?E = if (new_edits.len > 0) new_edits[0] else null;
            var composed: Self = .{};

            var old_start: T = 0;
            var new_start: T = 0;
            while (true) {
                // Push the old edit if its new end is before the new edit's old start.
                if (old_head) |old_edit| {
                    if (new_head == null or old_edit.new.end < new_head.?.old.start) {
                        const catchup = old_edit.old.start - old_start;
                        old_start += catchup;
                        new_start += catchup;

                        const old_end = old_start + old_edit.oldLen();
                        const new_end = new_start + old_edit.newLen();
                        composed.push(gpa, .init(old_start, old_end, new_start, new_end));
                        old_start = old_end;
                        new_start = new_end;
                        old_ix += 1;
                        old_head = if (old_ix < old_edits.len) old_edits[old_ix] else null;
                        continue;
                    }
                }

                // Push the new edit if its old end is before the old edit's new start.
                if (new_head) |new_edit| {
                    if (old_head == null or new_edit.old.end < old_head.?.new.start) {
                        const catchup = new_edit.new.start - new_start;
                        old_start += catchup;
                        new_start += catchup;

                        const old_end = old_start + new_edit.oldLen();
                        const new_end = new_start + new_edit.newLen();
                        composed.push(gpa, .init(old_start, old_end, new_start, new_end));
                        old_start = old_end;
                        new_start = new_end;
                        new_ix += 1;
                        new_head = if (new_ix < new_edits.len) new_edits[new_ix] else null;
                        continue;
                    }
                }

                // If we still have edits by this point then they must intersect, so we
                // compose them.
                const old_edit = if (old_head) |*e| e else break;
                const new_edit = if (new_head) |*e| e else break;
                if (old_edit.new.start < new_edit.old.start) {
                    const catchup = old_edit.old.start - old_start;
                    old_start += catchup;
                    new_start += catchup;

                    const overshoot = new_edit.old.start - old_edit.new.start;
                    const old_end = @min(old_start + overshoot, old_edit.old.end);
                    const new_end = new_start + overshoot;
                    composed.push(gpa, .init(old_start, old_end, new_start, new_end));

                    old_edit.old.start = old_end;
                    old_edit.new.start += overshoot;
                    old_start = old_end;
                    new_start = new_end;
                } else {
                    const catchup = new_edit.new.start - new_start;
                    old_start += catchup;
                    new_start += catchup;

                    const overshoot = old_edit.new.start - new_edit.old.start;
                    const old_end = old_start + overshoot;
                    const new_end = @min(new_start + overshoot, new_edit.new.end);
                    composed.push(gpa, .init(old_start, old_end, new_start, new_end));

                    new_edit.old.start += overshoot;
                    new_edit.new.start = new_end;
                    old_start = old_end;
                    new_start = new_end;
                }

                if (old_edit.new.end > new_edit.old.end) {
                    const old_end = old_start + @min(old_edit.oldLen(), new_edit.oldLen());
                    const new_end = new_start + new_edit.newLen();
                    composed.push(gpa, .init(old_start, old_end, new_start, new_end));

                    old_edit.old.start = old_end;
                    old_edit.new.start = new_edit.old.end;
                    old_start = old_end;
                    new_start = new_end;
                    new_ix += 1;
                    new_head = if (new_ix < new_edits.len) new_edits[new_ix] else null;
                } else {
                    const old_end = old_start + old_edit.oldLen();
                    const new_end = new_start + @min(old_edit.newLen(), new_edit.newLen());
                    composed.push(gpa, .init(old_start, old_end, new_start, new_end));

                    new_edit.old.start = old_edit.new.end;
                    new_edit.new.start = new_end;
                    old_start = old_end;
                    new_start = new_end;
                    old_ix += 1;
                    old_head = if (old_ix < old_edits.len) old_edits[old_ix] else null;
                }
            }

            return composed;
        }

        /// The index of the last edit starting at or before `old`, if any.
        fn lastStartingAtOrBefore(p: *const Self, old: T) ?usize {
            const ix = std.sort.upperBound(E, p.edits.items, old, struct {
                fn order(o: T, probe: E) std.math.Order {
                    return std.math.order(o, probe.old.start);
                }
            }.order);
            return if (ix == 0) null else ix - 1;
        }

        /// Where old position `old` ends up in the new text.
        pub fn oldToNew(p: *const Self, old: T) T {
            const ix = p.lastStartingAtOrBefore(old) orelse return old;
            const edit = p.edits.items[ix];
            return if (old >= edit.old.end) edit.new.end + (old - edit.old.end) else edit.new.start;
        }

        /// The edit that touches old position `old`: one with `old.start <= old <= old.end`
        /// (note, inclusive on the right). If none does, an empty edit at the position `old`
        /// moves to.
        pub fn editForOldPosition(p: *const Self, old: T) E {
            const ix = p.lastStartingAtOrBefore(old) orelse return .init(old, old, old, old);
            const edit = p.edits.items[ix];
            if (old > edit.old.end) {
                const translated = edit.new.end + (old - edit.old.end);
                return .init(old, old, translated, translated);
            }
            return edit;
        }
    };
}

const testing = std.testing;
const P = Patch(u32);
const E32 = Edit(u32);

fn ed(os: u32, oe: u32, ns: u32, ne: u32) E32 {
    return .init(os, oe, ns, ne);
}

fn applyPatch(list: *std.ArrayList(u8), patch: []const E32, new_text: []const u8) void {
    var i = patch.len;
    while (i > 0) {
        i -= 1;
        const edit = patch[i];
        list.replaceRange(testing.allocator, edit.old.start, edit.old.end - edit.old.start, new_text[edit.new.start..edit.new.end]) catch st.oom();
    }
}

fn assertPatchComposition(old: []const E32, new: []const E32, composed: []const E32) !void {
    const gpa = testing.allocator;
    const original = "abcdefghijklmnopqrstuvwxy";
    const inserted = "ABCDEFGHIJKLMNOPQRSTUVWXY";

    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(gpa);
    try expected.appendSlice(gpa, original);
    applyPatch(&expected, old, inserted);
    applyPatch(&expected, new, inserted);

    var actual: std.ArrayList(u8) = .empty;
    defer actual.deinit(gpa);
    try actual.appendSlice(gpa, original);
    applyPatch(&actual, composed, expected.items);
    try testing.expectEqualStrings(expected.items, actual.items);

    var old_patch = P.init(gpa, old);
    defer old_patch.deinit(gpa);
    var result = old_patch.compose(gpa, new);
    defer result.deinit(gpa);
    try testing.expectEqualSlices(E32, composed, result.items());
}

test "one disjoint edit" {
    try assertPatchComposition(&.{ed(1, 3, 1, 4)}, &.{ed(0, 0, 0, 4)}, &.{ ed(0, 0, 0, 4), ed(1, 3, 5, 8) });
    try assertPatchComposition(&.{ed(1, 3, 1, 4)}, &.{ed(5, 9, 5, 7)}, &.{ ed(1, 3, 1, 4), ed(4, 8, 5, 7) });
}

test "one overlapping edit" {
    try assertPatchComposition(&.{ed(1, 3, 1, 4)}, &.{ed(3, 5, 3, 6)}, &.{ed(1, 4, 1, 6)});
}

test "two disjoint and overlapping" {
    try assertPatchComposition(
        &.{ ed(1, 3, 1, 4), ed(8, 12, 9, 11) },
        &.{ ed(0, 0, 0, 4), ed(3, 10, 7, 9) },
        &.{ ed(0, 0, 0, 4), ed(1, 12, 5, 10) },
    );
}

test "two new edits overlapping one old edit" {
    try assertPatchComposition(&.{ed(0, 0, 0, 3)}, &.{ ed(0, 0, 0, 1), ed(1, 2, 2, 2) }, &.{ed(0, 0, 0, 3)});
    try assertPatchComposition(&.{ed(2, 3, 2, 4)}, &.{ ed(0, 2, 0, 1), ed(3, 3, 2, 5) }, &.{ed(0, 3, 0, 6)});
    try assertPatchComposition(&.{ed(0, 0, 0, 2)}, &.{ ed(0, 0, 0, 2), ed(2, 5, 4, 4) }, &.{ed(0, 3, 0, 4)});
}

test "two new edits touching one old edit" {
    try assertPatchComposition(
        &.{ ed(2, 3, 2, 4), ed(7, 7, 8, 11) },
        &.{ ed(2, 3, 2, 2), ed(4, 4, 3, 4) },
        &.{ ed(2, 3, 2, 4), ed(7, 7, 8, 11) },
    );
}

test "old to new" {
    var patch = P.init(testing.allocator, &.{ ed(2, 4, 2, 4), ed(7, 8, 7, 11) });
    defer patch.deinit(testing.allocator);
    const expected = [_]u32{ 0, 1, 2, 2, 4, 5, 6, 7, 11, 12 };
    for (expected, 0..) |new, old| try testing.expectEqual(new, patch.oldToNew(@intCast(old)));
}

test "edit for old position" {
    var patch = P.init(testing.allocator, &.{ ed(2, 4, 2, 5), ed(7, 8, 8, 8) });
    defer patch.deinit(testing.allocator);
    try testing.expectEqual(ed(1, 1, 1, 1), patch.editForOldPosition(1));
    try testing.expectEqual(ed(2, 4, 2, 5), patch.editForOldPosition(2));
    try testing.expectEqual(ed(2, 4, 2, 5), patch.editForOldPosition(4));
    try testing.expectEqual(ed(5, 5, 6, 6), patch.editForOldPosition(5));
    try testing.expectEqual(ed(7, 8, 8, 8), patch.editForOldPosition(8));
    try testing.expectEqual(ed(9, 9, 9, 9), patch.editForOldPosition(9));
}

test "random patch compositions" {
    const gpa = testing.allocator;
    const operations = 20;
    for (0..100) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const rng = prng.random();

        var initial: std.ArrayList(u8) = .empty;
        defer initial.deinit(gpa);
        for (0..rng.intRangeAtMost(usize, 0, 100)) |_| try initial.append(gpa, rng.intRangeAtMost(u8, 'a', 'z'));

        // Generate two sequential patches.
        var expected: std.ArrayList(u8) = .empty;
        defer expected.deinit(gpa);
        try expected.appendSlice(gpa, initial.items);
        var patches: [2]std.ArrayList(E32) = .{ .empty, .empty };
        defer for (&patches) |*p| p.deinit(gpa);
        for (&patches) |*patch| {
            var delta: i64 = 0;
            var last_edit_end: usize = 0;
            for (0..operations) |_| {
                if (last_edit_end >= expected.items.len) break;
                const end = rng.intRangeAtMost(usize, last_edit_end, expected.items.len);
                const start = rng.intRangeAtMost(usize, last_edit_end, end);
                const old_len = end - start;
                var new_len = rng.intRangeAtMost(usize, 0, 3);
                if (start == end and new_len == 0) new_len += 1;
                last_edit_end = start + new_len + 1;

                var new_chars: [3]u8 = undefined;
                for (new_chars[0..new_len]) |*c| c.* = rng.intRangeAtMost(u8, 'A', 'Z');
                try patch.append(gpa, ed(
                    @intCast(@as(i64, @intCast(start)) - delta),
                    @intCast(@as(i64, @intCast(end)) - delta),
                    @intCast(start),
                    @intCast(start + new_len),
                ));
                try expected.replaceRange(gpa, start, old_len, new_chars[0..new_len]);
                delta += @as(i64, @intCast(new_len)) - @as(i64, @intCast(old_len));
            }
        }

        // Composing the patches must have the effect of applying them one after the other.
        const first: P = .{ .edits = patches[0] };
        var composed = first.compose(gpa, patches[1].items);
        defer composed.deinit(gpa);

        var actual = initial;
        initial = .empty;
        defer actual.deinit(gpa);
        for (composed.items()) |edit| {
            try actual.replaceRange(gpa, edit.new.start, edit.oldLen(), expected.items[edit.new.start..edit.new.end]);
        }
        testing.expectEqualStrings(expected.items, actual.items) catch |err| {
            std.debug.print("seed {d}\n", .{seed});
            return err;
        };
    }
}
