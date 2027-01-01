//! Regex search over a document: `/` and `?` with `n`/`N`, selecting and splitting on
//! matches (Helix `s` / `S`), and `:s`. Patterns use the `regex/` engine with smart case
//! (case-insensitive unless the pattern has an upper-case letter) and `^`/`$` matching at
//! line boundaries.

const std = @import("std");
const Allocator = std.mem.Allocator;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const regex = @import("../regex/regex.zig");
const Rope = @import("../rope/rope.zig").Rope;
const command = @import("command.zig");

const ByteRange = command.ByteRange;
const Direction = command.Direction;
pub const Regex = regex.Regex;
pub const Scratch = regex.Scratch;
pub const Error = regex.Error;

/// Compiles `pattern` as every editor search does.
pub fn compile(gpa: Allocator, pattern: []const u8) Error!Regex {
    return compileWith(gpa, pattern, null);
}

/// `compile`, with `case_insensitive` overriding smart case when set.
pub fn compileWith(gpa: Allocator, pattern: []const u8, case_insensitive: ?bool) Error!Regex {
    return Regex.compile(gpa, pattern, .{
        .case_insensitive = case_insensitive orelse regex.wantsCaseInsensitive(pattern),
        .multi_line = true,
    });
}

/// A part of a `:s` replacement.
pub const Piece = union(enum) {
    text: []const u8,
    /// The whole match (`&`, `\0`).
    whole,
};

/// `pieces` with the match `m` of `text` filled in, appended to `out`.
pub fn expand(gpa: Allocator, pieces: []const Piece, text: []const u8, m: ByteRange, out: *std.ArrayList(u8)) void {
    for (pieces) |p| switch (p) {
        .text => |s| out.appendSlice(gpa, s) catch oom(),
        .whole => out.appendSlice(gpa, text[m.start..m.end]) catch oom(),
    };
}

/// One pattern over one text, for searching from several cursors: compiled and copied once.
pub const Searcher = struct {
    gpa: Allocator,
    re: Regex,
    scratch: Scratch,
    text: []u8,

    /// Null when the text is empty or the pattern is empty or does not compile.
    pub fn init(gpa: Allocator, rope: *const Rope, pattern: []const u8) ?Searcher {
        if (pattern.len == 0 or rope.isEmpty()) return null;
        const re = compile(gpa, pattern) catch return null;
        return .{ .gpa = gpa, .re = re, .scratch = .init(gpa), .text = rope.toOwnedSlice(gpa) };
    }

    pub fn deinit(s: *Searcher) void {
        s.re.deinit();
        s.scratch.deinit();
        s.gpa.free(s.text);
    }

    /// The `count`th match from `cursor` in `dir`, wrapping around the ends. A forward
    /// search starts past the cursor's character, so repeating it moves on.
    pub fn next(s: *Searcher, cursor: usize, dir: Direction, count_: usize) ?ByteRange {
        const text = s.text;
        var pos = @min(cursor, text.len);
        var found: ?ByteRange = null;
        for (0..@max(count_, 1)) |_| {
            const m = switch (dir) {
                .forward => blk: {
                    const start = if (pos < text.len) pos + charLen(text, pos) else text.len;
                    break :blk firstFrom(&s.re, &s.scratch, text, start) orelse firstFrom(&s.re, &s.scratch, text, 0);
                },
                .backward => lastBefore(&s.re, &s.scratch, text, pos) orelse lastBefore(&s.re, &s.scratch, text, text.len + 1),
            } orelse return null;
            found = m;
            pos = m.start;
        }
        return found;
    }
};

/// The match an Emacs search from `point`, which is between characters, stops at: starting
/// at or after it going forward, before it going backward, else around the end of the text.
pub fn fromPoint(gpa: Allocator, rope: *const Rope, point: usize, pattern: []const u8, dir: Direction) ?ByteRange {
    var s = Searcher.init(gpa, rope, pattern) orelse return null;
    defer s.deinit();
    if (dir == .backward) return s.next(point, .backward, 1);
    return firstFrom(&s.re, &s.scratch, s.text, point) orelse firstFrom(&s.re, &s.scratch, s.text, 0);
}

/// `Searcher.next` for one cursor. Null when nothing matches or the pattern does not compile.
pub fn next(gpa: Allocator, rope: *const Rope, cursor: usize, pattern: []const u8, dir: Direction, count_: usize) ?ByteRange {
    var s = Searcher.init(gpa, rope, pattern) orelse return null;
    defer s.deinit();
    return s.next(cursor, dir, count_);
}

/// The first match starting at or after `start`.
fn firstFrom(re: *const Regex, scratch: *regex.Scratch, text: []const u8, start: usize) ?ByteRange {
    if (start > text.len) return null;
    const m = re.find(scratch, text, start) orelse return null;
    return .{ .start = m.start, .end = m.end };
}

/// The last match starting before `limit`.
fn lastBefore(re: *const Regex, scratch: *regex.Scratch, text: []const u8, limit: usize) ?ByteRange {
    var it = re.findIter(scratch, text);
    var last: ?ByteRange = null;
    while (it.next()) |m| {
        if (m.start >= limit) break;
        last = .{ .start = m.start, .end = m.end };
    }
    return last;
}

/// Every non-overlapping match inside `from..to` of `text`, appended to `out` (from `gpa`).
/// The text before the range still counts for `^` and `\b`; the range ends the text, so a
/// match never runs past it (`\w+` in a selection ending mid-word stops at its end, as
/// Helix does). Empty matches are kept only when `keep_empty` is set.
pub fn matchesIn(gpa: Allocator, re: *const Regex, scratch: *regex.Scratch, text: []const u8, from: usize, to: usize, keep_empty: bool, out: *std.ArrayList(ByteRange)) void {
    var it = re.findIter(scratch, text[0..@min(to, text.len)]);
    it.start = from;
    while (it.next()) |m| {
        if (m.isEmpty() and !keep_empty) continue;
        out.append(gpa, .{ .start = m.start, .end = m.end }) catch oom();
    }
}

fn charLen(text: []const u8, at: usize) usize {
    const n = std.unicode.utf8ByteSequenceLength(text[at]) catch return 1;
    return @min(n, text.len - at);
}

const t = std.testing;

fn expectNext(text: []const u8, cursor: usize, pattern: []const u8, dir: Direction, count: usize, want: ?[2]usize) !void {
    var rope: Rope = .fromSlice(t.allocator, text);
    defer rope.deinit(t.allocator);
    const got = next(t.allocator, &rope, cursor, pattern, dir, count);
    if (want) |w| {
        try t.expect(got != null);
        try t.expectEqual(w[0], got.?.start);
        try t.expectEqual(w[1], got.?.end);
    } else try t.expectEqual(@as(?ByteRange, null), got);
}

test "regex search moves on, wraps, and uses smart case" {
    // forward from the start skips a match under the cursor
    try expectNext("ab ab ab", 0, "ab", .forward, 1, .{ 3, 5 });
    try expectNext("ab ab ab", 0, "ab", .forward, 2, .{ 6, 8 });
    try expectNext("ab ab ab", 6, "ab", .forward, 1, .{ 0, 2 });
    try expectNext("ab ab ab", 6, "ab", .backward, 1, .{ 3, 5 });
    try expectNext("ab ab ab", 0, "ab", .backward, 1, .{ 6, 8 });
    try expectNext("Foo foo", 0, "foo", .forward, 1, .{ 4, 7 });
    try expectNext("Foo foo", 4, "foo", .forward, 1, .{ 0, 3 });
    try expectNext("Foo foo", 4, "Foo", .forward, 1, .{ 0, 3 });
    try expectNext("Foo foo", 0, "Foo", .forward, 1, .{ 0, 3 });
    try expectNext("a1\nb22\n", 0, "^b\\d+$", .forward, 1, .{ 3, 6 });
    try expectNext("abc", 0, "x", .forward, 1, null);
    try expectNext("abc", 0, "(", .forward, 1, null);
}

test "matches inside a range see the text around it" {
    const text = "foo foobar foo";
    var re = try compile(t.allocator, "\\bfoo\\b");
    defer re.deinit();
    var scratch: regex.Scratch = .init(t.allocator);
    defer scratch.deinit();
    var out: std.ArrayList(ByteRange) = .empty;
    defer out.deinit(t.allocator);
    matchesIn(t.allocator, &re, &scratch, text, 1, text.len, false, &out);
    try t.expectEqual(@as(usize, 1), out.items.len);
    try t.expectEqual(@as(usize, 11), out.items[0].start);
}

test "a match inside a range stops at its end" {
    // `\w+` over "foob" of "foobar", and `\s+$` on the first of two lines.
    var word = try compile(t.allocator, "\\w+");
    defer word.deinit();
    var trailing = try compile(t.allocator, "\\s+$");
    defer trailing.deinit();
    var scratch: regex.Scratch = .init(t.allocator);
    defer scratch.deinit();
    var out: std.ArrayList(ByteRange) = .empty;
    defer out.deinit(t.allocator);
    matchesIn(t.allocator, &word, &scratch, "foobar", 0, 4, false, &out);
    try t.expectEqualSlices(ByteRange, &.{.{ .start = 0, .end = 4 }}, out.items);
    out.clearRetainingCapacity();
    matchesIn(t.allocator, &trailing, &scratch, "a  \n\nb", 0, 3, false, &out);
    try t.expectEqualSlices(ByteRange, &.{.{ .start = 1, .end = 3 }}, out.items);
}
