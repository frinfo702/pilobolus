//! Navigation in views: goto definition and friends, the floating picker, hover, the jump
//! list, and opening `path:line:col` under the cursor. Port of
//! `crates/editor_server/src/nav.rs` (so far without captured output: `:output` is not in
//! this server yet, so `gf` looks only at the document's directory and the workspace root).
//!
//! Anything that needs the index or a language server becomes a `Job.view`; its answer comes
//! back through `Server.finishViewQuery`, usually a few milliseconds later, and is dropped if
//! the view has moved on since (its token no longer matches).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const rope_mod = @import("../rope/rope.zig");
const protocol = @import("../protocol/root.zig");
const command = @import("../core/command.zig");
const names = @import("../index/names.zig");

const Rope = rope_mod.Rope;
const Point = rope_mod.Point;
const view = protocol.view;
const DocumentId = view.DocumentId;
const TextPoint = view.TextPoint;
const NavCommand = command.NavCommand;

/// Rows of picker items sent to the client.
pub const PICKER_ROWS: usize = 12;

/// A place to jump to. `path` is owned by the holder.
pub const Location = struct {
    path: []const u8,
    line: u32,
    col: u32,
};

/// A place in an open document (jump list entries).
pub const Jump = struct {
    doc: DocumentId,
    point: Point,
};

/// Back/forward history of jumps, per view. The jumps are owned by the list.
pub const JumpList = struct {
    gpa: Allocator,
    jumps: std.ArrayList(Jump) = .empty,
    pos: usize = 0,

    pub fn deinit(l: *JumpList) void {
        l.jumps.deinit(l.gpa);
    }

    pub fn push(l: *JumpList, from: Jump) void {
        l.jumps.shrinkRetainingCapacity(l.pos);
        if (l.jumps.items.len > 0 and std.meta.eql(l.jumps.items[l.jumps.items.len - 1], from)) {
            l.pos = l.jumps.items.len;
            return;
        }
        l.jumps.append(l.gpa, from) catch oom();
        if (l.jumps.items.len > 100) {
            _ = l.jumps.orderedRemove(0);
        }
        l.pos = l.jumps.items.len;
    }

    pub fn back(l: *JumpList, current: Jump) ?Jump {
        if (l.pos == 0) return null;
        if (l.pos == l.jumps.items.len) l.jumps.append(l.gpa, current) catch oom();
        l.pos -= 1;
        return l.jumps.items[l.pos];
    }

    pub fn forward(l: *JumpList) ?Jump {
        if (l.pos + 1 >= l.jumps.items.len) return null;
        l.pos += 1;
        return l.jumps.items[l.pos];
    }
};

/// What a live picker asks the index again about.
pub const LiveKind = enum { symbols, grep };

pub const PickerEntry = struct {
    /// Owned by the picker.
    label: []const u8,
    /// Owned by the picker.
    detail: []const u8,
    loc: Location,
    /// An open buffer to switch to (the buffer picker) instead of `loc`.
    doc: ?DocumentId = null,
};

/// What a goto command is called in a picker's title and the "no … found" status.
pub fn titleFor(cmd: NavCommand) []const u8 {
    return switch (cmd) {
        .definition => "definitions",
        .type_definition => "type definitions",
        .implementation => "implementations",
        .references => "references",
        else => "results",
    };
}

/// The floating picker of a view. It owns its strings and entries.
pub const Picker = struct {
    gpa: Allocator,
    /// Owned.
    title: []const u8,
    query: std.ArrayList(u8) = .empty,
    cursor: usize = 0,
    /// null filters `entries` locally; a live kind asks the index again as the query changes.
    live: ?LiveKind,
    entries: std.ArrayList(PickerEntry) = .empty,
    visible: std.ArrayList(usize) = .empty,
    selected: usize = 0,
    scroll: usize = 0,
    loading: bool = false,
    token: u64 = 0,

    pub fn init(gpa: Allocator, title: []const u8, live: ?LiveKind, entries: []const PickerEntry) Picker {
        var p: Picker = .{
            .gpa = gpa,
            .title = gpa.dupe(u8, title) catch oom(),
            .live = live,
        };
        for (entries) |e| {
            p.entries.append(gpa, .{
                .label = gpa.dupe(u8, e.label) catch oom(),
                .detail = gpa.dupe(u8, e.detail) catch oom(),
                .loc = .{ .path = gpa.dupe(u8, e.loc.path) catch oom(), .line = e.loc.line, .col = e.loc.col },
                .doc = e.doc,
            }) catch oom();
        }
        p.refilter();
        return p;
    }

    pub fn deinit(p: *Picker) void {
        p.gpa.free(p.title);
        p.query.deinit(p.gpa);
        for (p.entries.items) |e| {
            p.gpa.free(e.label);
            p.gpa.free(e.detail);
            p.gpa.free(e.loc.path);
        }
        p.entries.deinit(p.gpa);
        p.visible.deinit(p.gpa);
    }

    pub fn refilter(p: *Picker) void {
        var q: [256]u8 = undefined;
        const n = @min(p.query.items.len, q.len);
        for (q[0..n], p.query.items[0..n]) |*o, c| o.* = std.ascii.toLower(c);
        p.visible.clearRetainingCapacity();
        if (p.live != null or n == 0) {
            for (0..p.entries.items.len) |i| p.visible.append(p.gpa, i) catch oom();
        } else {
            var scored: std.ArrayList(struct { score: i64, index: usize }) = .empty;
            defer scored.deinit(p.gpa);
            var hay: std.ArrayList(u8) = .empty;
            defer hay.deinit(p.gpa);
            for (p.entries.items, 0..) |e, i| {
                // The file picker's entries have no detail: no copy per entry and key.
                const text = if (e.detail.len == 0) e.label else blk: {
                    hay.clearRetainingCapacity();
                    hay.print(p.gpa, "{s} {s}", .{ e.label, e.detail }) catch oom();
                    break :blk hay.items;
                };
                if (names.fuzzyScore(text, q[0..n])) |s| scored.append(p.gpa, .{ .score = s, .index = i }) catch oom();
            }
            std.mem.sort(@TypeOf(scored.items[0]), scored.items, {}, struct {
                fn lessThan(_: void, a: @TypeOf(scored.items[0]), b: @TypeOf(scored.items[0])) bool {
                    return a.score > b.score or (a.score == b.score and a.index < b.index);
                }
            }.lessThan);
            for (scored.items) |s| p.visible.append(p.gpa, s.index) catch oom();
        }
        p.selected = 0;
        p.scroll = 0;
    }

    pub fn moveSelection(p: *Picker, delta: isize) void {
        const n = p.visible.items.len;
        if (n == 0) return;
        const d: i64 = delta;
        p.selected = @intCast(@mod(@as(i64, @intCast(p.selected)) + d, @as(i64, @intCast(n))));
        if (p.selected < p.scroll) {
            p.scroll = p.selected;
        } else if (p.selected >= p.scroll + PICKER_ROWS) {
            p.scroll = p.selected + 1 - PICKER_ROWS;
        }
    }

    pub fn current(p: *const Picker) ?*const PickerEntry {
        if (p.selected >= p.visible.items.len) return null;
        return &p.entries.items[p.visible.items[p.selected]];
    }

    /// The picker the client is sent, allocated in `arena`.
    pub fn toView(p: *const Picker, arena: Allocator) view.PickerView {
        const first = @min(p.scroll, p.visible.items.len);
        const last = @min(first + PICKER_ROWS, p.visible.items.len);
        const items = arena.alloc(view.PickerItem, last - first) catch oom();
        for (items, p.visible.items[first..last]) |*o, i| {
            const e = p.entries.items[i];
            o.* = .{ .label = e.label, .detail = e.detail };
        }
        return .{
            .title = p.title,
            .query = p.query.items,
            .cursor_byte = @intCast(p.cursor),
            .items = items,
            .offset = @intCast(p.scroll),
            .selected = @intCast(p.selected),
            .total = @intCast(p.visible.items.len),
            .loading = p.loading,
        };
    }
};

/// What a view is waiting for.
pub const PendingNav = union(enum) {
    goto: NavCommand,
    document_symbols,
    files,
    hover: TextPoint,
};

/// Per-view navigation state. Everything in it is owned and freed by `deinit`.
pub const NavState = struct {
    picker: ?Picker = null,
    popup: ?view.PopupView = null,
    jumps: JumpList,
    pending: ?struct { token: u64, kind: PendingNav } = null,

    pub fn init(gpa: Allocator) NavState {
        return .{ .jumps = .{ .gpa = gpa } };
    }

    pub fn deinit(n: *NavState) void {
        if (n.picker) |*p| p.deinit();
        if (n.popup) |pop| freePopup(n.jumps.gpa, pop);
        n.jumps.deinit();
        n.* = undefined;
    }

    pub fn freePopup(gpa: Allocator, pop: view.PopupView) void {
        for (pop.lines) |l| gpa.free(l);
        gpa.free(pop.lines);
    }
};

/// Picker keys as `handle_picker_input` treats them.
pub const PickerAction = union(enum) {
    /// Redraw only.
    redraw,
    /// The query changed: a live picker requeries, a filtered one refilters.
    edited,
    close,
    accept: Location,
    /// The buffer picker's choice.
    switch_doc: DocumentId,
    /// A live picker's query changed and it needs a new job.
    requery,
};

const t = std.testing;

test "jump list goes back and forward" {
    var list: JumpList = .{ .gpa = t.allocator };
    defer list.deinit();
    const j = struct {
        fn f(row: u32) Jump {
            return .{ .doc = @fromBackingInt(1), .point = Point.init(row, 0) };
        }
    }.f;
    list.push(j(1));
    list.push(j(5));
    try t.expectEqual(j(5), list.back(j(9)).?);
    try t.expectEqual(j(1), list.back(j(5)).?);
    try t.expectEqual(@as(?Jump, null), list.back(j(1)));
    try t.expectEqual(j(5), list.forward().?);
    try t.expectEqual(j(9), list.forward().?);
    try t.expectEqual(@as(?Jump, null), list.forward());
    // A new jump drops the forward history.
    _ = list.back(j(9));
    list.push(j(5));
    try t.expectEqual(@as(?Jump, null), list.forward());
}

test "the picker filters and moves" {
    var p: Picker = .init(t.allocator, "results", null, &.{
        .{ .label = "main", .detail = "a.rs:1:1", .loc = .{ .path = "a.rs", .line = 0, .col = 0 } },
        .{ .label = "maintain", .detail = "b.rs:2:1", .loc = .{ .path = "b.rs", .line = 1, .col = 0 } },
        .{ .label = "unrelated", .detail = "c.rs:3:1", .loc = .{ .path = "c.rs", .line = 2, .col = 0 } },
    });
    defer p.deinit();
    try t.expectEqual(@as(usize, 3), p.visible.items.len);
    p.query.appendSlice(t.allocator, "main") catch oom();
    p.refilter();
    try t.expectEqual(@as(usize, 2), p.visible.items.len);
    try t.expectEqualStrings("main", p.entries.items[p.visible.items[0]].label);
    p.moveSelection(-1);
    try t.expectEqual(@as(usize, 1), p.selected);
    p.moveSelection(1);
    try t.expectEqual(@as(usize, 0), p.selected);
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const view_ = p.toView(arena_state.allocator());
    try t.expectEqualStrings("main", view_.query);
    try t.expectEqual(@as(u32, 2), view_.total);
}
