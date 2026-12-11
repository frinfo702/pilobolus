//! Ported from zed-industries/zed@344bcda06a42124147911e689684d48a8853ef6b,
//! `crates/text/src/locator.rs` (vendored here as `crates/text`). GPL-3.0-or-later.
//!
//! The `sum_tree::Item` impl of `Locator` is not ported: nothing builds a tree of locators.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Order = std.math.Order;
const st = @import("../sum_tree/sum_tree.zig");

/// An identifier for a position in an ordered collection.
///
/// Allows prepending and appending without renumbering existing locators, using
/// `between(lhs, rhs)`. The initial location for a collection should be
/// `between(min, max)`, leaving room for items before and after it.
///
/// Up to `inline_len` digits are stored inline (Rust's `SmallVec<[u64; 2]>`); longer
/// locators own heap memory, so a locator is copied with `clone` and freed with `deinit`.
pub const Locator = struct {
    len: u32,
    small: [inline_len]u64 = @splat(0),
    /// All the digits once there are more than `inline_len`; its length is the capacity.
    big: []u64 = &.{},

    const inline_len = 2;

    pub const min: Locator = .{ .len = 1, .small = .{ 0, 0 } };
    pub const max: Locator = .{ .len = 1, .small = .{ std.math.maxInt(u64), 0 } };

    pub fn deinit(l: *Locator, gpa: Allocator) void {
        gpa.free(l.big);
        l.* = undefined;
    }

    pub fn digits(l: *const Locator) []const u64 {
        return if (l.len > inline_len) l.big[0..l.len] else l.small[0..l.len];
    }

    /// A locator with `ds` as its digits.
    pub fn fromDigits(gpa: Allocator, ds: []const u64) Locator {
        var l: Locator = .{ .len = 0 };
        l.setDigits(gpa, ds);
        return l;
    }

    pub fn clone(l: *const Locator, gpa: Allocator) Locator {
        return fromDigits(gpa, l.digits());
    }

    /// Makes `l` equal to `other`, reusing its memory where it can.
    pub fn assign(l: *Locator, gpa: Allocator, other: *const Locator) void {
        if (l == other) return;
        l.setDigits(gpa, other.digits());
    }

    fn setDigits(l: *Locator, gpa: Allocator, ds: []const u64) void {
        if (ds.len <= inline_len) {
            @memcpy(l.small[0..ds.len], ds);
        } else {
            if (l.big.len < ds.len) {
                gpa.free(l.big);
                l.big = gpa.alloc(u64, ds.len) catch st.oom();
            }
            @memcpy(l.big[0..ds.len], ds);
        }
        l.len = @intCast(ds.len);
    }

    /// A locator after `lhs` and before `rhs`, which must be ordered so.
    pub fn between(gpa: Allocator, lhs: *const Locator, rhs: *const Locator) Locator {
        const l = lhs.digits();
        const r = rhs.digits();
        // Past both inputs the digits are 0 on the left and `maxInt` on the right, so the
        // gap is wide there and the loop ends within one digit of the longer input.
        var buf: [inline_len]u64 = undefined;
        var location: std.ArrayList(u64) = .initBuffer(&buf);
        var heap: std.ArrayList(u64) = .empty;
        defer heap.deinit(gpa);
        var ix: usize = 0;
        while (true) : (ix += 1) {
            const left: u64 = if (ix < l.len) l[ix] else 0;
            const right: u64 = if (ix < r.len) r[ix] else std.math.maxInt(u64);
            const gap = right -| left;
            // This shift is essential! It optimizes for the common case of sequential typing.
            const step = gap >> 48;
            // Take the slot just below `right` before resorting to another digit. Otherwise
            // every edit in a run that moves backwards, like holding backspace, would get a
            // locator one digit longer than the last.
            const mid = if (step == 0 and gap > 1) right - 1 else left + step;
            if (location.items.len < inline_len) {
                location.appendAssumeCapacity(mid);
            } else {
                if (heap.items.len == 0) heap.appendSlice(gpa, location.items) catch st.oom();
                heap.append(gpa, mid) catch st.oom();
            }
            if (mid > left) break;
        }
        return fromDigits(gpa, if (heap.items.len > 0) heap.items else location.items);
    }

    /// Lexicographic by digit, as the derived `Ord` of the digit vector.
    pub fn order(a: Locator, b: Locator) Order {
        return std.mem.order(u64, a.digits(), b.digits());
    }

    pub fn eql(a: *const Locator, b: *const Locator) bool {
        return std.mem.eql(u64, a.digits(), b.digits());
    }

    pub fn format(l: *const Locator, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll("Locator(");
        for (l.digits(), 0..) |d, i| {
            if (i > 0) try w.writeAll(", ");
            try w.print("{d}", .{d});
        }
        try w.writeAll(")");
    }
};

const testing = std.testing;

fn lt(a: *const Locator, b: *const Locator) bool {
    return Locator.order(a.*, b.*) == .lt;
}

test "locators" {
    const gpa = testing.allocator;
    for (0..100) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const rng = prng.random();
        var lhs: Locator = .min;
        var rhs: Locator = .min;
        defer lhs.deinit(gpa);
        defer rhs.deinit(gpa);
        while (lhs.eql(&rhs)) {
            var buf: [5]u64 = undefined;
            for (&[_]*Locator{ &lhs, &rhs }) |l| {
                const n = rng.intRangeAtMost(usize, 1, 5);
                for (buf[0..n]) |*d| d.* = rng.intRangeAtMost(u64, 0, 100);
                l.deinit(gpa);
                l.* = .fromDigits(gpa, buf[0..n]);
            }
        }
        if (lt(&rhs, &lhs)) std.mem.swap(Locator, &lhs, &rhs);

        var middle = Locator.between(gpa, &lhs, &rhs);
        defer middle.deinit(gpa);
        try testing.expect(lt(&lhs, &middle));
        try testing.expect(lt(&middle, &rhs));
        const m = middle.digits();
        for (0..m.len - 1) |ix| {
            const l: u64 = if (ix < lhs.len) lhs.digits()[ix] else 0;
            const r: u64 = if (ix < rhs.len) rhs.digits()[ix] else 0;
            try testing.expect(m[ix] == l or m[ix] == r);
        }
    }
}

test "locators longer than the inline digits" {
    const gpa = testing.allocator;
    var lhs = Locator.fromDigits(gpa, &.{ 1, 2, 3 });
    defer lhs.deinit(gpa);
    var rhs = Locator.fromDigits(gpa, &.{ 1, 2, 4 });
    defer rhs.deinit(gpa);
    var middle = Locator.between(gpa, &lhs, &rhs);
    defer middle.deinit(gpa);
    try testing.expectEqualSlices(u64, &.{ 1, 2, 3, std.math.maxInt(u64) >> 48 }, middle.digits());

    var copy = middle.clone(gpa);
    defer copy.deinit(gpa);
    try testing.expect(copy.eql(&middle));
    copy.assign(gpa, &Locator.min);
    try testing.expect(copy.eql(&Locator.min));
    copy.assign(gpa, &lhs);
    try testing.expect(copy.eql(&lhs));
}

// Simulates 100,000 sequential forward appends (the pattern used when building a buffer's
// initial fragments and when `pushFragmentsForInsertion` chains new text fragments).
test "sequential forward append stays at depth 1" {
    const gpa = testing.allocator;
    var prev: Locator = .min;
    for (0..100_000) |_| {
        const loc = Locator.between(gpa, &prev, &Locator.max);
        try testing.expectEqual(1, loc.len);
        prev = loc;
    }
}

// Simulates the most common real editing pattern: a fragment is split (producing a depth-1
// prefix), then 10,000 new fragments are inserted sequentially forward within that region.
test "typing at cursor stays at depth 2" {
    const gpa = testing.allocator;
    const initial = Locator.between(gpa, &Locator.min, &Locator.max);
    const prefix = Locator.between(gpa, &Locator.min, &initial);
    try testing.expectEqual(1, prefix.len);

    var prev = prefix;
    for (0..10_000) |_| {
        const loc = Locator.between(gpa, &prev, &initial);
        try testing.expectEqual(2, loc.len);
        prev = loc;
    }
}

// Simulates edits that move backwards through a fragment, like holding backspace or
// joining lines from the bottom up. Each edit splits the fragment's remaining prefix: the
// prefix gets a locator between the preceding fragment and its previous locator, and the
// deleted text gets one between the prefix's new and previous locators.
test "sequential backward edits stay at depth 2" {
    const gpa = testing.allocator;
    const preceding: Locator = .min;
    var prefix = Locator.between(gpa, &preceding, &Locator.max);
    for (0..10_000) |_| {
        const new_prefix = Locator.between(gpa, &preceding, &prefix);
        try testing.expectEqual(1, new_prefix.len);
        const deleted = Locator.between(gpa, &new_prefix, &prefix);
        try testing.expectEqual(2, deleted.len);
        prefix = new_prefix;
    }
}
