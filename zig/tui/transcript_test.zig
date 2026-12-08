//! Replays the client side of the Rust E2E snapshot cases (`testdata/tui/transcripts.jsonl`)
//! through the Zig client, without a server: every message it sends, every frame it draws
//! and the screen after each step must match what the Rust client did.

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

test "the Zig client sends and draws what the Rust client did" {
    var cases = testdata.lines(testdata.tui_transcripts);
    var n: usize = 0;
    while (cases.next()) |line| : (n += 1) try replayCase(testing.allocator, line);
    try testing.expect(n >= 50);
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

    fn deinit(r: *Replay) void {
        if (r.client) |*c| c.deinit();
        if (r.vt) |*v| v.deinit();
        for (r.frames.items) |f| r.gpa.free(f);
        r.frames.deinit(r.gpa);
        r.frame.deinit();
        r.to_server.deinit();
    }

    fn step(r: *Replay, tag: []const u8, v: Value) !void {
        const eql = std.mem.eql;
        if (eql(u8, tag, "start")) {
            const size: protocol.view.ViewportSize = .{
                .width = try serde.read(u16, r.arena, v.object.get("width").?),
                .height = try serde.read(u16, r.arena, v.object.get("height").?),
            };
            r.vt = try .init(r.gpa, size.width, size.height);
            r.client = .init(r.gpa, &r.to_server.writer);
            const document = try serde.read(?[]const u8, r.arena, v.object.get("document").?);
            try r.client.?.startSession(v.object.get("client_name").?.string, document, size);
        } else if (eql(u8, tag, "key")) {
            _ = try r.client.?.onInputEvent(.{ .key = try serde.read(protocol.input.KeyEvent, r.arena, v) });
        } else if (eql(u8, tag, "stdin")) {
            const bytes = try r.arena.alloc(u8, v.array.items.len);
            for (v.array.items, bytes) |b, *o| o.* = try serde.read(u8, r.arena, b);
            _ = try r.client.?.onStdin(bytes);
        } else if (eql(u8, tag, "paste")) {
            _ = try r.client.?.onInputEvent(.{ .paste = v.string });
        } else if (eql(u8, tag, "resize")) {
            const size = try serde.read(protocol.view.ViewportSize, r.arena, v);
            try r.vt.?.resize(size.width, size.height);
            try r.client.?.onResize(size);
        } else if (eql(u8, tag, "server")) {
            const msg = try serde.read(protocol.ServerMessage, r.arena, v);
            r.frame.clearRetainingCapacity();
            _ = try r.client.?.onServer(msg, false, &r.frame.writer);
            if (r.frame.written().len > 0) {
                try r.frames.append(r.gpa, try r.gpa.dupe(u8, r.frame.written()));
                try r.vt.?.feed(r.frame.written());
            }
        } else if (eql(u8, tag, "client")) {
            try r.expectSent(v);
        } else if (eql(u8, tag, "frame")) {
            if (r.frames_pos == r.frames.items.len) return error.MissingFrame;
            try testing.expectEqualStrings(v.string, r.frames.items[r.frames_pos]);
            r.frames_pos += 1;
        } else if (eql(u8, tag, "screen")) {
            try r.expectAllAccountedFor();
            var out: Writer.Allocating = .init(r.gpa);
            defer out.deinit();
            try r.vt.?.grid.writeFramedSnapshot(&out.writer);
            try testing.expectEqualStrings(v.string, out.written());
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
        if (!jsonEql(got, want)) {
            std.debug.print("sent {s}\n", .{payload});
            return error.ClientMessageMismatch;
        }
    }

    fn expectAllAccountedFor(r: *Replay) !void {
        if (r.sent_pos != r.to_server.written().len) return error.UnexpectedClientMessage;
        if (r.frames_pos != r.frames.items.len) return error.UnexpectedFrame;
    }
};

fn replayCase(gpa: Allocator, line: []const u8) !void {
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
    };
    defer r.deinit();
    for (events, 0..) |ev, i| {
        const tag = ev.object.keys()[0];
        r.step(tag, ev.object.values()[0]) catch |err| {
            std.debug.print("case {s}, event {d} ({s}): {t}\n", .{ name, i, tag, err });
            return err;
        };
    }
    try r.expectAllAccountedFor();
}

fn jsonEql(a: Value, b: Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .null => true,
        .bool => |x| x == b.bool,
        .integer => |x| x == b.integer,
        .float => |x| x == b.float,
        .number_string => |x| std.mem.eql(u8, x, b.number_string),
        .string => |x| std.mem.eql(u8, x, b.string),
        .array => |x| x.items.len == b.array.items.len and for (x.items, b.array.items) |p, q| {
            if (!jsonEql(p, q)) break false;
        } else true,
        .object => |x| x.count() == b.object.count() and for (x.keys(), x.values()) |k, p| {
            const q = b.object.get(k) orelse break false;
            if (!jsonEql(p, q)) break false;
        } else true,
    };
}
