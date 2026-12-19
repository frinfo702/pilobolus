//! Normalized key and paste input, the editing mode, and the key notation (`"ihello<esc>"`,
//! `"<C-s>"`) that tests and key bindings are written in.
//! Port of `crates/editor_protocol/src/input.rs`.

const std = @import("std");
const wire = @import("serde.zig");
const grapheme = @import("../unicode/grapheme.zig");

pub const Mode = enum { normal, select, insert };

/// A Unicode scalar value; on the wire a one-character string, like Rust's `char`.
pub const Char = struct {
    cp: u21,

    pub fn of(cp: u21) Char {
        return .{ .cp = cp };
    }

    pub fn serdeWrite(self: Char, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(self.cp, &buf) catch unreachable; // always a scalar
        try wire.writeString(w, buf[0..n]);
    }

    pub fn serdeRead(_: std.mem.Allocator, v: std.json.Value) wire.ReadError!Char {
        const s = switch (v) {
            .string => |s| s,
            else => return error.UnexpectedType,
        };
        if (s.len == 0) return error.UnexpectedType;
        const len = std.unicode.utf8ByteSequenceLength(s[0]) catch return error.UnexpectedType;
        if (len != s.len) return error.UnexpectedType;
        return .{ .cp = std.unicode.utf8Decode(s) catch return error.UnexpectedType };
    }
};

/// Modifier keys; on the wire the bit set as a number (`Modifiers(u8)` in Rust).
pub const Modifiers = packed struct(u8) {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    super: bool = false,
    /// Bits Rust does not name yet; kept so a value round-trips.
    rest: u4 = 0,

    pub const none: Modifiers = .{};

    pub fn isEmpty(m: Modifiers) bool {
        return @as(u8, @bitCast(m)) == 0;
    }

    pub fn serdeWrite(self: Modifiers, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d}", .{@as(u8, @bitCast(self))});
    }

    pub fn serdeRead(arena: std.mem.Allocator, v: std.json.Value) wire.ReadError!Modifiers {
        return @bitCast(try wire.read(u8, arena, v));
    }
};

pub const KeyCode = union(enum) {
    char: Char,
    enter,
    escape,
    backspace,
    delete,
    tab,
    up,
    down,
    left,
    right,
    home,
    end,
    page_up,
    page_down,
};

pub const KeyEvent = struct {
    code: KeyCode,
    modifiers: Modifiers,

    pub fn key(code: KeyCode) KeyEvent {
        return .{ .code = code, .modifiers = .none };
    }

    pub fn char(cp: u21) KeyEvent {
        return key(.{ .char = .of(cp) });
    }

    /// Writes the key in key notation (`a`, `<esc>`, `<C-s>`, `<lt>`), as the Rust `Display`
    /// does, so a key sequence from a log pastes into a test. Two cases do not parse back:
    /// `super` is written `D-`, and control characters are escaped.
    pub fn format(self: KeyEvent, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const base: []const u8 = switch (self.code) {
            .char => |c| switch (c.cp) {
                '<' => "lt",
                '>' => "gt",
                ' ' => "space",
                else => if (self.modifiers.isEmpty()) return writeKeyChar(w, c.cp) else "",
            },
            .enter => "ret",
            .escape => "esc",
            .backspace => "bs",
            .delete => "del",
            .tab => "tab",
            .up => "up",
            .down => "down",
            .left => "left",
            .right => "right",
            .home => "home",
            .end => "end",
            .page_up => "pageup",
            .page_down => "pagedown",
        };
        try w.writeByte('<');
        if (self.modifiers.ctrl) try w.writeAll("C-");
        if (self.modifiers.alt) try w.writeAll("A-");
        if (self.modifiers.shift) try w.writeAll("S-");
        if (self.modifiers.super) try w.writeAll("D-");
        if (base.len == 0) try writeKeyChar(w, self.code.char.cp) else try w.writeAll(base);
        try w.writeByte('>');
    }
};

/// Writes `cp` as is, or escaped like Rust's `char::escape_default` if it is a control
/// character, which would break the log line.
fn writeKeyChar(w: *std.Io.Writer, cp: u21) std.Io.Writer.Error!void {
    if (cp < 0x20 or (cp >= 0x7F and cp <= 0x9F)) {
        return switch (cp) {
            '\t' => w.writeAll("\\t"),
            '\r' => w.writeAll("\\r"),
            '\n' => w.writeAll("\\n"),
            else => w.print("\\u{{{x}}}", .{cp}),
        };
    }
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
    try w.writeAll(buf[0..n]);
}

pub const InputEvent = union(enum) {
    key: KeyEvent,
    paste: []const u8,
    mouse: MouseEvent,
};

/// A click, a drag or a turn of the wheel over the text, with the place in the document the
/// client saw under the pointer.
pub const MouseEvent = struct {
    kind: MouseKind,
    /// Where the pointer is in the document; null outside the text (the gutter, the
    /// statusline), which a click or drag then ignores.
    point: ?@import("view.zig").TextPoint = null,
};

pub const MouseKind = enum {
    press,
    drag,
    scroll_up,
    scroll_down,
};

pub const NotationError = error{ UnknownKey, OutOfMemory };

/// Parses key notation such as `"3wd"`, `"ihello<esc>"` or `"<A-o>"`. A `<...>` that names
/// no key is read as its characters, so `"<x"` and `"a<b>c"` are plain text.
pub fn parseKeyNotation(gpa: std.mem.Allocator, input: []const u8) NotationError![]KeyEvent {
    return parseNotation(gpa, input, false);
}

/// Like `parseKeyNotation`, for keys a user binds: a `<name>` that names no key is an error.
pub fn parseKeyBinding(gpa: std.mem.Allocator, input: []const u8) NotationError![]KeyEvent {
    return parseNotation(gpa, input, true);
}

fn parseNotation(gpa: std.mem.Allocator, input: []const u8, strict: bool) NotationError![]KeyEvent {
    var events: std.ArrayList(KeyEvent) = .empty;
    errdefer events.deinit(gpa);
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == '<') {
            const rest = input[i + 1 ..];
            if (std.mem.indexOfScalar(u8, rest, '>')) |close| {
                const token = rest[0..close];
                const plain = token.len > 0 and std.mem.indexOfScalar(u8, token, '<') == null;
                if (plain) {
                    if (parseBracketToken(token)) |ev| {
                        try events.append(gpa, ev);
                        i += 1 + close + 1;
                        continue;
                    }
                    if (strict) return error.UnknownKey;
                }
            }
        }
        const d = grapheme.decode(input[i..]);
        try events.append(gpa, .char(d.cp));
        i += d.len;
    }
    return events.toOwnedSlice(gpa);
}

const SplitModifiers = struct { mods: Modifiers, base: []const u8 };

fn splitModifiers(token: []const u8) SplitModifiers {
    var mods: Modifiers = .none;
    var t = token;
    while (t.len >= 2 and t[1] == '-') {
        switch (t[0]) {
            'C', 'c' => mods.ctrl = true,
            'A', 'a', 'M', 'm' => mods.alt = true,
            'S', 's' => mods.shift = true,
            else => break,
        }
        t = t[2..];
    }
    return .{ .mods = mods, .base = t };
}

const named_keys = std.StaticStringMap(KeyCode).initComptime(.{
    .{ "esc", .escape },                       .{ "escape", .escape },
    .{ "ret", .enter },                        .{ "enter", .enter },
    .{ "cr", .enter },                         .{ "bs", .backspace },
    .{ "backspace", .backspace },              .{ "del", .delete },
    .{ "delete", .delete },                    .{ "tab", .tab },
    .{ "space", KeyCode{ .char = .of(' ') } }, .{ "up", .up },
    .{ "down", .down },                        .{ "left", .left },
    .{ "right", .right },                      .{ "home", .home },
    .{ "end", .end },                          .{ "pageup", .page_up },
    .{ "pagedown", .page_down },               .{ "lt", KeyCode{ .char = .of('<') } },
    .{ "gt", KeyCode{ .char = .of('>') } },
});

/// The key a `<...>` token names, or `null` if it names none: a key name (any case) or one
/// character, after `C-`, `A-`/`M-` and `S-` prefixes.
fn parseBracketToken(token: []const u8) ?KeyEvent {
    const split = splitModifiers(token);
    var lower: [16]u8 = undefined;
    if (split.base.len <= lower.len) {
        if (named_keys.get(std.ascii.lowerString(&lower, split.base))) |code| {
            return .{ .code = code, .modifiers = split.mods };
        }
    }
    if (split.base.len == 0) return null;
    const d = grapheme.decode(split.base);
    if (d.len != split.base.len) return null;
    return .{ .code = .{ .char = .of(d.cp) }, .modifiers = split.mods };
}

const testing = std.testing;

fn expectNotation(input: []const u8, want: []const KeyEvent) !void {
    const got = try parseKeyNotation(testing.allocator, input);
    defer testing.allocator.free(got);
    try testing.expectEqualDeep(want, got);
}

test "key notation reads plain text, named keys and modifiers" {
    try expectNotation("ix<esc>", &.{ .char('i'), .char('x'), .key(.escape) });
    try expectNotation("<C-s><a-O><M-x>", &.{
        .{ .code = .{ .char = .of('s') }, .modifiers = .{ .ctrl = true } },
        .{ .code = .{ .char = .of('O') }, .modifiers = .{ .alt = true } },
        .{ .code = .{ .char = .of('x') }, .modifiers = .{ .alt = true } },
    });
    try expectNotation("<C-S-Left><PageDown><lt><gt><space>", &.{
        .{ .code = .left, .modifiers = .{ .ctrl = true, .shift = true } },
        .key(.page_down),
        .char('<'),
        .char('>'),
        .char(' '),
    });
    try expectNotation("あ<漢>", &.{ .char('あ'), .char('漢') });
}

test "a bracket that names no key is text, or an error in a binding" {
    try expectNotation("<x", &.{ .char('<'), .char('x') });
    try expectNotation("<foo>", &.{ .char('<'), .char('f'), .char('o'), .char('o'), .char('>') });
    try expectNotation("<<esc>", &.{ .char('<'), .key(.escape) });
    try expectNotation("<>", &.{ .char('<'), .char('>') });
    try testing.expectError(error.UnknownKey, parseKeyBinding(testing.allocator, "<foo>"));
    const ok = try parseKeyBinding(testing.allocator, "<lt><esc>");
    testing.allocator.free(ok);
}

test "keys format back to notation" {
    const cases = .{
        .{ KeyEvent.char('a'), "a" },
        .{ KeyEvent.char('<'), "<lt>" },
        .{ KeyEvent.key(.page_up), "<pageup>" },
        .{ KeyEvent{ .code = .{ .char = .of('s') }, .modifiers = .{ .ctrl = true, .alt = true, .shift = true, .super = true } }, "<C-A-S-D-s>" },
        .{ KeyEvent.char(0x1b), "\\u{1b}" },
        .{ KeyEvent.char('\t'), "\\t" },
    };
    inline for (cases) |c| {
        var buf: [32]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try c[0].format(&w);
        try testing.expectEqualStrings(c[1], w.buffered());
    }
}

test "key notation parses and formats like Rust" {
    const gpa = testing.allocator;
    const testdata = @import("../testdata.zig");
    var lines = testdata.lines(testdata.key_notation);
    var cases: usize = 0;
    while (lines.next()) |line| : (cases += 1) {
        const tree = try std.json.parseFromSlice(std.json.Value, gpa, line, .{ .parse_numbers = false });
        defer tree.deinit();
        const obj = tree.value.object;
        const text = obj.get("input").?.string;
        errdefer std.debug.print("notation {s}\n", .{line});

        const want = try wire.read([]const KeyEvent, tree.arena.allocator(), obj.get("keys").?);
        const got = try parseKeyNotation(gpa, text);
        defer gpa.free(got);
        try testing.expectEqualDeep(want, @as([]const KeyEvent, got));

        switch (obj.get("binding").?) {
            .null => try testing.expectError(error.UnknownKey, parseKeyBinding(gpa, text)),
            else => |b| {
                const want_b = try wire.read([]const KeyEvent, tree.arena.allocator(), b);
                const got_b = try parseKeyBinding(gpa, text);
                defer gpa.free(got_b);
                try testing.expectEqualDeep(want_b, @as([]const KeyEvent, got_b));
            },
        }

        for (obj.get("display").?.array.items, got) |want_s, key| {
            var buf: [64]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            try key.format(&w);
            try testing.expectEqualStrings(want_s.string, w.buffered());
        }
    }
    try testing.expect(cases > 20);
}
