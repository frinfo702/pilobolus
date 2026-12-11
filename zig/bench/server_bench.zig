//! The self-contained server benches from `crates/pilobolus/benches`: evaluating `init.lua`
//! in a fresh Lua VM, streaming 4 KB of command output into the capture buffer, and typing
//! into large Rust buffers (with and without 200 outside writes). The socket, index and e2e
//! benches in the baseline are not ported yet.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const pb = @import("pilobolus");
const Server = pb.server.Server;
const Outcome = pb.server.Outcome;
const harness = @import("harness.zig");

const lua_src =
    \\return {
    \\    dialect = "vim",
    \\    editor = { tab_width = 2, insert_spaces = true },
    \\    syntax = { enabled = true, highlight = true, selection = true },
    \\    ui = { line_numbers = true, relative_line_numbers = true, statusline = true },
    \\    theme = { keyword = { fg = "#ff55aa", bold = true }, comment = "bright_black" },
    \\}
;

const ConfigCtx = struct { gpa: Allocator, source: []const u8 };

fn configEval(c: *const ConfigCtx) void {
    var why: []const u8 = "";
    var config = pb.server.config.eval(c.gpa, c.source, &why) catch {
        if (why.len > 0) c.gpa.free(why);
        return;
    };
    config.deinit();
}

const CaptureCtx = struct { gpa: Allocator, server: *Server, chunk: []const u8 };

fn capture(c: *const CaptureCtx) void {
    var outcome = Outcome.init(c.gpa);
    defer outcome.deinit();
    c.server.handleCapture(&outcome, .{ .output = .{ .id = 1, .text = c.chunk } });
}

pub fn run(gpa: Allocator, io: Io, results: *harness.Results) !void {
    var config_ctx = ConfigCtx{ .gpa = gpa, .source = lua_src };
    try results.add("config_cold_lua_vm_eval", try harness.time(gpa, io, &config_ctx, configEval, 10, 5));

    var chunk: std.ArrayList(u8) = .empty;
    defer chunk.deinit(gpa);
    for (0..200) |i| {
        const line = try std.fmt.allocPrint(gpa, "test module::case_{d:0>3} ... ok\n", .{i});
        defer gpa.free(line);
        try chunk.appendSlice(gpa, line);
    }
    const chunk_text = try gpa.dupe(u8, chunk.items[0..4096]);
    defer gpa.free(chunk_text);

    var server = Server.init(gpa, io);
    defer server.deinit();
    var outcome = server.handle(.{ .attach_view = .{
        .document = null,
        .size = .{ .width = 100, .height = 36 },
    } });
    outcome.deinit();
    outcome = Outcome.init(gpa);
    server.handleCapture(&outcome, .{ .start = .{ .id = 1, .command = "cargo test" } });
    outcome.deinit();
    for (0..64) |_| {
        outcome = Outcome.init(gpa);
        server.handleCapture(&outcome, .{ .output = .{ .id = 1, .text = chunk_text } });
        outcome.deinit();
    }
    // One buffer grows across samples, unlike criterion's fresh setup per iteration; 50
    // samples add 200 KB, small next to the 64 warm chunks but not the exact same workload.
    var capture_ctx = CaptureCtx{ .gpa = gpa, .server = &server, .chunk = chunk_text };
    try results.add("capture_output_append_4kb", try harness.time(gpa, io, &capture_ctx, capture, 10, 5));

    for ([_]usize{ 1, 10 }) |mb| try benchInputPath(gpa, io, results, mb);
    try benchAfterOutsideWrites(gpa, io, results);
    for ([_]bool{ false, true }) |on| try benchTracking(gpa, io, results, on);
    try benchIngest(gpa, io, results);
}

const input = pb.protocol.input;
const ViewId = pb.protocol.view.ViewId;

fn makeRustSource(gpa: Allocator, approx_bytes: usize) ![]u8 {
    const block =
        "/// Computes a weighted score.\n" ++
        "fn score_item(idx: usize, label: &str) -> usize {\n" ++
        "    let base = idx * 2;\n" ++
        "    base + label.len()\n" ++
        "}\n\n";
    const repeats = @max(approx_bytes / block.len, 1);
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(gpa);
    for (0..repeats) |_| try text.appendSlice(gpa, block);
    return text.toOwnedSlice(gpa);
}

fn touchLines(gpa: Allocator, text: []const u8, stride: usize, offset: usize, suffix: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    var line: usize = 0;
    while (i < text.len) : (line += 1) {
        const end = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse text.len;
        try out.appendSlice(gpa, text[i..end]);
        if (line % stride == offset) try out.appendSlice(gpa, suffix);
        try out.append(gpa, '\n');
        i = if (end < text.len) end + 1 else text.len;
    }
    return out.toOwnedSlice(gpa);
}

const InputCtx = struct {
    server: *Server,
    view_id: ViewId,
    seq: u64 = 0,
    insert: bool = false,
};
fn inputKey(c: *InputCtx) void {
    c.insert = !c.insert;
    const key = if (c.insert) input.KeyEvent.char('x') else input.KeyEvent.key(.backspace);
    c.seq += 1;
    var outcome = c.server.handle(.{ .input = .{
        .view_id = c.view_id,
        .seq = c.seq,
        .event = .{ .key = key },
    } });
    defer outcome.deinit();
    for (outcome.direct_replies.items) |msg| switch (msg) {
        .@"error" => std.debug.assert(false),
        else => {},
    };
}

/// The benches have one document, so `document: null` attaches it (the server picks the
/// oldest).
fn attachView(server: *Server) !ViewId {
    var outcome = server.handle(.{ .attach_view = .{
        .document = null,
        .size = .{ .width = 100, .height = 36 },
    } });
    defer outcome.deinit();
    return outcome.attached_view orelse error.NoView;
}

fn startInsert(server: *Server, view_id: ViewId) void {
    var outcome = server.handle(.{ .input = .{
        .view_id = view_id,
        .seq = 1,
        .event = .{ .key = input.KeyEvent.char('i') },
    } });
    outcome.deinit();
}

fn benchInputPath(gpa: Allocator, io: Io, results: *harness.Results, mb: usize) !void {
    const source = try makeRustSource(gpa, mb << 20);
    defer gpa.free(source);
    var server = Server.init(gpa, io);
    defer server.deinit();
    const doc = server.openScratchDocument(source);
    server.setDocumentLanguage(doc, .rust);
    {
        var outcome = Outcome.init(gpa);
        defer outcome.deinit();
        server.parseSyntaxNow(&outcome);
    }
    const view_id = try attachView(&server);
    startInsert(&server, view_id);
    var ctx = InputCtx{ .server = &server, .view_id = view_id, .seq = 1 };
    const name = try std.fmt.allocPrint(gpa, "keystroke_input_path_{d}mb_rs", .{mb});
    defer gpa.free(name);
    try results.add(name, try harness.time(gpa, io, &ctx, inputKey, 10, 5));
    std.debug.assert(server.document(doc).?.isDirty());
}

fn benchAfterOutsideWrites(gpa: Allocator, io: Io, results: *harness.Results) !void {
    const base = try makeRustSource(gpa, 1 << 20);
    defer gpa.free(base);
    var server = Server.init(gpa, io);
    defer server.deinit();
    const doc = server.openScratchDocument(base);
    server.setDocumentLanguage(doc, .rust);
    var disk = try gpa.dupe(u8, base);
    defer gpa.free(disk);
    const line_count = std.mem.count(u8, base, "\n");
    const stride = @max(line_count / 50, 1);
    for (0..200) |round| {
        const next = try touchLines(gpa, disk, stride, round % stride, " //");
        gpa.free(disk);
        disk = next;
        var outcome = Outcome.init(gpa);
        defer outcome.deinit();
        server.applyExternalWrite(&outcome, doc, disk);
    }
    {
        var outcome = Outcome.init(gpa);
        defer outcome.deinit();
        server.parseSyntaxNow(&outcome);
    }
    const view_id = try attachView(&server);
    startInsert(&server, view_id);
    var ctx = InputCtx{ .server = &server, .view_id = view_id, .seq = 1 };
    try results.add("keystroke_after_200_outside_writes_1mb_rs", try harness.time(gpa, io, &ctx, inputKey, 10, 5));
    std.debug.assert(server.document(doc).?.isDirty());
}

const TrackCtx = struct {
    gpa: Allocator,
    server: *Server,
    view_id: ViewId,
    seq: u64 = 1,
    insert: bool = false,
    on: bool,
};
fn trackingKey(c: *TrackCtx) void {
    c.insert = !c.insert;
    const key = if (c.insert) input.KeyEvent.char('x') else input.KeyEvent.key(.backspace);
    c.seq += 1;
    var outcome = c.server.handle(.{ .input = .{
        .view_id = c.view_id,
        .seq = c.seq,
        .event = .{ .key = key },
    } });
    defer outcome.deinit();
    if (c.on) {
        const syncs = c.server.takeLspSync();
        defer c.gpa.free(syncs);
        for (syncs) |*ev| ev.deinit(c.gpa);
    }
}

fn benchTracking(gpa: Allocator, io: Io, results: *harness.Results, on: bool) !void {
    const path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/pb-bench-track-{d}.rs", .{std.c.getpid()});
    defer gpa.free(path);
    const source = try makeRustSource(gpa, 100 * 1024);
    defer gpa.free(source);
    {
        const f = try Io.Dir.cwd().createFile(io, path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, source);
    }
    defer Io.Dir.cwd().deleteFile(io, path) catch {};

    var server = Server.init(gpa, io);
    defer server.deinit();
    server.config.watch = false;
    var outcome = Outcome.init(gpa);
    defer outcome.deinit();
    var why: []const u8 = "";
    _ = server.openFile(&outcome, path, &why) catch {
        std.debug.panic("open {s}: {s}", .{ path, why });
    };
    const view_id = try attachView(&server);
    server.setLspTracking(on);
    {
        const syncs = server.takeLspSync();
        defer gpa.free(syncs);
        for (syncs) |*ev| ev.deinit(gpa);
    }
    startInsert(&server, view_id);
    var ctx = TrackCtx{ .gpa = gpa, .server = &server, .view_id = view_id, .on = on };
    const name = try std.fmt.allocPrint(gpa, "keystroke_input_path_100kb_rs_tracking_{s}", .{if (on) "on" else "off"});
    defer gpa.free(name);
    try results.add(name, try harness.time(gpa, io, &ctx, trackingKey, 10, 5));
}

const IngestState = struct { server: *Server, doc: pb.protocol.view.DocumentId };
const agent_suffix = " // agent";

fn ingestSetup(gpa: Allocator, io: Io) !IngestState {
    const base = try makeRustSource(gpa, 20 * 1024);
    defer gpa.free(base);
    const server = try gpa.create(Server);
    server.* = Server.init(gpa, io);
    server.config.watch = false;
    const doc = server.openScratchDocument(base);
    const view_id = try attachView(server);
    for ([_]input.KeyEvent{ input.KeyEvent.char('i'), input.KeyEvent.char('!'), input.KeyEvent.key(.escape) }, 1..) |key, seq| {
        var outcome = server.handle(.{ .input = .{ .view_id = view_id, .seq = seq, .event = .{ .key = key } } });
        outcome.deinit();
    }
    return .{ .server = server, .doc = doc };
}

fn ingestTeardown(gpa: Allocator, io: Io, state: *IngestState) void {
    state.server.deinit();
    gpa.destroy(state.server);
    _ = io;
}

fn ingestRoutine(state: *IngestState) void {
    var outcome = Outcome.init(state.server.gpa);
    defer outcome.deinit();
    state.server.applyExternalWrite(&outcome, state.doc, agentText());
    std.debug.assert(outcome.broadcasts.items.len == 1);
}

// The agent text is the same for every sample; build it once at first use.
var agent_text: ?[]u8 = null;
fn agentText() []const u8 {
    return agent_text.?;
}

fn benchIngest(gpa: Allocator, io: Io, results: *harness.Results) !void {
    const base = try makeRustSource(gpa, 20 * 1024);
    defer gpa.free(base);
    const line_count = std.mem.count(u8, base, "\n");
    const stride = @max(line_count / 50, 1);
    const agent = try touchLines(gpa, base, stride, 1, agent_suffix);
    agent_text = agent;
    defer gpa.free(agent);
    try results.add("ingest_disk_write_20kb_50_hunks", try harness.timeWithSetup(gpa, io, ingestSetup, ingestTeardown, ingestRoutine, 5));
}
