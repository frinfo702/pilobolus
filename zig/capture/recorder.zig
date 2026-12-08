//! Turns a shell's terminal output into command records, from the OSC 133 marks shells (or
//! the terminals running them) put around prompts and commands:
//!
//! ```text
//! OSC 133;A ST  prompt starts        OSC 133;C ST  command output starts
//! OSC 133;B ST  command input starts OSC 133;D;<exit> ST  command finished
//! ```
//!
//! The bytes themselves pass through untouched elsewhere; `Recorder` only watches them.
//! Output is cleaned the way a terminal would leave it: escape sequences are dropped, and
//! carriage returns, backspaces and erase-line sequences overwrite, so a progress bar leaves
//! only its final state. Full-screen programs (the alternate screen) are not recorded.
//!
//! Port of `crates/editor_capture/src/lib.rs`, quirks included: a C1 byte (0x9B CSI, 0x9C
//! ST) acts as a control even inside a UTF-8 sequence, and a byte that breaks a UTF-8
//! sequence is lost with it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const CaptureEvent = @import("../protocol/root.zig").events.CaptureEvent;

const replacement: u21 = 0xFFFD;

/// A line being written, with a cursor, as a terminal shows it.
///
/// With a width set, a line longer than the terminal wraps as it does on screen: it stays one
/// line here, but `\r` and cursor moves act on the screen row the cursor is on (so zsh's
/// `PROMPT_SP` fill-and-return, for one, leaves nothing behind).
pub const LineCleaner = struct {
    done: std.ArrayList(u8) = .empty,
    line: std.ArrayList(u21) = .empty,
    /// Index in `line` of the cursor, and of the screen row it is on.
    col: usize = 0,
    row_start: usize = 0,
    width: ?usize = null,
    utf8: std.ArrayList(u8) = .empty,

    pub fn deinit(c: *LineCleaner, gpa: Allocator) void {
        c.done.deinit(gpa);
        c.line.deinit(gpa);
        c.utf8.deinit(gpa);
        c.* = undefined;
    }

    /// Terminal columns (`null` or 0: never wrap).
    pub fn setWidth(c: *LineCleaner, width: ?usize) void {
        c.width = if (width) |w| (if (w > 0) w else null) else null;
    }

    /// Writes a printable character at the cursor (overwriting) and moves right.
    fn put(c: *LineCleaner, gpa: Allocator, ch: u21) Allocator.Error!void {
        if (c.width) |w| if (c.col - c.row_start >= w) {
            c.row_start += w;
            c.col = c.row_start;
        };
        if (c.col < c.line.items.len) {
            c.line.items[c.col] = ch;
        } else {
            try c.line.appendNTimes(gpa, ' ', c.col - c.line.items.len);
            try c.line.append(gpa, ch);
        }
        c.col += 1;
    }

    /// Feeds bytes of text (no escape sequences: `Recorder` takes those out).
    pub fn feed(c: *LineCleaner, gpa: Allocator, bytes: []const u8) Allocator.Error!void {
        for (bytes) |b| {
            if (c.utf8.items.len > 0 or b >= 0x80) {
                try c.utf8.append(gpa, b);
                switch (utf8Status(c.utf8.items)) {
                    .complete => {
                        const ch = std.unicode.utf8Decode(c.utf8.items) catch replacement;
                        c.utf8.clearRetainingCapacity();
                        try c.put(gpa, ch);
                    },
                    .invalid => {
                        c.utf8.clearRetainingCapacity();
                        try c.put(gpa, replacement);
                    },
                    .incomplete => {},
                }
                continue;
            }
            switch (b) {
                '\n' => try c.newline(gpa),
                '\r' => c.col = c.row_start,
                0x08 => c.col = @max(c.col -| 1, c.row_start),
                '\t' => {
                    const next = c.row_start + ((c.col - c.row_start) / 8 + 1) * 8;
                    while (c.col < next) try c.put(gpa, ' ');
                },
                0x20...0x7e => try c.put(gpa, b),
                else => {},
            }
        }
    }

    fn newline(c: *LineCleaner, gpa: Allocator) Allocator.Error!void {
        var end = c.line.items.len;
        while (end > 0 and c.line.items[end - 1] == ' ') end -= 1;
        try appendChars(gpa, &c.done, c.line.items[0..end]);
        try c.done.append(gpa, '\n');
        c.line.clearRetainingCapacity();
        c.col = 0;
        c.row_start = 0;
    }

    /// CSI `n` K: 0 erases to the end of the line, 1 to the cursor, 2 all of it.
    pub fn eraseInLine(c: *LineCleaner, n: u16) void {
        switch (n) {
            0 => if (c.col < c.line.items.len) c.line.shrinkRetainingCapacity(c.col),
            1 => {
                const end = @min(c.col + 1, c.line.items.len);
                if (c.row_start < end) @memset(c.line.items[c.row_start..end], ' ');
            },
            else => if (c.row_start < c.line.items.len) c.line.shrinkRetainingCapacity(c.row_start),
        }
    }

    /// CSI C / D / G.
    pub fn cursorRight(c: *LineCleaner, n: usize) void {
        c.col += @max(n, 1);
    }

    pub fn cursorLeft(c: *LineCleaner, n: usize) void {
        c.col = @max(c.col -| @max(n, 1), c.row_start);
    }

    pub fn cursorTo(c: *LineCleaner, col1: usize) void {
        c.col = c.row_start + (col1 -| 1);
    }

    /// Ends the current line, if it has anything.
    pub fn endLine(c: *LineCleaner, gpa: Allocator) Allocator.Error!void {
        if (c.line.items.len > 0) try c.newline(gpa);
    }

    /// Lines finished so far (each ending in `\n`), leaving the current one. The caller
    /// owns the result.
    pub fn takeLines(c: *LineCleaner, gpa: Allocator) Allocator.Error![]u8 {
        return c.done.toOwnedSlice(gpa);
    }

    /// Everything, the current line included unless it is blank. The caller owns it.
    pub fn finish(c: *LineCleaner, gpa: Allocator) Allocator.Error![]u8 {
        if (std.mem.allEqual(u21, c.line.items, ' ')) {
            c.line.clearRetainingCapacity();
        } else {
            try c.newline(gpa);
        }
        c.col = 0;
        c.row_start = 0;
        return c.takeLines(gpa);
    }

    /// The final state of everything written, without consuming it (command lines).
    pub fn text(c: *const LineCleaner, gpa: Allocator) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        try out.appendSlice(gpa, c.done.items);
        try appendChars(gpa, &out, c.line.items);
        return out.toOwnedSlice(gpa);
    }
};

fn appendChars(gpa: Allocator, out: *std.ArrayList(u8), chars: []const u21) Allocator.Error!void {
    for (chars) |ch| {
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(ch, &buf) catch unreachable;
        try out.appendSlice(gpa, buf[0..n]);
    }
}

/// What the bytes so far of one UTF-8 character are, as Rust's `str::from_utf8` tells it:
/// a whole character, the start of one, or not one.
fn utf8Status(bytes: []const u8) enum { complete, incomplete, invalid } {
    const len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return .invalid;
    for (bytes[1..], 1..) |b, i| {
        // The second byte's range depends on the first (no overlongs or surrogates).
        const lo: u8, const hi: u8 = if (i == 1) switch (bytes[0]) {
            0xE0 => .{ 0xA0, 0xBF },
            0xED => .{ 0x80, 0x9F },
            0xF0 => .{ 0x90, 0xBF },
            0xF4 => .{ 0x80, 0x8F },
            else => .{ 0x80, 0xBF },
        } else .{ 0x80, 0xBF };
        if (b < lo or b > hi) return .invalid;
    }
    if (len == 1) return .invalid; // An ASCII byte is never buffered first.
    if (bytes[0] < 0xC2 or bytes[0] > 0xF4) return .invalid;
    return if (bytes.len >= len) .complete else .incomplete;
}

const Phase = enum { idle, prompt, input, output };

/// Longest OSC or other string accepted before the rest of it is dropped.
const max_string = 64 << 10;

/// Watches a shell's output and reports commands as `CaptureEvent`s.
pub const Recorder = struct {
    gpa: Allocator,
    lex: union(enum) {
        ground,
        esc,
        csi,
        /// OSC, or another string (DCS, APC, PM, SOS) when `keep` is false.
        str: struct { keep: bool, esc: bool },
        /// The byte after `ESC (`, `ESC )`, … (charset designation).
        esc_arg,
    } = .ground,
    /// The parameters of a CSI, or the body of a string.
    lex_buf: std.ArrayList(u8) = .empty,
    phase: Phase = .idle,
    alt_screen: bool = false,
    input: LineCleaner = .{},
    output: LineCleaner = .{},
    cmdline: ?[]u8 = null,
    reported_cwd: ?[]u8 = null,
    id_base: u64,
    next: u64 = 0,
    current: ?u64 = null,
    skipped_alt: bool = false,
    /// Whether the open record has had any output.
    got_output: bool = false,
    width: ?usize = null,
    /// Pending text bytes of the current run (fed to a cleaner in one call).
    text: std.ArrayList(u8) = .empty,
    /// The events of the last call, and the strings they hold.
    events: std.ArrayList(CaptureEvent) = .empty,
    events_arena: std.heap.ArenaAllocator,

    /// Ids are `id_base + n`: give each producer its own base (`pb shell` uses its pid).
    pub fn init(gpa: Allocator, id_base: u64) Recorder {
        return .{ .gpa = gpa, .id_base = id_base, .events_arena = .init(gpa) };
    }

    pub fn deinit(r: *Recorder) void {
        r.lex_buf.deinit(r.gpa);
        r.input.deinit(r.gpa);
        r.output.deinit(r.gpa);
        if (r.cmdline) |s| r.gpa.free(s);
        if (r.reported_cwd) |s| r.gpa.free(s);
        r.text.deinit(r.gpa);
        r.events.deinit(r.gpa);
        r.events_arena.deinit();
        r.* = undefined;
    }

    /// The terminal's width, so wrapped lines resolve as they do on screen.
    pub fn setWidth(r: *Recorder, columns: u16) void {
        r.width = columns;
        r.input.setWidth(r.width);
        r.output.setWidth(r.width);
    }

    /// The working directory last reported (OSC 7).
    pub fn cwd(r: *const Recorder) ?[]const u8 {
        return r.reported_cwd;
    }

    /// Whether a full-screen program is running.
    pub fn inAltScreen(r: *const Recorder) bool {
        return r.alt_screen;
    }

    fn beginCall(r: *Recorder) void {
        r.events.clearRetainingCapacity();
        _ = r.events_arena.reset(.retain_capacity);
    }

    fn emit(r: *Recorder, ev: CaptureEvent) Allocator.Error!void {
        try r.events.append(r.gpa, ev);
    }

    fn arenaDupe(r: *Recorder, s: []const u8) Allocator.Error![]const u8 {
        return r.events_arena.allocator().dupe(u8, s);
    }

    /// Opens a record for a command not marked by the shell (`pb run`). The events are valid
    /// until the next call.
    pub fn startCommand(r: *Recorder, command: []const u8, dir: ?[]const u8) Allocator.Error![]const CaptureEvent {
        r.beginCall();
        try r.start(command, dir);
        return r.events.items;
    }

    /// Closes the open record, if any. The events are valid until the next call.
    pub fn endCommand(r: *Recorder, exit_code: ?i32) Allocator.Error![]const CaptureEvent {
        r.beginCall();
        try r.end(exit_code);
        return r.events.items;
    }

    /// Feeds terminal output; returns the events it completes, valid until the next call.
    /// After `error.OutOfMemory` the recorder may have lost part of its state: drop it.
    pub fn feed(r: *Recorder, bytes: []const u8) Allocator.Error![]const CaptureEvent {
        r.beginCall();
        for (bytes) |b| try r.byte(b);
        try r.flushText();
        if (r.current) |id| {
            const lines = try r.output.takeLines(r.gpa);
            defer r.gpa.free(lines);
            if (lines.len > 0) try r.emit(.{ .output = .{ .id = id, .text = try r.arenaDupe(lines) } });
        }
        return r.events.items;
    }

    fn freshCleaner(r: *Recorder, c: *LineCleaner) void {
        c.deinit(r.gpa);
        c.* = .{};
        c.setWidth(r.width);
    }

    fn start(r: *Recorder, command: []const u8, dir: ?[]const u8) Allocator.Error!void {
        try r.end(null);
        if (dir) |c| try r.setCwd(c);
        const id = r.id_base +% r.next;
        r.next += 1;
        r.current = id;
        r.phase = .output;
        r.freshCleaner(&r.output);
        r.skipped_alt = false;
        r.got_output = false;
        try r.emit(.{ .start = .{
            .id = id,
            .command = try r.arenaDupe(command),
            .cwd = if (r.reported_cwd) |c| try r.arenaDupe(c) else null,
        } });
    }

    fn setCwd(r: *Recorder, path: []const u8) Allocator.Error!void {
        const copy = try r.gpa.dupe(u8, path);
        if (r.reported_cwd) |old| r.gpa.free(old);
        r.reported_cwd = copy;
    }

    fn end(r: *Recorder, exit_code: ?i32) Allocator.Error!void {
        try r.flushText();
        const id = r.current orelse return;
        r.current = null;
        const rest = try r.output.finish(r.gpa);
        defer r.gpa.free(rest);
        if (rest.len > 0) try r.emit(.{ .output = .{ .id = id, .text = try r.arenaDupe(rest) } });
        try r.emit(.{ .end = .{ .id = id, .exit_code = exit_code } });
        r.phase = .idle;
    }

    fn flushText(r: *Recorder) Allocator.Error!void {
        if (r.text.items.len == 0) return;
        defer r.text.clearRetainingCapacity();
        if (r.alt_screen) return;
        switch (r.phase) {
            .input => try r.input.feed(r.gpa, r.text.items),
            .output => if (r.current != null) {
                r.got_output = true;
                try r.output.feed(r.gpa, r.text.items);
            },
            else => {},
        }
    }

    fn byte(r: *Recorder, b: u8) Allocator.Error!void {
        switch (r.lex) {
            .ground => switch (b) {
                0x1b => {
                    try r.flushText();
                    r.lex = .esc;
                },
                0x9b => {
                    try r.flushText();
                    r.lex_buf.clearRetainingCapacity();
                    r.lex = .csi;
                },
                0x07 => {},
                else => try r.text.append(r.gpa, b),
            },
            .esc => {
                r.lex = .ground;
                r.lex_buf.clearRetainingCapacity();
                switch (b) {
                    '[' => r.lex = .csi,
                    ']' => r.lex = .{ .str = .{ .keep = true, .esc = false } },
                    'P', 'X', '^', '_' => r.lex = .{ .str = .{ .keep = false, .esc = false } },
                    '(', ')', '*', '+', '#', '%' => r.lex = .esc_arg,
                    else => {},
                }
            },
            .esc_arg => r.lex = .ground,
            .csi => {
                if (b >= 0x40 and b <= 0x7e) {
                    r.lex = .ground;
                    try r.csi(r.lex_buf.items, b);
                } else if (r.lex_buf.items.len < 64) {
                    try r.lex_buf.append(r.gpa, b);
                }
            },
            .str => |s| {
                if (b == 0x07 or (s.esc and b == '\\') or b == 0x9c) {
                    r.lex = .ground;
                    if (s.keep) try r.osc(r.lex_buf.items);
                } else if (b == 0x1b) {
                    r.lex = .{ .str = .{ .keep = s.keep, .esc = true } };
                } else if (s.esc) {
                    // ESC not followed by `\`: the string is cut short; start over.
                    r.lex = .esc;
                    try r.byte(b);
                } else if (s.keep and r.lex_buf.items.len < max_string) {
                    try r.lex_buf.append(r.gpa, b);
                }
            },
        }
    }

    fn csi(r: *Recorder, params: []const u8, fin: u8) Allocator.Error!void {
        const private = params.len > 0 and params[0] == '?';
        var parts = std.mem.splitScalar(u8, params[@intFromBool(private)..], ';');
        const n = parseDecimal(u16, parts.first()) orelse 0;
        if (private and (fin == 'h' or fin == 'l')) {
            var modes = std.mem.splitScalar(u8, params[@intFromBool(private)..], ';');
            while (modes.next()) |m| switch (parseDecimal(u16, m) orelse 0) {
                47, 1047, 1049 => break,
                else => {},
            } else return;
            r.alt_screen = fin == 'h';
            if (r.alt_screen and r.current != null and !r.skipped_alt) {
                r.skipped_alt = true;
                try r.output.endLine(r.gpa);
                try r.output.feed(r.gpa, "[full-screen program: output not recorded]\n");
            }
            return;
        }
        if (r.alt_screen) return;
        const cleaner = switch (r.phase) {
            .input => &r.input,
            .output => if (r.current != null) &r.output else return,
            else => return,
        };
        switch (fin) {
            'K' => cleaner.eraseInLine(n),
            'C' => cleaner.cursorRight(n),
            'D' => cleaner.cursorLeft(n),
            'G' => cleaner.cursorTo(@max(n, 1)),
            else => {},
        }
    }

    fn osc(r: *Recorder, buf: []const u8) Allocator.Error!void {
        const s = try lossy(r.gpa, buf);
        defer r.gpa.free(s);
        const semi = std.mem.indexOfScalar(u8, s, ';');
        const code = if (semi) |i| s[0..i] else s;
        const rest = if (semi) |i| s[i + 1 ..] else "";
        if (std.mem.eql(u8, code, "7")) {
            if (try fileUrlPath(r.gpa, rest)) |path| {
                defer r.gpa.free(path);
                try r.setCwd(path);
            }
        } else if (std.mem.eql(u8, code, "133")) {
            try r.mark(rest);
        } else if (std.mem.eql(u8, code, "633")) {
            // VS Code's explicit command line.
            if (std.mem.startsWith(u8, rest, "E;")) {
                const cmd = std.mem.sliceTo(rest[2..], ';');
                const unescaped = try unescape633(r.gpa, cmd);
                if (r.cmdline) |old| r.gpa.free(old);
                r.cmdline = unescaped;
            } else {
                try r.mark(rest);
            }
        }
    }

    fn mark(r: *Recorder, rest: []const u8) Allocator.Error!void {
        var fields = std.mem.splitScalar(u8, rest, ';');
        const kind = fields.first();
        if (std.mem.eql(u8, kind, "A")) {
            // A prompt without D: the command's end went unreported.
            if (r.current != null) try r.end(null);
            r.phase = .prompt;
        } else if (std.mem.eql(u8, kind, "B")) {
            r.phase = .input;
            r.freshCleaner(&r.input);
        } else if (std.mem.eql(u8, kind, "C")) {
            // Another integration in the same shell marking the same command.
            if (r.current != null and r.phase == .output and !r.got_output) return;
            const command = try r.commandLine(rest);
            defer r.gpa.free(command);
            if (r.cmdline) |old| r.gpa.free(old);
            r.cmdline = null;
            try r.start(command, null); // In the last reported directory.
        } else if (std.mem.eql(u8, kind, "D")) {
            const exit: ?i32 = if (fields.next()) |f| parseSigned(trimUnicode(f)) else null;
            if (r.current != null) try r.end(exit);
            r.phase = .idle;
        }
    }

    /// The command a `C` mark starts: its `cmdline=` (runs to the end of the mark, as a
    /// command line may hold `;`), else its `cmdline_url=`, else one from OSC 633;E, else
    /// what was typed, its lines trimmed and joined.
    fn commandLine(r: *Recorder, rest: []const u8) Allocator.Error![]u8 {
        if (std.mem.indexOf(u8, rest, ";cmdline=")) |i| return r.gpa.dupe(u8, rest[i + 9 ..]);
        if (std.mem.indexOf(u8, rest, ";cmdline_url=")) |i| return percentDecode(r.gpa, rest[i + 13 ..]);
        if (r.cmdline) |c| return r.gpa.dupe(u8, c);
        const typed = try r.input.text(r.gpa);
        defer r.gpa.free(typed);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(r.gpa);
        var lines = std.mem.splitScalar(u8, typed, '\n');
        while (lines.next()) |raw| {
            const line = trimUnicode(raw); // Also takes the `\r` of a `\r\n`, as `str::lines` would.
            if (line.len == 0) continue;
            if (out.items.len > 0) try out.append(r.gpa, ' ');
            try out.appendSlice(r.gpa, line);
        }
        return out.toOwnedSlice(r.gpa);
    }
};

/// `bytes` with each invalid sequence replaced by U+FFFD, as `String::from_utf8_lossy`.
fn lossy(gpa: Allocator, bytes: []const u8) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    out.writer.print("{f}", .{std.unicode.fmtUtf8(bytes)}) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// Rust's `str::parse` of an unsigned integer: an optional `+`, then digits.
fn parseDecimal(comptime T: type, s: []const u8) ?T {
    return @import("../tui/num.zig").decimal(T, s);
}

/// Rust's `str::parse::<i32>`: an optional sign, then digits.
fn parseSigned(s: []const u8) ?i32 {
    if (std.mem.startsWith(u8, s, "-")) {
        const mag = parseDecimal(u32, s[1..]) orelse return null;
        if (s.len > 1 and s[1] == '+') return null;
        return std.math.negateCast(mag) catch null;
    }
    const v = parseDecimal(u32, s) orelse return null;
    return std.math.cast(i32, v);
}

/// Rust's `u8::from_str_radix(h, 16)` on two bytes: two hex digits, or `+` and one.
fn hexByte(h: []const u8) ?u8 {
    if (h.len != 2) return null;
    if (h[0] == '+') return std.fmt.charToDigit(h[1], 16) catch null;
    const hi = std.fmt.charToDigit(h[0], 16) catch return null;
    const lo = std.fmt.charToDigit(h[1], 16) catch return null;
    return hi * 16 + lo;
}

/// Rust's `str::trim`: strips Unicode White_Space from both ends of valid UTF-8.
fn trimUnicode(s: []const u8) []const u8 {
    var start: usize = 0;
    var end = s.len;
    var it = std.unicode.Utf8View.initUnchecked(s).iterator();
    while (it.nextCodepointSlice()) |cs| {
        if (!isWhiteSpace(std.unicode.utf8Decode(cs) catch replacement)) break;
        start += cs.len;
    }
    while (end > start) {
        var i = end - 1;
        while (i > start and s[i] & 0xC0 == 0x80) i -= 1;
        if (!isWhiteSpace(std.unicode.utf8Decode(s[i..end]) catch replacement)) break;
        end = i;
    }
    return s[start..end];
}

fn isWhiteSpace(cp: u21) bool {
    return switch (cp) {
        0x09...0x0D, 0x20, 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000 => true,
        else => false,
    };
}

/// The path of an OSC 7 `file://host/path` URL.
fn fileUrlPath(gpa: Allocator, url: []const u8) Allocator.Error!?[]u8 {
    if (!std.mem.startsWith(u8, url, "file://")) return null;
    const rest = url["file://".len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    return try percentDecode(gpa, rest[slash..]);
}

fn percentDecode(gpa: Allocator, s: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '%' and i + 3 <= s.len) if (hexByte(s[i + 1 .. i + 3])) |v| {
            try out.append(gpa, v);
            i += 3;
            continue;
        };
        try out.append(gpa, s[i]);
        i += 1;
    }
    return lossy(gpa, out.items);
}

/// VS Code escapes `\` as `\\` and bytes as `\xHH` in OSC 633;E.
fn unescape633(gpa: Allocator, s: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '\\' and i + 1 < s.len and s[i + 1] == '\\') {
            try out.append(gpa, '\\');
            i += 2;
            continue;
        }
        if (s[i] == '\\' and i + 1 < s.len and s[i + 1] == 'x' and i + 4 <= s.len) if (hexByte(s[i + 2 .. i + 4])) |v| {
            try out.append(gpa, v);
            i += 4;
            continue;
        };
        try out.append(gpa, s[i]);
        i += 1;
    }
    return lossy(gpa, out.items);
}

const testing = std.testing;

test "percent decoding leaves short or bad escapes alone" {
    inline for (.{
        .{ "a%20b%2Fc", "a b/c" }, .{ "%41", "A" },     .{ "x%4", "x%4" },
        .{ "x%", "x%" },           .{ "%zz%", "%zz%" }, .{ "%+1", "\x01" },
    }) |case| {
        const got = try percentDecode(testing.allocator, case[0]);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(case[1], got);
    }
}

test "trim and parse like Rust" {
    try testing.expectEqualStrings("a b", trimUnicode("\u{3000} a b\u{A0}\t"));
    try testing.expectEqual(-7, parseSigned("-7"));
    try testing.expectEqual(3, parseSigned("+3"));
    try testing.expectEqual(null, parseSigned("-+3"));
    try testing.expectEqual(std.math.minInt(i32), parseSigned("-2147483648"));
    try testing.expectEqual(null, parseSigned("2147483648"));
}

fn feedSession(gpa: Allocator) !void {
    var r: Recorder = .init(gpa, 0);
    defer r.deinit();
    r.setWidth(10);
    _ = try r.feed("\x1b]7;file://h/a%20b\x07\x1b]133;A\x07$ \x1b]133;B\x07ec\x08cho hi\r\n x\x1b]133;C\x07");
    _ = try r.feed("out \xe2\x82\xac\x1b[2Dxy 0123456789\r\n\x1b[?1049hfull\x1b[?1049l\x1b]133;D;1\x07");
    _ = try r.feed("\x1b]633;E;ls\\x20-l\x07\x1b]633;C\x07\x1b]133;C;cmdline_url=a%20b\x07tail");
    _ = try r.startCommand("run", "/c");
    _ = try r.endCommand(0);
}

test "nothing leaks when an allocation fails" {
    try testing.checkAllAllocationFailures(testing.allocator, feedSession, .{});
}
