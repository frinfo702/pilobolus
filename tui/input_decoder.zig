//! Turns terminal input bytes into key and paste events: the Kitty keyboard protocol
//! (`CSI … u`), CSI and SS3 cursor and editing keys, bracketed paste, and UTF-8 text.
//! Port of `crates/editor_tui/src/input_decoder.rs`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const protocol = @import("../protocol/root.zig");
const input = protocol.input;
const InputEvent = input.InputEvent;
const KeyCode = input.KeyCode;
const KeyEvent = input.KeyEvent;
const Modifiers = input.Modifiers;
const num = @import("num.zig");

pub const DecodedInput = union(enum) {
    event: InputEvent,
    /// A Kitty key release (event type 3), recognized and dropped.
    ignored_release,
    /// A mouse report, at a screen cell (0-based); the client finds the text under it.
    mouse: Mouse,
};

/// An SGR mouse report the editor acts on: the left button pressed or dragged, or the wheel.
pub const Mouse = struct {
    kind: input.MouseKind,
    row: u16,
    col: u16,
};

const paste_end = "\x1b[201~";

pub const InputDecoder = struct {
    gpa: Allocator,
    /// Bytes not decoded yet: an incomplete escape or UTF-8 sequence.
    buf: std.ArrayList(u8) = .empty,
    in_paste: bool = false,
    paste_buf: std.ArrayList(u8) = .empty,
    out: std.ArrayList(DecodedInput) = .empty,
    /// The text of the pastes in `out`.
    pastes: std.heap.ArenaAllocator,

    pub fn init(gpa: Allocator) InputDecoder {
        return .{ .gpa = gpa, .pastes = .init(gpa) };
    }

    pub fn deinit(d: *InputDecoder) void {
        d.buf.deinit(d.gpa);
        d.paste_buf.deinit(d.gpa);
        d.out.deinit(d.gpa);
        d.pastes.deinit();
        d.* = undefined;
    }

    /// Decodes `bytes` after what is buffered. Returns the complete events, valid until the
    /// next call; a lone trailing `ESC` waits for what follows it.
    pub fn feed(d: *InputDecoder, bytes: []const u8) Allocator.Error![]const DecodedInput {
        try d.buf.appendSlice(d.gpa, bytes);
        return d.drain(false);
    }

    /// Like `feed`, but a lone trailing `ESC` is the Escape key: one read from the terminal
    /// holds a whole escape sequence.
    pub fn feedComplete(d: *InputDecoder, bytes: []const u8) Allocator.Error![]const DecodedInput {
        try d.buf.appendSlice(d.gpa, bytes);
        return d.drain(true);
    }

    /// Emits a buffered lone `ESC` as the Escape key.
    pub fn flushPendingEscape(d: *InputDecoder) Allocator.Error![]const DecodedInput {
        return d.drain(true);
    }

    fn emitKey(d: *InputDecoder, key: KeyEvent) Allocator.Error!void {
        try d.out.append(d.gpa, .{ .event = .{ .key = key } });
    }

    fn drain(d: *InputDecoder, flush_esc: bool) Allocator.Error![]const DecodedInput {
        d.out.clearRetainingCapacity();
        _ = d.pastes.reset(.retain_capacity);
        var pos: usize = 0;
        defer {
            const rest = d.buf.items[pos..];
            std.mem.copyForwards(u8, d.buf.items[0..rest.len], rest);
            d.buf.shrinkRetainingCapacity(rest.len);
        }

        while (true) {
            const buf = d.buf.items[pos..];
            if (d.in_paste) {
                if (std.mem.indexOf(u8, buf, paste_end)) |end| {
                    try d.paste_buf.appendSlice(d.gpa, buf[0..end]);
                    pos += end + paste_end.len;
                    d.in_paste = false;
                    try d.out.append(d.gpa, .{ .event = .{ .paste = try d.takePaste() } });
                    continue;
                }
                // Keep the last 5 bytes: they may be the start of a split end marker.
                const safe = buf.len -| (paste_end.len - 1);
                try d.paste_buf.appendSlice(d.gpa, buf[0..safe]);
                pos += safe;
                break;
            }
            if (buf.len == 0) break;

            const b0 = buf[0];
            if (b0 == 0x1b) {
                const parsed = parseEscape(buf, flush_esc) orelse break;
                pos += parsed.len;
                switch (parsed.result) {
                    .enter_paste => d.in_paste = true,
                    .emit => |item| try d.out.append(d.gpa, item),
                    .discard => {},
                }
                continue;
            }
            if (b0 < 0x80) {
                pos += 1;
                if (decodeSingleByte(b0)) |key| try d.emitKey(key);
                continue;
            }

            const len = utf8ExpectedLen(b0);
            if (buf.len < len) break;
            if (decodeChar(buf[0..len])) |cp| {
                pos += len;
                try d.emitKey(.char(cp));
                continue;
            }
            // Not the start of a valid character: drop the byte.
            pos += 1;
        }
        return d.out.items;
    }

    /// The finished paste, invalid UTF-8 replaced and line endings made `\n`.
    fn takePaste(d: *InputDecoder) Allocator.Error![]const u8 {
        defer d.paste_buf.clearRetainingCapacity();
        var lossy: std.Io.Writer.Allocating = .init(d.pastes.allocator());
        lossy.writer.print("{f}", .{std.unicode.fmtUtf8(d.paste_buf.items)}) catch return error.OutOfMemory;
        const raw = lossy.written();
        // `\r\n` and a lone `\r` both become `\n`; the text only shrinks, so do it in place.
        var n: usize = 0;
        var i: usize = 0;
        while (i < raw.len) : (i += 1) {
            if (raw[i] == '\r') {
                raw[n] = '\n';
                if (i + 1 < raw.len and raw[i + 1] == '\n') i += 1;
            } else {
                raw[n] = raw[i];
            }
            n += 1;
        }
        return raw[0..n];
    }

    const Escape = struct {
        /// Bytes it took from the front of the buffer.
        len: usize,
        result: union(enum) { enter_paste, emit: DecodedInput, discard },
    };

    /// Decodes the escape at the front of `buf` (which starts with `ESC`); `null` if it is
    /// not complete yet.
    fn parseEscape(buf: []const u8, flush_esc: bool) ?Escape {
        if (buf.len == 1) {
            if (!flush_esc) return null;
            return .{ .len = 1, .result = .{ .emit = keyItem(.key(.escape)) } };
        }

        const b1 = buf[1];
        if (b1 == '[') {
            // CSI: parameter bytes 0x30..=0x3F, intermediates 0x20..=0x2F, then a final byte.
            var idx: usize = 2;
            while (idx < buf.len) : (idx += 1) {
                const b = buf[idx];
                if (b >= 0x40 and b <= 0x7E) {
                    if (std.mem.eql(u8, buf[2 .. idx + 1], "200~")) return .{ .len = idx + 1, .result = .enter_paste };
                    const item = decodeCsi(buf[2..idx], b);
                    return .{ .len = idx + 1, .result = if (item) |it| .{ .emit = it } else .discard };
                }
                if (b < 0x20 or b > 0x3F) return .{ .len = idx + 1, .result = .discard };
            }
            return null;
        }

        if (b1 == 'O') {
            if (buf.len < 3) return null;
            const code: ?KeyCode = switch (buf[2]) {
                'A' => .up,
                'B' => .down,
                'C' => .right,
                'D' => .left,
                'H' => .home,
                'F' => .end,
                else => null,
            };
            return .{ .len = 3, .result = if (code) |c| .{ .emit = keyItem(.key(c)) } else .discard };
        }

        // Alt + a key: `ESC` and then the key's byte or character.
        if (b1 < 0x80) {
            var key = decodeSingleByte(b1) orelse return .{ .len = 2, .result = .discard };
            key.modifiers.alt = true;
            return .{ .len = 2, .result = .{ .emit = keyItem(key) } };
        }
        const len = utf8ExpectedLen(b1);
        if (buf.len < 1 + len) return null;
        const cp = decodeChar(buf[1 .. 1 + len]) orelse return .{ .len = 2, .result = .discard };
        return .{ .len = 1 + len, .result = .{ .emit = keyItem(withMods(.char(cp), .{ .alt = true })) } };
    }
};

/// `CSI < b ; x ; y M` (a press or motion) or `… m` (a release): only the left button and
/// the wheel are kept. Coordinates are 1-based on the wire.
fn decodeSgrMouse(params: []const u8, press: bool) ?DecodedInput {
    var parts = std.mem.splitScalar(u8, params, ';');
    const b = std.fmt.parseInt(u16, parts.next() orelse return null, 10) catch return null;
    const x = std.fmt.parseInt(u16, parts.next() orelse return null, 10) catch return null;
    const y = std.fmt.parseInt(u16, parts.next() orelse return null, 10) catch return null;
    if (parts.next() != null or x == 0 or y == 0 or !press) return null;
    const kind: input.MouseKind = if (b & 64 != 0) switch (b & 3) {
        0 => .scroll_up,
        1 => .scroll_down,
        else => return null,
    } else if (b & 3 != 0)
        return null
    else if (b & 32 != 0) .drag else .press;
    return .{ .mouse = .{ .kind = kind, .row = y - 1, .col = x - 1 } };
}

fn keyItem(key: KeyEvent) DecodedInput {
    return .{ .event = .{ .key = key } };
}

fn withMods(key: KeyEvent, mods: Modifiers) KeyEvent {
    return .{ .code = key.code, .modifiers = mods };
}

/// Length of the UTF-8 sequence `first` starts; 1 for a byte that starts none.
fn utf8ExpectedLen(first: u8) usize {
    if (first & 0b1110_0000 == 0b1100_0000) return 2;
    if (first & 0b1111_0000 == 0b1110_0000) return 3;
    if (first & 0b1111_1000 == 0b1111_0000) return 4;
    return 1;
}

/// The character `bytes` encodes, if they are exactly one valid UTF-8 character.
fn decodeChar(bytes: []const u8) ?u21 {
    if (!std.unicode.utf8ValidateSlice(bytes)) return null;
    return std.unicode.utf8Decode(bytes) catch null;
}

fn decodeSingleByte(b: u8) ?KeyEvent {
    return switch (b) {
        '\r', '\n' => .key(.enter),
        '\t' => .key(.tab),
        0x7F, 0x08 => .key(.backspace),
        0x01...0x07, 0x0B, 0x0C, 0x0E...0x1A => withMods(.char('a' + (b - 1)), .{ .ctrl = true }),
        0x20...0x7E => .char(b),
        else => null,
    };
}

/// Kitty's modifier parameter: 1 + a bit set of shift, alt, ctrl, super.
fn decodeKittyMods(param: u32) Modifiers {
    const bits = param -| 1;
    return .{
        .shift = bits & 1 != 0,
        .alt = bits & 2 != 0,
        .ctrl = bits & 4 != 0,
        .super = bits & 8 != 0,
    };
}

const ModsAndType = struct { mods: Modifiers, event_type: u32 };

/// Reads `modifiers[:event-type]`, both defaulting to 1 (none; press).
fn parseModsAndEventType(part: ?[]const u8) ModsAndType {
    const s = part orelse return .{ .mods = .none, .event_type = 1 };
    if (s.len == 0) return .{ .mods = .none, .event_type = 1 };
    var sub = std.mem.splitScalar(u8, s, ':');
    const mod_num = num.decimal(u32, sub.next().?) orelse 1;
    const event_type = if (sub.next()) |t| num.decimal(u32, t) orelse 1 else 1;
    return .{ .mods = decodeKittyMods(mod_num), .event_type = event_type };
}

fn decodeCsi(params: []const u8, final: u8) ?DecodedInput {
    if (params.len > 0 and params[0] == '<') return if (final == 'M' or final == 'm') decodeSgrMouse(params[1..], final == 'M') else null;
    var parts = std.mem.splitScalar(u8, params, ';');
    const p0 = parts.next().?;
    const p1 = parts.next();
    const mt = parseModsAndEventType(p1);
    if (final == 'u') return decodeKittyKey(p0, mt);
    if (mt.event_type == 3) return .ignored_release;
    if (final == 'Z') {
        // Back-tab: Shift-Tab without the Kitty protocol.
        var mods = mt.mods;
        mods.shift = true;
        return keyItem(withMods(.key(.tab), mods));
    }

    const code: KeyCode = switch (final) {
        'A' => .up,
        'B' => .down,
        'C' => .right,
        'D' => .left,
        'H' => .home,
        'F' => .end,
        '~' => code: {
            const n = std.mem.sliceTo(p0, ':');
            const map = std.StaticStringMap(KeyCode).initComptime(.{
                .{ "3", .delete }, .{ "5", .page_up }, .{ "6", .page_down },
                .{ "1", .home },   .{ "7", .home },    .{ "4", .end },
                .{ "8", .end },
            });
            break :code map.get(n) orelse return null;
        },
        else => return null,
    };
    return keyItem(withMods(.key(code), mt.mods));
}

/// `CSI code[:shifted] ; modifiers[:event-type] u`.
fn decodeKittyKey(p0: []const u8, mt: ModsAndType) ?DecodedInput {
    var key_subs = std.mem.splitScalar(u8, p0, ':');
    const code_num = num.decimal(u32, key_subs.next().?) orelse return null;
    const shifted: ?u32 = if (key_subs.next()) |s| (if (s.len == 0) null else num.decimal(u32, s)) else null;
    if (mt.event_type == 3) return .ignored_release;

    var mods = mt.mods;
    const code: KeyCode = switch (code_num) {
        27, 57344 => .escape,
        13, 57345 => .enter,
        9, 57346 => .tab,
        127, 8, 57347 => .backspace,
        57349 => .delete,
        57350 => .left,
        57351 => .right,
        57352 => .up,
        57353 => .down,
        57354 => .page_up,
        57355 => .page_down,
        57356 => .home,
        57357 => .end,
        else => code: {
            var cp = scalar(code_num) orelse return null;
            if (mods.shift) {
                // Kitty reports the shifted key when asked; otherwise shift a letter here,
                // unless ctrl is held too (`<C-S-a>` stays as it is).
                if (if (shifted) |s| scalar(s) else null) |sh| {
                    cp = sh;
                    mods.shift = false;
                } else if (!mods.ctrl) {
                    if (cp >= 'a' and cp <= 'z') cp -= 'a' - 'A';
                    mods.shift = false;
                }
            }
            break :code .{ .char = .of(cp) };
        },
    };
    return keyItem(withMods(.key(code), mods));
}

/// `n` as a Unicode scalar value, like Rust's `char::from_u32`.
fn scalar(n: u32) ?u21 {
    if (n > 0x10FFFF or (n >= 0xD800 and n <= 0xDFFF)) return null;
    return @intCast(n);
}

const testing = std.testing;

/// Decodes `bytes` in one read and writes the events in key notation, pastes quoted.
fn expectDecoded(bytes: []const u8, want: []const u8) !void {
    var d: InputDecoder = .init(testing.allocator);
    defer d.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    for (try d.feedComplete(bytes)) |item| switch (item) {
        .event => |ev| switch (ev) {
            .key => |k| try out.writer.print("{f}", .{k}),
            .paste => |p| try out.writer.print("[{s}]", .{p}),
            .mouse => unreachable,
        },
        .ignored_release => try out.writer.writeAll("(release)"),
        .mouse => |m| try out.writer.print("(mouse {t} {d},{d})", .{ m.kind, m.row, m.col }),
    };
    try testing.expectEqualStrings(want, out.written());
}

test "plain bytes, control keys and UTF-8" {
    try expectDecoded("a\r\t\x7f\x01\x1a日", "a<ret><tab><bs><C-a><C-z>日");
    try expectDecoded("\x1b", "<esc>");
    try expectDecoded("\x1bx\x1b日", "<A-x><A-日>");
}

test "SGR mouse reports: left presses and drags and the wheel, the rest dropped" {
    // Press, drag, release, wheel up and down, a right click and a split read.
    try expectDecoded("\x1b[<0;5;2M\x1b[<32;6;2M\x1b[<0;6;2m\x1b[<64;1;1M\x1b[<65;1;1M\x1b[<2;3;3M", "(mouse press 1,4)(mouse drag 1,5)(mouse scroll_up 0,0)(mouse scroll_down 0,0)");
    // Modifiers (here Ctrl) keep the event.
    try expectDecoded("\x1b[<16;2;3M", "(mouse press 2,1)");
    var d: InputDecoder = .init(testing.allocator);
    defer d.deinit();
    try testing.expectEqual(0, (try d.feed("\x1b[<0;1")).len);
    const items = try d.feed(";1M");
    try testing.expectEqual(input.MouseKind.press, items[0].mouse.kind);
}

test "CSI and SS3 keys with modifiers" {
    try expectDecoded("\x1b[A\x1bOB\x1b[1;5C\x1b[3~\x1b[5;2~\x1b[H\x1b[1;1:3D", "<up><down><C-right><del><S-pageup><home>(release)");
    try expectDecoded("\x1b[Z", "<S-tab>");
}

test "Kitty keys: shifted, released, functional" {
    try expectDecoded("\x1b[105u\x1b[120:88;2u\x1b[120;1:3u\x1b[27u\x1b[97;2u\x1b[97;6u\x1b[57352;3u", "iX(release)<esc>A<C-S-a><A-up>");
}

test "bracketed paste normalizes line endings and survives split reads" {
    try expectDecoded("i\x1b[200~one\r\ntwo\rthree\n\x1b[201~", "i[one\ntwo\nthree\n]");

    var d: InputDecoder = .init(testing.allocator);
    defer d.deinit();
    try testing.expectEqual(0, (try d.feed("\x1b[200~ab\x1b[20")).len);
    const items = try d.feed("1~c");
    try testing.expectEqual(2, items.len);
    try testing.expectEqualStrings("ab", items[0].event.paste);
    try testing.expectEqual('c', items[1].event.key.code.char.cp);
}

test "an escape split across reads waits for the rest" {
    var d: InputDecoder = .init(testing.allocator);
    defer d.deinit();
    try testing.expectEqual(0, (try d.feed("\x1b")).len);
    try testing.expectEqual(0, (try d.feed("[1;")).len);
    try testing.expectEqual(KeyCode.up, (try d.feed("2A"))[0].event.key.code);
}
