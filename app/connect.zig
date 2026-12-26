//! Reaching the workspace's server, starting one when none is listening. Shared by the
//! editor client and by `pb run`, which records its command through the same server.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const paths = @import("paths.zig");

/// Connects to the server on `socket`, or starts one and waits for it, up to ten seconds or until it
/// exits.
pub fn connectOrSpawn(gpa: Allocator, io: Io, socket: []const u8, config: ?[]const u8, server_exe: []const u8) !Io.net.Stream {
    const addr: Io.net.UnixAddress = try .init(socket);
    if (addr.connect(io)) |s| return s else |_| {}

    // The log records every key typed at the default level, so only the user may read it.
    // An old log is removed rather than truncated, and an exclusive create will not follow a
    // symlink left in its place.
    const log_path = try paths.serverLogPath(gpa, socket);
    defer gpa.free(log_path);
    Io.Dir.deleteFileAbsolute(io, log_path) catch {};
    const log: ?Io.File = Io.Dir.createFileAbsolute(io, log_path, .{
        .exclusive = true,
        .permissions = .fromMode(0o600),
    }) catch null;
    defer if (log) |f| f.close(io);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ server_exe, "--server", "--socket", socket });
    if (config) |c| try argv.appendSlice(gpa, &.{ "--config", c });
    const child = try std.process.spawn(io, .{
        .argv = argv.items,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = if (log) |f| .{ .file = f } else .ignore,
    });

    var exited = false;
    var tries: usize = 0;
    while (tries < 5000) : (tries += 1) {
        if (addr.connect(io)) |s| return s else |_| {}
        // It may have lost the socket to a server started at the same time, which the
        // connection just tried after its exit would have reached.
        if (exited) break;
        var status: c_int = 0;
        exited = std.c.waitpid(child.id.?, &status, std.c.W.NOHANG) == child.id.?;
        try Io.sleep(io, .fromMilliseconds(2), .awake);
    }
    return error.ServerDidNotStart;
}

test {
    @import("std").testing.refAllDecls(@This());
}

/// A stream to a server reached through a command: one end of a socket pair, the other
/// end the stdin and stdout of `argv` (such as `docker exec -i <container> pb proxy`),
/// which relays the protocol. Its standard error is `child.stderr`, a pipe: read it, or the
/// command can block on it. Closing the stream ends the command's input; wait for `child` then.
pub fn throughCommand(io: Io, argv: []const []const u8) !struct { stream: Io.net.Stream, child: std.process.Child } {
    var fds: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds) != 0) return error.SocketPairFailed;
    errdefer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    // Or the command inherits our end too, and never sees its input end. Its stdin and
    // stdout are dups, which do not keep the flag.
    for (fds) |fd| if (std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC)) != 0) return error.SocketPairFailed;
    const end: Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    const child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .{ .file = end },
        .stdout = .{ .file = end },
        .stderr = .pipe,
    });
    return .{ .stream = .{ .socket = .{ .handle = fds[0], .address = .{ .ip4 = .loopback(0) } } }, .child = child };
}

test "a command's stdin and stdout are the stream, and closing it ends the command" {
    const io = std.testing.io;
    var through = try throughCommand(io, &.{"cat"});
    const stream = through.stream;
    var wbuf: [16]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try w.interface.writeAll("hello");
    try w.interface.flush();
    var rbuf: [16]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    try std.testing.expectEqualStrings("hello", try r.interface.take(5));
    // `cat` sees its input end only if it holds no copy of our end: this hangs otherwise.
    stream.close(io);
    _ = try through.child.wait(io);
}
