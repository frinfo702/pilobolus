//! Captured shell commands: one read-only `*capture*` buffer the records stream into, as
//!
//! ```text
//! $ cargo test
//! <output>
//! [exit 101]          (only for a failure or an unknown status)
//! ```
//!
//! Port of `crates/editor_server/src/capture.rs` (the store: the server owns the buffer and
//! the commands that fill it). The oldest records go when `capture.max_records` or
//! `capture.max_bytes` is passed; nothing is written to disk.

const std = @import("std");
const Allocator = std.mem.Allocator;
const oom = @import("../sum_tree/sum_tree.zig").oom;

/// One command's place in the buffer.
pub const RecordMeta = struct {
    id: u64,
    /// Owned.
    command: []u8,
    /// Owned.
    cwd: ?[]u8,
    /// Absolute offsets (see `Store.evicted`) of the header and of the output.
    start: usize,
    out_start: usize,
    exit_code: ?i32,
    finished: bool,
    started_ms: u64,

    fn deinit(r: *RecordMeta, gpa: Allocator) void {
        gpa.free(r.command);
        if (r.cwd) |c| gpa.free(c);
    }
};

/// The capture buffer and the records in it. The server owns the buffer; this owns the
/// records' bookkeeping.
pub const Store = struct {
    doc: ?u64 = null,
    records: std.ArrayList(RecordMeta) = .empty,
    /// Bytes removed from the front of the buffer so far: offset `o` in the buffer is
    /// absolute offset `o + evicted`.
    evicted: usize = 0,

    pub fn deinit(s: *Store, gpa: Allocator) void {
        for (s.records.items) |*r| r.deinit(gpa);
        s.records.deinit(gpa);
    }

    /// The record whose command `id` names, while it still runs.
    pub fn unfinished(s: *Store, id: u64) ?usize {
        for (s.records.items, 0..) |r, i| {
            if (r.id == id and !r.finished) return i;
        }
        return null;
    }

    /// The first record, once the oldest have gone.
    pub fn front(s: *Store) ?*RecordMeta {
        return if (s.records.items.len > 0) &s.records.items[0] else null;
    }

    /// Drops the oldest record (the caller keeps `evicted` and the buffer in step).
    pub fn popFront(s: *Store, gpa: Allocator) void {
        const r = s.records.orderedRemove(0);
        var m = r;
        m.deinit(gpa);
    }

    /// Appends a record at absolute offsets `start` and `out_start`.
    pub fn appendRecord(s: *Store, gpa: Allocator, r: RecordMeta) void {
        s.records.append(gpa, r) catch oom();
    }
};
