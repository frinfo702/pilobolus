//! The tests of upstream's `crates/rope/src/chunk.rs`, ported with their logic on Zig's PRNG.
//! GPL-3.0-or-later.

const std = @import("std");
const testing = std.testing;
const chunk = @import("chunk.zig");
const types = @import("types.zig");
const util = @import("test_util.zig");
const Chunk = chunk.Chunk;
const ChunkSlice = chunk.ChunkSlice;
const Bitmap = chunk.Bitmap;
const max_base = chunk.max_base;
const Point = types.Point;
const PointUtf16 = types.PointUtf16;
const OffsetUtf16 = types.OffsetUtf16;

fn rngFor(seed: u64) std.Random.DefaultPrng {
    return .init(seed);
}

test "random chunks" {
    const gpa = testing.allocator;
    for (0..100) |seed| {
        var prng = rngFor(seed);
        const rng = prng.random();
        const text = util.randomStringWithUtf8Len(gpa, rng, max_base);
        defer gpa.free(text);
        const c = Chunk.init(text);
        try verifyChunk(c.asSlice(), text);

        // The chars bitmap marks exactly the character starts.
        const offsets = util.charOffsets(gpa, text, false);
        defer gpa.free(offsets);
        var expected: Bitmap = 0;
        for (offsets) |i| expected |= @as(Bitmap, 1) << @intCast(i);
        try testing.expectEqual(expected, c.chars);

        for (0..10) |_| {
            var start = rng.uintAtMost(usize, c.len);
            var end = rng.intRangeAtMost(usize, start, c.len);
            while (!chunk.isCharBoundaryStr(text, start)) start -= 1;
            while (!chunk.isCharBoundaryStr(text, end)) end -= 1;
            try verifyChunk(c.slice(start, end), text[start..end]);
        }
    }
}

test "split chunk slice" {
    const gpa = testing.allocator;
    for (0..100) |seed| {
        var prng = rngFor(seed);
        const rng = prng.random();
        const text = util.randomStringWithUtf8Len(gpa, rng, max_base);
        defer gpa.free(text);
        const c = Chunk.init(text);
        const offsets = util.charOffsets(gpa, text, true);
        defer gpa.free(offsets);
        const offset = offsets[rng.uintLessThan(usize, offsets.len)];
        const a, const b = c.asSlice().splitAt(offset);
        try verifyChunk(a, text[0..offset]);
        try verifyChunk(b, text[offset..]);
    }
}

test "nth set bit" {
    for (0..1000) |seed| {
        var prng = rngFor(seed);
        const rng = prng.random();
        // A random subset of the bitmap's positions.
        var positions: [@bitSizeOf(Bitmap)]usize = undefined;
        for (&positions, 0..) |*p, i| p.* = i;
        rng.shuffle(usize, &positions);
        const set = positions[0..rng.uintAtMost(usize, positions.len)];
        std.mem.sort(usize, set, {}, std.sort.asc(usize));
        var n: Bitmap = 0;
        for (set) |i| n |= @as(Bitmap, 1) << @intCast(i);
        for (set, 1..) |position, ix| try testing.expectEqual(position, chunk.nthSetBit(n, ix));
    }
    // Past the 64-bit halves, as the full-size bitmap has them.
    const wide: u128 = (1 << 3) | (1 << 64) | (1 << 127);
    if (Bitmap == u128) {
        try testing.expectEqual(64, chunk.nthSetBit(wide, 2));
        try testing.expectEqual(127, chunk.nthSetBit(wide, 3));
    }
}

test "append random strings" {
    try appendOrPrepend(.append);
}

test "prepend random strings" {
    try appendOrPrepend(.prepend);
}

fn appendOrPrepend(comptime op: enum { append, prepend }) !void {
    const gpa = testing.allocator;
    for (0..1000) |seed| {
        var prng = rngFor(seed);
        const rng = prng.random();
        const len1 = rng.uintAtMost(usize, max_base);
        const len2 = rng.uintAtMost(usize, max_base) -| len1;
        const str1 = util.randomStringWithUtf8Len(gpa, rng, len1);
        defer gpa.free(str1);
        const str2 = util.randomStringWithUtf8Len(gpa, rng, len2);
        defer gpa.free(str2);
        var chunk1 = Chunk.init(str1);
        const chunk2 = Chunk.init(str2);
        const offsets = util.charOffsets(gpa, str2, true);
        defer gpa.free(offsets);
        const start_index = rng.uintLessThan(usize, offsets.len);
        const start = offsets[start_index];
        const end = offsets[rng.intRangeLessThan(usize, start_index, offsets.len)];
        const part = str2[start..end];
        const expected = switch (op) {
            .append => try std.mem.concat(gpa, u8, &.{ str1, part }),
            .prepend => try std.mem.concat(gpa, u8, &.{ part, str1 }),
        };
        defer gpa.free(expected);
        switch (op) {
            .append => chunk1.append(chunk2.slice(start, end)),
            .prepend => chunk1.prepend(chunk2.slice(start, end)),
        }
        try verifyChunk(chunk1.asSlice(), expected);
    }
}

test "point utf16 to offset clips to the correct absolute offset" {
    const c = Chunk.init("abc\nde");
    const s = c.asSlice();
    // Clipping on row 0, whose start is 0.
    try testing.expectEqual(3, s.pointUtf16ToOffset(.init(0, 99), true));
    // Clipping on row 1, which starts at byte 4 ("de" is bytes 4..6): 6, not 2.
    try testing.expectEqual(6, s.pointUtf16ToOffset(.init(1, 99), true));
}

/// Checks every conversion of `c` at every character against `text`, walked one character
/// at a time.
fn verifyChunk(c: ChunkSlice, text: []const u8) !void {
    var offset: usize = 0;
    var offset_utf16: OffsetUtf16 = .zero;
    var point: Point = .zero;
    var point_utf16: PointUtf16 = .zero;
    var expected_tabs: std.ArrayList(chunk.TabPosition) = .empty;
    defer expected_tabs.deinit(testing.allocator);

    try testing.expectEqual(Point.zero, c.offsetToPoint(0));

    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    var char_offset: usize = 0;
    while (it.nextCodepoint()) |ch| : (char_offset += 1) {
        const len8 = util.utf8Len(ch);
        const len16 = util.utf16Len(ch);
        try expectAt(c, offset, offset_utf16, point, point_utf16);
        for (1..len8) |i| {
            const inside: Point = .init(point.row, point.column + @as(u32, @intCast(i)));
            try testing.expectEqual(point, c.clipPoint(inside, .left));
            try testing.expectEqual(Point.init(point.row, point.column + @as(u32, @intCast(len8))), c.clipPoint(inside, .right));
        }
        for (1..len16) |i| {
            const inside: PointUtf16 = .init(point_utf16.row, point_utf16.column + @as(u32, @intCast(i)));
            try testing.expectEqual(point, c.unclippedPointUtf16ToPoint(inside));
            try testing.expectEqual(point_utf16, c.clipPointUtf16(inside, .left));
            try testing.expectEqual(PointUtf16.init(point_utf16.row, point_utf16.column + @as(u32, @intCast(len16))), c.clipPointUtf16(inside, .right));
            const inside_offset: OffsetUtf16 = .init(offset_utf16.value + i);
            try testing.expectEqual(offset_utf16, c.clipOffsetUtf16(inside_offset, .left));
            try testing.expectEqual(OffsetUtf16.init(offset_utf16.value + len16), c.clipOffsetUtf16(inside_offset, .right));
        }
        if (ch == '\n') {
            point = .init(point.row + 1, 0);
            point_utf16 = .init(point_utf16.row + 1, 0);
        } else {
            point.column += @intCast(len8);
            point_utf16.column += @intCast(len16);
        }
        if (ch == '\t') try expected_tabs.append(testing.allocator, .{ .byte_offset = offset, .char_offset = char_offset });
        offset += len8;
        offset_utf16.value += len16;
    }
    try expectAt(c, offset, offset_utf16, point, point_utf16);
    try testing.expectEqual(point_utf16, c.clipPointUtf16(point_utf16, .left));
    try testing.expectEqual(point_utf16, c.clipPointUtf16(point_utf16, .right));
    try testing.expectEqual(offset_utf16, c.clipOffsetUtf16(offset_utf16, .left));
    try testing.expectEqual(offset_utf16, c.clipOffsetUtf16(offset_utf16, .right));

    // Lengths and line counts.
    try testing.expectEqual(text.len, c.len());
    try testing.expectEqual(offset_utf16, c.lenUtf16());
    try testing.expectEqual(point, c.lines());

    // First and last lines.
    if (text.len > 0) {
        const first = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
        const last = text[if (std.mem.lastIndexOfScalar(u8, text, '\n')) |i| i + 1 else 0..];
        try testing.expectEqual(try std.unicode.utf8CountCodepoints(first), c.firstLineChars());
        try testing.expectEqual(try std.unicode.utf8CountCodepoints(last), c.lastLineChars());
        try testing.expectEqual(utf16Count(last), c.lastLineLenUtf16());
    }

    // The first longest row.
    var max_chars: u32 = 0;
    var max_row: u32 = 0;
    var row: u32 = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| : (row += 1) {
        const n: u32 = @intCast(try std.unicode.utf8CountCodepoints(line));
        if (n > max_chars) {
            max_chars = n;
            max_row = row;
        }
    }
    var total: usize = 0;
    const longest = c.longestRow(&total);
    try testing.expectEqual(max_row, longest.row);
    try testing.expectEqual(max_chars, longest.chars);
    try testing.expectEqual(try std.unicode.utf8CountCodepoints(text), total);

    var tabs = c.tabPositions();
    for (expected_tabs.items) |t| try testing.expectEqual(t, tabs.next().?);
    try testing.expectEqual(null, tabs.next());
}

/// The conversions at a character boundary, where they must all round-trip.
fn expectAt(c: ChunkSlice, offset: usize, offset_utf16: OffsetUtf16, point: Point, point_utf16: PointUtf16) !void {
    try testing.expectEqual(point, c.offsetToPoint(offset));
    try testing.expectEqual(offset, c.pointToOffset(point));
    try testing.expectEqual(offset_utf16, c.offsetToOffsetUtf16(offset));
    try testing.expectEqual(offset, c.offsetUtf16ToOffset(offset_utf16));
    try testing.expectEqual(point_utf16, c.pointToPointUtf16(point));
    try testing.expectEqual(offset, c.pointUtf16ToOffset(point_utf16, false));
    try testing.expectEqual(point, c.unclippedPointUtf16ToPoint(point_utf16));
    try testing.expectEqual(point, c.clipPoint(point, .left));
    try testing.expectEqual(point, c.clipPoint(point, .right));
}

fn utf16Count(text: []const u8) u32 {
    var n: u32 = 0;
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    while (it.nextCodepoint()) |ch| n += @intCast(util.utf16Len(ch));
    return n;
}
