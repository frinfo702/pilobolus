//! Ported from zed-industries/zed@344bcda06a42124147911e689684d48a8853ef6b,
//! `crates/text/src/undo_map.rs` (vendored here as `crates/text`). GPL-3.0-or-later.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Order = std.math.Order;
const st = @import("../sum_tree/sum_tree.zig");
const clock = @import("../clock/clock.zig");
const Lamport = clock.Lamport;
const UndoOperation = @import("operation.zig").UndoOperation;

const UndoMapEntry = struct {
    key: UndoMapKey,
    undo_count: u32,

    pub const Summary = UndoMapKey;
    pub const Key = UndoMapKey;

    pub fn summary(e: *const UndoMapEntry) UndoMapKey {
        return e.key;
    }

    pub fn sortKey(e: *const UndoMapEntry) UndoMapKey {
        return e.key;
    }
};

const UndoMapKey = struct {
    edit_id: Lamport,
    undo_id: Lamport,

    pub fn zero() UndoMapKey {
        return .{ .edit_id = .min, .undo_id = .min };
    }

    pub fn addSummary(k: *UndoMapKey, other: *const UndoMapKey) void {
        if (order(k.*, other.*) == .lt) k.* = other.*;
    }

    pub fn order(a: UndoMapKey, b: UndoMapKey) Order {
        const o = a.edit_id.order(b.edit_id);
        return if (o != .eq) o else a.undo_id.order(b.undo_id);
    }
};

/// The undo counts of edits, by edit and by the undo that set them.
pub const UndoMap = struct {
    tree: Tree,

    const Tree = st.SumTree(UndoMapEntry);

    pub fn init(gpa: Allocator) UndoMap {
        return .{ .tree = .init(gpa, {}) };
    }

    pub fn deinit(m: *UndoMap, gpa: Allocator) void {
        m.tree.deinit(gpa);
    }

    pub fn clone(m: *const UndoMap, gpa: Allocator) UndoMap {
        return .{ .tree = m.tree.clone(gpa) };
    }

    pub fn insert(m: *UndoMap, gpa: Allocator, undo: *const UndoOperation) void {
        const edits = gpa.alloc(Tree.Edit, undo.counts.len) catch st.oom();
        defer gpa.free(edits);
        for (edits, undo.counts) |*e, c| e.* = .{ .insert = .{
            .key = .{ .edit_id = c.edit_id, .undo_id = undo.timestamp },
            .undo_count = c.count,
        } };
        gpa.free(m.tree.edit(gpa, edits, {}));
    }

    pub fn isUndone(m: *const UndoMap, edit_id: Lamport) bool {
        return m.undoCount(edit_id) % 2 == 1;
    }

    /// Whether `edit_id` was undone as of `version`.
    pub fn wasUndone(m: *const UndoMap, edit_id: Lamport, version: *const clock.Global) bool {
        var undo_count: u32 = 0;
        var it = m.entries(edit_id);
        defer it.deinit();
        while (nextOf(&it, edit_id)) |entry| {
            if (version.observed(entry.key.undo_id)) undo_count = @max(undo_count, entry.undo_count);
        }
        return undo_count % 2 == 1;
    }

    pub fn undoCount(m: *const UndoMap, edit_id: Lamport) u32 {
        var undo_count: u32 = 0;
        var it = m.entries(edit_id);
        defer it.deinit();
        while (nextOf(&it, edit_id)) |entry| undo_count = @max(undo_count, entry.undo_count);
        return undo_count;
    }

    const EntryCursor = st.Cursor(UndoMapEntry, UndoMapKey);

    /// A cursor at the first entry of `edit_id`. The map holds no memory to clone, so it
    /// never allocates.
    fn entries(m: *const UndoMap, edit_id: Lamport) EntryCursor {
        var c = m.tree.cursor(UndoMapKey, Allocator.failing, {});
        _ = c.seek(&UndoMapKey{ .edit_id = edit_id, .undo_id = .min }, .left);
        return c;
    }

    fn nextOf(c: *EntryCursor, edit_id: Lamport) ?*const UndoMapEntry {
        const entry = st.cursorNextItem(c) orelse return null;
        return if (entry.key.edit_id.eql(edit_id)) entry else null;
    }
};

const testing = std.testing;

test "undo counts by version" {
    const gpa = testing.allocator;
    const UndoCount = @import("operation.zig").UndoCount;
    var map = UndoMap.init(gpa);
    defer map.deinit(gpa);
    const a: Lamport = .{ .replica_id = .local, .value = 1 };
    const b: Lamport = .{ .replica_id = .local, .value = 2 };
    var counts1 = [_]UndoCount{ .{ .edit_id = a, .count = 1 }, .{ .edit_id = b, .count = 1 } };
    map.insert(gpa, &.{ .timestamp = .{ .replica_id = .local, .value = 3 }, .version = .empty, .counts = &counts1 });
    var counts2 = [_]UndoCount{.{ .edit_id = a, .count = 2 }};
    map.insert(gpa, &.{ .timestamp = .{ .replica_id = .local, .value = 4 }, .version = .empty, .counts = &counts2 });

    try testing.expectEqual(2, map.undoCount(a));
    try testing.expect(!map.isUndone(a));
    try testing.expect(map.isUndone(b));
    try testing.expectEqual(0, map.undoCount(.{ .replica_id = .local, .value = 9 }));

    var v3 = try clock.Global.fromLamports(gpa, &.{.{ .replica_id = .local, .value = 3 }});
    defer v3.deinit(gpa);
    try testing.expect(map.wasUndone(a, &v3));
    var v4 = try clock.Global.fromLamports(gpa, &.{.{ .replica_id = .local, .value = 4 }});
    defer v4.deinit(gpa);
    try testing.expect(!map.wasUndone(a, &v4));
    try testing.expect(!map.wasUndone(b, &clock.Global.empty));
}
