//! What language servers see of the server's documents: opens, changes, saves and closes
//! since the last call, as cheap snapshots. Port of the tracking part of
//! `crates/editor_server/src/lsp_sync.rs`; the diagnostics servers send back come with the
//! marks they draw.

const std = @import("std");
const Allocator = std.mem.Allocator;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const clock = @import("../clock/clock.zig");
const text_mod = @import("../text/root.zig");
const text_ = @import("../text/text.zig");
const rope_mod = @import("../rope/rope.zig");
const protocol = @import("../protocol/root.zig");

const Anchor = text_mod.Anchor;
const Rope = rope_mod.Rope;
const Point = rope_mod.Point;
const Severity = protocol.events.Severity;
const MarkSpan = protocol.view.MarkSpan;
const MarkKind = protocol.view.MarkKind;

/// A diagnostic anchored in its document, so it moves with later edits. Positions are the
/// server's, in the text they were computed for.
pub const StoredDiagnostic = struct {
    start: Anchor,
    end: Anchor,
    severity: Severity,
    /// The message's first line (owned by the document's list).
    message: []const u8 = "",
};

/// Marks, gutter severity and end-of-line diagnostic for the rows `first..first + count` of
/// a document.
pub const RowMarks = struct {
    marks: []const MarkSpan = &.{},
    gutter: ?Severity = null,
    diagnostic: ?protocol.view.LineDiagnostic = null,
};

/// Marks and gutter severity of `diags` for rows `first..first + count`, allocated in
/// `arena`, and on each row the most severe diagnostic that starts there (the first of
/// them). Diagnostics that cannot be resolved in `snapshot` are skipped.
pub fn rowMarks(arena: Allocator, snapshot: *const text_mod.BufferSnapshot, diags: []const StoredDiagnostic, first: u32, count: usize) []RowMarks {
    const out = arena.alloc(RowMarks, count) catch oom();
    for (out) |*r| r.* = .{};
    if (diags.len == 0 or count == 0) return out;
    const rope = snapshot.asRope();
    const last = first + @as(u32, @intCast(count)) - 1;
    const lists = arena.alloc(std.ArrayList(MarkSpan), count) catch oom();
    for (lists) |*l| l.* = .empty;
    for (diags) |d| {
        if (!snapshot.canResolve(&d.start) or !snapshot.canResolve(&d.end)) continue;
        const s: Point = snapshot.summaryForAnchor(text_.dim.Point, &d.start);
        var e: Point = snapshot.summaryForAnchor(text_.dim.Point, &d.end);
        if (e.row < s.row or (e.row == s.row and e.column < s.column)) e = s;
        if (e.row < first or s.row > last) continue;
        const kind: MarkKind = .{ .diagnostic = d.severity };
        if (s.row >= first) {
            const at = &out[s.row - first].diagnostic;
            if (at.* == null or @backingInt(d.severity) < @backingInt(at.*.?.severity))
                at.* = .{ .severity = d.severity, .message = arena.dupe(u8, d.message) catch oom() };
        }
        var row = @max(s.row, first);
        while (row <= @min(e.row, last)) : (row += 1) {
            const len = rope.lineLen(row);
            const start: u32 = if (row == s.row) s.column else 0;
            const end: u32 = if (row == e.row) e.column else len;
            lists[row - first].append(arena, .{
                .start_byte = @min(start, len),
                .end_byte = @max(@min(end, len), @min(start, len)),
                .kind = kind,
            }) catch oom();
            if (out[row - first].gutter == null or @backingInt(d.severity) < @backingInt(out[row - first].gutter.?))
                out[row - first].gutter = d.severity;
        }
    }
    for (out, lists) |*r, *l| r.marks = l.items;
    return out;
}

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
