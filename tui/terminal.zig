//! Putting the controlling terminal in raw mode with the alternate screen, bracketed paste
//! and the Kitty keyboard protocol, and putting it back. Port of
//! `crates/editor_tui/src/terminal.rs`.

const std = @import("std");
const posix = std.posix;
const ViewportSize = @import("../protocol/root.zig").view.ViewportSize;

/// Asks whether the terminal draws images with the kitty graphics protocol: a 1x1 image it
/// only checks (`a=q`), then the primary device attributes (`CSI c`), which every terminal
/// answers. One that draws images answers the first before the second.
pub const graphics_query = "\x1b_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\\x1b[c";
const enter_sequences = "\x1b[?1049h\x1b[?2004h\x1b[>1u";

/// Whether the editor runs inside tmux or GNU screen. Both take an APC sequence (the
/// graphics query) for a title and draw no images, so the query is not sent there.
pub fn multiplexed(env: *const std.process.Environ.Map) bool {
    if (env.get("TMUX") != null or env.get("STY") != null) return true;
    const term = env.get("TERM") orelse "";
    return std.mem.startsWith(u8, term, "screen") or std.mem.startsWith(u8, term, "tmux");
}
const leave_sequences = "\x1b[?1006l\x1b[?1002l\x1b[<u\x1b[?2004l\x1b[?2031l\x1b[?25h\x1b[0m\x1b[?1049l";

const stdin_fd: posix.fd_t = 0;
const stdout_fd: posix.fd_t = 1;

/// `termios` made raw as `cfmakeraw` does: no line editing, echo, signals or output
/// processing, 8-bit characters, reads return after one byte.
pub fn makeRaw(t: posix.termios) posix.termios {
    var raw = t;
    raw.iflag.IGNBRK = false;
    raw.iflag.BRKINT = false;
    raw.iflag.PARMRK = false;
    raw.iflag.ISTRIP = false;
    raw.iflag.INLCR = false;
    raw.iflag.IGNCR = false;
    raw.iflag.ICRNL = false;
    raw.iflag.IXON = false;
    raw.oflag.OPOST = false;
    raw.lflag.ECHO = false;
    raw.lflag.ECHONL = false;
    raw.lflag.ICANON = false;
    raw.lflag.ISIG = false;
    raw.lflag.IEXTEN = false;
    raw.cflag.CSIZE = .CS8;
    raw.cflag.PARENB = false;
    raw.cc[@backingInt(posix.V.MIN)] = 1;
    raw.cc[@backingInt(posix.V.TIME)] = 0;
    return raw;
}

/// Raw mode plus the editor's screen and keyboard modes; `leave` restores everything.
pub const RawTerminal = struct {
    original: posix.termios,

    /// Fails when stdin is not a terminal. With `query_graphics`, asks whether the terminal
    /// draws images (`graphics_query`).
    pub fn enter(query_graphics: bool) !RawTerminal {
        const original = try posix.tcgetattr(stdin_fd);
        try posix.tcsetattr(stdin_fd, .FLUSH, makeRaw(original));
        errdefer posix.tcsetattr(stdin_fd, .DRAIN, original) catch {};
        try writeAll(enter_sequences);
        if (query_graphics) try writeAll(graphics_query);
        return .{ .original = original };
    }

    /// Restores the terminal; best effort, as on the way out nothing can be done about it.
    pub fn leave(t: RawTerminal) void {
        writeAll(leave_sequences) catch {};
        posix.tcsetattr(stdin_fd, .DRAIN, t.original) catch {};
    }
};

/// Raw mode alone, without the alternate screen or the editor's keyboard modes, for a
/// program run under a pseudo-terminal (`pb run`).
pub const RawMode = struct {
    original: posix.termios,

    pub fn enter() !RawMode {
        const original = try posix.tcgetattr(stdin_fd);
        try posix.tcsetattr(stdin_fd, .FLUSH, makeRaw(original));
        return .{ .original = original };
    }

    pub fn leave(m: RawMode) void {
        posix.tcsetattr(stdin_fd, .DRAIN, m.original) catch {};
    }
};

fn writeAll(bytes: []const u8) error{WriteFailed}!void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = std.c.write(stdout_fd, rest.ptr, rest.len);
        if (n < 0) {
            if (std.c._errno().* == @backingInt(posix.E.INTR)) continue;
            return error.WriteFailed;
        }
        rest = rest[@intCast(n)..];
    }
}

/// The terminal's size in cells (at least 1×1), or `null` when stdout is not a terminal.
pub fn currentSize() ?ViewportSize {
    var ws: posix.winsize = undefined;
    const req: c_int = @bitCast(@as(u32, posix.T.IOCGWINSZ));
    if (std.c.ioctl(stdout_fd, req, &ws) != 0) return null;
    return .{ .width = @max(ws.col, 1), .height = @max(ws.row, 1) };
}

/// The size of a cell in pixels (width, height), or `null` when the terminal does not say.
pub fn cellPixels() ?[2]u16 {
    var ws: posix.winsize = undefined;
    const req: c_int = @bitCast(@as(u32, posix.T.IOCGWINSZ));
    if (std.c.ioctl(stdout_fd, req, &ws) != 0) return null;
    if (ws.xpixel == 0 or ws.ypixel == 0 or ws.col == 0 or ws.row == 0) return null;
    return .{ ws.xpixel / ws.col, ws.ypixel / ws.row };
}

test "raw mode clears line discipline and keeps the rest" {
    var t = std.mem.zeroes(posix.termios);
    t.lflag.ICANON = true;
    t.lflag.ECHO = true;
    t.iflag.ICRNL = true;
    t.cflag.CREAD = true;
    const raw = makeRaw(t);
    try std.testing.expect(!raw.lflag.ICANON and !raw.lflag.ECHO and !raw.iflag.ICRNL);
    try std.testing.expect(raw.cflag.CREAD);
    try std.testing.expectEqual(.CS8, raw.cflag.CSIZE);
    try std.testing.expectEqual(1, raw.cc[@backingInt(posix.V.MIN)]);
}

test "tmux and screen are told apart by their variables and TERM" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("TERM", "xterm-kitty");
    try std.testing.expect(!multiplexed(&env));
    try env.put("TERM", "tmux-256color");
    try std.testing.expect(multiplexed(&env));
    try env.put("TERM", "screen.xterm-256color");
    try std.testing.expect(multiplexed(&env));
    try env.put("TERM", "xterm-256color");
    try env.put("TMUX", "/tmp/tmux-501/default,1,0");
    try std.testing.expect(multiplexed(&env));
}
