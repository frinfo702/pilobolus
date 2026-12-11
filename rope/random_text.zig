//! Random text for the rope tests and benchmarks, as upstream's `RandomCharIter`: mostly
//! ASCII letters and whitespace, with 2-, 3- and 4-byte characters mixed in.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn randomChar(rng: std.Random) u21 {
    return switch (rng.intRangeAtMost(u8, 0, 100)) {
        0...20 => '\n',
        21...30 => ' ',
        31...35 => '\t',
        36...80 => rng.intRangeAtMost(u8, 'a', 'z'),
        81...90 => ([_]u21{ 'é', 'α', '日', '語', '✅' })[rng.uintLessThan(usize, 5)],
        else => ([_]u21{ '🏀', '🍐', '🏳', '😀', '🦀' })[rng.uintLessThan(usize, 5)],
    };
}

fn pushChar(gpa: Allocator, out: *std.ArrayList(u8), c: u21) void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(c, &buf) catch unreachable;
    out.appendSlice(gpa, buf[0..n]) catch @panic("OOM");
}

/// `n` random characters, in a slice the caller owns.
pub fn randomText(gpa: Allocator, rng: std.Random, n: usize) []u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..n) |_| pushChar(gpa, &out, randomChar(rng));
    return out.toOwnedSlice(gpa) catch @panic("OOM");
}

/// Random characters up to `len` bytes: stops before the first that does not fit.
pub fn randomStringWithUtf8Len(gpa: Allocator, rng: std.Random, len: usize) []u8 {
    var out: std.ArrayList(u8) = .empty;
    while (true) {
        const c = randomChar(rng);
        if (out.items.len + utf8Len(c) > len) break;
        pushChar(gpa, &out, c);
    }
    return out.toOwnedSlice(gpa) catch @panic("OOM");
}

pub fn utf8Len(c: u21) usize {
    return std.unicode.utf8CodepointSequenceLength(c) catch unreachable;
}

pub fn utf16Len(c: u21) usize {
    return if (c >= 0x10000) 2 else 1;
}
