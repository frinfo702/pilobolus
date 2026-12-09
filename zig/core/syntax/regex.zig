//! The regular expressions of tree-sitter queries' `#match?` predicates, answering whether a
//! node's text matches as Rust's `regex` crate does (`Regex::is_match`: anywhere in the text,
//! Unicode classes, `$` only at the very end).
//!
//! Only the syntax the queries need is supported: literals, `.`, `^`, `$`, classes
//! (`[a-z_]`, `[^...]`), `\d`/`\D`, escaped punctuation, groups (`(...)`, `(?:...)`),
//! alternation and the `*`, `+`, `?` repetitions (greedy or lazy, which `is_match` cannot
//! tell apart). Anything else is `error.Unsupported`, so a query that needs more fails to
//! compile instead of matching differently. Matching simulates the NFA (no backtracking), so
//! it takes time linear in the text, in a caller's `Scratch` (as the `regex` crate's
//! `Cache`), so that one compiled regex serves any number of threads.

const std = @import("std");
const Allocator = std.mem.Allocator;
const oom = @import("../../sum_tree/sum_tree.zig").oom;
const tables = @import("regex_tables.zig");

pub const Error = error{ Unsupported, InvalidPattern } || Allocator.Error;

/// What a byte sequence that is not UTF-8 decodes to: no instruction matches it, as Rust's
/// Unicode-mode byte regexes do not.
const invalid: u21 = std.math.maxInt(u21);

const Class = struct {
    negated: bool,
    ranges: []const [2]u21,
    /// `\d` inside the class.
    digit: bool,
    /// `\D` inside the class.
    not_digit: bool,

    fn matches(c: *const Class, cp: u21) bool {
        if (cp == invalid) return false;
        var hit = (c.digit and isDigit(cp)) or (c.not_digit and !isDigit(cp));
        if (!hit) for (c.ranges) |r| {
            if (cp >= r[0] and cp <= r[1]) {
                hit = true;
                break;
            }
        };
        return hit != c.negated;
    }
};

const Inst = union(enum) {
    char: u21,
    class: u32,
    /// `.`: any character but `\n`.
    any,
    /// Continue at both.
    split: [2]u32,
    jmp: u32,
    text_start,
    text_end,
    match,
};

pub const Regex = struct {
    insts: []const Inst,
    classes: []const Class,

    pub fn compile(gpa: Allocator, pattern: []const u8) Error!Regex {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var p: Parser = .{ .arena = arena.allocator(), .src = pattern };
        const ast = try p.parseAlt();
        if (p.pos != pattern.len) return error.InvalidPattern; // An unmatched `)`.

        var c: Compiler = .{ .gpa = gpa };
        errdefer c.insts.deinit(gpa);
        errdefer {
            for (c.classes.items) |cl| gpa.free(cl.ranges);
            c.classes.deinit(gpa);
        }
        try c.emit(ast, p.classes.items);
        try c.push(.match);
        return .{
            .insts = try c.insts.toOwnedSlice(gpa),
            .classes = try c.classes.toOwnedSlice(gpa),
        };
    }

    pub fn deinit(r: *Regex, gpa: Allocator) void {
        for (r.classes) |c| gpa.free(c.ranges);
        gpa.free(r.classes);
        gpa.free(r.insts);
    }

    /// Whether the pattern matches anywhere in `text`.
    pub fn isMatch(r: *const Regex, scratch: *Scratch, text: []const u8) bool {
        scratch.prepare(r.insts.len);
        var cur: *ThreadList = &scratch.lists[0];
        var next: *ThreadList = &scratch.lists[1];
        cur.clear();
        var pos: usize = 0;
        while (true) {
            // Unanchored: a match may start at every position.
            if (r.addThread(scratch, cur, 0, pos, text.len)) return true;
            if (pos == text.len) return false;
            const cp, const len = decode(text[pos..]);
            next.clear();
            for (cur.pcs.items) |pc| {
                const ok = switch (r.insts[pc]) {
                    .char => |want| cp == want,
                    .class => |i| r.classes[i].matches(cp),
                    .any => cp != '\n' and cp != invalid,
                    else => false,
                };
                if (ok and r.addThread(scratch, next, pc + 1, pos + len, text.len)) return true;
            }
            pos += len;
            std.mem.swap(*ThreadList, &cur, &next);
        }
    }

    /// Adds `pc` and what it reaches without consuming text at `pos` to `list`, keeping the
    /// instructions that consume a character. True when that reaches `match`.
    fn addThread(r: *const Regex, scratch: *Scratch, list: *ThreadList, pc: u32, pos: usize, len: usize) bool {
        // Sized in `prepare`: each instruction pushes at most two others.
        const stack = &scratch.stack;
        stack.clearRetainingCapacity();
        stack.appendAssumeCapacity(pc);
        while (stack.pop()) |at| {
            if (list.seen.isSet(at)) continue;
            list.seen.set(at);
            switch (r.insts[at]) {
                .match => return true,
                .jmp => |to| stack.appendAssumeCapacity(to),
                // Second first, so the first is explored first (no effect on the answer).
                .split => |to| stack.appendSliceAssumeCapacity(&.{ to[1], to[0] }),
                .text_start => if (pos == 0) stack.appendAssumeCapacity(at + 1),
                .text_end => if (pos == len) stack.appendAssumeCapacity(at + 1),
                .char, .class, .any => list.pcs.appendAssumeCapacity(at),
            }
        }
        return false;
    }
};

/// Memory `isMatch` works in, grown to the largest program it has run. One per thread.
pub const Scratch = struct {
    gpa: Allocator,
    lists: [2]ThreadList = .{ .{}, .{} },
    stack: std.ArrayList(u32) = .empty,

    pub fn init(gpa: Allocator) Scratch {
        return .{ .gpa = gpa };
    }

    pub fn deinit(s: *Scratch) void {
        for (&s.lists) |*l| {
            l.pcs.deinit(s.gpa);
            l.seen.deinit(s.gpa);
        }
        s.stack.deinit(s.gpa);
    }

    fn prepare(s: *Scratch, insts: usize) void {
        for (&s.lists) |*l| {
            l.pcs.ensureTotalCapacity(s.gpa, insts) catch oom();
            if (l.seen.bit_length < insts) l.seen.resize(s.gpa, insts, false) catch oom();
        }
        s.stack.ensureTotalCapacity(s.gpa, 2 * insts + 1) catch oom();
    }
};

const ThreadList = struct {
    pcs: std.ArrayList(u32) = .empty,
    seen: std.DynamicBitSetUnmanaged = .{},

    fn clear(l: *ThreadList) void {
        l.pcs.clearRetainingCapacity();
        l.seen.unsetAll();
    }
};

fn decode(bytes: []const u8) struct { u21, usize } {
    const len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return .{ invalid, 1 };
    if (len > bytes.len) return .{ invalid, 1 };
    const cp = std.unicode.utf8Decode(bytes[0..len]) catch return .{ invalid, 1 };
    return .{ cp, len };
}

fn isDigit(cp: u21) bool {
    var lo: usize = 0;
    var hi: usize = tables.decimal_number.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const r = tables.decimal_number[mid];
        if (cp < r[0]) {
            hi = mid;
        } else if (cp > r[1]) {
            lo = mid + 1;
        } else return true;
    }
    return false;
}

const Ast = union(enum) {
    empty,
    char: u21,
    any,
    class: u32,
    text_start,
    text_end,
    concat: []const Ast,
    alt: []const Ast,
    repeat: struct { node: *const Ast, min: u1, unbounded: bool },
};

const Parser = struct {
    arena: Allocator,
    src: []const u8,
    pos: usize = 0,
    classes: std.ArrayList(Class) = .empty,

    fn peek(p: *const Parser) ?u8 {
        return if (p.pos < p.src.len) p.src[p.pos] else null;
    }

    fn parseAlt(p: *Parser) Error!Ast {
        var branches: std.ArrayList(Ast) = .empty;
        try branches.append(p.arena, try p.parseConcat());
        while (p.peek() == '|') {
            p.pos += 1;
            try branches.append(p.arena, try p.parseConcat());
        }
        return if (branches.items.len == 1) branches.items[0] else .{ .alt = branches.items };
    }

    fn parseConcat(p: *Parser) Error!Ast {
        var items: std.ArrayList(Ast) = .empty;
        while (p.peek()) |ch| {
            if (ch == '|' or ch == ')') break;
            var atom = try p.parseAtom();
            while (p.peek()) |q| {
                const min: u1, const unbounded = switch (q) {
                    '*' => .{ 0, true },
                    '+' => .{ 1, true },
                    '?' => .{ 0, false },
                    '{' => return error.Unsupported,
                    else => break,
                };
                p.pos += 1;
                if (p.peek() == '?') p.pos += 1; // Lazy: the same for `is_match`.
                if (atom == .text_start or atom == .text_end) return error.Unsupported;
                const node = try p.arena.create(Ast);
                node.* = atom;
                atom = .{ .repeat = .{ .node = node, .min = min, .unbounded = unbounded } };
            }
            try items.append(p.arena, atom);
        }
        return switch (items.items.len) {
            0 => .empty,
            1 => items.items[0],
            else => .{ .concat = items.items },
        };
    }

    fn parseAtom(p: *Parser) Error!Ast {
        const ch = p.src[p.pos];
        switch (ch) {
            '(' => {
                p.pos += 1;
                if (std.mem.startsWith(u8, p.src[p.pos..], "?:")) {
                    p.pos += 2;
                } else if (p.peek() == '?') return error.Unsupported; // Flags, named groups.
                const inner = try p.parseAlt();
                if (p.peek() != ')') return error.InvalidPattern;
                p.pos += 1;
                return inner;
            },
            '[' => return .{ .class = try p.parseClass() },
            '.' => {
                p.pos += 1;
                return .any;
            },
            '^' => {
                p.pos += 1;
                return .text_start;
            },
            '$' => {
                p.pos += 1;
                return .text_end;
            },
            '*', '+', '?' => return error.InvalidPattern,
            '{' => return error.Unsupported,
            '\\' => {
                const e = try p.parseEscape();
                return switch (e) {
                    .char => |c| .{ .char = c },
                    .digit, .not_digit => .{ .class = try p.addClass(.{
                        .negated = false,
                        .ranges = &.{},
                        .digit = e == .digit,
                        .not_digit = e == .not_digit,
                    }) },
                };
            },
            else => return .{ .char = try p.nextChar() },
        }
    }

    fn nextChar(p: *Parser) Error!u21 {
        const cp, const len = decode(p.src[p.pos..]);
        if (cp == invalid) return error.InvalidPattern;
        p.pos += len;
        return cp;
    }

    const Escape = union(enum) { char: u21, digit, not_digit };

    fn parseEscape(p: *Parser) Error!Escape {
        p.pos += 1; // The backslash.
        if (p.pos >= p.src.len) return error.InvalidPattern;
        const ch = p.src[p.pos];
        p.pos += 1;
        return switch (ch) {
            'd' => .digit,
            'D' => .not_digit,
            'n' => .{ .char = '\n' },
            't' => .{ .char = '\t' },
            'r' => .{ .char = '\r' },
            // Escaped meta characters and other ASCII punctuation stand for themselves.
            '\\', '.', '+', '*', '?', '(', ')', '|', '[', ']', '{', '}', '^', '$', '#', '&', '-', '~', '/', '"', '\'', '!', '%', ',', ':', ';', '<', '>', '=', '@', '_', '`' => .{ .char = ch },
            else => error.Unsupported,
        };
    }

    fn addClass(p: *Parser, class: Class) Error!u32 {
        try p.classes.append(p.arena, class);
        return @intCast(p.classes.items.len - 1);
    }

    fn parseClass(p: *Parser) Error!u32 {
        p.pos += 1; // `[`
        var class: Class = .{ .negated = false, .ranges = &.{}, .digit = false, .not_digit = false };
        if (p.peek() == '^') {
            class.negated = true;
            p.pos += 1;
        }
        var ranges: std.ArrayList([2]u21) = .empty;
        var first = true;
        while (true) : (first = false) {
            const ch = p.peek() orelse return error.InvalidPattern;
            if (ch == ']' and !first) {
                p.pos += 1;
                break;
            }
            if (ch == '[') return error.Unsupported; // Nested classes, `[:alpha:]`.
            const lo: u21 = if (ch == '\\') switch (try p.parseEscape()) {
                .char => |c| c,
                .digit => {
                    class.digit = true;
                    continue;
                },
                .not_digit => {
                    class.not_digit = true;
                    continue;
                },
            } else try p.nextChar();
            var hi = lo;
            if (p.peek() == '-' and p.pos + 1 < p.src.len and p.src[p.pos + 1] != ']') {
                p.pos += 1;
                hi = if (p.peek() == '\\') switch (try p.parseEscape()) {
                    .char => |c| c,
                    else => return error.InvalidPattern,
                } else try p.nextChar();
                if (hi < lo) return error.InvalidPattern;
            }
            try ranges.append(p.arena, .{ lo, hi });
        }
        class.ranges = ranges.items;
        return p.addClass(class);
    }
};

const Compiler = struct {
    gpa: Allocator,
    insts: std.ArrayList(Inst) = .empty,
    classes: std.ArrayList(Class) = .empty,

    fn push(c: *Compiler, inst: Inst) Error!void {
        try c.insts.append(c.gpa, inst);
    }

    fn here(c: *const Compiler) u32 {
        return @intCast(c.insts.items.len);
    }

    fn emit(c: *Compiler, ast: Ast, classes: []const Class) Error!void {
        switch (ast) {
            .empty => {},
            .char => |ch| try c.push(.{ .char = ch }),
            .any => try c.push(.any),
            .text_start => try c.push(.text_start),
            .text_end => try c.push(.text_end),
            .class => |i| {
                const class = classes[i];
                const ranges = try c.gpa.dupe([2]u21, class.ranges);
                errdefer c.gpa.free(ranges);
                var owned = class;
                owned.ranges = ranges;
                try c.classes.append(c.gpa, owned);
                try c.push(.{ .class = @intCast(c.classes.items.len - 1) });
            },
            .concat => |items| for (items) |item| try c.emit(item, classes),
            .alt => |branches| {
                // split L1, next; L1: a; jmp end; next: split L2, next'; ...; last branch.
                var jumps: std.ArrayList(u32) = .empty;
                defer jumps.deinit(c.gpa);
                for (branches, 0..) |branch, i| {
                    if (i + 1 < branches.len) {
                        const split = c.here();
                        try c.push(.{ .split = .{ split + 1, 0 } });
                        try c.emit(branch, classes);
                        try jumps.append(c.gpa, c.here());
                        try c.push(.{ .jmp = 0 });
                        c.insts.items[split].split[1] = c.here();
                    } else try c.emit(branch, classes);
                }
                for (jumps.items) |j| c.insts.items[j].jmp = c.here();
            },
            .repeat => |r| {
                if (r.min == 1) {
                    // body; split body, out
                    const body = c.here();
                    try c.emit(r.node.*, classes);
                    try c.push(.{ .split = .{ body, c.here() + 1 } });
                } else if (r.unbounded) {
                    // L: split body, out; body; jmp L; out:
                    const split = c.here();
                    try c.push(.{ .split = .{ split + 1, 0 } });
                    try c.emit(r.node.*, classes);
                    try c.push(.{ .jmp = split });
                    c.insts.items[split].split[1] = c.here();
                } else {
                    // split body, out; body; out:
                    const split = c.here();
                    try c.push(.{ .split = .{ split + 1, 0 } });
                    try c.emit(r.node.*, classes);
                    c.insts.items[split].split[1] = c.here();
                }
            },
        }
    }
};

fn expectMatch(pattern: []const u8, text: []const u8, want: bool) !void {
    var r = try Regex.compile(std.testing.allocator, pattern);
    defer r.deinit(std.testing.allocator);
    var scratch: Scratch = .init(std.testing.allocator);
    defer scratch.deinit();
    std.testing.expectEqual(want, r.isMatch(&scratch, text)) catch |err| {
        std.debug.print("pattern {s} on \"{s}\"\n", .{ pattern, text });
        return err;
    };
}

test "the queries' patterns" {
    try expectMatch("^[A-Z]", "Foo", true);
    try expectMatch("^[A-Z]", "foo", false);
    try expectMatch("^[A-Z]", "", false);
    try expectMatch("^[A-Z][A-Z_0-9]*$", "MAX_2", true);
    try expectMatch("^[A-Z][A-Z_0-9]*$", "MAX_x", false);
    try expectMatch("^[A-Z][A-Z_]*$", "A", true);
    // tree-sitter-rust's constant pattern has a stray quote after `$`: it never matches.
    try expectMatch("^[A-Z][A-Z\\d_]+$'", "MAX", false);
    try expectMatch("^[A-Z][A-Z\\d_]+$'", "MAX'", false);
    try expectMatch("^[A-Z][A-Z\\d_]+$", "A\u{663}", true); // ARABIC-INDIC DIGIT THREE
    try expectMatch("^[A-Z][A-Z\\d_]+$", "A\u{2163}", false); // ROMAN NUMERAL FOUR: Nl
    try expectMatch("^(abs|all|any|__import__)$", "any", true);
    try expectMatch("^(abs|all|any|__import__)$", "anyx", false);
    try expectMatch("^(abs|all|any|__import__)$", "__import__", true);
}

test "search, anchors and repetition" {
    try expectMatch("b+c", "abbbcd", true);
    try expectMatch("b+c", "ac", false);
    try expectMatch("ab?c", "ac", true);
    try expectMatch("ab?c", "abbc", false);
    try expectMatch("a(?:bc)*d", "abcbcd", true);
    try expectMatch("x*", "", true);
    try expectMatch("$", "abc", true);
    try expectMatch("^$", "", true);
    try expectMatch("^$", "\n", false); // `$` only at the very end, as in Rust.
    try expectMatch("a.c", "a\nc", false);
    try expectMatch("a.c", "a日c", true);
    try expectMatch("[^a-c]", "abc", false);
    try expectMatch("[^a-c]", "abcé", true);
    try expectMatch("[]x]", "]", true);
    try expectMatch("[a-]", "-", true);
    try expectMatch("\\D", "1\u{663}", false);
    try expectMatch("[\\D]", "1x", true);
    try expectMatch("(a|)b", "b", true);
    try expectMatch("(a*)*b", "aaab", true);
    try expectMatch("x+?y", "xxy", true);
    try expectMatch("\\.", "a", false);
    try expectMatch("[^x]", "\xff", false); // Not UTF-8: no class matches it.
}

test "unsupported and invalid patterns fail to compile" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "a{2}", "\\w", "(?i)a", "[[:alpha:]]", "\\p{L}", "^*" }) |pattern| {
        try std.testing.expectError(error.Unsupported, Regex.compile(gpa, pattern));
    }
    for ([_][]const u8{ "(a", "a)", "[a", "*a", "[z-a]", "\\" }) |pattern| {
        try std.testing.expectError(error.InvalidPattern, Regex.compile(gpa, pattern));
    }
}
