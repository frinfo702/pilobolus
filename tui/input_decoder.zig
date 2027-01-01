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
const appearance = @import("appearance.zig");

pub const DecodedInput = union(enum) {
    event: InputEvent,
    /// A Kitty key release (event type 3), recognized and dropped.
    ignored_release,
    /// A mouse report, at a screen cell (0-based); the client finds the text under it.
    mouse: Mouse,
    /// `OSC 11`: the terminal's background color, scaled to 8-bit RGB.
    background: [3]u8,
    /// `CSI ? 997 ; Ps n`: DEC mode 2031's color-scheme report.
    color_scheme: appearance.Appearance,
    /// `CSI ? 997 n`: the terminal's color scheme changed; ask again.
    color_scheme_changed,
    /// `APC G i=31 ; OK ST`: the terminal answered the kitty graphics query
    /// (`terminal.graphics_query`), so it draws images.
    graphics_supported,
    /// `CSI ? … c`: the terminal's primary device attributes, which it answers after the
    /// graphics query; without that answer first, it does not draw images.
    device_attributes,
};

/// An SGR mouse report the editor acts on: the left button pressed or dragged, or the wheel.
pub const Mouse = struct {
    kind: input.MouseKind,
    row: u16,
    col: u16,
};

const paste_end = "\x1b[201~";

/// How a decode pass treats escape sequences that are not complete yet.
const Flush = enum {
    /// Wait for more bytes.
    none,
    /// A lone trailing `ESC` is the Escape key; everything else incomplete waits.
    escape,
    /// A lone `ESC` is Escape, and an ambiguous OSC prefix (`ESC ]` or selector digits
    /// only) becomes Alt+] with the digits decoded normally; incomplete CSI and OSC
    /// bodies still wait.
    all,
};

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
        return d.drain(.none);
    }

    /// Like `feed`, but a lone trailing `ESC` is the Escape key: one read from the terminal
    /// holds a whole escape sequence. Incomplete CSI, UTF-8 and OSC prefixes (including
    /// `ESC ]` and selector digits only) stay buffered.
    pub fn feedComplete(d: *InputDecoder, bytes: []const u8) Allocator.Error![]const DecodedInput {
        try d.buf.appendSlice(d.gpa, bytes);
        return d.drain(.escape);
    }

    /// An idle flush: emits a buffered lone `ESC` as the Escape key, and an ambiguous OSC
    /// prefix (`ESC ]` or selector digits only) as Alt+] followed by its digits.
    pub fn flushPendingEscape(d: *InputDecoder) Allocator.Error![]const DecodedInput {
        return d.drain(.all);
    }

    fn emitKey(d: *InputDecoder, key: KeyEvent) Allocator.Error!void {
        try d.out.append(d.gpa, .{ .event = .{ .key = key } });
    }

    fn drain(d: *InputDecoder, flush: Flush) Allocator.Error![]const DecodedInput {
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
                const parsed = parseEscape(buf, flush) orelse break;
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
    /// not complete yet. `flush` decides whether an ambiguous prefix is resolved.
    fn parseEscape(buf: []const u8, flush: Flush) ?Escape {
        if (buf.len == 1) {
            if (flush == .none) return null;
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
                    if (b == 'n') {
                        if (decodeColorScheme(buf[2..idx])) |item| return .{ .len = idx + 1, .result = .{ .emit = item } };
                    }
                    const item = decodeCsi(buf[2..idx], b);
                    return .{ .len = idx + 1, .result = if (item) |it| .{ .emit = it } else .discard };
                }
                if (b < 0x20 or b > 0x3F) return .{ .len = idx + 1, .result = .discard };
            }
            return null;
        }

        if (b1 == ']') return parseOsc(buf, flush);
        if (b1 == '_') return parseApc(buf, flush);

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

/// Alt + `]`, for a `ESC ]` that is not a terminal OSC reply.
fn altBracketEscape() InputDecoder.Escape {
    return .{ .len = 2, .result = .{ .emit = keyItem(withMods(.char(']'), .{ .alt = true })) } };
}

/// `ESC ] <number> ; <body> (BEL | ESC \)`: a terminal OSC reply. `11` carries the
/// background color; other replies are dropped rather than typed as Alt+] and text.
/// An incomplete `ESC ]` or selector waits unless `flush` is `.all`.
fn parseOsc(buf: []const u8, flush: Flush) ?InputDecoder.Escape {
    if (buf.len == 2) {
        if (flush != .all) return null;
        return altBracketEscape();
    }
    if (!std.ascii.isDigit(buf[2])) return altBracketEscape();
    var i: usize = 2;
    while (i < buf.len and std.ascii.isDigit(buf[i])) : (i += 1) {}
    if (i == buf.len) {
        if (flush != .all) return null;
        return altBracketEscape();
    }
    if (buf[i] != ';') return altBracketEscape();
    const selector = buf[2..i];
    const body_start = i + 1;
    var idx = body_start;
    while (idx < buf.len) : (idx += 1) {
        if (buf[idx] == 0x07) return oscEscape(selector, buf[body_start..idx], idx + 1);
        if (buf[idx] == 0x1b) {
            if (idx + 1 >= buf.len) return null;
            if (buf[idx + 1] == '\\') return oscEscape(selector, buf[body_start..idx], idx + 2);
            return .{ .len = idx + 1, .result = .discard };
        }
    }
    // A terminal that never ends an OSC should not grow the input buffer forever.
    if (buf.len > 4096) return .{ .len = buf.len, .result = .discard };
    return null;
}

fn oscEscape(selector: []const u8, body: []const u8, len: usize) InputDecoder.Escape {
    if (std.mem.eql(u8, selector, "11")) {
        if (appearance.parseColor(body)) |rgb| {
            return .{ .len = len, .result = .{ .emit = .{ .background = rgb } } };
        }
    }
    return .{ .len = len, .result = .discard };
}

/// `ESC _ G <body> ESC \\`: a kitty graphics reply. Only the answer to the graphics query
/// (`i=31`) is kept; others are dropped rather than typed as Alt+_ and text. `ESC _` not
/// followed by `G` is Alt+_. Like `parseOsc`, only the ambiguous prefix (`ESC _` or
/// `ESC _ G`) is Alt+_ at an idle flush (`flush == .all`); once a body has begun, a split
/// reply waits whatever `flush` is, so its rest is not typed as text.
fn parseApc(buf: []const u8, flush: Flush) ?InputDecoder.Escape {
    const alt_underscore: InputDecoder.Escape = .{ .len = 2, .result = .{ .emit = keyItem(withMods(.char('_'), .{ .alt = true })) } };
    if (buf.len >= 3 and buf[2] != 'G') return alt_underscore;
    if (buf.len <= 3) return if (flush == .all) alt_underscore else null;
    var idx: usize = 3;
    while (idx < buf.len) : (idx += 1) {
        if (buf[idx] != 0x1b) continue;
        if (idx + 1 >= buf.len) return null;
        if (buf[idx + 1] != '\\') return .{ .len = idx, .result = .discard };
        const body = buf[3..idx];
        const ok = std.mem.eql(u8, body, "i=31;OK");
        return .{ .len = idx + 2, .result = if (ok) .{ .emit = .graphics_supported } else .discard };
    }
    if (buf.len > 4096) return .{ .len = buf.len, .result = .discard };
    return null;
}

/// DEC mode 2031's color-scheme reports: `CSI ? 997 ; 1 n` (dark), `; 2 n` (light) and
/// `CSI ? 997 n` (the scheme changed; query it again).
fn decodeColorScheme(params: []const u8) ?DecodedInput {
    if (!std.mem.startsWith(u8, params, "?997")) return null;
    const rest = params[4..];
    if (rest.len == 0) return .color_scheme_changed;
    if (!std.mem.startsWith(u8, rest, ";")) return null;
    const value = rest[1..];
    if (std.mem.eql(u8, value, "1")) return .{ .color_scheme = .dark };
    if (std.mem.eql(u8, value, "2")) return .{ .color_scheme = .light };
    return null;
}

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
        // Ctrl+Space and Ctrl+/ (or Ctrl+_), which Emacs keys use.
        0x00 => withMods(.char(' '), .{ .ctrl = true }),
        0x1F => withMods(.char('_'), .{ .ctrl = true }),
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
    if (final == 'c' and std.mem.startsWith(u8, params, "?")) return .device_attributes;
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

/// Writes decoded items in key notation, pastes quoted.
fn formatDecoded(out: *std.Io.Writer.Allocating, items: []const DecodedInput) !void {
    for (items) |item| switch (item) {
        .event => |ev| switch (ev) {
            .key => |k| try out.writer.print("{f}", .{k}),
            .paste => |p| try out.writer.print("[{s}]", .{p}),
            .mouse => unreachable,
        },
        .ignored_release => try out.writer.writeAll("(release)"),
        .mouse => |m| try out.writer.print("(mouse {t} {d},{d})", .{ m.kind, m.row, m.col }),
        .background => |rgb| try out.writer.print("(bg #{x:0>2}{x:0>2}{x:0>2})", .{ rgb[0], rgb[1], rgb[2] }),
        .color_scheme => |a| try out.writer.print("(scheme {t})", .{a}),
        .color_scheme_changed => try out.writer.writeAll("(scheme?)"),
        .graphics_supported => try out.writer.writeAll("(graphics)"),
        .device_attributes => try out.writer.writeAll("(da)"),
    };
}

fn expectDecodedItems(items: []const DecodedInput, want: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try formatDecoded(&out, items);
    try testing.expectEqualStrings(want, out.written());
}

/// Decodes `bytes` in one read and writes the events in key notation, pastes quoted.
fn expectDecoded(bytes: []const u8, want: []const u8) !void {
    var d: InputDecoder = .init(testing.allocator);
    defer d.deinit();
    try expectDecodedItems(try d.feedComplete(bytes), want);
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

test "terminal color replies decode as reports, not keys" {
    try expectDecoded("\x1b]11;rgb:fafa/fafa/fafa\x07\x1b]11;rgb:1e1e/1e1e/1e1e\x1b\\", "(bg #fafafa)(bg #1e1e1e)");
    try expectDecoded("\x1b[?997;1n\x1b[?997;2n\x1b[?997n", "(scheme dark)(scheme light)(scheme?)");
    // An OSC we did not ask for is swallowed rather than typed out.
    try expectDecoded("\x1b]10;rgb:ffff/ffff/ffff\x07", "");
    // Alt+] followed by a letter or digits that are not a selector stay keys.
    try expectDecoded("\x1b]a", "<A-]>a");
    try expectDecoded("\x1b]1a", "<A-]>1a");

    var d: InputDecoder = .init(testing.allocator);
    defer d.deinit();
    try testing.expectEqual(0, (try d.feed("\x1b]11;rgb:ffff/")).len);
    const items = try d.feed("ffff/ffff\x1b");
    try testing.expectEqual(0, items.len);
    const done = try d.feed("\\");
    try testing.expectEqual([3]u8{ 0xff, 0xff, 0xff }, done[0].background);
}

test "the kitty graphics query's replies decode as reports, not keys" {
    try expectDecoded("\x1b_Gi=31;OK\x1b\\\x1b[?62;22;52c", "(graphics)(da)");
    // An error, or a reply to another image, is swallowed.
    try expectDecoded("\x1b_Gi=31;EINVAL:bad\x1b\\\x1b_Gi=7062;OK\x1b\\", "");
    // Alt+_ stays a key.
    try expectDecoded("\x1b_a", "<A-_>a");
    var d: InputDecoder = .init(testing.allocator);
    defer d.deinit();
    try testing.expectEqual(0, (try d.feedComplete("\x1b_Gi=31;O")).len);
    try expectDecodedItems(try d.feedComplete("K\x1b\\"), "(graphics)");
    // A reply split inside its body waits through an idle flush instead of becoming text.
    try testing.expectEqual(0, (try d.feedComplete("\x1b_Gi=31;O")).len);
    try testing.expectEqual(0, (try d.flushPendingEscape()).len);
    try expectDecodedItems(try d.feedComplete("K\x1b\\"), "(graphics)");
    // Alt+_ then G, typed: an idle flush makes them keys, not a reply that never ends.
    try testing.expectEqual(0, (try d.feedComplete("\x1b_G")).len);
    try expectDecodedItems(try d.flushPendingEscape(), "<A-_>G");
}

test "terminal color replies wait through split feedComplete reads" {
    var d: InputDecoder = .init(testing.allocator);
    defer d.deinit();

    // Split right after `ESC ]`.
    try testing.expectEqual(0, (try d.feedComplete("\x1b]")).len);
    try expectDecodedItems(try d.feedComplete("11;rgb:fafa/fafa/fafa\x07"), "(bg #fafafa)");

    // Split inside the selector digits: `1` then `1;...`.
    try testing.expectEqual(0, (try d.feedComplete("\x1b]1")).len);
    try expectDecodedItems(try d.feedComplete("1;rgb:fafa/fafa/fafa\x07"), "(bg #fafafa)");

    // Split inside the body.
    try testing.expectEqual(0, (try d.feedComplete("\x1b]11;rgb:fa")).len);
    try expectDecodedItems(try d.feedComplete("fa/fafa/fafa\x07"), "(bg #fafafa)");
}

test "terminal color: an idle flush resolves an ambiguous OSC prefix" {
    var d: InputDecoder = .init(testing.allocator);
    defer d.deinit();
    try testing.expectEqual(0, (try d.feedComplete("\x1b]")).len);
    try expectDecodedItems(try d.flushPendingEscape(), "<A-]>");
    try testing.expectEqual(0, (try d.feedComplete("\x1b]1")).len);
    try expectDecodedItems(try d.flushPendingEscape(), "<A-]>1");

    // Incomplete OSC bodies and CSI sequences still wait after an idle flush.
    try testing.expectEqual(0, (try d.feedComplete("\x1b]11;rgb:")).len);
    try testing.expectEqual(0, (try d.flushPendingEscape()).len);
    try expectDecodedItems(try d.feedComplete("fafa/fafa/fafa\x07"), "(bg #fafafa)");
    try testing.expectEqual(0, (try d.feedComplete("\x1b[")).len);
    try testing.expectEqual(0, (try d.flushPendingEscape()).len);
    try expectDecodedItems(try d.feedComplete("A"), "<up>");
}

test "ctrl-space and ctrl-slash arrive without the kitty protocol" {
    var d: InputDecoder = .init(std.testing.allocator);
    defer d.deinit();
    const got = try d.feed("\x00\x1f\x1b<");
    const ctrl: Modifiers = .{ .ctrl = true };
    try std.testing.expectEqual(withMods(.char(' '), ctrl), got[0].event.key);
    try std.testing.expectEqual(withMods(.char('_'), ctrl), got[1].event.key);
    try std.testing.expectEqual(withMods(.char('<'), .{ .alt = true }), got[2].event.key);
}
