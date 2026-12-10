//! The test language server answers as the LSP tests expect it to.

const std = @import("std");
const t = std.testing;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const wire = @import("wire.zig");
const fake_path = @import("build_options").fake_lsp;

const Session = struct {
    child: std.process.Child,
    in: Io.File.Writer,
    out: Io.File.Reader,
    in_buf: [4096]u8,
    out_buf: [4096]u8,
    arena: std.heap.ArenaAllocator,
    /// Notifications and server requests seen while waiting for answers.
    seen: std.ArrayList(Value),

    fn start(s: *Session, args: []const []const u8) !void {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(t.allocator);
        try argv.append(t.allocator, fake_path);
        try argv.appendSlice(t.allocator, args);
        s.child = try std.process.spawn(t.io, .{ .argv = argv.items, .stdin = .pipe, .stdout = .pipe, .stderr = .ignore });
        s.in = s.child.stdin.?.writerStreaming(t.io, &s.in_buf);
        s.out = s.child.stdout.?.readerStreaming(t.io, &s.out_buf);
        s.arena = .init(t.allocator);
        s.seen = .empty;
    }

    fn deinit(s: *Session) void {
        s.child.kill(t.io);
        s.arena.deinit();
    }

    fn send(s: *Session, msg: anytype) !void {
        try wire.writeMessage(&s.in.interface, t.allocator, msg);
    }

    /// The next message, kept in the session's arena.
    fn next(s: *Session) !?Value {
        var parsed = (try wire.readMessage(&s.out.interface, t.allocator)) orelse return null;
        defer parsed.deinit();
        const text = try std.json.Stringify.valueAlloc(s.arena.allocator(), parsed.value, .{});
        return try std.json.parseFromSliceLeaky(Value, s.arena.allocator(), text, .{});
    }

    /// The result answering request `id`, keeping what comes before it in `seen`.
    fn answer(s: *Session, id: i64) !Value {
        while (try s.next()) |msg| {
            if (msg.object.get("id")) |got| if (got == .integer and got.integer == id and msg.object.get("method") == null) {
                return msg.object.get("result") orelse msg.object.get("error").?;
            };
            try s.seen.append(s.arena.allocator(), msg);
        }
        return error.EndOfStream;
    }

    fn json(s: *Session, v: Value) []const u8 {
        return std.json.Stringify.valueAlloc(s.arena.allocator(), v, .{}) catch unreachable;
    }

    fn seenMethod(s: *Session, method: []const u8) ?Value {
        for (s.seen.items) |m| if (m.object.get("method")) |x| if (std.mem.eql(u8, x.string, method)) return m;
        return null;
    }
};

const pos = struct {
    fn at(line: u32, character: u32) wire.Position {
        return .{ .line = line, .character = character };
    }
}.at;

test "the fake server keeps documents and answers from them" {
    var s: Session = undefined;
    try s.start(&.{"--show-message"});
    defer s.deinit();
    const uri = "file:///w/a.rs";
    try s.send(.{ .jsonrpc = "2.0", .id = 1, .method = "initialize", .params = .{
        .capabilities = .{ .general = .{ .positionEncodings = .{ "utf-8", "utf-16" } } },
        .initializationOptions = .{ .encoding = "utf-16" },
    } });
    const init = try s.answer(1);
    try t.expectEqualStrings("utf-16", init.object.get("capabilities").?.object.get("positionEncoding").?.string);
    try s.send(.{ .jsonrpc = "2.0", .method = "initialized", .params = .{} });
    try s.send(.{ .jsonrpc = "2.0", .method = "textDocument/didOpen", .params = .{ .textDocument = .{ .uri = uri, .languageId = "rust", .version = 1, .text = "fn é_x() {}\n😀 é_x(); ERR\n" } } });
    try s.send(.{ .jsonrpc = "2.0", .id = 2, .method = "textDocument/definition", .params = .{ .textDocument = .{ .uri = uri }, .position = pos(1, 4) } });
    // UTF-16 columns: the emoji is two units.
    try t.expectEqualStrings("[{\"uri\":\"file:///w/a.rs\",\"range\":{\"start\":{\"line\":0,\"character\":3},\"end\":{\"line\":0,\"character\":6}}}]", s.json(try s.answer(2)));
    try t.expect(s.seenMethod("window/logMessage") != null);
    try t.expect(s.seenMethod("window/showMessage") != null);
    const diags = s.seenMethod("textDocument/publishDiagnostics").?.object.get("params").?;
    try t.expectEqualStrings("{\"uri\":\"file:///w/a.rs\",\"version\":1,\"diagnostics\":[{\"range\":{\"start\":{\"line\":1,\"character\":10},\"end\":{\"line\":1,\"character\":13}},\"severity\":1,\"source\":\"fake\",\"message\":\"found ERR\"}]}", s.json(diags));
    const config = s.seenMethod("workspace/configuration").?;
    try s.send(.{ .jsonrpc = "2.0", .id = config.object.get("id").?, .result = .{.{ .depth = 2 }} });

    try s.send(.{ .jsonrpc = "2.0", .id = 3, .method = "textDocument/references", .params = .{ .textDocument = .{ .uri = uri }, .position = pos(0, 4) } });
    try t.expectEqualStrings("[{\"uri\":\"file:///w/a.rs\",\"range\":{\"start\":{\"line\":1,\"character\":3},\"end\":{\"line\":1,\"character\":6}}}]", s.json(try s.answer(3)));
    try s.send(.{ .jsonrpc = "2.0", .id = 4, .method = "textDocument/hover", .params = .{ .textDocument = .{ .uri = uri }, .position = pos(0, 5) } });
    try t.expectEqualStrings("{\"contents\":{\"kind\":\"markdown\",\"value\":\"```\\nfn é_x\\n```\"}}", s.json(try s.answer(4)));

    // An incremental change in UTF-16 columns, after the emoji.
    try s.send(.{ .jsonrpc = "2.0", .method = "textDocument/didChange", .params = .{
        .textDocument = .{ .uri = uri, .version = 2 },
        .contentChanges = .{.{ .range = .{ .start = pos(1, 3), .end = pos(1, 6) }, .text = "y" }},
    } });
    try s.send(.{ .jsonrpc = "2.0", .id = 5, .method = "fake/text", .params = .{ .uri = uri } });
    try t.expectEqualStrings("fn é_x() {}\n😀 y(); ERR\n", (try s.answer(5)).string);
    try s.send(.{ .jsonrpc = "2.0", .id = 6, .method = "fake/config", .params = .{} });
    try t.expectEqualStrings("[{\"depth\":2}]", s.json(try s.answer(6)));
    try s.send(.{ .jsonrpc = "2.0", .id = 7, .method = "textDocument/documentSymbol", .params = .{ .textDocument = .{ .uri = uri } } });
    try t.expectEqualStrings("[{\"name\":\"é_x\",\"kind\":12,\"range\":{\"start\":{\"line\":0,\"character\":3},\"end\":{\"line\":0,\"character\":6}},\"selectionRange\":{\"start\":{\"line\":0,\"character\":3},\"end\":{\"line\":0,\"character\":6}}}]", s.json(try s.answer(7)));
    try s.send(.{ .jsonrpc = "2.0", .id = 8, .method = "workspace/symbol", .params = .{ .query = "_x" } });
    try t.expectEqualStrings("[{\"name\":\"é_x\",\"kind\":12,\"location\":{\"uri\":\"file:///w/a.rs\",\"range\":{\"start\":{\"line\":0,\"character\":3},\"end\":{\"line\":0,\"character\":6}}}}]", s.json(try s.answer(8)));
    try s.send(.{ .jsonrpc = "2.0", .id = 9, .method = "unknown/method", .params = .{} });
    try t.expectEqual(.null, try s.answer(9));
    try s.send(.{ .jsonrpc = "2.0", .id = 10, .method = "shutdown" });
    try t.expectEqual(.null, try s.answer(10));
    try s.send(.{ .jsonrpc = "2.0", .method = "exit" });
    try t.expectEqual(null, try s.next());
}

test "the fake server negotiates UTF-8, rejects, crashes and hangs on request" {
    {
        var s: Session = undefined;
        try s.start(&.{});
        defer s.deinit();
        try s.send(.{ .jsonrpc = "2.0", .id = 1, .method = "initialize", .params = .{
            .capabilities = .{ .general = .{ .positionEncodings = .{"utf-8"} } },
            .initializationOptions = .{ .encoding = "utf-8", .crash_on = "boom", .hang_on = "wait" },
        } });
        try t.expectEqualStrings("utf-8", (try s.answer(1)).object.get("capabilities").?.object.get("positionEncoding").?.string);
        try s.send(.{ .jsonrpc = "2.0", .method = "textDocument/didOpen", .params = .{ .textDocument = .{ .uri = "file:///w/b.rs", .version = 1, .text = "é wait boom" } } });
        try s.send(.{ .jsonrpc = "2.0", .method = "textDocument/didOpen", .params = .{ .textDocument = .{ .uri = "file:///w/c.rs", .version = 1, .text = "fn ab() {}\né ab abc xab ab 日本\nWARN" } } });
        // UTF-8 columns (`é` is two); whole words only.
        try s.send(.{ .jsonrpc = "2.0", .id = 4, .method = "textDocument/references", .params = .{ .textDocument = .{ .uri = "file:///w/c.rs" }, .position = pos(1, 4) } });
        try t.expectEqualStrings("[{\"uri\":\"file:///w/c.rs\",\"range\":{\"start\":{\"line\":1,\"character\":3},\"end\":{\"line\":1,\"character\":5}}},{\"uri\":\"file:///w/c.rs\",\"range\":{\"start\":{\"line\":1,\"character\":14},\"end\":{\"line\":1,\"character\":16}}}]", s.json(try s.answer(4)));
        // The word ending at the cursor, of three-byte characters.
        try s.send(.{ .jsonrpc = "2.0", .id = 5, .method = "textDocument/hover", .params = .{ .textDocument = .{ .uri = "file:///w/c.rs" }, .position = pos(1, 23) } });
        try t.expectEqualStrings("```\nfn 日本\n```", (try s.answer(5)).object.get("contents").?.object.get("value").?.string);
        // An edit in UTF-8 columns: `日` is bytes 17 to 20.
        try s.send(.{ .jsonrpc = "2.0", .method = "textDocument/didChange", .params = .{
            .textDocument = .{ .uri = "file:///w/c.rs", .version = 2 },
            .contentChanges = .{.{ .range = .{ .start = pos(1, 17), .end = pos(1, 20) }, .text = "x" }},
        } });
        try s.send(.{ .jsonrpc = "2.0", .id = 6, .method = "fake/text", .params = .{ .uri = "file:///w/c.rs" } });
        try t.expectEqualStrings("fn ab() {}\né ab abc xab ab x本\nWARN", (try s.answer(6)).string);
        try s.send(.{ .jsonrpc = "2.0", .id = 7, .method = "workspace/symbol", .params = .{ .query = "zz" } });
        try t.expectEqual(0, (try s.answer(7)).array.items.len);
        var warned = false;
        for (s.seen.items) |m| if (std.mem.eql(u8, m.object.get("method").?.string, "textDocument/publishDiagnostics")) {
            for (m.object.get("params").?.object.get("diagnostics").?.array.items) |d| {
                if (std.mem.eql(u8, d.object.get("message").?.string, "found WARN")) {
                    try t.expectEqual(2, d.object.get("severity").?.integer);
                    try t.expectEqualStrings("{\"start\":{\"line\":2,\"character\":0},\"end\":{\"line\":2,\"character\":4}}", s.json(d.object.get("range").?));
                    warned = true;
                }
            }
        };
        try t.expect(warned);
        try s.send(.{ .jsonrpc = "2.0", .id = 2, .method = "textDocument/definition", .params = .{ .textDocument = .{ .uri = "file:///w/b.rs" }, .position = pos(0, 4) } });
        try s.send(.{ .jsonrpc = "2.0", .id = 3, .method = "textDocument/definition", .params = .{ .textDocument = .{ .uri = "file:///w/b.rs" }, .position = pos(0, 9) } });
        // No answer to 2 (it hangs), and the process ends at 3.
        try t.expectError(error.EndOfStream, s.answer(2));
        try t.expect(s.seenMethod("textDocument/publishDiagnostics") != null);
    }
    {
        var s: Session = undefined;
        try s.start(&.{"--reject-init"});
        defer s.deinit();
        try s.send(.{ .jsonrpc = "2.0", .id = 1, .method = "initialize", .params = .{} });
        try t.expectEqual(-32603, (try s.answer(1)).object.get("code").?.integer);
    }
    {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
        defer t.allocator.free(dir);
        const pids = try std.fs.path.join(t.allocator, &.{ dir, "pids" });
        defer t.allocator.free(pids);
        for (0..2) |_| {
            var s: Session = undefined;
            try s.start(&.{ "--pid-file", pids, "--exit-at-start" });
            defer s.deinit();
            try t.expectEqual(null, try s.next());
        }
        const text = try Io.Dir.cwd().readFileAlloc(t.io, pids, t.allocator, .unlimited);
        defer t.allocator.free(text);
        try t.expectEqual(2, std.mem.count(u8, text, "\n"));
    }
}
