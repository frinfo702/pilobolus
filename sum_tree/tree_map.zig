//! Ported from zed-industries/zed@344bcda06a42124147911e689684d48a8853ef6b,
//! `crates/sum_tree/src/tree_map.rs` (vendored here as `crates/sum_tree`). Apache-2.0.
//!
//! An ordered map (and set) on a `SumTree`, cheap to clone. Keys are ordered by
//! `sum_tree.order`: integers, byte strings, or types that declare `order`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Order = std.math.Order;
const st = @import("sum_tree.zig");
const SumTree = st.SumTree;
const cloneValue = st.cloneValue;
const deinitValue = st.deinitValue;

pub fn TreeMap(comptime K: type, comptime V: type) type {
    return struct {
        tree: Tree,

        const Self = @This();

        pub const Entry = struct {
            key: K,
            value: V,

            pub const Summary = MapKey;
            pub const Key = MapKey;

            pub fn summary(e: *const Entry, gpa: Allocator, _: void) MapKey {
                return .{ .key = cloneValue(K, gpa, &e.key) };
            }

            pub fn sortKey(e: *const Entry) MapKey {
                // Keys are compared, never kept: share the entry's key instead of copying it.
                return .{ .key = e.key, .borrowed = true };
            }

            pub fn clone(e: *const Entry, gpa: Allocator) Entry {
                return .{ .key = cloneValue(K, gpa, &e.key), .value = cloneValue(V, gpa, &e.value) };
            }

            pub fn deinit(e: *Entry, gpa: Allocator) void {
                deinitValue(K, gpa, &e.key);
                deinitValue(V, gpa, &e.value);
            }
        };

        /// The greatest key in a subtree; null in an empty one.
        pub const MapKey = struct {
            key: ?K = null,
            /// Whether `key` belongs to someone else (a key made for comparing only).
            borrowed: bool = false,

            pub fn zero() MapKey {
                return .{};
            }

            pub fn addSummary(m: *MapKey, gpa: Allocator, other: *const MapKey, _: void) void {
                m.deinit(gpa);
                m.* = other.clone(gpa);
            }

            pub fn clone(m: *const MapKey, gpa: Allocator) MapKey {
                return .{ .key = if (m.key) |*k| cloneValue(K, gpa, k) else null };
            }

            pub fn deinit(m: *MapKey, gpa: Allocator) void {
                if (m.borrowed) return;
                if (m.key) |*k| deinitValue(K, gpa, k);
            }

            /// None first, as Rust's `Option`.
            pub fn order(a: MapKey, b: MapKey) Order {
                if (a.key == null or b.key == null) return std.math.order(@intFromBool(a.key != null), @intFromBool(b.key != null));
                return st.order(K, &a.key.?, &b.key.?);
            }
        };

        /// The key at the cursor, borrowed from the tree (Rust's `MapKeyRef`).
        const KeyRef = struct {
            pub const Value = ?*const K;
            pub fn zero() ?*const K {
                return null;
            }
            pub fn add(v: *?*const K, s: *const MapKey) void {
                v.* = if (s.key) |*k| k else null;
            }
        };

        const KeyRefTarget = struct {
            key: ?*const K,
            pub fn cmpSeek(t: *const KeyRefTarget, location: *const ?*const K) Order {
                return optionOrder(t.key, location.*);
            }
        };

        /// Seeks with a `MapSeekTarget`: a key, or a type declaring `cmpCursor(self, key)`.
        fn Adaptor(comptime Target: type) type {
            return struct {
                target: *const Target,
                pub fn cmpSeek(a: *const @This(), location: *const ?*const K) Order {
                    const key = location.* orelse return .gt;
                    if (comptime st.hasDecl(Target, "cmpCursor")) return a.target.cmpCursor(key);
                    return st.order(K, a.target, key);
                }
            };
        }

        fn optionOrder(a: ?*const K, b: ?*const K) Order {
            if (a == null or b == null) return std.math.order(@intFromBool(a != null), @intFromBool(b != null));
            return st.order(K, a.?, b.?);
        }

        pub const Tree = SumTree(Entry);
        const Cursor = st.Cursor(Entry, KeyRef);

        pub fn init(gpa: Allocator) Self {
            return .{ .tree = .init(gpa, {}) };
        }

        pub fn deinit(m: *Self, gpa: Allocator) void {
            m.tree.deinit(gpa);
        }

        pub fn clone(m: *const Self, gpa: Allocator) Self {
            return .{ .tree = m.tree.clone(gpa) };
        }

        /// A map of `entries` (moved in), which must be in key order.
        pub fn fromOrderedEntries(gpa: Allocator, entries: []const Entry) Self {
            return .{ .tree = .fromSlice(gpa, entries, {}) };
        }

        pub fn isEmpty(m: *const Self) bool {
            return m.tree.isEmpty();
        }

        pub fn containsKey(m: *const Self, gpa: Allocator, key: *const K) bool {
            return m.get(gpa, key) != null;
        }

        pub fn get(m: *const Self, gpa: Allocator, key: *const K) ?*const V {
            const found = m.tree.find(KeyRef, gpa, {}, &KeyRefTarget{ .key = key }, .left);
            const entry = found.item orelse return null;
            return if (st.order(K, key, &entry.key) == .eq) &entry.value else null;
        }

        /// Inserts or replaces the entry for `key` (both moved in).
        pub fn insert(m: *Self, gpa: Allocator, key: K, value: V) void {
            var old = m.insertOrReplace(gpa, key, value);
            if (old) |*v| deinitValue(V, gpa, v);
        }

        /// As `insert`, returning the value replaced, which the caller owns.
        pub fn insertOrReplace(m: *Self, gpa: Allocator, key: K, value: V) ?V {
            var old = m.tree.insertOrReplace(gpa, .{ .key = key, .value = value }, {}) orelse return null;
            deinitValue(K, gpa, &old.key);
            return old.value;
        }

        /// Inserts or replaces the entries (moved in).
        pub fn extend(m: *Self, gpa: Allocator, entries: []const Entry) void {
            const edits = gpa.alloc(Tree.Edit, entries.len) catch st.oom();
            defer gpa.free(edits);
            for (edits, entries) |*e, entry| e.* = .{ .insert = entry };
            const removed = m.tree.edit(gpa, edits, {});
            for (removed) |*r| r.deinit(gpa);
            gpa.free(removed);
        }

        pub fn clear(m: *Self, gpa: Allocator) void {
            m.tree.deinit(gpa);
            m.tree = .init(gpa, {});
        }

        /// Removes the entry for `key`, returning its value, which the caller owns.
        pub fn remove(m: *Self, gpa: Allocator, key: *const K) ?V {
            var removed: ?V = null;
            var c = m.tree.cursor(KeyRef, gpa, {});
            const target: KeyRefTarget = .{ .key = key };
            var new_tree = c.slice(&target, .left);
            if (target.cmpSeek(&c.end()) == .eq) {
                removed = cloneValue(V, gpa, &c.item().?.value);
                c.next();
            }
            new_tree.append(gpa, c.suffix(), {});
            c.deinit();
            m.tree.deinit(gpa);
            m.tree = new_tree;
            return removed;
        }

        /// Removes the entries from `start` up to `end`, two seek targets (keys, or types that
        /// declare `cmpCursor(self, key: *const K) Order`).
        pub fn removeRange(m: *Self, gpa: Allocator, start: anytype, end: anytype) void {
            const start_target = Adaptor(@TypeOf(start.*)){ .target = start };
            const end_target = Adaptor(@TypeOf(end.*)){ .target = end };
            var c = m.tree.cursor(KeyRef, gpa, {});
            var new_tree = c.slice(&start_target, .left);
            _ = c.seek(&end_target, .left);
            new_tree.append(gpa, c.suffix(), {});
            c.deinit();
            m.tree.deinit(gpa);
            m.tree = new_tree;
        }

        /// The entry with the greatest key at most `key`.
        pub fn closest(m: *const Self, gpa: Allocator, key: *const K) ?*const Entry {
            var c = m.tree.cursor(KeyRef, gpa, {});
            defer c.deinit();
            _ = c.seek(&KeyRefTarget{ .key = key }, .right);
            c.prev();
            return c.item();
        }

        /// Iterates the entries from the first with a key at least `from`.
        pub fn iterFrom(m: *const Self, gpa: Allocator, from: *const K) IterFrom {
            var c = m.tree.cursor(KeyRef, gpa, {});
            _ = c.seek(&KeyRefTarget{ .key = from }, .left);
            return .{ .cursor = c };
        }

        pub const IterFrom = struct {
            cursor: Cursor,

            pub fn next(it: *IterFrom) ?*const Entry {
                return @import("cursor.zig").cursorNextItem(&it.cursor);
            }

            pub fn deinit(it: *IterFrom) void {
                it.cursor.deinit();
            }
        };

        /// Calls `f(context, value)` on a copy of `key`'s value, which then replaces it.
        /// Returns what `f` returned, or null when there is no such key.
        pub fn update(m: *Self, gpa: Allocator, key: *const K, context: anytype, comptime R: type, comptime f: fn (@TypeOf(context), *V) R) ?R {
            var c = m.tree.cursor(KeyRef, gpa, {});
            const target: KeyRefTarget = .{ .key = key };
            var new_tree = c.slice(&target, .left);
            var result: ?R = null;
            if (target.cmpSeek(&c.end()) == .eq) {
                var updated = cloneValue(Entry, gpa, c.item().?);
                result = f(context, &updated.value);
                new_tree.push(gpa, updated, {});
                c.next();
            }
            new_tree.append(gpa, c.suffix(), {});
            c.deinit();
            m.tree.deinit(gpa);
            m.tree = new_tree;
            return result;
        }

        /// Keeps the entries for which `predicate(context, key, value)` holds.
        pub fn retain(m: *Self, gpa: Allocator, context: anytype, comptime predicate: fn (@TypeOf(context), *const K, *const V) bool) void {
            var new_map: Tree = .init(gpa, {});
            var it = m.tree.iter();
            while (it.next()) |entry| {
                if (predicate(context, &entry.key, &entry.value)) new_map.push(gpa, cloneValue(Entry, gpa, entry), {});
            }
            m.tree.deinit(gpa);
            m.tree = new_map;
        }

        pub fn iter(m: *const Self) st.Iter(Entry) {
            return m.tree.iter();
        }

        pub fn first(m: *const Self) ?*const Entry {
            return m.tree.first();
        }

        pub fn last(m: *const Self) ?*const Entry {
            return m.tree.last();
        }

        /// Inserts copies of `other`'s entries, replacing those with the same keys.
        pub fn insertTree(m: *Self, gpa: Allocator, other: *const Self) void {
            var edits: std.ArrayList(Tree.Edit) = .empty;
            defer edits.deinit(gpa);
            var it = other.iter();
            while (it.next()) |entry| edits.append(gpa, .{ .insert = cloneValue(Entry, gpa, entry) }) catch st.oom();
            const removed = m.tree.edit(gpa, edits.items, {});
            for (removed) |*r| r.deinit(gpa);
            gpa.free(removed);
        }
    };
}

pub fn TreeSet(comptime K: type) type {
    return struct {
        map: Map,

        const Self = @This();
        const Map = TreeMap(K, void);

        pub fn init(gpa: Allocator) Self {
            return .{ .map = .init(gpa) };
        }

        pub fn deinit(s: *Self, gpa: Allocator) void {
            s.map.deinit(gpa);
        }

        pub fn clone(s: *const Self, gpa: Allocator) Self {
            return .{ .map = s.map.clone(gpa) };
        }

        /// A set of `keys` (moved in), which must be in order.
        pub fn fromOrderedEntries(gpa: Allocator, keys: []const K) Self {
            const entries = gpa.alloc(Map.Entry, keys.len) catch st.oom();
            defer gpa.free(entries);
            for (entries, keys) |*e, k| e.* = .{ .key = k, .value = {} };
            return .{ .map = .fromOrderedEntries(gpa, entries) };
        }

        pub fn isEmpty(s: *const Self) bool {
            return s.map.isEmpty();
        }

        pub fn insert(s: *Self, gpa: Allocator, key: K) void {
            s.map.insert(gpa, key, {});
        }

        pub fn remove(s: *Self, gpa: Allocator, key: *const K) bool {
            return s.map.remove(gpa, key) != null;
        }

        /// Inserts `keys` (moved in).
        pub fn extend(s: *Self, gpa: Allocator, keys: []const K) void {
            const entries = gpa.alloc(Map.Entry, keys.len) catch st.oom();
            defer gpa.free(entries);
            for (entries, keys) |*e, k| e.* = .{ .key = k, .value = {} };
            s.map.extend(gpa, entries);
        }

        pub fn contains(s: *const Self, gpa: Allocator, key: *const K) bool {
            return s.map.get(gpa, key) != null;
        }

        pub fn iter(s: *const Self) KeyIter(st.Iter(Map.Entry)) {
            return .{ .inner = s.map.iter() };
        }

        pub fn iterFrom(s: *const Self, gpa: Allocator, key: *const K) KeyIter(Map.IterFrom) {
            return .{ .inner = s.map.iterFrom(gpa, key) };
        }

        pub fn KeyIter(comptime Inner: type) type {
            return struct {
                inner: Inner,

                pub fn next(it: *@This()) ?*const K {
                    return if (it.inner.next()) |e| &e.key else null;
                }

                pub fn deinit(it: *@This()) void {
                    if (comptime st.hasDecl(Inner, "deinit")) it.inner.deinit();
                }
            };
        }
    };
}

// Ported from the upstream tests.

const testing = std.testing;

fn expectEntries(map: anytype, comptime V: type, expected: []const struct { u32, V }) !void {
    var it = map.iter();
    for (expected) |e| {
        const entry = it.next() orelse return error.TestExpectedEqual;
        try testing.expectEqual(e[0], entry.key);
        try testing.expectEqualDeep(e[1], entry.value);
    }
    try testing.expectEqual(null, it.next());
}

test "basic" {
    const gpa = testing.allocator;
    var map: TreeMap(u32, []const u8) = .init(gpa);
    defer map.deinit(gpa);
    try expectEntries(&map, []const u8, &.{});

    map.insert(gpa, 3, "c");
    try testing.expectEqualStrings("c", map.get(gpa, &3).?.*);
    try expectEntries(&map, []const u8, &.{.{ 3, "c" }});

    map.insert(gpa, 1, "a");
    try testing.expectEqualStrings("a", map.get(gpa, &1).?.*);
    try expectEntries(&map, []const u8, &.{ .{ 1, "a" }, .{ 3, "c" } });

    map.insert(gpa, 2, "b");
    try testing.expectEqualStrings("b", map.get(gpa, &2).?.*);
    try testing.expectEqualStrings("a", map.get(gpa, &1).?.*);
    try testing.expectEqualStrings("c", map.get(gpa, &3).?.*);
    try expectEntries(&map, []const u8, &.{ .{ 1, "a" }, .{ 2, "b" }, .{ 3, "c" } });

    try testing.expectEqual(null, map.closest(gpa, &0));
    try testing.expectEqual(1, map.closest(gpa, &1).?.key);
    try testing.expectEqual(3, map.closest(gpa, &10).?.key);

    _ = map.remove(gpa, &2);
    try testing.expectEqual(null, map.get(gpa, &2));
    try expectEntries(&map, []const u8, &.{ .{ 1, "a" }, .{ 3, "c" } });
    try testing.expectEqual(1, map.closest(gpa, &2).?.key);

    _ = map.remove(gpa, &3);
    try testing.expectEqual(null, map.get(gpa, &3));
    try expectEntries(&map, []const u8, &.{.{ 1, "a" }});

    _ = map.remove(gpa, &1);
    try testing.expectEqual(null, map.get(gpa, &1));
    try expectEntries(&map, []const u8, &.{});

    map.insert(gpa, 4, "d");
    map.insert(gpa, 5, "e");
    map.insert(gpa, 6, "f");
    map.retain(gpa, {}, struct {
        fn even(_: void, key: *const u32, _: *const []const u8) bool {
            return key.* % 2 == 0;
        }
    }.even);
    try expectEntries(&map, []const u8, &.{ .{ 4, "d" }, .{ 6, "f" } });

    try testing.expectEqual(@as(?usize, 4), map.update(gpa, &4, {}, usize, struct {
        fn f(_: void, v: *[]const u8) usize {
            v.* = "dd";
            return 4;
        }
    }.f));
    try testing.expectEqualStrings("dd", map.get(gpa, &4).?.*);
}

test "iter from" {
    const gpa = testing.allocator;
    var map: TreeMap([]const u8, u32) = .init(gpa);
    defer map.deinit(gpa);
    for ([_][]const u8{ "a", "b", "baa", "baaab", "c" }, 1..) |k, v| map.insert(gpa, k, @intCast(v));

    var it = map.iterFrom(gpa, &@as([]const u8, "ba"));
    defer it.deinit();
    var found: usize = 0;
    while (it.next()) |e| {
        if (!std.mem.startsWith(u8, e.key, "ba")) break;
        try testing.expect(std.mem.eql(u8, e.key, "baa") or std.mem.eql(u8, e.key, "baaab"));
        found += 1;
    }
    try testing.expectEqual(2, found);

    var it2 = map.iterFrom(gpa, &@as([]const u8, "c"));
    defer it2.deinit();
    try testing.expectEqualStrings("c", it2.next().?.key);
    try testing.expectEqual(null, it2.next());
}

test "insert tree and extend" {
    const gpa = testing.allocator;
    const Map = TreeMap([]const u8, u32);
    for (0..2) |variant| {
        var map: Map = .init(gpa);
        defer map.deinit(gpa);
        map.insert(gpa, "a", 1);
        map.insert(gpa, "b", 2);
        map.insert(gpa, "c", 3);
        if (variant == 0) {
            var other: Map = .init(gpa);
            defer other.deinit(gpa);
            other.insert(gpa, "a", 2);
            other.insert(gpa, "b", 2);
            other.insert(gpa, "d", 4);
            map.insertTree(gpa, &other);
        } else {
            map.extend(gpa, &.{ .{ .key = "a", .value = 2 }, .{ .key = "b", .value = 2 }, .{ .key = "d", .value = 4 } });
        }
        var n: usize = 0;
        var it = map.iter();
        while (it.next()) |_| n += 1;
        try testing.expectEqual(4, n);
        for ([_][]const u8{ "a", "b", "c", "d" }, [_]u32{ 2, 2, 3, 4 }) |k, v| try testing.expectEqual(v, map.get(gpa, &k).?.*);
    }
}

test "remove between and path successor" {
    const gpa = testing.allocator;
    // Rust's `Path::starts_with` is by component: `b/a/a` is under `b/a`, `b/ab` is not.
    const PathDescendants = struct {
        path: []const u8,
        pub fn cmpCursor(d: *const @This(), key: *const []const u8) std.math.Order {
            const k = key.*;
            if (std.mem.startsWith(u8, k, d.path) and (k.len == d.path.len or k[d.path.len] == '/')) return .gt;
            return std.mem.order(u8, d.path, k);
        }
    };
    var map: TreeMap([]const u8, u32) = .init(gpa);
    defer map.deinit(gpa);
    for ([_][]const u8{ "a", "a/a", "b", "b/a/a", "b/a/a/a/b", "c", "c/a" }, [_]u32{ 1, 1, 2, 3, 4, 5, 6 }) |k, v| map.insert(gpa, k, v);

    const expectGet = struct {
        fn f(m: anytype, key: []const u8, want: ?u32) !void {
            const got = m.get(testing.allocator, &key);
            if (want) |w| try testing.expectEqual(w, got.?.*) else try testing.expectEqual(null, got);
        }
    }.f;

    map.removeRange(gpa, &@as([]const u8, "b/a"), &PathDescendants{ .path = "b/a" });
    try expectGet(&map, "a", 1);
    try expectGet(&map, "a/a", 1);
    try expectGet(&map, "b", 2);
    try expectGet(&map, "b/a/a", null);
    try expectGet(&map, "b/a/a/a/b", null);
    try expectGet(&map, "c", 5);
    try expectGet(&map, "c/a", 6);

    map.removeRange(gpa, &@as([]const u8, "c"), &PathDescendants{ .path = "c" });
    try expectGet(&map, "a", 1);
    try expectGet(&map, "a/a", 1);
    try expectGet(&map, "b", 2);
    try expectGet(&map, "c", null);
    try expectGet(&map, "c/a", null);

    map.removeRange(gpa, &@as([]const u8, "a"), &PathDescendants{ .path = "a" });
    try expectGet(&map, "a", null);
    try expectGet(&map, "a/a", null);
    try expectGet(&map, "b", 2);

    map.removeRange(gpa, &@as([]const u8, "b"), &PathDescendants{ .path = "b" });
    try expectGet(&map, "b", null);
}

test "sets, and keys that own memory" {
    const gpa = testing.allocator;
    const Key = struct {
        bytes: []u8,
        pub fn order(a: @This(), b: @This()) std.math.Order {
            return std.mem.order(u8, a.bytes, b.bytes);
        }
        pub fn clone(k: *const @This(), g: Allocator) @This() {
            return .{ .bytes = g.dupe(u8, k.bytes) catch unreachable };
        }
        pub fn deinit(k: *@This(), g: Allocator) void {
            g.free(k.bytes);
        }
    };
    var set: TreeSet(Key) = .init(gpa);
    defer set.deinit(gpa);
    for ([_][]const u8{ "m", "c", "x", "a", "q", "c" }) |s| set.insert(gpa, .{ .bytes = try gpa.dupe(u8, s) });
    var copy = set.clone(gpa);
    defer copy.deinit(gpa);
    var probe: Key = .{ .bytes = @constCast("q") };
    try testing.expect(set.remove(gpa, &probe));
    try testing.expect(!set.contains(gpa, &probe));
    try testing.expect(copy.contains(gpa, &probe));
    var it = set.iter();
    for ([_][]const u8{ "a", "c", "m", "x" }) |want| try testing.expectEqualStrings(want, it.next().?.bytes);
    try testing.expectEqual(null, it.next());
}
