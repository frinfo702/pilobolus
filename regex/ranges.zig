//! Sets of Unicode scalar values as sorted, disjoint, non-adjacent ranges: the classes of the
//! regular expressions, with the operations `regex-syntax` applies to them (union,
//! intersection, difference, symmetric difference, negation over the scalar values, and
//! simple case folding).

const std = @import("std");
const Allocator = std.mem.Allocator;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const tables = @import("tables.zig");

pub const Range = [2]u21;
pub const max_scalar: u21 = 0x10FFFF;
const surrogates: Range = .{ 0xD800, 0xDFFF };

/// A set under construction or finished; `items` is canonical after `canonicalize` and after
/// every operation below.
pub const Set = struct {
    items: std.ArrayList(Range) = .empty,

    pub fn deinit(s: *Set, gpa: Allocator) void {
        s.items.deinit(gpa);
    }

    pub fn ranges(s: *const Set) []const Range {
        return s.items.items;
    }

    pub fn fromRanges(gpa: Allocator, rs: []const Range) Set {
        var s: Set = .{};
        s.items.appendSlice(gpa, rs) catch oom();
        s.canonicalize();
        return s;
    }

    pub fn clone(s: *const Set, gpa: Allocator) Set {
        return .{ .items = s.items.clone(gpa) catch oom() };
    }

    pub fn add(s: *Set, gpa: Allocator, lo: u21, hi: u21) void {
        s.items.append(gpa, .{ lo, hi }) catch oom();
    }

    /// Sorts and merges overlapping or adjacent ranges.
    pub fn canonicalize(s: *Set) void {
        const items = s.items.items;
        std.mem.sortUnstable(Range, items, {}, struct {
            fn lessThan(_: void, a: Range, b: Range) bool {
                return a[0] < b[0] or (a[0] == b[0] and a[1] < b[1]);
            }
        }.lessThan);
        var n: usize = 0;
        for (items) |r| {
            if (n > 0 and @as(u32, r[0]) <= @as(u32, items[n - 1][1]) + 1) {
                items[n - 1][1] = @max(items[n - 1][1], r[1]);
            } else {
                items[n] = r;
                n += 1;
            }
        }
        s.items.shrinkRetainingCapacity(n);
    }

    pub fn contains(s: *const Set, c: u21) bool {
        return containsIn(s.items.items, c);
    }

    pub fn unionWith(s: *Set, gpa: Allocator, o: *const Set) void {
        s.items.appendSlice(gpa, o.items.items) catch oom();
        s.canonicalize();
    }

    /// The scalar values not in the set (surrogates are never in a set, nor in its negation).
    pub fn negate(s: *Set, gpa: Allocator) void {
        var out: std.ArrayList(Range) = .empty;
        var next: u32 = 0;
        for (s.items.items) |r| {
            if (r[0] > next) appendScalars(gpa, &out, @intCast(next), r[0] - 1);
            next = @as(u32, r[1]) + 1;
        }
        if (next <= max_scalar) appendScalars(gpa, &out, @intCast(next), max_scalar);
        s.items.deinit(gpa);
        s.items = out;
    }

    pub fn intersectWith(s: *Set, gpa: Allocator, o: *const Set) void {
        var out: std.ArrayList(Range) = .empty;
        const a = s.items.items;
        const b = o.items.items;
        var i: usize = 0;
        var j: usize = 0;
        while (i < a.len and j < b.len) {
            const lo = @max(a[i][0], b[j][0]);
            const hi = @min(a[i][1], b[j][1]);
            if (lo <= hi) out.append(gpa, .{ lo, hi }) catch oom();
            if (a[i][1] < b[j][1]) i += 1 else j += 1;
        }
        s.items.deinit(gpa);
        s.items = out;
    }

    pub fn subtract(s: *Set, gpa: Allocator, o: *const Set) void {
        var neg = o.clone(gpa);
        defer neg.deinit(gpa);
        neg.negate(gpa);
        s.intersectWith(gpa, &neg);
    }

    pub fn symmetricDifference(s: *Set, gpa: Allocator, o: *const Set) void {
        var both = s.clone(gpa);
        defer both.deinit(gpa);
        both.intersectWith(gpa, o);
        s.unionWith(gpa, o);
        s.subtract(gpa, &both);
    }

    /// Adds every simple case folding of every member (`ClassUnicode::case_fold_simple`).
    pub fn caseFold(s: *Set, gpa: Allocator) void {
        const n = s.items.items.len;
        for (0..n) |k| {
            const r = s.items.items[k];
            // The folding table's characters inside the range.
            var i = std.sort.lowerBound(u21, &tables.fold_chars, r[0], orderU21);
            while (i < tables.fold_chars.len and tables.fold_chars[i] <= r[1]) : (i += 1) {
                for (tables.fold_targets[tables.fold_starts[i]..tables.fold_starts[i + 1]]) |c| s.add(gpa, c, c);
            }
        }
        s.canonicalize();
    }
};

fn orderU21(a: u21, b: u21) std.math.Order {
    return std.math.order(a, b);
}

fn appendScalars(gpa: Allocator, out: *std.ArrayList(Range), lo: u21, hi: u21) void {
    if (hi < surrogates[0] or lo > surrogates[1]) return out.append(gpa, .{ lo, hi }) catch oom();
    if (lo < surrogates[0]) out.append(gpa, .{ lo, surrogates[0] - 1 }) catch oom();
    if (hi > surrogates[1]) out.append(gpa, .{ surrogates[1] + 1, hi }) catch oom();
}

pub fn containsIn(rs: []const Range, c: u21) bool {
    var lo: usize = 0;
    var hi: usize = rs.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (c < rs[mid][0]) {
            hi = mid;
        } else if (c > rs[mid][1]) {
            lo = mid + 1;
        } else return true;
    }
    return false;
}

/// The other cases of `c` under simple case folding (empty for most characters).
pub fn foldsOf(c: u21) []const u21 {
    const i = std.sort.lowerBound(u21, &tables.fold_chars, c, orderU21);
    if (i == tables.fold_chars.len or tables.fold_chars[i] != c) return &.{};
    return tables.fold_targets[tables.fold_starts[i]..tables.fold_starts[i + 1]];
}

pub fn isWordChar(c: u21) bool {
    return containsIn(&tables.perl_word, c);
}

const t = std.testing;

fn expectSet(s: *const Set, want: []const Range) !void {
    try t.expectEqualSlices(Range, want, s.ranges());
}

test "set operations" {
    const gpa = t.allocator;
    var a = Set.fromRanges(gpa, &.{ .{ 'c', 'f' }, .{ 'a', 'b' }, .{ 'x', 'z' }, .{ 'e', 'h' } });
    defer a.deinit(gpa);
    try expectSet(&a, &.{ .{ 'a', 'h' }, .{ 'x', 'z' } });
    var b = Set.fromRanges(gpa, &.{.{ 'g', 'y' }});
    defer b.deinit(gpa);
    var i = a.clone(gpa);
    defer i.deinit(gpa);
    i.intersectWith(gpa, &b);
    try expectSet(&i, &.{ .{ 'g', 'h' }, .{ 'x', 'y' } });
    var d = a.clone(gpa);
    defer d.deinit(gpa);
    d.subtract(gpa, &b);
    try expectSet(&d, &.{ .{ 'a', 'f' }, .{ 'z', 'z' } });
    var x = a.clone(gpa);
    defer x.deinit(gpa);
    x.symmetricDifference(gpa, &b);
    try expectSet(&x, &.{ .{ 'a', 'f' }, .{ 'i', 'w' }, .{ 'z', 'z' } });
    var n = Set.fromRanges(gpa, &.{ .{ 0, 0x10 }, .{ 0xD000, 0xE000 } });
    defer n.deinit(gpa);
    n.negate(gpa);
    try expectSet(&n, &.{ .{ 0x11, 0xCFFF }, .{ 0xE001, 0x10FFFF } });
    n.negate(gpa);
    try expectSet(&n, &.{ .{ 0, 0x10 }, .{ 0xD000, 0xD7FF }, .{ 0xE000, 0xE000 } });
}

test "simple case folding" {
    const gpa = t.allocator;
    var k = Set.fromRanges(gpa, &.{.{ 'k', 'k' }});
    defer k.deinit(gpa);
    k.caseFold(gpa);
    try expectSet(&k, &.{ .{ 'K', 'K' }, .{ 'k', 'k' }, .{ 0x212A, 0x212A } });
    try t.expectEqualSlices(u21, &.{ 'S', 0x17F }, foldsOf('s'));
    try t.expectEqualSlices(u21, &.{}, foldsOf('1'));
    try t.expect(isWordChar('_') and isWordChar(0x3042) and !isWordChar('-'));
}
