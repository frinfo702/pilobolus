//! Ported from zed-industries/zed@344bcda06a42124147911e689684d48a8853ef6b, the operation
//! types of `crates/text/src/text.rs` (vendored here as `crates/text`). GPL-3.0-or-later.

const std = @import("std");
const Allocator = std.mem.Allocator;
const st = @import("../sum_tree/sum_tree.zig");
const clock = @import("../clock/clock.zig");
const Range = @import("patch.zig").Range;

/// An offset into a buffer's full text: visible and deleted text alike (Rust's
/// `FullOffset`).
pub const FullOffset = usize;

/// An edit or an undo, as replicas exchange them.
pub const Operation = union(enum) {
    edit: EditOperation,
    undo: UndoOperation,

    pub fn deinit(op: *Operation, gpa: Allocator) void {
        switch (op.*) {
            inline else => |*o| o.deinit(gpa),
        }
        op.* = undefined;
    }

    pub fn clone(op: *const Operation, gpa: Allocator) Operation {
        return switch (op.*) {
            .edit => |*o| .{ .edit = o.clone(gpa) },
            .undo => |*o| .{ .undo = o.clone(gpa) },
        };
    }

    pub fn timestamp(op: *const Operation) clock.Lamport {
        return switch (op.*) {
            inline else => |*o| o.timestamp,
        };
    }

    /// As `timestamp` (Rust's `operation_queue::Operation::lamport_timestamp`).
    pub fn lamportTimestamp(op: *const Operation) clock.Lamport {
        return op.timestamp();
    }

    pub fn replicaId(op: *const Operation) clock.ReplicaId {
        return op.timestamp().replica_id;
    }

    pub fn asEdit(op: *const Operation) ?*const EditOperation {
        return switch (op.*) {
            .edit => |*o| o,
            .undo => null,
        };
    }

    pub fn isEdit(op: *const Operation) bool {
        return op.* == .edit;
    }

    pub fn eql(a: *const Operation, b: *const Operation) bool {
        return switch (a.*) {
            .edit => |*x| b.* == .edit and x.eql(&b.edit),
            .undo => |*x| b.* == .undo and x.eql(&b.undo),
        };
    }
};

/// Replaces `ranges` (in the full text of `version`) with `new_text`, one string per range.
pub const EditOperation = struct {
    timestamp: clock.Lamport,
    version: clock.Global,
    ranges: []Range(FullOffset),
    new_text: [][]const u8,

    pub fn deinit(op: *EditOperation, gpa: Allocator) void {
        op.version.deinit(gpa);
        gpa.free(op.ranges);
        for (op.new_text) |t| gpa.free(t);
        gpa.free(op.new_text);
        op.* = undefined;
    }

    pub fn clone(op: *const EditOperation, gpa: Allocator) EditOperation {
        const new_text = gpa.alloc([]const u8, op.new_text.len) catch st.oom();
        for (new_text, op.new_text) |*dst, src| dst.* = gpa.dupe(u8, src) catch st.oom();
        return .{
            .timestamp = op.timestamp,
            .version = op.version.clone(gpa) catch st.oom(),
            .ranges = gpa.dupe(Range(FullOffset), op.ranges) catch st.oom(),
            .new_text = new_text,
        };
    }

    pub fn eql(a: *const EditOperation, b: *const EditOperation) bool {
        if (!a.timestamp.eql(b.timestamp) or !a.version.eql(&b.version)) return false;
        if (a.ranges.len != b.ranges.len or a.new_text.len != b.new_text.len) return false;
        for (a.ranges, b.ranges) |x, y| if (x.start != y.start or x.end != y.end) return false;
        for (a.new_text, b.new_text) |x, y| if (!std.mem.eql(u8, x, y)) return false;
        return true;
    }
};

/// How many times an edit has been undone (and redone): odd counts are undone.
pub const UndoCount = struct {
    edit_id: clock.Lamport,
    count: u32,
};

/// Sets the undo counts of edits (Rust keeps them in a hash map; here no edit appears twice).
pub const UndoOperation = struct {
    timestamp: clock.Lamport,
    version: clock.Global,
    counts: []UndoCount,

    pub fn deinit(op: *UndoOperation, gpa: Allocator) void {
        op.version.deinit(gpa);
        gpa.free(op.counts);
        op.* = undefined;
    }

    pub fn clone(op: *const UndoOperation, gpa: Allocator) UndoOperation {
        return .{
            .timestamp = op.timestamp,
            .version = op.version.clone(gpa) catch st.oom(),
            .counts = gpa.dupe(UndoCount, op.counts) catch st.oom(),
        };
    }

    /// Equal counts in any order, as Rust's `HashMap` equality.
    pub fn eql(a: *const UndoOperation, b: *const UndoOperation) bool {
        if (!a.timestamp.eql(b.timestamp) or !a.version.eql(&b.version)) return false;
        if (a.counts.len != b.counts.len) return false;
        outer: for (a.counts) |x| {
            for (b.counts) |y| {
                if (x.edit_id.eql(y.edit_id)) {
                    if (x.count != y.count) return false;
                    continue :outer;
                }
            }
            return false;
        }
        return true;
    }
};
