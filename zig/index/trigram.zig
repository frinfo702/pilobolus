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
