//! The interned symbol names, searchable by exact, prefix and fuzzy match. Port of
//! `crates/editor_index/src/names.rs`.
//!
//! Every name a definition or reference uses gets a numeric id (stored in SQLite's `names`
//! table). This table keeps them in memory, sorted case-insensitively, with a 64-bit mask of
//! the characters each one contains. A fuzzy search drops every name whose mask lacks a
//! character of the query before it looks at the name itself.
//!
//! Names are added to a small unsorted delta and merged into the sorted base in batches.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Order = std.math.Order;
const oom = @import("../sum_tree/sum_tree.zig").oom;

/// How a name query matches.
pub const MatchMode = enum { exact, prefix, fuzzy };

const Entry = struct {
    off: u32,
    id: u32,
    len: u16,
};

const Base = struct {
    arena: std.ArrayList(u8) = .empty,
    /// Sorted by (ASCII-lowercased name, name).
    entries: std.ArrayList(Entry) = .empty,
    masks: std.ArrayList(u64) = .empty,
    /// Open-addressing hash of the exact names: `entries` index + 1 per slot, 0 when empty.
    slots: []u32 = &.{},

    fn deinit(b: *Base, gpa: Allocator) void {
        b.arena.deinit(gpa);
        b.entries.deinit(gpa);
        b.masks.deinit(gpa);
        gpa.free(b.slots);
    }

    fn name(b: *const Base, e: Entry) []const u8 {
        return b.arena.items[e.off..][0..e.len];
    }

    /// Fills `slots` for the current entries.
    fn index(b: *Base, gpa: Allocator) void {
        const cap = @max(std.math.ceilPowerOfTwoAssert(usize, @max(b.entries.items.len * 2, 1)), 16);
        gpa.free(b.slots);
        b.slots = gpa.alloc(u32, cap) catch oom();
        @memset(b.slots, 0);
        const mask = cap - 1;
        for (b.entries.items, 0..) |e, i| {
            var at: usize = @truncate(nameHash(b.name(e)) & mask);
            while (b.slots[at] != 0) at = (at + 1) & mask;
            b.slots[at] = @intCast(i + 1);
        }
    }

    fn find(b: *const Base, n: []const u8) ?u32 {
        if (b.slots.len == 0) return null;
        const mask = b.slots.len - 1;
        var at: usize = @truncate(nameHash(n) & mask);
        while (true) : (at = (at + 1) & mask) {
            const slot = b.slots[at];
            if (slot == 0) return null;
            const e = b.entries.items[slot - 1];
            if (std.mem.eql(u8, b.name(e), n)) return e.id;
        }
    }

    fn push(b: *Base, gpa: Allocator, n: []const u8, id: u32) void {
        b.entries.append(gpa, .{
            .off = @intCast(b.arena.items.len),
            .id = id,
            .len = @intCast(@min(n.len, std.math.maxInt(u16))),
        }) catch oom();
        b.arena.appendSlice(gpa, n) catch oom();
    }
};

fn nameHash(n: []const u8) u64 {
    return std.hash.Wyhash.hash(0, n);
}

/// Merge the delta into the sorted base once it holds this many names.
pub const delta_limit = 1 << 16;

/// One name a search found, with its score (higher is better).
pub const NameHit = struct {
    id: u32,
    name: []const u8,
    score: i64,
};

fn charBit(b: u8) u64 {
    const c = std.ascii.toLower(b);
    return switch (c) {
        'a'...'z' => @as(u64, 1) << @intCast(c - 'a'),
        '0'...'9' => @as(u64, 1) << @intCast(26 + c - '0'),
        '_' => 1 << 36,
        '-' => 1 << 37,
        '.', ':' => 1 << 38,
        0x80...0xff => 1 << 39,
        else => 1 << 40,
    };
}

fn maskOf(s: []const u8) u64 {
    var m: u64 = 0;
    for (s) |b| m |= charBit(b);
    return m;
}

fn cmpLower(a: []const u8, b: []const u8) Order {
    for (a[0..@min(a.len, b.len)], b[0..@min(a.len, b.len)]) |x, y| {
        const lx = std.ascii.toLower(x);
        const ly = std.ascii.toLower(y);
        if (lx != ly) return std.math.order(lx, ly);
    }
    return std.math.order(a.len, b.len);
}

fn cmpEntry(a: []const u8, b: []const u8) Order {
    const o = cmpLower(a, b);
    return if (o != .eq) o else std.mem.order(u8, a, b);
}

fn startsWithLower(n: []const u8, prefix_lower: []const u8) bool {
    if (n.len < prefix_lower.len) return false;
    for (n[0..prefix_lower.len], prefix_lower) |a, b| if (std.ascii.toLower(a) != b) return false;
    return true;
}

/// Scores `name` as a fuzzy match for `query_lower` (already lowercased): every query
/// character must appear in order. Rewards matches at word starts (after `_`, `.`, `:`, `-`
/// or `/`, or at a lower-to-upper case change) and runs of consecutive matches; penalizes
/// gaps and extra length.
pub fn fuzzyScore(n: []const u8, query_lower: []const u8) ?i64 {
    if (query_lower.len == 0) return 0;
    var score: i64 = 0;
    var qi: usize = 0;
    var prev_match: ?usize = null;
    for (n, 0..) |c, i| {
        if (qi == query_lower.len) break;
        if (std.ascii.toLower(c) != query_lower[qi]) continue;
        const at_word_start = i == 0 or switch (n[i - 1]) {
            '_', '.', ':', '-', '/' => true,
            else => std.ascii.isLower(n[i - 1]) and std.ascii.isUpper(c),
        };
        score += 10;
        if (at_word_start) score += 15;
        if (prev_match) |p| {
            if (p + 1 == i) score += 12 else score -= @intCast(@min(i - p - 1, 8));
        } else score -= @intCast(@min(i, 10));
        prev_match = i;
        qi += 1;
    }
    if (qi != query_lower.len) return null;
    return score - @divTrunc(@as(i64, @intCast(n.len -| query_lower.len)), 2);
}

fn isCaseSubsequence(n: []const u8, q: []const u8) bool {
    var i: usize = 0;
    for (q) |c| {
        while (i < n.len and n[i] != c) i += 1;
        if (i == n.len) return false;
        i += 1;
    }
    return true;
}

/// Builds a `NameTable` from names streamed in any order, straight into its arena.
pub const Builder = struct {
    gpa: Allocator,
    base: Base = .{},
    max_id: u32 = 0,

    pub fn init(gpa: Allocator) Builder {
        return .{ .gpa = gpa };
    }

    pub fn push(b: *Builder, id: u32, n: []const u8) void {
        b.max_id = @max(b.max_id, id);
        b.base.push(b.gpa, n, id);
    }

    pub fn finish(b: *Builder) NameTable {
        const base = &b.base;
        std.mem.sortUnstable(Entry, base.entries.items, base, struct {
            fn lessThan(ctx: *const Base, x: Entry, y: Entry) bool {
                return cmpEntry(ctx.name(x), ctx.name(y)) == .lt;
            }
        }.lessThan);
        base.masks.ensureTotalCapacityPrecise(b.gpa, base.entries.items.len) catch oom();
        for (base.entries.items) |e| base.masks.appendAssumeCapacity(maskOf(base.name(e)));
        base.index(b.gpa);
        const t: NameTable = .{ .gpa = b.gpa, .base = b.base, .max_id = b.max_id };
        b.base = .{};
        return t;
    }
};

const DeltaName = struct { name: []const u8, id: u32 };

/// The in-memory name table.
pub const NameTable = struct {
    gpa: Allocator,
    base: Base = .{},
    /// Names in insertion order, owned.
    delta: std.ArrayList(DeltaName) = .empty,
    delta_index: std.StringHashMapUnmanaged(u32) = .empty,
    max_id: u32 = 0,

    pub fn init(gpa: Allocator) NameTable {
        return .{ .gpa = gpa };
    }

    pub fn deinit(t: *NameTable) void {
        t.base.deinit(t.gpa);
        for (t.delta.items) |d| t.gpa.free(d.name);
        t.delta.deinit(t.gpa);
        t.delta_index.deinit(t.gpa);
    }

    pub fn len(t: *const NameTable) usize {
        return t.base.entries.items.len + t.delta.items.len;
    }

    /// The id of exactly `name`, if interned.
    pub fn get(t: *const NameTable, n: []const u8) ?u32 {
        if (t.delta_index.get(n)) |id| return id;
        return t.base.find(n);
    }

    /// Adds `name` under `id` and returns `id`, or, if `name` is already interned, keeps it
    /// and returns its id: a name never has two ids, before or after `compact`.
    pub fn insert(t: *NameTable, n: []const u8, id: u32) u32 {
        if (t.get(n)) |existing| return existing;
        t.max_id = @max(t.max_id, id);
        const owned = t.gpa.dupe(u8, n) catch oom();
        t.delta.append(t.gpa, .{ .name = owned, .id = id }) catch oom();
        t.delta_index.put(t.gpa, owned, id) catch oom();
        if (t.delta.items.len >= delta_limit) t.compact();
        return id;
    }

    /// Merges the delta into the sorted base.
    pub fn compact(t: *NameTable) void {
        if (t.delta.items.len == 0) return;
        const gpa = t.gpa;
        var delta = t.delta;
        t.delta = .empty;
        defer {
            for (delta.items) |d| gpa.free(d.name);
            delta.deinit(gpa);
        }
        t.delta_index.clearRetainingCapacity();
        std.mem.sortUnstable(DeltaName, delta.items, {}, struct {
            fn lessThan(_: void, a: DeltaName, b: DeltaName) bool {
                return cmpEntry(a.name, b.name) == .lt;
            }
        }.lessThan);
        var old = t.base;
        defer old.deinit(gpa);
        var extra: usize = 0;
        for (delta.items) |d| extra += d.name.len;
        var base: Base = .{};
        base.arena.ensureTotalCapacityPrecise(gpa, old.arena.items.len + extra) catch oom();
        const total = old.entries.items.len + delta.items.len;
        base.entries.ensureTotalCapacityPrecise(gpa, total) catch oom();
        base.masks.ensureTotalCapacityPrecise(gpa, total) catch oom();
        var i: usize = 0;
        var j: usize = 0;
        while (i < old.entries.items.len or j < delta.items.len) {
            const take_old = i < old.entries.items.len and
                (j == delta.items.len or cmpEntry(old.name(old.entries.items[i]), delta.items[j].name) != .gt);
            if (take_old) {
                const e = old.entries.items[i];
                base.push(gpa, old.name(e), e.id);
                base.masks.appendAssumeCapacity(old.masks.items[i]);
                i += 1;
            } else {
                const d = delta.items[j];
                base.push(gpa, d.name, d.id);
                base.masks.appendAssumeCapacity(maskOf(d.name));
                j += 1;
            }
        }
        base.index(gpa);
        t.base = base;
    }

    /// Up to `limit` names matching `query`, best first. The names point into the table
    /// (valid until it next changes); the list is allocated in `gpa`.
    pub fn search(t: *const NameTable, gpa: Allocator, query: []const u8, mode: MatchMode, case_sensitive: bool, limit: usize) []NameHit {
        if (limit == 0 or query.len == 0) return &.{};
        const q_lower = gpa.alloc(u8, query.len) catch oom();
        defer gpa.free(q_lower);
        _ = std.ascii.lowerString(q_lower, query);
        const base = &t.base;
        var hits: std.ArrayList(NameHit) = .empty;
        const Score = struct {
            fn bonus(n: []const u8, q: []const u8) i64 {
                return if (std.mem.startsWith(u8, n, q)) 5 else 0;
            }
            fn keep(m: MatchMode, n: []const u8, ql: []const u8) bool {
                return switch (m) {
                    .exact => cmpLower(n, ql) == .eq,
                    else => startsWithLower(n, ql),
                };
            }
            fn named(n: []const u8, q: []const u8) i64 {
                return 1000 - @as(i64, @intCast(n.len - q.len)) + bonus(n, q);
            }
        };
        switch (mode) {
            .exact, .prefix => {
                const entries = base.entries.items;
                const lo = std.sort.partitionPoint(Entry, entries, PartitionCtx{ .base = base, .q = q_lower }, PartitionCtx.below);
                // Prefix ranges can be huge ("a"); rank the first stretch by length.
                const cap = if (mode == .exact) entries.len else @max(limit, 64) *| 64;
                for (entries[lo..][0..@min(cap, entries.len - lo)]) |e| {
                    const n = base.name(e);
                    if (!Score.keep(mode, n, q_lower)) break;
                    if (case_sensitive and !std.mem.startsWith(u8, n, query)) continue;
                    hits.append(gpa, .{ .id = e.id, .name = n, .score = Score.named(n, query) }) catch oom();
                }
                for (t.delta.items) |d| {
                    if (Score.keep(mode, d.name, q_lower) and (!case_sensitive or std.mem.startsWith(u8, d.name, query)))
                        hits.append(gpa, .{ .id = d.id, .name = d.name, .score = Score.named(d.name, query) }) catch oom();
                }
            },
            .fuzzy => {
                const q_mask = maskOf(q_lower);
                var scored: std.ArrayList(Scored) = .empty;
                defer scored.deinit(gpa);
                for (base.masks.items, base.entries.items, 0..) |m, e, idx| {
                    if (m & q_mask != q_mask) continue;
                    const n = base.name(e);
                    if (case_sensitive and !isCaseSubsequence(n, query)) continue;
                    const s = fuzzyScore(n, q_lower) orelse continue;
                    scored.append(gpa, .{ .idx = idx, .score = s + Score.bonus(n, query) }) catch oom();
                }
                // The final order (best score, then name) decides ties at the limit too.
                std.mem.sortUnstable(Scored, scored.items, base, Scored.better);
                for (scored.items[0..@min(limit, scored.items.len)]) |s| {
                    const e = base.entries.items[s.idx];
                    hits.append(gpa, .{ .id = e.id, .name = base.name(e), .score = s.score }) catch oom();
                }
                for (t.delta.items) |d| {
                    if (maskOf(d.name) & q_mask != q_mask or (case_sensitive and !isCaseSubsequence(d.name, query))) continue;
                    const s = fuzzyScore(d.name, q_lower) orelse continue;
                    hits.append(gpa, .{ .id = d.id, .name = d.name, .score = s + Score.bonus(d.name, query) }) catch oom();
                }
            },
        }
        std.mem.sort(NameHit, hits.items, {}, hitBetter);
        hits.shrinkRetainingCapacity(@min(limit, hits.items.len));
        return hits.toOwnedSlice(gpa) catch oom();
    }

    const PartitionCtx = struct {
        base: *const Base,
        q: []const u8,
        fn below(c: PartitionCtx, e: Entry) bool {
            return cmpLower(c.base.name(e), c.q) == .lt;
        }
    };

    const Scored = struct {
        idx: usize,
        score: i64,
        fn better(base: *const Base, a: Scored, b: Scored) bool {
            if (a.score != b.score) return a.score > b.score;
            return std.mem.order(u8, base.name(base.entries.items[a.idx]), base.name(base.entries.items[b.idx])) == .lt;
        }
    };
};

fn hitBetter(_: void, a: NameHit, b: NameHit) bool {
    if (a.score != b.score) return a.score > b.score;
    return std.mem.order(u8, a.name, b.name) == .lt;
}

const testing = std.testing;

fn fromNames(names: []const []const u8) NameTable {
    var b: Builder = .init(testing.allocator);
    for (names, 1..) |n, i| b.push(@intCast(i), n);
    return b.finish();
}

fn hitNames(hits: []const NameHit) ![]const []const u8 {
    const out = try testing.allocator.alloc([]const u8, hits.len);
    for (hits, out) |h, *o| o.* = h.name;
    return out;
}

fn expectSearch(t: *const NameTable, query: []const u8, mode: MatchMode, case_sensitive: bool, limit: usize, want: []const []const u8) !void {
    const hits = t.search(testing.allocator, query, mode, case_sensitive, limit);
    defer testing.allocator.free(hits);
    const got = try hitNames(hits);
    defer testing.allocator.free(got);
    try testing.expectEqualDeep(want, got);
}

test "get finds exact names in the base and the delta" {
    const gpa = testing.allocator;
    var b: Builder = .init(gpa);
    for (0..3000) |i| {
        var buf: [16]u8 = undefined;
        b.push(@intCast(i + 1), try std.fmt.bufPrint(&buf, "name_{d}", .{i}));
    }
    var t = b.finish();
    defer t.deinit();
    // Past delta_limit, so the delta is compacted into the base along the way.
    for (0..delta_limit + 500) |i| {
        var buf: [16]u8 = undefined;
        _ = t.insert(try std.fmt.bufPrint(&buf, "Added_{d}", .{i}), @intCast(10_000 + i));
    }
    for (0..3000) |i| {
        var buf: [16]u8 = undefined;
        try testing.expectEqual(@as(?u32, @intCast(i + 1)), t.get(try std.fmt.bufPrint(&buf, "name_{d}", .{i})));
    }
    try testing.expectEqual(10_007, t.get("Added_7"));
    var buf: [16]u8 = undefined;
    try testing.expectEqual(10_000 + delta_limit + 499, t.get(try std.fmt.bufPrint(&buf, "Added_{d}", .{delta_limit + 499})));
    try testing.expectEqual(null, t.get("added_7"));
    try testing.expectEqual(null, t.get("name_3000"));
    try testing.expectEqual(null, t.get(""));
}

test "a repeated insert keeps the first id" {
    var t = fromNames(&.{"in_base"});
    defer t.deinit();
    try testing.expectEqual(1, t.insert("in_base", 9));
    try testing.expectEqual(2, t.insert("in_delta", 2));
    try testing.expectEqual(2, t.insert("in_delta", 3));
    for (0..2) |_| {
        try testing.expectEqual(1, t.get("in_base"));
        try testing.expectEqual(2, t.get("in_delta"));
        try testing.expectEqual(2, t.len());
        t.compact();
    }
}

test "exact, prefix and fuzzy" {
    var t = fromNames(&.{ "parse_config", "ParseConfig", "parse", "Parser", "compare_files", "load_config", "p" });
    defer t.deinit();
    _ = t.insert("parse_args", 100);
    try testing.expectEqual(4, t.get("Parser"));
    try testing.expectEqual(100, t.get("parse_args"));
    try testing.expectEqual(null, t.get("nope"));
    try expectSearch(&t, "parse", .exact, false, 10, &.{"parse"});
    try expectSearch(&t, "PARSE", .exact, true, 10, &.{});
    try expectSearch(&t, "parse_", .prefix, false, 10, &.{ "parse_args", "parse_config" });
    const fuzzy = t.search(testing.allocator, "pcfg", .fuzzy, false, 10);
    defer testing.allocator.free(fuzzy);
    try testing.expectEqualStrings("ParseConfig", fuzzy[0].name);
    try testing.expectEqualStrings("parse_config", fuzzy[1].name);
    for (fuzzy) |h| try testing.expect(!std.mem.eql(u8, h.name, "compare_files"));
    try expectSearch(&t, "PC", .fuzzy, true, 10, &.{"ParseConfig"});
}

test "compaction keeps every name findable" {
    var t: NameTable = .init(testing.allocator);
    defer t.deinit();
    for (0..1000) |i| {
        var buf: [16]u8 = undefined;
        _ = t.insert(try std.fmt.bufPrint(&buf, "name_{d:0>4}", .{i}), @intCast(i + 1));
        if (i % 300 == 0) t.compact();
    }
    t.compact();
    for (0..1000) |i| {
        var buf: [16]u8 = undefined;
        try testing.expectEqual(@as(?u32, @intCast(i + 1)), t.get(try std.fmt.bufPrint(&buf, "name_{d:0>4}", .{i})));
    }
    const hits = t.search(testing.allocator, "name_09", .prefix, false, 1000);
    defer testing.allocator.free(hits);
    try testing.expectEqual(100, hits.len);
    try testing.expectEqual(1000, t.max_id);
}

test "fuzzy ties at the limit keep the first names" {
    var b: Builder = .init(testing.allocator);
    var i: u32 = 500;
    while (i > 0) {
        i -= 1;
        var buf: [8]u8 = undefined;
        b.push(i + 1, try std.fmt.bufPrint(&buf, "q{d:0>3}", .{i}));
    }
    var t = b.finish();
    defer t.deinit();
    for ([_]usize{ 1, 5, 37, 100 }) |limit| {
        const hits = t.search(testing.allocator, "q", .fuzzy, false, limit);
        defer testing.allocator.free(hits);
        try testing.expectEqual(limit, hits.len);
        for (hits, 0..) |h, k| {
            var buf: [8]u8 = undefined;
            try testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "q{d:0>3}", .{k}), h.name);
        }
    }
}

test "word starts beat scattered matches" {
    try testing.expect(fuzzyScore("get_user_name", "gun").? > fuzzyScore("debugging_unknown", "gun").?);
}
