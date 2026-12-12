//! Replays the client side of the Rust E2E snapshot cases (`testdata/tui/transcripts.jsonl`)
//! through the client, without a server: every message it sends, every frame it draws
//! and the screen after each step must match what the Rust client did.
//! `PB_UPDATE_FIXTURES=1` rewrites the frames and screens from the current client (the
//! messages it sends are still checked).

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Writer = std.Io.Writer;
const testdata = @import("../testdata.zig");
const protocol = @import("../protocol/root.zig");
const serde = protocol.serde;
const TuiClient = @import("client.zig").TuiClient;
const VirtualTerminal = @import("vt.zig").VirtualTerminal;

test "the client sends and draws what the recorded transcripts expect" {
    const update = if (std.c.getenv("PB_UPDATE_FIXTURES")) |v| std.mem.eql(u8, std.mem.span(v), "1") else false;
    var file: std.ArrayList(u8) = .empty;
    defer file.deinit(testing.allocator);
    var cases = testdata.lines(testdata.tui_transcripts);
    var n: usize = 0;
    while (cases.next()) |line| : (n += 1) try replayCase(testing.allocator, line, if (update) &file else null);
    try testing.expect(n >= 50);
    if (update) try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = "testdata/tui/transcripts.jsonl", .data = file.items });
}

const Replay = struct {
    gpa: Allocator,
    arena: Allocator,
    to_server: Writer.Allocating,
    /// How much of `to_server` the transcript has accounted for.
    sent_pos: usize = 0,
    frame: Writer.Allocating,
    /// Frames drawn and not yet matched against the transcript.
    frames: std.ArrayList([]u8) = .empty,
    frames_pos: usize = 0,
    client: ?TuiClient = null,
    vt: ?VirtualTerminal = null,
    /// Rewrite frames and screens instead of comparing them.
    update: bool = false,

    fn deinit(r: *Replay) void {
        if (r.client) |*c| c.deinit();
        if (r.vt) |*v| v.deinit();
        for (r.frames.items) |f| r.gpa.free(f);
        r.frames.deinit(r.gpa);
        r.frame.deinit();
        r.to_server.deinit();
    }

    fn step(r: *Replay, tag: []const u8, v: *Value) !void {
        const eql = std.mem.eql;
        if (eql(u8, tag, "start")) {
            const size: protocol.view.ViewportSize = .{
                .width = try serde.read(u16, r.arena, v.*.object.get("width").?),
                .height = try serde.read(u16, r.arena, v.*.object.get("height").?),
            };
            r.vt = try .init(r.gpa, size.width, size.height);
            r.client = .init(r.gpa, &r.to_server.writer);
            const document = try serde.read(?[]const u8, r.arena, v.*.object.get("document").?);
            try r.client.?.startSession(v.*.object.get("client_name").?.string, document, size);
        } else if (eql(u8, tag, "key")) {
            _ = try r.client.?.onInputEvent(.{ .key = try serde.read(protocol.input.KeyEvent, r.arena, v.*) });
        } else if (eql(u8, tag, "stdin")) {
            const bytes = try r.arena.alloc(u8, v.*.array.items.len);
            for (v.*.array.items, bytes) |b, *o| o.* = try serde.read(u8, r.arena, b);
            _ = try r.client.?.onStdin(bytes);
        } else if (eql(u8, tag, "paste")) {
            _ = try r.client.?.onInputEvent(.{ .paste = v.*.string });
        } else if (eql(u8, tag, "resize")) {
            const size = try serde.read(protocol.view.ViewportSize, r.arena, v.*);
            try r.vt.?.resize(size.width, size.height);
            try r.client.?.onResize(size);
        } else if (eql(u8, tag, "server")) {
            const msg = try serde.read(protocol.ServerMessage, r.arena, v.*);
            r.frame.clearRetainingCapacity();
            _ = try r.client.?.onServer(msg, false, &r.frame.writer);
            if (r.frame.written().len > 0) {
                try r.frames.append(r.gpa, try r.gpa.dupe(u8, r.frame.written()));
                try r.vt.?.feed(r.frame.written());
            }
        } else if (eql(u8, tag, "client")) {
            try r.expectSent(v.*);
        } else if (eql(u8, tag, "frame")) {
            if (r.frames_pos == r.frames.items.len) return error.MissingFrame;
            if (r.update) {
                v.* = .{ .string = try r.arena.dupe(u8, r.frames.items[r.frames_pos]) };
            } else try testing.expectEqualStrings(v.*.string, r.frames.items[r.frames_pos]);
            r.frames_pos += 1;
        } else if (eql(u8, tag, "screen")) {
            try r.expectAllAccountedFor();
            var out: Writer.Allocating = .init(r.gpa);
            defer out.deinit();
            try r.vt.?.grid.writeFramedSnapshot(&out.writer);
            if (r.update) {
                v.* = .{ .string = try r.arena.dupe(u8, out.written()) };
            } else try testing.expectEqualStrings(v.*.string, out.written());
        } else {
            std.debug.print("unknown transcript event {s}\n", .{tag});
            return error.UnknownEvent;
        }
    }

    /// The next message the client sent must equal `want`, compared as JSON values (the
    /// transcript's objects have their keys sorted).
    fn expectSent(r: *Replay, want: Value) !void {
        const bytes = r.to_server.written()[r.sent_pos..];
        if (bytes.len < 4) return error.MissingClientMessage;
        const len = std.mem.readInt(u32, bytes[0..4], .little);
        const payload = bytes[4..][0..len];
        r.sent_pos += 4 + len;
        const got = try std.json.parseFromSliceLeaky(Value, r.arena, payload, .{ .parse_numbers = false });
        if (!testdata.jsonEql(got, want)) {
            std.debug.print("sent {s}\n", .{payload});
            return error.ClientMessageMismatch;
        }
    }

    fn expectAllAccountedFor(r: *Replay) !void {
        if (r.sent_pos != r.to_server.written().len) return error.UnexpectedClientMessage;
        if (r.frames_pos != r.frames.items.len) return error.UnexpectedFrame;
    }
};

fn replayCase(gpa: Allocator, line: []const u8, file: ?*std.ArrayList(u8)) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const root = try std.json.parseFromSliceLeaky(Value, arena.allocator(), line, .{ .parse_numbers = false });
    const name = root.object.get("name").?.string;
    const events = root.object.get("events").?.array.items;

    var r: Replay = .{
        .gpa = gpa,
        .arena = arena.allocator(),
        .to_server = .init(gpa),
        .frame = .init(gpa),
        .update = file != null,
    };
    defer r.deinit();
    for (events, 0..) |ev, i| {
        const tag = ev.object.keys()[0];
        r.step(tag, &ev.object.values()[0]) catch |err| {
            std.debug.print("case {s}, event {d} ({s}): {t}\n", .{ name, i, tag, err });
            return err;
        };
    }
    try r.expectAllAccountedFor();
    if (file) |f| {
        var encoded: Writer.Allocating = .init(gpa);
        defer encoded.deinit();
        try std.json.Stringify.value(root, .{}, &encoded.writer);
        try f.appendSlice(gpa, encoded.written());
        try f.append(gpa, '\n');
    }
}
