//! Gitignore rules as the `ignore` crate (0.4.35) reads them, with globs as `globset`
//! (0.4.22) compiles them. Both are ported from their sources, quirks included:
//!
//! - A glob is matched as the byte regex `globset` would build (`(?-u)`): `?` and a class
//!   match one byte, `.` (in `**` forms) any byte but `\n`, and a non-ASCII character in a
//!   class stands for its bytes.
//! - Paths are stripped of the root as bytes, not by components.
//!
//! Where this port differs: a class range whose byte form is not a valid regex range (only
//! possible with non-ASCII ends) drops that line, where `globset` would fail the whole file.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const lang = @import("lang.zig");

pub const Match = enum {
    none,
    ignore,
    whitelist,

    fn invert(m: Match) Match {
        return switch (m) {
            .none => .none,
            .ignore => .whitelist,
            .whitelist => .ignore,
        };
    }
};

const Token = union(enum) {
    /// One byte of a literal character.
    literal: u8,
    /// `?`: `[^/]`.
    any,
    /// `*`: `[^/]*`.
    zero_or_more,
    /// `**/` at the start: `(?:/?|.*/)`.
    recursive_prefix,
    /// `/**` at the end: `/.*`.
    recursive_suffix,
    /// `/**/`: `(?:/|/.*/)`.
    recursive_zero_or_more,
    /// A bracket expression: one byte in the set.
    class: *const std.StaticBitSet(256),
    /// `{a,b}`: the alternatives that compile to something.
    alternates: []const []const Token,
    /// The whole glob is `**`: `.*`.
    everything,
};

pub const GlobError = error{
    UnclosedClass,
    InvalidRange,
    UnopenedAlternates,
    UnclosedAlternates,
    DanglingEscape,
    TooManyNestedAlternates,
};

const Range = struct { u21, u21 };

/// `globset`'s parser, with its options for gitignore globs: `literal_separator`,
/// `backslash_escape`, and `allow_unclosed_class` as given.
const Parser = struct {
    arena: Allocator,
    chars: std.unicode.Utf8Iterator,
    allow_unclosed_class: bool,
    prev: ?u21 = null,
    cur: ?u21 = null,
    found_unclosed_class: bool = false,
    alternates_stack: std.ArrayList(usize) = .empty,
    /// Token lists of the alternation branches open, the whole glob's at the bottom.
    branches: std.ArrayList(std.ArrayList(Token)) = .empty,
    /// Class ranges, as written (the separator is filtered when compiling).
    class_ranges: std.ArrayList(Range) = .empty,

    fn bump(p: *Parser) ?u21 {
        p.prev = p.cur;
        p.cur = p.chars.nextCodepoint();
        return p.cur;
    }

    fn peek(p: *Parser) ?u21 {
        var copy = p.chars;
        return copy.nextCodepoint();
    }

    fn parse(p: *Parser) GlobError!void {
        p.branches.append(p.arena, .empty) catch oom();
        while (p.bump()) |c| switch (c) {
            '?' => try p.push(.any),
            '*' => try p.parseStar(),
            '[' => if (!p.found_unclosed_class) try p.parseClass() else try p.pushChar(c),
            '{' => try p.pushAlternate(),
            '}' => try p.popAlternate(),
            ',' => if (p.alternates_stack.items.len == 0)
                try p.pushChar(',')
            else
                p.branches.append(p.arena, .empty) catch oom(),
            '\\' => try p.pushChar(p.bump() orelse return error.DanglingEscape),
            else => try p.pushChar(c),
        };
    }

    fn push(p: *Parser, tok: Token) GlobError!void {
        if (p.branches.items.len == 0) return error.UnopenedAlternates;
        p.branches.items[p.branches.items.len - 1].append(p.arena, tok) catch oom();
    }

    fn pushChar(p: *Parser, c: u21) GlobError!void {
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(c, &buf) catch unreachable;
        for (buf[0..n]) |b| try p.push(.{ .literal = b });
    }

    fn pop(p: *Parser) GlobError!Token {
        if (p.branches.items.len == 0) return error.UnopenedAlternates;
        return p.branches.items[p.branches.items.len - 1].pop().?;
    }

    fn haveTokens(p: *Parser) GlobError!bool {
        if (p.branches.items.len == 0) return error.UnopenedAlternates;
        return p.branches.items[p.branches.items.len - 1].items.len > 0;
    }

    fn pushAlternate(p: *Parser) GlobError!void {
        if (p.alternates_stack.items.len >= 100) return error.TooManyNestedAlternates;
        p.alternates_stack.append(p.arena, p.branches.items.len) catch oom();
        p.branches.append(p.arena, .empty) catch oom();
    }

    fn popAlternate(p: *Parser) GlobError!void {
        const start = p.alternates_stack.pop() orelse return error.UnopenedAlternates;
        const alts = p.arena.alloc([]const Token, p.branches.items.len - start) catch oom();
        for (p.branches.items[start..], alts) |b, *a| a.* = b.items;
        p.branches.shrinkRetainingCapacity(start);
        try p.push(.{ .alternates = alts });
    }

    fn parseStar(p: *Parser) GlobError!void {
        const prev = p.prev;
        if (!is(p.peek(), '*')) return p.push(.zero_or_more);
        _ = p.bump();
        if (!try p.haveTokens()) {
            const next = p.peek();
            if (next != null and next.? != '/') {
                try p.push(.zero_or_more);
                try p.push(.zero_or_more);
            } else {
                try p.push(.recursive_prefix);
                _ = p.bump();
            }
            return;
        }
        if (!is(prev, '/')) {
            if (p.branches.items.len <= 1 or (!is(prev, ',') and !is(prev, '{'))) {
                try p.push(.zero_or_more);
                try p.push(.zero_or_more);
                return;
            }
        }
        const next = p.peek();
        const is_suffix = if (next == null) blk: {
            _ = p.bump();
            break :blk true;
        } else if ((next.? == ',' or next.? == '}') and p.branches.items.len >= 2)
            true
        else if (next.? == '/') blk: {
            _ = p.bump();
            break :blk false;
        } else {
            try p.push(.zero_or_more);
            try p.push(.zero_or_more);
            return;
        };
        switch (try p.pop()) {
            .recursive_prefix => try p.push(.recursive_prefix),
            .recursive_suffix => try p.push(.recursive_suffix),
            else => try p.push(if (is_suffix) .recursive_suffix else .recursive_zero_or_more),
        }
    }

    fn parseClass(p: *Parser) GlobError!void {
        const saved = .{ p.chars, p.prev, p.cur };
        p.class_ranges.clearRetainingCapacity();
        const ranges = &p.class_ranges;
        const negated = if (p.peek()) |c| c == '!' or c == '^' else false;
        if (negated) _ = p.bump();
        var first = true;
        var in_range = false;
        while (true) {
            const c = p.bump() orelse {
                if (!p.allow_unclosed_class) return error.UnclosedClass;
                p.chars, p.prev, p.cur = saved;
                p.found_unclosed_class = true;
                return p.pushChar('[');
            };
            switch (c) {
                ']' => if (first) ranges.append(p.arena, .{ ']', ']' }) catch oom() else break,
                '-' => if (first) {
                    ranges.append(p.arena, .{ '-', '-' }) catch oom();
                } else if (in_range) {
                    try addToLastRange(ranges, '-');
                    in_range = false;
                } else {
                    in_range = true;
                },
                else => if (c == '[' and !in_range and is(p.peek(), ':')) {
                    if (p.posixClass()) |posix| {
                        ranges.appendSlice(p.arena, posix) catch oom();
                    } else ranges.append(p.arena, .{ '[', '[' }) catch oom();
                    in_range = false;
                } else {
                    if (in_range) try addToLastRange(ranges, c) else ranges.append(p.arena, .{ c, c }) catch oom();
                    in_range = false;
                },
            }
            first = false;
        }
        if (in_range) ranges.append(p.arena, .{ '-', '-' }) catch oom();
        const set = p.arena.create(std.StaticBitSet(256)) catch oom();
        set.* = try classBytes(negated, ranges.items);
        try p.push(.{ .class = set });
    }

    fn addToLastRange(ranges: *std.ArrayList(Range), c: u21) GlobError!void {
        const r = &ranges.items[ranges.items.len - 1];
        r[1] = c;
        if (r[1] < r[0]) return error.InvalidRange;
    }

    /// `[:name:]` after a `[` inside a class, its `:` peeked. Null (state restored) when it
    /// is not one.
    fn posixClass(p: *Parser) ?[]const Range {
        const saved = .{ p.chars, p.prev, p.cur };
        _ = p.bump();
        var name: [8]u8 = undefined;
        var len: usize = 0;
        while (true) {
            const c = p.bump();
            if (is(c, ':') and is(p.peek(), ']')) {
                _ = p.bump();
                if (posixRanges(name[0..len])) |r| return r;
                break;
            }
            if (c != null and c.? >= 'a' and c.? <= 'z' and len < 8) {
                name[len] = @intCast(c.?);
                len += 1;
                continue;
            }
            break;
        }
        p.chars, p.prev, p.cur = saved;
        return null;
    }
};

fn is(c: ?u21, want: u21) bool {
    return c != null and c.? == want;
}

fn posixRanges(name: []const u8) ?[]const Range {
    const table = [_]struct { []const u8, []const Range }{
        .{ "alnum", &.{ .{ '0', '9' }, .{ 'A', 'Z' }, .{ 'a', 'z' } } },
        .{ "alpha", &.{ .{ 'A', 'Z' }, .{ 'a', 'z' } } },
        .{ "blank", &.{ .{ '\t', '\t' }, .{ ' ', ' ' } } },
        .{ "cntrl", &.{ .{ 0, 0x1f }, .{ 0x7f, 0x7f } } },
        .{ "digit", &.{.{ '0', '9' }} },
        .{ "graph", &.{.{ '!', '~' }} },
        .{ "lower", &.{.{ 'a', 'z' }} },
        .{ "print", &.{.{ ' ', '~' }} },
        .{ "punct", &.{ .{ '!', '/' }, .{ ':', '@' }, .{ '[', '`' }, .{ '{', '~' } } },
        .{ "space", &.{ .{ '\t', '\r' }, .{ ' ', ' ' } } },
        .{ "upper", &.{.{ 'A', 'Z' }} },
        .{ "xdigit", &.{ .{ '0', '9' }, .{ 'A', 'F' }, .{ 'a', 'f' } } },
    };
    for (table) |e| if (std.mem.eql(u8, e[0], name)) return e[1];
    return null;
}

/// The bytes a class matches, as the byte regex `globset` writes for it: the separator is
/// taken out, and each character stands for its UTF-8 bytes (a range joins the last byte
/// of its start to the first byte of its end).
fn classBytes(negated: bool, ranges: []const Range) GlobError!std.StaticBitSet(256) {
    var set: std.StaticBitSet(256) = .empty;
    var add: [2]Range = undefined;
    for (ranges) |r| {
        var n: usize = 0;
        if (negated) {
            add[0] = r;
            n = 1;
        } else if (r[0] > '/' or r[1] < '/') {
            add[0] = r;
            n = 1;
        } else if (r[0] == '/' and r[1] == '/') {} else if (r[0] == '/') {
            add[0] = .{ '0', r[1] };
            n = 1;
        } else if (r[1] == '/') {
            add[0] = .{ r[0], '.' };
            n = 1;
        } else {
            add[0] = .{ r[0], '.' };
            add[1] = .{ '0', r[1] };
            n = 2;
        }
        for (add[0..n]) |a| {
            var lo_buf: [4]u8 = undefined;
            var hi_buf: [4]u8 = undefined;
            const lo = lo_buf[0 .. std.unicode.utf8Encode(a[0], &lo_buf) catch unreachable];
            const hi = hi_buf[0 .. std.unicode.utf8Encode(a[1], &hi_buf) catch unreachable];
            if (a[0] == a[1]) {
                for (lo) |b| set.set(b);
                continue;
            }
            for (lo[0 .. lo.len - 1]) |b| set.set(b);
            const from = lo[lo.len - 1];
            const to = hi[0];
            if (from > to) return error.InvalidRange;
            set.setRangeValue(.{ .start = from, .end = @as(usize, to) + 1 }, true);
            for (hi[1..]) |b| set.set(b);
        }
    }
    if (negated) {
        set.toggleAll();
        set.unset('/');
    }
    return set;
}

/// Whether `tokens` compile to a non-empty regex (empty alternatives are dropped).
fn producesText(tokens: []const Token) bool {
    for (tokens) |tok| switch (tok) {
        .alternates => |alts| for (alts) |a| {
            if (producesText(a)) return true;
        },
        else => return true,
    };
    return false;
}

/// Drops the alternatives that compile to nothing, as `globset` does.
fn pruneAlternates(arena: Allocator, tokens: []Token) void {
    for (tokens) |*tok| switch (tok.*) {
        .alternates => |alts| {
            var kept: std.ArrayList([]const Token) = .empty;
            for (alts) |a| {
                pruneAlternates(arena, @constCast(a));
                if (producesText(a)) kept.append(arena, a) catch oom();
            }
            tok.* = .{ .alternates = kept.items };
        },
        else => {},
    };
}

/// A compiled glob.
pub const Glob = struct {
    tokens: []const Token,

    /// Parses `pattern` with gitignore's options, allocating in `arena`.
    pub fn compile(arena: Allocator, pattern: []const u8, allow_unclosed_class: bool) GlobError!Glob {
        var p: Parser = .{
            .arena = arena,
            .chars = .{ .bytes = pattern, .i = 0 },
            .allow_unclosed_class = allow_unclosed_class,
        };
        try p.parse();
        if (p.branches.items.len > 1) return error.UnclosedAlternates;
        const tokens = p.branches.items[0].items;
        if (tokens.len == 1 and tokens[0] == .recursive_prefix) return .{ .tokens = &.{.everything} };
        pruneAlternates(arena, tokens);
        return .{ .tokens = tokens };
    }

    pub fn isMatch(g: Glob, path: []const u8) bool {
        // shortcut: the matcher backtracks, so a pathological pattern with many `**`
        // segments can take exponential time. Treat a match that needs more than this many
        // steps as no match until the matcher is replaced by a linear one.
        var budget: usize = max_match_steps;
        return matchSeq(g.tokens, null, path, 0, &budget);
    }
};

/// Most backtracking steps one path may take against one glob.
const max_match_steps: usize = 1_000_000;

const Cont = struct { seq: []const Token, next: ?*const Cont };

/// Whether `seq` then the continuations match `s[pos..]` to its end (backtracking).
fn matchSeq(seq: []const Token, cont: ?*const Cont, s: []const u8, pos: usize, budget: *usize) bool {
    if (budget.* == 0) return false;
    budget.* -= 1;
    if (seq.len == 0) {
        if (cont) |c| return matchSeq(c.seq, c.next, s, pos, budget);
        return pos == s.len;
    }
    const rest = seq[1..];
    switch (seq[0]) {
        .literal => |b| return pos < s.len and s[pos] == b and matchSeq(rest, cont, s, pos + 1, budget),
        .any => return pos < s.len and s[pos] != '/' and matchSeq(rest, cont, s, pos + 1, budget),
        .class => |set| return pos < s.len and set.isSet(s[pos]) and matchSeq(rest, cont, s, pos + 1, budget),
        .zero_or_more => {
            var p = pos;
            while (true) : (p += 1) {
                if (matchSeq(rest, cont, s, p, budget)) return true;
                if (p == s.len or s[p] == '/') return false;
            }
        },
        .everything => {
            var p = pos;
            while (true) : (p += 1) {
                if (matchSeq(rest, cont, s, p, budget)) return true;
                if (p == s.len or s[p] == '\n') return false;
            }
        },
        .recursive_prefix => {
            // `/?`, or `.*/`.
            if (matchSeq(rest, cont, s, pos, budget)) return true;
            var p = pos;
            while (p < s.len and s[p] != '\n') : (p += 1) {
                if (s[p] == '/' and matchSeq(rest, cont, s, p + 1, budget)) return true;
            }
            return false;
        },
        .recursive_suffix => {
            if (pos >= s.len or s[pos] != '/') return false;
            var p = pos + 1;
            while (true) : (p += 1) {
                if (matchSeq(rest, cont, s, p, budget)) return true;
                if (p == s.len or s[p] == '\n') return false;
            }
        },
        .recursive_zero_or_more => {
            // `/`, or `/.*/`.
            if (pos >= s.len or s[pos] != '/') return false;
            if (matchSeq(rest, cont, s, pos + 1, budget)) return true;
            var p = pos + 1;
            while (p < s.len and s[p] != '\n') : (p += 1) {
                if (s[p] == '/' and matchSeq(rest, cont, s, p + 1, budget)) return true;
            }
            return false;
        },
        .alternates => |alts| {
            if (alts.len == 0) return matchSeq(rest, cont, s, pos, budget);
            const c: Cont = .{ .seq = rest, .next = cont };
            for (alts) |a| if (matchSeq(a, &c, s, pos, budget)) return true;
            return false;
        },
    }
}

/// One gitignore file's rules, or several files' in order.
pub const Gitignore = struct {
    arena: std.heap.ArenaAllocator,
    /// Paths are matched relative to this directory.
    root: []const u8,
    globs: []const Entry = &.{},

    const Entry = struct { glob: Glob, whitelist: bool, only_dir: bool };

    pub fn deinit(g: *Gitignore) void {
        g.arena.deinit();
        g.* = undefined;
    }

    pub fn isEmpty(g: *const Gitignore) bool {
        return g.globs.len == 0;
    }

    fn numIgnores(g: *const Gitignore) usize {
        var n: usize = 0;
        for (g.globs) |e| n += @intFromBool(!e.whitelist);
        return n;
    }

    /// `path` relative to the root, as `Gitignore::strip` makes it.
    fn strip(g: *const Gitignore, path: []const u8) []const u8 {
        var p = path;
        if (std.mem.startsWith(u8, p, "./")) p = p[2..];
        if (!std.mem.eql(u8, g.root, ".") and std.mem.indexOfScalar(u8, p, '/') != null) {
            if (std.mem.startsWith(u8, p, g.root)) {
                p = p[g.root.len..];
                if (std.mem.startsWith(u8, p, "/")) p = p[1..];
            }
        }
        return p;
    }

    /// Whether `path` is ignored or whitelisted by the last rule that matches it.
    pub fn matched(g: *const Gitignore, path: []const u8, is_dir: bool) Match {
        if (g.isEmpty()) return .none;
        const stripped = g.strip(path);
        // Keep the directory name when stripping would consume the entire path.
        return g.matchedStripped(if (stripped.len == 0) path else stripped, is_dir);
    }

    /// Like `matched`, then for each directory above `path` up to the root.
    pub fn matchedPathOrAnyParents(g: *const Gitignore, path: []const u8, is_dir: bool) Match {
        if (g.isEmpty()) return .none;
        var p = g.strip(path);
        const m = g.matchedStripped(p, is_dir);
        if (m != .none) return m;
        while (lang.parent(p)) |up| : (p = up) {
            const pm = g.matchedStripped(up, true);
            if (pm != .none) return pm;
        }
        return .none;
    }

    fn matchedStripped(g: *const Gitignore, path: []const u8, is_dir: bool) Match {
        var i = g.globs.len;
        while (i > 0) {
            i -= 1;
            const e = g.globs[i];
            if (e.only_dir and !is_dir) continue;
            if (e.glob.isMatch(path)) return if (e.whitelist) .whitelist else .ignore;
        }
        return .none;
    }
};

/// Collects lines of gitignore files into a `Gitignore`.
pub const Builder = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    globs: std.ArrayList(Gitignore.Entry) = .empty,
    allow_unclosed_class: bool = true,

    pub fn init(gpa: Allocator, root: []const u8) Builder {
        var b: Builder = .{ .gpa = gpa, .arena = .init(gpa), .root = undefined };
        const r = if (std.mem.startsWith(u8, root, "./")) root[2..] else root;
        b.root = b.arena.allocator().dupe(u8, r) catch oom();
        return b;
    }

    pub fn deinit(b: *Builder) void {
        b.arena.deinit();
    }

    /// Adds one line (`GitignoreBuilder::add_line`); a glob that does not parse is an error
    /// and adds nothing.
    pub fn addLine(b: *Builder, raw: []const u8) GlobError!void {
        if (std.mem.startsWith(u8, raw, "#")) return;
        var line = trimTrailingUnescapedSpaces(raw);
        if (line.len == 0) return;
        var whitelist = false;
        var only_dir = false;
        var absolute = false;
        if (std.mem.startsWith(u8, line, "\\!") or std.mem.startsWith(u8, line, "\\#")) {
            line = line[1..];
            absolute = line[0] == '/';
        } else {
            if (std.mem.startsWith(u8, line, "!")) {
                whitelist = true;
                line = line[1..];
            }
            if (std.mem.startsWith(u8, line, "/")) {
                line = line[1..];
                absolute = true;
            }
        }
        if (line.len == 0) return;
        if (line[line.len - 1] == '/') {
            only_dir = true;
            line = line[0 .. line.len - 1];
            if (line.len > 0 and line[line.len - 1] == '\\') line = line[0 .. line.len - 1];
        }
        const arena = b.arena.allocator();
        var actual: []const u8 = line;
        if (!absolute and std.mem.indexOfScalar(u8, line, '/') == null) {
            if (!std.mem.startsWith(u8, actual, "**/") and !std.mem.eql(u8, actual, "**"))
                actual = std.mem.concat(arena, u8, &.{ "**/", actual }) catch oom();
        }
        if (std.mem.endsWith(u8, actual, "/**")) actual = std.mem.concat(arena, u8, &.{ actual, "/*" }) catch oom();
        const glob = try Glob.compile(arena, actual, b.allow_unclosed_class);
        b.globs.append(arena, .{ .glob = glob, .whitelist = whitelist, .only_dir = only_dir }) catch oom();
    }

    /// Adds every line of the file at `path` (`GitignoreBuilder::add`). False when it cannot
    /// be read; lines that are not UTF-8 or do not parse are skipped.
    pub fn addFile(b: *Builder, io: Io, path: []const u8) bool {
        const text = Io.Dir.cwd().readFileAlloc(io, path, b.gpa, .unlimited) catch return false;
        defer b.gpa.free(text);
        b.addText(text);
        return true;
    }

    pub fn addText(b: *Builder, text: []const u8) void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        var first = true;
        while (lines.next()) |l| {
            // `BufRead::lines`: no piece after a final newline, and `\r\n` ends a line too.
            if (lines.index == null and l.len == 0) break;
            var line = if (std.mem.endsWith(u8, l, "\r")) l[0 .. l.len - 1] else l;
            if (first and std.mem.startsWith(u8, line, "\u{feff}")) {
                while (std.mem.startsWith(u8, line, "\u{feff}")) line = line[3..];
            }
            first = false;
            if (!std.unicode.utf8ValidateSlice(line)) continue;
            b.addLine(line) catch {};
        }
    }

    /// The rules so far; the builder is spent.
    pub fn build(b: *Builder) Gitignore {
        const g: Gitignore = .{ .arena = b.arena, .root = b.root, .globs = b.globs.items };
        b.* = undefined;
        return g;
    }
};

fn trimTrailingUnescapedSpaces(line: []const u8) []const u8 {
    var last_space: ?usize = null;
    var i: usize = 0;
    while (i < line.len) {
        switch (line[i]) {
            '\\' => {
                if (i + 1 >= line.len) return line;
                i += 2;
                last_space = null;
            },
            ' ' => {
                if (last_space == null) last_space = i;
                i += 1;
            },
            else => {
                last_space = null;
                i += 1;
            },
        }
    }
    return line[0 .. last_space orelse line.len];
}

/// Override globs (`index.exclude` as `!pattern`): what they match is the inverse of a
/// gitignore's, and a whitelist glob ignores the files it does not match.
pub const Override = struct {
    gi: Gitignore,

    pub const Error = GlobError;

    /// `OverrideBuilder` over `globs`; the first that does not parse is the error.
    pub fn init(gpa: Allocator, root: []const u8, globs: []const []const u8) Error!Override {
        var b: Builder = .init(gpa, root);
        b.allow_unclosed_class = false;
        errdefer b.deinit();
        for (globs) |g| try b.addLine(g);
        return .{ .gi = b.build() };
    }

    pub fn deinit(o: *Override) void {
        o.gi.deinit();
    }

    pub fn matched(o: *const Override, path: []const u8, is_dir: bool) Match {
        if (o.gi.isEmpty()) return .none;
        const m = o.gi.matched(path, is_dir).invert();
        if (m == .none and o.gi.numIgnores() > 0 and !is_dir) return .ignore;
        return m;
    }
};

/// The global gitignore the walk reads (`gitconfig_excludes_path`): the first
/// `excludesFile` in `$GIT_CONFIG_GLOBAL`, `~/.gitconfig`, `$XDG_CONFIG_HOME/git/config`
/// and the system config, else `$XDG_CONFIG_HOME/git/ignore`.
pub fn gitconfigExcludesPath(gpa: Allocator, io: Io, env: *const std.process.Environ.Map) ?[]u8 {
    const home = env.get("HOME");
    var candidates: [4]?[]u8 = @splat(null);
    defer for (candidates) |c| if (c) |p| gpa.free(p);
    if (nonEmpty(env.get("GIT_CONFIG_GLOBAL"))) |g| candidates[0] = gpa.dupe(u8, g) catch oom();
    if (home) |h| candidates[1] = std.fs.path.join(gpa, &.{ h, ".gitconfig" }) catch oom();
    if (xdgConfig(gpa, env)) |x| {
        defer gpa.free(x);
        candidates[2] = std.fs.path.join(gpa, &.{ x, "git/config" }) catch oom();
    }
    candidates[3] = gpa.dupe(u8, nonEmpty(env.get("GIT_CONFIG_SYSTEM")) orelse "/etc/gitconfig") catch oom();
    for (candidates) |c| {
        const path = c orelse continue;
        const data = Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited) catch continue;
        defer gpa.free(data);
        if (parseExcludesFile(data)) |v| return expandTilde(gpa, v, home);
    }
    return xdgGitIgnore(gpa, env);
}

/// `$XDG_CONFIG_HOME/git/ignore`, else `$HOME/.config/git/ignore`.
pub fn xdgGitIgnore(gpa: Allocator, env: *const std.process.Environ.Map) ?[]u8 {
    const x = xdgConfig(gpa, env) orelse return null;
    defer gpa.free(x);
    return std.fs.path.join(gpa, &.{ x, "git/ignore" }) catch oom();
}

fn nonEmpty(s: ?[]const u8) ?[]const u8 {
    return if (s != null and s.?.len > 0) s else null;
}

fn xdgConfig(gpa: Allocator, env: *const std.process.Environ.Map) ?[]u8 {
    if (env.get("XDG_CONFIG_HOME")) |x| if (x.len > 0) return gpa.dupe(u8, x) catch oom();
    const h = env.get("HOME") orelse return null;
    return std.fs.path.join(gpa, &.{ h, ".config" }) catch oom();
}

/// The value of the first `excludesfile = value` line (any case, any section, optionally
/// quoted), as `(?im-u)^\s*excludesfile\s*=\s*"?\s*(\S+?)\s*"?\s*$` finds it.
fn parseExcludesFile(data: []const u8) ?[]const u8 {
    const ws = " \t\r\x0b\x0c";
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw| {
        var l = std.mem.trimStart(u8, raw, ws);
        const key = "excludesfile";
        if (l.len < key.len or !std.ascii.eqlIgnoreCase(l[0..key.len], key)) continue;
        l = std.mem.trimStart(u8, l[key.len..], ws);
        if (l.len == 0 or l[0] != '=') continue;
        l = std.mem.trimStart(u8, l[1..], ws);
        if (l.len > 0 and l[0] == '"') l = std.mem.trimStart(u8, l[1..], ws);
        l = std.mem.trimEnd(u8, l, ws);
        if (l.len > 1 and l[l.len - 1] == '"') l = std.mem.trimEnd(u8, l[0 .. l.len - 1], ws);
        if (l.len == 0 or std.mem.indexOfAny(u8, l, ws) != null) continue;
        return l;
    }
    return null;
}

fn expandTilde(gpa: Allocator, path: []const u8, home: ?[]const u8) []u8 {
    if (path.len == 0 or path[0] != '~' or (path.len > 1 and path[1] != '/') or home == null)
        return gpa.dupe(u8, path) catch oom();
    return std.mem.concat(gpa, u8, &.{ home.?, path[1..] }) catch oom();
}

const t = std.testing;

fn expectMatch(lines: []const []const u8, path: []const u8, is_dir: bool, want: Match) !void {
    var b: Builder = .init(t.allocator, "/r");
    for (lines) |l| b.addLine(l) catch {};
    var g = b.build();
    defer g.deinit();
    try t.expectEqual(want, g.matched(path, is_dir));
}

test "gitignore basics" {
    try expectMatch(&.{"*.log"}, "/r/a/b.log", false, .ignore);
    try expectMatch(&.{ "*.log", "!keep.log" }, "/r/keep.log", false, .whitelist);
    try expectMatch(&.{"target/"}, "/r/target", false, .none);
    try expectMatch(&.{"target/"}, "/r/x/target", true, .ignore);
    try expectMatch(&.{"/docs"}, "/r/x/docs", true, .none);
    try expectMatch(&.{"a/**"}, "/r/a", true, .none);
    try expectMatch(&.{"a/**"}, "/r/a/b/c", false, .ignore);
    try expectMatch(&.{"**/x/**/y"}, "/r/x/y", false, .ignore);
    try expectMatch(&.{"{a,b}.rs"}, "/r/b.rs", false, .ignore);
    try expectMatch(&.{"[!a]b"}, "/r/cb", false, .ignore);
    try expectMatch(&.{"[!a]b"}, "/r/ab", false, .none);
    try expectMatch(&.{"\\#c"}, "/r/#c", false, .ignore);
    try expectMatch(&.{"a\\ "}, "/r/a ", false, .ignore);
}

test "a pathological backtracking pattern is bounded" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var pattern: std.ArrayList(u8) = .empty;
    for (0..20) |_| pattern.appendSlice(a, "a/**") catch @panic("out of memory");
    pattern.appendSlice(a, "/x") catch @panic("out of memory");
    const glob = try Glob.compile(a, pattern.items, false);
    var path: std.ArrayList(u8) = .empty;
    for (0..40) |_| path.appendSlice(a, "a/") catch @panic("out of memory");
    path.appendSlice(a, "f.rs") catch @panic("out of memory");
    // Without the step budget this explores ~C(40,20) paths. The result is unimportant;
    // returning at all is the test.
    _ = glob.isMatch(path.items);
}

test "excludesfile values" {
    try t.expectEqualStrings("~/x", parseExcludesFile("[core]\n\texcludesFile = \"~/x\"\n").?);
    try t.expectEqualStrings("/g", parseExcludesFile("ExcludesFile=/g\r\n").?);
    try t.expectEqual(null, parseExcludesFile("excludesfile = a b\n"));
}

test "the global gitignore comes from the first excludesFile, else the XDG default" {
    const gpa = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(t.io, ".", gpa);
    defer gpa.free(home);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("GIT_CONFIG_GLOBAL", "");
    try env.put("GIT_CONFIG_SYSTEM", "/nonexistent");

    const default = gitconfigExcludesPath(gpa, t.io, &env).?;
    defer gpa.free(default);
    try t.expect(std.mem.endsWith(u8, default, "/.config/git/ignore"));

    try tmp.dir.createDirPath(t.io, ".config/git");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".config/git/config", .data = "[core]\n  excludesfile = /from/xdg\n" });
    const xdg = gitconfigExcludesPath(gpa, t.io, &env).?;
    defer gpa.free(xdg);
    try t.expectEqualStrings("/from/xdg", xdg);

    // `~/.gitconfig` comes before the XDG config.
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".gitconfig", .data = "[core]\n\texcludesFile = \"~/gi\"\n" });
    const from_home = gitconfigExcludesPath(gpa, t.io, &env).?;
    defer gpa.free(from_home);
    try t.expect(std.mem.startsWith(u8, from_home, home) and std.mem.endsWith(u8, from_home, "/gi"));
}
