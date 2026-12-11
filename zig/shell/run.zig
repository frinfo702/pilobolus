//! `pb-zig run -- <cmd>` and `pb-zig shell`: run a command or the user's shell under a
//! pseudo-terminal, pass every byte through untouched, and send the commands and their
//! cleaned output to the workspace server. Port of `run` in
//! `crates/pilobolus/src/shell.rs`.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Recorder = @import("../capture/root.zig").Recorder;
const CaptureEvent = @import("../protocol/root.zig").events.CaptureEvent;
const terminal = @import("../tui/terminal.zig");
const ViewportSize = @import("../protocol/root.zig").view.ViewportSize;
const integration = @import("integration.zig");
const note = @import("note.zig").note;

extern "c" fn fork() c_int;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;
extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern "c" fn posix_openpt(flags: c_int) c_int;
extern "c" fn grantpt(fd: c_int) c_int;
extern "c" fn unlockpt(fd: c_int) c_int;
extern "c" fn ptsname(fd: c_int) ?[*:0]u8;

const TIOCSCTTY: c_ulong = switch (builtin.os.tag) {
    .macos, .ios, .tvos, .watchos, .visionos => 0x20007461,
    .linux => 0x540E,
    else => @compileError("no TIOCSCTTY for this platform"),
};

const TIOCSWINSZ: c_ulong = switch (builtin.os.tag) {
    .macos, .ios, .tvos, .watchos, .visionos => 0x80087467,
    .linux => 0x5414,
    else => @compileError("no TIOCSWINSZ for this platform"),
};

/// Runs the command with the terminal's input forwarded to it. Returns the command's exit
/// code, or 1 when a signal ended it.
pub fn run(gpa: Allocator, io: Io, argv: []const [:0]const u8, sink: anytype) !u8 {
    const line = try shellJoin(gpa, argv);
    defer gpa.free(line);
    return runWithInput(gpa, io, .{ .argv = argv, .record = line }, sink, 0, 1);
}

/// Runs the user's shell with OSC 133 marks, recording every command it runs. Exits with the
/// shell's code.
pub fn shell(gpa: Allocator, io: Io, sink: anytype, runtime_dir: []const u8, env: *const std.process.Environ.Map) !u8 {
    if (env.get("PB_SHELL") != null) {
        note("pb-zig: already inside pb shell\n", .{});
        return 2;
    }
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const job = try integration.command(arena_state.allocator(), io, runtime_dir, env);
    defer if (job.scripts) |s| s.remove();
    return runWithInput(gpa, io, .{ .argv = job.argv }, sink, 0, 1);
}

const Invocation = struct {
    argv: []const [:0]const u8,
    /// The command line to record before it starts; null when the shell's own marks report
    /// each command instead.
    record: ?[]const u8 = null,
};

fn runWithInput(gpa: Allocator, io: Io, job: Invocation, sink: anytype, stdin_fd: ?posix.fd_t, stdout_fd: posix.fd_t) !u8 {
    const cwd = try Io.Dir.cwd().realPathFileAlloc(io, ".", gpa);
    defer gpa.free(cwd);
    var size = terminal.currentSize() orelse ViewportSize{ .width = 80, .height = 24 };
    const pty = try openPty(size);
    defer _ = close(pty.master);

    const interactive = if (stdin_fd) |fd| std.c.isatty(fd) != 0 else false;
    const term = posix.tcgetattr(pty.slave) catch null;
    if (!interactive) noEcho(pty.slave, term);
    const eof_byte = if (term) |t| t.cc[@backingInt(posix.V.EOF)] else 4;

    var recorder = Recorder.init(gpa, @as(u64, @intCast(std.c.getpid())) << 32);
    defer recorder.deinit();
    recorder.setWidth(size.width);
    if (job.record) |line| for (try recorder.startCommand(line, cwd)) |ev| sink.send(ev);

    const pid = try spawnChild(gpa, pty, job.argv, cwd);
    _ = close(pty.slave);
    // After the spawn, so the shell's own terminal setup does not turn echo back on.
    if (!interactive) noEcho(pty.master, posix.tcgetattr(pty.master) catch null);

    const raw: ?terminal.RawMode = if (interactive) terminal.RawMode.enter() catch null else null;
    defer if (raw) |r| r.leave();
    if (stdin_fd) |fd| {
        const thread = std.Thread.spawn(.{}, pumpInput, .{ pty.master, fd, eof_byte }) catch null;
        if (thread) |t| t.detach();
    }

    var buf: [16384]u8 = undefined;
    var status: u32 = 0;
    var child_done = false;
    while (true) {
        if (interactive) {
            if (terminal.currentSize()) |now| {
                if (now.width != size.width or now.height != size.height) {
                    size = now;
                    recorder.setWidth(now.width);
                    var ws: posix.winsize = .{ .row = now.height, .col = now.width, .xpixel = 0, .ypixel = 0 };
                    _ = ioctl(pty.master, TIOCSWINSZ, &ws);
                }
            }
        }
        var fds = [_]posix.pollfd{.{ .fd = pty.master, .events = posix.POLL.IN, .revents = 0 }};
        const ready = posix.poll(&fds, 50) catch 0;
        if (ready > 0) {
            const n = std.c.read(pty.master, &buf, buf.len);
            if (n <= 0) break;
            const bytes = buf[0..@intCast(n)];
            // The terminal gets the bytes as they are; the recorder only watches.
            writeAll(stdout_fd, bytes) catch {};
            for (try recorder.feed(bytes)) |ev| sink.send(ev);
            continue;
        }
        if (!child_done) {
            if (std.c.waitpid(pid, @ptrCast(&status), posix.W.NOHANG) == pid) child_done = true;
        } else if (ready == 0) {
            break; // the output stopped arriving after the child exited
        }
    }
    if (!child_done) _ = std.c.waitpid(pid, @ptrCast(&status), 0);
    const code: u8 = if (posix.W.IFEXITED(status)) posix.W.EXITSTATUS(status) else 1;
    if (job.record != null) for (try recorder.endCommand(code)) |ev| sink.send(ev);
    return code;
}

const Pty = struct { master: posix.fd_t, slave: posix.fd_t };

fn openPty(size: ViewportSize) !Pty {
    const flags: u32 = @bitCast(posix.O{ .ACCMODE = .RDWR, .NOCTTY = true });
    const master = posix_openpt(@bitCast(flags));
    if (master < 0) return error.OpenPtyFailed;
    errdefer _ = close(master);
    if (grantpt(master) != 0 or unlockpt(master) != 0) return error.OpenPtyFailed;
    const name = ptsname(master) orelse return error.OpenPtyFailed;
    const slave = open(name, @bitCast(flags));
    if (slave < 0) return error.OpenPtyFailed;
    errdefer _ = close(slave);
    var ws: posix.winsize = .{ .row = size.height, .col = size.width, .xpixel = 0, .ypixel = 0 };
    _ = ioctl(master, TIOCSWINSZ, &ws);
    return .{ .master = master, .slave = slave };
}

fn spawnChild(gpa: Allocator, pty: Pty, argv: []const [:0]const u8, cwd: []const u8) !posix.pid_t {
    // Everything the child needs is allocated before the fork: only async-signal-safe calls
    // run between fork and exec.
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ptrs = try arena.alloc(?[*:0]const u8, argv.len + 1);
    for (argv, 0..) |arg, i| ptrs[i] = arg.ptr;
    ptrs[argv.len] = null;
    const cwd_z = try arena.dupeSentinel(u8, cwd, 0);

    const pid = fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        _ = std.c.setsid();
        _ = ioctl(pty.slave, TIOCSCTTY, @as(c_int, 0));
        _ = std.c.dup2(pty.slave, 0);
        _ = std.c.dup2(pty.slave, 1);
        _ = std.c.dup2(pty.slave, 2);
        _ = close(pty.slave);
        _ = close(pty.master);
        if (std.c.chdir(cwd_z.ptr) == 0) _ = execvp(argv[0].ptr, @ptrCast(ptrs.ptr));
        const msg = "pb-zig: cannot start the command\n";
        _ = std.c.write(2, msg, msg.len);
        std.c._exit(127);
    }
    return @intCast(pid);
}

fn pumpInput(master: posix.fd_t, stdin_fd: posix.fd_t, eof_byte: u8) void {
    var buf: [4096]u8 = undefined;
    var at_line_start = true;
    while (true) {
        const n = std.c.read(stdin_fd, &buf, buf.len);
        if (n <= 0) break;
        const bytes = buf[0..@intCast(n)];
        at_line_start = bytes[bytes.len - 1] == '\n';
        writeAll(master, bytes) catch break;
    }
    // End of input is what Ctrl-D types: one at a line start, two after a partial line.
    var eof: [2]u8 = .{ eof_byte, eof_byte };
    const n: usize = if (at_line_start) 1 else 2;
    writeAll(master, eof[0..n]) catch {};
}

fn noEcho(fd: posix.fd_t, term: ?posix.termios) void {
    // Input from a pipe or a file is not typed: like any command reading it, the PTY should
    // not echo it back into the output.
    var t = term orelse return;
    t.lflag.ECHO = false;
    posix.tcsetattr(fd, .NOW, t) catch {};
}

fn writeAll(fd: posix.fd_t, bytes: []const u8) error{WriteFailed}!void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = std.c.write(fd, rest.ptr, rest.len);
        if (n < 0) return error.WriteFailed;
        rest = rest[@intCast(n)..];
    }
}

/// A command line as a shell would read it back.
fn shellJoin(gpa: Allocator, argv: []const [:0]const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (argv, 0..) |arg, i| {
        if (i > 0) try out.append(gpa, ' ');
        const safe = arg.len > 0 and for (arg) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "-_./=:,+@%", ch) == null) break false;
        } else true;
        if (safe) {
            try out.appendSlice(gpa, arg);
        } else {
            try out.append(gpa, '\'');
            for (arg) |ch| {
                if (ch == '\'') try out.appendSlice(gpa, "'\\''") else try out.append(gpa, ch);
            }
            try out.append(gpa, '\'');
        }
    }
    return out.toOwnedSlice(gpa);
}

test "command lines quote what needs it" {
    const gpa = std.testing.allocator;
    const joined = try shellJoin(gpa, &.{ "echo", "a b", "it's", "" });
    defer gpa.free(joined);
    try std.testing.expectEqualStrings("echo 'a b' 'it'\\''s' ''", joined);
}

test "a command runs under the pty and is recorded" {
    const Seen = struct {
        start: bool = false,
        output: bool = false,
        end: bool = false,
        fn send(s: *@This(), ev: CaptureEvent) void {
            switch (ev) {
                .start => |v| s.start = std.mem.eql(u8, v.command, "/bin/echo hi"),
                .output => |v| s.output = s.output or std.mem.indexOf(u8, v.text, "hi") != null,
                .end => |v| s.end = v.exit_code == 0,
            }
        }
    };
    var seen: Seen = .{};
    const line = try shellJoin(std.testing.allocator, &.{ "/bin/echo", "hi" });
    defer std.testing.allocator.free(line);
    const out = try Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer out.close(std.testing.io);
    const code = try runWithInput(std.testing.allocator, std.testing.io, .{ .argv = &.{ "/bin/echo", "hi" }, .record = line }, &seen, null, out.handle);
    try std.testing.expectEqual(0, code);
    try std.testing.expect(seen.start and seen.output and seen.end);
}

test {
    @import("std").testing.refAllDecls(@This());
}
