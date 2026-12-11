//! Sends command captures to the workspace server for `pb-zig run`. Port of the
//! `CaptureSink` in `crates/pilobolus/src/shell.rs`, minus the writer thread: the frames are
//! small and the server local, so they are written on the caller's thread.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const protocol = @import("../protocol/root.zig");
const connectOrSpawn = @import("../app/connect.zig").connectOrSpawn;
const note = @import("note.zig").note;
const CaptureEvent = protocol.events.CaptureEvent;

pub const Sink = struct {
    io: Io,
    stream: ?Io.net.Stream,
    enc: protocol.codec.Encoder,

    /// Connects to (or starts) the workspace server. Without one, or with capture off
    /// there, the command still runs; only nothing is recorded.
    pub fn connect(gpa: Allocator, io: Io, socket: []const u8, config: ?[]const u8, server_exe: []const u8) Sink {
        return connectInner(gpa, io, socket, config, server_exe) catch |err| {
            note("pb-zig: commands are not recorded: {t}\n", .{err});
            return off(gpa, io);
        };
    }

    /// A sink that drops everything.
    pub fn off(gpa: Allocator, io: Io) Sink {
        return .{ .io = io, .stream = null, .enc = .init(gpa) };
    }

    fn connectInner(gpa: Allocator, io: Io, socket: []const u8, config: ?[]const u8, server_exe: []const u8) !Sink {
        var stream = try connectOrSpawn(gpa, io, socket, config, server_exe);
        errdefer stream.close(io);
        var enc: protocol.codec.Encoder = .init(gpa);
        errdefer enc.deinit();

        var wbuf: [4096]u8 = undefined;
        var w = stream.writer(io, &wbuf);
        const hello: protocol.ClientMessage = .{ .hello = .{
            .protocol_version = protocol.protocol_version,
            .client_name = "pb-shell",
        } };
        try enc.writeFrame(&w.interface, hello);
        const ask: protocol.ClientMessage = .{ .query = .{ .id = 1, .query = .status } };
        try enc.writeFrame(&w.interface, ask);

        var rbuf: [4096]u8 = undefined;
        var r = stream.reader(io, &rbuf);
        var fds = [_]std.posix.pollfd{.{ .fd = stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        var enabled = false;
        while (true) {
            if (try std.posix.poll(&fds, 5000) == 0) return error.ServerTimedOut;
            const msg = try protocol.codec.readMessage(protocol.ServerMessage, &r.interface, gpa) orelse
                return error.ServerClosed;
            defer msg.deinit();
            switch (msg.value) {
                .query_result => |qr| {
                    if (qr.id != 1) continue;
                    switch (qr.reply) {
                        .status => |s| {
                            enabled = s.capture != null;
                            break;
                        },
                        else => {},
                    }
                },
                .query_error => return error.QueryFailed,
                .@"error" => return error.ServerError,
                else => {},
            }
        }
        if (!enabled) {
            stream.close(io);
            enc.deinit();
            note("pb-zig: capture is off (capture.enabled = false); commands are not recorded\n", .{});
            return .{ .io = io, .stream = null, .enc = .init(gpa) };
        }
        return .{ .io = io, .stream = stream, .enc = enc };
    }

    pub fn send(s: *Sink, event: CaptureEvent) void {
        const stream = s.stream orelse return;
        var buf: [4096]u8 = undefined;
        var w = stream.writer(s.io, &buf);
        s.enc.writeFrame(&w.interface, protocol.ClientMessage{ .capture = event }) catch {
            s.stream = null;
            stream.close(s.io);
        };
    }

    pub fn close(s: *Sink) void {
        if (s.stream) |stream| {
            s.stream = null;
            stream.close(s.io);
        }
        s.enc.deinit();
        s.* = undefined;
    }
};

test {
    @import("std").testing.refAllDecls(@This());
}
