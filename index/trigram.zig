//! Trigram extraction and the queries of searches. Port of `crates/editor_index/src/trigram.rs`.
//!
//! Trigrams are three consecutive bytes with ASCII letters folded to lowercase, so one index
//! serves case-sensitive and case-insensitive searches; candidates are always verified against
//! the text. Trigrams spanning a line break are not indexed: matches are verified per line.

const std = @import("std");
const Allocator = std.mem.Allocator;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const syntax = @import("../regex/syntax.zig");
const Hir = syntax.Hir;
const ranges = @import("../regex/ranges.zig");
const regex = @import("../regex/regex.zig");
const testdata = @import("../testdata.zig");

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

/// The files a match of `hir` could be in: sound (never excludes a file with a match) and as
/// selective as the literal strings `hir` requires allow. Port of `TrigramQuery::regex`, run
/// on the port's HIR, whose shape differs from regex-syntax's in places (literals are not
/// merged, alternations of characters stay alternations); the query can then differ too, but
/// it stays sound, and grep checks every candidate against the regex.
pub fn regexQuery(arena: Allocator, hir: Hir) Query {
    return analyze(arena, hir).query(arena);
}

/// Bound on the number of strings an exact set may hold before it is turned into a query.
const max_exact = 64;
/// Classes with more characters than this are treated as "any character".
const max_class_chars = 16;

const Info = struct {
    /// Every string the expression can match (ASCII-folded), when there are few of them.
    exact: ?[]const []const u8,
    /// What any match requires, beyond what `exact` already says.
    required: Query,

    const any: Info = .{ .exact = null, .required = .all };

    /// An exact set, sorted and distinct.
    fn of(set: [][]const u8) Info {
        std.mem.sortUnstable([]const u8, set, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lessThan);
        var n: usize = 0;
        for (set) |s| {
            if (n > 0 and std.mem.eql(u8, set[n - 1], s)) continue;
            set[n] = s;
            n += 1;
        }
        return .{ .exact = set[0..n], .required = .all };
    }

    fn query(info: Info, arena: Allocator) Query {
        const set = info.exact orelse return info.required;
        const alts = arena.alloc(Query, set.len) catch oom();
        for (alts, set) |*a, s| a.* = Query.ofTrigrams(arena, literalTrigrams(arena, s));
        return Query.andOf(arena, &.{ info.required, Query.orOf(arena, alts) });
    }

    fn isExact(info: Info) bool {
        return info.exact != null and info.required == .all;
    }
};

fn single(arena: Allocator, s: []const u8) Info {
    const set = arena.alloc([]const u8, 1) catch oom();
    set[0] = s;
    return Info.of(set);
}

/// A character's UTF-8 bytes, ASCII-folded.
fn folded(arena: Allocator, c: u21) ?[]const u8 {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(c, &buf) catch return null; // A surrogate: matches nothing.
    const out = arena.alloc(u8, n) catch oom();
    for (out, buf[0..n]) |*o, b| o.* = std.ascii.toLower(b);
    return out;
}

fn analyze(arena: Allocator, hir: Hir) Info {
    switch (hir) {
        .empty, .look => return single(arena, ""),
        .literal => |c| return single(arena, folded(arena, c).?),
        .class => |rs| return classInfo(arena, rs),
        .repeat => |r| {
            if (r.min == 0) return .any;
            const sub = analyze(arena, r.sub.*);
            if (r.max == 1) return sub;
            return .{ .exact = null, .required = sub.query(arena) };
        },
        .concat => |subs| {
            // `run` is the exact set of the current stretch of exact sub-expressions; `done`
            // collects what earlier stretches and non-exact parts require.
            var done: std.ArrayList(Query) = .empty;
            var run: ?[]const []const u8 = &.{""};
            var whole_is_exact = true;
            for (subs) |sub| {
                const info = analyze(arena, sub);
                if (info.required != .all) whole_is_exact = false;
                done.append(arena, info.required) catch oom();
                const acc = run orelse {
                    run = info.exact;
                    continue;
                };
                if (info.exact) |next| if (acc.len * next.len <= max_exact) {
                    const product = arena.alloc([]const u8, acc.len * next.len) catch oom();
                    var k: usize = 0;
                    for (acc) |a| for (next) |b| {
                        product[k] = std.mem.concat(arena, u8, &.{ a, b }) catch oom();
                        k += 1;
                    };
                    run = Info.of(product).exact;
                    continue;
                };
                whole_is_exact = false;
                done.append(arena, exactQuery(arena, acc)) catch oom();
                run = info.exact;
            }
            if (run) |set| {
                // Every part was exact and the product stayed small: keep it exact so an
                // enclosing concatenation can extend it.
                if (whole_is_exact) return .{ .exact = set, .required = .all };
                done.append(arena, exactQuery(arena, set)) catch oom();
            }
            return .{ .exact = null, .required = Query.andOf(arena, done.items) };
        },
        .alt => |subs| {
            const infos = arena.alloc(Info, subs.len) catch oom();
            var all_exact = true;
            var total: usize = 0;
            for (infos, subs) |*info, sub| {
                info.* = analyze(arena, sub);
                if (!info.isExact()) all_exact = false;
                if (info.exact) |e| total += e.len;
            }
            if (all_exact and total <= max_exact) {
                var set: std.ArrayList([]const u8) = .empty;
                for (infos) |info| set.appendSlice(arena, info.exact.?) catch oom();
                return Info.of(set.items);
            }
            const alts = arena.alloc(Query, infos.len) catch oom();
            for (alts, infos) |*a, info| a.* = info.query(arena);
            return .{ .exact = null, .required = Query.orOf(arena, alts) };
        },
    }
}

fn exactQuery(arena: Allocator, set: []const []const u8) Query {
    return (Info{ .exact = set, .required = .all }).query(arena);
}

/// The ASCII-folded strings of a small class, `any` for a large one.
fn classInfo(arena: Allocator, rs: []const ranges.Range) Info {
    var total: usize = 0;
    for (rs) |r| total += @as(usize, r[1]) - r[0] + 1;
    if (total > max_class_chars * 2) return .any;
    var set: std.ArrayList([]const u8) = .empty;
    for (rs) |r| {
        var c: u21 = r[0];
        while (true) : (c += 1) {
            if (folded(arena, c)) |s| set.append(arena, s) catch oom();
            if (c == r[1]) break;
        }
    }
    const info = Info.of(set.items);
    return if (info.exact.?.len <= max_class_chars) info else .any;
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

fn regexQueryOf(arena: Allocator, pattern: []const u8) !Query {
    return regexQuery(arena, try syntax.parse(arena, pattern, .{}));
}

fn allOf(arena: Allocator, comptime names: []const *const [3]u8) Query {
    const out = arena.alloc(Query, names.len) catch oom();
    inline for (out, names) |*o, n| o.* = .{ .tri = tri(n) };
    return .{ .@"and" = out };
}

test "regex queries keep required literals" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try t.expect((try regexQueryOf(arena, "foo.*")).eql(.{ .tri = tri("foo") }));
    try t.expect((try regexQueryOf(arena, "a*")).eql(.all));
    try t.expect((try regexQueryOf(arena, "(?i)Load")).eql(allOf(arena, &.{ "loa", "oad" })));
    try t.expect((try regexQueryOf(arena, "abc|xyz")).eql(.{ .@"or" = &.{ .{ .tri = tri("abc") }, .{ .tri = tri("xyz") } } }));
    // Concatenation across a large class: both sides still required.
    try t.expect((try regexQueryOf(arena, "load_\\w+_config")).eql(allOf(arena, &.{ "_co", "ad_", "con", "fig", "loa", "nfi", "oad", "onf" })));
    var digits: [10]Query = undefined;
    for (&digits, 0..) |*d, i| d.* = .{ .tri = tri(&.{ 'x', '0' + @as(u8, @intCast(i)), 'y' }) };
    try t.expect((try regexQueryOf(arena, "x[0-9]y")).eql(.{ .@"or" = &digits }));
    try t.expect((try regexQueryOf(arena, "(ab)+c")).eql(.all));
    // Repeated at least twice: what one copy requires.
    try t.expect((try regexQueryOf(arena, "(?:abcd){2,}")).eql(allOf(arena, &.{ "abc", "bcd" })));
    try t.expect((try regexQueryOf(arena, "")).eql(.all));
    try t.expect((try regexQueryOf(arena, "[^\\s\\S]abc")).eql(.all));
    // A single copy, and an assertion, keep the string exact.
    try t.expect((try regexQueryOf(arena, "ab(?:c){1}d")).eql(allOf(arena, &.{ "abc", "bcd" })));
    try t.expect((try regexQueryOf(arena, "ab\\Bcd")).eql(allOf(arena, &.{ "abc", "bcd" })));
    // Twenty characters fit the class bound but not the set bound: any character.
    try t.expect((try regexQueryOf(arena, "x[a-t]y")).eql(.all));
    // Cases fold before the set bound: one string, not 2^8.
    try t.expect((try regexQueryOf(arena, "(?i)abcdefgh")).eql(allOf(arena, &.{ "abc", "bcd", "cde", "def", "efg", "fgh" })));
}

/// Whether a file with these (sorted) trigrams passes `q`.
fn passes(q: Query, have: []const Trigram) bool {
    return switch (q) {
        .all => true,
        .tri => |x| std.sort.binarySearch(Trigram, have, x, struct {
            fn order(a: Trigram, b: Trigram) std.math.Order {
                return std.math.order(a, b);
            }
        }.order) != null,
        .@"and" => |qs| for (qs) |p| {
            if (!passes(p, have)) break false;
        } else true,
        .@"or" => |qs| for (qs) |p| {
            if (passes(p, have)) break true;
        } else false,
    };
}

// Soundness: no text a pattern of the regex fixture matches is excluded by the pattern's
// query. The texts are the fixture's and random ones the engine (checked against Rust by the
// fixture) matches.
test "regex queries never exclude a match" {
    const gpa = t.allocator;
    var scratch: Scratch = .init(gpa);
    defer scratch.deinit();
    var re_scratch: regex.Scratch = .init(gpa);
    defer re_scratch.deinit();
    var prng: std.Random.DefaultPrng = .init(0x7472_6967);
    const random = prng.random();
    const pieces = [_][]const u8{ "a", "b", "c", "x", "k", "K", "s", "1", "_", " ", "\n", "ab", "abc", "é", "\u{212A}", "ſ", "日", "\xff", "\u{1D7CE}" };
    var lines = testdata.lines(testdata.index_regex);
    var matched: usize = 0;
    var filtered: usize = 0;
    while (lines.next()) |line| {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const case = (try std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{})).object;
        if (!case.get("ok").?.bool) continue;
        const pattern = case.get("pattern").?.string;
        const o = case.get("opts").?.array.items;
        const opts: regex.Options = .{
            .case_insensitive = o[0].bool,
            .multi_line = o[1].bool,
            .dot_matches_new_line = o[2].bool,
            .swap_greed = o[3].bool,
            .ignore_whitespace = o[4].bool,
        };
        const q = regexQuery(arena, try syntax.parse(arena, pattern, opts));
        var re = try regex.Regex.compile(gpa, pattern, opts);
        defer re.deinit();
        var texts: std.ArrayList([]const u8) = .empty;
        for (case.get("texts").?.array.items) |pair| try texts.append(arena, switch (pair.array.items[0]) {
            .string => |str| str,
            else => |v| blk: {
                const bytes = try arena.alloc(u8, v.array.items.len);
                for (v.array.items, bytes) |b, *out| out.* = @intCast(b.integer);
                break :blk bytes;
            },
        });
        for (0..40) |_| {
            var text: std.ArrayList(u8) = .empty;
            for (0..random.uintLessThan(usize, 12)) |_| try text.appendSlice(arena, pieces[random.uintLessThan(usize, pieces.len)]);
            try texts.append(arena, text.items);
        }
        for (texts.items) |text| {
            if (!re.isMatch(&re_scratch, text)) continue;
            matched += 1;
            if (q != .all) filtered += 1;
            t.expect(passes(q, scratch.extract(text))) catch |e| {
                std.debug.print("pattern {s} excludes {any}\n", .{ pattern, text });
                return e;
            };
        }
    }
    try t.expect(matched > 10000);
}

// The same on patterns made of words, whose queries do require trigrams.
test "regex queries of words never exclude a match" {
    const gpa = t.allocator;
    var scratch: Scratch = .init(gpa);
    defer scratch.deinit();
    var re_scratch: regex.Scratch = .init(gpa);
    defer re_scratch.deinit();
    var prng: std.Random.DefaultPrng = .init(0x776f_7264);
    const random = prng.random();
    const tokens = [_][]const u8{
        "abc",  "foo",  "Load", "ab",  "c", "x",          "k",            "(?i)",  "[ab]",    "[a-d]",
        "\\w+", ".*",   "\\s",  "\\b", "|", "(?:abc|xy)", "(?:foo|load)", "a{2}",  "(?:ab)+", "(?:oo)?",
        "\\n",  "[^x]", "\\d",  "^",   "$", "(?:",        ")",            "x{2,}",
        "é",
        "日本",
    };
    const words = [_][]const u8{ "abc", "ab", "c", "foo", "FOO", "load", "LOAD", "x", "xy", "k", "K", "\n", " ", "a", "oo", "1", "é", "日本", "\u{212A}" };
    var matched: usize = 0;
    var filtered: usize = 0;
    for (0..3000) |_| {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var pattern: std.ArrayList(u8) = .empty;
        for (0..1 + random.uintLessThan(usize, 6)) |_| try pattern.appendSlice(arena, tokens[random.uintLessThan(usize, tokens.len)]);
        const opts: regex.Options = .{ .case_insensitive = random.boolean(), .multi_line = true };
        const hir = syntax.parse(arena, pattern.items, opts) catch continue;
        const q = regexQuery(arena, hir);
        var re = try regex.Regex.compile(gpa, pattern.items, opts);
        defer re.deinit();
        for (0..40) |_| {
            var text: std.ArrayList(u8) = .empty;
            for (0..random.uintLessThan(usize, 8)) |_| try text.appendSlice(arena, words[random.uintLessThan(usize, words.len)]);
            if (!re.isMatch(&re_scratch, text.items)) continue;
            matched += 1;
            if (q != .all) filtered += 1;
            t.expect(passes(q, scratch.extract(text.items))) catch |e| {
                std.debug.print("pattern {s} excludes \"{s}\"\n", .{ pattern.items, text.items });
                return e;
            };
        }
    }
    try t.expect(matched > 10000 and filtered > 1000);
}
