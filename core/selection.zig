//! Multi-cursor selections with Helix's `(anchor, head)` ranges, kept across concurrent edits
//! as CRDT anchors. Port of `crates/editor_core/src/selection.rs`.
//!
//! Rust's `SelectionSet` methods take the set by value and return a new one; here they change
//! it in place. Its ranges live in an `ArrayList` (Rust keeps one inline), so a set owns
//! memory: `deinit` it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const rope_ = @import("../rope/rope.zig");
const Rope = rope_.Rope;
const text = @import("../text/text.zig");
const Anchor = text.Anchor;
const BufferSnapshot = text.BufferSnapshot;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const command = @import("command.zig");
const Direction = command.Direction;
const Mode = command.Mode;
const g = @import("grapheme.zig");

/// One directional selection in UTF-8 byte offsets: `anchor` stays, `head` moves. In normal
/// and select modes a selection not at the end of the text covers at least one cluster
/// (`cursor` is the left edge of the block cursor).
pub const SelectionRange = struct {
    anchor: usize,
    head: usize,
    /// Sticky column for vertical motion, in terminal cells from the line start.
    goal_column: ?u32 = null,

    pub fn init(anchor: usize, head: usize) SelectionRange {
        return .{ .anchor = anchor, .head = head };
    }

    pub fn point(offset: usize) SelectionRange {
        return .init(offset, offset);
    }

    pub fn from(r: SelectionRange) usize {
        return @min(r.anchor, r.head);
    }

    pub fn to(r: SelectionRange) usize {
        return @max(r.anchor, r.head);
    }

    pub fn len(r: SelectionRange) usize {
        return r.to() - r.from();
    }

    pub fn isEmpty(r: SelectionRange) bool {
        return r.anchor == r.head;
    }

    pub fn eql(a: SelectionRange, b: SelectionRange) bool {
        return a.anchor == b.anchor and a.head == b.head and a.goal_column == b.goal_column;
    }

    pub fn direction(r: SelectionRange) Direction {
        return if (r.head < r.anchor) .backward else .forward;
    }

    pub fn flip(r: SelectionRange) SelectionRange {
        return .{ .anchor = r.head, .head = r.anchor, .goal_column = r.goal_column };
    }

    pub fn withDirection(r: SelectionRange, dir: Direction) SelectionRange {
        return if (r.direction() == dir) r else r.flip();
    }

    /// Whether the ranges overlap, by Helix's rules (ranges starting together always do).
    pub fn overlaps(a: SelectionRange, b: SelectionRange) bool {
        return a.from() == b.from() or (a.to() > b.from() and b.to() > a.from());
    }

    /// The range covering both, backward when both are.
    pub fn merge(a: SelectionRange, b: SelectionRange) SelectionRange {
        if (a.anchor > a.head and b.anchor > b.head) {
            return .init(@max(a.anchor, b.anchor), @min(a.head, b.head));
        }
        return .init(@min(a.from(), b.from()), @max(a.to(), b.to()));
    }

    /// The left edge of the block cursor on `head`.
    pub fn cursor(r: SelectionRange, rope: *const Rope) usize {
        return if (r.head > r.anchor) g.prevGraphemeBoundary(rope, r.head) else r.head;
    }

    /// Moves the block cursor to `char_byte_idx`, or extends to it, with Helix's
    /// one-cluster-wide block semantics.
    pub fn putCursor(r: SelectionRange, rope: *const Rope, char_byte_idx: usize, extend: bool) SelectionRange {
        if (!extend) return .point(char_byte_idx);
        const anchor = if (r.head >= r.anchor and char_byte_idx < r.anchor)
            g.nextGraphemeBoundary(rope, r.anchor)
        else if (r.head < r.anchor and char_byte_idx >= r.anchor)
            g.prevGraphemeBoundary(rope, r.anchor)
        else
            r.anchor;
        if (anchor <= char_byte_idx) return .init(anchor, g.nextGraphemeBoundary(rope, char_byte_idx));
        return .init(anchor, char_byte_idx);
    }

    /// The range with both ends on cluster boundaries, widened outward.
    pub fn graphemeAligned(r: SelectionRange, rope: *const Rope) SelectionRange {
        const n = rope.len();
        const a = @min(r.anchor, n);
        const h = @min(r.head, n);
        var new_anchor: usize = undefined;
        var new_head: usize = undefined;
        switch (std.math.order(a, h)) {
            .eq => {
                new_anchor = g.ensureGraphemeBoundaryPrev(rope, a);
                new_head = new_anchor;
            },
            .lt => {
                new_anchor = g.ensureGraphemeBoundaryPrev(rope, a);
                new_head = g.ensureGraphemeBoundaryNext(rope, h);
            },
            .gt => {
                new_anchor = g.ensureGraphemeBoundaryNext(rope, a);
                new_head = g.ensureGraphemeBoundaryPrev(rope, h);
            },
        }
        return .{
            .anchor = new_anchor,
            .head = new_head,
            .goal_column = if (new_anchor == r.anchor) r.goal_column else null,
        };
    }

    /// An empty range widened to the cluster after it.
    pub fn minWidth1(r: SelectionRange, rope: *const Rope) SelectionRange {
        if (r.anchor != r.head) return r;
        return .{ .anchor = r.anchor, .head = g.nextGraphemeBoundary(rope, r.head), .goal_column = r.goal_column };
    }

    pub fn intoAnchored(r: SelectionRange, snapshot: *const BufferSnapshot) AnchoredSelection {
        const ends: [2]Anchor = switch (std.math.order(r.anchor, r.head)) {
            .eq => .{ snapshot.anchorAfter(r.anchor), snapshot.anchorAfter(r.head) },
            .lt => .{ snapshot.anchorAfter(r.anchor), snapshot.anchorBefore(r.head) },
            .gt => .{ snapshot.anchorBefore(r.anchor), snapshot.anchorAfter(r.head) },
        };
        return .{ .anchor = ends[0], .head = ends[1], .goal_column = r.goal_column };
    }
};

/// A non-empty, sorted set of non-overlapping selections, one of them primary.
pub const SelectionSet = struct {
    ranges: std.ArrayList(SelectionRange),
    primary_index: usize,

    pub fn single(gpa: Allocator, range: SelectionRange) SelectionSet {
        var ranges: std.ArrayList(SelectionRange) = .empty;
        ranges.append(gpa, range) catch oom();
        return .{ .ranges = ranges, .primary_index = 0 };
    }

    pub fn point(gpa: Allocator, offset: usize) SelectionSet {
        return .single(gpa, .point(offset));
    }

    /// The set of `ranges` (copied; not empty), normalized.
    pub fn init(gpa: Allocator, ranges: []const SelectionRange, primary_index: usize) SelectionSet {
        std.debug.assert(ranges.len > 0); // a selection set cannot be empty
        var set: SelectionSet = .{
            .ranges = .empty,
            .primary_index = @min(primary_index, ranges.len - 1),
        };
        set.ranges.appendSlice(gpa, ranges) catch oom();
        set.normalize();
        return set;
    }

    pub fn deinit(s: *SelectionSet, gpa: Allocator) void {
        s.ranges.deinit(gpa);
    }

    pub fn clone(s: *const SelectionSet, gpa: Allocator) SelectionSet {
        return .{ .ranges = s.ranges.clone(gpa) catch oom(), .primary_index = s.primary_index };
    }

    pub fn eql(a: *const SelectionSet, b: *const SelectionSet) bool {
        if (a.primary_index != b.primary_index or a.ranges.items.len != b.ranges.items.len) return false;
        for (a.ranges.items, b.ranges.items) |x, y| if (!x.eql(y)) return false;
        return true;
    }

    pub fn items(s: *const SelectionSet) []const SelectionRange {
        return s.ranges.items;
    }

    pub fn primary(s: *const SelectionSet) SelectionRange {
        return s.ranges.items[s.primary_index];
    }

    pub fn len(s: *const SelectionSet) usize {
        return s.ranges.items.len;
    }

    /// Keeps only the primary selection.
    pub fn intoSingle(s: *SelectionSet) void {
        s.ranges.items[0] = s.primary();
        s.ranges.shrinkRetainingCapacity(1);
        s.primary_index = 0;
    }

    /// Replaces each range `r` with `f(context, r)`, then normalizes.
    pub fn transform(s: *SelectionSet, context: anytype, comptime f: fn (@TypeOf(context), SelectionRange) SelectionRange) void {
        for (s.ranges.items) |*r| r.* = f(context, r.*);
        s.normalize();
    }

    /// Replaces each range `r` with the ranges `f(context, gpa, r, out)` appends to `out`,
    /// then normalizes; if none are left, keeps the primary one.
    pub fn transformMany(s: *SelectionSet, gpa: Allocator, context: anytype, comptime f: fn (@TypeOf(context), Allocator, SelectionRange, *std.ArrayList(SelectionRange)) void) void {
        const old_primary = s.primary();
        var out: std.ArrayList(SelectionRange) = .empty;
        for (s.ranges.items) |r| f(context, gpa, r, &out);
        s.ranges.deinit(gpa);
        s.ranges = out;
        if (out.items.len == 0) {
            s.ranges.append(gpa, old_primary) catch oom();
            s.primary_index = 0;
            return;
        }
        s.primary_index = @min(s.primary_index, s.ranges.items.len - 1);
        s.normalize();
    }

    /// Sorts the ranges and merges the overlapping ones, keeping track of the primary one.
    pub fn normalize(s: *SelectionSet) void {
        const rs = s.ranges.items;
        if (rs.len < 2) return;
        var primary_range = rs[s.primary_index];
        std.mem.sort(SelectionRange, rs, {}, struct {
            fn lessThan(_: void, a: SelectionRange, b: SelectionRange) bool {
                return a.from() < b.from();
            }
        }.lessThan);

        // Rust's `dedup_by`: merge each range into the last one kept while they overlap.
        var kept: usize = 1;
        for (rs[1..]) |curr| {
            const prev = &rs[kept - 1];
            if (prev.overlaps(curr)) {
                const merged = curr.merge(prev.*);
                if (prev.eql(primary_range) or curr.eql(primary_range)) primary_range = merged;
                prev.* = merged;
            } else {
                rs[kept] = curr;
                kept += 1;
            }
        }
        s.ranges.shrinkRetainingCapacity(kept);
        s.primary_index = for (s.ranges.items, 0..) |r, i| {
            if (r.eql(primary_range)) break i;
        } else 0;
    }

    /// Puts both ends of every range on cluster boundaries and, in normal and select modes,
    /// makes each at least one cluster wide; then normalizes.
    pub fn ensureInvariants(s: *SelectionSet, rope: *const Rope, mode: Mode) void {
        switch (mode) {
            .insert => s.transform(rope, struct {
                fn f(r_: *const Rope, r: SelectionRange) SelectionRange {
                    return r.graphemeAligned(r_);
                }
            }.f),
            .normal, .select => s.transform(rope, struct {
                fn f(r_: *const Rope, r: SelectionRange) SelectionRange {
                    return r.graphemeAligned(r_).minWidth1(r_).graphemeAligned(r_);
                }
            }.f),
        }
    }

    /// The ranges as anchors in `snapshot` (owned by the caller), and the primary index.
    pub fn intoAnchored(s: *const SelectionSet, gpa: Allocator, snapshot: *const BufferSnapshot) Anchored {
        const out = gpa.alloc(AnchoredSelection, s.ranges.items.len) catch oom();
        for (out, s.ranges.items) |*a, r| a.* = r.intoAnchored(snapshot);
        return .{ .selections = out, .primary_index = s.primary_index };
    }

    pub const Anchored = struct { selections: []AnchoredSelection, primary_index: usize };

    /// The set the anchors resolve to in `snapshot`, with the invariants of `mode`.
    pub fn fromAnchored(gpa: Allocator, anchored: []const AnchoredSelection, primary_index: usize, snapshot: *const BufferSnapshot, mode: Mode) SelectionSet {
        var set = if (anchored.len == 0) point(gpa, 0) else blk: {
            var ranges: std.ArrayList(SelectionRange) = .empty;
            ranges.ensureTotalCapacity(gpa, anchored.len) catch oom();
            for (anchored) |*a| ranges.appendAssumeCapacity(a.resolve(snapshot));
            var set: SelectionSet = .{ .ranges = ranges, .primary_index = @min(primary_index, anchored.len - 1) };
            set.normalize();
            break :blk set;
        };
        set.ensureInvariants(&snapshot.visible_text, mode);
        return set;
    }
};

/// A selection anchored in the CRDT text, so it follows local and outside edits.
pub const AnchoredSelection = struct {
    anchor: Anchor,
    head: Anchor,
    goal_column: ?u32,

    pub fn resolve(a: *const AnchoredSelection, snapshot: *const BufferSnapshot) SelectionRange {
        return .{
            .anchor = snapshot.offsetForAnchor(&a.anchor),
            .head = snapshot.offsetForAnchor(&a.head),
            .goal_column = a.goal_column,
        };
    }
};

const testing = std.testing;

test "anchored selections follow edits" {
    const gpa = testing.allocator;
    var buffer = text.Buffer.init(gpa, .local, try text.BufferId.init(1), "hello world");
    defer buffer.deinit(gpa);
    var set = SelectionSet.init(gpa, &.{ .init(6, 11), .init(0, 0), .{ .anchor = 4, .head = 2, .goal_column = 3 } }, 2);
    defer set.deinit(gpa);
    try testing.expectEqual(1, set.primary_index);
    const anchored = set.intoAnchored(gpa, &buffer.snapshot);
    defer gpa.free(anchored.selections);

    var op = buffer.edit(gpa, &.{ .{ .start = 0, .end = 0, .text = ">> " }, .{ .start = 5, .end = 6, .text = "" } });
    op.deinit(gpa);
    // ">> helloworld": the cursor at 0 is anchored to the text after it, so the insertion
    // lands before it; the backward range and the range around "world" follow their text.
    var resolved = SelectionSet.fromAnchored(gpa, anchored.selections, anchored.primary_index, &buffer.snapshot, .insert);
    defer resolved.deinit(gpa);
    try testing.expectEqualSlices(SelectionRange, &.{
        .init(3, 3),
        .{ .anchor = 7, .head = 5, .goal_column = 3 },
        .init(8, 13),
    }, resolved.items());
    try testing.expectEqual(1, resolved.primary_index);

    var empty = SelectionSet.fromAnchored(gpa, &.{}, 0, &buffer.snapshot, .normal);
    defer empty.deinit(gpa);
    try testing.expectEqualSlices(SelectionRange, &.{.init(0, 1)}, empty.items());
}

test "transformMany keeps the primary range when nothing is left" {
    const gpa = testing.allocator;
    var set = SelectionSet.init(gpa, &.{ .init(0, 1), .init(4, 6) }, 1);
    defer set.deinit(gpa);
    set.transformMany(gpa, {}, struct {
        fn f(_: void, _: Allocator, _: SelectionRange, _: *std.ArrayList(SelectionRange)) void {}
    }.f);
    try testing.expectEqualSlices(SelectionRange, &.{.init(4, 6)}, set.items());
    try testing.expectEqual(0, set.primary_index);
}
