//! Sets of file ids, as sorted arrays: what the Rust index keeps in roaring bitmaps (posting
//! lists, the files a segment covers, tombstones). File ids are handed out in increasing
//! order and never reused, so most inserts append. On disk a set is its length and the gaps
//! between its ids, as LEB128 varints.

const std = @import("std");
const Allocator = std.mem.Allocator;
const oom = @import("../sum_tree/sum_tree.zig").oom;

pub const IdSet = struct {
    ids: std.ArrayList(u32) = .empty,

    pub const empty: IdSet = .{};

    pub fn deinit(s: *IdSet, gpa: Allocator) void {
        s.ids.deinit(gpa);
    }

    pub fn len(s: *const IdSet) usize {
        return s.ids.items.len;
    }

    pub fn isEmpty(s: *const IdSet) bool {
        return s.ids.items.len == 0;
    }

    pub fn clone(s: *const IdSet, gpa: Allocator) IdSet {
        return .{ .ids = s.ids.clone(gpa) catch oom() };
    }

    /// Takes ownership of `ids`, which must be strictly increasing.
    pub fn fromOwned(ids: []u32) IdSet {
        std.debug.assert(isStrictlyIncreasing(ids));
        return .{ .ids = .fromOwnedSlice(ids) };
    }

    fn isStrictlyIncreasing(ids: []const u32) bool {
        if (ids.len < 2) return true;
        for (ids[0 .. ids.len - 1], ids[1..]) |a, b| if (a >= b) return false;
        return true;
    }

    fn lowerBound(s: *const IdSet, id: u32) usize {
        return std.sort.lowerBound(u32, s.ids.items, id, struct {
            fn order(a: u32, b: u32) std.math.Order {
                return std.math.order(a, b);
            }
        }.order);
    }

    pub fn contains(s: *const IdSet, id: u32) bool {
        const i = s.lowerBound(id);
        return i < s.ids.items.len and s.ids.items[i] == id;
    }

    /// Adds `id`; false when it was there already.
    pub fn insert(s: *IdSet, gpa: Allocator, id: u32) bool {
        const items = s.ids.items;
        if (items.len == 0 or items[items.len - 1] < id) {
            s.ids.append(gpa, id) catch oom();
            return true;
        }
        const i = s.lowerBound(id);
        if (items[i] == id) return false;
        s.ids.insert(gpa, i, id) catch oom();
        return true;
    }

    /// Removes `id`; false when it was not there.
    pub fn remove(s: *IdSet, id: u32) bool {
        const i = s.lowerBound(id);
        if (i == s.ids.items.len or s.ids.items[i] != id) return false;
        _ = s.ids.orderedRemove(i);
        return true;
    }

    /// `s ∪= o`.
    pub fn unionWith(s: *IdSet, gpa: Allocator, o: *const IdSet) void {
        if (o.isEmpty()) return;
        const a = s.ids.items;
        const b = o.ids.items;
        if (a.len == 0 or a[a.len - 1] < b[0]) return s.ids.appendSlice(gpa, b) catch oom();
        var out: std.ArrayList(u32) = .empty;
        out.ensureTotalCapacityPrecise(gpa, a.len + b.len) catch oom();
        var i: usize = 0;
        var j: usize = 0;
        while (i < a.len and j < b.len) {
            if (a[i] < b[j]) {
                out.appendAssumeCapacity(a[i]);
                i += 1;
            } else if (b[j] < a[i]) {
                out.appendAssumeCapacity(b[j]);
                j += 1;
            } else {
                out.appendAssumeCapacity(a[i]);
                i += 1;
                j += 1;
            }
        }
        out.appendSliceAssumeCapacity(a[i..]);
        out.appendSliceAssumeCapacity(b[j..]);
        s.ids.deinit(gpa);
        s.ids = out;
    }

    /// `s ∩= o`, in place.
    pub fn intersectWith(s: *IdSet, o: *const IdSet) void {
        const a = s.ids.items;
        const b = o.ids.items;
        var n: usize = 0;
        var j: usize = 0;
        for (a) |id| {
            while (j < b.len and b[j] < id) j += 1;
            if (j == b.len) break;
            if (b[j] == id) {
                a[n] = id;
                n += 1;
            }
        }
        s.ids.shrinkRetainingCapacity(n);
    }

    /// `s −= o`, in place.
    pub fn subtract(s: *IdSet, o: *const IdSet) void {
        if (o.isEmpty()) return;
        const a = s.ids.items;
        const b = o.ids.items;
        var n: usize = 0;
        var j: usize = 0;
        for (a) |id| {
            while (j < b.len and b[j] < id) j += 1;
            if (j < b.len and b[j] == id) continue;
            a[n] = id;
            n += 1;
        }
        s.ids.shrinkRetainingCapacity(n);
    }

    pub fn eql(s: *const IdSet, o: *const IdSet) bool {
        return std.mem.eql(u32, s.ids.items, o.ids.items);
    }

    /// Appends the encoded set to `out`.
    pub fn encode(s: *const IdSet, gpa: Allocator, out: *std.ArrayList(u8)) void {
        putVarint(gpa, out, s.ids.items.len);
        var prev: u32 = 0;
        for (s.ids.items, 0..) |id, i| {
            // The first id as is, then each gap less one (ids are distinct).
            putVarint(gpa, out, if (i == 0) id else id - prev - 1);
            prev = id;
        }
    }

    pub const DecodeError = error{Corrupt};

    /// Decodes a whole buffer `encode` wrote.
    pub fn decode(gpa: Allocator, bytes: []const u8) DecodeError!IdSet {
        var pos: usize = 0;
        const n = getVarint(bytes, &pos) orelse return error.Corrupt;
        // Each id takes at least a byte.
        if (n > bytes.len - pos) return error.Corrupt;
        var ids = std.ArrayList(u32).initCapacity(gpa, @intCast(n)) catch oom();
        errdefer ids.deinit(gpa);
        var prev: u64 = 0;
        for (0..@intCast(n)) |i| {
            const v = getVarint(bytes, &pos) orelse return error.Corrupt;
            const id = if (i == 0) v else prev + 1 + v;
            if (id > std.math.maxInt(u32)) return error.Corrupt;
            ids.appendAssumeCapacity(@intCast(id));
            prev = id;
        }
        if (pos != bytes.len) return error.Corrupt;
        return .{ .ids = ids };
    }
};

pub fn putVarint(gpa: Allocator, out: *std.ArrayList(u8), value: u64) void {
    var v = value;
    while (v >= 0x80) : (v >>= 7) out.append(gpa, @as(u8, @truncate(v)) | 0x80) catch oom();
    out.append(gpa, @truncate(v)) catch oom();
}

pub fn getVarint(data: []const u8, pos: *usize) ?u64 {
    var v: u64 = 0;
    var shift: u7 = 0;
    while (pos.* < data.len) {
        const b = data[pos.*];
        pos.* += 1;
        if (shift == 63 and b > 1) return null;
        v |= @as(u64, b & 0x7F) << @intCast(shift);
        if (b < 0x80) return v;
        shift += 7;
        if (shift > 63) return null;
    }
    return null;
}

const t = std.testing;

// The same operations on `IdSet` and on a `std.DynamicBitSet`, compared after each.
test "id sets agree with a bit set" {
    const gpa = t.allocator;
    var prng: std.Random.DefaultPrng = .init(0x1d5e7);
    const r = prng.random();
    for (0..200) |_| {
        const universe = 1 + r.uintLessThan(u32, 300);
        var sets: [3]IdSet = .{ .empty, .empty, .empty };
        defer for (&sets) |*s| s.deinit(gpa);
        var bits: [3]std.DynamicBitSet = undefined;
        for (&bits) |*b| b.* = try .initEmpty(gpa, universe);
        defer for (&bits) |*b| b.deinit();
        for (0..60) |_| {
            const k = r.uintLessThan(usize, 3);
            const o = r.uintLessThan(usize, 3);
            const id = r.uintLessThan(u32, universe);
            switch (r.uintLessThan(u8, 6)) {
                0, 1 => {
                    try t.expectEqual(!bits[k].isSet(id), sets[k].insert(gpa, id));
                    bits[k].set(id);
                },
                2 => {
                    try t.expectEqual(bits[k].isSet(id), sets[k].remove(id));
                    bits[k].unset(id);
                },
                3 => if (k != o) {
                    sets[k].unionWith(gpa, &sets[o]);
                    bits[k].setUnion(bits[o]);
                },
                4 => if (k != o) {
                    sets[k].intersectWith(&sets[o]);
                    bits[k].setIntersection(bits[o]);
                },
                else => if (k != o) {
                    sets[k].subtract(&sets[o]);
                    var inv = try bits[o].clone(gpa);
                    defer inv.deinit();
                    inv.toggleAll();
                    bits[k].setIntersection(inv);
                },
            }
            for (sets, bits) |s, b| {
                try t.expect(isStrictlyIncreasingSet(&s));
                try t.expectEqual(b.count(), s.len());
                var it = b.iterator(.{});
                for (s.ids.items) |x| try t.expectEqual(@as(?usize, x), it.next());
                try t.expect(s.contains(id) == b.isSet(id));
            }
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(gpa);
            sets[k].encode(gpa, &buf);
            var back = try IdSet.decode(gpa, buf.items);
            defer back.deinit(gpa);
            try t.expect(back.eql(&sets[k]));
        }
    }
}

fn isStrictlyIncreasingSet(s: *const IdSet) bool {
    return IdSet.isStrictlyIncreasing(s.ids.items);
}

test "decoding refuses damaged sets" {
    const gpa = t.allocator;
    var s: IdSet = .empty;
    defer s.deinit(gpa);
    for ([_]u32{ 0, 1, 7, 300, 70000, std.math.maxInt(u32) }) |id| _ = s.insert(gpa, id);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    s.encode(gpa, &buf);
    for (0..buf.items.len) |cut| try t.expectError(error.Corrupt, IdSet.decode(gpa, buf.items[0..cut]));
    try buf.append(gpa, 0);
    try t.expectError(error.Corrupt, IdSet.decode(gpa, buf.items));
    // An id past u32.
    try t.expectError(error.Corrupt, IdSet.decode(gpa, &.{ 2, 0xff, 0xff, 0xff, 0xff, 0x0f, 0 }));
    var empty = try IdSet.decode(gpa, &.{0});
    try t.expect(empty.isEmpty());
    empty.deinit(gpa);
}
