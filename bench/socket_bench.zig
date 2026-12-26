//! The socket-level benches from `crates/pilobolus/benches`: a real Unix socket server and
//! `TuiClient`s on the other end. The in-memory transport and index benches are not ported
//! yet.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const pb = @import("pilobolus");
const Server = pb.server.Server;
const SocketServer = pb.server.ipc.SocketServer;
const Outcome = pb.server.Outcome;
const TuiClient = pb.tui.client.TuiClient;
const protocol = pb.protocol;
const codec = protocol.codec;
const serde = protocol.serde;
const input = protocol.input;
const harness = @import("harness.zig");

fn sampleSource(gpa: Allocator, approx_bytes: usize) ![]u8 {
    const line = "fn process_item(idx: usize, value: &str) -> usize { idx + value.len() }\n";
    const repeats = @max(approx_bytes / line.len, 1);
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(gpa);
    for (0..repeats) |_| try text.appendSlice(gpa, line);
    return text.toOwnedSlice(gpa);
}

const BenchServer = struct {
    srv: *SocketServer,
    thread: std.Thread,

    fn start(gpa: Allocator, io: Io, server: Server, path: []const u8) !BenchServer {
        const srv = try SocketServer.bind(gpa, io, path, server, null);
        const thread = std.Thread.spawn(.{}, serve, .{srv}) catch |e| {
            srv.destroy();
            return e;
        };
        return .{ .srv = srv, .thread = thread };
    }

    fn serve(srv: *SocketServer) void {
        srv.run() catch |e| std.log.err("bench server: {t}", .{e});
    }

    fn stop(s: *BenchServer) void {
        s.srv.requestShutdown();
        s.thread.join();
        s.srv.destroy();
    }
};

const BenchClient = struct {
    stream: Io.net.Stream,
    wbuf: [16 * 1024]u8 = undefined,
    writer: Io.net.Stream.Writer = undefined,
    client: TuiClient = undefined,

    fn init(c: *BenchClient, gpa: Allocator, io: Io, stream: Io.net.Stream) void {
        c.stream = stream;
        c.writer = stream.writer(io, &c.wbuf);
        c.client = TuiClient.init(gpa, &c.writer.interface);
    }

    fn deinit(c: *BenchClient, io: Io) void {
        c.client.deinit();
        c.stream.close(io);
    }
};

fn connect(io: Io, path: []const u8) !Io.net.Stream {
    const addr: Io.net.UnixAddress = try .init(path);
    var tries: usize = 0;
    while (tries < 1000) : (tries += 1) {
        if (addr.connect(io)) |stream| return stream else |_| {}
        try Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    return error.ConnectFailed;
}

fn recvRendered(gpa: Allocator, io: Io, client: *BenchClient, out: *std.Io.Writer) !void {
    var rbuf: [64 * 1024]u8 = undefined;
    var reader = client.stream.reader(io, &rbuf);
    while (true) {
        const payload = try codec.readFrame(&reader.interface, gpa) orelse return error.Closed;
        defer gpa.free(payload);
        const msg = try serde.parse(protocol.ServerMessage, gpa, payload);
        defer msg.deinit();
        switch (try client.client.onServer(msg.value, false, out)) {
            .rendered => return,
            .quit, .reconnect => return error.Closed,
            .@"continue" => {},
        }
    }
}

fn tempPath(gpa: Allocator, io: Io, name: []const u8) ![]u8 {
    const cwd = try Io.Dir.cwd().realPathFileAlloc(io, ".", gpa);
    defer gpa.free(cwd);
    const rel = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}-{d}", .{ name, std.c.getpid() });
    defer gpa.free(rel);
    return std.fs.path.resolve(gpa, &.{ cwd, rel });
}

const PaneCtx = struct {
    gpa: Allocator,
    io: Io,
    clients: []BenchClient,
    path: []const u8,
    out: std.Io.Writer.Allocating,
    next: usize = 0,
};
/// A fresh connection per call, so a late broadcast from the previous attach cannot be
/// mistaken for this one's first frame.
fn attachPane(c: *PaneCtx) void {
    const bc = &c.clients[c.next];
    c.next += 1;
    c.out.clearRetainingCapacity();
    bc.client.startSession("bench-pane", c.path, .{ .width = 100, .height = 36 }) catch |e| std.debug.panic("start_session: {t}", .{e});
    recvRendered(c.gpa, c.io, bc, &c.out.writer) catch |e| std.debug.panic("first frame: {t}", .{e});
    bc.client.sendDetach() catch |e| std.debug.panic("detach: {t}", .{e});
}

const KeyCtx = struct {
    gpa: Allocator,
    io: Io,
    client: *BenchClient,
    out: std.Io.Writer.Allocating,
    insert: bool = false,
};
fn keyRoundtrip(c: *KeyCtx) void {
    c.insert = !c.insert;
    c.out.clearRetainingCapacity();
    const event: input.InputEvent = .{ .key = if (c.insert) input.KeyEvent.char('x') else input.KeyEvent.key(.backspace) };
    _ = c.client.client.sendInput(event) catch @panic("send_input");
    recvRendered(c.gpa, c.io, c.client, &c.out.writer) catch @panic("render");
}

pub fn run(gpa: Allocator, io: Io, results: *harness.Results) !void {
    const source_path = try tempPath(gpa, io, "pb-bench-warm.rs");
    defer gpa.free(source_path);
    const source = try sampleSource(gpa, 100 * 1024);
    defer gpa.free(source);
    {
        const f = try Io.Dir.cwd().createFile(io, source_path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, source);
    }
    defer Io.Dir.cwd().deleteFile(io, source_path) catch {};
    const socket_path = try tempPath(gpa, io, "pb-bench-warm.sock");
    defer gpa.free(socket_path);
    const key_socket_path = try tempPath(gpa, io, "pb-bench-keys.sock");
    defer gpa.free(key_socket_path);

    var warm_server = Server.init(gpa, io);
    warm_server.config.watch = false;
    {
        var outcome = Outcome.init(gpa);
        defer outcome.deinit();
        var why: []const u8 = "";
        const doc = warm_server.openFile(&outcome, source_path, &why) catch {
            std.debug.panic("open {s}: {s}", .{ source_path, why });
        };
        warm_server.setDocumentLanguage(doc, .rust);
        warm_server.parseSyntaxNow(&outcome);
    }
    var warm = try BenchServer.start(gpa, io, warm_server, socket_path);
    defer warm.stop();

    // Fresh connections per sample, as criterion's batched setup makes a pair per iteration.
    const pool_len = 6; // 5 samples and the warmup call
    var warm_clients: [pool_len]BenchClient = undefined;
    for (&warm_clients) |*bc| bc.init(gpa, io, try connect(io, socket_path));
    defer for (&warm_clients) |*bc| bc.deinit(io);
    var warm_ctx = PaneCtx{ .gpa = gpa, .io = io, .clients = &warm_clients, .path = source_path, .out = .init(gpa) };
    defer warm_ctx.out.deinit();
    try results.add("warm_attach_cached_document_100kb_unix_socket", try harness.time(gpa, io, &warm_ctx, attachPane, 5, 1));

    // Keep one pane on the document, then attach a second one per iteration.
    var second_pane1: BenchClient = undefined;
    second_pane1.init(gpa, io, try connect(io, socket_path));
    defer second_pane1.deinit(io);
    var second_pane1_out: std.Io.Writer.Allocating = .init(gpa);
    defer second_pane1_out.deinit();
    second_pane1.client.startSession("bench-pane1", source_path, .{ .width = 100, .height = 36 }) catch @panic("pane1");
    try recvRendered(gpa, io, &second_pane1, &second_pane1_out.writer);
    var pane2_clients: [pool_len]BenchClient = undefined;
    for (&pane2_clients) |*bc| bc.init(gpa, io, try connect(io, socket_path));
    defer for (&pane2_clients) |*bc| bc.deinit(io);
    var second_ctx = PaneCtx{ .gpa = gpa, .io = io, .clients = &pane2_clients, .path = source_path, .out = .init(gpa) };
    defer second_ctx.out.deinit();
    try results.add("warm_attach_second_pane_100kb_rs_unix_socket", try harness.time(gpa, io, &second_ctx, attachPane, 5, 1));

    // A second server, so the scratch document starts clean for the round trip.
    var key_server = Server.init(gpa, io);
    key_server.config.watch = false;
    const doc = key_server.openScratchDocument(source);
    key_server.setDocumentLanguage(doc, .rust);
    {
        var outcome = Outcome.init(gpa);
        defer outcome.deinit();
        key_server.parseSyntaxNow(&outcome);
    }
    var keys = try BenchServer.start(gpa, io, key_server, key_socket_path);
    defer keys.stop();
    var key_client: BenchClient = undefined;
    key_client.init(gpa, io, try connect(io, key_socket_path));
    defer key_client.deinit(io);
    var key_out: std.Io.Writer.Allocating = .init(gpa);
    defer key_out.deinit();
    key_client.client.startSession("bench-rt", null, .{ .width = 100, .height = 36 }) catch @panic("start_session");
    try recvRendered(gpa, io, &key_client, &key_out.writer);
    // The round trip edits: enter insert mode once, outside the timed keys.
    _ = key_client.client.sendInput(.{ .key = input.KeyEvent.char('i') }) catch @panic("insert mode");
    try recvRendered(gpa, io, &key_client, &key_out.writer);
    var key_ctx = KeyCtx{ .gpa = gpa, .io = io, .client = &key_client, .out = .init(gpa) };
    defer key_ctx.out.deinit();
    try results.add("local_keystroke_roundtrip_100kb_unix_socket", try harness.time(gpa, io, &key_ctx, keyRoundtrip, 10, 1));

    // A second pane on the same document, to include the broadcast and its render.
    var pane1: BenchClient = undefined;
    pane1.init(gpa, io, try connect(io, key_socket_path));
    defer pane1.deinit(io);
    var pane1_out: std.Io.Writer.Allocating = .init(gpa);
    defer pane1_out.deinit();
    pane1.client.startSession("bench-pane1", null, .{ .width = 100, .height = 36 }) catch @panic("pane1");
    try recvRendered(gpa, io, &pane1, &pane1_out.writer);
    var multi_ctx = MultiPaneCtx{
        .gpa = gpa,
        .io = io,
        .pane0 = &key_client,
        .pane1 = &pane1,
        .out0 = .init(gpa),
        .out1 = .init(gpa),
    };
    defer multi_ctx.out0.deinit();
    defer multi_ctx.out1.deinit();
    try results.add("multipane_keystroke_broadcast_100kb_rs", try harness.time(gpa, io, &multi_ctx, multiPaneKey, 10, 1));

    try benchColdOpen(gpa, io, results, source_path, true, "cold_open_100kb_rs_treesitter_enabled");
    try benchColdOpen(gpa, io, results, source_path, false, "cold_open_100kb_rs_treesitter_disabled");
    try benchColdOpen(gpa, io, results, source_path, true, "cold_open_first_frame_100kb_unix_socket");
}

const MultiPaneCtx = struct {
    gpa: Allocator,
    io: Io,
    pane0: *BenchClient,
    pane1: *BenchClient,
    out0: std.Io.Writer.Allocating,
    out1: std.Io.Writer.Allocating,
    insert: bool = false,
};
fn multiPaneKey(c: *MultiPaneCtx) void {
    c.insert = !c.insert;
    c.out0.clearRetainingCapacity();
    c.out1.clearRetainingCapacity();
    const event: input.InputEvent = .{ .key = if (c.insert) input.KeyEvent.char('x') else input.KeyEvent.key(.backspace) };
    _ = c.pane0.client.sendInput(event) catch @panic("send_input");
    recvRendered(c.gpa, c.io, c.pane0, &c.out0.writer) catch @panic("pane0 render");
    recvRendered(c.gpa, c.io, c.pane1, &c.out1.writer) catch @panic("pane1 render");
}

const ColdPair = struct {
    server: BenchServer,
    client: BenchClient,
    out: std.Io.Writer.Allocating,
};

const ColdCtx = struct {
    gpa: Allocator,
    io: Io,
    pairs: []ColdPair,
    path: []const u8,
    next: usize = 0,
};
fn coldOpen(c: *ColdCtx) void {
    const pair = &c.pairs[c.next];
    c.next += 1;
    pair.out.clearRetainingCapacity();
    pair.client.client.startSession("bench-cold", c.path, .{ .width = 100, .height = 36 }) catch |e| std.debug.panic("start_session: {t}", .{e});
    recvRendered(c.gpa, c.io, &pair.client, &pair.out.writer) catch |e| std.debug.panic("first frame: {t}", .{e});
    pair.client.client.sendDetach() catch |e| std.debug.panic("detach: {t}", .{e});
}

/// A fresh server and client per timed call, so the document is opened uncached.
fn benchColdOpen(gpa: Allocator, io: Io, results: *harness.Results, path: []const u8, syntax: bool, name: []const u8) !void {
    const samples = 5;
    var pairs: [samples + 1]ColdPair = undefined;
    var started: usize = 0;
    errdefer for (pairs[0..started]) |*p| {
        p.client.deinit(io);
        p.server.stop();
    };
    for (0..pairs.len) |i| {
        const base = try std.fmt.allocPrint(gpa, "pb-bench-cold-{s}-{d}.sock", .{ if (syntax) "on" else "off", i });
        defer gpa.free(base);
        const socket_path = try tempPath(gpa, io, base);
        defer gpa.free(socket_path);
        var server = Server.init(gpa, io);
        server.config.watch = false;
        if (!syntax) server.config.syntax = .{ .enabled = false, .highlight = false, .selection = false };
        pairs[i].server = try BenchServer.start(gpa, io, server, socket_path);
        pairs[i].out = .init(gpa);
        pairs[i].client.init(gpa, io, try connect(io, socket_path));
        started += 1;
    }
    var ctx = ColdCtx{ .gpa = gpa, .io = io, .pairs = &pairs, .path = path };
    defer {
        for (&pairs) |*p| p.out.deinit();
        for (&pairs) |*p| p.client.deinit(io);
        for (&pairs) |*p| p.server.stop();
    }
    try results.add(name, try harness.time(gpa, io, &ctx, coldOpen, samples, 1));
}
