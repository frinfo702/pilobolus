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
