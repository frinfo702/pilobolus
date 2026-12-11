//! What goes over a language server's pipes: `Content-Length` framed JSON-RPC, file URIs and
//! position encodings. Port of `crates/editor_lsp/src/wire.rs`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;
const Value = std.json.Value;
const rope_mod = @import("../rope/rope.zig");
const Rope = rope_mod.Rope;
const Point = rope_mod.Point;
const PointUtf16 = rope_mod.PointUtf16;

/// Largest message accepted from a server (a whole-workspace symbol list can be big).
const max_message = 256 << 20;

pub const ReadError = error{
    /// The stream ended inside a message.
    Truncated,
    MalformedHeader,
    BadContentLength,
    MessageTooLarge,
    /// The body is not JSON.
    NotJson,
} || Reader.Error || Reader.DelimiterError || Allocator.Error;

/// `err` in words, for the message saying a server's stream broke. Rust's texts, except that
/// it also names the size of a message too large, and says "failed to fill whole buffer" for a
/// body cut short.
pub fn describe(err: ReadError) []const u8 {
    return switch (err) {
        error.Truncated => "end of stream inside a message",
        error.MalformedHeader => "malformed header",
        error.BadContentLength => "bad Content-Length",
        error.MessageTooLarge => "message is too large",
        error.NotJson => "message is not JSON",
        else => |e| @errorName(e),
    };
}

/// Reads one message; null at a clean end of stream. The value lives in the result's arena.
pub fn readMessage(r: *Reader, gpa: Allocator) ReadError!?std.json.Parsed(Value) {
    var length: ?usize = null;
    while (true) {
        const raw = try r.takeDelimiter('\n') orelse {
            if (length == null) return null;
            return error.Truncated;
        };
        const line = std.mem.trimEnd(u8, raw, "\r\n");
        if (line.len == 0) {
            if (length != null) break;
            continue;
        }
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.MalformedHeader;
        if (std.ascii.eqlIgnoreCase(line[0..colon], "content-length")) {
            const n = std.fmt.parseInt(usize, std.mem.trim(u8, line[colon + 1 ..], " \t"), 10) catch return error.BadContentLength;
            if (n > max_message) return error.MessageTooLarge;
            length = n;
        }
    }
    // The body goes in the result's arena: parsed strings may point into it.
    const arena = try gpa.create(std.heap.ArenaAllocator);
    arena.* = .init(gpa);
    errdefer {
        arena.deinit();
        gpa.destroy(arena);
    }
    const body = try arena.allocator().alloc(u8, length.?);
    r.readSliceAll(body) catch |e| return switch (e) {
        error.EndOfStream => error.Truncated,
        else => |other| other,
    };
    const value = std.json.parseFromSliceLeaky(Value, arena.allocator(), body, .{}) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.NotJson,
    };
    return .{ .arena = arena, .value = value };
}

/// Writes one message and flushes.
pub fn writeMessage(w: *Writer, gpa: Allocator, msg: anytype) Writer.Error!void {
    var body: Writer.Allocating = .init(gpa);
    defer body.deinit();
    std.json.Stringify.value(msg, .{}, &body.writer) catch return error.WriteFailed;
    try w.print("Content-Length: {d}\r\n\r\n", .{body.written().len});
    try w.writeAll(body.written());
    try w.flush();
}

/// The `file://` URI of an absolute path.
pub fn pathToUri(gpa: Allocator, path: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "file://");
    for (path) |b| {
        if (std.ascii.isAlphanumeric(b) or std.mem.indexOfScalar(u8, "/-_.~", b) != null) {
            try out.append(gpa, b);
        } else try out.print(gpa, "%{X:0>2}", .{b});
    }
    return out.toOwnedSlice(gpa);
}

/// The path of a `file://` URI; null for another scheme, a bad escape, or a path that is not
/// UTF-8.
pub fn uriToPath(gpa: Allocator, uri: []const u8) Allocator.Error!?[]u8 {
    if (!std.mem.startsWith(u8, uri, "file://")) return null;
    var rest = uri["file://".len..];
    // `file://localhost/x` and `file:///x` both name `/x`.
    if (std.mem.startsWith(u8, rest, "localhost")) rest = rest["localhost".len..];
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < rest.len) {
        // As in Rust, an escape needs a byte after its two digits; a `%` near the end stays.
        if (rest[i] == '%' and i + 2 < rest.len) {
            const byte = hexByte(rest[i + 1 .. i + 3]) orelse {
                out.deinit(gpa);
                return null;
            };
            try out.append(gpa, byte);
            i += 3;
        } else {
            try out.append(gpa, rest[i]);
            i += 1;
        }
    }
    if (!std.unicode.utf8ValidateSlice(out.items)) {
        out.deinit(gpa);
        return null;
    }
    return try out.toOwnedSlice(gpa);
}

/// Two characters as `u8::from_str_radix(_, 16)` reads them: two hex digits, or `+` and one.
fn hexByte(s: []const u8) ?u8 {
    const lo = std.fmt.charToDigit(s[1], 16) catch return null;
    if (s[0] == '+') return lo;
    const hi = std.fmt.charToDigit(s[0], 16) catch return null;
    return hi * 16 + lo;
}

/// An LSP position.
pub const Position = struct { line: u32, character: u32 };

/// How a server counts columns (LSP 3.17 `positionEncoding`).
pub const Encoding = enum {
    utf8,
    utf16,

    pub fn fromName(name: ?[]const u8) Encoding {
        const n = name orelse return .utf16;
        return if (std.mem.eql(u8, n, "utf-8")) .utf8 else .utf16;
    }

    /// The LSP position of byte point `p` of `rope`.
    pub fn toLsp(e: Encoding, rope: *const Rope, p: Point) Position {
        const clamped = clampPoint(rope, p);
        return .{
            .line = clamped.row,
            .character = switch (e) {
                .utf8 => clamped.column,
                .utf16 => rope.pointToPointUtf16(clamped).column,
            },
        };
    }

    /// The byte point of LSP position `pos` (`{"line", "character"}`) in `rope`, clamped to
    /// the text; null when `pos` is not a position.
    pub fn fromLsp(e: Encoding, rope: *const Rope, pos: Value) ?Point {
        if (pos != .object) return null;
        const line = std.math.cast(u32, asU64(pos.object.get("line") orelse return null) orelse return null) orelse return null;
        const character = std.math.cast(u32, asU64(pos.object.get("character") orelse return null) orelse return null) orelse std.math.maxInt(u32);
        return e.pointOf(rope, .{ .line = line, .character = character });
    }

    /// The byte point of `pos` in `rope`, clamped to the text.
    pub fn pointOf(e: Encoding, rope: *const Rope, pos: Position) Point {
        const max = rope.maxPoint();
        if (pos.line > max.row) return max;
        return switch (e) {
            .utf8 => clampPoint(rope, .init(pos.line, pos.character)),
            .utf16 => rope.unclippedPointUtf16ToPoint(.init(pos.line, pos.character)),
        };
    }
};

/// A JSON number as `serde_json::Value::as_u64` reads it: non-negative integers only.
fn asU64(v: Value) ?u64 {
    return switch (v) {
        .integer => |n| std.math.cast(u64, n),
        .number_string => |s| std.fmt.parseInt(u64, s, 10) catch null,
        else => null,
    };
}

/// `p` moved into the text and back onto a char boundary. (`Rope.clipPoint` would move it to
/// a grapheme boundary, but LSP positions may fall inside a grapheme.)
fn clampPoint(rope: *const Rope, p: Point) Point {
    const max = rope.maxPoint();
    if (p.row > max.row) return max;
    const len = rope.lineLen(p.row);
    if (p.column >= len) return .init(p.row, len);
    // Step back over continuation bytes: at most three, as the text is UTF-8.
    const at = rope.pointToOffset(.init(p.row, p.column));
    const from = at - @min(p.column, 3);
    var buf: [4]u8 = undefined;
    var n: usize = 0;
    var bytes = rope.bytesInRange(from, at + 1);
    while (bytes.next()) |chunk| for (chunk) |b| {
        buf[n] = b;
        n += 1;
    };
    var column = p.column;
    var i = n - 1;
    while (i > 0 and buf[i] & 0xC0 == 0x80) : (i -= 1) column -= 1;
    return .init(p.row, column);
}

const t = std.testing;

test "frames round trip" {
    const gpa = t.allocator;
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    const msg = .{ .jsonrpc = "2.0", .id = 1, .result = "é" };
    try writeMessage(&out.writer, gpa, msg);
    try writeMessage(&out.writer, gpa, msg);
    try t.expectEqualStrings("Content-Length: 38\r\n\r\n{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"é\"}", out.written()[0 .. out.written().len / 2]);
    var r: Reader = .fixed(out.written());
    for (0..2) |_| {
        const got = (try readMessage(&r, gpa)).?;
        defer got.deinit();
        try t.expectEqualStrings("é", got.value.object.get("result").?.string);
    }
    try t.expectEqual(null, try readMessage(&r, gpa));

    var extra: Reader = .fixed("Content-Type: x\r\ncontent-length: 2\r\n\r\n{}");
    const got = (try readMessage(&extra, gpa)).?;
    defer got.deinit();
    try t.expectEqual(0, got.value.object.count());
}

test "bad frames are errors" {
    const gpa = t.allocator;
    const cases = [_]struct { []const u8, ReadError }{
        .{ "Content-Length: 5\r\n", error.Truncated },
        .{ "Content-Length: 5\r\n\r\n{}", error.Truncated },
        .{ "no colon\r\n\r\n", error.MalformedHeader },
        .{ "Content-Length: x\r\n\r\n", error.BadContentLength },
        .{ "Content-Length: 268435457\r\n\r\n", error.MessageTooLarge },
        .{ "Content-Length: 2\r\n\r\n{]", error.NotJson },
    };
    for (cases) |c| {
        var r: Reader = .fixed(c[0]);
        try t.expectError(c[1], readMessage(&r, gpa));
    }
    try t.expectEqualStrings("malformed header", describe(error.MalformedHeader));
    // Blank lines before the headers are skipped.
    var r: Reader = .fixed("\r\n\r\nContent-Length: 1\r\n\r\n7");
    const got = (try readMessage(&r, gpa)).?;
    defer got.deinit();
    try t.expectEqual(7, got.value.integer);
}

test "uris round trip" {
    const gpa = t.allocator;
    const uri = try pathToUri(gpa, "/tmp/a b/ü#.rs");
    defer gpa.free(uri);
    try t.expectEqualStrings("file:///tmp/a%20b/%C3%BC%23.rs", uri);
    const back = (try uriToPath(gpa, uri)).?;
    defer gpa.free(back);
    try t.expectEqualStrings("/tmp/a b/ü#.rs", back);
    const short = (try uriToPath(gpa, "file:///x%2")).?;
    defer gpa.free(short);
    try t.expectEqualStrings("/x%2", short);
    const host = (try uriToPath(gpa, "file://localhost/y")).?;
    defer gpa.free(host);
    try t.expectEqualStrings("/y", host);
    try t.expectEqual(null, try uriToPath(gpa, "http://x"));
    try t.expectEqual(null, try uriToPath(gpa, "file:///%zz/"));
    try t.expectEqual(null, try uriToPath(gpa, "file:///%FF/"));
    try t.expectEqual(null, try uriToPath(gpa, "file:///%-1/"));
    const plus = (try uriToPath(gpa, "file:///%+A/")).?;
    defer gpa.free(plus);
    try t.expectEqualStrings("/\n/", plus);
}

fn positionValue(line: i64, character: i64) Value {
    var map: std.json.ObjectMap = .empty;
    map.put(t.allocator, "line", .{ .integer = line }) catch unreachable;
    map.put(t.allocator, "character", .{ .integer = character }) catch unreachable;
    return .{ .object = map };
}

fn fromLsp(e: Encoding, rope: *const Rope, line: i64, character: i64) ?Point {
    var v = positionValue(line, character);
    defer v.object.deinit(t.allocator);
    return e.fromLsp(rope, v);
}

test "positions convert between encodings" {
    const gpa = t.allocator;
    var rope: Rope = .fromSlice(gpa, "aé😀b\nx");
    defer rope.deinit(gpa);
    // `b` is at byte 7, UTF-16 unit 4.
    const p: Point = .init(0, 7);
    try t.expectEqual(Position{ .line = 0, .character = 4 }, Encoding.utf16.toLsp(&rope, p));
    try t.expectEqual(Position{ .line = 0, .character = 7 }, Encoding.utf8.toLsp(&rope, p));
    try t.expectEqual(p, fromLsp(.utf16, &rope, 0, 4));
    try t.expectEqual(p, fromLsp(.utf8, &rope, 0, 7));
    // Out of range clips.
    try t.expectEqual(Point.init(0, 8), fromLsp(.utf16, &rope, 0, 99));
    try t.expectEqual(Point.init(1, 1), fromLsp(.utf8, &rope, 7, 0));
    try t.expectEqual(Point.init(0, 8), fromLsp(.utf8, &rope, 0, 1 << 40));
    // Inside a char: back to its start (2 and 4 bytes long).
    try t.expectEqual(Point.init(0, 1), fromLsp(.utf8, &rope, 0, 2));
    try t.expectEqual(Point.init(0, 3), fromLsp(.utf8, &rope, 0, 6));
    try t.expectEqual(Position{ .line = 0, .character = 3 }, Encoding.utf8.toLsp(&rope, .init(0, 5)));
    // Not a position.
    try t.expectEqual(null, fromLsp(.utf8, &rope, -1, 0));
    try t.expectEqual(null, Encoding.utf8.fromLsp(&rope, .{ .integer = 3 }));
    // Inside a grapheme (before a combining mark): kept.
    var combining: Rope = .fromSlice(gpa, "ẞ\u{301}x");
    defer combining.deinit(gpa);
    try t.expectEqual(Position{ .line = 0, .character = 3 }, Encoding.utf8.toLsp(&combining, .init(0, 3)));
    try t.expectEqual(Position{ .line = 0, .character = 1 }, Encoding.utf16.toLsp(&combining, .init(0, 3)));
    try t.expectEqual(Encoding.utf8, Encoding.fromName("utf-8"));
    try t.expectEqual(Encoding.utf16, Encoding.fromName("utf-32"));
    try t.expectEqual(Encoding.utf16, Encoding.fromName(null));
}
