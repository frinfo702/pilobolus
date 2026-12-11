//! Parses a regular expression into its HIR, as Rust's `regex-syntax` (0.8) does for the
//! `regex` crate with Unicode on: the same syntax, the same errors for invalid patterns, and
//! the same classes (case folding, negation, set operations). What the port does not do —
//! Unicode properties (`\p`), Unicode off (`(?-u)`), CRLF mode (`(?R)`) — is
//! `error.Unsupported` rather than a different answer.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ranges = @import("ranges.zig");
const Range = ranges.Range;
const Set = ranges.Set;
const tables = @import("tables.zig");

pub const Error = error{ InvalidPattern, Unsupported, OutOfMemory };

/// A zero-width assertion.
pub const Look = enum {
    start_text,
    end_text,
    start_line,
    end_line,
    word,
    not_word,
    word_start,
    word_end,
    word_start_half,
    word_end_half,
};

pub const Hir = union(enum) {
    empty,
    literal: u21,
    /// Sorted, disjoint ranges; empty for a class nothing matches.
    class: []const Range,
    look: Look,
    repeat: Repeat,
    concat: []const Hir,
    alt: []const Hir,
};

pub const Repeat = struct {
    sub: *const Hir,
    min: u32,
    /// Null when unbounded.
    max: ?u32,
    greedy: bool,
};

/// The builder's options (`RegexBuilder::case_insensitive`, `multi_line`, ...).
pub const Options = struct {
    case_insensitive: bool = false,
    multi_line: bool = false,
    dot_matches_new_line: bool = false,
    swap_greed: bool = false,
    ignore_whitespace: bool = false,
};

const Flags = struct {
    i: bool,
    m: bool,
    s: bool,
    U: bool,
    x: bool,
};

/// regex-syntax's default nesting limit.
const nest_limit = 250;

/// Parses `pattern`; the HIR is allocated in `arena`.
pub fn parse(arena: Allocator, pattern: []const u8, opts: Options) Error!Hir {
    var p: Parser = .{
        .arena = arena,
        .src = pattern,
        .flags = .{ .i = opts.case_insensitive, .m = opts.multi_line, .s = opts.dot_matches_new_line, .U = opts.swap_greed, .x = opts.ignore_whitespace },
    };
    if (!std.unicode.utf8ValidateSlice(pattern)) return error.InvalidPattern;
    const hir = try p.parseAlt(0);
    if (p.pos != pattern.len) return error.InvalidPattern; // An unopened `)`.
    return hir;
}

const Item = union(enum) {
    hir: Hir,
    /// `(?flags)`: takes up the place of an item, so a repetition cannot follow it.
    flags,
};

const Parser = struct {
    arena: Allocator,
    src: []const u8,
    pos: usize = 0,
    flags: Flags,
    names: std.StringHashMapUnmanaged(void) = .empty,

    fn eof(p: *const Parser) bool {
        return p.pos >= p.src.len;
    }

    fn peekByte(p: *const Parser) ?u8 {
        return if (p.pos < p.src.len) p.src[p.pos] else null;
    }

    fn startsWith(p: *const Parser, s: []const u8) bool {
        return std.mem.startsWith(u8, p.src[p.pos..], s);
    }

    /// The character at `pos` and its length (the pattern is valid UTF-8).
    fn char(p: *const Parser) struct { u21, usize } {
        const len = std.unicode.utf8ByteSequenceLength(p.src[p.pos]) catch unreachable;
        return .{ std.unicode.utf8Decode(p.src[p.pos..][0..len]) catch unreachable, len };
    }

    fn nextChar(p: *Parser) u21 {
        const c, const len = p.char();
        p.pos += len;
        return c;
    }

    /// In `x` mode, skips whitespace and `#` comments.
    fn skipSpace(p: *Parser) void {
        if (!p.flags.x) return;
        while (!p.eof()) {
            const c, const len = p.char();
            if (isWhitespace(c)) {
                p.pos += len;
            } else if (c == '#') {
                while (!p.eof() and p.src[p.pos] != '\n') p.pos += 1;
            } else break;
        }
    }

    fn parseAlt(p: *Parser, depth: u32) Error!Hir {
        if (depth > nest_limit) return error.InvalidPattern;
        var branches: std.ArrayList(Hir) = .empty;
        try branches.append(p.arena, try p.parseConcat(depth));
        while (p.peekByte() == '|') {
            p.pos += 1;
            try branches.append(p.arena, try p.parseConcat(depth));
        }
        return if (branches.items.len == 1) branches.items[0] else .{ .alt = branches.items };
    }

    fn parseConcat(p: *Parser, depth: u32) Error!Hir {
        var items: std.ArrayList(Item) = .empty;
        while (true) {
            p.skipSpace();
            const b = p.peekByte() orelse break;
            switch (b) {
                '|', ')' => break,
                '?', '*', '+', '{' => {
                    const last = if (items.items.len > 0) &items.items[items.items.len - 1] else return error.InvalidPattern;
                    if (last.* == .flags) return error.InvalidPattern;
                    last.* = .{ .hir = try p.parseRepetition(last.hir) };
                },
                '(' => try items.append(p.arena, try p.parseGroup(depth)),
                '[' => try items.append(p.arena, .{ .hir = try p.classHir(try p.parseBracket(depth + 1)) }),
                '.' => {
                    p.pos += 1;
                    // Any scalar value, or any but `\n`.
                    const any: []const Range = if (p.flags.s)
                        &.{ .{ 0, 0xD7FF }, .{ 0xE000, ranges.max_scalar } }
                    else
                        &.{ .{ 0, '\n' - 1 }, .{ '\n' + 1, 0xD7FF }, .{ 0xE000, ranges.max_scalar } };
                    try items.append(p.arena, .{ .hir = .{ .class = any } });
                },
                '^' => {
                    p.pos += 1;
                    try items.append(p.arena, .{ .hir = .{ .look = if (p.flags.m) .start_line else .start_text } });
                },
                '$' => {
                    p.pos += 1;
                    try items.append(p.arena, .{ .hir = .{ .look = if (p.flags.m) .end_line else .end_text } });
                },
                '\\' => try items.append(p.arena, .{ .hir = try p.parseEscapeHir() }),
                else => try items.append(p.arena, .{ .hir = try p.literalHir(p.nextChar()) }),
            }
        }
        var hirs: std.ArrayList(Hir) = .empty;
        for (items.items) |it| if (it == .hir) try hirs.append(p.arena, it.hir);
        return switch (hirs.items.len) {
            0 => .empty,
            1 => hirs.items[0],
            else => .{ .concat = hirs.items },
        };
    }

    fn literalHir(p: *Parser, c: u21) Error!Hir {
        if (!p.flags.i or ranges.foldsOf(c).len == 0) return .{ .literal = c };
        var s: Set = .{};
        s.add(p.arena, c, c);
        s.caseFold(p.arena);
        return .{ .class = s.ranges() };
    }

    fn classHir(p: *Parser, s: Set) Error!Hir {
        _ = p;
        const rs = s.ranges();
        if (rs.len == 1 and rs[0][0] == rs[0][1]) return .{ .literal = rs[0][0] };
        return .{ .class = rs };
    }

    fn parseRepetition(p: *Parser, sub: Hir) Error!Hir {
        var min: u32 = 0;
        var max: ?u32 = null;
        switch (p.src[p.pos]) {
            '?' => {
                p.pos += 1;
                max = 1;
            },
            '*' => p.pos += 1,
            '+' => {
                p.pos += 1;
                min = 1;
            },
            '{' => {
                p.pos += 1;
                p.skipSpace();
                if (p.eof()) return error.InvalidPattern;
                min = try p.parseDecimal();
                max = min;
                p.skipSpace();
                if (p.eof()) return error.InvalidPattern;
                if (p.src[p.pos] == ',') {
                    p.pos += 1;
                    p.skipSpace();
                    if (p.eof()) return error.InvalidPattern;
                    max = if (p.src[p.pos] == '}') null else try p.parseDecimal();
                    p.skipSpace();
                }
                if (p.peekByte() != '}') return error.InvalidPattern;
                p.pos += 1;
                if (max) |m| if (min > m) return error.InvalidPattern;
            },
            else => unreachable,
        }
        var greedy = true;
        if (p.peekByte() == '?') {
            p.pos += 1;
            greedy = false;
        }
        if (p.flags.U) greedy = !greedy;
        const node = try p.arena.create(Hir);
        node.* = sub;
        return .{ .repeat = .{ .sub = node, .min = min, .max = max, .greedy = greedy } };
    }

    /// Digits, with whitespace around them allowed (as regex-syntax allows).
    fn parseDecimal(p: *Parser) Error!u32 {
        while (!p.eof() and isWhitespace(p.char()[0])) p.pos += p.char()[1];
        const start = p.pos;
        while (!p.eof() and std.ascii.isDigit(p.src[p.pos])) p.pos += 1;
        const digits = p.src[start..p.pos];
        while (!p.eof() and isWhitespace(p.char()[0])) p.pos += p.char()[1];
        if (digits.len == 0) return error.InvalidPattern;
        return std.fmt.parseInt(u32, digits, 10) catch error.InvalidPattern;
    }

    fn parseGroup(p: *Parser, depth: u32) Error!Item {
        p.pos += 1; // `(`
        const saved = p.flags;
        if (p.startsWith("?P<") or p.startsWith("?<")) {
            p.pos += if (p.startsWith("?P<")) 3 else 2;
            const start = p.pos;
            while (true) {
                const b = p.peekByte() orelse return error.InvalidPattern;
                if (b == '>') break;
                const c, const len = p.char();
                // regex-syntax takes Unicode letters and digits too; the port has no table.
                if (c >= 0x80) return error.Unsupported;
                const first = p.pos == start;
                const ok = c == '_' or (c < 0x80 and std.ascii.isAlphabetic(@intCast(c))) or
                    (!first and (c == '.' or c == '[' or c == ']' or (c < 0x80 and std.ascii.isDigit(@intCast(c)))));
                if (!ok) return error.InvalidPattern;
                p.pos += len;
            }
            const name = p.src[start..p.pos];
            if (name.len == 0) return error.InvalidPattern;
            const slot = try p.names.getOrPut(p.arena, name);
            if (slot.found_existing) return error.InvalidPattern;
            p.pos += 1; // `>`
        } else if (p.peekByte() == '?') {
            p.pos += 1;
            const closes = try p.parseFlags();
            if (closes) return .flags; // `(?flags)`: they last to the end of the enclosing group.
        }
        const inner = try p.parseAlt(depth + 1);
        if (p.peekByte() != ')') return error.InvalidPattern;
        p.pos += 1;
        p.flags = saved;
        return .{ .hir = inner };
    }

    /// Parses flags after `(?` up to `)` (true: a flag group) or `:` (false: a group follows).
    fn parseFlags(p: *Parser) Error!bool {
        var seen: [128]bool = @splat(false);
        var negate = false;
        var any = false;
        var dangling = false;
        while (true) {
            const b = p.peekByte() orelse return error.InvalidPattern;
            p.pos += 1;
            switch (b) {
                ')', ':' => {
                    if (dangling) return error.InvalidPattern;
                    if (!any and !negate and b == ')') return error.InvalidPattern; // `(?)`
                    return b == ')';
                },
                '-' => {
                    if (negate) return error.InvalidPattern;
                    negate = true;
                    dangling = true;
                },
                'i', 'm', 's', 'U', 'u', 'x', 'R' => {
                    if (seen[b]) return error.InvalidPattern;
                    seen[b] = true;
                    any = true;
                    dangling = false;
                    const on = !negate;
                    switch (b) {
                        'i' => p.flags.i = on,
                        'm' => p.flags.m = on,
                        's' => p.flags.s = on,
                        'U' => p.flags.U = on,
                        'x' => p.flags.x = on,
                        'u' => if (!on) return error.Unsupported,
                        'R' => if (on) return error.Unsupported,
                        else => unreachable,
                    }
                },
                else => return error.InvalidPattern,
            }
        }
    }

    const Escape = union(enum) {
        literal: u21,
        class: Set,
        look: Look,
    };

    fn parseEscapeHir(p: *Parser) Error!Hir {
        return switch (try p.parseEscape()) {
            .literal => |c| try p.literalHir(c),
            .class => |s| try p.classHir(s),
            .look => |l| .{ .look = l },
        };
    }

    fn parseEscape(p: *Parser) Error!Escape {
        p.pos += 1; // `\`
        if (p.eof()) return error.InvalidPattern;
        const c = p.nextChar();
        switch (c) {
            'a' => return .{ .literal = 0x07 },
            'f' => return .{ .literal = 0x0C },
            't' => return .{ .literal = '\t' },
            'n' => return .{ .literal = '\n' },
            'r' => return .{ .literal = '\r' },
            'v' => return .{ .literal = 0x0B },
            'x' => return .{ .literal = try p.parseHex(2) },
            'u' => return .{ .literal = try p.parseHex(4) },
            'U' => return .{ .literal = try p.parseHex(8) },
            '0'...'9' => return error.InvalidPattern, // Backreferences and octal.
            'd', 'D', 's', 'S', 'w', 'W' => return .{ .class = p.perlClass(@intCast(c)) },
            'p', 'P' => return error.Unsupported,
            'A' => return .{ .look = .start_text },
            'z' => return .{ .look = .end_text },
            'B' => return .{ .look = .not_word },
            '<' => return .{ .look = .word_start },
            '>' => return .{ .look = .word_end },
            'b' => return .{ .look = try p.specialWordBoundary() },
            else => {
                if (c < 0x80 and !std.ascii.isAlphanumeric(@intCast(c))) return .{ .literal = c };
                return error.InvalidPattern;
            },
        }
    }

    /// After `\b`: `{start}`, `{end}`, `{start-half}` or `{end-half}`, or a plain `\b` (a
    /// `{` that does not hold a name is a repetition).
    fn specialWordBoundary(p: *Parser) Error!Look {
        if (p.peekByte() != '{') return .word;
        var i = p.pos + 1;
        while (i < p.src.len and (std.ascii.isAlphabetic(p.src[i]) or p.src[i] == '-')) i += 1;
        if (i == p.pos + 1 or i >= p.src.len or p.src[i] != '}') return .word;
        const name = p.src[p.pos + 1 .. i];
        p.pos = i + 1;
        const table = [_]struct { []const u8, Look }{
            .{ "start", .word_start },
            .{ "end", .word_end },
            .{ "start-half", .word_start_half },
            .{ "end-half", .word_end_half },
        };
        for (table) |e| if (std.mem.eql(u8, e[0], name)) return e[1];
        return error.InvalidPattern;
    }

    /// `\x7F`, `\x{...}` and the like, with `digits` the unbraced form's length. In `x` mode
    /// whitespace may come between the parts, as regex-syntax allows.
    fn parseHex(p: *Parser, digits: usize) Error!u21 {
        p.skipSpace();
        // Saturated: anything past the scalar values is as invalid as an overflow.
        var value: u32 = 0;
        if (p.peekByte() == '{') {
            p.pos += 1;
            p.skipSpace();
            var n: usize = 0;
            while (true) : (n += 1) {
                const b = p.peekByte() orelse return error.InvalidPattern;
                if (b == '}') break;
                value = try hexDigit(value, b);
                p.pos += 1;
                p.skipSpace();
            }
            if (n == 0) return error.InvalidPattern;
            p.pos += 1;
        } else {
            for (0..digits) |i| {
                if (i > 0) p.skipSpace();
                value = try hexDigit(value, p.peekByte() orelse return error.InvalidPattern);
                p.pos += 1;
            }
        }
        if (value > ranges.max_scalar or (value >= 0xD800 and value <= 0xDFFF)) return error.InvalidPattern;
        return @intCast(value);
    }

    fn hexDigit(value: u32, b: u8) Error!u32 {
        const d = std.fmt.charToDigit(b, 16) catch return error.InvalidPattern;
        return @min(value * 16 + d, ranges.max_scalar + 1);
    }

    fn perlClass(p: *Parser, c: u8) Set {
        const base: []const Range = switch (std.ascii.toLower(c)) {
            'd' => &tables.decimal_number,
            's' => &tables.white_space,
            else => &tables.perl_word,
        };
        var s = Set.fromRanges(p.arena, base);
        if (std.ascii.isUpper(c)) s.negate(p.arena);
        return s;
    }

    /// A bracketed class `[...]`, folded (in `i` mode) and negated as regex-syntax does.
    fn parseBracket(p: *Parser, depth: u32) Error!Set {
        if (depth > nest_limit) return error.InvalidPattern;
        p.pos += 1; // `[`
        p.skipSpace();
        if (p.eof()) return error.InvalidPattern;
        var negated = false;
        if (p.src[p.pos] == '^') {
            negated = true;
            p.pos += 1;
            p.skipSpace();
            if (p.eof()) return error.InvalidPattern;
        }
        var union_: Set = .{};
        var leading = false;
        while (p.peekByte() == '-') {
            union_.add(p.arena, '-', '-');
            leading = true;
            p.pos += 1;
            p.skipSpace();
            if (p.eof()) return error.InvalidPattern;
        }
        if (!leading and p.src[p.pos] == ']') {
            union_.add(p.arena, ']', ']');
            p.pos += 1;
            p.skipSpace();
        }
        var lhs: ?Set = null;
        var op: u8 = 0;
        while (true) {
            p.skipSpace();
            if (p.eof()) return error.InvalidPattern;
            const b = p.src[p.pos];
            if (b == ']') {
                p.pos += 1;
                var result = try p.applyOp(lhs, op, union_);
                if (p.flags.i) result.caseFold(p.arena);
                if (negated) result.negate(p.arena);
                return result;
            }
            if ((b == '&' or b == '-' or b == '~') and p.pos + 1 < p.src.len and p.src[p.pos + 1] == b) {
                p.pos += 2;
                lhs = try p.applyOp(lhs, op, union_);
                op = b;
                union_ = .{};
                continue;
            }
            if (b == '[') {
                if (try p.asciiClass()) |s| {
                    union_.unionWith(p.arena, &s);
                } else {
                    const nested = try p.parseBracket(depth + 1);
                    union_.unionWith(p.arena, &nested);
                }
                continue;
            }
            try p.parseClassRange(&union_);
        }
    }

    fn applyOp(p: *Parser, lhs: ?Set, op: u8, rhs_in: Set) Error!Set {
        var rhs = rhs_in;
        rhs.canonicalize();
        var l = lhs orelse return rhs;
        if (p.flags.i) {
            l.caseFold(p.arena);
            rhs.caseFold(p.arena);
        }
        switch (op) {
            '&' => l.intersectWith(p.arena, &rhs),
            '-' => l.subtract(p.arena, &rhs),
            '~' => l.symmetricDifference(p.arena, &rhs),
            else => unreachable,
        }
        return l;
    }

    const ClassItem = union(enum) { literal: u21, set: Set };

    fn parseClassItem(p: *Parser) Error!ClassItem {
        if (p.src[p.pos] != '\\') return .{ .literal = p.nextChar() };
        return switch (try p.parseEscape()) {
            .literal => |c| .{ .literal = c },
            .class => |s| .{ .set = s },
            .look => error.InvalidPattern,
        };
    }

    /// One item of a class, or a range `a-z`, into `into`.
    fn parseClassRange(p: *Parser, into: *Set) Error!void {
        const first = try p.parseClassItem();
        p.skipSpace();
        if (p.eof()) return error.InvalidPattern;
        const next_is_range = p.src[p.pos] == '-' and blk: {
            var q = p.*;
            q.pos += 1;
            q.skipSpace();
            break :blk !q.eof() and q.src[q.pos] != ']' and q.src[q.pos] != '-';
        };
        if (!next_is_range) {
            switch (first) {
                .literal => |c| into.add(p.arena, c, c),
                .set => |s| into.unionWith(p.arena, &s),
            }
            return;
        }
        p.pos += 1;
        p.skipSpace();
        if (p.eof()) return error.InvalidPattern;
        const second = try p.parseClassItem();
        if (first != .literal or second != .literal) return error.InvalidPattern;
        if (first.literal > second.literal) return error.InvalidPattern;
        into.add(p.arena, first.literal, second.literal);
    }

    /// `[:name:]` or `[:^name:]` with a known name; null (and nothing consumed) otherwise.
    fn asciiClass(p: *Parser) Error!?Set {
        if (!p.startsWith("[:")) return null;
        var i = p.pos + 2;
        const negated = i < p.src.len and p.src[i] == '^';
        if (negated) i += 1;
        const start = i;
        while (i < p.src.len and p.src[i] != ':' and p.src[i] != ']') i += 1;
        if (i + 1 >= p.src.len or p.src[i] != ':' or p.src[i + 1] != ']') return null;
        const name = p.src[start..i];
        const rs: []const Range = for (ascii_classes) |e| {
            if (std.mem.eql(u8, e[0], name)) break e[1];
        } else return null;
        p.pos = i + 2;
        var s = Set.fromRanges(p.arena, rs);
        if (p.flags.i) s.caseFold(p.arena);
        if (negated) s.negate(p.arena);
        return s;
    }
};

const ascii_classes = [_]struct { []const u8, []const Range }{
    .{ "alnum", &.{ .{ '0', '9' }, .{ 'A', 'Z' }, .{ 'a', 'z' } } },
    .{ "alpha", &.{ .{ 'A', 'Z' }, .{ 'a', 'z' } } },
    .{ "ascii", &.{.{ 0, 0x7F }} },
    .{ "blank", &.{ .{ '\t', '\t' }, .{ ' ', ' ' } } },
    .{ "cntrl", &.{ .{ 0, 0x1F }, .{ 0x7F, 0x7F } } },
    .{ "digit", &.{.{ '0', '9' }} },
    .{ "graph", &.{.{ '!', '~' }} },
    .{ "lower", &.{.{ 'a', 'z' }} },
    .{ "print", &.{.{ ' ', '~' }} },
    .{ "punct", &.{ .{ '!', '/' }, .{ ':', '@' }, .{ '[', '`' }, .{ '{', '~' } } },
    .{ "space", &.{ .{ '\t', '\r' }, .{ ' ', ' ' } } },
    .{ "upper", &.{.{ 'A', 'Z' }} },
    .{ "word", &.{ .{ '0', '9' }, .{ 'A', 'Z' }, .{ '_', '_' }, .{ 'a', 'z' } } },
    .{ "xdigit", &.{ .{ '0', '9' }, .{ 'A', 'F' }, .{ 'a', 'f' } } },
};

/// `char::is_whitespace`: the White_Space property.
fn isWhitespace(c: u21) bool {
    return ranges.containsIn(&tables.white_space, c);
}
