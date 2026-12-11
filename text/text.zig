//! Ported from zed-industries/zed@344bcda06a42124147911e689684d48a8853ef6b,
//! `crates/text/src/text.rs` (vendored here as `crates/text`). GPL-3.0-or-later.
//!
//! A CRDT text buffer. The text is a sequence of fragments, each a piece of one insertion
//! (identified by the insertion's Lamport timestamp) that is visible or deleted; fragments
//! are ordered by `Locator` in one tree and found by insertion and offset in another.
//! Anchors name a position by insertion and offset, so they survive every edit.
//!
//! Differences from upstream:
//! - Not ported: `wait_for_edits`, `wait_for_anchors`, `wait_for_version` and
//!   `give_up_waiting` (futures; nothing in Pilobolus waits on them), the `debug` range
//!   annotations, `line_indents_in_row_range` and its reversed form, `edits_for_marked_text`
//!   and the `Unclipped` conversions (`rope` takes plain `PointUtf16`s).
//! - Edits take byte ranges; convert other positions with `toOffset` first.
//! - Iterators that borrow the snapshot are structs with `next` (and `deinit`); results
//!   Rust collects are slices the caller owns.
//! - Time is nanoseconds from `std.Io.Clock.awake`, read through `Buffer.io`; without an
//!   `io` every transaction starts at time 0.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Order = std.math.Order;
const st = @import("../sum_tree/sum_tree.zig");
const chars_ = @import("../unicode/chars.zig");
const tree_map = @import("../sum_tree/tree_map.zig");
const clock = @import("../clock/clock.zig");
const rope_ = @import("../rope/rope.zig");
const chunk_ = @import("../rope/chunk.zig");
const patch_ = @import("patch.zig");
const operation = @import("operation.zig");
const Locator = @import("locator.zig").Locator;
const UndoMap = @import("undo_map.zig").UndoMap;
const OperationQueue = @import("operation_queue.zig").OperationQueue;
const subscription = @import("subscription.zig");

pub const Anchor = @import("anchor.zig").Anchor;
pub const Rope = rope_.Rope;
pub const Point = rope_.Point;
pub const PointUtf16 = rope_.PointUtf16;
pub const OffsetUtf16 = rope_.OffsetUtf16;
pub const TextSummary = rope_.TextSummary;
pub const dim = rope_.dim;
pub const Bias = st.Bias;
pub const Lamport = clock.Lamport;
pub const ReplicaId = clock.ReplicaId;
pub const Patch = patch_.Patch;
pub const Edit = patch_.Edit;
pub const Range = patch_.Range;
pub const Operation = operation.Operation;
pub const EditOperation = operation.EditOperation;
pub const UndoOperation = operation.UndoOperation;
pub const UndoCount = operation.UndoCount;
pub const FullOffset = operation.FullOffset;
pub const Subscription = subscription.Subscription;

/// For cursors and searches over values that own no memory.
const no_alloc = Allocator.failing;
const debug_assertions = std.debug.runtime_safety;

/// The longest single fragment. Longer insertions are split, so that fragments can measure
/// themselves in `u32`s. Small in tests, so that they split.
pub const max_insertion_len: usize = if (builtin.is_test and @import("build_options").small_sizes) 16 else std.math.maxInt(u32);

pub const TransactionId = Lamport;

/// Nanoseconds on a monotonic clock.
pub const Instant = i64;
/// Nanoseconds.
pub const Duration = i64;

fn debugPanic(comptime fmt: []const u8, args: anytype) void {
    if (debug_assertions) std.debug.panic(fmt, args) else std.log.err(fmt, args);
}

/// A buffer's identifier, never 0.
pub const BufferId = enum(u64) {
    _,

    pub fn init(id: u64) error{ZeroBufferId}!BufferId {
        if (id == 0) return error.ZeroBufferId;
        return @fromBackingInt(@intCast(id));
    }

    /// Returns this id and advances it (a post-increment).
    pub fn next(id: *BufferId) BufferId {
        const old = id.*;
        id.* = @fromBackingInt(@intCast(@backingInt(id.*) +| 1));
        return old;
    }

    pub fn toProto(id: BufferId) u64 {
        return @backingInt(id);
    }
};

// --------------------------------------------------------------------------------------
// Fragments

/// The context fragment summaries are computed with: the version `VersionedFullOffset`
/// measures against (null elsewhere).
const FragmentCx = ?*const clock.Global;

/// A piece of one insertion, visible or deleted.
const Fragment = struct {
    id: Locator,
    timestamp: Lamport,
    insertion_offset: u32,
    len: u32,
    visible: bool,
    deletions: []Lamport = &.{},
    max_undos: clock.Global = .empty,

    pub const Summary = FragmentSummary;

    pub fn clone(f: *const Fragment, gpa: Allocator) Fragment {
        var copy = f.*;
        copy.id = f.id.clone(gpa);
        copy.deletions = gpa.dupe(Lamport, f.deletions) catch st.oom();
        copy.max_undos = f.max_undos.clone(gpa) catch st.oom();
        return copy;
    }

    pub fn deinit(f: *Fragment, gpa: Allocator) void {
        f.id.deinit(gpa);
        gpa.free(f.deletions);
        f.max_undos.deinit(gpa);
        f.* = undefined;
    }

    fn setId(f: *Fragment, gpa: Allocator, id: Locator) void {
        f.id.deinit(gpa);
        f.id = id;
    }

    fn pushDeletion(f: *Fragment, gpa: Allocator, timestamp: Lamport) void {
        const deletions = gpa.realloc(f.deletions, f.deletions.len + 1) catch st.oom();
        deletions[deletions.len - 1] = timestamp;
        f.deletions = deletions;
    }

    pub fn summary(f: *const Fragment, gpa: Allocator, _: FragmentCx) FragmentSummary {
        var max_version: clock.Global = .empty;
        max_version.observe(gpa, f.timestamp) catch st.oom();
        for (f.deletions) |d| max_version.observe(gpa, d) catch st.oom();
        max_version.join(gpa, &f.max_undos) catch st.oom();

        var min_insertion_version: clock.Global = .empty;
        min_insertion_version.observe(gpa, f.timestamp) catch st.oom();
        const max_insertion_version = min_insertion_version.clone(gpa) catch st.oom();
        return .{
            .max_id = f.id.clone(gpa),
            .text = if (f.visible) .{ .visible = f.len, .deleted = 0 } else .{ .visible = 0, .deleted = f.len },
            .max_version = max_version,
            .min_insertion_version = min_insertion_version,
            .max_insertion_version = max_insertion_version,
        };
    }

    fn isVisible(f: *const Fragment, undos: *const UndoMap) bool {
        if (undos.isUndone(f.timestamp)) return false;
        for (f.deletions) |d| if (!undos.isUndone(d)) return false;
        return true;
    }

    fn wasVisible(f: *const Fragment, version: *const clock.Global, undos: *const UndoMap) bool {
        if (!version.observed(f.timestamp) or undos.wasUndone(f.timestamp, version)) return false;
        for (f.deletions) |d| {
            if (version.observed(d) and !undos.wasUndone(d, version)) return false;
        }
        return true;
    }
};

const FragmentSummary = struct {
    text: FragmentTextSummary = .{},
    max_id: Locator = .min,
    max_version: clock.Global = .empty,
    min_insertion_version: clock.Global = .empty,
    max_insertion_version: clock.Global = .empty,

    pub const Context = FragmentCx;

    pub fn zero(_: FragmentCx) FragmentSummary {
        return .{};
    }

    pub fn addSummary(s: *FragmentSummary, gpa: Allocator, other: *const FragmentSummary, _: FragmentCx) void {
        s.max_id.assign(gpa, &other.max_id);
        s.text.visible += other.text.visible;
        s.text.deleted += other.text.deleted;
        s.max_version.join(gpa, &other.max_version) catch st.oom();
        s.min_insertion_version.meet(gpa, &other.min_insertion_version) catch st.oom();
        s.max_insertion_version.join(gpa, &other.max_insertion_version) catch st.oom();
    }

    pub fn clone(s: *const FragmentSummary, gpa: Allocator) FragmentSummary {
        return .{
            .text = s.text,
            .max_id = s.max_id.clone(gpa),
            .max_version = s.max_version.clone(gpa) catch st.oom(),
            .min_insertion_version = s.min_insertion_version.clone(gpa) catch st.oom(),
            .max_insertion_version = s.max_insertion_version.clone(gpa) catch st.oom(),
        };
    }

    pub fn deinit(s: *FragmentSummary, gpa: Allocator) void {
        s.max_id.deinit(gpa);
        s.max_version.deinit(gpa);
        s.min_insertion_version.deinit(gpa);
        s.max_insertion_version.deinit(gpa);
        s.* = undefined;
    }
};

/// Visible and deleted bytes; a dimension of fragment summaries.
const FragmentTextSummary = struct {
    visible: usize = 0,
    deleted: usize = 0,

    pub fn zero() FragmentTextSummary {
        return .{};
    }

    pub fn addSummary(t: *FragmentTextSummary, s: *const FragmentSummary) void {
        t.visible += s.text.visible;
        t.deleted += s.text.deleted;
    }
};

/// Visible bytes (Rust's `usize` dimension of fragment summaries).
const VisibleLen = struct {
    pub const Value = usize;
    pub fn zero() usize {
        return 0;
    }
    pub fn add(v: *usize, s: *const FragmentSummary) void {
        v.* += s.text.visible;
    }
};

/// The id of the last fragment (Rust's `Option<&Locator>` dimension).
const LastId = struct {
    pub const Value = ?*const Locator;
    pub fn zero() ?*const Locator {
        return null;
    }
    pub fn add(v: *?*const Locator, s: *const FragmentSummary) void {
        v.* = &s.max_id;
    }
};

/// Visible and deleted bytes of the fragments inserted in the version the tree is searched
/// with, or `invalid` once a fragment the version saw only partly has passed.
const VersionedFullOffset = union(enum) {
    offset: FullOffset,
    invalid,

    fn fullOffset(v: VersionedFullOffset) FullOffset {
        return switch (v) {
            .offset => |o| o,
            .invalid => @panic("invalid version"),
        };
    }

    const Dim = struct {
        pub const Value = VersionedFullOffset;
        pub fn zero() VersionedFullOffset {
            return .{ .offset = 0 };
        }
        pub fn add(v: *VersionedFullOffset, s: *const FragmentSummary, cx: FragmentCx) void {
            switch (v.*) {
                .offset => |*offset| {
                    const version = cx.?;
                    if (version.observedAll(&s.max_insertion_version)) {
                        offset.* += s.text.visible + s.text.deleted;
                    } else if (version.observedAny(&s.min_insertion_version)) {
                        v.* = .invalid;
                    }
                },
                .invalid => {},
            }
        }
    };
};

/// The first part of a cursor location: itself, or the first of a `Dimensions` value.
fn firstDim(location: anytype) *const FirstDimOf(@TypeOf(location.*)) {
    return if (comptime st.hasDecl(@TypeOf(location.*), "is_dimensions")) &location.@"0" else location;
}

fn FirstDimOf(comptime V: type) type {
    return if (st.hasDecl(V, "is_dimensions")) @FieldType(V, "0") else V;
}

/// Seeks a `FragmentTextSummary` cursor by visible offset.
const VisibleTarget = struct {
    offset: usize,
    pub fn cmpSeek(t: *const VisibleTarget, location: *const FragmentTextSummary) Order {
        return std.math.order(t.offset, location.visible);
    }
};

/// Seeks a `LastId` cursor (or one whose first dimension is `LastId`) by fragment id.
const IdTarget = struct {
    id: ?*const Locator,
    pub fn cmpSeek(t: *const IdTarget, location: anytype) Order {
        const loc = firstDim(location).*;
        const target = t.id orelse return if (loc == null) .eq else .lt;
        const l = loc orelse return .gt;
        return target.order(l.*);
    }
};

/// Seeks a cursor whose first dimension is `VersionedFullOffset`.
const VersionedTarget = struct {
    offset: FullOffset,
    pub fn cmpSeek(t: *const VersionedTarget, location: anytype) Order {
        return switch (firstDim(location).*) {
            .offset => |o| std.math.order(t.offset, o),
            .invalid => .lt,
        };
    }
};

const FragmentTree = st.SumTree(Fragment);

// --------------------------------------------------------------------------------------
// Insertions

/// Where a piece of an insertion went: the fragment holding the insertion's text from
/// `split_offset`.
const InsertionFragment = struct {
    timestamp: Lamport,
    split_offset: u32,
    fragment_id: Locator,

    pub const Summary = InsertionFragmentKey;
    pub const Key = InsertionFragmentKey;

    fn init(gpa: Allocator, fragment: *const Fragment) InsertionFragment {
        return .{ .timestamp = fragment.timestamp, .split_offset = fragment.insertion_offset, .fragment_id = fragment.id.clone(gpa) };
    }

    fn insertNew(gpa: Allocator, fragment: *const Fragment) InsertionTree.Edit {
        return .{ .insert = init(gpa, fragment) };
    }

    pub fn summary(i: *const InsertionFragment) InsertionFragmentKey {
        return .{ .timestamp = i.timestamp, .split_offset = i.split_offset };
    }

    pub fn sortKey(i: *const InsertionFragment) InsertionFragmentKey {
        return i.summary();
    }

    pub fn clone(i: *const InsertionFragment, gpa: Allocator) InsertionFragment {
        return .{ .timestamp = i.timestamp, .split_offset = i.split_offset, .fragment_id = i.fragment_id.clone(gpa) };
    }

    pub fn deinit(i: *InsertionFragment, gpa: Allocator) void {
        i.fragment_id.deinit(gpa);
    }
};

const InsertionFragmentKey = struct {
    timestamp: Lamport,
    split_offset: u32,

    pub fn zero() InsertionFragmentKey {
        return .{ .timestamp = .min, .split_offset = 0 };
    }

    pub fn addSummary(k: *InsertionFragmentKey, other: *const InsertionFragmentKey) void {
        k.* = other.*;
    }

    pub fn order(a: InsertionFragmentKey, b: InsertionFragmentKey) Order {
        const o = a.timestamp.order(b.timestamp);
        return if (o != .eq) o else std.math.order(a.split_offset, b.split_offset);
    }
};

const InsertionTree = st.SumTree(InsertionFragment);

/// A range of an insertion that an edit inserted or deleted.
const InsertionSlice = struct {
    edit_id: Lamport,
    insertion_id: Lamport,
    range_start: u32,
    range_end: u32,

    fn fromFragment(edit_id: Lamport, fragment: *const Fragment) InsertionSlice {
        return .{
            .edit_id = edit_id,
            .insertion_id = fragment.timestamp,
            .range_start = fragment.insertion_offset,
            .range_end = fragment.insertion_offset + fragment.len,
        };
    }

    pub fn order(a: InsertionSlice, b: InsertionSlice) Order {
        var o = a.edit_id.order(b.edit_id);
        if (o == .eq) o = a.insertion_id.order(b.insertion_id);
        if (o == .eq) o = std.math.order(a.range_start, b.range_start);
        if (o == .eq) o = std.math.order(a.range_end, b.range_end);
        return o;
    }
};

// --------------------------------------------------------------------------------------
// History

pub const Transaction = struct {
    id: TransactionId,
    edit_ids: std.ArrayList(Lamport) = .empty,
    start: clock.Global,

    pub fn clone(t: *const Transaction, gpa: Allocator) Transaction {
        return .{
            .id = t.id,
            .edit_ids = t.edit_ids.clone(gpa) catch st.oom(),
            .start = t.start.clone(gpa) catch st.oom(),
        };
    }

    pub fn deinit(t: *Transaction, gpa: Allocator) void {
        t.edit_ids.deinit(gpa);
        t.start.deinit(gpa);
        t.* = undefined;
    }
};

pub const HistoryEntry = struct {
    transaction: Transaction,
    first_edit_at: Instant,
    last_edit_at: Instant,
    suppress_grouping: bool = false,

    pub fn transactionId(e: *const HistoryEntry) TransactionId {
        return e.transaction.id;
    }

    fn deinit(e: *HistoryEntry, gpa: Allocator) void {
        e.transaction.deinit(gpa);
    }
};

const History = struct {
    base_text: Rope,
    operations: tree_map.TreeMap(Lamport, Operation),
    undo_stack: std.ArrayList(HistoryEntry) = .empty,
    redo_stack: std.ArrayList(HistoryEntry) = .empty,
    transaction_depth: usize = 0,
    group_interval: Duration,

    fn init(gpa: Allocator, base_text: Rope) History {
        return .{
            .base_text = base_text,
            .operations = .init(gpa),
            // Don't group transactions in tests unless we opt in, because it's a footgun.
            .group_interval = if (builtin.is_test) 0 else 300 * std.time.ns_per_ms,
        };
    }

    fn deinit(h: *History, gpa: Allocator) void {
        h.base_text.deinit(gpa);
        h.operations.deinit(gpa);
        for (h.undo_stack.items) |*e| e.deinit(gpa);
        h.undo_stack.deinit(gpa);
        for (h.redo_stack.items) |*e| e.deinit(gpa);
        h.redo_stack.deinit(gpa);
    }

    /// Records `op` (moved in).
    fn push(h: *History, gpa: Allocator, op: Operation) void {
        h.operations.insert(gpa, op.timestamp(), op);
    }

    /// Starts a transaction (taking `start`), or nests in the open one (freeing it).
    fn startTransaction(h: *History, gpa: Allocator, start: clock.Global, now: Instant, lamport: *Lamport) ?TransactionId {
        h.transaction_depth += 1;
        if (h.transaction_depth == 1) {
            const id = lamport.tick();
            h.undo_stack.append(gpa, .{
                .transaction = .{ .id = id, .start = start },
                .first_edit_at = now,
                .last_edit_at = now,
            }) catch st.oom();
            return id;
        }
        var s = start;
        s.deinit(gpa);
        return null;
    }

    fn endTransaction(h: *History, gpa: Allocator, now: Instant) ?*HistoryEntry {
        std.debug.assert(h.transaction_depth != 0);
        h.transaction_depth -= 1;
        if (h.transaction_depth != 0) return null;
        const last = &h.undo_stack.items[h.undo_stack.items.len - 1];
        if (last.transaction.edit_ids.items.len == 0) {
            var entry = h.undo_stack.pop().?;
            entry.deinit(gpa);
            return null;
        }
        clearEntries(gpa, &h.redo_stack);
        last.last_edit_at = now;
        return last;
    }

    fn clearEntries(gpa: Allocator, entries: *std.ArrayList(HistoryEntry)) void {
        for (entries.items) |*e| e.deinit(gpa);
        entries.clearRetainingCapacity();
    }

    /// Merges the trailing transactions that started within the group interval of the one
    /// before them.
    fn group(h: *History, gpa: Allocator) ?TransactionId {
        var count: usize = 0;
        const entries = h.undo_stack.items;
        if (entries.len > 0) {
            var entry = &entries[entries.len - 1];
            var ix = entries.len - 1;
            while (ix > 0) {
                ix -= 1;
                const prev_entry = &entries[ix];
                if (!prev_entry.suppress_grouping and @max(0, entry.first_edit_at - prev_entry.last_edit_at) < h.group_interval) {
                    entry = prev_entry;
                    count += 1;
                } else break;
            }
        }
        return h.groupTrailing(gpa, count);
    }

    fn groupUntil(h: *History, gpa: Allocator, transaction_id: TransactionId) void {
        var count: usize = 0;
        var ix = h.undo_stack.items.len;
        while (ix > 0) {
            ix -= 1;
            const entry = &h.undo_stack.items[ix];
            if (entry.transactionId().eql(transaction_id)) {
                _ = h.groupTrailing(gpa, count);
                break;
            } else if (entry.suppress_grouping) {
                break;
            } else {
                count += 1;
            }
        }
    }

    fn groupTrailing(h: *History, gpa: Allocator, n: usize) ?TransactionId {
        const new_len = h.undo_stack.items.len - n;
        const to_keep = h.undo_stack.items[0..new_len];
        const to_merge = h.undo_stack.items[new_len..];
        if (to_keep.len > 0) {
            const last_entry = &to_keep[to_keep.len - 1];
            for (to_merge) |*entry| {
                last_entry.transaction.edit_ids.appendSlice(gpa, entry.transaction.edit_ids.items) catch st.oom();
            }
            if (to_merge.len > 0) last_entry.last_edit_at = to_merge[to_merge.len - 1].last_edit_at;
        }
        for (to_merge) |*entry| entry.deinit(gpa);
        h.undo_stack.shrinkRetainingCapacity(new_len);
        return if (new_len > 0) h.undo_stack.items[new_len - 1].transaction.id else null;
    }

    fn finalizeLastTransaction(h: *History, gpa: Allocator) ?*const Transaction {
        if (h.undo_stack.items.len == 0) return null;
        const entry = &h.undo_stack.items[h.undo_stack.items.len - 1];
        entry.transaction.edit_ids.shrinkAndFree(gpa, entry.transaction.edit_ids.items.len);
        entry.suppress_grouping = true;
        return &entry.transaction;
    }

    /// Pushes `transaction` (moved in).
    fn pushTransaction(h: *History, gpa: Allocator, t: Transaction, now: Instant) void {
        std.debug.assert(h.transaction_depth == 0);
        h.undo_stack.append(gpa, .{ .transaction = t, .first_edit_at = now, .last_edit_at = now }) catch st.oom();
    }

    fn pushEmptyTransaction(h: *History, gpa: Allocator, start: clock.Global, now: Instant, lamport: *Lamport) TransactionId {
        std.debug.assert(h.transaction_depth == 0);
        const id = lamport.tick();
        h.undo_stack.append(gpa, .{ .transaction = .{ .id = id, .start = start }, .first_edit_at = now, .last_edit_at = now }) catch st.oom();
        return id;
    }

    fn pushUndo(h: *History, gpa: Allocator, op_id: Lamport) void {
        std.debug.assert(h.transaction_depth != 0);
        const op = h.operations.get(no_alloc, &op_id) orelse return;
        if (op.* != .edit) return;
        const last = &h.undo_stack.items[h.undo_stack.items.len - 1];
        last.transaction.edit_ids.append(gpa, op_id) catch st.oom();
    }

    fn popUndo(h: *History, gpa: Allocator) ?*const HistoryEntry {
        std.debug.assert(h.transaction_depth == 0);
        const entry = h.undo_stack.pop() orelse return null;
        h.redo_stack.append(gpa, entry) catch st.oom();
        return &h.redo_stack.items[h.redo_stack.items.len - 1];
    }

    fn rposition(entries: []const HistoryEntry, transaction_id: TransactionId) ?usize {
        var ix = entries.len;
        while (ix > 0) {
            ix -= 1;
            if (entries[ix].transaction.id.eql(transaction_id)) return ix;
        }
        return null;
    }

    fn removeFromUndo(h: *History, gpa: Allocator, transaction_id: TransactionId) ?*const HistoryEntry {
        std.debug.assert(h.transaction_depth == 0);
        const ix = rposition(h.undo_stack.items, transaction_id) orelse return null;
        h.redo_stack.append(gpa, h.undo_stack.orderedRemove(ix)) catch st.oom();
        return &h.redo_stack.items[h.redo_stack.items.len - 1];
    }

    /// Moves the transactions from `transaction_id` on to the redo stack, latest first, and
    /// returns them there.
    fn removeFromUndoUntil(h: *History, gpa: Allocator, transaction_id: TransactionId) []const HistoryEntry {
        std.debug.assert(h.transaction_depth == 0);
        return moveTrailing(gpa, &h.undo_stack, &h.redo_stack, transaction_id);
    }

    fn removeFromRedo(h: *History, gpa: Allocator, transaction_id: TransactionId) []const HistoryEntry {
        std.debug.assert(h.transaction_depth == 0);
        return moveTrailing(gpa, &h.redo_stack, &h.undo_stack, transaction_id);
    }

    fn moveTrailing(gpa: Allocator, from: *std.ArrayList(HistoryEntry), to: *std.ArrayList(HistoryEntry), transaction_id: TransactionId) []const HistoryEntry {
        const start_len = to.items.len;
        if (rposition(from.items, transaction_id)) |ix| {
            var i = from.items.len;
            while (i > ix) {
                i -= 1;
                to.append(gpa, from.items[i]) catch st.oom();
            }
            from.shrinkRetainingCapacity(ix);
        }
        return to.items[start_len..];
    }

    /// Removes the transaction from either stack and returns it, moved out.
    fn forget(h: *History, transaction_id: TransactionId) ?Transaction {
        std.debug.assert(h.transaction_depth == 0);
        if (rposition(h.undo_stack.items, transaction_id)) |ix| return h.undo_stack.orderedRemove(ix).transaction;
        if (rposition(h.redo_stack.items, transaction_id)) |ix| return h.redo_stack.orderedRemove(ix).transaction;
        return null;
    }

    fn transaction(h: *const History, transaction_id: TransactionId) ?*Transaction {
        if (rposition(h.undo_stack.items, transaction_id)) |ix| return &h.undo_stack.items[ix].transaction;
        if (rposition(h.redo_stack.items, transaction_id)) |ix| return &h.redo_stack.items[ix].transaction;
        return null;
    }

    fn mergeTransactions(h: *History, gpa: Allocator, transaction_id: TransactionId, destination: TransactionId) void {
        var t = h.forget(transaction_id) orelse return;
        defer t.deinit(gpa);
        const dest = h.transaction(destination) orelse return;
        dest.edit_ids.appendSlice(gpa, t.edit_ids.items) catch st.oom();
    }

    fn popRedo(h: *History, gpa: Allocator) ?*const HistoryEntry {
        std.debug.assert(h.transaction_depth == 0);
        const entry = h.redo_stack.pop() orelse return null;
        h.undo_stack.append(gpa, entry) catch st.oom();
        return &h.undo_stack.items[h.undo_stack.items.len - 1];
    }
};

// --------------------------------------------------------------------------------------
// Line endings and indentation

pub const LineEnding = enum {
    unix,
    windows,

    pub const default: LineEnding = if (builtin.os.tag == .windows) .windows else .unix;

    pub fn asStr(l: LineEnding) []const u8 {
        return switch (l) {
            .unix => "\n",
            .windows => "\r\n",
        };
    }

    pub fn label(l: LineEnding) []const u8 {
        return switch (l) {
            .unix => "LF",
            .windows => "CRLF",
        };
    }

    /// The line ending of the first line within the first 1000 bytes, or the platform's.
    pub fn detect(text: []const u8) LineEnding {
        const max_ix = chunk_.floorCharBoundaryStr(text, @min(text.len, 1000));
        const ix = std.mem.indexOfScalar(u8, text[0..max_ix], '\n') orelse return default;
        return if (ix > 0 and text[ix - 1] == '\r') .windows else .unix;
    }

    /// `text` with every `\r\n` and lone `\r` turned into `\n`; the caller owns it.
    pub fn normalize(gpa: Allocator, text: []const u8) []u8 {
        var out = gpa.alloc(u8, text.len) catch st.oom();
        var len: usize = 0;
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            if (text[i] == '\r') {
                out[len] = '\n';
                if (i + 1 < text.len and text[i + 1] == '\n') i += 1;
            } else {
                out[len] = text[i];
            }
            len += 1;
        }
        return gpa.realloc(out, len) catch st.oom();
    }

    /// `text` converted to this line ending, judged by its first newline (mixed line
    /// endings are not supported); the caller owns it.
    pub fn apply(l: LineEnding, gpa: Allocator, text: []const u8) []u8 {
        const current = detect(text);
        if (current == l) return gpa.dupe(u8, text) catch st.oom();
        return switch (l) {
            .windows => std.mem.replaceOwned(u8, gpa, text, "\n", "\r\n") catch st.oom(),
            .unix => normalize(gpa, text),
        };
    }
};

/// Writes `r` with its newlines turned into `line_ending`.
pub fn writeWithLineEnding(r: *const Rope, line_ending: LineEnding, w: *std.Io.Writer) std.Io.Writer.Error!void {
    var chunks = r.chunks();
    while (chunks.next()) |chunk| {
        var lines = std.mem.splitScalar(u8, chunk, '\n');
        var first = true;
        while (lines.next()) |line| {
            if (!first) try w.writeAll(line_ending.asStr());
            first = false;
            try w.writeAll(line);
        }
    }
}

/// The indentation of a line.
pub const LineIndent = struct {
    tabs: u32,
    spaces: u32,
    line_blank: bool,

    /// The indentation at the start of `text`.
    pub fn fromStr(text: []const u8) LineIndent {
        var indent: LineIndent = .{ .tabs = 0, .spaces = 0, .line_blank = true };
        _ = indent.scan(text);
        return indent;
    }

    /// The indentation at the start of the chunks (a line), which it consumes up to the
    /// first other character.
    pub fn fromChunks(chunks: *rope_.Chunks) LineIndent {
        var indent: LineIndent = .{ .tabs = 0, .spaces = 0, .line_blank = true };
        while (chunks.peek()) |chunk| {
            if (indent.scan(chunk)) break;
            _ = chunks.next();
        }
        return indent;
    }

    /// Counts leading tabs and spaces; true once something else ends the indentation.
    fn scan(indent: *LineIndent, text: []const u8) bool {
        for (text) |c| switch (c) {
            '\t' => indent.tabs += 1,
            ' ' => indent.spaces += 1,
            else => {
                if (c != '\n') indent.line_blank = false;
                return true;
            },
        };
        return false;
    }

    pub fn spacesOnly(spaces: u32) LineIndent {
        return .{ .tabs = 0, .spaces = spaces, .line_blank = true };
    }

    pub fn tabsOnly(tabs: u32) LineIndent {
        return .{ .tabs = tabs, .spaces = 0, .line_blank = true };
    }

    pub fn isLineEmpty(i: LineIndent) bool {
        return i.tabs == 0 and i.spaces == 0 and i.line_blank;
    }

    pub fn isLineBlank(i: LineIndent) bool {
        return i.line_blank;
    }

    pub fn rawLen(i: LineIndent) u32 {
        return i.tabs + i.spaces;
    }

    /// The width of the indentation with tabs `tab_size` wide.
    pub fn len(i: LineIndent, tab_size: u32) u32 {
        return i.tabs * tab_size + i.spaces;
    }
};

// --------------------------------------------------------------------------------------
// Building new trees from old ones

/// Accumulates fragments: subtrees sliced off the old fragment tree are kept whole, so that
/// they keep sharing nodes with it, and fragments pushed one by one are built into a tree
/// at the end.
const FragmentBuilder = struct {
    chunks: std.ArrayList(Chunk) = .empty,
    summary: FragmentSummary,

    const Chunk = union(enum) {
        tree: FragmentTree,
        loose: std.ArrayList(Fragment),
    };

    /// A builder starting with `init_tree` (moved in).
    fn init(gpa: Allocator, init_tree: FragmentTree) FragmentBuilder {
        var b: FragmentBuilder = .{ .summary = init_tree.summary().clone(gpa) };
        if (init_tree.isEmpty()) {
            var t = init_tree;
            t.deinit(gpa);
        } else {
            b.chunks.append(gpa, .{ .tree = init_tree }) catch st.oom();
        }
        return b;
    }

    /// Appends `items` (moved in).
    fn append(b: *FragmentBuilder, gpa: Allocator, items: FragmentTree) void {
        if (items.isEmpty()) {
            var t = items;
            t.deinit(gpa);
            return;
        }
        b.summary.addSummary(gpa, items.summary(), null);
        b.chunks.append(gpa, .{ .tree = items }) catch st.oom();
    }

    /// Appends `fragment` (moved in).
    fn push(b: *FragmentBuilder, gpa: Allocator, fragment: Fragment) void {
        var s = fragment.summary(gpa, null);
        defer s.deinit(gpa);
        b.summary.addSummary(gpa, &s, null);
        if (b.chunks.items.len > 0) {
            switch (b.chunks.items[b.chunks.items.len - 1]) {
                .loose => |*fragments| {
                    fragments.append(gpa, fragment) catch st.oom();
                    return;
                },
                .tree => {},
            }
        }
        var fragments: std.ArrayList(Fragment) = .empty;
        fragments.append(gpa, fragment) catch st.oom();
        b.chunks.append(gpa, .{ .loose = fragments }) catch st.oom();
    }

    /// The tree of everything appended, consuming the builder.
    fn toSumTree(b: *FragmentBuilder, gpa: Allocator) FragmentTree {
        var tree = FragmentTree.init(gpa, null);
        for (b.chunks.items) |*chunk| switch (chunk.*) {
            .tree => |subtree| tree.append(gpa, subtree, null),
            .loose => |*fragments| {
                tree.append(gpa, .fromSlice(gpa, fragments.items, null), null);
                fragments.deinit(gpa);
            },
        };
        b.chunks.deinit(gpa);
        b.summary.deinit(gpa);
        b.* = undefined;
        return tree;
    }
};

/// Builds the new visible and deleted ropes from the old ones, fragment by fragment.
const RopeBuilder = struct {
    old_visible_cursor: rope_.Cursor,
    old_deleted_cursor: rope_.Cursor,
    new_visible: Rope,
    new_deleted: Rope,
    gpa: Allocator,

    fn init(gpa: Allocator, old_visible: *const Rope, old_deleted: *const Rope) RopeBuilder {
        return .{
            .old_visible_cursor = old_visible.cursor(gpa, 0),
            .old_deleted_cursor = old_deleted.cursor(gpa, 0),
            .new_visible = .init(gpa),
            .new_deleted = .init(gpa),
            .gpa = gpa,
        };
    }

    fn append(b: *RopeBuilder, len: FragmentTextSummary) void {
        b.push(len.visible, true, true);
        b.push(len.deleted, false, false);
    }

    fn pushFragment(b: *RopeBuilder, fragment: *const Fragment, was_visible: bool) void {
        std.debug.assert(fragment.len > 0);
        b.push(fragment.len, was_visible, fragment.visible);
    }

    fn push(b: *RopeBuilder, len: usize, was_visible: bool, is_visible: bool) void {
        const text = if (was_visible)
            b.old_visible_cursor.slice(b.old_visible_cursor.offset() + len)
        else
            b.old_deleted_cursor.slice(b.old_deleted_cursor.offset() + len);
        if (is_visible) b.new_visible.append(b.gpa, text) else b.new_deleted.append(b.gpa, text);
    }

    fn pushStr(b: *RopeBuilder, text: []const u8) void {
        b.new_visible.push(b.gpa, text);
    }

    /// The new visible and deleted ropes, consuming the builder.
    fn finish(b: *RopeBuilder) struct { Rope, Rope } {
        b.new_visible.append(b.gpa, b.old_visible_cursor.suffix());
        b.new_deleted.append(b.gpa, b.old_deleted_cursor.suffix());
        b.old_visible_cursor.deinit();
        b.old_deleted_cursor.deinit();
        return .{ b.new_visible, b.new_deleted };
    }
};

const InsertionEdits = std.ArrayList(InsertionTree.Edit);

/// Pushes the fragments of a new insertion, split at `max_insertion_len`.
fn pushFragmentsForInsertion(
    gpa: Allocator,
    new_text: []const u8,
    timestamp: Lamport,
    insertion_offset: *u32,
    new_fragments: *FragmentBuilder,
    new_insertions: *InsertionEdits,
    insertion_slices: *std.ArrayList(InsertionSlice),
    new_ropes: *RopeBuilder,
    next_fragment_id: *const Locator,
    edit_timestamp: Lamport,
) void {
    var text_offset: usize = 0;
    while (text_offset < new_text.len) {
        const target_end = @min(new_text.len, text_offset + max_insertion_len);
        const chunk_end = if (target_end == new_text.len) target_end else chunk_.floorCharBoundaryStr(new_text, target_end);
        if (chunk_end == text_offset) break;
        const chunk_len: u32 = @intCast(chunk_end - text_offset);

        const fragment: Fragment = .{
            .id = Locator.between(gpa, &new_fragments.summary.max_id, next_fragment_id),
            .timestamp = timestamp,
            .insertion_offset = insertion_offset.*,
            .len = chunk_len,
            .visible = true,
        };
        insertion_slices.append(gpa, .fromFragment(edit_timestamp, &fragment)) catch st.oom();
        new_insertions.append(gpa, InsertionFragment.insertNew(gpa, &fragment)) catch st.oom();
        new_fragments.push(gpa, fragment);

        insertion_offset.* += chunk_len;
        text_offset = chunk_end;
    }
    new_ropes.pushStr(new_text);
}

/// Applies insertion edits (moved in) to `tree`, freeing what they replace.
fn editInsertions(gpa: Allocator, tree: *InsertionTree, edits: *InsertionEdits) void {
    const removed = tree.edit(gpa, edits.items, {});
    for (removed) |*r| r.deinit(gpa);
    gpa.free(removed);
    edits.deinit(gpa);
}

// --------------------------------------------------------------------------------------
// Snapshots

/// A byte range and the text to replace it with.
pub const EditSpec = struct {
    start: usize,
    end: usize,
    text: []const u8,
};

pub const BufferSnapshot = struct {
    visible_text: Rope,
    deleted_text: Rope,
    fragments: FragmentTree,
    insertions: InsertionTree,
    insertion_slices: tree_map.TreeSet(InsertionSlice),
    undo_map: UndoMap,
    version: clock.Global,
    remote_id: BufferId,
    replica_id: ReplicaId,
    line_ending: LineEnding,

    pub fn clone(s: *const BufferSnapshot, gpa: Allocator) BufferSnapshot {
        return .{
            .visible_text = s.visible_text.clone(gpa),
            .deleted_text = s.deleted_text.clone(gpa),
            .fragments = s.fragments.clone(gpa),
            .insertions = s.insertions.clone(gpa),
            .insertion_slices = s.insertion_slices.clone(gpa),
            .undo_map = s.undo_map.clone(gpa),
            .version = s.version.clone(gpa) catch st.oom(),
            .remote_id = s.remote_id,
            .replica_id = s.replica_id,
            .line_ending = s.line_ending,
        };
    }

    pub fn deinit(s: *BufferSnapshot, gpa: Allocator) void {
        s.visible_text.deinit(gpa);
        s.deleted_text.deinit(gpa);
        s.fragments.deinit(gpa);
        s.insertions.deinit(gpa);
        s.insertion_slices.deinit(gpa);
        s.undo_map.deinit(gpa);
        s.version.deinit(gpa);
        s.* = undefined;
    }

    const LocalEdit = struct {
        op: EditOperation,
        patch: Patch(usize),
    };

    /// Applies `edits` (byte ranges, ordered and disjoint) as the edit at `timestamp`.
    fn applyEditInternal(s: *BufferSnapshot, gpa: Allocator, edits: []const EditSpec, timestamp: Lamport) LocalEdit {
        var edits_patch: Patch(usize) = .empty;
        var ranges: std.ArrayList(Range(FullOffset)) = .empty;
        ranges.ensureTotalCapacityPrecise(gpa, edits.len) catch st.oom();
        var new_texts: std.ArrayList([]const u8) = .empty;
        new_texts.ensureTotalCapacityPrecise(gpa, edits.len) catch st.oom();
        var new_insertions: InsertionEdits = .empty;
        var insertion_offset: u32 = 0;
        var insertion_slices: std.ArrayList(InsertionSlice) = .empty;
        defer insertion_slices.deinit(gpa);
        const version = s.version.clone(gpa) catch st.oom();

        if (edits.len == 0) {
            return .{ .op = .{
                .timestamp = timestamp,
                .version = version,
                .ranges = ranges.toOwnedSlice(gpa) catch st.oom(),
                .new_text = new_texts.toOwnedSlice(gpa) catch st.oom(),
            }, .patch = edits_patch };
        }

        var new_ropes = RopeBuilder.init(gpa, &s.visible_text, &s.deleted_text);
        var old_fragments = s.fragments.cursor(FragmentTextSummary, gpa, null);
        var new_fragments = FragmentBuilder.init(gpa, old_fragments.slice(&VisibleTarget{ .offset = edits[0].start }, .right));
        new_ropes.append(new_fragments.summary.text);

        var fragment_start = old_fragments.start().visible;
        for (edits) |edit| {
            const new_text = LineEnding.normalize(gpa, edit.text);
            const fragment_end = old_fragments.end().visible;

            // If the current fragment ends before this range, then jump ahead to the first
            // fragment that extends past the start of this range, reusing any intervening
            // fragments.
            if (fragment_end < edit.start) {
                // If the current fragment has been partially consumed, then consume the rest
                // of it and advance to the next fragment before slicing.
                if (fragment_start > old_fragments.start().visible) {
                    if (fragment_end > fragment_start) {
                        var suffix = old_fragments.item().?.clone(gpa);
                        suffix.len = @intCast(fragment_end - fragment_start);
                        suffix.insertion_offset += @intCast(fragment_start - old_fragments.start().visible);
                        new_insertions.append(gpa, InsertionFragment.insertNew(gpa, &suffix)) catch st.oom();
                        new_ropes.pushFragment(&suffix, suffix.visible);
                        new_fragments.push(gpa, suffix);
                    }
                    old_fragments.next();
                }

                const slice = old_fragments.slice(&VisibleTarget{ .offset = edit.start }, .right);
                new_ropes.append(slice.summary().text);
                new_fragments.append(gpa, slice);
                fragment_start = old_fragments.start().visible;
            }

            const full_range_start: FullOffset = edit.start + old_fragments.start().deleted;

            // Preserve any portion of the current fragment that precedes this range.
            if (fragment_start < edit.start) {
                var prefix = old_fragments.item().?.clone(gpa);
                prefix.len = @intCast(edit.start - fragment_start);
                prefix.insertion_offset += @intCast(fragment_start - old_fragments.start().visible);
                prefix.setId(gpa, Locator.between(gpa, &new_fragments.summary.max_id, &prefix.id));
                new_insertions.append(gpa, InsertionFragment.insertNew(gpa, &prefix)) catch st.oom();
                new_ropes.pushFragment(&prefix, prefix.visible);
                new_fragments.push(gpa, prefix);
                fragment_start = edit.start;
            }

            // Insert the new text before any existing fragments within the range.
            if (new_text.len > 0) {
                const new_start = new_fragments.summary.text.visible;
                const next_fragment_id = if (old_fragments.item()) |f| &f.id else &Locator.max;
                pushFragmentsForInsertion(gpa, new_text, timestamp, &insertion_offset, &new_fragments, &new_insertions, &insertion_slices, &new_ropes, next_fragment_id, timestamp);
                edits_patch.push(gpa, .init(fragment_start, fragment_start, new_start, new_start + new_text.len));
            }

            // Advance through every fragment that intersects this range, marking the
            // intersecting portions as deleted.
            while (fragment_start < edit.end) {
                const fragment = old_fragments.item().?;
                const fragment_end_ = old_fragments.end().visible;
                var intersection = fragment.clone(gpa);
                const intersection_end = @min(edit.end, fragment_end_);
                if (fragment.visible) {
                    intersection.len = @intCast(intersection_end - fragment_start);
                    intersection.insertion_offset += @intCast(fragment_start - old_fragments.start().visible);
                    intersection.setId(gpa, Locator.between(gpa, &new_fragments.summary.max_id, &intersection.id));
                    intersection.pushDeletion(gpa, timestamp);
                    intersection.visible = false;
                }
                if (intersection.len > 0) {
                    if (fragment.visible and !intersection.visible) {
                        const new_start = new_fragments.summary.text.visible;
                        edits_patch.push(gpa, .init(fragment_start, intersection_end, new_start, new_start));
                        insertion_slices.append(gpa, .fromFragment(timestamp, &intersection)) catch st.oom();
                    }
                    new_insertions.append(gpa, InsertionFragment.insertNew(gpa, &intersection)) catch st.oom();
                    new_ropes.pushFragment(&intersection, fragment.visible);
                    new_fragments.push(gpa, intersection);
                    fragment_start = intersection_end;
                } else {
                    intersection.deinit(gpa);
                }
                if (fragment_end_ <= edit.end) old_fragments.next();
            }

            const full_range_end: FullOffset = edit.end + old_fragments.start().deleted;
            ranges.appendAssumeCapacity(.init(full_range_start, full_range_end));
            new_texts.appendAssumeCapacity(new_text);
        }

        // If the current fragment has been partially consumed, then consume the rest of it
        // and advance to the next fragment before slicing.
        if (fragment_start > old_fragments.start().visible) {
            const fragment_end = old_fragments.end().visible;
            if (fragment_end > fragment_start) {
                var suffix = old_fragments.item().?.clone(gpa);
                suffix.len = @intCast(fragment_end - fragment_start);
                suffix.insertion_offset += @intCast(fragment_start - old_fragments.start().visible);
                new_insertions.append(gpa, InsertionFragment.insertNew(gpa, &suffix)) catch st.oom();
                new_ropes.pushFragment(&suffix, suffix.visible);
                new_fragments.push(gpa, suffix);
            }
            old_fragments.next();
        }

        const suffix = old_fragments.suffix();
        new_ropes.append(suffix.summary().text);
        new_fragments.append(gpa, suffix);
        const visible_text, const deleted_text = new_ropes.finish();
        old_fragments.deinit();

        s.fragments.deinit(gpa);
        s.fragments = new_fragments.toSumTree(gpa);
        editInsertions(gpa, &s.insertions, &new_insertions);
        s.visible_text.deinit(gpa);
        s.visible_text = visible_text;
        s.deleted_text.deinit(gpa);
        s.deleted_text = deleted_text;
        s.insertion_slices.extend(gpa, insertion_slices.items);
        return .{ .op = .{
            .timestamp = timestamp,
            .version = version,
            .ranges = ranges.toOwnedSlice(gpa) catch st.oom(),
            .new_text = new_texts.toOwnedSlice(gpa) catch st.oom(),
        }, .patch = edits_patch };
    }

    pub fn asRope(s: *const BufferSnapshot) *const Rope {
        return &s.visible_text;
    }

    /// The text as of `version`, which the caller owns.
    pub fn ropeForVersion(s: *const BufferSnapshot, gpa: Allocator, version: *const clock.Global) Rope {
        var r = Rope.init(gpa);
        var cursor = s.fragments.filter(FragmentTextSummary, no_alloc, null, ChangedSince{ .since = version });
        defer cursor.deinit();
        cursor.next();

        var visible_cursor = s.visible_text.cursor(gpa, 0);
        defer visible_cursor.deinit();
        var deleted_cursor = s.deleted_text.cursor(gpa, 0);
        defer deleted_cursor.deinit();

        while (cursor.item()) |fragment| {
            if (cursor.start().visible > visible_cursor.offset()) {
                r.append(gpa, visible_cursor.slice(cursor.start().visible));
            }
            if (fragment.wasVisible(version, &s.undo_map)) {
                if (fragment.visible) {
                    r.append(gpa, visible_cursor.slice(cursor.end().visible));
                } else {
                    deleted_cursor.seekForward(cursor.start().deleted);
                    r.append(gpa, deleted_cursor.slice(cursor.end().deleted));
                }
            } else if (fragment.visible) {
                visible_cursor.seekForward(cursor.end().visible);
            }
            cursor.next();
        }

        if (cursor.start().visible > visible_cursor.offset()) {
            r.append(gpa, visible_cursor.slice(cursor.start().visible));
        }
        return r;
    }

    pub fn rowCount(s: *const BufferSnapshot) u32 {
        return s.maxPoint().row + 1;
    }

    pub fn len(s: *const BufferSnapshot) usize {
        return s.visible_text.len();
    }

    pub fn isEmpty(s: *const BufferSnapshot) bool {
        return s.len() == 0;
    }

    pub fn chars(s: *const BufferSnapshot) rope_.Chars {
        return s.visible_text.chars();
    }

    pub fn charsAt(s: *const BufferSnapshot, position: anytype) rope_.Chars {
        return s.visible_text.charsAt(s.toOffset(position));
    }

    pub fn reversedCharsAt(s: *const BufferSnapshot, position: anytype) rope_.Chars {
        return s.visible_text.reversedCharsAt(s.toOffset(position));
    }

    /// The characters of a range (Rust's `chars_for_range`).
    pub fn charsForRange(s: *const BufferSnapshot, start: anytype, end: anytype) RangeChars {
        return .{ .chunks = s.textForRange(start, end), .rest = "" };
    }

    pub const RangeChars = struct {
        chunks: rope_.Chunks,
        rest: []const u8,

        pub fn next(c: *RangeChars) ?u21 {
            while (c.rest.len == 0) c.rest = c.chunks.next() orelse return null;
            const n = std.unicode.utf8ByteSequenceLength(c.rest[0]) catch unreachable;
            defer c.rest = c.rest[n..];
            return std.unicode.utf8Decode(c.rest[0..n]) catch unreachable;
        }
    };

    /// Whether `needle` is at `position`, which must be a character boundary.
    pub fn containsStrAt(s: *const BufferSnapshot, position: anytype, needle: []const u8) bool {
        const offset = s.toOffset(position);
        if (offset != s.clipOffset(offset, .left)) return false;
        var bytes = s.visible_text.bytesInRange(offset, s.len());
        var matched: usize = 0;
        while (matched < needle.len) {
            const chunk = bytes.next() orelse return false;
            const n = @min(chunk.len, needle.len - matched);
            if (!std.mem.eql(u8, chunk[0..n], needle[matched..][0..n])) return false;
            matched += n;
        }
        return true;
    }

    /// The longest suffix of the text before `offset` that equals a prefix of `needle`,
    /// ignoring case, as a byte range (Rust's `common_prefix_at` for `usize` positions).
    pub fn commonPrefixAt(s: *const BufferSnapshot, offset: usize, needle: []const u8) Range(usize) {
        var common_prefix_len: usize = 0;
        var len_: usize = 0;
        while (true) {
            if (len_ > offset) break;
            if (s.equalsIgnoringCase(offset - len_, offset, needle[0..len_])) common_prefix_len = len_;
            if (len_ == needle.len) break;
            len_ += std.unicode.utf8ByteSequenceLength(needle[len_]) catch unreachable;
        }
        return .init(offset - common_prefix_len, offset);
    }

    /// Whether `start..end` and `needle` are equal once both are lowercased in full
    /// (Rust's `flat_map(char::to_lowercase)` on both sides).
    fn equalsIgnoringCase(s: *const BufferSnapshot, start: usize, end: usize, needle: []const u8) bool {
        var left: Lowercased(RangeChars) = .{ .chars = s.charsForRange(start, end) };
        var right: Lowercased(std.unicode.Utf8Iterator) = .{ .chars = std.unicode.Utf8View.initUnchecked(needle).iterator() };
        while (true) {
            const l = left.next();
            const r = right.next();
            if (l == null or r == null) return l == null and r == null;
            if (l.? != r.?) return false;
        }
    }

    /// The text, which the caller owns.
    pub fn text(s: *const BufferSnapshot, gpa: Allocator) []u8 {
        return s.visible_text.toOwnedSlice(gpa);
    }

    /// The text with its line ending, which the caller owns.
    pub fn textWithLineEndings(s: *const BufferSnapshot, gpa: Allocator) []u8 {
        var out: std.Io.Writer.Allocating = .init(gpa);
        writeWithLineEnding(&s.visible_text, s.line_ending, &out.writer) catch st.oom();
        return out.toOwnedSlice() catch st.oom();
    }

    pub fn lineEnding(s: *const BufferSnapshot) LineEnding {
        return s.line_ending;
    }

    /// The deleted text, which the caller owns.
    pub fn deletedText(s: *const BufferSnapshot, gpa: Allocator) []u8 {
        return s.deleted_text.toOwnedSlice(gpa);
    }

    pub fn textSummary(s: *const BufferSnapshot) TextSummary {
        return s.visible_text.summary();
    }

    pub fn maxPoint(s: *const BufferSnapshot) Point {
        return s.visible_text.maxPoint();
    }

    pub fn maxPointUtf16(s: *const BufferSnapshot) PointUtf16 {
        return s.visible_text.maxPointUtf16();
    }

    pub fn pointToOffset(s: *const BufferSnapshot, point: Point) usize {
        return s.visible_text.pointToOffset(point);
    }

    pub fn pointToOffsetUtf16(s: *const BufferSnapshot, point: Point) OffsetUtf16 {
        return s.visible_text.pointToOffsetUtf16(point);
    }

    pub fn pointUtf16ToOffsetUtf16(s: *const BufferSnapshot, point: PointUtf16) OffsetUtf16 {
        return s.visible_text.pointUtf16ToOffsetUtf16(point);
    }

    pub fn pointUtf16ToOffset(s: *const BufferSnapshot, point: PointUtf16) usize {
        return s.visible_text.pointUtf16ToOffset(point);
    }

    pub fn unclippedPointUtf16ToOffset(s: *const BufferSnapshot, point: PointUtf16) usize {
        return s.visible_text.unclippedPointUtf16ToOffset(point);
    }

    pub fn unclippedPointUtf16ToPoint(s: *const BufferSnapshot, point: PointUtf16) Point {
        return s.visible_text.unclippedPointUtf16ToPoint(point);
    }

    pub fn offsetUtf16ToOffset(s: *const BufferSnapshot, offset: OffsetUtf16) usize {
        return s.visible_text.offsetUtf16ToOffset(offset);
    }

    pub fn offsetToOffsetUtf16(s: *const BufferSnapshot, offset: usize) OffsetUtf16 {
        return s.visible_text.offsetToOffsetUtf16(offset);
    }

    pub fn offsetToPoint(s: *const BufferSnapshot, offset: usize) Point {
        return s.visible_text.offsetToPoint(offset);
    }

    pub fn offsetToPointUtf16(s: *const BufferSnapshot, offset: usize) PointUtf16 {
        return s.visible_text.offsetToPointUtf16(offset);
    }

    pub fn pointToPointUtf16(s: *const BufferSnapshot, point: Point) PointUtf16 {
        return s.visible_text.pointToPointUtf16(point);
    }

    pub fn pointUtf16ToPoint(s: *const BufferSnapshot, point: PointUtf16) Point {
        return s.visible_text.pointUtf16ToPoint(point);
    }

    pub fn getVersion(s: *const BufferSnapshot) *const clock.Global {
        return &s.version;
    }

    pub fn reversedChunksInRange(s: *const BufferSnapshot, start: anytype, end: anytype) rope_.Chunks {
        return s.visible_text.reversedChunksInRange(s.toOffset(start), s.toOffset(end));
    }

    pub fn bytesInRange(s: *const BufferSnapshot, start: anytype, end: anytype) rope_.Bytes {
        return s.visible_text.bytesInRange(s.toOffset(start), s.toOffset(end));
    }

    pub fn reversedBytesInRange(s: *const BufferSnapshot, start: anytype, end: anytype) rope_.Bytes {
        return s.visible_text.reversedBytesInRange(s.toOffset(start), s.toOffset(end));
    }

    /// The chunks of the text between two positions.
    pub fn textForRange(s: *const BufferSnapshot, start: anytype, end: anytype) rope_.Chunks {
        return s.visible_text.chunksInRange(s.toOffset(start), s.toOffset(end));
    }

    /// The text between two positions, which the caller owns.
    pub fn textForRangeAlloc(s: *const BufferSnapshot, gpa: Allocator, start: anytype, end: anytype) []u8 {
        var out: std.ArrayList(u8) = .empty;
        var chunks = s.textForRange(start, end);
        while (chunks.next()) |chunk| out.appendSlice(gpa, chunk) catch st.oom();
        return out.toOwnedSlice(gpa) catch st.oom();
    }

    pub fn lineLen(s: *const BufferSnapshot, row: u32) u32 {
        const row_start_offset = s.toOffset(Point.init(row, 0));
        const row_end_offset = if (row >= s.maxPoint().row) s.len() else s.toPreviousOffset(Point.init(row + 1, 0));
        return @intCast(row_end_offset - row_start_offset);
    }

    /// The point `characters` characters into row `row`, for positions like `go.mod:22:33`
    /// from outside the editor, which count characters rather than bytes.
    pub fn pointFromExternalInput(s: *const BufferSnapshot, row_in: u32, characters: u32) Point {
        const max_bytes_in_utf8 = 4;
        const row = @min(row_in, s.maxPoint().row);
        const start = Point.init(row, 0);
        const end = s.clipPoint(Point.init(row, characters *| max_bytes_in_utf8 +| 1), .right);
        var point = start;
        var remaining_columns = characters;
        var chunks = s.textForRange(start, end);
        while (chunks.next()) |chunk| {
            var it = std.unicode.Utf8View.initUnchecked(chunk).iterator();
            while (it.nextCodepointSlice()) |character| {
                if (remaining_columns == 0) return point;
                remaining_columns -= 1;
                point.column += @intCast(character.len);
            }
        }
        return point;
    }

    pub fn lineIndentForRow(s: *const BufferSnapshot, row: u32) LineIndent {
        var chunks = s.textForRange(Point.init(row, 0), s.len());
        return LineIndent.fromChunks(&chunks);
    }

    /// Whether row `row` holds only whitespace.
    pub fn isLineBlank(s: *const BufferSnapshot, row: u32) bool {
        var it = s.charsForRange(Point.init(row, 0), Point.init(row, s.lineLen(row)));
        while (it.next()) |c| if (!isWhitespace(c)) return false;
        return true;
    }

    /// The text between two positions measured in text dimension `D` (one of `rope.dim`).
    pub fn textSummaryForRange(s: *const BufferSnapshot, comptime D: type, start: anytype, end: anytype) D.Value {
        var c = s.visible_text.cursor(no_alloc, s.toOffset(start));
        defer c.deinit();
        return c.summary(D, s.toOffset(end));
    }

    /// The positions of `anchors`, measured in `D`, which the caller owns. Faster when the
    /// anchors are in order.
    pub fn summariesForAnchors(s: *const BufferSnapshot, comptime D: type, gpa: Allocator, anchors: []const Anchor) []D.Value {
        return s.summariesForAnchorsImpl(D, false, gpa, anchors);
    }

    /// As `summariesForAnchors`, for anchors in any order.
    pub fn summariesForAnchorsUnordered(s: *const BufferSnapshot, comptime D: type, gpa: Allocator, anchors: []const Anchor) []D.Value {
        return s.summariesForAnchorsImpl(D, true, gpa, anchors);
    }

    fn summariesForAnchorsImpl(s: *const BufferSnapshot, comptime D: type, comptime allow_backwards: bool, gpa: Allocator, anchors: []const Anchor) []D.Value {
        const out = gpa.alloc(D.Value, anchors.len) catch st.oom();
        var fragment_cursor = s.fragments.cursor(st.Dimensions(LastId, VisibleLen, st.Unit), no_alloc, null);
        defer fragment_cursor.deinit();
        var text_cursor = s.visible_text.cursor(no_alloc, 0);
        defer text_cursor.deinit();
        var position = D.zero();

        for (anchors, out) |*anchor, *o| {
            if (anchor.isMin()) {
                o.* = D.zero();
                continue;
            } else if (anchor.isMax()) {
                o.* = D.fromTextSummary(&s.visible_text.summary());
                continue;
            }

            const insertion = s.tryFindFragment(anchor) orelse std.debug.panic(
                "invalid insertion for buffer {d}@{f} with anchor {f}",
                .{ @backingInt(s.remote_id), s.version, anchor.* },
            );
            if (!insertion.timestamp.eql(anchor.timestamp)) std.debug.panic(
                "invalid insertion for buffer {d}@{f}. anchor: {f}",
                .{ @backingInt(s.remote_id), s.version, anchor.* },
            );

            const target: IdTarget = .{ .id = &insertion.fragment_id };
            // The cursor's start locator belongs to the preceding fragment.
            if (allow_backwards and fragment_cursor.didSeek() and target.cmpSeek(fragment_cursor.start()) != .gt) {
                _ = fragment_cursor.seek(&target, .left);
            } else {
                _ = fragment_cursor.seekForward(&target, .left);
            }
            const fragment = fragment_cursor.item().?;
            var fragment_offset = fragment_cursor.start().@"1";
            if (fragment.visible) fragment_offset += anchor.offset - insertion.split_offset;

            if (allow_backwards and fragment_offset < text_cursor.offset()) {
                text_cursor.deinit();
                text_cursor = s.visible_text.cursor(no_alloc, 0);
                position = D.zero();
            }
            D.addAssign(&position, &text_cursor.summary(D, fragment_offset));
            o.* = position;
        }
        return out;
    }

    /// The position of `anchor` measured in text dimension `D` (one of `rope.dim`).
    pub fn summaryForAnchor(s: *const BufferSnapshot, comptime D: type, anchor: *const Anchor) D.Value {
        if (anchor.isMin()) return D.zero();
        if (anchor.isMax()) return D.fromTextSummary(&s.visible_text.summary());
        return s.textSummaryForRange(D, @as(usize, 0), s.offsetForAnchor(anchor));
    }

    pub fn offsetForAnchor(s: *const BufferSnapshot, anchor: *const Anchor) usize {
        if (anchor.isMin()) return 0;
        if (anchor.isMax()) return s.visible_text.len();
        std.debug.assert(anchor.buffer_id == s.remote_id);
        if (debug_assertions and !s.version.observed(anchor.timestamp)) std.debug.panic(
            "anchor timestamp {f} not observed by buffer {f}",
            .{ anchor.timestamp, s.version },
        );
        const insertion = s.tryFindFragment(anchor) orelse s.panicBadAnchor(anchor);
        if (!insertion.timestamp.eql(anchor.timestamp)) s.panicBadAnchor(anchor);

        const found = s.fragments.find(st.Dimensions(LastId, VisibleLen, st.Unit), no_alloc, null, &IdTarget{ .id = &insertion.fragment_id }, .left);
        const fragment = found.item.?;
        var fragment_offset = found.start.@"1";
        if (fragment.visible) fragment_offset += anchor.offset - insertion.split_offset;
        return fragment_offset;
    }

    fn panicBadAnchor(s: *const BufferSnapshot, anchor: *const Anchor) noreturn {
        @branchHint(.cold);
        if (anchor.buffer_id != s.remote_id) {
            std.debug.panic("invalid anchor - buffer id does not match: anchor {f}; buffer id: {d}, version: {f}", .{ anchor.*, @backingInt(s.remote_id), s.version });
        } else if (!s.version.observed(anchor.timestamp)) {
            std.debug.panic("invalid anchor - snapshot has not observed lamport: {f}; version: {f}", .{ anchor.*, s.version });
        } else {
            std.debug.panic("invalid anchor {f}. buffer id: {d}, version: {f}", .{ anchor.*, @backingInt(s.remote_id), s.version });
        }
    }

    pub fn fragmentIdForAnchor(s: *const BufferSnapshot, anchor: *const Anchor) *const Locator {
        return s.tryFragmentIdForAnchor(anchor) orelse s.panicBadAnchor(anchor);
    }

    pub fn tryFragmentIdForAnchor(s: *const BufferSnapshot, anchor: *const Anchor) ?*const Locator {
        if (anchor.isMin()) return &Locator.min;
        if (anchor.isMax()) return &Locator.max;
        const insertion = s.tryFindFragment(anchor) orelse return null;
        if (debug_assertions and !insertion.timestamp.eql(anchor.timestamp)) return null;
        return &insertion.fragment_id;
    }

    /// The fragment with id `id`, if any.
    pub fn findFragment(s: *const BufferSnapshot, id: *const Locator) ?*const Fragment {
        const found = s.fragments.find(st.Dimensions(LastId, VisibleLen, st.Unit), no_alloc, null, &IdTarget{ .id = id }, .left);
        return found.item;
    }

    fn tryFindFragment(s: *const BufferSnapshot, anchor: *const Anchor) ?*const InsertionFragment {
        const anchor_key: InsertionFragmentKey = .{ .timestamp = anchor.timestamp, .split_offset = anchor.offset };
        const found = s.insertions.findWithPrev(InsertionFragmentKey, no_alloc, {}, &anchor_key, anchor.bias);
        const pair = found.item orelse return s.insertions.last();
        const comparison = InsertionFragmentKey.order(pair.item.sortKey(), anchor_key);
        if (comparison == .gt or (anchor.bias == .left and comparison == .eq and anchor.offset > 0)) return pair.prev;
        return pair.item;
    }

    /// Anchors after `start` and before `end`: the range of text in between.
    pub fn anchorRangeInside(s: *const BufferSnapshot, start: anytype, end: anytype) Range(Anchor) {
        return .init(s.anchorAfter(start), s.anchorBefore(end));
    }

    /// Anchors before `start` and after `end`: the range together with the text around it.
    pub fn anchorRangeOutside(s: *const BufferSnapshot, start: anytype, end: anytype) Range(Anchor) {
        return .init(s.anchorBefore(start), s.anchorAfter(end));
    }

    /// An anchor attached to the text before `position`.
    pub fn anchorBefore(s: *const BufferSnapshot, position: anytype) Anchor {
        return s.anchorAt(position, .left);
    }

    /// An anchor attached to the text after `position`.
    pub fn anchorAfter(s: *const BufferSnapshot, position: anytype) Anchor {
        return s.anchorAt(position, .right);
    }

    pub fn anchorAt(s: *const BufferSnapshot, position: anytype, bias: Bias) Anchor {
        return s.anchorAtOffset(s.toOffset(position), bias);
    }

    fn anchorAtOffset(s: *const BufferSnapshot, offset_in: usize, bias: Bias) Anchor {
        var offset = offset_in;
        if (bias == .left and offset == 0) return .minForBuffer(s.remote_id);
        if (bias == .right and ((!debug_assertions and offset >= s.len()) or offset == s.len())) return .maxForBuffer(s.remote_id);
        if (!s.visible_text.assertCharBoundary(debug_assertions, offset)) {
            offset = switch (bias) {
                .left => s.visible_text.floorCharBoundary(offset),
                .right => s.visible_text.ceilCharBoundary(offset),
            };
        }
        const found = s.fragments.find(VisibleLen, no_alloc, null, &offset, bias);
        const fragment = found.item orelse {
            // We got a bad offset, likely out of bounds.
            debugPanic("failed to find fragment at offset {d} (len: {d})", .{ offset, s.len() });
            return .maxForBuffer(s.remote_id);
        };
        const overshoot: u32 = @intCast(offset - found.start);
        return .init(fragment.timestamp, fragment.insertion_offset + overshoot, bias, s.remote_id);
    }

    pub fn canResolve(s: *const BufferSnapshot, anchor: *const Anchor) bool {
        return s.remote_id == anchor.buffer_id and (anchor.isMin() or anchor.isMax() or s.version.observed(anchor.timestamp));
    }

    pub fn clipOffset(s: *const BufferSnapshot, offset: usize, bias: Bias) usize {
        return s.visible_text.clipOffset(offset, bias);
    }

    pub fn clipPoint(s: *const BufferSnapshot, point: Point, bias: Bias) Point {
        return s.visible_text.clipPoint(point, bias);
    }

    pub fn clipOffsetUtf16(s: *const BufferSnapshot, offset: OffsetUtf16, bias: Bias) OffsetUtf16 {
        return s.visible_text.clipOffsetUtf16(offset, bias);
    }

    pub fn clipPointUtf16(s: *const BufferSnapshot, point: PointUtf16, bias: Bias) PointUtf16 {
        return s.visible_text.clipPointUtf16(point, bias);
    }

    /// The edits since `since`, measured in text dimension `D`.
    pub fn editsSince(s: *const BufferSnapshot, comptime D: type, gpa: Allocator, since: *const clock.Global) Edits(D) {
        return s.editsSinceInRange(D, gpa, since, .minForBuffer(s.remote_id), .maxForBuffer(s.remote_id));
    }

    /// The edits since `since` between two anchors, measured in text dimension `D`.
    pub fn editsSinceInRange(s: *const BufferSnapshot, comptime D: type, gpa: Allocator, since: *const clock.Global, start: Anchor, end: Anchor) Edits(D) {
        if (since.eql(&s.version)) return .{ .snapshot = s, .since = since, .state = null };
        const start_fragment_id = s.fragmentIdForAnchor(&start);
        var cursor = s.fragments.filter(FragmentTextSummary, gpa, null, ChangedSince{ .since = since, .min_id = start_fragment_id });
        cursor.next();
        const found = s.fragments.find(st.Dimensions(LastId, FragmentTextSummary, st.Unit), no_alloc, null, &IdTarget{ .id = start_fragment_id }, .left);
        var visible_start = found.start.@"1".visible;
        var deleted_start = found.start.@"1".deleted;
        if (found.item) |fragment| {
            const overshoot: usize = start.offset - fragment.insertion_offset;
            if (fragment.visible) visible_start += overshoot else deleted_start += overshoot;
        }
        return .{ .snapshot = s, .since = since, .state = .{
            .visible_cursor = s.visible_text.cursor(gpa, visible_start),
            .deleted_cursor = s.deleted_text.cursor(gpa, deleted_start),
            .fragments_cursor = cursor,
            .old_end = D.zero(),
            .new_end = D.zero(),
            .range_end_id = s.fragmentIdForAnchor(&end),
            .range_end_offset = end.offset,
        } };
    }

    pub fn hasEditsSinceInRange(s: *const BufferSnapshot, since: *const clock.Global, start: Anchor, end: Anchor) bool {
        if (since.eql(&s.version)) return false;
        const start_fragment_id = s.fragmentIdForAnchor(&start);
        const end_fragment_id = s.fragmentIdForAnchor(&end);
        var cursor = s.fragments.filter(VisibleLen, no_alloc, null, ChangedSince{ .since = since });
        defer cursor.deinit();
        cursor.next();
        while (cursor.item()) |fragment| {
            if (fragment.id.order(end_fragment_id.*) == .gt) break;
            if (fragment.id.order(start_fragment_id.*) == .gt) {
                if (fragment.wasVisible(since, &s.undo_map) != fragment.visible) return true;
            }
            cursor.next();
        }
        return false;
    }

    pub fn hasEditsSince(s: *const BufferSnapshot, since: *const clock.Global) bool {
        if (since.eql(&s.version)) return false;
        var cursor = s.fragments.filter(VisibleLen, no_alloc, null, ChangedSince{ .since = since });
        defer cursor.deinit();
        cursor.next();
        while (cursor.item()) |fragment| {
            if (fragment.wasVisible(since, &s.undo_map) != fragment.visible) return true;
            cursor.next();
        }
        return false;
    }

    pub fn rangeToVersion(s: *const BufferSnapshot, gpa: Allocator, range: Range(usize), version: *const clock.Global) Range(usize) {
        var offsets = [_]usize{ range.start, range.end };
        s.offsetsToVersion(gpa, &offsets, version);
        return .init(offsets[0], offsets[1]);
    }

    /// Converts `offsets` (ordered) in place into the corresponding offsets at a prior
    /// version of this buffer.
    pub fn offsetsToVersion(s: *const BufferSnapshot, gpa: Allocator, offsets: []usize, version: *const clock.Global) void {
        var edits = s.editsSince(dim.Offset, gpa, version);
        defer edits.deinit();
        var peeked = edits.next();
        var last_old_end: usize = 0;
        var last_new_end: usize = 0;
        for (offsets) |*offset| {
            const new_offset = offset.*;
            offset.* = blk: {
                while (peeked) |edit| {
                    if (edit.new.start > new_offset) break;
                    if (edit.new.end <= new_offset) {
                        last_new_end = edit.new.end;
                        last_old_end = edit.old.end;
                        peeked = edits.next();
                        continue;
                    }
                    const overshoot = new_offset - edit.new.start;
                    break :blk @min(edit.old.start + overshoot, edit.old.end);
                }
                break :blk last_old_end + (new_offset -| last_new_end);
            };
        }
    }

    /// Returns the number of undo operations recorded for `edit_id`.
    pub fn undoCount(s: *const BufferSnapshot, edit_id: Lamport) u32 {
        return s.undo_map.undoCount(edit_id);
    }

    /// Returns whether `edit_id` is currently undone in this snapshot.
    pub fn isUndone(s: *const BufferSnapshot, edit_id: Lamport) bool {
        return s.undo_map.isUndone(edit_id);
    }

    /// Builds an edit operation of `edits` at this snapshot's version without changing the
    /// snapshot, for actors (like the agent replica) that edit an earlier snapshot.
    pub fn createEditOperation(s: *const BufferSnapshot, gpa: Allocator, edits: []const EditSpec, timestamp: Lamport) EditOperation {
        var scratch = s.clone(gpa);
        defer scratch.deinit(gpa);
        const offsets = scratch.editsToOffsets(gpa, edits);
        defer gpa.free(offsets);
        var result = scratch.applyEditInternal(gpa, offsets, timestamp);
        result.patch.deinit(gpa);
        return result.op;
    }

    /// `edits` with each end on a character boundary (Rust's `ToOffset for usize`); the
    /// caller owns the copy.
    fn editsToOffsets(s: *const BufferSnapshot, gpa: Allocator, edits: []const EditSpec) []EditSpec {
        const out = gpa.dupe(EditSpec, edits) catch st.oom();
        for (out) |*e| {
            e.start = s.toOffset(e.start);
            e.end = s.toOffset(e.end);
        }
        return out;
    }

    /// The byte offset of a position: a `usize` offset (floored to a character boundary),
    /// a `Point`, a `PointUtf16` or an `Anchor` (Rust's `ToOffset`).
    pub fn toOffset(s: *const BufferSnapshot, position: anytype) usize {
        const P = @TypeOf(position);
        if (P == Point) return s.pointToOffset(position);
        if (P == PointUtf16) return s.pointUtf16ToOffset(position);
        if (P == Anchor) return s.offsetForAnchor(&position);
        if (P == *const Anchor or P == *Anchor) return s.offsetForAnchor(position);
        const offset: usize = position;
        if (!s.visible_text.assertCharBoundary(debug_assertions, offset)) return s.visible_text.floorCharBoundary(offset);
        return offset;
    }

    /// The character boundary after `position`.
    pub fn toNextOffset(s: *const BufferSnapshot, position: anytype) usize {
        return s.visible_text.ceilCharBoundary(s.toOffset(position) + 1);
    }

    /// The character boundary before `position`.
    pub fn toPreviousOffset(s: *const BufferSnapshot, position: anytype) usize {
        return s.visible_text.floorCharBoundary(s.toOffset(position) -| 1);
    }

    /// The point of a position (Rust's `ToPoint`).
    pub fn toPoint(s: *const BufferSnapshot, position: anytype) Point {
        const P = @TypeOf(position);
        if (P == Point) return position;
        if (P == Anchor) return s.summaryForAnchor(dim.Point, &position);
        return s.offsetToPoint(position);
    }

    /// The UTF-16 point of a position (Rust's `ToPointUtf16`).
    pub fn toPointUtf16(s: *const BufferSnapshot, position: anytype) PointUtf16 {
        const P = @TypeOf(position);
        if (P == PointUtf16) return position;
        if (P == Point) return s.pointToPointUtf16(position);
        if (P == Anchor) return s.summaryForAnchor(dim.PointUtf16, &position);
        return s.offsetToPointUtf16(position);
    }

    /// The UTF-16 offset of a position (Rust's `ToOffsetUtf16`).
    pub fn toOffsetUtf16(s: *const BufferSnapshot, position: anytype) OffsetUtf16 {
        const P = @TypeOf(position);
        if (P == OffsetUtf16) return position;
        if (P == Anchor) return s.summaryForAnchor(dim.OffsetUtf16, &position);
        return s.offsetToOffsetUtf16(position);
    }
};

/// Fragments changed since `since` (and, when `min_id` is set, ending at or after it).
const ChangedSince = struct {
    since: *const clock.Global,
    min_id: ?*const Locator = null,

    pub fn matches(f: ChangedSince, summary: *const FragmentSummary) bool {
        if (f.since.observedAll(&summary.max_version)) return false;
        if (f.min_id) |id| return summary.max_id.order(id.*) != .lt;
        return true;
    }
};

/// Iterates the edits since a version, measured in text dimension `D` (one of `rope.dim`),
/// with the anchor range of each. Borrows the snapshot; `deinit` when done.
pub fn Edits(comptime D: type) type {
    return struct {
        snapshot: *const BufferSnapshot,
        since: *const clock.Global,
        /// Null when there are no edits to look for.
        state: ?State,

        const Self = @This();
        const V = D.Value;

        const State = struct {
            visible_cursor: rope_.Cursor,
            deleted_cursor: rope_.Cursor,
            fragments_cursor: st.FilterCursor(Fragment, FragmentTextSummary, ChangedSince),
            old_end: V,
            new_end: V,
            range_end_id: *const Locator,
            range_end_offset: u32,
        };

        pub const Item = struct {
            edit: Edit(V),
            range: Range(Anchor),
        };

        pub fn deinit(e: *Self) void {
            if (e.state) |*state| {
                state.visible_cursor.deinit();
                state.deleted_cursor.deinit();
                state.fragments_cursor.deinit();
            }
            e.* = undefined;
        }

        pub fn next(e: *Self) ?Edit(V) {
            return if (e.nextAnchored()) |item| item.edit else null;
        }

        /// The next edit and the anchors around it (Rust's `anchored_edits_since`).
        pub fn nextAnchored(e: *Self) ?Item {
            const state = if (e.state) |*st_| st_ else return null;
            const cursor = &state.fragments_cursor;
            const undos = &e.snapshot.undo_map;
            var pending_edit: ?Item = null;

            while (cursor.item()) |fragment| {
                if (fragment.id.order(state.range_end_id.*) == .gt) break;

                if (cursor.start().visible > state.visible_cursor.offset()) {
                    const summary = state.visible_cursor.summary(D, cursor.start().visible);
                    D.addAssign(&state.old_end, &summary);
                    D.addAssign(&state.new_end, &summary);
                }

                if (pending_edit) |pending| {
                    if (lessThan(pending.edit.new.end, state.new_end)) break;
                }

                const start_anchor = Anchor.init(fragment.timestamp, fragment.insertion_offset, .right, e.snapshot.remote_id);
                const end_anchor = Anchor.init(fragment.timestamp, fragment.insertion_offset + fragment.len, .left, e.snapshot.remote_id);

                const was_visible = fragment.wasVisible(e.since, undos);
                if (!was_visible and fragment.visible) {
                    var visible_end = cursor.end().visible;
                    if (fragment.id.eql(state.range_end_id)) {
                        visible_end = @min(visible_end, cursor.start().visible + (state.range_end_offset - fragment.insertion_offset));
                    }

                    const fragment_summary = state.visible_cursor.summary(D, visible_end);
                    var new_end = state.new_end;
                    D.addAssign(&new_end, &fragment_summary);
                    if (pending_edit) |*pending| {
                        pending.edit.new.end = new_end;
                        pending.range.end = end_anchor;
                    } else {
                        pending_edit = .{
                            .edit = .{ .old = .init(state.old_end, state.old_end), .new = .init(state.new_end, new_end) },
                            .range = .init(start_anchor, end_anchor),
                        };
                    }
                    state.new_end = new_end;
                } else if (was_visible and !fragment.visible) {
                    var deleted_end = cursor.end().deleted;
                    if (fragment.id.eql(state.range_end_id)) {
                        deleted_end = @min(deleted_end, cursor.start().deleted + (state.range_end_offset - fragment.insertion_offset));
                    }

                    if (cursor.start().deleted > state.deleted_cursor.offset()) {
                        state.deleted_cursor.seekForward(cursor.start().deleted);
                    }
                    const fragment_summary = state.deleted_cursor.summary(D, deleted_end);
                    var old_end = state.old_end;
                    D.addAssign(&old_end, &fragment_summary);
                    if (pending_edit) |*pending| {
                        pending.edit.old.end = old_end;
                        pending.range.end = end_anchor;
                    } else {
                        pending_edit = .{
                            .edit = .{ .old = .init(state.old_end, old_end), .new = .init(state.new_end, state.new_end) },
                            .range = .init(start_anchor, end_anchor),
                        };
                    }
                    state.old_end = old_end;
                }

                cursor.next();
            }

            return pending_edit;
        }

        fn lessThan(a: V, b: V) bool {
            return if (comptime @typeInfo(V) == .int) a < b else a.order(b) == .lt;
        }
    };
}

/// The lowercase form of letters in ASCII, Latin-1, Greek and Cyrillic; other characters
/// unchanged.
/// The code points of `chars` (with `next` or `nextCodepoint`), each lowercased in full.
fn Lowercased(comptime Chars: type) type {
    return struct {
        chars: Chars,
        pending: chars_.Mapped = .{ .buf = undefined, .len = 0 },
        i: usize = 0,

        fn next(l: *@This()) ?u21 {
            if (l.i == l.pending.len) {
                const c = (if (@hasDecl(Chars, "nextCodepoint")) l.chars.nextCodepoint() else l.chars.next()) orelse return null;
                l.pending = chars_.toLowercase(c);
                l.i = 0;
            }
            defer l.i += 1;
            return l.pending.buf[l.i];
        }
    };
}

const isWhitespace = chars_.isWhitespace;

// --------------------------------------------------------------------------------------
// Buffers

/// A replica of a text: its current snapshot, its undo history and the operations it has
/// yet to apply.
pub const Buffer = struct {
    snapshot: BufferSnapshot,
    history: History,
    deferred_ops: OperationQueue(Operation),
    deferred_replicas: std.AutoHashMapUnmanaged(ReplicaId, void) = .empty,
    lamport_clock: Lamport,
    subscriptions: subscription.Topic(usize) = .empty,
    /// The clock transactions are timed with; without it they all start at 0.
    io: ?std.Io = null,

    /// A buffer of `base_text`, whose line endings it detects and normalizes.
    pub fn init(gpa: Allocator, replica_id: ReplicaId, remote_id: BufferId, base_text: []const u8) Buffer {
        const line_ending = LineEnding.detect(base_text);
        const normalized = LineEnding.normalize(gpa, base_text);
        defer gpa.free(normalized);
        return initNormalized(gpa, replica_id, remote_id, line_ending, .fromSlice(gpa, normalized));
    }

    /// A buffer of `normalized` (moved in), whose line endings are `\n`.
    pub fn initNormalized(gpa: Allocator, replica_id: ReplicaId, remote_id: BufferId, line_ending: LineEnding, normalized: Rope) Buffer {
        const history = History.init(gpa, normalized);
        var fragments = FragmentTree.init(gpa, null);
        var insertions = InsertionTree.init(gpa, {});

        var lamport_clock = Lamport.init(replica_id);
        var initial_version: clock.Global = .empty;

        const visible_text = history.base_text.clone(gpa);
        if (!visible_text.isEmpty()) {
            const insertion_timestamp = Lamport.init(.local);
            lamport_clock.observe(insertion_timestamp);
            initial_version.observe(gpa, insertion_timestamp) catch st.oom();

            var insertion_offset: u32 = 0;
            var text_offset: usize = 0;
            var prev_locator: Locator = .min;
            defer prev_locator.deinit(gpa);
            while (text_offset < visible_text.len()) {
                const target_end = @min(visible_text.len(), text_offset + max_insertion_len);
                const chunk_end = if (target_end == visible_text.len()) target_end else visible_text.floorCharBoundary(target_end);
                const chunk_len: u32 = @intCast(chunk_end - text_offset);

                const fragment: Fragment = .{
                    .id = Locator.between(gpa, &prev_locator, &Locator.max),
                    .timestamp = insertion_timestamp,
                    .insertion_offset = insertion_offset,
                    .len = chunk_len,
                    .visible = true,
                };
                insertions.push(gpa, .init(gpa, &fragment), {});
                prev_locator.assign(gpa, &fragment.id);
                fragments.push(gpa, fragment, null);

                insertion_offset += chunk_len;
                text_offset = chunk_end;
            }
        }

        return .{
            .snapshot = .{
                .replica_id = replica_id,
                .remote_id = remote_id,
                .visible_text = visible_text,
                .deleted_text = .init(gpa),
                .line_ending = line_ending,
                .fragments = fragments,
                .insertions = insertions,
                .version = initial_version,
                .undo_map = .init(gpa),
                .insertion_slices = .init(gpa),
            },
            .history = history,
            .deferred_ops = .init(gpa),
            .lamport_clock = lamport_clock,
        };
    }

    pub fn deinit(b: *Buffer, gpa: Allocator) void {
        b.snapshot.deinit(gpa);
        b.history.deinit(gpa);
        b.deferred_ops.deinit(gpa);
        b.deferred_replicas.deinit(gpa);
        b.subscriptions.deinit(gpa);
        b.* = undefined;
    }

    fn now(b: *const Buffer) Instant {
        const io = b.io orelse return 0;
        return @intCast(std.Io.Clock.awake.now(io).nanoseconds);
    }

    /// The current version, which the caller owns.
    pub fn version(b: *const Buffer, gpa: Allocator) clock.Global {
        return b.snapshot.version.clone(gpa) catch st.oom();
    }

    /// A copy of the current snapshot, which the caller owns.
    pub fn snapshotClone(b: *const Buffer, gpa: Allocator) BufferSnapshot {
        return b.snapshot.clone(gpa);
    }

    /// A local branch of this buffer: the same text with its own history.
    pub fn branch(b: *const Buffer, gpa: Allocator) Buffer {
        return .{
            .snapshot = b.snapshot.clone(gpa),
            .history = .init(gpa, b.baseText().clone(gpa)),
            .deferred_ops = .init(gpa),
            .lamport_clock = .init(.local_branch),
            .io = b.io,
        };
    }

    pub fn replicaId(b: *const Buffer) ReplicaId {
        return b.lamport_clock.replica_id;
    }

    pub fn remoteId(b: *const Buffer) BufferId {
        return b.snapshot.remote_id;
    }

    pub fn deferredOpsLen(b: *const Buffer) usize {
        return b.deferred_ops.len();
    }

    pub fn transactionGroupInterval(b: *const Buffer) Duration {
        return b.history.group_interval;
    }

    pub fn setGroupInterval(b: *Buffer, group_interval: Duration) void {
        b.history.group_interval = group_interval;
    }

    /// Replaces byte ranges (ordered and disjoint) with new text, as one undoable
    /// transaction, and returns the operation for other replicas, which the caller owns.
    pub fn edit(b: *Buffer, gpa: Allocator, edits: []const EditSpec) Operation {
        _ = b.startTransaction(gpa);
        const timestamp = b.lamport_clock.tick();
        const op: Operation = .{ .edit = b.applyLocalEdit(gpa, edits, timestamp) };

        b.history.push(gpa, op.clone(gpa));
        b.history.pushUndo(gpa, op.timestamp());
        b.snapshot.version.observe(gpa, op.timestamp()) catch st.oom();
        if (b.endTransaction(gpa)) |ended| {
            var since = ended.since;
            since.deinit(gpa);
        }
        return op;
    }

    fn applyLocalEdit(b: *Buffer, gpa: Allocator, edits: []const EditSpec, timestamp: Lamport) EditOperation {
        const offsets = b.snapshot.editsToOffsets(gpa, edits);
        defer gpa.free(offsets);
        var result = b.snapshot.applyEditInternal(gpa, offsets, timestamp);
        defer result.patch.deinit(gpa);
        b.subscriptions.publish(gpa, result.patch.items());
        return result.op;
    }

    pub fn setLineEnding(b: *Buffer, line_ending: LineEnding) void {
        b.snapshot.line_ending = line_ending;
    }

    /// Applies operations from other replicas (moved in; the slice stays the caller's),
    /// deferring those whose dependencies have yet to arrive.
    pub fn applyOps(b: *Buffer, gpa: Allocator, ops: []Operation) void {
        var deferred: std.ArrayList(Operation) = .empty;
        defer deferred.deinit(gpa);
        for (ops) |*op| {
            b.history.push(gpa, op.clone(gpa));
            if (b.canApplyOp(op)) {
                b.applyOp(gpa, op);
                op.deinit(gpa);
            } else {
                b.deferred_replicas.put(gpa, op.replicaId(), {}) catch st.oom();
                deferred.append(gpa, op.*) catch st.oom();
            }
        }
        b.deferred_ops.insert(gpa, deferred.items);
        b.flushDeferredOps(gpa);
    }

    /// Applies one operation (borrowed), which must be applicable.
    pub fn applyOp(b: *Buffer, gpa: Allocator, op: *const Operation) void {
        switch (op.*) {
            .edit => |*e| if (!b.snapshot.version.observed(e.timestamp)) {
                b.applyRemoteEdit(gpa, &e.version, e.ranges, e.new_text, e.timestamp);
                b.snapshot.version.observe(gpa, e.timestamp) catch st.oom();
                b.lamport_clock.observe(e.timestamp);
            },
            .undo => |*u| if (!b.snapshot.version.observed(u.timestamp)) {
                b.applyUndo(gpa, u);
                b.snapshot.version.observe(gpa, u.timestamp) catch st.oom();
                b.lamport_clock.observe(u.timestamp);
            },
        }
    }

    fn applyRemoteEdit(
        b: *Buffer,
        gpa: Allocator,
        edit_version: *const clock.Global,
        ranges: []const Range(FullOffset),
        new_text: []const []const u8,
        timestamp: Lamport,
    ) void {
        if (ranges.len == 0) return;
        const s = &b.snapshot;

        var edits_patch: Patch(usize) = .empty;
        defer edits_patch.deinit(gpa);
        var insertion_slices: std.ArrayList(InsertionSlice) = .empty;
        defer insertion_slices.deinit(gpa);
        const cx: FragmentCx = edit_version;
        var new_insertions: InsertionEdits = .empty;
        var insertion_offset: u32 = 0;
        var new_ropes = RopeBuilder.init(gpa, &s.visible_text, &s.deleted_text);
        const Pos = st.Dimensions(VersionedFullOffset.Dim, VisibleLen, st.Unit);
        var old_fragments = s.fragments.cursor(Pos, gpa, cx);
        var new_fragments = FragmentBuilder.init(gpa, old_fragments.slice(&VersionedTarget{ .offset = ranges[0].start }, .left));
        new_ropes.append(new_fragments.summary.text);

        var fragment_start = old_fragments.start().@"0".fullOffset();
        for (ranges, new_text) |range, text| {
            var fragment_end = old_fragments.end().@"0".fullOffset();

            // If the current fragment ends before this range, then jump ahead to the first
            // fragment that extends past the start of this range, reusing any intervening
            // fragments.
            if (fragment_end < range.start) {
                // If the current fragment has been partially consumed, then consume the rest
                // of it and advance to the next fragment before slicing.
                if (fragment_start > old_fragments.start().@"0".fullOffset()) {
                    if (fragment_end > fragment_start) {
                        var suffix = old_fragments.item().?.clone(gpa);
                        suffix.len = @intCast(fragment_end - fragment_start);
                        suffix.insertion_offset += @intCast(fragment_start - old_fragments.start().@"0".fullOffset());
                        new_insertions.append(gpa, InsertionFragment.insertNew(gpa, &suffix)) catch st.oom();
                        new_ropes.pushFragment(&suffix, suffix.visible);
                        new_fragments.push(gpa, suffix);
                    }
                    old_fragments.next();
                }

                const slice = old_fragments.slice(&VersionedTarget{ .offset = range.start }, .left);
                new_ropes.append(slice.summary().text);
                new_fragments.append(gpa, slice);
                fragment_start = old_fragments.start().@"0".fullOffset();
            }

            // If we are at the end of a non-concurrent fragment, advance to the next one.
            fragment_end = old_fragments.end().@"0".fullOffset();
            if (fragment_end == range.start and fragment_end > fragment_start) {
                var fragment = old_fragments.item().?.clone(gpa);
                fragment.len = @intCast(fragment_end - fragment_start);
                fragment.insertion_offset += @intCast(fragment_start - old_fragments.start().@"0".fullOffset());
                new_insertions.append(gpa, InsertionFragment.insertNew(gpa, &fragment)) catch st.oom();
                new_ropes.pushFragment(&fragment, fragment.visible);
                new_fragments.push(gpa, fragment);
                old_fragments.next();
                fragment_start = old_fragments.start().@"0".fullOffset();
            }

            // Skip over insertions that are concurrent to this edit, but have a higher
            // lamport timestamp.
            while (old_fragments.item()) |fragment| {
                if (fragment_start == range.start and fragment.timestamp.order(timestamp) == .gt) {
                    new_ropes.pushFragment(fragment, fragment.visible);
                    new_fragments.push(gpa, fragment.clone(gpa));
                    old_fragments.next();
                    std.debug.assert(fragment_start == range.start);
                } else break;
            }
            std.debug.assert(fragment_start <= range.start);

            // Preserve any portion of the current fragment that precedes this range.
            if (fragment_start < range.start) {
                var prefix = old_fragments.item().?.clone(gpa);
                prefix.len = @intCast(range.start - fragment_start);
                prefix.insertion_offset += @intCast(fragment_start - old_fragments.start().@"0".fullOffset());
                prefix.setId(gpa, Locator.between(gpa, &new_fragments.summary.max_id, &prefix.id));
                new_insertions.append(gpa, InsertionFragment.insertNew(gpa, &prefix)) catch st.oom();
                fragment_start = range.start;
                new_ropes.pushFragment(&prefix, prefix.visible);
                new_fragments.push(gpa, prefix);
            }

            // Insert the new text before any existing fragments within the range.
            if (text.len > 0) {
                var old_start = old_fragments.start().@"1";
                if (old_fragments.item()) |f| {
                    if (f.visible) old_start += fragment_start - old_fragments.start().@"0".fullOffset();
                }
                const new_start = new_fragments.summary.text.visible;
                const next_fragment_id = if (old_fragments.item()) |f| &f.id else &Locator.max;
                pushFragmentsForInsertion(gpa, text, timestamp, &insertion_offset, &new_fragments, &new_insertions, &insertion_slices, &new_ropes, next_fragment_id, timestamp);
                edits_patch.push(gpa, .init(old_start, old_start, new_start, new_start + text.len));
            }

            // Advance through every fragment that intersects this range, marking the
            // intersecting portions as deleted.
            while (fragment_start < range.end) {
                const fragment = old_fragments.item().?;
                const fragment_end_ = old_fragments.end().@"0".fullOffset();
                var intersection = fragment.clone(gpa);
                const intersection_end = @min(range.end, fragment_end_);
                if (edit_version.observed(fragment.timestamp)) {
                    intersection.len = @intCast(intersection_end - fragment_start);
                    intersection.insertion_offset += @intCast(fragment_start - old_fragments.start().@"0".fullOffset());
                    intersection.setId(gpa, Locator.between(gpa, &new_fragments.summary.max_id, &intersection.id));
                    if (fragment.wasVisible(edit_version, &s.undo_map)) {
                        intersection.pushDeletion(gpa, timestamp);
                        intersection.visible = false;
                        insertion_slices.append(gpa, .fromFragment(timestamp, &intersection)) catch st.oom();
                    }
                }
                if (intersection.len > 0) {
                    if (fragment.visible and !intersection.visible) {
                        const old_start = old_fragments.start().@"1" + (fragment_start - old_fragments.start().@"0".fullOffset());
                        const new_start = new_fragments.summary.text.visible;
                        edits_patch.push(gpa, .init(old_start, old_start + intersection.len, new_start, new_start));
                    }
                    new_insertions.append(gpa, InsertionFragment.insertNew(gpa, &intersection)) catch st.oom();
                    new_ropes.pushFragment(&intersection, fragment.visible);
                    new_fragments.push(gpa, intersection);
                    fragment_start = intersection_end;
                } else {
                    intersection.deinit(gpa);
                }
                if (fragment_end_ <= range.end) old_fragments.next();
            }
        }

        // If the current fragment has been partially consumed, then consume the rest of it
        // and advance to the next fragment before slicing.
        if (fragment_start > old_fragments.start().@"0".fullOffset()) {
            const fragment_end = old_fragments.end().@"0".fullOffset();
            if (fragment_end > fragment_start) {
                var suffix = old_fragments.item().?.clone(gpa);
                suffix.len = @intCast(fragment_end - fragment_start);
                suffix.insertion_offset += @intCast(fragment_start - old_fragments.start().@"0".fullOffset());
                new_insertions.append(gpa, InsertionFragment.insertNew(gpa, &suffix)) catch st.oom();
                new_ropes.pushFragment(&suffix, suffix.visible);
                new_fragments.push(gpa, suffix);
            }
            old_fragments.next();
        }

        const suffix = old_fragments.suffix();
        new_ropes.append(suffix.summary().text);
        new_fragments.append(gpa, suffix);
        const visible_text, const deleted_text = new_ropes.finish();
        old_fragments.deinit();

        s.fragments.deinit(gpa);
        s.fragments = new_fragments.toSumTree(gpa);
        s.visible_text.deinit(gpa);
        s.visible_text = visible_text;
        s.deleted_text.deinit(gpa);
        s.deleted_text = deleted_text;
        editInsertions(gpa, &s.insertions, &new_insertions);
        s.insertion_slices.extend(gpa, insertion_slices.items);
        b.subscriptions.publish(gpa, edits_patch.items());
    }

    /// The ids of the fragments the edits inserted or deleted, in order (with repeats);
    /// they point into the insertions tree. The caller owns the slice.
    fn fragmentIdsForEdits(b: *const Buffer, gpa: Allocator, edit_ids: []const Lamport) []*const Locator {
        // Get all of the insertion slices changed by the given edits.
        var insertion_slices: std.ArrayList(InsertionSlice) = .empty;
        defer insertion_slices.deinit(gpa);
        for (edit_ids) |edit_id| {
            const first: InsertionSlice = .{ .edit_id = edit_id, .insertion_id = .min, .range_start = 0, .range_end = 0 };
            var it = b.snapshot.insertion_slices.iterFrom(no_alloc, &first);
            defer it.deinit();
            while (it.next()) |slice| {
                if (!slice.edit_id.eql(edit_id)) break;
                insertion_slices.append(gpa, slice.*) catch st.oom();
            }
        }
        std.mem.sort(InsertionSlice, insertion_slices.items, {}, struct {
            fn lessThan(_: void, x: InsertionSlice, y: InsertionSlice) bool {
                const o = x.insertion_id.order(y.insertion_id);
                if (o != .eq) return o == .lt;
                if (x.range_start != y.range_start) return x.range_start < y.range_start;
                return x.range_end > y.range_end;
            }
        }.lessThan);

        // Get all of the fragments corresponding to these insertion slices.
        var fragment_ids: std.ArrayList(*const Locator) = .empty;
        var insertions_cursor = b.snapshot.insertions.cursor(InsertionFragmentKey, no_alloc, {});
        defer insertions_cursor.deinit();
        for (insertion_slices.items) |insertion_slice| {
            const start = insertions_cursor.start();
            if (!insertion_slice.insertion_id.eql(start.timestamp) or insertion_slice.range_start > start.split_offset) {
                _ = insertions_cursor.seekForward(&InsertionFragmentKey{
                    .timestamp = insertion_slice.insertion_id,
                    .split_offset = insertion_slice.range_start,
                }, .left);
            }
            while (insertions_cursor.item()) |item| {
                if (!item.timestamp.eql(insertion_slice.insertion_id) or item.split_offset >= insertion_slice.range_end) break;
                fragment_ids.append(gpa, &item.fragment_id) catch st.oom();
                insertions_cursor.next();
            }
        }
        std.mem.sort(*const Locator, fragment_ids.items, {}, struct {
            fn lessThan(_: void, x: *const Locator, y: *const Locator) bool {
                return x.order(y.*) == .lt;
            }
        }.lessThan);
        return fragment_ids.toOwnedSlice(gpa) catch st.oom();
    }

    fn applyUndo(b: *Buffer, gpa: Allocator, undo_op: *const UndoOperation) void {
        const s = &b.snapshot;
        s.undo_map.insert(gpa, undo_op);

        var edits: Patch(usize) = .empty;
        defer edits.deinit(gpa);
        var old_fragments = s.fragments.cursor(st.Dimensions(LastId, VisibleLen, st.Unit), gpa, null);
        var new_fragments = FragmentTree.init(gpa, null);
        var new_ropes = RopeBuilder.init(gpa, &s.visible_text, &s.deleted_text);

        const edit_ids = gpa.alloc(Lamport, undo_op.counts.len) catch st.oom();
        defer gpa.free(edit_ids);
        for (edit_ids, undo_op.counts) |*id, c| id.* = c.edit_id;
        const fragment_ids = b.fragmentIdsForEdits(gpa, edit_ids);
        defer gpa.free(fragment_ids);

        for (fragment_ids) |fragment_id| {
            const preceding_fragments = old_fragments.slice(&IdTarget{ .id = fragment_id }, .left);
            new_ropes.append(preceding_fragments.summary().text);
            new_fragments.append(gpa, preceding_fragments, null);

            if (old_fragments.item()) |old| {
                var fragment = old.clone(gpa);
                const fragment_was_visible = fragment.visible;

                fragment.visible = fragment.isVisible(&s.undo_map);
                fragment.max_undos.observe(gpa, undo_op.timestamp) catch st.oom();

                const old_start = old_fragments.start().@"1";
                const new_start = new_fragments.summary().text.visible;
                if (fragment_was_visible and !fragment.visible) {
                    edits.push(gpa, .init(old_start, old_start + fragment.len, new_start, new_start));
                } else if (!fragment_was_visible and fragment.visible) {
                    edits.push(gpa, .init(old_start, old_start, new_start, new_start + fragment.len));
                }
                new_ropes.pushFragment(&fragment, fragment_was_visible);
                new_fragments.push(gpa, fragment, null);

                old_fragments.next();
            }
        }

        const suffix = old_fragments.suffix();
        new_ropes.append(suffix.summary().text);
        new_fragments.append(gpa, suffix, null);

        old_fragments.deinit();
        const visible_text, const deleted_text = new_ropes.finish();
        s.fragments.deinit(gpa);
        s.fragments = new_fragments;
        s.visible_text.deinit(gpa);
        s.visible_text = visible_text;
        s.deleted_text.deinit(gpa);
        s.deleted_text = deleted_text;
        b.subscriptions.publish(gpa, edits.items());
    }

    fn flushDeferredOps(b: *Buffer, gpa: Allocator) void {
        b.deferred_replicas.clearRetainingCapacity();
        var drained = b.deferred_ops.drain(gpa);
        defer drained.deinit(gpa);
        var deferred: std.ArrayList(Operation) = .empty;
        defer deferred.deinit(gpa);
        var it = drained.iter();
        while (it.next()) |op| {
            if (b.canApplyOp(op)) {
                b.applyOp(gpa, op);
            } else {
                b.deferred_replicas.put(gpa, op.replicaId(), {}) catch st.oom();
                deferred.append(gpa, op.clone(gpa)) catch st.oom();
            }
        }
        b.deferred_ops.insert(gpa, deferred.items);
    }

    fn canApplyOp(b: *const Buffer, op: *const Operation) bool {
        if (b.deferred_replicas.contains(op.replicaId())) return false;
        return b.snapshot.version.observedAll(switch (op.*) {
            inline else => |*o| &o.version,
        });
    }

    pub fn peekUndoStack(b: *const Buffer) ?*const HistoryEntry {
        const stack = b.history.undo_stack.items;
        return if (stack.len > 0) &stack[stack.len - 1] else null;
    }

    pub fn peekRedoStack(b: *const Buffer) ?*const HistoryEntry {
        const stack = b.history.redo_stack.items;
        return if (stack.len > 0) &stack[stack.len - 1] else null;
    }

    pub fn startTransaction(b: *Buffer, gpa: Allocator) ?TransactionId {
        return b.startTransactionAt(gpa, b.now());
    }

    pub fn startTransactionAt(b: *Buffer, gpa: Allocator, at: Instant) ?TransactionId {
        return b.history.startTransaction(gpa, b.version(gpa), at, &b.lamport_clock);
    }

    /// A transaction that ended, and the version it started at (which the caller owns).
    pub const EndedTransaction = struct {
        id: TransactionId,
        since: clock.Global,
    };

    pub fn endTransaction(b: *Buffer, gpa: Allocator) ?EndedTransaction {
        return b.endTransactionAt(gpa, b.now());
    }

    pub fn endTransactionAt(b: *Buffer, gpa: Allocator, at: Instant) ?EndedTransaction {
        const entry = b.history.endTransaction(gpa, at) orelse return null;
        const since = entry.transaction.start.clone(gpa) catch st.oom();
        const id = b.history.group(gpa).?;
        return .{ .id = id, .since = since };
    }

    /// Stops later transactions from grouping with the last one, and returns it.
    pub fn finalizeLastTransaction(b: *Buffer, gpa: Allocator) ?*const Transaction {
        return b.history.finalizeLastTransaction(gpa);
    }

    pub fn groupUntilTransaction(b: *Buffer, gpa: Allocator, transaction_id: TransactionId) void {
        b.history.groupUntil(gpa, transaction_id);
    }

    pub fn baseText(b: *const Buffer) *const Rope {
        return &b.history.base_text;
    }

    pub fn operations(b: *const Buffer) *const tree_map.TreeMap(Lamport, Operation) {
        return &b.history.operations;
    }

    /// An undone (or redone) transaction and the operation that did it (the caller's).
    pub const UndoResult = struct {
        id: TransactionId,
        op: Operation,
    };

    pub fn undo(b: *Buffer, gpa: Allocator) ?UndoResult {
        const entry = b.history.popUndo(gpa) orelse return null;
        const transaction = entry.transaction.clone(gpa);
        const id = transaction.id;
        return .{ .id = id, .op = b.undoOrRedo(gpa, transaction) };
    }

    pub fn undoTransaction(b: *Buffer, gpa: Allocator, transaction_id: TransactionId) ?Operation {
        const entry = b.history.removeFromUndo(gpa, transaction_id) orelse return null;
        return b.undoOrRedo(gpa, entry.transaction.clone(gpa));
    }

    /// Undoes the transactions from `transaction_id` on; the caller owns the operations.
    pub fn undoToTransaction(b: *Buffer, gpa: Allocator, transaction_id: TransactionId) []Operation {
        return b.undoOrRedoEach(gpa, b.history.removeFromUndoUntil(gpa, transaction_id));
    }

    fn undoOrRedoEach(b: *Buffer, gpa: Allocator, entries: []const HistoryEntry) []Operation {
        const transactions = gpa.alloc(Transaction, entries.len) catch st.oom();
        defer gpa.free(transactions);
        for (transactions, entries) |*t, *e| t.* = e.transaction.clone(gpa);
        const ops = gpa.alloc(Operation, entries.len) catch st.oom();
        for (ops, transactions) |*op, t| op.* = b.undoOrRedo(gpa, t);
        return ops;
    }

    /// Removes a transaction from the history, returning it (the caller's).
    pub fn forgetTransaction(b: *Buffer, transaction_id: TransactionId) ?Transaction {
        return b.history.forget(transaction_id);
    }

    pub fn getTransaction(b: *const Buffer, transaction_id: TransactionId) ?*const Transaction {
        return b.history.transaction(transaction_id);
    }

    pub fn mergeTransactions(b: *Buffer, gpa: Allocator, transaction: TransactionId, destination: TransactionId) void {
        b.history.mergeTransactions(gpa, transaction, destination);
    }

    pub fn redo(b: *Buffer, gpa: Allocator) ?UndoResult {
        const entry = b.history.popRedo(gpa) orelse return null;
        const transaction = entry.transaction.clone(gpa);
        const id = transaction.id;
        return .{ .id = id, .op = b.undoOrRedo(gpa, transaction) };
    }

    /// Redoes the transactions up to `transaction_id`; the caller owns the operations.
    pub fn redoToTransaction(b: *Buffer, gpa: Allocator, transaction_id: TransactionId) []Operation {
        return b.undoOrRedoEach(gpa, b.history.removeFromRedo(gpa, transaction_id));
    }

    /// Undoes (or redoes) `transaction` (moved in); the caller owns the operation.
    pub fn undoOrRedo(b: *Buffer, gpa: Allocator, transaction: Transaction) Operation {
        var t = transaction;
        defer t.deinit(gpa);
        var counts: std.ArrayList(UndoCount) = .empty;
        outer: for (t.edit_ids.items) |edit_id| {
            const count = b.snapshot.undo_map.undoCount(edit_id) +| 1;
            for (counts.items) |*c| if (c.edit_id.eql(edit_id)) {
                c.count = count;
                continue :outer;
            };
            counts.append(gpa, .{ .edit_id = edit_id, .count = count }) catch st.oom();
        }
        const op = b.undoOperations(gpa, counts.toOwnedSlice(gpa) catch st.oom());
        b.history.push(gpa, op.clone(gpa));
        return op;
    }

    /// Sets undo counts (moved in) as a new operation, which the caller owns.
    pub fn undoOperations(b: *Buffer, gpa: Allocator, counts: []UndoCount) Operation {
        const timestamp = b.lamport_clock.tick();
        const v = b.version(gpa);
        b.snapshot.version.observe(gpa, timestamp) catch st.oom();
        const op: UndoOperation = .{ .timestamp = timestamp, .version = v, .counts = counts };
        b.applyUndo(gpa, &op);
        return .{ .undo = op };
    }

    /// Pushes `transaction` (moved in) on the undo stack.
    pub fn pushTransaction(b: *Buffer, gpa: Allocator, transaction: Transaction, at: Instant) void {
        b.history.pushTransaction(gpa, transaction, at);
    }

    /// Pushes an empty transaction without clearing the redo stack: a parent to merge
    /// child transactions into.
    ///
    /// The caller removes it with `forgetTransaction` if no edits are merged into it, and
    /// otherwise ensures the redo stack is cleared — most easily by making the children with
    /// `startTransaction` and `endTransaction` and merging them in.
    pub fn pushEmptyTransaction(b: *Buffer, gpa: Allocator, at: Instant) TransactionId {
        return b.history.pushEmptyTransaction(gpa, b.version(gpa), at, &b.lamport_clock);
    }

    /// The ranges a transaction edited, measured in `D`; the caller owns them.
    pub fn editedRangesForTransactionId(b: *const Buffer, comptime D: type, gpa: Allocator, transaction_id: TransactionId) []Range(D.Value) {
        const t = b.history.transaction(transaction_id) orelse return &.{};
        return b.editedRangesForTransaction(D, gpa, t);
    }

    pub fn editedRangesForTransaction(b: *const Buffer, comptime D: type, gpa: Allocator, transaction: *const Transaction) []Range(D.Value) {
        return b.editedRangesForEditIds(D, gpa, transaction.edit_ids.items);
    }

    /// The ranges the edits inserted or deleted, adjacent ones merged, measured in `D`; the
    /// caller owns them.
    pub fn editedRangesForEditIds(b: *const Buffer, comptime D: type, gpa: Allocator, edit_ids: []const Lamport) []Range(D.Value) {
        const fragment_ids = b.fragmentIdsForEdits(gpa, edit_ids);
        defer gpa.free(fragment_ids);

        // Get the fragment ranges, combining adjacent ones.
        var offset_ranges: std.ArrayList(Range(usize)) = .empty;
        defer offset_ranges.deinit(gpa);
        var cursor = b.snapshot.fragments.cursor(st.Dimensions(LastId, VisibleLen, st.Unit), no_alloc, null);
        defer cursor.deinit();
        for (fragment_ids) |fragment_id| {
            _ = cursor.seekForward(&IdTarget{ .id = fragment_id }, .left);
            const fragment = cursor.item() orelse continue;
            const start_offset = cursor.start().@"1";
            const end_offset = start_offset + if (fragment.visible) fragment.len else 0;
            const items = offset_ranges.items;
            if (items.len > 0 and items[items.len - 1].end == start_offset) {
                items[items.len - 1].end = end_offset;
            } else {
                offset_ranges.append(gpa, .init(start_offset, end_offset)) catch st.oom();
            }
        }

        // Convert to the desired text dimension.
        const out = gpa.alloc(Range(D.Value), offset_ranges.items.len) catch st.oom();
        var position = D.zero();
        var rope_cursor = b.snapshot.visible_text.cursor(no_alloc, 0);
        defer rope_cursor.deinit();
        for (out, offset_ranges.items) |*o, range| {
            D.addAssign(&position, &rope_cursor.summary(D, range.start));
            const start = position;
            D.addAssign(&position, &rope_cursor.summary(D, range.end));
            o.* = .init(start, position);
        }
        return out;
    }

    /// A subscription to the edits of this buffer, by byte offset.
    pub fn subscribe(b: *Buffer, gpa: Allocator) Subscription(usize) {
        return b.subscriptions.subscribe(gpa);
    }

    /// A snapshot (the caller's) with `edits` applied, leaving this buffer as it is.
    pub fn snapshotWithEdits(b: *Buffer, gpa: Allocator, edits: []const EditSpec) EditedBufferSnapshot {
        var snapshot = b.snapshot.clone(gpa);
        const base_version = b.version(gpa);
        const offsets = snapshot.editsToOffsets(gpa, edits);
        defer gpa.free(offsets);
        if (offsets.len == 0) return .{ .base_version = base_version, .snapshot = snapshot, .did_edit = false };
        const timestamp = b.lamport_clock.tick();
        var result = snapshot.applyEditInternal(gpa, offsets, timestamp);
        result.op.deinit(gpa);
        result.patch.deinit(gpa);
        snapshot.version.observe(gpa, timestamp) catch st.oom();
        return .{ .base_version = base_version, .snapshot = snapshot, .did_edit = true };
    }

    /// Moves to a snapshot from `snapshotWithEdits` (moved in), which must have started at
    /// the current version.
    pub fn fastForward(b: *Buffer, gpa: Allocator, edited: EditedBufferSnapshot) void {
        var e = edited;
        defer e.base_version.deinit(gpa);
        if (b.snapshot.version.changedSince(&e.base_version)) @panic("buffer cannot be fast-forwarded");
        b.snapshot.deinit(gpa);
        b.snapshot = e.snapshot;
        var it = b.snapshot.version.iterator();
        while (it.next()) |timestamp| b.lamport_clock.observe(timestamp);
    }

    // ----------------------------------------------------------------------------------
    // Test support

    /// Checks that the fragment and insertion trees agree with each other and the text.
    pub fn checkInvariants(b: *const Buffer, gpa: Allocator) void {
        const s = &b.snapshot;
        // Every fragment is ordered by locator in the fragment tree and corresponds to an
        // insertion fragment in the insertions tree.
        var prev_fragment_id: Locator = .min;
        defer prev_fragment_id.deinit(gpa);
        var fragments = s.fragments.iter();
        while (fragments.next()) |fragment| {
            std.debug.assert(fragment.id.order(prev_fragment_id) == .gt);
            prev_fragment_id.assign(gpa, &fragment.id);
            const insertion_fragment = s.insertions.get(no_alloc, &.{ .timestamp = fragment.timestamp, .split_offset = fragment.insertion_offset }, {}).?;
            if (!insertion_fragment.fragment_id.eql(&fragment.id)) {
                std.debug.panic("fragment: {f}\ninsertion: {f}", .{ fragment.id, insertion_fragment.fragment_id });
            }
        }

        var cursor = s.fragments.cursor(LastId, no_alloc, null);
        defer cursor.deinit();
        var insertions = s.insertions.iter();
        while (insertions.next()) |insertion_fragment| {
            _ = cursor.seek(&IdTarget{ .id = &insertion_fragment.fragment_id }, .left);
            const fragment = cursor.item().?;
            std.debug.assert(insertion_fragment.fragment_id.eql(&fragment.id));
            std.debug.assert(insertion_fragment.split_offset == fragment.insertion_offset);
        }

        const fragment_summary = s.fragments.summary();
        std.debug.assert(fragment_summary.text.visible == s.visible_text.len());
        std.debug.assert(fragment_summary.text.deleted == s.deleted_text.len());

        const t = s.text(gpa);
        defer gpa.free(t);
        std.debug.assert(std.mem.indexOf(u8, t, "\r\n") == null);
    }

    /// A random range of whole characters from at least `start_offset`.
    pub fn randomByteRange(b: *const Buffer, start_offset: usize, rng: std.Random) Range(usize) {
        const end = b.snapshot.clipOffset(rng.intRangeAtMost(usize, start_offset, b.snapshot.len()), .right);
        const start = b.snapshot.clipOffset(rng.intRangeAtMost(usize, start_offset, end), .right);
        return .init(start, end);
    }

    /// Up to `edit_count` random edits, ordered and disjoint; the caller owns them and their
    /// text (free with `freeEdits`).
    pub fn getRandomEdits(b: *const Buffer, gpa: Allocator, rng: std.Random, edit_count: usize) []EditSpec {
        var edits: std.ArrayList(EditSpec) = .empty;
        var last_end: ?usize = null;
        for (0..edit_count) |_| {
            if (last_end) |e| if (e >= b.snapshot.len()) break;
            const new_start = if (last_end) |e| e + 1 else 0;
            const range = b.randomByteRange(new_start, rng);
            last_end = range.end;

            const new_text_len = rng.uintLessThan(usize, 10);
            var new_text: std.ArrayList(u8) = .empty;
            for (0..new_text_len) |_| {
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(randomChar(rng), &buf) catch unreachable;
                new_text.appendSlice(gpa, buf[0..n]) catch st.oom();
            }
            edits.append(gpa, .{ .start = range.start, .end = range.end, .text = new_text.toOwnedSlice(gpa) catch st.oom() }) catch st.oom();
        }
        return edits.toOwnedSlice(gpa) catch st.oom();
    }

    pub fn freeEdits(gpa: Allocator, edits: []EditSpec) void {
        for (edits) |e| gpa.free(e.text);
        gpa.free(edits);
    }

    pub const RandomEdit = struct {
        /// The edits, with their text as the buffer normalized it.
        edits: []EditSpec,
        op: Operation,

        pub fn deinit(r: *RandomEdit, gpa: Allocator) void {
            freeEdits(gpa, r.edits);
            r.op.deinit(gpa);
        }
    };

    pub fn randomlyEdit(b: *Buffer, gpa: Allocator, rng: std.Random, edit_count: usize) RandomEdit {
        const edits = b.getRandomEdits(gpa, rng, edit_count);
        const op = b.edit(gpa, edits);
        const new_text = op.edit.new_text;
        std.debug.assert(edits.len == new_text.len);
        for (edits, new_text) |*e, t| {
            gpa.free(e.text);
            e.text = gpa.dupe(u8, t) catch st.oom();
        }
        return .{ .edits = edits, .op = op };
    }

    /// Undoes or redoes up to five random transactions; the caller owns the operations.
    pub fn randomlyUndoRedo(b: *Buffer, gpa: Allocator, rng: std.Random) []Operation {
        var ops: std.ArrayList(Operation) = .empty;
        for (0..rng.intRangeAtMost(usize, 1, 5)) |_| {
            const stack = b.history.undo_stack.items;
            if (stack.len == 0) continue;
            const transaction = stack[rng.uintLessThan(usize, stack.len)].transaction.clone(gpa);
            ops.append(gpa, b.undoOrRedo(gpa, transaction)) catch st.oom();
        }
        return ops.toOwnedSlice(gpa) catch st.oom();
    }
};

/// A snapshot edited apart from its buffer, and the version it started at.
pub const EditedBufferSnapshot = struct {
    base_version: clock.Global,
    snapshot: BufferSnapshot,
    did_edit: bool,

    pub fn deinit(e: *EditedBufferSnapshot, gpa: Allocator) void {
        e.base_version.deinit(gpa);
        e.snapshot.deinit(gpa);
    }
};

/// A random character, mostly letters and newlines, some wide and some outside the BMP
/// (Rust's `RandomCharIter`).
pub fn randomChar(rng: std.Random) u21 {
    return switch (rng.intRangeAtMost(u8, 0, 100)) {
        0...20 => '\n',
        21...30 => ' ',
        31...35 => '\t',
        36...80 => rng.intRangeAtMost(u8, 'a', 'z'),
        81...90 => ([_]u21{ 'é', 'α', '日', '語', '✅' })[rng.uintLessThan(usize, 5)],
        else => ([_]u21{ '🏀', '🍐', '🏳', '😀', '🦀' })[rng.uintLessThan(usize, 5)],
    };
}
