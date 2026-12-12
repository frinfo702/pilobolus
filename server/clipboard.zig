//! The system clipboard behind the `+` and `*` registers.
//!
//! Copying reaches the clipboard two ways: the client that typed the yank is sent
//! `set_clipboard` and writes OSC 52 to its terminal (which works over SSH), and, when the
//! server's machine has a clipboard command, the server runs it too. Pasting asks that
//! command; without one, the registers keep what was last copied in the editor.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const oom = @import("../sum_tree/sum_tree.zig").oom;

/// How `editor.clipboard` reaches the system clipboard.
pub const Mode = enum {
    /// OSC 52 through the client, and the clipboard command when there is one.
    auto,
    /// OSC 52 only.
    osc52,
    /// Neither: `+` and `*` are ordinary registers.
    none,
};

/// The commands that copy (text on standard input) and paste (text on standard output).
pub const Provider = struct {
    name: []const u8,
    copy: []const []const u8,
    paste: []const []const u8,
};

const pb: Provider = .{ .name = "pbcopy", .copy = &.{"pbcopy"}, .paste = &.{"pbpaste"} };
const wayland: Provider = .{ .name = "wl-copy", .copy = &.{"wl-copy"}, .paste = &.{ "wl-paste", "--no-newline" } };
const xclip: Provider = .{ .name = "xclip", .copy = &.{ "xclip", "-selection", "clipboard", "-in" }, .paste = &.{ "xclip", "-selection", "clipboard", "-out" } };
const xsel: Provider = .{ .name = "xsel", .copy = &.{ "xsel", "--clipboard", "--input" }, .paste = &.{ "xsel", "--clipboard", "--output" } };

/// The clipboard command of the machine the server runs on, if any: `pbcopy` on macOS,
/// else `wl-copy` under Wayland, else `xclip` or `xsel` under X, when found on `PATH`.
pub fn detect(io: Io, env: *const std.process.Environ.Map) ?Provider {
    const path = env.get("PATH") orelse "";
    const candidates: []const Provider = if (@import("builtin").os.tag == .macos)
        &.{pb}
    else if (env.get("WAYLAND_DISPLAY") != null)
        &.{ wayland, xclip, xsel }
    else if (env.get("DISPLAY") != null)
        &.{ xclip, xsel }
    else
        &.{};
    for (candidates) |c| if (onPath(io, path, c.copy[0]) and onPath(io, path, c.paste[0])) return c;
    return null;
}

fn onPath(io: Io, path: []const u8, exe: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, path, ':');
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    while (it.next()) |dir| {
        const full = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, exe }) catch continue;
        const st = Io.Dir.cwd().statFile(io, full, .{}) catch continue;
        if (st.kind == .file) return true;
    }
    return false;
}

/// How long a clipboard command may take before it is given up on.
const timeout_ms = 500;

/// The clipboard's text (the caller's, from `gpa`), or null when the command fails, takes
/// too long or prints something that is not UTF-8.
pub fn read(gpa: Allocator, io: Io, p: Provider) ?[]u8 {
    const res = std.process.run(gpa, io, .{
        .argv = p.paste,
        .stdout_limit = .limited(64 << 20),
        .stderr_limit = .limited(64 << 10),
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake } },
    }) catch return null;
    gpa.free(res.stderr);
    const ok = res.term == .exited and res.term.exited == 0 and std.unicode.utf8ValidateSlice(res.stdout);
    if (!ok) {
        gpa.free(res.stdout);
        return null;
    }
    return res.stdout;
}

/// The latest `write`, and one command at a time: a write that a later one overtook is
/// dropped, so the clipboard always ends with the last copy.
var latest_write: std.atomic.Value(u64) = .init(0);
var write_lock: Io.Mutex = .init;

/// Puts `text` on the clipboard in the background, so that a slow command never holds up
/// the server.
pub fn write(gpa: Allocator, io: Io, p: Provider, text: []const u8) void {
    const owned = gpa.dupe(u8, text) catch oom();
    const seq = latest_write.fetchAdd(1, .monotonic) + 1;
    const thread = std.Thread.spawn(.{}, writeNow, .{ gpa, io, p, owned, seq }) catch {
        gpa.free(owned);
        return;
    };
    thread.detach();
}

fn writeNow(gpa: Allocator, io: Io, p: Provider, text: []u8, seq: u64) void {
    defer gpa.free(text);
    write_lock.lockUncancelable(io);
    defer write_lock.unlock(io);
    if (latest_write.load(.monotonic) != seq) return;
    var child = std.process.spawn(io, .{ .argv = p.copy, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore }) catch return;
    var buf: [4096]u8 = undefined;
    var w = child.stdin.?.writerStreaming(io, &buf);
    w.interface.writeAll(text) catch {};
    w.interface.flush() catch {};
    child.stdin.?.close(io);
    child.stdin = null;
    _ = child.wait(io) catch {};
}
