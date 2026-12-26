//! `pb proxy`: the workspace's server on stdio. A client that cannot reach the server's
//! socket (in a container, on another machine) runs `pb proxy` there through a command
//! such as `docker exec -i` or `ssh`, and talks the framed protocol over its stdin and
//! stdout (see `connect.throughCommand`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const posix = std.posix;
const connect = @import("connect.zig");

/// Relays bytes between stdio and the server on `socket`, starting one when none
/// listens, until the server hangs up.
pub fn proxy(gpa: Allocator, io: Io, socket: []const u8, config: ?[]const u8, server_exe: []const u8) !void {
    const stream = try connect.connectOrSpawn(gpa, io, socket, config, server_exe);
    defer stream.close(io);
    try relay(0, 1, stream.socket.handle);
}

/// Copies `in` to `sock` and `sock` to `out` until `sock` closes; when `in` ends, shuts
/// down `sock`'s writing side so the server sees the client leave. A thread each way, so
/// a large frame blocked one way cannot hold up the other.
fn relay(in: posix.fd_t, out: posix.fd_t, sock: posix.fd_t) !void {
    // Detached: once the server hangs up there is nothing left to send, and the process ends.
    (try std.Thread.spawn(.{}, toServer, .{ in, sock })).detach();
    try copy(sock, out);
}

fn toServer(in: posix.fd_t, sock: posix.fd_t) void {
    copy(in, sock) catch {};
    // The client left: let the server see it and finish.
    _ = std.c.shutdown(sock, std.c.SHUT.WR);
}

/// Copies `from` to `to` until `from` ends.
fn copy(from: posix.fd_t, to: posix.fd_t) !void {
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = posix.read(from, &buf) catch 0;
        if (n == 0) return;
        try writeAll(to, buf[0..n]);
    }
}

fn writeAll(fd: posix.fd_t, bytes: []const u8) !void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = std.c.write(fd, rest.ptr, rest.len);
        if (n <= 0) return error.WriteFailed;
        rest = rest[@intCast(n)..];
    }
}

const t = std.testing;

fn pair() ![2]posix.fd_t {
    var fds: [2]posix.fd_t = undefined;
    if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds) != 0) return error.SocketPairFailed;
    return fds;
}

fn readAll(fd: posix.fd_t, buf: []u8) ![]u8 {
    var len: usize = 0;
    while (len < buf.len) {
        const n = try posix.read(fd, buf[len..]);
        if (n == 0) break;
        len += n;
    }
    return buf[0..len];
}

test "the proxy relays both ways and passes on the client leaving" {
    // client <-> [in/out] relay [sock] <-> server
    const client = try pair();
    const server = try pair();
    defer for ([_]posix.fd_t{ client[0], server[0] }) |fd| {
        _ = std.c.close(fd);
    };
    _ = std.c.write(client[0], "hello", 5);
    _ = std.c.shutdown(client[0], std.c.SHUT.WR); // the client half-closes
    _ = std.c.write(server[0], "world", 5);
    _ = std.c.shutdown(server[0], std.c.SHUT.WR); // the server hangs up
    try relay(client[1], client[1], server[1]);
    var buf: [16]u8 = undefined;
    try t.expectEqualStrings("hello", try readAll(server[0], &buf)); // then EOF: the half-close came through
    // The thread toward the server is done with both once that EOF is through.
    _ = std.c.close(client[1]);
    _ = std.c.close(server[1]);
    var got: [16]u8 = undefined;
    try t.expectEqualStrings("world", try readAll(client[0], &got));
}
