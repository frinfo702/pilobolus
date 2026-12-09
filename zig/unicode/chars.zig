//! Character properties and case mappings, answering as Rust's `char` methods do
//! (`is_alphanumeric`, `is_whitespace`, `is_lowercase`, `to_lowercase`, `to_uppercase`), from
//! tables of the same Unicode version as Rust's `char::UNICODE_VERSION`
//! (`zig/tools/gen_char_tables.py`). `testdata/unicode/chars.jsonl`, written by Rust,
//! checks every code point.

const std = @import("std");
const tables = @import("char_tables.zig");

pub const unicode_version = tables.unicode_version;
pub const Props = tables.Props;

pub fn props(cp: u21) Props {
    const ranges = &tables.ranges;
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (cp < ranges[mid].first) {
            hi = mid;
        } else if (cp > ranges[mid].last) {
            lo = mid + 1;
        } else {
            return ranges[mid].props;
        }
    }
    return .{};
}

/// Alphabetic, or a number (`char::is_alphanumeric`).
pub fn isAlphanumeric(cp: u21) bool {
    if (cp < 0x80) return std.ascii.isAlphanumeric(@intCast(cp));
    return props(cp).alphanumeric;
}

/// White_Space (`char::is_whitespace`).
pub fn isWhitespace(cp: u21) bool {
    return switch (cp) {
        ' ', '\t'...'\r' => true,
        0...0x8, 0xE...0x1F, 0x21...0x7F => false,
        else => props(cp).whitespace,
    };
}

/// Lowercase (`char::is_lowercase`).
pub fn isLowercase(cp: u21) bool {
    if (cp < 0x80) return std.ascii.isLower(@intCast(cp));
    return props(cp).lowercase;
}

/// What a code point maps to under a case mapping: one to three code points.
pub const Mapped = struct {
    buf: [3]u21,
    len: u2,

    pub fn slice(m: *const Mapped) []const u21 {
        return m.buf[0..m.len];
    }

    /// Appends the mapping, UTF-8 encoded, to `out`.
    pub fn encode(m: *const Mapped, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) std.mem.Allocator.Error!void {
        for (m.slice()) |cp| {
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
            try out.appendSlice(gpa, buf[0..n]);
        }
    }
};

fn lookup(table: []const tables.Mapping, cp: u21) Mapped {
    var lo: usize = 0;
    var hi: usize = table.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (cp < table[mid].cp) {
            hi = mid;
        } else if (cp > table[mid].cp) {
            lo = mid + 1;
        } else {
            const to = table[mid].to;
            return .{ .buf = to, .len = if (to[1] == 0) 1 else if (to[2] == 0) 2 else 3 };
        }
    }
    return .{ .buf = .{ cp, 0, 0 }, .len = 1 };
}

/// The full lowercase mapping (`char::to_lowercase`).
pub fn toLowercase(cp: u21) Mapped {
    if (cp < 0x80) return .{ .buf = .{ std.ascii.toLower(@intCast(cp)), 0, 0 }, .len = 1 };
    return lookup(&tables.lower, cp);
}

/// The full uppercase mapping (`char::to_uppercase`).
pub fn toUppercase(cp: u21) Mapped {
    if (cp < 0x80) return .{ .buf = .{ std.ascii.toUpper(@intCast(cp)), 0, 0 }, .len = 1 };
    return lookup(&tables.upper, cp);
}

/// Rust's `str::trim`: `s` without leading and trailing White_Space. `s` is UTF-8; a byte
/// that does not decode ends the white space.
pub fn trimWhitespace(s: []const u8) []const u8 {
    var start: usize = 0;
    while (start < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[start]) catch break;
        if (start + len > s.len) break;
        const c = std.unicode.utf8Decode(s[start..][0..len]) catch break;
        if (!isWhitespace(c)) break;
        start += len;
    }
    var end = s.len;
    while (end > start) {
        var i = end - 1;
        while (i > start and s[i] & 0xC0 == 0x80) i -= 1;
        const c = std.unicode.utf8Decode(s[i..end]) catch break;
        if (!isWhitespace(c)) break;
        end = i;
    }
    return s[start..end];
}

const testing = std.testing;

test trimWhitespace {
    try testing.expectEqualStrings("a b", trimWhitespace("\u{3000} a b\u{A0}\t\u{85}"));
    try testing.expectEqualStrings("", trimWhitespace(" \u{2028}\n"));
    try testing.expectEqualStrings("x\u{200B}", trimWhitespace("x\u{200B}"));
    try testing.expectEqualStrings("\xff", trimWhitespace(" \xff "));
}

test "examples" {
    try testing.expect(isAlphanumeric('a') and isAlphanumeric('7') and isAlphanumeric('é'));
    try testing.expect(isAlphanumeric('日') and isAlphanumeric('½') and !isAlphanumeric('_'));
    try testing.expect(isWhitespace('\u{3000}') and isWhitespace('\u{85}') and !isWhitespace('\u{200B}'));
    try testing.expect(isLowercase('ß') and !isLowercase('A'));
    try testing.expectEqualSlices(u21, &.{ 'S', 'S' }, toUppercase('ß').slice());
    try testing.expectEqualSlices(u21, &.{ 'i', 0x307 }, toLowercase(0x130).slice());
    try testing.expectEqualSlices(u21, &.{0x3C3}, toLowercase(0x3A3).slice()); // no final sigma
    try testing.expectEqualSlices(u21, &.{'日'}, toUppercase('日').slice());
}

test "every code point matches Rust's char methods" {
    const data = @import("../testdata.zig");
    const gpa = testing.allocator;
    var lines = data.lines(data.unicode_chars);
    var next_cp: u21 = 0;
    var mappings: usize = 0;
    while (lines.next()) |line| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const v = (try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), line, .{})).object;
        if (v.get("first")) |first| {
            // Ranges of code points with the same properties, in order, covering all of them.
            const lo: u21 = @intCast(first.integer);
            const hi: u21 = @intCast(v.get("last").?.integer);
            try testing.expectEqual(next_cp, lo);
            const want: Props = .{
                .alphanumeric = v.get("alphanumeric").?.bool,
                .whitespace = v.get("whitespace").?.bool,
                .lowercase = v.get("lowercase").?.bool,
            };
            var cp = lo;
            while (true) : (cp += 1) {
                errdefer std.debug.print("U+{X}\n", .{cp});
                try testing.expectEqual(want.alphanumeric, isAlphanumeric(cp));
                try testing.expectEqual(want.whitespace, isWhitespace(cp));
                try testing.expectEqual(want.lowercase, isLowercase(cp));
                if (cp == hi) break;
            }
            next_cp = hi + 1;
        } else {
            // Every code point whose mappings are not itself.
            const cp: u21 = @intCast(v.get("cp").?.integer);
            errdefer std.debug.print("U+{X}\n", .{cp});
            try expectMapped(v.get("lower").?, toLowercase(cp));
            try expectMapped(v.get("upper").?, toUppercase(cp));
            mappings += 1;
        }
    }
    try testing.expectEqual(0x110000, next_cp);
    // Each mapping in the tables is listed there.
    try testing.expectEqual(mappings, countMapped());
}

fn expectMapped(want: std.json.Value, got: Mapped) !void {
    try testing.expectEqual(want.array.items.len, got.len);
    for (want.array.items, got.slice()) |w, g| try testing.expectEqual(@as(u21, @intCast(w.integer)), g);
}

/// Code points (not surrogates) whose lower- or uppercase mapping is not themselves.
fn countMapped() usize {
    var n: usize = 0;
    var cp: u21 = 0;
    while (cp <= 0x10FFFF) : (cp += 1) {
        if (cp >= 0xD800 and cp <= 0xDFFF) continue;
        const l = toLowercase(cp);
        const u = toUppercase(cp);
        if (l.len != 1 or l.buf[0] != cp or u.len != 1 or u.buf[0] != cp) n += 1;
    }
    return n;
}
