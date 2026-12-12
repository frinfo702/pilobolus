//! Runs the language-neutral end-to-end scenarios (`crates/pilobolus/tests/fixtures/*.snap`)
//! with the client, terminal and server; the scenarios were recorded from the earlier
//! the Rust ones: each case's final buffer and screen must be what the file expects.

const std = @import("std");
const t = std.testing;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Writer = Io.Writer;
const build_options = @import("build_options");
const protocol = @import("../protocol/root.zig");
const codec = protocol.codec;
const serde = protocol.serde;
const view = protocol.view;
const input = protocol.input;
const client_ = @import("../tui/client.zig");
const TuiClient = client_.TuiClient;
const ClientViewState = client_.ClientViewState;
const VirtualTerminal = @import("../tui/vt.zig").VirtualTerminal;
const AnsiRenderer = @import("../tui/renderer.zig").AnsiRenderer;
const server_ = @import("server.zig");
const Server = server_.Server;
const Outcome = server_.Outcome;

test "the .snap scenarios pass against the server at full size" {
    // Outside writes land by fragment boundaries, which the small build moves.
    if (build_options.small_sizes) return error.SkipZigTest;
    const gpa = t.allocator;
    var dir = try Io.Dir.cwd().openDir(t.io, build_options.snap_dir, .{ .iterate = true });
    defer dir.close(t.io);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    var it = dir.iterate();
    while (try it.next(t.io)) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".snap")) try names.append(gpa, try gpa.dupe(u8, entry.name));
    }
    std.mem.sort([]u8, names.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);

    const update = if (std.c.getenv("PB_UPDATE_FIXTURES")) |v| std.mem.eql(u8, std.mem.span(v), "1") else false;
    var cases: usize = 0;
    var failed: usize = 0;
    for (names.items) |name| {
        const src = try dir.readFileAlloc(t.io, name, gpa, .unlimited);
        defer gpa.free(src);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const parsed = try parseSnapFile(arena.allocator(), src);
        const got = try arena.allocator().alloc(?[]const u8, parsed.len);
        for (parsed, got) |case, *g| {
            cases += 1;
            g.* = null;
            runCase(gpa, arena.allocator(), case, update, g) catch |e| {
                failed += 1;
                std.debug.print("{s}: case {s} failed: {t}\n", .{ name, case.name, e });
            };
        }
        if (update) try dir.writeFile(t.io, .{ .sub_path = name, .data = try rewriteSnapshots(arena.allocator(), src, got) });
    }
    try t.expectEqual(0, failed);
    try t.expect(cases >= 50);
}

const Action = union(enum) {
    keys: []const u8,
    stdin: []const u8,
    paste: []const u8,
    resize: view.ViewportSize,
    external_write: []const u8,
    undo_external,
    redo_external,
};

const Case = struct {
    name: []const u8,
    size: view.ViewportSize,
    text: []const u8,
    actions: []const Action,
    expect_buffer: []const u8,
    expect_snapshot: []const u8,
};

/// `parse_fixture_file` in `crates/pilobolus/tests/phase1_e2e.rs`.
fn parseSnapFile(arena: Allocator, src: []const u8) ![]Case {
    var lines: std.ArrayList([]const u8) = .empty;
    var line_it = std.mem.splitScalar(u8, src, '\n');
    while (line_it.next()) |l| try lines.append(arena, std.mem.trimEnd(u8, l, "\r"));
    // `str::lines` drops the empty piece after a final newline.
    if (lines.items.len > 0 and lines.items[lines.items.len - 1].len == 0) _ = lines.pop();
    const ls = lines.items;
    const ws = " \t\r\n";

    var cases: std.ArrayList(Case) = .empty;
    var i: usize = 0;
    while (i < ls.len) {
        const trimmed = std.mem.trim(u8, ls[i], ws);
        if (trimmed.len == 0 or trimmed[0] == '#') {
            i += 1;
            continue;
        }
        if (!std.mem.startsWith(u8, trimmed, "=== case:")) return error.BadFixture;
        const name = std.mem.trim(u8, trimmed["=== case:".len..], ws);
        i += 1;

        var size: ?view.ViewportSize = null;
        while (i < ls.len and !std.mem.eql(u8, std.mem.trim(u8, ls[i], ws), "--- text ---")) : (i += 1) {
            const l = std.mem.trim(u8, ls[i], ws);
            if (std.mem.startsWith(u8, l, "size:")) {
                size = try parseSize(l["size:".len..]);
            } else if (l.len > 0 and l[0] != '#') return error.BadFixture;
        }
        i += 1;
        const text = try jsonString(arena, ls[i]);
        i += 1;
        if (!std.mem.eql(u8, std.mem.trim(u8, ls[i], ws), "--- actions ---")) return error.BadFixture;
        i += 1;

        var actions: std.ArrayList(Action) = .empty;
        while (i < ls.len and !std.mem.eql(u8, std.mem.trim(u8, ls[i], ws), "--- expect buffer ---")) : (i += 1) {
            const lead_trimmed = std.mem.trimStart(u8, ls[i], ws);
            const line = std.mem.trim(u8, lead_trimmed, ws);
            if (line.len == 0 or line[0] == '#') continue;
            const action: Action = if (std.mem.startsWith(u8, lead_trimmed, "keys:")) blk: {
                const rest = lead_trimmed["keys:".len..];
                break :blk .{ .keys = if (std.mem.startsWith(u8, rest, " ")) rest[1..] else rest };
            } else if (std.mem.startsWith(u8, line, "stdin:"))
                .{ .stdin = try jsonString(arena, line["stdin:".len..]) }
            else if (std.mem.startsWith(u8, line, "paste:"))
                .{ .paste = try jsonString(arena, line["paste:".len..]) }
            else if (std.mem.startsWith(u8, line, "resize:"))
                .{ .resize = try parseSize(line["resize:".len..]) }
            else if (std.mem.startsWith(u8, line, "external_write:"))
                .{ .external_write = try jsonString(arena, line["external_write:".len..]) }
            else if (std.mem.eql(u8, line, "undo_external"))
                .undo_external
            else if (std.mem.eql(u8, line, "redo_external"))
                .redo_external
            else
                return error.BadFixture;
            try actions.append(arena, action);
        }
        i += 1;
        const expect_buffer = try jsonString(arena, ls[i]);
        i += 1;
        if (!std.mem.eql(u8, std.mem.trim(u8, ls[i], ws), "--- expect snapshot ---")) return error.BadFixture;
        i += 1;
        const snap_start = i;
        while (i < ls.len and !std.mem.eql(u8, std.mem.trim(u8, ls[i], ws), "=== end ===")) i += 1;
        if (i == ls.len) return error.BadFixture;
        const expect_snapshot = try std.mem.join(arena, "\n", ls[snap_start..i]);
        i += 1;

        try cases.append(arena, .{
            .name = name,
            .size = size orelse return error.BadFixture,
            .text = text,
            .actions = actions.items,
            .expect_buffer = expect_buffer,
            .expect_snapshot = expect_snapshot,
        });
    }
    return cases.items;
}

fn parseSize(s: []const u8) !view.ViewportSize {
    const trimmed = std.mem.trim(u8, s, " \t");
    const x = std.mem.indexOfScalar(u8, trimmed, 'x') orelse return error.BadFixture;
    return .{
        .width = try std.fmt.parseInt(u16, std.mem.trim(u8, trimmed[0..x], " "), 10),
        .height = try std.fmt.parseInt(u16, std.mem.trim(u8, trimmed[x + 1 ..], " "), 10),
    };
}

fn jsonString(arena: Allocator, s: []const u8) ![]const u8 {
    return std.json.parseFromSliceLeaky([]const u8, arena, std.mem.trim(u8, s, " \t\r\n"), .{});
}

/// The client, its terminal and the server, wired in memory.
const Harness = struct {
    gpa: Allocator,
    server: Server,
    doc: view.DocumentId,
    to_server: Writer.Allocating,
    frame: Writer.Allocating,
    client: TuiClient,
    vt: VirtualTerminal,

    fn init(h: *Harness, gpa: Allocator, case: Case) !void {
        h.* = .{
            .gpa = gpa,
            .server = .init(gpa, t.io),
            .doc = undefined,
            .to_server = .init(gpa),
            .frame = .init(gpa),
            .client = undefined,
            .vt = try .init(gpa, case.size.width, case.size.height),
        };
        h.doc = h.server.openScratchDocument(case.text);
        h.client = .init(gpa, &h.to_server.writer);
        try h.client.startSession("e2e-harness", null, case.size);
        try h.pump();
    }

    fn deinit(h: *Harness) void {
        h.client.deinit();
        h.vt.deinit();
        h.frame.deinit();
        h.to_server.deinit();
        h.server.deinit();
    }

    /// Hands `msg` to the client and draws what it rendered.
    fn toClient(h: *Harness, msg: view.ServerMessage) !void {
        h.frame.clearRetainingCapacity();
        _ = try h.client.onServer(msg, false, &h.frame.writer);
        if (h.frame.written().len > 0) try h.vt.feed(h.frame.written());
    }

    /// The outcome's replies, and its broadcasts to the client's own view.
    fn deliver(h: *Harness, o: *const Outcome, replies: bool) !void {
        if (replies) for (o.direct_replies.items) |msg| try h.toClient(msg);
        const own = h.client.viewId();
        for (o.broadcasts.items) |b| if (own != null and b.view_id == own.?) try h.toClient(b.msg);
    }

    /// Lets the server answer everything the client sent, until both are quiet.
    fn pump(h: *Harness) !void {
        while (h.to_server.written().len > 0) {
            const sent = try h.gpa.dupe(u8, h.to_server.written());
            defer h.gpa.free(sent);
            h.to_server.clearRetainingCapacity();
            var reader: Io.Reader = .fixed(sent);
            while (try codec.readMessage(view.ClientMessage, &reader, h.gpa)) |msg| {
                defer msg.deinit();
                var o = h.server.handle(msg.value);
                defer o.deinit();
                try h.deliver(&o, true);
            }
            var o: Outcome = .init(h.gpa);
            defer o.deinit();
            h.server.parseSyntaxNow(&o);
            try h.deliver(&o, false);
        }
    }

    const expectFullRedrawEquivalence = expectFullRedrawEquivalenceImpl;

    fn apply(h: *Harness, action: Action) !void {
        switch (action) {
            .keys => |notation| {
                const keys = try input.parseKeyNotation(h.gpa, notation);
                defer h.gpa.free(keys);
                for (keys) |k| {
                    _ = try h.client.onInputEvent(.{ .key = k });
                    try h.pump();
                }
            },
            .stdin => |bytes| _ = try h.client.onStdin(bytes),
            .paste => |text| _ = try h.client.onInputEvent(.{ .paste = text }),
            .resize => |size| {
                try h.vt.resize(size.width, size.height);
                try h.client.onResize(size);
            },
            .external_write, .undo_external, .redo_external => {
                var o: Outcome = .init(h.gpa);
                defer o.deinit();
                switch (action) {
                    .external_write => |text| h.server.applyExternalWrite(&o, h.doc, text),
                    .undo_external => h.server.undoExternal(&o, h.doc),
                    .redo_external => h.server.redoExternal(&o, h.doc),
                    else => unreachable,
                }
                try h.deliver(&o, false);
            },
        }
        try h.pump();
    }
};

/// `assert_full_redraw_equivalence`: what the incremental updates built, in the client's
/// state and on the terminal, is what a client starting afresh from a full update would
/// have, cell for cell, cursor included.
fn expectFullRedrawEquivalenceImpl(h: *Harness) !void {
    const gpa = h.gpa;
    h.vt.grid.assertInvariants();
    try t.expect(!h.vt.sync_output_active);
    const live = &h.client.view_state.?;

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const full = h.server.fullViewDiff(arena.allocator(), live.view_id) orelse return error.UnknownView;
    var fresh: ClientViewState = .initEmpty(gpa, full.view_id, full.document_id, full.viewport.size);
    defer fresh.deinit();
    fresh.layout = h.client.layout;
    fresh.syntax_colors = h.client.syntax_colors;
    try fresh.applyDiff(full);

    try t.expectEqual(live.revision, fresh.revision);
    try t.expectEqual(live.ack_seq, fresh.ack_seq);
    try t.expectEqualDeep(live.viewport, fresh.viewport);
    try t.expectEqual(live.mode, fresh.mode);
    try t.expectEqual(live.dirty, fresh.dirty);
    try t.expectEqualStrings(live.title, fresh.title);
    try t.expectEqualDeep(live.visible_lines.items, fresh.visible_lines.items);
    try t.expectEqualDeep(live.overlay, fresh.overlay);
    try t.expectEqual(live.read_only, fresh.read_only);

    var grid = try fresh.renderGrid(&h.client.theme);
    defer grid.deinit();
    var renderer: AnsiRenderer = .init(gpa);
    defer renderer.deinit();
    var frame: Writer.Allocating = .init(gpa);
    defer frame.deinit();
    try renderer.renderFrame(&grid, true, &frame.writer);
    var fresh_vt: VirtualTerminal = try .init(gpa, full.viewport.size.width, full.viewport.size.height);
    defer fresh_vt.deinit();
    try fresh_vt.feed(frame.written());

    if (!h.vt.grid.eql(&fresh_vt.grid)) {
        var a: Writer.Allocating = .init(gpa);
        defer a.deinit();
        var b: Writer.Allocating = .init(gpa);
        defer b.deinit();
        try h.vt.grid.writeFramedSnapshot(&a.writer);
        try fresh_vt.grid.writeFramedSnapshot(&b.writer);
        std.debug.print("live\n{s}\nfresh\n{s}\n", .{ a.written(), b.written() });
        return error.RedrawDiverged;
    }
    try t.expectEqual(h.vt.cursor, fresh_vt.cursor);
    try t.expectEqual(h.vt.cursor_shape, fresh_vt.cursor_shape);
}

/// `src` with the `--- expect snapshot ---` block of case `i` replaced by `got[i]` where
/// that is set (`PB_UPDATE_FIXTURES=1`).
fn rewriteSnapshots(arena: Allocator, src: []const u8, got: []const ?[]const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, src, '\n');
    var case_ix: usize = 0;
    var replacing = false;
    var first = true;
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (replacing) {
            if (!std.mem.eql(u8, trimmed, "=== end ===")) continue;
            replacing = false;
        }
        if (!first) try out.append(arena, '\n');
        first = false;
        try out.appendSlice(arena, line);
        if (std.mem.eql(u8, trimmed, "=== end ===")) case_ix += 1;
        if (std.mem.eql(u8, trimmed, "--- expect snapshot ---") and case_ix < got.len) if (got[case_ix]) |snap| {
            try out.append(arena, '\n');
            try out.appendSlice(arena, snap);
            replacing = true;
        };
    }
    return out.items;
}

fn runCase(gpa: Allocator, arena: Allocator, case: Case, update: bool, got: *?[]const u8) !void {
    var h: Harness = undefined;
    try h.init(gpa, case);
    defer h.deinit();
    try h.expectFullRedrawEquivalence();
    for (case.actions) |a| {
        try h.apply(a);
        if (h.client.view_state.?.status_error == null) try h.expectFullRedrawEquivalence();
    }

    const text = h.server.document(h.doc).?.text(gpa);
    defer gpa.free(text);
    var snap: Writer.Allocating = .init(gpa);
    defer snap.deinit();
    try h.vt.grid.writeFramedSnapshot(&snap.writer);
    const got_snap = std.mem.trimEnd(u8, snap.written(), "\n");
    if (update and std.mem.eql(u8, text, case.expect_buffer)) {
        got.* = try arena.dupe(u8, got_snap);
        return;
    }
    if (!std.mem.eql(u8, text, case.expect_buffer) or !std.mem.eql(u8, got_snap, case.expect_snapshot)) {
        std.debug.print("buffer {f}\nwant   {f}\n{s}\nwant\n{s}\n", .{
            std.json.fmt(text, .{}),
            std.json.fmt(case.expect_buffer, .{}),
            got_snap,
            case.expect_snapshot,
        });
        return error.Mismatch;
    }
}
