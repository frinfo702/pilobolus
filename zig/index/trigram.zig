//! Trigram extraction. Port of the first half of `crates/editor_index/src/trigram.rs`.
//!
//! Trigrams are three consecutive bytes with ASCII letters folded to lowercase, so one index
//! serves case-sensitive and case-insensitive searches; candidates are always verified against
//! the text. Trigrams spanning a line break are not indexed: matches are verified per line.

const std = @import("std");
const Allocator = std.mem.Allocator;
const oom = @import("../sum_tree/sum_tree.zig").oom;

/// A trigram packed as `b0 << 16 | b1 << 8 | b2`.
pub const Trigram = u32;

fn fold(b: u8) u32 {
    return std.ascii.toLower(b);
}

/// Reusable scratch space for `extract`: a 2 MiB bit set over every possible trigram,
/// cleared after each file by walking only the bits that were set.
pub const Scratch = struct {
    gpa: Allocator,
    bits: []u64,
    keys: std.ArrayList(Trigram) = .empty,

    pub fn init(gpa: Allocator) Scratch {
        const bits = gpa.alloc(u64, (1 << 24) / 64) catch oom();
        @memset(bits, 0);
        return .{ .gpa = gpa, .bits = bits };
    }

    pub fn deinit(s: *Scratch) void {
        s.gpa.free(s.bits);
        s.keys.deinit(s.gpa);
    }

    /// The sorted, distinct trigrams of `text`, valid until the next call.
    pub fn extract(s: *Scratch, text: []const u8) []const Trigram {
        s.keys.clearRetainingCapacity();
        if (text.len < 3) return s.keys.items;
        var key: u32 = (fold(text[0]) << 8) | fold(text[1]);
        // Index just past the latest newline seen: a window starting before it spans one.
        var clean_from: usize = if (text[1] == '\n') 2 else if (text[0] == '\n') 1 else 0;
        for (text[2..], 2..) |b, i| {
            key = ((key << 8) | fold(b)) & 0x00FF_FFFF;
            if (b == '\n') clean_from = i + 1;
            if (i - 2 < clean_from) continue;
            const word = key >> 6;
            const bit = @as(u64, 1) << @intCast(key & 63);
            if (s.bits[word] & bit == 0) {
                s.bits[word] |= bit;
                s.keys.append(s.gpa, key) catch oom();
            }
        }
        for (s.keys.items) |k| s.bits[k >> 6] = 0;
        std.mem.sortUnstable(Trigram, s.keys.items, {}, std.sort.asc(Trigram));
        return s.keys.items;
    }
};

/// The trigrams of `s` as a literal search would require them (no newlines in `s`), sorted
/// and distinct.
pub fn literalTrigrams(gpa: Allocator, s: []const u8) []Trigram {
    var out: std.ArrayList(Trigram) = .empty;
    if (s.len >= 3) for (0..s.len - 2) |i| {
        const w = s[i..][0..3];
        if (std.mem.indexOfScalar(u8, w, '\n') != null) continue;
        out.append(gpa, (fold(w[0]) << 16) | (fold(w[1]) << 8) | fold(w[2])) catch oom();
    };
    std.mem.sortUnstable(Trigram, out.items, {}, std.sort.asc(Trigram));
    var n: usize = 0;
    for (out.items) |x| {
        if (n > 0 and out.items[n - 1] == x) continue;
        out.items[n] = x;
        n += 1;
    }
    out.shrinkRetainingCapacity(n);
    return out.toOwnedSlice(gpa) catch oom();
}

/// What a file must contain to possibly match a search. Queries are small and short-lived:
/// they live in an arena.
pub const Query = union(enum) {
    /// Any file may match.
    all,
    /// The file must contain this trigram.
    tri: Trigram,
    @"and": []const Query,
    @"or": []const Query,

    /// Files containing `s` (case-insensitively, as trigrams are folded). Lines are matched
    /// one at a time, so only the parts between newlines count.
    pub fn literal(arena: Allocator, s: []const u8) Query {
        var parts: std.ArrayList(Query) = .empty;
        var it = std.mem.splitScalar(u8, s, '\n');
        while (it.next()) |part| parts.append(arena, ofTrigrams(arena, literalTrigrams(arena, part))) catch oom();
        return andOf(arena, parts.items);
    }

    /// Files containing every one of `tris`.
    pub fn ofTrigrams(arena: Allocator, tris: []const Trigram) Query {
        const parts = arena.alloc(Query, tris.len) catch oom();
        for (parts, tris) |*p, x| p.* = .{ .tri = x };
        return andOf(arena, parts);
    }

    /// The conjunction of `parts`, flattened: `all`s dropped, trigrams first (ascending),
    /// repeats next to each other merged.
    pub fn andOf(arena: Allocator, parts: []const Query) Query {
        var flat: std.ArrayList(Query) = .empty;
        for (parts) |p| switch (p) {
            .all => {},
            .@"and" => |inner| flat.appendSlice(arena, inner) catch oom(),
            else => flat.append(arena, p) catch oom(),
        };
        // Stable, as Rust's `sort_by_key`: trigrams by value, everything else after them in
        // its own order.
        std.sort.insertion(Query, flat.items, {}, struct {
            fn lessThan(_: void, a: Query, b: Query) bool {
                return switch (a) {
                    .tri => |x| switch (b) {
                        .tri => |y| x < y,
                        else => true,
                    },
                    else => false,
                };
            }
        }.lessThan);
        return collapse(.@"and", dedup(flat.items));
    }

    /// The disjunction of `parts`, flattened: `all` if any part is.
    pub fn orOf(arena: Allocator, parts: []const Query) Query {
        var flat: std.ArrayList(Query) = .empty;
        for (parts) |p| switch (p) {
            .all => return .all,
            .@"or" => |inner| flat.appendSlice(arena, inner) catch oom(),
            else => flat.append(arena, p) catch oom(),
        };
        return collapse(.@"or", dedup(flat.items));
    }

    fn dedup(items: []Query) []Query {
        var n: usize = 0;
        for (items) |q| {
            if (n > 0 and items[n - 1].eql(q)) continue;
            items[n] = q;
            n += 1;
        }
        return items[0..n];
    }

    fn collapse(comptime tag: std.meta.Tag(Query), items: []const Query) Query {
        return switch (items.len) {
            0 => .all,
            1 => items[0],
            else => @unionInit(Query, @tagName(tag), items),
        };
    }

    pub fn eql(a: Query, b: Query) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .all => true,
            .tri => |x| x == b.tri,
            inline .@"and", .@"or" => |xs, tag| xs.len == @field(b, @tagName(tag)).len and for (xs, @field(b, @tagName(tag))) |x, y| {
                if (!x.eql(y)) break false;
            } else true,
        };
    }
};

const t = std.testing;

fn tri(s: *const [3]u8) Trigram {
    return (fold(s[0]) << 16) | (fold(s[1]) << 8) | fold(s[2]);
}

test "extraction folds case, skips line breaks and agrees with literalTrigrams" {
    var s: Scratch = .init(t.allocator);
    defer s.deinit();
    try t.expectEqualSlices(Trigram, &.{ tri("abc"), tri("bcd") }, s.extract("ABcd\nx"));
    try t.expectEqualSlices(Trigram, &.{}, s.extract("a\nbc"));
    try t.expectEqualSlices(Trigram, &.{tri("xyz")}, s.extract("\nxyz"));
    // The bit set is clear again: the same text yields the same trigrams.
    try t.expectEqualSlices(Trigram, &.{tri("xyz")}, s.extract("\nxyz"));
    const lit = literalTrigrams(t.allocator, "abcABC");
    defer t.allocator.free(lit);
    try t.expectEqualSlices(Trigram, &.{ tri("abc"), tri("bca"), tri("cab") }, lit);
}

test "literal queries need every trigram of every line" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try t.expect(Query.literal(arena, "ab").eql(.all));
    try t.expect(Query.literal(arena, "ab\ncd").eql(.all));
    const abc = Query.literal(arena, "ABC");
    try t.expect(abc.eql(.{ .tri = literalTrigrams(arena, "abc")[0] }));
    // "abcd" and "xyz" across a newline: the three trigrams, sorted, and none spanning it.
    const q = Query.literal(arena, "abcd\nxyz");
    try t.expectEqual(3, q.@"and".len);
    var want = std.ArrayList(Trigram).empty;
    try want.appendSlice(arena, literalTrigrams(arena, "abcd"));
    try want.appendSlice(arena, literalTrigrams(arena, "xyz"));
    std.mem.sortUnstable(Trigram, want.items, {}, std.sort.asc(Trigram));
    for (q.@"and", want.items) |p, w| try t.expectEqual(w, p.tri);
    // Repeats merge; `or` with an `all` part is `all`.
    try t.expect(Query.literal(arena, "aaaa").eql(.{ .tri = literalTrigrams(arena, "aaa")[0] }));
    try t.expect(Query.orOf(arena, &.{ abc, .all }).eql(.all));
    try t.expect(Query.orOf(arena, &.{ abc, abc }).eql(abc));
}
