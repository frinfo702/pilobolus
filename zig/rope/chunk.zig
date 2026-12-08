//! Ported from zed-industries/zed@344bcda06a42124147911e689684d48a8853ef6b,
//! `crates/rope/src/chunk.rs` (vendored here as `crates/rope`). GPL-3.0-or-later.
//!
//! A chunk is up to `max_base` bytes of UTF-8 with four bitmaps over its bytes (character
//! starts, UTF-16 code units, newlines, tabs), so that counting and converting positions
//! inside it is a few bit operations.

const std = @import("std");
const builtin = @import("builtin");
const grapheme = @import("../unicode/grapheme.zig");
const st = @import("../sum_tree/sum_tree.zig");
const types = @import("types.zig");
const Point = types.Point;
const PointUtf16 = types.PointUtf16;
const OffsetUtf16 = types.OffsetUtf16;
const TextSummary = types.TextSummary;
const Bias = st.Bias;

const log = std.log.scoped(.rope);

/// Small in tests, as upstream, so that ropes there span many chunks; full size in the
/// shipping build and the tests that compare with the Rust code (see `build.zig`).
pub const Bitmap = if (builtin.is_test and @import("build_options").small_sizes) u16 else u128;
const bits = @bitSizeOf(Bitmap);
pub const max_base: usize = bits;
pub const min_base: usize = max_base / 2;

pub fn isUtf8CharBoundary(b: u8) bool {
    return @as(i8, @bitCast(b)) >= -0x40;
}

/// `text.is_char_boundary(i)` for a string: false past the end.
pub fn isCharBoundaryStr(text: []const u8, i: usize) bool {
    if (i == 0 or i == text.len) return true;
    return i < text.len and isUtf8CharBoundary(text[i]);
}

/// Rust's `str::floor_char_boundary`.
pub fn floorCharBoundaryStr(text: []const u8, index: usize) usize {
    if (index >= text.len) return text.len;
    var i = index;
    while (!isCharBoundaryStr(text, i)) i -= 1;
    return i;
}

/// Rust's `str::ceil_char_boundary`.
pub fn ceilCharBoundaryStr(text: []const u8, index: usize) usize {
    if (index > text.len) return text.len;
    var i = index;
    while (!isCharBoundaryStr(text, i)) i += 1;
    return i;
}

/// `x << n`, or 0 once `n` reaches the width (Rust's `unbounded_shl`).
fn shl(x: Bitmap, n: usize) Bitmap {
    return if (n >= bits) 0 else x << @intCast(n);
}

/// `x >> n`, or 0 once `n` reaches the width (Rust's `unbounded_shr`).
fn shr(x: Bitmap, n: usize) Bitmap {
    return if (n >= bits) 0 else x >> @intCast(n);
}

/// The `n` low bits set (all of them once `n` reaches the width).
fn lowMask(n: usize) Bitmap {
    return shl(1, n) -% 1;
}

/// The `n` high bits set (all of them once `n` reaches the width).
fn highMask(n: usize) Bitmap {
    return ~shr(std.math.maxInt(Bitmap), n);
}

fn popCount(x: Bitmap) u32 {
    return @popCount(x);
}

fn clz(x: Bitmap) u32 {
    return @clz(x);
}

fn ctz(x: Bitmap) u32 {
    return @ctz(x);
}

fn debugPanic(comptime fmt: []const u8, args: anytype) void {
    if (std.debug.runtime_safety) std.debug.panic(fmt, args) else log.err(fmt, args);
}

pub const Chunk = struct {
    /// Bit i is set if byte i starts a UTF-8 character.
    chars: Bitmap = 0,
    /// The set bits count the UTF-16 code units of the text: bit i is set if byte i starts a
    /// character, and bit i+1 too if that character takes two code units.
    chars_utf16: Bitmap = 0,
    /// Bit i is set if byte i is a newline.
    newlines: Bitmap = 0,
    /// Bit i is set if byte i is a tab.
    tabs: Bitmap = 0,
    buf: [max_base]u8 = undefined,
    len: u8 = 0,

    pub const Summary = ChunkSummary;

    /// A chunk of `text`, at most `max_base` bytes of valid UTF-8.
    pub fn init(text_: []const u8) Chunk {
        std.debug.assert(text_.len <= max_base);
        var c: Chunk = .{ .len = @intCast(text_.len) };
        @memcpy(c.buf[0..text_.len], text_);
        var four_byte: Bitmap = 0;
        for (text_, 0..) |b, i| {
            const bit = shl(1, i);
            if (isUtf8CharBoundary(b)) c.chars |= bit;
            if (b == '\n') c.newlines |= bit;
            if (b == '\t') c.tabs |= bit;
            // The first byte of a 4-byte sequence: U+10000 or above, two UTF-16 code units.
            if (b >= 240) four_byte |= bit;
        }
        c.chars_utf16 = shl(four_byte, 1) | c.chars;
        return c;
    }

    pub fn text(c: *const Chunk) []const u8 {
        return c.buf[0..c.len];
    }

    pub fn pushStr(c: *Chunk, text_: []const u8) void {
        const other = Chunk.init(text_);
        c.append(other.asSlice());
    }

    pub fn prependStr(c: *Chunk, text_: []const u8) void {
        const other = Chunk.init(text_);
        c.prepend(other.asSlice());
    }

    pub fn append(c: *Chunk, s: ChunkSlice) void {
        if (s.isEmpty()) return;
        const base = c.len;
        std.debug.assert(base + s.text.len <= max_base);
        c.chars |= shl(s.chars, base);
        c.chars_utf16 |= shl(s.chars_utf16, base);
        c.newlines |= shl(s.newlines, base);
        c.tabs |= shl(s.tabs, base);
        @memcpy(c.buf[base..][0..s.text.len], s.text);
        c.len += @intCast(s.text.len);
    }

    pub fn prepend(c: *Chunk, s: ChunkSlice) void {
        if (s.isEmpty()) return;
        if (c.len == 0) {
            c.* = Chunk.init(s.text);
            return;
        }
        const shift = s.text.len;
        std.debug.assert(c.len + shift <= max_base);
        c.chars = s.chars | shl(c.chars, shift);
        c.chars_utf16 = s.chars_utf16 | shl(c.chars_utf16, shift);
        c.newlines = s.newlines | shl(c.newlines, shift);
        c.tabs = s.tabs | shl(c.tabs, shift);
        std.mem.copyBackwards(u8, c.buf[shift..][0..c.len], c.buf[0..c.len]);
        @memcpy(c.buf[0..shift], s.text);
        c.len += @intCast(shift);
    }

    pub fn asSlice(c: *const Chunk) ChunkSlice {
        return .{ .chars = c.chars, .chars_utf16 = c.chars_utf16, .newlines = c.newlines, .tabs = c.tabs, .text = c.text() };
    }

    pub fn slice(c: *const Chunk, start: usize, end: usize) ChunkSlice {
        return c.asSlice().slice(start, end);
    }

    pub fn isCharBoundary(c: *const Chunk, offset: usize) bool {
        return shl(1, offset) & c.chars != 0 or offset == c.len;
    }

    pub fn floorCharBoundary(c: *const Chunk, index: usize) usize {
        return floorCharBoundaryStr(c.text(), index);
    }

    /// Whether `offset` is a character boundary. When it is not, panics if `panic` is set or
    /// runtime safety is on, and otherwise logs an error and returns false.
    pub fn assertCharBoundary(c: *const Chunk, comptime panic: bool, offset: usize) bool {
        if (c.isCharBoundary(offset)) return true;
        if (panic or std.debug.runtime_safety) panicCharBoundary(c.text(), offset);
        logCharBoundary(c.text(), offset);
        return false;
    }

    /// Rust's `Item::summary`.
    pub fn summary(c: *const Chunk) ChunkSummary {
        return .{ .text = c.asSlice().textSummary() };
    }
};

pub const ChunkSummary = struct {
    text: TextSummary = .{},

    pub fn zero() ChunkSummary {
        return .{};
    }

    pub fn addSummary(s: *ChunkSummary, other: *const ChunkSummary) void {
        s.text.addAssign(&other.text);
    }

    pub fn eql(a: ChunkSummary, b: ChunkSummary) bool {
        return a.text.eql(b.text);
    }
};

/// A borrowed part of a chunk, with its bitmaps shifted to start at its first byte.
pub const ChunkSlice = struct {
    chars: Bitmap = 0,
    chars_utf16: Bitmap = 0,
    newlines: Bitmap = 0,
    tabs: Bitmap = 0,
    text: []const u8 = "",

    pub fn toChunk(s: ChunkSlice) Chunk {
        var c: Chunk = .{ .chars = s.chars, .chars_utf16 = s.chars_utf16, .newlines = s.newlines, .tabs = s.tabs, .len = @intCast(s.text.len) };
        @memcpy(c.buf[0..s.text.len], s.text);
        return c;
    }

    pub fn isEmpty(s: ChunkSlice) bool {
        return s.text.len == 0;
    }

    pub fn isCharBoundary(s: ChunkSlice, offset: usize) bool {
        return shl(1, offset) & s.chars != 0 or offset == s.text.len;
    }

    pub fn splitAt(s: ChunkSlice, mid: usize) struct { ChunkSlice, ChunkSlice } {
        if (mid == max_base) return .{ s, .{} };
        const mask = lowMask(mid);
        return .{
            .{ .chars = s.chars & mask, .chars_utf16 = s.chars_utf16 & mask, .newlines = s.newlines & mask, .tabs = s.tabs & mask, .text = s.text[0..mid] },
            .{ .chars = shr(s.chars, mid), .chars_utf16 = shr(s.chars_utf16, mid), .newlines = shr(s.newlines, mid), .tabs = shr(s.tabs, mid), .text = s.text[mid..] },
        };
    }

    /// The bytes `start..end`. An end inside a character logs an error and moves to the
    /// character's start; a start inside one, to its end.
    pub fn slice(s: ChunkSlice, start_in: usize, end_in: usize) ChunkSlice {
        if (start_in == max_base) return .{};
        var start = start_in;
        var end = end_in;
        if (!s.assertCharBoundary(false, start)) start = ceilCharBoundaryStr(s.text, start);
        if (!s.assertCharBoundary(false, end)) {
            end = if (end < start) start else floorCharBoundaryStr(s.text, end);
        }
        const mask = lowMask(end);
        return .{
            .chars = shr(s.chars & mask, start),
            .chars_utf16 = shr(s.chars_utf16 & mask, start),
            .newlines = shr(s.newlines & mask, start),
            .tabs = shr(s.tabs & mask, start),
            .text = s.text[start..end],
        };
    }

    pub fn textSummary(s: ChunkSlice) TextSummary {
        var chars: usize = 0;
        const longest = s.longestRow(&chars);
        return .{
            .len = s.len(),
            .chars = chars,
            .len_utf16 = s.lenUtf16(),
            .lines = s.lines(),
            .first_line_chars = s.firstLineChars(),
            .last_line_chars = s.lastLineChars(),
            .last_line_len_utf16 = s.lastLineLenUtf16(),
            .longest_row = longest.row,
            .longest_row_chars = longest.chars,
        };
    }

    /// The length in bytes.
    pub fn len(s: ChunkSlice) usize {
        return s.text.len;
    }

    /// The length in UTF-16 code units.
    pub fn lenUtf16(s: ChunkSlice) OffsetUtf16 {
        return .init(popCount(s.chars_utf16));
    }

    /// The number of lines and the length of the last.
    pub fn lines(s: ChunkSlice) Point {
        return .init(popCount(s.newlines), clz(s.newlines) - @as(u32, @intCast(bits - s.text.len)));
    }

    pub fn firstLineChars(s: ChunkSlice) u32 {
        return popCount(s.chars & lowMask(ctz(s.newlines)));
    }

    pub fn lastLineChars(s: ChunkSlice) u32 {
        return popCount(s.chars & highMask(clz(s.newlines)));
    }

    pub fn lastLineLenUtf16(s: ChunkSlice) u32 {
        return popCount(s.chars_utf16 & highMask(clz(s.newlines)));
    }

    /// The first longest row and its length in characters. Sets `total_chars` to the number
    /// of characters in the slice.
    pub fn longestRow(s: ChunkSlice, total_chars: *usize) struct { row: u32, chars: u32 } {
        var chars = s.chars;
        var newlines = s.newlines;
        total_chars.* = 0;
        var row: u32 = 0;
        var longest_row: u32 = 0;
        var longest_row_chars: u32 = 0;
        while (newlines > 0) {
            const newline_ix = ctz(newlines);
            const row_chars = popCount(chars & lowMask(newline_ix));
            total_chars.* += row_chars;
            if (row_chars > longest_row_chars) {
                longest_row = row;
                longest_row_chars = row_chars;
            }
            newlines = shr(newlines, newline_ix + 1);
            chars = shr(chars, newline_ix + 1);
            row += 1;
            total_chars.* += 1;
        }
        const row_chars = popCount(chars);
        total_chars.* += row_chars;
        if (row_chars > longest_row_chars) return .{ .row = row, .chars = row_chars };
        return .{ .row = longest_row, .chars = longest_row_chars };
    }

    pub fn offsetToPoint(s: ChunkSlice, offset: usize) Point {
        const nl = s.newlines & lowMask(offset);
        const newline_ix = bits - clz(nl);
        return .init(popCount(nl), @intCast(offset - newline_ix));
    }

    pub fn pointToOffset(s: ChunkSlice, point: Point) usize {
        if (point.row > s.lines().row) {
            debugPanic("point {f} extends beyond rows for string \"{s}\"", .{ point, s.text });
            return s.len();
        }
        const row = s.offsetRangeForRow(point.row);
        if (point.column > row.end - row.start) {
            debugPanic("point {f} extends beyond row for string \"{s}\"", .{ point, s.text });
            return row.end;
        }
        return row.start + point.column;
    }

    pub fn assertCharBoundary(s: ChunkSlice, comptime panic: bool, offset: usize) bool {
        if (s.isCharBoundary(offset)) return true;
        if (panic) panicCharBoundary(s.text, offset);
        logCharBoundary(s.text, offset);
        return false;
    }

    pub fn floorCharBoundary(s: ChunkSlice, index: usize) usize {
        return floorCharBoundaryStr(s.text, index);
    }

    pub fn pointToOffsetUtf16(s: ChunkSlice, point: Point) OffsetUtf16 {
        if (point.row > s.lines().row) {
            debugPanic("point {f} extends beyond rows for string \"{s}\"", .{ point, s.text });
            return s.lenUtf16();
        }
        return s.offsetToOffsetUtf16(s.pointToOffset(point));
    }

    pub fn offsetToOffsetUtf16(s: ChunkSlice, offset: usize) OffsetUtf16 {
        return .init(popCount(s.chars_utf16 & lowMask(offset)));
    }

    pub fn offsetUtf16ToOffset(s: ChunkSlice, target: OffsetUtf16) usize {
        if (target.value == 0) return 0;
        const ix = nthSetBit(s.chars_utf16, target.value) + 1;
        if (ix == max_base) return max_base;
        return ix + @min(ctz(shr(s.chars_utf16, ix)), s.text.len - ix);
    }

    pub fn offsetToPointUtf16(s: ChunkSlice, offset: usize) PointUtf16 {
        const mask = lowMask(offset);
        const nl = s.newlines & mask;
        const newline_ix = bits - clz(nl);
        const column = if (newline_ix == max_base) 0 else popCount(shr(s.chars_utf16 & mask, newline_ix));
        return .init(popCount(nl), column);
    }

    pub fn pointToPointUtf16(s: ChunkSlice, point: Point) PointUtf16 {
        return s.offsetToPointUtf16(s.pointToOffset(point));
    }

    /// The offset of `point`. With `clip`, a point past its row or inside a character
    /// clips quietly; without it, that is a bug (a panic with runtime safety on).
    pub fn pointUtf16ToOffset(s: ChunkSlice, point: PointUtf16, clip: bool) usize {
        if (point.row > s.lines().row) {
            if (!clip) debugPanic("point {f} is beyond this chunk's extent \"{s}\"", .{ point, s.text });
            return s.len();
        }
        const row = s.offsetRangeForRow(point.row);
        const line = s.slice(row.start, row.end);
        if (point.column > line.lastLineLenUtf16()) {
            if (!clip) debugPanic("point {f} is beyond the end of the line in chunk \"{s}\"", .{ point, s.text });
            return row.end;
        }
        var offset = row.start;
        if (point.column > 0) {
            offset += line.offsetUtf16ToOffset(.init(point.column));
            if (!isCharBoundaryStr(s.text, offset)) {
                offset -= 1;
                while (!isCharBoundaryStr(s.text, offset)) offset -= 1;
                if (!clip) debugPanic("point {f} is within character in chunk \"{s}\"", .{ point, s.text });
            }
        }
        return offset;
    }

    /// `point` may be past its row or inside a character, and is clipped to the left.
    pub fn unclippedPointUtf16ToPoint(s: ChunkSlice, point: PointUtf16) Point {
        const max_point = s.lines();
        if (point.row > max_point.row) return max_point;
        const row = s.offsetRangeForRow(point.row);
        const line = s.slice(row.start, row.end);
        if (point.column == 0) return .init(point.row, 0);
        if (point.column >= line.lenUtf16().value) return .init(point.row, @intCast(line.len()));
        var column = line.offsetUtf16ToOffset(.init(point.column));
        while (!isCharBoundaryStr(line.text, column)) column -= 1;
        return .init(point.row, @intCast(column));
    }

    /// The nearest grapheme cluster boundary to `point` on its row, in the direction of `bias`.
    /// Clusters are found within this slice alone, as upstream does: one that straddles two
    /// chunks clips at the chunk boundary.
    pub fn clipPoint(s: ChunkSlice, point: Point, bias: Bias) Point {
        const max_point = s.lines();
        if (point.row > max_point.row) return max_point;
        const row = s.offsetRangeForRow(point.row);
        const line = s.slice(row.start, row.end);
        if (point.column == 0) return point;
        if (point.column >= line.len()) return .init(point.row, @intCast(line.len()));
        var column: usize = point.column;
        const bytes = line.text;
        if (bytes[column - 1] < 128 and bytes[column] < 128) return .init(point.row, @intCast(column));
        while (!(line.isCharBoundary(column) and grapheme.isBoundary(bytes, column))) {
            switch (bias) {
                .left => column -= 1,
                .right => column += 1,
            }
        }
        return .init(point.row, @intCast(column));
    }

    pub fn clipPointUtf16(s: ChunkSlice, point: PointUtf16, bias: Bias) PointUtf16 {
        const max_point = s.lines();
        if (point.row > max_point.row) return .init(max_point.row, s.lastLineLenUtf16());
        const row = s.offsetRangeForRow(point.row);
        const line = s.slice(row.start, row.end);
        const column = line.clipOffsetUtf16(.init(point.column), bias);
        return .init(point.row, @intCast(column.value));
    }

    pub fn clipOffsetUtf16(s: ChunkSlice, target: OffsetUtf16, bias: Bias) OffsetUtf16 {
        if (target.value == 0) return .zero;
        if (target.value >= s.lenUtf16().value) return s.lenUtf16();
        var offset = s.offsetUtf16ToOffset(target);
        while (!isCharBoundaryStr(s.text, offset)) {
            switch (bias) {
                .left => offset -= 1,
                .right => offset += 1,
            }
        }
        return s.offsetToOffsetUtf16(offset);
    }

    fn offsetRangeForRow(s: ChunkSlice, row: u32) struct { start: usize, end: usize } {
        const row_start: usize = if (row > 0) nthSetBit(s.newlines, row) + 1 else 0;
        const row_len: usize = if (row_start == max_base) 0 else @min(ctz(shr(s.newlines, row_start)), s.text.len - row_start);
        return .{ .start = row_start, .end = row_start + row_len };
    }

    /// The tabs (Rust's `ChunkSlice::tabs`).
    pub fn tabPositions(s: ChunkSlice) Tabs {
        return .{ .tabs = s.tabs, .chars = s.chars };
    }
};

pub const TabPosition = struct {
    byte_offset: usize,
    char_offset: usize,
};

/// The tabs of a chunk slice, in order.
pub const Tabs = struct {
    tabs: Bitmap,
    chars: Bitmap,

    pub fn next(t: *Tabs) ?TabPosition {
        if (t.tabs == 0) return null;
        const tab_offset = ctz(t.tabs);
        const char_offset = popCount(t.chars & lowMask(tab_offset));
        // Tabs are one byte, so the tab's offset is its byte offset.
        t.tabs ^= shl(1, tab_offset);
        return .{ .byte_offset = tab_offset, .char_offset = char_offset };
    }
};

/// The index of the `n`th (from 1) set bit of `v`.
pub fn nthSetBit(v_in: Bitmap, n: usize) usize {
    const v: u128 = v_in;
    const low: u64 = @truncate(v);
    const high: u64 = @truncate(v >> 64);
    const low_count = @popCount(low);
    if (n > low_count) return 64 + nthSetBitU64(high, n - low_count);
    return nthSetBitU64(low, n);
}

fn nthSetBitU64(v_in: u64, n_in: usize) usize {
    const max = std.math.maxInt(u64);
    const v = @bitReverse(v_in);
    var n: u64 = n_in;
    var s: u64 = 64;

    // Parallel bit count intermediates
    const a = v - ((v >> 1) & (max / 3));
    const b = (a & (max / 5)) + ((a >> 2) & (max / 5));
    const c = (b + (b >> 4)) & (max / 0x11);
    const d = (c + (c >> 8)) & (max / 0x101);

    // Branchless select
    var t = (d >> 32) + (d >> 48);
    s -= ((t -% n) & 256) >> 3;
    n -= t & ((t -% n) >> 8);

    t = (d >> @intCast(s - 16)) & 0xff;
    s -= ((t -% n) & 256) >> 4;
    n -= t & ((t -% n) >> 8);

    t = (c >> @intCast(s - 8)) & 0xf;
    s -= ((t -% n) & 256) >> 5;
    n -= t & ((t -% n) >> 8);

    t = (b >> @intCast(s - 4)) & 0x7;
    s -= ((t -% n) & 256) >> 6;
    n -= t & ((t -% n) >> 8);

    t = (a >> @intCast(s - 2)) & 0x3;
    s -= ((t -% n) & 256) >> 7;
    n -= t & ((t -% n) >> 8);

    t = (v >> @intCast(s - 1)) & 0x1;
    s -= ((t -% n) & 256) >> 8;

    return @intCast(65 - s - 1);
}

fn panicCharBoundary(text: []const u8, offset: usize) noreturn {
    @branchHint(.cold);
    if (offset > text.len) std.debug.panic("byte index {d} is out of bounds of \"{s}\" (length: {d})", .{ offset, text, text.len });
    const start = floorCharBoundaryStr(text, offset);
    const len = std.unicode.utf8ByteSequenceLength(text[start]) catch 1;
    std.debug.panic("byte index {d} is not a char boundary; it is inside \"{s}\" (bytes {d}..{d})", .{ offset, text[start..][0..len], start, start + len });
}

fn logCharBoundary(text: []const u8, offset: usize) void {
    @branchHint(.cold);
    if (offset >= text.len) {
        log.err("byte index {d} is out of bounds of \"{s}\" (length: {d})", .{ offset, text, text.len });
        return;
    }
    const start = floorCharBoundaryStr(text, offset);
    const len = std.unicode.utf8ByteSequenceLength(text[start]) catch 1;
    log.err("byte index {d} is not a char boundary; it is inside \"{s}\" (bytes {d}..{d})", .{ offset, text[start..][0..len], start, start + len });
}
