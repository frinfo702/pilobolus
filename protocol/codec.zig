//! Length-prefixed JSON frames: a little-endian `u32` payload length, then the payload.
//! Port of `crates/editor_protocol/src/codec.rs`.

const std = @import("std");
const wire = @import("serde.zig");
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;

/// Largest payload either side sends or accepts (16 MiB), against corrupt length headers.
pub const max_frame_bytes: usize = 16 * 1024 * 1024;

pub const FrameError = error{ FrameTooLarge, TruncatedFrame };

/// Serializes messages into frames, reusing one buffer across messages.
pub const Encoder = struct {
    buf: Writer.Allocating,

    pub fn init(gpa: std.mem.Allocator) Encoder {
        return .{ .buf = .init(gpa) };
    }

    pub fn deinit(e: *Encoder) void {
        e.buf.deinit();
    }

    /// Writes `msg` as one frame to `out` and flushes it.
    pub fn writeFrame(e: *Encoder, out: *Writer, msg: anytype) (Writer.Error || FrameError)!void {
        e.buf.clearRetainingCapacity();
        // The buffer only fails to grow when out of memory.
        wire.write(&e.buf.writer, msg) catch return error.WriteFailed;
        const payload = e.buf.written();
        if (payload.len > max_frame_bytes) return error.FrameTooLarge;
        try out.writeInt(u32, @intCast(payload.len), .little);
        try out.writeAll(payload);
        try out.flush();
    }
};

/// Reads one frame's payload, allocated with `gpa`. Returns `null` on a clean end of stream
/// at a frame boundary; an end of stream inside a frame is `error.TruncatedFrame`.
pub fn readFrame(r: *Reader, gpa: std.mem.Allocator) (Reader.Error || FrameError || error{OutOfMemory})!?[]u8 {
    const first = r.takeByte() catch |err| switch (err) {
        error.EndOfStream => return null,
        else => |e| return e,
    };
    const rest = r.takeArray(3) catch |err| switch (err) {
        error.EndOfStream => return error.TruncatedFrame,
        else => |e| return e,
    };
    const len = std.mem.readInt(u32, &[4]u8{ first, rest[0], rest[1], rest[2] }, .little);
    if (len > max_frame_bytes) return error.FrameTooLarge;
    const payload = try gpa.alloc(u8, len);
    errdefer gpa.free(payload);
    r.readSliceAll(payload) catch |err| switch (err) {
        error.EndOfStream => return error.TruncatedFrame,
        else => |e| return e,
    };
    return payload;
}

/// Reads and decodes one message. `null` on a clean end of stream.
pub fn readMessage(comptime T: type, r: *Reader, gpa: std.mem.Allocator) !?wire.Parsed(T) {
    const payload = try readFrame(r, gpa) orelse return null;
    defer gpa.free(payload);
    return try wire.parse(T, gpa, payload);
}

const testing = std.testing;
const view = @import("view.zig");
const testdata = @import("../testdata.zig");

/// Decodes every fixture line as `T` and encodes it back, expecting the same bytes.
fn expectRoundTrips(comptime T: type, jsonl: []const u8) !void {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var lines = testdata.lines(jsonl);
    var n: usize = 0;
    while (lines.next()) |line| : (n += 1) {
        const parsed = wire.parse(T, testing.allocator, line) catch |err| {
            std.debug.print("cannot decode {s}: {t}\n", .{ line, err });
            return err;
        };
        defer parsed.deinit();
        out.clearRetainingCapacity();
        try wire.write(&out.writer, parsed.value);
        testing.expectEqualStrings(line, out.written()) catch |err| {
            std.debug.print("in {s}\n", .{@typeName(T)});
            return err;
        };
    }
    try testing.expect(n > 0);
}

test "every Rust-encoded message decodes and encodes back to the same bytes" {
    try expectRoundTrips(view.ClientMessage, testdata.client_messages);
    try expectRoundTrips(view.ServerMessage, testdata.server_messages);
}

test "frames round-trip and end cleanly only at a boundary" {
    var enc: Encoder = .init(testing.allocator);
    defer enc.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try enc.writeFrame(&out.writer, view.ClientMessage{ .shutdown = {} });
    try enc.writeFrame(&out.writer, view.ClientMessage{ .save = .{ .view_id = @fromBackingInt(@intCast(7)) } });
    const bytes = out.written();
    try testing.expectEqualSlices(u8, &.{ 10, 0, 0, 0 }, bytes[0..4]);

    var r: Reader = .fixed(bytes);
    const a = (try readMessage(view.ClientMessage, &r, testing.allocator)).?;
    defer a.deinit();
    try testing.expect(a.value == .shutdown);
    const b = (try readMessage(view.ClientMessage, &r, testing.allocator)).?;
    defer b.deinit();
    try testing.expectEqual(@as(view.ViewId, @fromBackingInt(@intCast(7))), b.value.save.view_id);
    try testing.expectEqual(null, try readMessage(view.ClientMessage, &r, testing.allocator));

    var cut: Reader = .fixed(bytes[0..6]);
    try testing.expectError(error.TruncatedFrame, readFrame(&cut, testing.allocator));
    var cut_header: Reader = .fixed(bytes[0..2]);
    try testing.expectError(error.TruncatedFrame, readFrame(&cut_header, testing.allocator));
}

test "an oversized length is refused before allocating" {
    var r: Reader = .fixed(&.{ 0x01, 0x00, 0x00, 0x01 });
    try testing.expectError(error.FrameTooLarge, readFrame(&r, testing.allocator));
}
