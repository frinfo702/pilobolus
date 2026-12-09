//! Display width of grapheme clusters in terminal cells, and sanitizing them for display.
//!
//! The one definition of width that core, server and client share, so cursor columns never
//! drift between them. Port of `crates/editor_protocol/src/width.rs`.

const std = @import("std");
const grapheme = @import("../unicode/grapheme.zig");

/// Default tab stop interval.
pub const tab_width: u32 = 4;

const spaces: [16]u8 = @splat(' ');
const replacement = "\u{FFFD}";

/// Cells a tab at 0-based `col` advances to the next multiple of `tab_size`.
pub fn tabWidthAt(col: u32, tab_size: u32) u32 {
    const ts = @max(tab_size, 1);
    return ts - (col % ts);
}

/// Whether `cp` takes no cell of its own: combining marks, joiners, variation selectors,
/// bidi controls, emoji skin-tone modifiers.
pub fn isZeroWidthScalar(cp: u21) bool {
    return switch (cp) {
        0x00AD,
        0x0300...0x036F,
        0x1AB0...0x1AFF,
        0x1DC0...0x1DFF,
        0x200B...0x200F,
        0x202A...0x202E,
        0x2060...0x206F,
        0x20D0...0x20FF,
        0xFE00...0xFE0F,
        0xFE20...0xFE2F,
        0xFEFF,
        0x1F3FB...0x1F3FF,
        0xE0100...0xE01EF,
        => true,
        else => false,
    };
}

fn isEastAsianWide(cp: u21) bool {
    return switch (cp) {
        0x1100...0x115F,
        0x2329...0x232A,
        0x2E80...0x303E,
        0x3040...0x33BF,
        0x3400...0x4DBF,
        0x4E00...0xA4CF,
        0xA960...0xA97C,
        0xAC00...0xD7A3,
        0xF900...0xFAFF,
        0xFE10...0xFE19,
        0xFE30...0xFE6F,
        0xFF01...0xFF60,
        0xFFE0...0xFFE6,
        0x1B000...0x1B12F,
        0x1F200...0x1F251,
        0x20000...0x2FFFD,
        0x30000...0x3FFFD,
        => true,
        else => false,
    };
}

fn isEmojiPresentationDefault(cp: u21) bool {
    return switch (cp) {
        0x231A...0x231B,
        0x23E9...0x23F3,
        0x23F8...0x23FA,
        0x25FD...0x25FE,
        0x2614...0x2615,
        0x2648...0x2653,
        0x267F,
        0x2693,
        0x26A1,
        0x26AA...0x26AB,
        0x26BD...0x26BE,
        0x26C4...0x26C5,
        0x26CE,
        0x26D4,
        0x26EA,
        0x26F2...0x26F3,
        0x26F5,
        0x26FA,
        0x26FD,
        0x2705,
        0x270A...0x270B,
        0x2728,
        0x274C,
        0x274E,
        0x2753...0x2755,
        0x2757,
        0x2795...0x2797,
        0x27B0,
        0x27BF,
        0x2B1B...0x2B1C,
        0x2B50,
        0x2B55,
        0x1F004,
        0x1F0CF,
        0x1F18E,
        0x1F191...0x1F19A,
        0x1F201...0x1F251,
        0x1F300...0x1F9FF,
        0x1FA70...0x1FAFF,
        => true,
        else => false,
    };
}

/// General category Cc: C0 controls, DEL and C1 controls.
pub fn isControl(cp: u21) bool {
    return cp < 0x20 or (cp >= 0x7F and cp <= 0x9F);
}

/// Iterates the code points of a cluster, decoding invalid bytes as U+FFFD.
const CodePoints = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn next(it: *CodePoints) ?u21 {
        if (it.pos >= it.bytes.len) return null;
        const d = grapheme.decode(it.bytes[it.pos..]);
        it.pos += d.len;
        return d.cp;
    }
};

/// A cluster as the terminal should draw it: `text` borrows the cluster itself or a static
/// string, never allocated.
pub const Display = struct {
    text: []const u8,
    width: u8,
};

/// Sanitizes one extended grapheme cluster for drawing at 0-based `col`:
/// - a tab becomes spaces up to the next `tab_size` stop (at most 16);
/// - a line ending (`\n`, `\r`, `\r\n`) or the empty string takes no cells;
/// - a control character, or a cluster of zero-width code points only, becomes U+FFFD in
///   one cell, so no escape sequence reaches the terminal and every cluster on a line takes
///   at least one cell.
pub fn sanitize(cluster: []const u8, col: u32, tab_size: u32) Display {
    if (std.mem.eql(u8, cluster, "\t")) {
        const w: u8 = @intCast(@min(tabWidthAt(col, tab_size), spaces.len));
        return .{ .text = spaces[0..w], .width = w };
    }
    if (cluster.len == 0 or std.mem.eql(u8, cluster, "\n") or std.mem.eql(u8, cluster, "\r") or
        std.mem.eql(u8, cluster, "\r\n"))
    {
        return .{ .text = "", .width = 0 };
    }
    if (cluster.len == 1) {
        const b = cluster[0];
        if (b >= 0x20 and b <= 0x7E) return .{ .text = cluster, .width = 1 };
        return .{ .text = replacement, .width = 1 };
    }

    var it: CodePoints = .{ .bytes = cluster };
    const width = scalarsWidth(&.{}, &it) orelse return .{ .text = replacement, .width = 1 };
    return .{ .text = cluster, .width = width };
}

/// Cells `cluster` takes at 0-based `col` with `tab_size` tab stops.
pub fn clusterWidth(cluster: []const u8, col: u32, tab_size: u32) u32 {
    return sanitize(cluster, col, tab_size).width;
}

/// Cells the cluster of code points `cps` (an iterator with `next() ?u21`) takes at 0-based
/// `col`: the same as `clusterWidth` on their UTF-8, for clusters that are not contiguous in
/// memory, such as one that spans chunks of a rope.
pub fn codePointsWidth(cps: anytype, col: u32, tab_size: u32) u32 {
    const c0 = cps.next() orelse return 0;
    const c1 = cps.next() orelse return switch (c0) {
        '\t' => @min(tabWidthAt(col, tab_size), spaces.len),
        '\n', '\r' => 0,
        else => if (c0 < 0x80) 1 else scalarsWidth(&.{c0}, cps) orelse 1,
    };
    const c2 = cps.next();
    if (c0 == '\r' and c1 == '\n' and c2 == null) return 0;
    var first: [3]u21 = .{ c0, c1, undefined };
    var n: usize = 2;
    if (c2) |c| {
        first[2] = c;
        n = 3;
    }
    return scalarsWidth(first[0..n], cps) orelse 1;
}

/// The width of a cluster of several code points, or of one non-ASCII code point (`first`,
/// then the rest of `cps`), or null when it is drawn as U+FFFD (one cell): a control
/// character, or zero-width code points only.
fn scalarsWidth(first: []const u21, cps: anytype) ?u8 {
    var base: ?u21 = null;
    var variation16 = false;
    var variation15 = false;
    var regional = false;
    var i: usize = 0;
    while (true) : (i += 1) {
        const cp = if (i < first.len) first[i] else cps.next() orelse break;
        if (isControl(cp)) return null;
        if (base == null and !isZeroWidthScalar(cp)) base = cp;
        switch (cp) {
            0xFE0F => variation16 = true,
            0xFE0E => variation15 = true,
            0x1F1E6...0x1F1FF => regional = true,
            else => {},
        }
    }
    const b = base orelse return null;
    return if (variation16 or regional)
        2
    else if (variation15)
        (if (isEastAsianWide(b)) 2 else 1)
    else if (isEastAsianWide(b) or isEmojiPresentationDefault(b))
        2
    else
        1;
}

/// Cells `s` takes from column 0 with `tab_size` tab stops.
pub fn strWidth(s: []const u8, tab_size: u32) u32 {
    var col: u32 = 0;
    var it = grapheme.iterate(s);
    while (it.next()) |g| col +|= clusterWidth(g, col, tab_size);
    return col;
}

const testing = std.testing;
const testdata = @import("../testdata.zig");

fn jsonInt(comptime T: type, v: std.json.Value) T {
    return @intCast(v.integer);
}

test "every scalar alone matches the Rust widths" {
    var lines = testdata.lines(testdata.width);
    const first = lines.next().?;
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, first, .{});
    defer parsed.deinit();

    var checked: usize = 0;
    var buf: [4]u8 = undefined;
    for (parsed.value.object.get("scalars").?.array.items) |run| {
        const r = run.array.items;
        const lo = jsonInt(u21, r[0]);
        const hi = jsonInt(u21, r[1]);
        const want_width = jsonInt(u8, r[2]);
        const want_replaced = r[3].bool;
        var cp = lo;
        while (cp <= hi) : (cp += 1) {
            if (cp >= 0xD800 and cp <= 0xDFFF) continue;
            const n = try std.unicode.utf8Encode(cp, &buf);
            const d = sanitize(buf[0..n], 0, 4);
            const replaced = cp != 0xFFFD and std.mem.eql(u8, d.text, replacement);
            if (d.width != want_width or replaced != want_replaced) {
                std.debug.print("U+{X:0>4}: got width {d} replaced {}, want {d} {}\n", .{ cp, d.width, replaced, want_width, want_replaced });
                return error.TestUnexpectedResult;
            }
            checked += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0x110000 - 0x800), checked);
}

test "clusters of whole lines match the Rust rendering" {
    var lines = testdata.lines(testdata.width);
    _ = lines.next(); // scalars
    var cases: usize = 0;
    while (lines.next()) |line| {
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, line, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        const text = obj.get("line") orelse continue; // the gutter case
        const tab_size = jsonInt(u32, obj.get("tab_size").?);

        var it = grapheme.iterate(text.string);
        var col: u32 = 0;
        for (obj.get("clusters").?.array.items) |c| {
            const want = c.array.items;
            const g = it.next() orelse return error.TestUnexpectedResult;
            try testing.expectEqualStrings(want[0].string, g);
            try testing.expectEqual(jsonInt(u32, want[1]), col);
            const d = sanitize(g, col, tab_size);
            try testing.expectEqualStrings(want[2].string, d.text);
            try testing.expectEqual(jsonInt(u8, want[3]), d.width);
            col += d.width;
        }
        try testing.expectEqual(null, it.next());
        try testing.expectEqual(jsonInt(u32, obj.get("width").?), strWidth(text.string, tab_size));
        cases += 1;
    }
    try testing.expect(cases > 50);
}

test "codePointsWidth matches clusterWidth" {
    const Cps = struct {
        bytes: []const u8,
        pos: usize = 0,
        fn next(it: *@This()) ?u21 {
            if (it.pos >= it.bytes.len) return null;
            const d = grapheme.decode(it.bytes[it.pos..]);
            it.pos += d.len;
            return d.cp;
        }
    };
    const check = struct {
        fn f(cluster: []const u8, col: u32) !void {
            var cps: Cps = .{ .bytes = cluster };
            const got = codePointsWidth(&cps, col, 4);
            if (got != clusterWidth(cluster, col, 4)) {
                std.debug.print("{x} at {d}: {d}, want {d}\n", .{ cluster, col, got, clusterWidth(cluster, col, 4) });
                return error.TestUnexpectedResult;
            }
        }
    }.f;
    // Every scalar alone.
    var buf: [4]u8 = undefined;
    var cp: u21 = 0;
    while (cp <= 0x10FFFF) : (cp += 1) {
        if (cp >= 0xD800 and cp <= 0xDFFF) continue;
        try check(buf[0 .. std.unicode.utf8Encode(cp, &buf) catch unreachable], 0);
    }
    for ([_][]const u8{ "", "\t", "\n", "\r", "\r\n", "\r\n\n", "\t\u{301}", "\n\u{301}", "e\u{301}", "\u{301}\u{302}", "🇯🇵", "❤\u{FE0F}", "☺\u{FE0E}", "日\u{FE0E}", "👨\u{200D}👩\u{200D}👧", "a\x01" }) |c| {
        for (0..6) |col| try check(c, @intCast(col));
    }
    // Every cluster of the grapheme conformance test.
    var lines = std.mem.tokenizeScalar(u8, testdata.grapheme_break_test, '\n');
    while (lines.next()) |raw| {
        const line = raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len];
        var text: [128]u8 = undefined;
        var len: usize = 0;
        var tokens = std.mem.tokenizeAny(u8, line, " \t");
        while (tokens.next()) |tok| {
            if (std.mem.eql(u8, tok, "÷") or std.mem.eql(u8, tok, "×")) continue;
            const c = std.fmt.parseInt(u21, tok, 16) catch continue;
            len += std.unicode.utf8Encode(c, text[len..]) catch continue;
        }
        var it = grapheme.iterate(text[0..len]);
        while (it.next()) |g| try check(g, 3);
    }
}
