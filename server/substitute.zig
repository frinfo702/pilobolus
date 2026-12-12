//! `:[range]s/pattern/replacement/[flags]`: parsing the command line. The substitution
//! itself is `Document.substituteFor`.
//!
//! Ranges: `%` (every line), `.` (the cursor's line), `$` (the last line), a 1-based line
//! number, `'<` and `'>` (the last visual selection's first and last line), and `a,b` of
//! any two of those. No range means the cursor's line. Any character that is not a letter,
//! a digit, a backslash or blank delimits the parts (`s#a/b#c#`).
//!
//! The replacement takes `&` and `\0` for the whole match, `\&` for a literal `&`, `\n`,
//! `\t`, `\\` and an escaped delimiter. Capture groups (`\1`…) are refused: the regex
//! engine does not report them yet. Flags: `g` (every match on a line, not just the first),
//! `i` / `I` (ignore / respect case instead of smart case).

const std = @import("std");
const Allocator = std.mem.Allocator;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const search = @import("../core/search.zig");

pub const Address = union(enum) {
    current,
    last,
    /// 0-based.
    line: u32,
    visual_start,
    visual_end,
};

pub const Range = union(enum) {
    /// No range given: the cursor's line.
    none,
    all,
    span: struct { from: Address, to: Address },
};

pub const Substitute = struct {
    range: Range,
    pattern: []const u8,
    replacement: []const search.Piece,
    global: bool,
    /// null: smart case.
    case_insensitive: ?bool,
};

pub const Parsed = union(enum) {
    /// Not a substitution: some other command.
    not_substitute,
    ok: Substitute,
    /// A substitution that cannot run, and why.
    invalid: []const u8,
};

/// Parses `line` (trimmed) into `arena`.
pub fn parse(arena: Allocator, line: []const u8) Parsed {
    var i: usize = 0;
    const range = parseRange(line, &i) orelse return .not_substitute;
    const rest = line[i..];
    const name_len: usize = if (std.mem.startsWith(u8, rest, "substitute"))
        "substitute".len
    else if (std.mem.startsWith(u8, rest, "s"))
        1
    else
        return .not_substitute;
    if (rest.len == name_len) return .{ .invalid = "usage: :[range]s/pattern/replacement/[flags]" };
    const delim = rest[name_len];
    if (std.ascii.isAlphanumeric(delim) or delim == '\\' or delim == ' ' or delim == '\t' or delim == '"')
        return .not_substitute;
    var pos = name_len + 1;
    const pattern = takePart(arena, rest, &pos, delim);
    if (pattern.len == 0) return .{ .invalid = "empty pattern" };
    const raw_replacement = takePart(arena, rest, &pos, delim);
    var sub: Substitute = .{
        .range = range,
        .pattern = pattern,
        .replacement = &.{},
        .global = false,
        .case_insensitive = null,
    };
    for (rest[pos..]) |f| switch (f) {
        'g' => sub.global = true,
        'i' => sub.case_insensitive = true,
        'I' => sub.case_insensitive = false,
        ' ', '\t' => {},
        else => return .{ .invalid = std.fmt.allocPrint(arena, "unknown flag '{c}'", .{f}) catch oom() },
    };
    sub.replacement = parseReplacement(arena, raw_replacement) catch |e| return .{ .invalid = switch (e) {
        error.CaptureGroup => "capture groups (\\1 ...) are not supported yet; use & for the whole match",
    } };
    return .{ .ok = sub };
}

fn parseRange(line: []const u8, i: *usize) ?Range {
    if (line.len > 0 and line[0] == '%') {
        i.* = 1;
        return .all;
    }
    const from = parseAddress(line, i) orelse return .none;
    if (i.* < line.len and line[i.*] == ',') {
        i.* += 1;
        const to = parseAddress(line, i) orelse return null;
        return .{ .span = .{ .from = from, .to = to } };
    }
    return .{ .span = .{ .from = from, .to = from } };
}

fn parseAddress(line: []const u8, i: *usize) ?Address {
    const rest = line[i.*..];
    if (rest.len == 0) return null;
    switch (rest[0]) {
        '.' => {
            i.* += 1;
            return .current;
        },
        '$' => {
            i.* += 1;
            return .last;
        },
        '\'' => {
            if (rest.len < 2) return null;
            const a: Address = switch (rest[1]) {
                '<' => .visual_start,
                '>' => .visual_end,
                else => return null,
            };
            i.* += 2;
            return a;
        },
        '0'...'9' => {
            var n: u32 = 0;
            var k: usize = 0;
            while (k < rest.len and std.ascii.isDigit(rest[k])) : (k += 1) n = n *| 10 +| (rest[k] - '0');
            i.* += k;
            return .{ .line = n -| 1 };
        },
        else => return null,
    }
}

/// The text up to the next unescaped `delim` (or the end), moving `pos` past the delimiter.
/// An escaped delimiter loses its backslash; every other escape is kept, for the regex or
/// for `parseReplacement`.
fn takePart(arena: Allocator, s: []const u8, pos: *usize, delim: u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i = pos.*;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '\\' and i + 1 < s.len) {
            if (s[i + 1] == delim) {
                out.append(arena, delim) catch oom();
            } else {
                out.appendSlice(arena, s[i .. i + 2]) catch oom();
            }
            i += 1;
            continue;
        }
        if (c == delim) {
            pos.* = i + 1;
            return out.items;
        }
        out.append(arena, c) catch oom();
    }
    pos.* = s.len;
    return out.items;
}

fn parseReplacement(arena: Allocator, raw: []const u8) error{CaptureGroup}![]const search.Piece {
    var pieces: std.ArrayList(search.Piece) = .empty;
    var lit: std.ArrayList(u8) = .empty;
    const flush = struct {
        fn f(a: Allocator, ps: *std.ArrayList(search.Piece), l: *std.ArrayList(u8)) void {
            if (l.items.len == 0) return;
            ps.append(a, .{ .text = l.toOwnedSlice(a) catch oom() }) catch oom();
        }
    }.f;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        const c = raw[i];
        if (c == '&') {
            flush(arena, &pieces, &lit);
            pieces.append(arena, .whole) catch oom();
            continue;
        }
        if (c != '\\' or i + 1 == raw.len) {
            lit.append(arena, c) catch oom();
            continue;
        }
        i += 1;
        switch (raw[i]) {
            '0' => {
                flush(arena, &pieces, &lit);
                pieces.append(arena, .whole) catch oom();
            },
            '1'...'9' => return error.CaptureGroup,
            'n' => lit.append(arena, '\n') catch oom(),
            't' => lit.append(arena, '\t') catch oom(),
            else => |e| lit.append(arena, e) catch oom(),
        }
    }
    flush(arena, &pieces, &lit);
    return pieces.items;
}

const t = std.testing;

test "parses substitutions and leaves other commands alone" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try t.expect(parse(a, "w") == .not_substitute);
    try t.expect(parse(a, "set x") == .not_substitute);
    try t.expect(parse(a, "split") == .not_substitute);

    const p = parse(a, "%s/foo\\/bar/[&]\\n/gI").ok;
    try t.expect(p.range == .all);
    try t.expectEqualStrings("foo/bar", p.pattern);
    try t.expect(p.global);
    try t.expectEqual(@as(?bool, false), p.case_insensitive);
    try t.expectEqual(@as(usize, 3), p.replacement.len);
    try t.expectEqualStrings("[", p.replacement[0].text);
    try t.expect(p.replacement[1] == .whole);
    try t.expectEqualStrings("]\n", p.replacement[2].text);

    const v = parse(a, "'<,'>s#a#b").ok;
    try t.expect(v.range.span.from == .visual_start);
    try t.expect(v.range.span.to == .visual_end);
    try t.expect(!v.global);

    const n = parse(a, "3,$substitute/x/y/").ok;
    try t.expectEqual(@as(u32, 2), n.range.span.from.line);
    try t.expect(n.range.span.to == .last);

    const none = parse(a, "s/a\\d/\\&/").ok;
    try t.expect(none.range == .none);
    try t.expectEqualStrings("a\\d", none.pattern);
    try t.expectEqualStrings("&", none.replacement[0].text);

    try t.expect(parse(a, "s/a/\\1/") == .invalid);
    try t.expect(parse(a, "s//x/") == .invalid);
    try t.expect(parse(a, "s/a/b/z") == .invalid);
}
