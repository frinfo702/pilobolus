//! The socket server end to end: real connections on a socket under `.zig-cache/tmp`.

const std = @import("std");
const t = std.testing;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const posix = std.posix;
const protocol = @import("../protocol/root.zig");
const codec = protocol.codec;
const view = protocol.view;
const ServerMessage = view.ServerMessage;
const ClientMessage = view.ClientMessage;
const Server = @import("server.zig").Server;
const ipc = @import("ipc.zig");
const SocketServer = ipc.SocketServer;
const services = @import("services.zig");
const lang = @import("../index/lang.zig");

const Client = struct {
    stream: Io.net.Stream,
    rbuf: [64 * 1024]u8 = undefined,
    wbuf: [4096]u8 = undefined,
    reader: Io.net.Stream.Reader = undefined,
    writer: Io.net.Stream.Writer = undefined,
    enc: codec.Encoder,

    fn connect(path: []const u8) !*Client {
        const addr: Io.net.UnixAddress = try .init(path);
        const stream = try addr.connect(t.io);
        const c = try t.allocator.create(Client);
        c.* = .{ .stream = stream, .enc = .init(t.allocator) };
        c.reader = stream.reader(t.io, &c.rbuf);
        c.writer = stream.writer(t.io, &c.wbuf);
        return c;
    }

    fn close(c: *Client) void {
        c.enc.deinit();
        c.stream.close(t.io);
        t.allocator.destroy(c);
    }

    fn send(c: *Client, msg: ClientMessage) !void {
        try c.enc.writeFrame(&c.writer.interface, msg);
    }

    /// One frame of raw JSON, as a newer client's message would arrive.
    fn sendRaw(c: *Client, payload: []const u8) !void {
        try c.writer.interface.writeInt(u32, @intCast(payload.len), .little);
        try c.writer.interface.writeAll(payload);
        try c.writer.interface.flush();
    }

    fn recv(c: *Client) !protocol.serde.Parsed(ServerMessage) {
        // A server that never answers fails the test instead of hanging it.
        if (c.reader.interface.bufferedLen() == 0) {
            var fds = [_]posix.pollfd{.{ .fd = c.stream.socket.handle, .events = posix.POLL.IN, .revents = 0 }};
            if (try posix.poll(&fds, 5000) == 0) return error.Timeout;
        }
        return try codec.readMessage(ServerMessage, &c.reader.interface, t.allocator) orelse error.EndOfStream;
    }

    /// The next message, which must be a `tag`.
    fn expect(c: *Client, comptime tag: std.meta.Tag(ServerMessage)) !protocol.serde.Parsed(ServerMessage) {
        const msg = try c.recv();
        if (msg.value != tag) {
            std.debug.print("expected {t}, got {t}\n", .{ tag, msg.value });
            msg.deinit();
            return error.UnexpectedMessage;
        }
        return msg;
    }

    fn expectUpdate(c: *Client) !protocol.serde.Parsed(ServerMessage) {
        return c.expect(.view_update);
    }

    fn key(c: *Client, v: view.ViewId, seq: u64, ch: u21) !void {
        try c.send(.{ .input = .{ .view_id = v, .seq = seq, .event = .{ .key = .{ .code = .{ .char = .of(ch) }, .modifiers = .{} } } } });
    }
};

/// A socket path under a fresh scratch directory, short enough for `sun_path`.
const Scratch = struct {
    tmp: t.TmpDir,
    buf: [96]u8 = undefined,

    fn path(sc: *Scratch, name: []const u8) []const u8 {
        return std.fmt.bufPrint(&sc.buf, ".zig-cache/tmp/{s}/{s}", .{ &sc.tmp.sub_path, name }) catch unreachable;
    }
};

fn startServer(path: []const u8, text: ?[]const u8) !struct { *SocketServer, std.Thread } {
    var server: Server = .init(t.allocator, t.io);
    if (text) |txt| _ = server.openScratchDocument(txt);
    const s = SocketServer.bind(t.allocator, t.io, path, server, null) catch |e| {
        server.deinit();
        return e;
    };
    return .{ s, try std.Thread.spawn(.{}, SocketServer.run, .{s}) };
}

fn viewCount(s: *SocketServer) usize {
    s.server_mutex.lockUncancelable(t.io);
    defer s.server_mutex.unlock(t.io);
    return s.server.activeViewCount();
}

test "clients attach, edit one document together, and shut the server down" {
    var sc: Scratch = .{ .tmp = t.tmpDir(.{}) };
    defer sc.tmp.cleanup();
    const path = sc.path("pb.sock");
    const s, const thread = try startServer(path, "hello\n");
    defer s.destroy();

    const a = try Client.connect(path);
    defer a.close();
    try a.send(.{ .hello = .{ .protocol_version = view.protocol_version, .client_name = "a" } });
    (try a.expect(.welcome)).deinit();
    (try a.expect(.client_config)).deinit();
    try a.send(.{ .attach_view = .{ .document = null, .size = .{ .width = 20, .height = 5 } } });
    const attached = try a.expect(.view_attached);
    const va = attached.value.view_attached.view_id;
    attached.deinit();
    {
        const first = try a.expectUpdate();
        defer first.deinit();
        try t.expect(first.value.view_update.is_full);
    }
    try a.key(va, 1, 'i');
    (try a.expectUpdate()).deinit();
    try a.key(va, 2, 'x');
    {
        const u = try a.expectUpdate();
        defer u.deinit();
        try t.expectEqual(2, u.value.view_update.ack_seq);
        try t.expect(u.value.view_update.dirty);
    }

    // A second client on the same document sees the first one's typing.
    const b = try Client.connect(path);
    try b.send(.{ .attach_view = .{ .document = null, .size = .{ .width = 20, .height = 5 } } });
    const b_attached = try b.expect(.view_attached);
    try t.expect(b_attached.value.view_attached.view_id != va);
    b_attached.deinit();
    {
        const u = try b.expectUpdate();
        defer u.deinit();
        try t.expectEqualStrings("xhello", u.value.view_update.line_ops[0].splice.insert[0].text);
    }
    try a.key(va, 3, 'y');
    (try a.expectUpdate()).deinit();
    {
        const u = try b.expectUpdate();
        defer u.deinit();
        try t.expectEqualStrings("xyhello", u.value.view_update.line_ops[0].splice.insert[0].text);
    }

    // Closing a connection releases its views.
    b.close();
    var waited: usize = 0;
    while (viewCount(s) != 1) : (waited += 1) {
        if (waited > 500) return error.ViewNotReleased;
        try t.io.sleep(.fromMilliseconds(10), .awake);
    }

    try a.send(.shutdown);
    (try a.expect(.shutdown_ack)).deinit();
    thread.join();
}

test "a message the server cannot read leaves the connection serving" {
    var sc: Scratch = .{ .tmp = t.tmpDir(.{}) };
    defer sc.tmp.cleanup();
    const path = sc.path("pb.sock");
    const s, const thread = try startServer(path, "hello\n");
    defer s.destroy();
    defer thread.join();
    defer s.requestShutdown();

    const c = try Client.connect(path);
    defer c.close();
    // An unknown variant (as a newer client could send) is dropped, not fatal.
    try c.sendRaw("{\"kind\":\"no_such_message\"}");
    try c.send(.{ .hello = .{ .protocol_version = view.protocol_version, .client_name = "c" } });
    (try c.expect(.welcome)).deinit();
    (try c.expect(.client_config)).deinit();
    try c.send(.{ .attach_view = .{ .document = null, .size = .{ .width = 20, .height = 5 } } });
    (try c.expect(.view_attached)).deinit();
    (try c.expectUpdate()).deinit();
    try c.send(.shutdown);
    (try c.expect(.shutdown_ack)).deinit();
}

test "the syntax worker pushes highlights once a file is parsed" {
    var sc: Scratch = .{ .tmp = t.tmpDir(.{}) };
    defer sc.tmp.cleanup();
    try sc.tmp.dir.writeFile(t.io, .{ .sub_path = "a.rs", .data = "fn main() {}\n" });
    var file_buf: [96]u8 = undefined;
    const file = try std.fmt.bufPrint(&file_buf, ".zig-cache/tmp/{s}/a.rs", .{&sc.tmp.sub_path});
    const path = sc.path("pb.sock");
    const s, const thread = try startServer(path, null);
    defer s.destroy();
    defer thread.join();
    defer s.requestShutdown();

    const c = try Client.connect(path);
    defer c.close();
    try c.send(.{ .attach_view = .{ .document = file, .size = .{ .width = 20, .height = 5 } } });
    (try c.expect(.view_attached)).deinit();
    {
        const first = try c.expectUpdate();
        defer first.deinit();
        try t.expectEqual(0, first.value.view_update.line_ops[0].splice.insert[0].spans.len);
    }
    const highlighted = try c.expectUpdate();
    defer highlighted.deinit();
    const ops = highlighted.value.view_update.line_ops;
    try t.expectEqual(1, ops.len);
    try t.expect(ops[0].splice.insert[0].spans.len > 0);
}

test "binding refuses a socket a server listens on and replaces a stale one" {
    var sc: Scratch = .{ .tmp = t.tmpDir(.{}) };
    defer sc.tmp.cleanup();
    const path = sc.path("pb.sock");
    {
        const s, const thread = try startServer(path, null);
        defer s.destroy();
        defer thread.join();
        defer s.requestShutdown();
        try t.expectError(error.AlreadyListening, startServer(path, null));
    }
    // Something else left at the path, which nothing listens on.
    try sc.tmp.dir.writeFile(t.io, .{ .sub_path = "pb.sock", .data = "" });
    const s, const thread = try startServer(path, null);
    defer s.destroy();
    defer thread.join();
    defer s.requestShutdown();
    const c = try Client.connect(path);
    defer c.close();
    try c.send(.{ .hello = .{ .protocol_version = view.protocol_version, .client_name = "c" } });
    (try c.expect(.welcome)).deinit();
}

test "a socket directory reached through a link is used as it is" {
    // macOS's `/tmp` is a link to `/private/tmp`.
    var sc: Scratch = .{ .tmp = t.tmpDir(.{}) };
    defer sc.tmp.cleanup();
    try sc.tmp.dir.createDir(t.io, "real", .default_dir);
    try sc.tmp.dir.symLink(t.io, "real", "link", .{ .is_directory = true });
    const path = sc.path("link/pb.sock");
    const s, const thread = try startServer(path, null);
    defer s.destroy();
    defer thread.join();
    defer s.requestShutdown();
    const c = try Client.connect(path);
    defer c.close();
    try c.send(.{ .hello = .{ .protocol_version = view.protocol_version, .client_name = "c" } });
    (try c.expect(.welcome)).deinit();
}

/// Reads updates until one shows `want` on its first line.
fn expectFirstLine(c: *Client, want: []const u8) !void {
    var tries: usize = 0;
    while (tries < 20) : (tries += 1) {
        const u = try c.expectUpdate();
        defer u.deinit();
        for (u.value.view_update.line_ops) |op| {
            if (op.splice.index == 0 and op.splice.insert.len > 0 and std.mem.eql(u8, op.splice.insert[0].text, want)) return;
        }
    }
    return error.NotUpdated;
}

test "outside writes to open files reach their views" {
    var sc: Scratch = .{ .tmp = t.tmpDir(.{}) };
    defer sc.tmp.cleanup();
    try sc.tmp.dir.writeFile(t.io, .{ .sub_path = "a.txt", .data = "one\n" });
    try sc.tmp.dir.writeFile(t.io, .{ .sub_path = "b.txt", .data = "bee\n" });
    var a_buf: [96]u8 = undefined;
    const a_path = try std.fmt.bufPrint(&a_buf, ".zig-cache/tmp/{s}/a.txt", .{&sc.tmp.sub_path});
    var b_buf: [96]u8 = undefined;
    const b_path = try std.fmt.bufPrint(&b_buf, ".zig-cache/tmp/{s}/b.txt", .{&sc.tmp.sub_path});
    const path = sc.path("pb.sock");
    const s, const thread = try startServer(path, null);
    defer s.destroy();
    defer thread.join();
    defer s.requestShutdown();

    const c = try Client.connect(path);
    defer c.close();
    try c.send(.{ .attach_view = .{ .document = a_path, .size = .{ .width = 20, .height = 5 } } });
    (try c.expect(.view_attached)).deinit();
    (try c.expectUpdate()).deinit();
    // Let the watch take effect.
    try t.io.sleep(.fromMilliseconds(100), .awake);

    // Rewritten in place.
    try sc.tmp.dir.writeFile(t.io, .{ .sub_path = "a.txt", .data = "two\n" });
    try expectFirstLine(c, "two");

    // Replaced by a rename.
    try sc.tmp.dir.writeFile(t.io, .{ .sub_path = "a.tmp", .data = "three\n" });
    try sc.tmp.dir.rename("a.tmp", sc.tmp.dir, "a.txt", t.io);
    try expectFirstLine(c, "three");

    // A file opened later in a directory already watched is followed too.
    const d = try Client.connect(path);
    defer d.close();
    try d.send(.{ .attach_view = .{ .document = b_path, .size = .{ .width = 20, .height = 5 } } });
    (try d.expect(.view_attached)).deinit();
    (try d.expectUpdate()).deinit();
    try t.io.sleep(.fromMilliseconds(100), .awake);
    try sc.tmp.dir.writeFile(t.io, .{ .sub_path = "b.txt", .data = "buzz\n" });
    try expectFirstLine(d, "buzz");
}

/// A server with services over a workspace, so the index runs and the watcher follows the
/// whole tree for it.
const IndexedServer = struct {
    tmp: t.TmpDir,
    root_buf: [96]u8,
    cache_buf: [128]u8,
    socket_buf: [96]u8,
    registry: lang.LanguageRegistry,
    svcs: services.Services,
    server: Server,
    socket: ?*SocketServer = null,
    thread: ?std.Thread = null,

    fn start() !*IndexedServer {
        const is = try t.allocator.create(IndexedServer);
        is.* = .{
            .tmp = t.tmpDir(.{}),
            .root_buf = undefined,
            .cache_buf = undefined,
            .socket_buf = undefined,
            .registry = .builtin(t.allocator),
            .svcs = .init(t.allocator, t.io, null, &is.registry),
            .server = .init(t.allocator, t.io),
        };
        errdefer is.destroy();
        const base = try is.tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
        defer t.allocator.free(base);

        const ws_root = try std.fmt.allocPrintSentinel(t.allocator, "{s}/ws", .{base}, 0);
        defer t.allocator.free(ws_root);
        @memcpy(is.root_buf[0..ws_root.len], ws_root);
        is.root_buf[ws_root.len] = 0;
        try Io.Dir.cwd().createDirPath(t.io, is.root());
        try is.tmp.dir.writeFile(t.io, .{ .sub_path = "ws/seed.rs", .data = "pub fn seeded() {}\n" });

        // The services borrow the cache base, so it lives in the struct.
        const cache = try std.fmt.allocPrintSentinel(t.allocator, "{s}/cache", .{base}, 0);
        defer t.allocator.free(cache);
        @memcpy(is.cache_buf[0..cache.len], cache);
        is.cache_buf[cache.len] = 0;
        try Io.Dir.cwd().createDirPath(t.io, is.cache_buf[0..cache.len]);

        is.svcs.root = is.root();
        is.svcs.cache_base = is.cache_buf[0..cache.len];
        is.server.setWorkspaceRoot(is.root());

        const sock = try std.fmt.allocPrintSentinel(t.allocator, ".zig-cache/tmp/{s}/pb.sock", .{&is.tmp.sub_path}, 0);
        defer t.allocator.free(sock);
        @memcpy(is.socket_buf[0..sock.len], sock);
        is.socket_buf[sock.len] = 0;
        is.socket = try SocketServer.bind(t.allocator, t.io, is.socketPath(), is.server, &is.svcs);
        is.thread = try std.Thread.spawn(.{}, SocketServer.run, .{is.socket.?});
        return is;
    }

    fn root(is: *IndexedServer) []const u8 {
        return is.root_buf[0 .. std.mem.indexOfScalar(u8, &is.root_buf, 0) orelse is.root_buf.len];
    }

    fn socketPath(is: *IndexedServer) []const u8 {
        return is.socket_buf[0 .. std.mem.indexOfScalar(u8, &is.socket_buf, 0) orelse is.socket_buf.len];
    }

    /// Shuts the server down and frees everything, whether or not it fully started.
    fn destroy(is: *IndexedServer) void {
        if (is.socket) |sock| {
            sock.requestShutdown();
            if (is.thread) |th| th.join();
            // `destroy` frees the server it took over.
            sock.destroy();
        } else {
            is.server.deinit();
        }
        is.svcs.deinit();
        is.registry.deinit();
        is.tmp.cleanup();
        t.allocator.destroy(is);
    }
};

test "the index hears of files the workspace gains" {
    const is = try IndexedServer.start();
    defer is.destroy();
    const c = try Client.connect(is.socketPath());
    defer c.close();

    // Wait until the index has finished its own scan, so what it answers below can only
    // come from the file watcher.
    var tries: usize = 0;
    while (true) {
        if (tries == 100) return error.IndexNeverIdle;
        tries += 1;
        try c.send(.{ .query = .{ .id = 1, .query = .status } });
        var idle = false;
        while (true) {
            const msg = try c.recv();
            defer msg.deinit();
            switch (msg.value) {
                .query_result => |r| {
                    switch (r.reply) {
                        .status => |st| if (st.index) |idx| {
                            if (std.mem.eql(u8, idx.state, "idle")) idle = true;
                        },
                        else => {},
                    }
                    break;
                },
                else => continue,
            }
        }
        if (idle) break;
        try t.io.sleep(.fromMilliseconds(50), .awake);
    }

    // A file in a directory created after the scan: the watcher follows the new directory
    // and the index indexes it.
    try is.tmp.dir.createDir(t.io, "ws/new", .default_dir);
    try is.tmp.dir.writeFile(t.io, .{ .sub_path = "ws/new/later.rs", .data = "pub fn later_work() { later_work(); }\n" });
    try t.io.sleep(.fromMilliseconds(50), .awake);

    // The answer comes once the index has caught up.
    tries = 0;
    while (tries < 50) : (tries += 1) {
        try c.send(.{ .query = .{ .id = 9, .query = .{ .grep = .{ .pattern = "later_work", .limit = 10 } } } });
        var got: bool = false;
        while (true) {
            const msg = try c.recv();
            defer msg.deinit();
            switch (msg.value) {
                .query_result => |r| {
                    got = r.reply.hits.len > 0;
                    break;
                },
                .query_error => |e| {
                    std.debug.print("query error: {s}\n", .{e.message});
                    got = false;
                    break;
                },
                else => continue,
            }
        }
        if (got) return;
        try t.io.sleep(.fromMilliseconds(100), .awake);
    }
    return error.IndexMissedTheFile;
}
