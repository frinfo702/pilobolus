//! Regular expressions with the semantics of Rust's `regex::bytes::Regex` (Unicode on):
//! leftmost-first matches, as a backtracking engine would report them, found in time linear
//! in the text by simulating the program's threads in priority order (a Pike VM).
//!
//! The text is bytes. It is read a character at a time; bytes that are not UTF-8 read as a
//! one-byte character that no class, literal or `.` matches, as in Rust, where a Unicode
//! class only matches UTF-8. Searches may start at any byte offset (`findIter` restarts one
//! byte after an empty match, as Rust does).

const std = @import("std");
const Allocator = std.mem.Allocator;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const syntax = @import("syntax.zig");
const ranges = @import("ranges.zig");
const Range = ranges.Range;
pub const Hir = syntax.Hir;
pub const Look = syntax.Look;
pub const Options = syntax.Options;

pub const Error = syntax.Error || error{TooBig};

/// A decoding of something that is not UTF-8.
const invalid: u21 = std.math.maxInt(u21);

/// Programs larger than this do not compile (Rust has a size limit too, set differently).
const max_insts = 1 << 21;

const Inst = union(enum) {
    char: u21,
    class: []const Range,
    /// Continue at both, the first with priority.
    split: [2]u32,
    jmp: u32,
    look: Look,
    match,
};

pub const Match = struct {
    start: usize,
    end: usize,

    pub fn isEmpty(m: Match) bool {
        return m.start == m.end;
    }
};

pub const Regex = struct {
    arena: std.heap.ArenaAllocator,
    insts: []const Inst,
    /// The pattern's text when it is one plain, case-sensitive string: searched directly.
    literal: ?[]const u8,

    pub fn compile(gpa: Allocator, pattern: []const u8, opts: Options) Error!Regex {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const hir = try syntax.parse(a, pattern, opts);
        var c: Compiler = .{ .arena = a };
        try c.emit(hir);
        try c.push(.match);
        // Everything allocated before the arena is copied out.
        const literal = plainLiteral(a, hir);
        return .{ .arena = arena, .insts = c.insts.items, .literal = literal };
    }

    pub fn deinit(r: *Regex) void {
        r.arena.deinit();
    }

    /// Whether the pattern matches anywhere in `text`.
    pub fn isMatch(r: *const Regex, scratch: *Scratch, text: []const u8) bool {
        return r.find(scratch, text, 0) != null;
    }

    /// The leftmost-first match starting at or after `start`, with the text before `start`
    /// still seen by the assertions.
    pub fn find(r: *const Regex, scratch: *Scratch, text: []const u8, start: usize) ?Match {
        if (r.literal) |lit| {
            const at = std.mem.indexOfPos(u8, text, start, lit) orelse return null;
            return .{ .start = at, .end = at + lit.len };
        }
        scratch.prepare(r.insts.len);
        var cur: *ThreadList = &scratch.lists[0];
        var next: *ThreadList = &scratch.lists[1];
        cur.clear();
        var matched: ?Match = null;
        var pos = start;
        while (true) {
            // Unanchored: until something matches, a match may start here, behind every
            // thread already running.
            if (matched == null) r.addThread(scratch, cur, 0, pos, pos, text);
            if (cur.len() == 0 and matched != null) break;
            const cp, const len = if (pos < text.len) decode(text[pos..]) else .{ invalid, 0 };
            next.clear();
            for (cur.pcs.items, cur.starts.items) |pc, thread_start| {
                const ok = switch (r.insts[pc]) {
                    .match => {
                        matched = .{ .start = thread_start, .end = pos };
                        // Every thread after this one has lower priority.
                        break;
                    },
                    .char => |want| cp == want,
                    .class => |rs| cp != invalid and ranges.containsIn(rs, cp),
                    else => unreachable,
                };
                if (ok and pos < text.len) r.addThread(scratch, next, pc + 1, pos + len, thread_start, text);
            }
            if (pos >= text.len) break;
            // A search over bytes may start a match at any byte, inside characters too, but
            // nothing is ever found there first: inside a character no character can be
            // consumed (the rest of it is not UTF-8) and no assertion holds, so a match there
            // is empty and assertion-free, and the same one already matched at the character's
            // start. `findIter` does reach inside characters, a byte past an empty match.
            pos += len;
            std.mem.swap(*ThreadList, &cur, &next);
        }
        return matched;
    }

    /// Adds `pc` and what it reaches without consuming text at `pos` to `list`, in priority
    /// order, keeping the instructions that consume a character or match.
    fn addThread(r: *const Regex, scratch: *Scratch, list: *ThreadList, pc: u32, pos: usize, start: usize, text: []const u8) void {
        const stack = &scratch.stack;
        stack.clearRetainingCapacity();
        stack.appendAssumeCapacity(pc);
        while (stack.pop()) |at| {
            if (list.seen.isSet(at)) continue;
            list.seen.set(at);
            switch (r.insts[at]) {
                .jmp => |to| stack.appendAssumeCapacity(to),
                // The second first, so that the first is explored first.
                .split => |to| stack.appendSliceAssumeCapacity(&.{ to[1], to[0] }),
                .look => |l| if (holds(l, text, pos)) stack.appendAssumeCapacity(at + 1),
                .char, .class, .match => {
                    list.pcs.appendAssumeCapacity(at);
                    list.starts.appendAssumeCapacity(start);
                },
            }
        }
    }

    /// Successive non-overlapping matches, as `Regex::find_iter`.
    pub fn findIter(r: *const Regex, scratch: *Scratch, text: []const u8) Iterator {
        return .{ .re = r, .scratch = scratch, .text = text };
    }

    pub const Iterator = struct {
        re: *const Regex,
        scratch: *Scratch,
        text: []const u8,
        start: usize = 0,
        last_end: ?usize = null,
        done: bool = false,

        pub fn next(it: *Iterator) ?Match {
            if (it.done or it.start > it.text.len) return null;
            var m = it.re.find(it.scratch, it.text, it.start) orelse return it.stop();
            // An empty match right where the last one ended is skipped: search again a byte on.
            if (m.isEmpty() and it.last_end == m.end) {
                if (it.start + 1 > it.text.len) return it.stop();
                m = it.re.find(it.scratch, it.text, it.start + 1) orelse return it.stop();
            }
            it.start = m.end;
            it.last_end = m.end;
            return m;
        }

        fn stop(it: *Iterator) ?Match {
            it.done = true;
            return null;
        }
    };
};

fn holds(l: Look, text: []const u8, pos: usize) bool {
    return switch (l) {
        .start_text => pos == 0,
        .end_text => pos == text.len,
        .start_line => pos == 0 or text[pos - 1] == '\n',
        .end_line => pos == text.len or text[pos] == '\n',
        // As regex-automata decides them: a side that is not UTF-8 is not a word character,
        // and the assertions that could hold inside a character (`\B` and the halves) do not
        // hold next to one.
        .word, .word_start, .word_end => {
            const before = pos > 0 and ranges.isWordChar(decodeLast(text[0..pos]));
            const after = pos < text.len and ranges.isWordChar(decode(text[pos..])[0]);
            return switch (l) {
                .word => before != after,
                .word_start => !before and after,
                .word_end => before and !after,
                else => unreachable,
            };
        },
        .not_word => {
            const before = if (pos > 0) wordChar(decodeLast(text[0..pos])) orelse return false else false;
            const after = if (pos < text.len) wordChar(decode(text[pos..])[0]) orelse return false else false;
            return before == after;
        },
        .word_start_half => pos == 0 or !(wordChar(decodeLast(text[0..pos])) orelse return false),
        .word_end_half => pos == text.len or !(wordChar(decode(text[pos..])[0]) orelse return false),
    };
}

/// Whether a decoded character is a word character, null when it is not UTF-8.
fn wordChar(c: u21) ?bool {
    return if (c == invalid) null else ranges.isWordChar(c);
}

/// The plain string a pattern is, when it is nothing else.
fn plainLiteral(arena: Allocator, hir: Hir) ?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const items: []const Hir = switch (hir) {
        .empty => &.{},
        .literal => (&hir)[0..1],
        .concat => |items| items,
        else => return null,
    };
    for (items) |h| {
        if (h != .literal) return null;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(h.literal, &buf) catch unreachable;
        out.appendSlice(arena, buf[0..n]) catch oom();
    }
    return out.items;
}

const Compiler = struct {
    arena: Allocator,
    insts: std.ArrayList(Inst) = .empty,

    fn push(c: *Compiler, inst: Inst) Error!void {
        if (c.insts.items.len >= max_insts) return error.TooBig;
        c.insts.append(c.arena, inst) catch oom();
    }

    fn here(c: *const Compiler) u32 {
        return @intCast(c.insts.items.len);
    }

    fn emit(c: *Compiler, hir: Hir) Error!void {
        switch (hir) {
            .empty => {},
            .literal => |ch| try c.push(.{ .char = ch }),
            .class => |rs| try c.push(.{ .class = rs }),
            .look => |l| try c.push(.{ .look = l }),
            .concat => |items| for (items) |item| try c.emit(item),
            .alt => |branches| {
                // split L1, next; L1: a; jmp end; next: split L2, next'; ...; last branch.
                var jumps: std.ArrayList(u32) = .empty;
                for (branches, 0..) |branch, i| {
                    if (i + 1 < branches.len) {
                        const split = c.here();
                        try c.push(.{ .split = .{ split + 1, 0 } });
                        try c.emit(branch);
                        jumps.append(c.arena, c.here()) catch oom();
                        try c.push(.{ .jmp = 0 });
                        c.insts.items[split].split[1] = c.here();
                    } else try c.emit(branch);
                }
                for (jumps.items) |j| c.insts.items[j].jmp = c.here();
            },
            .repeat => |r| {
                for (0..r.min) |_| try c.emit(r.sub.*);
                if (r.max) |max| {
                    // `(e(e(e)?)?)?`: each optional copy may be skipped, which skips the rest.
                    var exits: std.ArrayList(u32) = .empty;
                    for (r.min..max) |_| {
                        exits.append(c.arena, c.here()) catch oom();
                        try c.push(.{ .split = .{ 0, 0 } });
                        try c.emit(r.sub.*);
                    }
                    const end = c.here();
                    for (exits.items) |s| c.insts.items[s].split = c.order(r.greedy, s + 1, end);
                } else {
                    // L: split body, out; body; jmp L; out:
                    const split = c.here();
                    try c.push(.{ .split = .{ 0, 0 } });
                    try c.emit(r.sub.*);
                    try c.push(.{ .jmp = split });
                    c.insts.items[split].split = c.order(r.greedy, split + 1, c.here());
                }
            },
        }
    }

    fn order(_: *const Compiler, greedy: bool, body: u32, out: u32) [2]u32 {
        return if (greedy) .{ body, out } else .{ out, body };
    }
};

/// Memory a search works in, grown to the largest program it has run. One per thread.
pub const Scratch = struct {
    gpa: Allocator,
    /// The current and next threads.
    lists: [2]ThreadList = .{ .{}, .{} },
    stack: std.ArrayList(u32) = .empty,

    pub fn init(gpa: Allocator) Scratch {
        return .{ .gpa = gpa };
    }

    pub fn deinit(s: *Scratch) void {
        for (&s.lists) |*l| {
            l.pcs.deinit(s.gpa);
            l.starts.deinit(s.gpa);
            l.seen.deinit(s.gpa);
        }
        s.stack.deinit(s.gpa);
    }

    fn prepare(s: *Scratch, insts: usize) void {
        for (&s.lists) |*l| {
            l.pcs.ensureTotalCapacity(s.gpa, insts) catch oom();
            l.starts.ensureTotalCapacity(s.gpa, insts) catch oom();
            if (l.seen.bit_length < insts) l.seen.resize(s.gpa, insts, false) catch oom();
        }
        // Each instruction pushes at most two others.
        s.stack.ensureTotalCapacity(s.gpa, 2 * insts + 1) catch oom();
    }
};

const ThreadList = struct {
    pcs: std.ArrayList(u32) = .empty,
    /// Where each thread's match started.
    starts: std.ArrayList(usize) = .empty,
    seen: std.DynamicBitSetUnmanaged = .{},

    fn len(l: *const ThreadList) usize {
        return l.pcs.items.len;
    }

    fn clear(l: *ThreadList) void {
        l.pcs.clearRetainingCapacity();
        l.starts.clearRetainingCapacity();
        l.seen.unsetAll();
    }
};

/// `pattern` with the regex syntax characters escaped (`regex::escape`), from `gpa`.
pub fn escape(gpa: Allocator, pattern: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    for (pattern) |c| {
        if (std.mem.indexOfScalar(u8, "\\.+*?()|[]{}^$#&-~", c) != null) out.append(gpa, '\\') catch oom();
        out.append(gpa, c) catch oom();
    }
    return out.toOwnedSlice(gpa) catch oom();
}

/// Smart case: whether `pattern` has no upper-case letter of its own, so a search for it
/// should ignore case. A letter after a backslash (`\S`, `\W`, `\P{…}`) is syntax, not text.
pub fn wantsCaseInsensitive(pattern: []const u8) bool {
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) {
        if (pattern[i] == '\\') {
            i += 1;
            continue;
        }
        if (std.ascii.isUpper(pattern[i])) return false;
    }
    return true;
}

/// The character at the start of `bytes` and its length; `invalid` and 1 when it is not
/// UTF-8.
pub fn decode(bytes: []const u8) struct { u21, usize } {
    const len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return .{ invalid, 1 };
    if (len > bytes.len) return .{ invalid, 1 };
    const cp = std.unicode.utf8Decode(bytes[0..len]) catch return .{ invalid, 1 };
    return .{ cp, len };
}

/// The character before the end of `bytes`, as regex-automata's `utf8::decode_last` finds
/// it: the one starting at the last of the final four bytes that is not a continuation byte,
/// whether or not it reaches the end (`invalid` when it is not UTF-8).
fn decodeLast(bytes: []const u8) u21 {
    var i = bytes.len - 1;
    const floor = bytes.len -| 4;
    while (i > floor and bytes[i] & 0xC0 == 0x80) i -= 1;
    return decode(bytes[i..])[0];
}

const t = std.testing;

fn expectFinds(pattern: []const u8, opts: Options, text: []const u8, want: []const [2]usize) !void {
    var r = try Regex.compile(t.allocator, pattern, opts);
    defer r.deinit();
    var scratch: Scratch = .init(t.allocator);
    defer scratch.deinit();
    var got: std.ArrayList([2]usize) = .empty;
    defer got.deinit(t.allocator);
    var it = r.findIter(&scratch, text);
    while (it.next()) |m| try got.append(t.allocator, .{ m.start, m.end });
    t.expectEqualSlices([2]usize, want, got.items) catch |e| {
        std.debug.print("pattern {s} on \"{s}\"\n", .{ pattern, text });
        return e;
    };
}

test "leftmost-first matches" {
    try expectFinds("a|ab", .{}, "ab", &.{.{ 0, 1 }});
    try expectFinds("ab|a", .{}, "ab", &.{.{ 0, 2 }});
    try expectFinds("a+", .{}, "baaab", &.{.{ 1, 4 }});
    try expectFinds("a+?", .{}, "baaab", &.{ .{ 1, 2 }, .{ 2, 3 }, .{ 3, 4 } });
    try expectFinds("a*", .{}, "ab", &.{ .{ 0, 1 }, .{ 2, 2 } });
    try expectFinds("", .{}, "é", &.{ .{ 0, 0 }, .{ 1, 1 }, .{ 2, 2 } });
    // Nothing but empty matches inside a character, and not `\B` there.
    try expectFinds("\\B", .{}, "é", &.{});
    try expectFinds("b*", .{}, "é", &.{ .{ 0, 0 }, .{ 1, 1 }, .{ 2, 2 } });
    try expectFinds("é|\\B", .{}, "é", &.{.{ 0, 2 }});
    // `decode_last` sees `a` before a stray continuation byte.
    try expectFinds("\\b", .{}, "a\x80", &.{ .{ 0, 0 }, .{ 1, 1 }, .{ 2, 2 } });
    try expectFinds("\\b{start-half}", .{}, "\x80a\xc3", &.{.{ 0, 0 }});
    // A four-byte word character.
    try expectFinds("\\b", .{}, "\u{1D7CE}", &.{ .{ 0, 0 }, .{ 4, 4 } });
    try expectFinds("x{2,3}", .{}, "xxxxxxx", &.{ .{ 0, 3 }, .{ 3, 6 } });
    try expectFinds("x{2,3}?", .{}, "xxxxx", &.{ .{ 0, 2 }, .{ 2, 4 } });
    try expectFinds("^a", .{ .multi_line = true }, "a\na", &.{ .{ 0, 1 }, .{ 2, 3 } });
    try expectFinds("^a", .{}, "a\na", &.{.{ 0, 1 }});
    try expectFinds("a$", .{ .multi_line = true }, "a\na", &.{ .{ 0, 1 }, .{ 2, 3 } });
    try expectFinds("\\bfoo\\b", .{}, "foo foobar (foo)", &.{ .{ 0, 3 }, .{ 12, 15 } });
    try expectFinds("k", .{ .case_insensitive = true }, "kK\u{212A}", &.{ .{ 0, 1 }, .{ 1, 2 }, .{ 2, 5 } });
    try expectFinds("[^a]", .{}, "a\xffb", &.{.{ 2, 3 }});
    try expectFinds("parse_config", .{}, "x parse_config parse_config", &.{ .{ 2, 14 }, .{ 15, 27 } });
}
