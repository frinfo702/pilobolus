//! What language servers see of the server's documents: opens, changes, saves and closes
//! since the last call, as cheap snapshots. Port of the tracking part of
//! `crates/editor_server/src/lsp_sync.rs`; the diagnostics servers send back come with the
//! marks they draw.

const std = @import("std");
const Allocator = std.mem.Allocator;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const clock = @import("../clock/clock.zig");

/// Per-server record of what the language servers were last told.
pub const Tracking = struct {
    gpa: Allocator,
    enabled: bool = false,
    synced: std.AutoHashMapUnmanaged(u64, Synced) = .empty,
    saved: std.ArrayList(u64) = .empty,

    /// What a synced document was last sent as.
    pub const Synced = struct { path: []u8, version: clock.Global };

    pub fn init(gpa: Allocator) Tracking {
        return .{ .gpa = gpa };
    }

    pub fn deinit(t: *Tracking) void {
        var it = t.synced.valueIterator();
        while (it.next()) |e| {
            t.gpa.free(e.path);
            e.version.deinit(t.gpa);
        }
        t.synced.deinit(t.gpa);
        t.saved.deinit(t.gpa);
    }

    /// Starts (or stops) reporting document changes for language servers.
    pub fn setEnabled(t: *Tracking, on: bool) void {
        t.enabled = on;
        if (on) return;
        var it = t.synced.valueIterator();
        while (it.next()) |e| {
            t.gpa.free(e.path);
            e.version.deinit(t.gpa);
        }
        t.synced.clearRetainingCapacity();
        t.saved.clearRetainingCapacity();
    }

    /// A save the servers should hear of (after the save, when tracking is on).
    pub fn noteSaved(t: *Tracking, doc: u64) void {
        if (t.enabled) t.saved.append(t.gpa, doc) catch oom();
    }
};
