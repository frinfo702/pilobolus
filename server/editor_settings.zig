//! The editing settings each document runs with, and the layers that set them: `editor` in
//! `init.lua`, `languages.<language>` over it, and the file's `.editorconfig` over both. Also
//! the line endings and byte order mark a file is read with and written back in.

const std = @import("std");
const Allocator = std.mem.Allocator;
const editorconfig = @import("editorconfig.zig");
const oom = @import("../sum_tree/sum_tree.zig").oom;

pub const max_rulers = 8;

/// A short string kept inline (a wrap indicator, a whitespace mark), so settings copy by
/// value.
pub const Glyph = struct {
    buf: [32]u8 = @splat(0),
    len: u8 = 0,

    pub const max_len = 32;

    pub fn of(s: []const u8) Glyph {
        std.debug.assert(s.len <= max_len);
        var g: Glyph = .{ .len = @intCast(s.len) };
        @memcpy(g.buf[0..s.len], s);
        return g;
    }

    pub fn slice(g: *const Glyph) []const u8 {
        return g.buf[0..g.len];
    }

    /// The slice, or null when empty: how the wire leaves an unset mark out.
    pub fn opt(g: *const Glyph) ?[]const u8 {
        return if (g.len == 0) null else g.slice();
    }
};

/// `ui.whitespace`: what each kind of whitespace is drawn as; empty draws it as it is.
pub const Whitespace = struct {
    tab: Glyph = .{},
    space: Glyph = .{},
    trailing: Glyph = .{},
    eol: Glyph = .{},
};

/// Columns (1-based) to draw a ruler at, kept inline so settings copy by value.
pub const Rulers = struct {
    cols: [max_rulers]u16 = @splat(0),
    len: u8 = 0,

    pub fn slice(r: *const Rulers) []const u16 {
        return r.cols[0..r.len];
    }

    pub fn of(cols: []const u16) Rulers {
        var r: Rulers = .{};
        for (cols[0..@min(cols.len, max_rulers)]) |c| {
            r.cols[r.len] = c;
            r.len += 1;
        }
        return r;
    }

    pub fn eql(a: Rulers, b: Rulers) bool {
        return std.mem.eql(u16, a.slice(), b.slice());
    }
};

/// What one document is edited and saved with. The defaults are what the server does with
/// no configuration; `init.lua`'s own defaults are in `config.Config`.
pub const Settings = struct {
    tab_width: u8 = 4,
    insert_spaces: bool = true,
    /// Enter and `o`/`O` keep the indentation.
    auto_indent: bool = true,
    /// Typing an opening bracket or quote inserts its closing one.
    auto_pairs: bool = false,
    /// A save ends the file with a newline.
    insert_final_newline: bool = false,
    /// A save drops the spaces and tabs at the ends of lines.
    trim_trailing_whitespace: bool = false,
    /// A save formats the buffer with its language server first.
    format_on_save: bool = false,
    /// Long lines wrap; off, the view scrolls sideways.
    soft_wrap: bool = true,
    rulers: Rulers = .{},
    /// How a save ends lines; null keeps what the file had.
    end_of_line: ?LineEnding = null,
    /// Whether a save writes a UTF-8 byte order mark; null keeps what the file had.
    bom: ?bool = null,

    /// Lays `o`'s set fields over `s`.
    pub fn apply(s: *Settings, o: Override) void {
        inline for (@typeInfo(Override).@"struct".field_names) |name| {
            if (@field(o, name)) |v| @field(s, name) = v;
        }
    }

    /// Lays what `.editorconfig` says about a file over `s`.
    pub fn applyEditorConfig(s: *Settings, ec: editorconfig.Settings) void {
        if (ec.indent_style) |st| s.insert_spaces = st == .space;
        if (ec.indent_size) |n| s.tab_width = n;
        // A tab is `tab_width` wide; with tabs for indentation that is the indentation too.
        if (ec.tab_width) |n| if (ec.indent_size == null or ec.indent_style == .tab) {
            s.tab_width = n;
        };
        if (ec.trim_trailing_whitespace) |on| s.trim_trailing_whitespace = on;
        if (ec.insert_final_newline) |on| s.insert_final_newline = on;
        if (ec.end_of_line) |eol| switch (eol) {
            .lf => s.end_of_line = .lf,
            .crlf => s.end_of_line = .crlf,
            // Lone carriage returns are not a line ending the editor splits lines at.
            .cr => {},
        };
        if (ec.charset) |cs| switch (cs) {
            .utf_8 => s.bom = false,
            .utf_8_bom => s.bom = true,
            // The editor reads and writes UTF-8 only.
            else => {},
        };
    }
};

/// The fields of `Settings` a language may set (`languages.<language>`); null leaves them.
pub const Override = struct {
    tab_width: ?u8 = null,
    insert_spaces: ?bool = null,
    auto_indent: ?bool = null,
    auto_pairs: ?bool = null,
    insert_final_newline: ?bool = null,
    trim_trailing_whitespace: ?bool = null,
    format_on_save: ?bool = null,
    soft_wrap: ?bool = null,
    rulers: ?Rulers = null,
};

/// `languages.<language>`: a language's overrides.
pub const LanguageOverride = struct {
    language: []const u8,
    override: Override,
};

/// The settings for a file of `language` (null when it has none): `base`, then the
/// language's overrides.
pub fn forLanguage(base: Settings, languages: []const LanguageOverride, language: ?[]const u8) Settings {
    var s = base;
    const name = language orelse return s;
    for (languages) |l| {
        if (std.ascii.eqlIgnoreCase(l.language, name)) s.apply(l.override);
    }
    return s;
}

pub const LineEnding = enum { lf, crlf };

/// How a file's bytes were laid out: what the buffer drops when it reads them and puts
/// back when it writes them.
pub const Encoding = struct {
    end_of_line: LineEnding = .lf,
    bom: bool = false,
};

const utf8_bom = "\xEF\xBB\xBF";

/// `raw` as the buffer holds it: without a byte order mark, and with `\n` for every line
/// ending, which the buffer would make of them anyway. The file's line ending is its first
/// line's, which a save writes for every line.
pub fn decode(gpa: Allocator, raw: []const u8) struct { text: []u8, encoding: Encoding } {
    var enc: Encoding = .{};
    var body = raw;
    if (std.mem.startsWith(u8, body, utf8_bom)) {
        enc.bom = true;
        body = body[utf8_bom.len..];
    }
    if (std.mem.indexOfScalar(u8, body, '\n')) |nl| {
        if (nl > 0 and body[nl - 1] == '\r') enc.end_of_line = .crlf;
    }
    if (std.mem.indexOfScalar(u8, body, '\r') == null) return .{ .text = gpa.dupe(u8, body) catch oom(), .encoding = enc };
    var out: std.ArrayList(u8) = .empty;
    out.ensureTotalCapacity(gpa, body.len) catch oom();
    var i: usize = 0;
    while (i < body.len) : (i += 1) {
        if (body[i] == '\r') {
            out.appendAssumeCapacity('\n');
            if (i + 1 < body.len and body[i + 1] == '\n') i += 1;
        } else out.appendAssumeCapacity(body[i]);
    }
    return .{ .text = out.toOwnedSlice(gpa) catch oom(), .encoding = enc };
}

/// The bytes to write for buffer text `text` in `enc`.
pub fn encode(gpa: Allocator, text: []const u8, enc: Encoding) []u8 {
    const bom: []const u8 = if (enc.bom) utf8_bom else "";
    if (enc.end_of_line == .lf) return std.mem.concat(gpa, u8, &.{ bom, text }) catch oom();
    // `\n` not already after a `\r` becomes `\r\n`.
    var out: std.ArrayList(u8) = .empty;
    out.ensureTotalCapacity(gpa, bom.len + text.len + std.mem.count(u8, text, "\n")) catch oom();
    out.appendSliceAssumeCapacity(bom);
    for (text, 0..) |c, i| {
        if (c == '\n' and (i == 0 or text[i - 1] != '\r')) out.appendAssumeCapacity('\r');
        out.appendAssumeCapacity(c);
    }
    return out.toOwnedSlice(gpa) catch oom();
}

/// One change a save makes: the bytes `start..end` of line `row` become `text`.
pub const Cleanup = struct { row: u32, start: u32, end: u32, text: []const u8 };

/// The changes a save makes to `text` under `s`, in order: the spaces and tabs at the end of
/// each line dropped, and a newline added after the last line. Empty when there are none.
pub fn saveCleanup(gpa: Allocator, text: []const u8, s: Settings) []Cleanup {
    var out: std.ArrayList(Cleanup) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var row: u32 = 0;
    var last: []const u8 = "";
    while (lines.next()) |line| : (row += 1) {
        last = line;
        if (!s.trim_trailing_whitespace) continue;
        const body = if (std.mem.endsWith(u8, line, "\r")) line[0 .. line.len - 1] else line;
        const kept = std.mem.trimEnd(u8, body, " \t").len;
        if (kept < body.len) out.append(gpa, .{ .row = row, .start = @intCast(kept), .end = @intCast(body.len), .text = "" }) catch oom();
    }
    if (s.insert_final_newline and last.len > 0) {
        const at: u32 = @intCast(last.len);
        out.append(gpa, .{ .row = row - 1, .start = at, .end = at, .text = "\n" }) catch oom();
    }
    return out.toOwnedSlice(gpa) catch oom();
}

const t = std.testing;

test "a language's overrides lay over the editor settings, case-insensitively" {
    const langs = [_]LanguageOverride{
        .{ .language = "go", .override = .{ .tab_width = 8, .insert_spaces = false } },
        .{ .language = "Markdown", .override = .{ .soft_wrap = false, .rulers = .of(&.{80}) } },
    };
    const base: Settings = .{ .tab_width = 2 };
    const go = forLanguage(base, &langs, "go");
    try t.expectEqual(@as(u8, 8), go.tab_width);
    try t.expect(!go.insert_spaces);
    const md = forLanguage(base, &langs, "markdown");
    try t.expectEqual(@as(u8, 2), md.tab_width);
    try t.expect(!md.soft_wrap);
    try t.expectEqualSlices(u16, &.{80}, md.rulers.slice());
    try t.expectEqual(base, forLanguage(base, &langs, null));
}

test "editorconfig settings lay over the configured ones" {
    var s: Settings = .{};
    s.applyEditorConfig(.{ .indent_style = .tab, .indent_size = 8, .tab_width = 8, .end_of_line = .crlf, .charset = .utf_8_bom, .insert_final_newline = true });
    try t.expect(!s.insert_spaces);
    try t.expectEqual(@as(u8, 8), s.tab_width);
    try t.expectEqual(LineEnding.crlf, s.end_of_line.?);
    try t.expect(s.bom.?);
    try t.expect(s.insert_final_newline);
    var sp: Settings = .{};
    sp.applyEditorConfig(.{ .indent_style = .space, .indent_size = 2, .tab_width = 8 });
    try t.expect(sp.insert_spaces);
    try t.expectEqual(@as(u8, 2), sp.tab_width);
}

test "decoding drops a byte order mark and uniform CRLF, and encoding puts them back" {
    const gpa = t.allocator;
    const d = decode(gpa, "\xEF\xBB\xBFa\r\nb\r\n");
    defer gpa.free(d.text);
    try t.expectEqualStrings("a\nb\n", d.text);
    try t.expect(d.encoding.bom);
    try t.expectEqual(LineEnding.crlf, d.encoding.end_of_line);
    const e = encode(gpa, "a\nb\nc", d.encoding);
    defer gpa.free(e);
    try t.expectEqualStrings("\xEF\xBB\xBFa\r\nb\r\nc", e);

    // Mixed endings take the first line's, and a lone `\r` ends a line as the buffer has it.
    const mixed = decode(gpa, "a\r\nb\nc\rd");
    defer gpa.free(mixed.text);
    try t.expectEqualStrings("a\nb\nc\nd", mixed.text);
    try t.expectEqual(LineEnding.crlf, mixed.encoding.end_of_line);
    const lf = decode(gpa, "a\nb\r\n");
    defer gpa.free(lf.text);
    try t.expectEqual(LineEnding.lf, lf.encoding.end_of_line);
    const kept = encode(gpa, "a\r\nb\n", .{ .end_of_line = .crlf });
    defer gpa.free(kept);
    try t.expectEqualStrings("a\r\nb\r\n", kept);
}

test "a save trims trailing whitespace and adds the final newline" {
    const gpa = t.allocator;
    const all: Settings = .{ .insert_final_newline = true, .trim_trailing_whitespace = true };
    inline for (.{ .{ "a  \n", Settings{} }, .{ "a\n", all }, .{ "", all } }) |case| {
        const none = saveCleanup(gpa, case[0], case[1]);
        defer gpa.free(none);
        try t.expectEqual(0, none.len);
    }
    const both = saveCleanup(gpa, "a \t\nb  \r\n  c", all);
    defer gpa.free(both);
    try t.expectEqualDeep(Cleanup{ .row = 0, .start = 1, .end = 3, .text = "" }, both[0]);
    try t.expectEqualDeep(Cleanup{ .row = 1, .start = 1, .end = 3, .text = "" }, both[1]);
    try t.expectEqual(@as(u32, 2), both[2].row);
    try t.expectEqual(@as(u32, 3), both[2].start);
    try t.expectEqualStrings("\n", both[2].text);
    try t.expectEqual(3, both.len);
    const nl = saveCleanup(gpa, "a ", .{ .insert_final_newline = true });
    defer gpa.free(nl);
    try t.expectEqual(1, nl.len);
    try t.expectEqual(@as(u32, 2), nl[0].start);
}
