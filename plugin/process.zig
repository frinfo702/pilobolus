//! A long-running child of a plugin (`backend.spawn`): the plugin writes to its standard
//! input and gets each line of its standard output as an event.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const oom = @import("../sum_tree/sum_tree.zig").oom;

/// Longer lines are dropped whole.
const max_line_bytes = 3 * 1024 * 1024;

/// Where the reader thread reports: a line, or null once the output ends.
pub const Sink = struct {
    ctx: *anyopaque,
    line: *const fn (ctx: *anyopaque, p: *Process, line: ?[]const u8) void,
};

pub const Process = struct {
    gpa: Allocator,
    io: Io,
    id: u64,
    plugin_id: []u8,
    child: std.process.Child,
    pid: std.posix.pid_t,
    sink: Sink,
    reader: std.Thread = undefined,
    ended: std.atomic.Value(bool) = .init(false),

    pub fn spawn(gpa: Allocator, io: Io, id: u64, plugin_id: []const u8, argv: []const []const u8, cwd: ?[]const u8, sink: Sink) !*Process {
        const p = try gpa.create(Process);
        errdefer gpa.destroy(p);
        const child = try std.process.spawn(io, .{
            .argv = argv,
            .cwd = if (cwd) |d| .{ .path = d } else .inherit,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
            // Its own group, so that `stop` reaches what it started.
            .pgid = 0,
        });
        p.* = .{
            .gpa = gpa,
            .io = io,
            .id = id,
            .plugin_id = gpa.dupe(u8, plugin_id) catch oom(),
            .child = child,
            .pid = child.id.?,
            .sink = sink,
        };
        errdefer {
            _ = std.c.kill(-p.pid, .KILL);
            p.child.kill(io);
            gpa.free(p.plugin_id);
        }
        p.reader = try std.Thread.spawn(.{}, readLoop, .{p});
        return p;
    }

    pub fn write(p: *Process, data: []const u8) !void {
        const stdin = p.child.stdin orelse return error.BrokenPipe;
        try stdin.writeStreamingAll(p.io, data);
    }

    /// Asks the group to end; the reader then sees the end of the output.
    pub fn terminate(p: *Process) void {
        _ = std.c.kill(-p.pid, .TERM);
    }

    /// How long `destroy` waits for a child to leave on the end of its input.
    const leave_ms = 2000;

    /// Closes the input, then kills what has not left; joins and frees. Not from the reader
    /// thread.
    pub fn destroy(p: *Process) void {
        if (p.child.stdin) |stdin| {
            stdin.close(p.io);
            p.child.stdin = null;
        }
        var waited: u32 = 0;
        while (!p.ended.load(.acquire) and waited < leave_ms) : (waited += 10)
            Io.sleep(p.io, .fromMilliseconds(10), .awake) catch break;
        _ = std.c.kill(-p.pid, .KILL);
        p.reader.join();
        // Reaps the child and closes its pipes.
        p.child.kill(p.io);
        p.gpa.free(p.plugin_id);
        p.gpa.destroy(p);
    }

    fn readLoop(p: *Process) void {
        var buf: [16 * 1024]u8 = undefined;
        var r = p.child.stdout.?.readerStreaming(p.io, &buf);
        var line: Io.Writer.Allocating = .init(p.gpa);
        defer line.deinit();
        while (true) {
            line.clearRetainingCapacity();
            _ = r.interface.streamDelimiterLimit(&line.writer, '\n', .limited(max_line_bytes)) catch |e| switch (e) {
                error.StreamTooLong => {
                    _ = r.interface.discardDelimiterInclusive('\n') catch break;
                    continue;
                },
                else => break,
            };
            // The delimiter, or the end of the output.
            _ = r.interface.takeByte() catch break;
            p.sink.line(p.sink.ctx, p, line.written());
        }
        p.ended.store(true, .release);
        p.sink.line(p.sink.ctx, p, null);
    }
};
