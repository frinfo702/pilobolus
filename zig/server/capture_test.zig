//! Captured commands in the editor, ported from `crates/pilobolus/tests/phase4_capture.rs`:
//! a read-only buffer that streams, moves by prompt, opens `path:line:col` relative to the
//! command's directory, and forgets the oldest records.

const std = @import("std");
const t = std.testing;
const gpa = t.allocator;
const protocol = @import("../protocol/root.zig");
const input = protocol.input;
const events = protocol.events;
const server_ = @import("server.zig");
const Server = server_.Server;
const Outcome = server_.Outcome;
const services = @import("services.zig");

const Tmp = struct {
    tmp: t.TmpDir,
    root: [:0]u8,

    fn init() !Tmp {
        var tmp = t.tmpDir(.{});
        errdefer tmp.cleanup();
        return .{ .tmp = tmp, .root = try tmp.dir.realPathFileAlloc(t.io, ".", gpa) };
    }

    fn deinit(d: *Tmp) void {
        gpa.free(d.root);
        d.tmp.cleanup();
    }

    fn path(d: *const Tmp, name: []const u8) ![]u8 {
        return std.fs.path.join(gpa, &.{ d.root, name });
    }
};

fn writeFile(path: []const u8, data: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(t.io, .{ .sub_path = path, .data = data });
}

/// A server on a scratch workspace, with a view on notes.txt.
fn attach(s: *Server, path: []const u8) !protocol.view.ViewId {
    var o = s.handle(.{ .attach_view = .{ .document = path, .size = .{ .width = 80, .height = 16 } } });
    defer o.deinit();
    return o.attached_view orelse error.NotAttached;
}

fn sendKeys(s: *Server, view_id: protocol.view.ViewId, keys: []const u8) !void {
    const evs = try input.parseKeyNotation(gpa, keys);
    defer gpa.free(evs);
    for (evs, 1..) |ev, seq| {
        var o = s.handle(.{ .input = .{ .view_id = view_id, .seq = seq, .event = .{ .key = ev } } });
        o.deinit();
    }
}

fn press(s: *Server, view_id: protocol.view.ViewId, text: []const u8) void {
    var o = s.handle(.{ .input = .{ .view_id = view_id, .seq = 1, .event = .{ .paste = text } } });
    o.deinit();
}

fn documentText(s: *Server, view_id: protocol.view.ViewId) ![]u8 {
    const doc = s.document(s.viewDocument(view_id).?).?;
    return doc.text(gpa);
}

fn title(s: *Server, view_id: protocol.view.ViewId) []const u8 {
    const v = s.views.get(view_id).?;
    return s.documents.get(v.document_id).?.title;
}

fn readOnly(s: *Server, view_id: protocol.view.ViewId) bool {
    const v = s.views.get(view_id).?;
    return s.documents.get(v.document_id).?.read_only;
}

fn cursorRow(s: *Server, view_id: protocol.view.ViewId) u32 {
    const v = s.views.get(view_id).?;
    const m = s.documents.get(v.document_id).?;
    var sel = m.doc.selectionsFor(&v.ctx);
    defer sel.deinit(gpa);
    return m.doc.rope().offsetToPoint(sel.primary().cursor(m.doc.rope())).row;
}

fn cursorPoint(s: *Server, view_id: protocol.view.ViewId) protocol.view.TextPoint {
    const v = s.views.get(view_id).?;
    const m = s.documents.get(v.document_id).?;
    var sel = m.doc.selectionsFor(&v.ctx);
    defer sel.deinit(gpa);
    const p = m.doc.rope().offsetToPoint(sel.primary().cursor(m.doc.rope()));
    return .{ .line = p.row, .column_byte = p.column };
}

fn command(s: *Server, id: u64, cmd: []const u8, cwd: ?[]const u8, chunks: []const []const u8, exit: ?i32) !void {
    var start = s.handle(.{ .capture = .{ .start = .{ .id = id, .command = cmd, .cwd = cwd } } });
    start.deinit();
    for (chunks) |c| {
        var out = s.handle(.{ .capture = .{ .output = .{ .id = id, .text = c } } });
        out.deinit();
    }
    var end = s.handle(.{ .capture = .{ .end = .{ .id = id, .exit_code = exit } } });
    end.deinit();
}

test "records stream into a read-only buffer" {
    var d: Tmp = try .init();
    defer d.deinit();
    const notes = try d.path("notes.txt");
    defer gpa.free(notes);
    try writeFile(notes, "notes\n");
    var s: Server = .init(gpa, t.io);
    defer s.deinit();
    const v = try attach(&s, notes);

    try sendKeys(&s, v, ":output<ret>");
    try t.expectEqualStrings("*capture*", title(&s, v));
    try t.expect(readOnly(&s, v));

    // Output shows up while the command still runs.
    var start = s.handle(.{ .capture = .{ .start = .{ .id = 1, .command = "cargo test", .cwd = null } } });
    start.deinit();
    var out1 = s.handle(.{ .capture = .{ .output = .{ .id = 1, .text = "running 2 tests\n" } } });
    out1.deinit();
    {
        const text = try documentText(&s, v);
        defer gpa.free(text);
        try t.expect(std.mem.indexOf(u8, text, "running 2 tests") != null);
    }
    var out2 = s.handle(.{ .capture = .{ .output = .{ .id = 1, .text = "test result: FAILED\n" } } });
    out2.deinit();
    var end1 = s.handle(.{ .capture = .{ .end = .{ .id = 1, .exit_code = 101 } } });
    end1.deinit();
    try command(&s, 2, "ls", null, &.{ "a\n", "b\n" }, 0);
    {
        const text = try documentText(&s, v);
        defer gpa.free(text);
        try t.expectEqualStrings("$ cargo test\nrunning 2 tests\ntest result: FAILED\n[exit 101]\n$ ls\na\nb\n", text);
    }

    // Edits are refused, in every form.
    const before = try documentText(&s, v);
    defer gpa.free(before);
    try sendKeys(&s, v, "ggihello<esc>");
    try sendKeys(&s, v, "xd");
    try sendKeys(&s, v, "u");
    press(&s, v, "pasted");
    {
        const after = try documentText(&s, v);
        defer gpa.free(after);
        try t.expectEqualStrings(before, after);
    }
    try t.expectEqualStrings("*capture* is read-only", s.views.get(v).?.status_message.?);

    // Search works as in any buffer.
    try sendKeys(&s, v, "gg/FAILED<ret>");
    try t.expectEqual(@as(u32, 2), cursorRow(&s, v));
}

test "prompts move and paths open from the command directory" {
    var d: Tmp = try .init();
    defer d.deinit();
    const notes = try d.path("notes.txt");
    defer gpa.free(notes);
    try writeFile(notes, "notes\n");
    const src = try d.path("src");
    defer gpa.free(src);
    try std.Io.Dir.cwd().createDirPath(t.io, src);
    const lib = try d.path("src/lib.rs");
    defer gpa.free(lib);
    try writeFile(lib, "fn a() {}\nfn b() {}\nfn c() {}\n");

    var s: Server = .init(gpa, t.io);
    defer s.deinit();
    s.config.dialect = .vim;
    const v = try attach(&s, notes);

    try command(&s, 1, "make", null, &.{"ok\n"}, 0);
    // Run in src/, so `lib.rs:3:4` is relative to it.
    try command(&s, 2, "cargo check", src, &.{ "warning: unused\n", "  --> lib.rs:3:4\n" }, 0);
    try command(&s, 3, "true", null, &.{}, 0);
    try sendKeys(&s, v, ":output<ret>");
    try sendKeys(&s, v, "gg");
    try sendKeys(&s, v, "]p");
    try t.expectEqual(@as(u32, 2), cursorRow(&s, v));
    try sendKeys(&s, v, "]p");
    try t.expectEqual(@as(u32, 5), cursorRow(&s, v));
    try sendKeys(&s, v, "]p");
    try t.expectEqualStrings("no later command", s.views.get(v).?.status_message.?);
    try sendKeys(&s, v, "[p");
    try t.expectEqual(@as(u32, 2), cursorRow(&s, v));

    // `gf` on the warning's path opens it in the command's directory.
    try sendKeys(&s, v, "2j$");
    try sendKeys(&s, v, "gf");
    try t.expectEqualStrings("lib.rs", title(&s, v));
    try t.expectEqual(protocol.view.TextPoint{ .line = 2, .column_byte = 3 }, cursorPoint(&s, v));
    try sendKeys(&s, v, "<C-o>");
    try t.expectEqualStrings("*capture*", title(&s, v));
}

/// A message log sink collecting the finished capture records.
const Sink = struct {
    records: std.ArrayList(Record) = .empty,

    const Record = struct { command: []u8, output: []u8 };

    fn func(ctx: *anyopaque, event: protocol.events.Event) void {
        const sink: *Sink = @ptrCast(@alignCast(ctx));
        switch (event) {
            .capture => |c| sink.records.append(gpa, .{
                .command = gpa.dupe(u8, c.command) catch @panic("out of memory"),
                .output = gpa.dupe(u8, c.output) catch @panic("out of memory"),
            }) catch @panic("out of memory"),
            else => {},
        }
    }

    fn deinit(sink: *Sink) void {
        for (sink.records.items) |r| {
            gpa.free(r.command);
            gpa.free(r.output);
        }
        sink.records.deinit(gpa);
    }
};

test "the oldest records go first" {
    var d: Tmp = try .init();
    defer d.deinit();
    const notes = try d.path("notes.txt");
    defer gpa.free(notes);
    try writeFile(notes, "notes\n");
    var sink: Sink = .{};
    defer sink.deinit();
    var log: services.MessageLog = .init(gpa, t.io, 16);
    defer log.deinit();
    log.setSink(.{ .ctx = &sink, .func = Sink.func });

    var s: Server = .init(gpa, t.io);
    defer s.deinit();
    s.config.capture_max_records = 10;
    s.config.capture_max_bytes = 4096;
    s.messages = &log;
    const v = try attach(&s, notes);
    try sendKeys(&s, v, ":output<ret>");

    var buf: [32]u8 = undefined;
    for (0..25) |i| {
        const cmd = try std.fmt.bufPrint(&buf, "echo {d}", .{i});
        var out_buf: [16]u8 = undefined;
        try command(&s, i, cmd, null, &.{try std.fmt.bufPrint(&out_buf, "out {d}\n", .{i})}, 0);
    }
    const text = try documentText(&s, v);
    defer gpa.free(text);
    try t.expect(std.mem.indexOf(u8, text, "$ echo 0\n") == null);
    try t.expect(std.mem.endsWith(u8, text, "$ echo 24\nout 24\n"));
    const status = s.captureStatus().?;
    try t.expect(status.records <= 10 and status.records >= 9);
    try t.expectEqual(@as(u64, text.len), status.bytes);

    // Records past the byte cap: one big command keeps only its tail.
    var big: [300 * 11]u8 = undefined;
    var chunks: [300][]const u8 = undefined;
    var big_len: usize = 0;
    for (0..300) |i| {
        const line = try std.fmt.bufPrint(big[big_len..], "line {d:0>4}\n", .{i});
        chunks[i] = line;
        big_len += line.len;
    }
    try command(&s, 99, "big", null, &chunks, 0);
    const after = try documentText(&s, v);
    defer gpa.free(after);
    try t.expect(after.len <= 4096);
    try t.expect(std.mem.endsWith(u8, after, "line 0299\n"));
    try t.expect(std.mem.startsWith(u8, after, "line ") or std.mem.startsWith(u8, after, "$ "));

    // Subscribers get each finished record whole.
    try t.expectEqual(@as(usize, 26), sink.records.items.len);
    try t.expectEqualStrings("echo 3", sink.records.items[3].command);
    try t.expectEqualStrings("out 3\n", sink.records.items[3].output);
    try t.expectEqual(@as(usize, 300), std.mem.count(u8, sink.records.items[25].output, "\n"));
}

test "with capture off nothing is recorded" {
    var d: Tmp = try .init();
    defer d.deinit();
    const notes = try d.path("notes.txt");
    defer gpa.free(notes);
    try writeFile(notes, "notes\n");
    var s: Server = .init(gpa, t.io);
    defer s.deinit();
    s.config.capture_enabled = false;
    const v = try attach(&s, notes);

    var o = s.handle(.{ .capture = .{ .start = .{ .id = 1, .command = "x", .cwd = null } } });
    defer o.deinit();
    try t.expectEqual(@as(usize, 1), o.direct_replies.items.len);
    const err = o.direct_replies.items[0].@"error";
    try t.expect(std.mem.indexOf(u8, err.message, "capture.enabled = false") != null);

    try sendKeys(&s, v, ":output<ret>");
    try t.expectEqualStrings("notes.txt", title(&s, v));
    try t.expectEqual(@as(?protocol.query.CaptureStatusReport, null), s.captureStatus());
}
