//! The tests of upstream's `crates/rope/src/rope.rs`, ported with their logic on Zig's PRNG.
//! GPL-3.0-or-later.

const std = @import("std");
const testing = std.testing;
const rope_ = @import("rope.zig");
const util = @import("test_util.zig");
const Rope = rope_.Rope;
const Point = rope_.Point;
const PointUtf16 = rope_.PointUtf16;
const OffsetUtf16 = rope_.OffsetUtf16;
const TextSummary = rope_.TextSummary;
const dim = rope_.dim;

const gpa = testing.allocator;

fn expectText(r: *const Rope, expected: []const u8) !void {
    const t = r.toOwnedSlice(gpa);
    defer gpa.free(t);
    try testing.expectEqualStrings(expected, t);
}

fn repeat(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        var out: [s.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(out[i * s.len ..][0..s.len], s);
        const final = out;
        return &final;
    }
}

/// Reference: Rust's `str::is_char_boundary`.
fn isBoundary(text: []const u8, i: usize) bool {
    return i == 0 or i == text.len or (i < text.len and (text[i] & 0xC0) != 0x80);
}

test "all 4-byte chars" {
    const text = comptime repeat("🏀", 256);
    var r = Rope.init(gpa);
    defer r.deinit(gpa);
    r.push(gpa, text);
    try expectText(&r, text);
}

test "chunks peek bytes" {
    const text = comptime repeat("aи中🧘z", 128);
    var r = Rope.fromSlice(gpa, text);
    defer r.deinit(gpa);

    for ([_][2]usize{ .{ 0, text.len }, .{ 1, text.len - 1 }, .{ 0, 2 } }) |range| {
        var chunks = r.chunksInRange(range[0], range[1]);
        // Every offset forward, then backward.
        for (0..2 * (range[1] - range[0])) |i| {
            const offset = if (i < range[1] - range[0]) range[0] + i else range[1] - 1 - (i - (range[1] - range[0]));
            chunks.seek(offset);
            const bytes = chunks.peekBytes().?;
            try testing.expect(bytes.len > 0);
            try testing.expectEqualSlices(u8, text[offset..][0..bytes.len], bytes);
            try testing.expect(offset + bytes.len <= range[1]);
            if (isBoundary(text, offset) and isBoundary(text, offset + bytes.len)) {
                try testing.expectEqualSlices(u8, bytes, chunks.peek().?);
            }
        }
        chunks.seek(range[1]);
        try testing.expectEqual(null, chunks.peekBytes());
    }

    for ([_][2]usize{ .{ 0, text.len }, .{ 2, text.len - 1 }, .{ 2, 3 } }) |range| {
        var chunks = r.reversedChunksInRange(range[0], range[1]);
        // Offsets start+1..=end, backward then forward.
        const n = range[1] - range[0];
        for (0..2 * n) |i| {
            const offset = if (i < n) range[1] - i else range[0] + 1 + (i - n);
            chunks.seek(offset);
            const bytes = chunks.peekBytes().?;
            try testing.expect(bytes.len > 0);
            try testing.expectEqualSlices(u8, text[offset - bytes.len .. offset], bytes);
            try testing.expect(offset - bytes.len >= range[0]);
        }
        chunks.seek(range[0]);
        try testing.expectEqual(null, chunks.peekBytes());
    }

    var empty = Rope.init(gpa);
    defer empty.deinit(gpa);
    try testing.expectEqual(null, empty.chunks().peekBytes());
}

test "clip" {
    var r = Rope.fromSlice(gpa, "🧘");
    defer r.deinit(gpa);

    try testing.expectEqual(0, r.clipOffset(1, .left));
    try testing.expectEqual(4, r.clipOffset(1, .right));
    try testing.expectEqual(4, r.clipOffset(5, .right));

    try testing.expectEqual(Point.init(0, 0), r.clipPoint(.init(0, 1), .left));
    try testing.expectEqual(Point.init(0, 4), r.clipPoint(.init(0, 1), .right));
    try testing.expectEqual(Point.init(0, 4), r.clipPoint(.init(0, 5), .right));

    try testing.expectEqual(PointUtf16.init(0, 0), r.clipPointUtf16(.init(0, 1), .left));
    try testing.expectEqual(PointUtf16.init(0, 2), r.clipPointUtf16(.init(0, 1), .right));
    try testing.expectEqual(PointUtf16.init(0, 2), r.clipPointUtf16(.init(0, 3), .right));

    try testing.expectEqual(OffsetUtf16.init(0), r.clipOffsetUtf16(.init(1), .left));
    try testing.expectEqual(OffsetUtf16.init(2), r.clipOffsetUtf16(.init(1), .right));
    try testing.expectEqual(OffsetUtf16.init(2), r.clipOffsetUtf16(.init(3), .right));
}

fn firstByte(chunks: *const rope_.Chunks) ?u8 {
    const p = chunks.peek() orelse return null;
    return p[0];
}

test "prev and next line" {
    var r = Rope.fromSlice(gpa, "abc\ndef\nghi\njkl");
    defer r.deinit(gpa);

    var chunks = r.chunks();
    try testing.expectEqual('a', firstByte(&chunks));
    for ("dgj") |c| {
        try testing.expect(chunks.nextLine());
        try testing.expectEqual(c, firstByte(&chunks));
    }
    try testing.expect(!chunks.nextLine());
    try testing.expectEqual(null, chunks.peek());

    for ("jgda") |c| {
        try testing.expect(chunks.prevLine());
        try testing.expectEqual(c, firstByte(&chunks));
    }
    try testing.expect(!chunks.prevLine());
    try testing.expectEqual('a', firstByte(&chunks));

    // Only true when the cursor moved to the start of a line.
    chunks = r.chunksInRange(5, 7);
    chunks.seek(6);
    try testing.expect(!chunks.prevLine());
    try testing.expectEqual('e', firstByte(&chunks));
    try testing.expect(!chunks.nextLine());
    try testing.expectEqual(null, chunks.peek());
}

fn expectLines(text: []const u8, reversed: bool, expected: []const []const u8) !void {
    var r = Rope.fromSlice(gpa, text);
    defer r.deinit(gpa);
    const chunks = if (reversed) r.reversedChunksInRange(0, r.len()) else r.chunks();
    var lines = chunks.lines(gpa);
    defer lines.deinit();
    for (expected) |e| try testing.expectEqualStrings(e, lines.next().?);
    try testing.expectEqual(null, lines.next());
}

test "lines" {
    try expectLines("abc\ndefg\nhi", false, &.{ "abc", "defg", "hi" });
    try expectLines("abc\ndefg\nhi\n", false, &.{ "abc", "defg", "hi", "" });
    try expectLines("abc\ndefg\nhi", true, &.{ "hi", "defg", "abc" });
    try expectLines("abc\ndefg\nhi\n", true, &.{ "", "hi", "defg", "abc" });
    try expectLines("abc\nlonger line test\nhi", false, &.{ "abc", "longer line test", "hi" });
    try expectLines("abc\nlonger line test\nhi", true, &.{ "hi", "longer line test", "abc" });
}

/// A random range of whole characters of `text`.
fn randomRange(rng: std.Random, text: []const u8) [2]usize {
    const end = util.clipOffset(text, rng.uintAtMost(usize, text.len), .right);
    const start = util.clipOffset(text, rng.uintAtMost(usize, end), .left);
    return .{ start, end };
}

test "random rope" {
    for (0..100) |seed| try randomRope(seed);
}

fn randomRope(seed: u64) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(gpa);
    var actual = Rope.init(gpa);
    defer actual.deinit(gpa);

    for (0..10) |_| {
        const start_ix, const end_ix = randomRange(rng, expected.items);
        const new_text = util.randomText(gpa, rng, rng.uintAtMost(usize, 64));
        defer gpa.free(new_text);

        var new_actual = Rope.init(gpa);
        var cursor = actual.cursor(gpa, 0);
        new_actual.append(gpa, cursor.slice(start_ix));
        new_actual.push(gpa, new_text);
        cursor.seekForward(end_ix);
        new_actual.append(gpa, cursor.suffix());
        cursor.deinit();
        actual.deinit(gpa);
        actual = new_actual;

        try expected.replaceRange(gpa, start_ix, end_ix - start_ix, new_text);
        try expectText(&actual, expected.items);
        const text = expected.items;

        for (0..5) |_| {
            const start, const end = randomRange(rng, text);
            try checkRanges(&actual, text, start, end);
            try checkLineMovement(rng, &actual, text, start, end);
        }

        // Every conversion at every character boundary, and the end.
        var offset_utf16: OffsetUtf16 = .zero;
        var point: Point = .zero;
        var point_utf16: PointUtf16 = .zero;
        var ix: usize = 0;
        while (true) {
            try testing.expectEqual(point, actual.offsetToPoint(ix));
            try testing.expectEqual(point_utf16, actual.offsetToPointUtf16(ix));
            try testing.expectEqual(ix, actual.pointToOffset(point));
            try testing.expectEqual(ix, actual.pointUtf16ToOffset(point_utf16));
            try testing.expectEqual(offset_utf16, actual.offsetToOffsetUtf16(ix));
            try testing.expectEqual(ix, actual.offsetUtf16ToOffset(offset_utf16));
            if (ix == text.len) break;
            const len8 = try std.unicode.utf8ByteSequenceLength(text[ix]);
            const ch = try std.unicode.utf8Decode(text[ix..][0..len8]);
            if (ch == '\n') {
                point = point.add(.init(1, 0));
                point_utf16 = point_utf16.add(.init(1, 0));
            } else {
                point.column += @intCast(len8);
                point_utf16.column += @intCast(util.utf16Len(ch));
            }
            offset_utf16.value += util.utf16Len(ch);
            ix += len8;
        }

        // Clipping each UTF-16 position, including those inside surrogate pairs.
        offset_utf16 = .zero;
        point_utf16 = .zero;
        var units = std.unicode.Utf8View.initUnchecked(text).iterator();
        while (units.nextCodepoint()) |ch| {
            for (0..util.utf16Len(ch)) |_| {
                const left = actual.clipOffsetUtf16(offset_utf16, .left);
                const right = actual.clipOffsetUtf16(offset_utf16, .right);
                try testing.expect(right.order(left) != .lt);
                _ = actual.offsetUtf16ToOffset(left);
                _ = actual.offsetUtf16ToOffset(right);

                const left_point = actual.clipPointUtf16(point_utf16, .left);
                const right_point = actual.clipPointUtf16(point_utf16, .right);
                try testing.expect(right_point.order(left_point) != .lt);
                _ = actual.pointUtf16ToOffset(left_point);
                _ = actual.pointUtf16ToOffset(right_point);

                offset_utf16.value += 1;
                point_utf16 = point_utf16.add(if (ch == '\n') .init(1, 0) else .init(0, 1));
            }
        }

        for (0..5) |_| {
            const start, const end = randomRange(rng, text);
            var c = actual.cursor(gpa, start);
            defer c.deinit();
            try testing.expectEqual(TextSummary.fromStr(text[start..end]), c.summary(dim.TextSummary, end));
        }

        // Line lengths, and that the longest row is one of the longest.
        var longest_len: isize = -1;
        var longest_rows: std.ArrayList(u32) = .empty;
        defer longest_rows.deinit(gpa);
        var lines = std.mem.splitScalar(u8, text, '\n');
        var row: u32 = 0;
        while (lines.next()) |line| : (row += 1) {
            try testing.expectEqual(@as(u32, @intCast(line.len)), actual.lineLen(row));
            const n: isize = @intCast(try std.unicode.utf8CountCodepoints(line));
            if (n > longest_len) {
                longest_len = n;
                longest_rows.clearRetainingCapacity();
            }
            if (n == longest_len) try longest_rows.append(gpa, row);
        }
        try testing.expect(std.mem.indexOfScalar(u32, longest_rows.items, actual.summary().longest_row) != null);
    }
}

/// Reads `start..end` forward and backward, as chunks and as bytes.
fn checkRanges(actual: *const Rope, text: []const u8, start: usize, end: usize) !void {
    const want = text[start..end];
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);

    var chunks = actual.chunksInRange(start, end);
    while (chunks.next()) |c| try got.appendSlice(gpa, c);
    try testing.expectEqualStrings(want, got.items);

    got.clearRetainingCapacity();
    var bytes = actual.bytesInRange(start, end);
    var buf: [7]u8 = undefined;
    while (true) {
        const n = bytes.read(&buf);
        if (n == 0) break;
        try got.appendSlice(gpa, buf[0..n]);
    }
    try testing.expectEqualStrings(want, got.items);

    got.clearRetainingCapacity();
    var reversed = actual.reversedChunksInRange(start, end);
    while (reversed.next()) |c| try got.insertSlice(gpa, 0, c);
    try testing.expectEqualStrings(want, got.items);
}

/// `nextLine` and `prevLine` through the range, then from random positions in it.
fn checkLineMovement(rng: std.Random, actual: *const Rope, text: []const u8, start: usize, end: usize) !void {
    var expected_starts: std.ArrayList(usize) = .empty;
    defer expected_starts.deinit(gpa);
    for (text[start..end], start..) |b, i| if (b == '\n') try expected_starts.append(gpa, i + 1);

    var chunks = actual.chunksInRange(start, end);
    var actual_starts: std.ArrayList(usize) = .empty;
    defer actual_starts.deinit(gpa);
    while (chunks.nextLine()) try actual_starts.append(gpa, chunks.offset());
    try testing.expectEqualSlices(usize, expected_starts.items, actual_starts.items);

    if (start < end and (start == 0 or text[start - 1] == '\n')) try expected_starts.insert(gpa, 0, start);
    // Not the start of a line that begins at the end of the range.
    if (expected_starts.items.len > 0 and expected_starts.items[expected_starts.items.len - 1] == end) _ = expected_starts.pop();
    actual_starts.clearRetainingCapacity();
    while (chunks.prevLine()) try actual_starts.insert(gpa, 0, chunks.offset());
    try testing.expectEqualSlices(usize, expected_starts.items, actual_starts.items);

    var offset = util.clipOffset(text, rng.intRangeAtMost(usize, start, end), .left);
    chunks.seek(offset);
    for (0..5) |_| {
        if (rng.boolean()) {
            const next_start: ?usize = if (std.mem.indexOfScalar(u8, text[offset..end], '\n')) |i| offset + i + 1 else null;
            try testing.expectEqual(next_start != null, chunks.nextLine());
            try testing.expectEqual(next_start orelse end, chunks.offset());
        } else {
            const search_end = if (offset > 0 and text[offset - 1] == '\n') offset - 1 else offset;
            var prev_start: ?usize = null;
            if (std.mem.lastIndexOfScalar(u8, text[0..search_end], '\n')) |i| {
                if (i + 1 >= start) prev_start = i + 1;
            }
            if (prev_start == null and offset > 0 and start == 0) prev_start = 0;
            try testing.expectEqual(prev_start != null, chunks.prevLine());
            try testing.expectEqual(prev_start orelse start, chunks.offset());
        }
        try testing.expect(chunks.offset() >= start and chunks.offset() <= end);
        if (rng.boolean()) {
            offset = util.clipOffset(text, rng.intRangeAtMost(usize, start, end), .left);
            chunks.seek(offset);
        } else {
            _ = chunks.next();
            offset = chunks.offset();
            try testing.expect(offset >= start and offset <= end);
        }
    }
}

test "chunks equals str" {
    const text = "This is a multi-chunk\n& multi-line test string!";
    var r = Rope.fromSlice(gpa, text);
    defer r.deinit(gpa);
    for (0..text.len) |start| {
        for (start..text.len) |end| {
            const correct = text[start..end];
            try testing.expect(r.chunksInRange(start, end).equalsStr(correct));
            try testing.expect(r.reversedChunksInRange(start, end).equalsStr(correct));
            for (0..text.len) |other_start| {
                for (other_start..text.len) |other_end| {
                    const other = text[other_start..other_end];
                    if (std.mem.eql(u8, other, correct)) continue;
                    try testing.expect(!r.chunksInRange(start, end).equalsStr(other));
                    try testing.expect(!r.reversedChunksInRange(start, end).equalsStr(other));
                }
            }
        }
    }

    var empty = Rope.init(gpa);
    defer empty.deinit(gpa);
    try testing.expect(empty.chunksInRange(0, 0).equalsStr(""));
    try testing.expect(empty.reversedChunksInRange(0, 0).equalsStr(""));
    try testing.expect(!empty.chunksInRange(0, 0).equalsStr("foo"));
    try testing.expect(!empty.reversedChunksInRange(0, 0).equalsStr("foo"));
}

test "starts with and ends with" {
    const text = "Hello, world! 🌍🌎🌏";
    var r = Rope.fromSlice(gpa, text);
    defer r.deinit(gpa);
    for ([_][]const u8{ "", "H", "Hello", text }) |p| try testing.expect(r.startsWith(p));
    for ([_][]const u8{ "ello", text ++ "!" }) |p| try testing.expect(!r.startsWith(p));
    for ([_][]const u8{ "", "🌏", "🌍🌎🌏", text }) |p| try testing.expect(r.endsWith(p));
    for ([_][]const u8{ "🌎", "!" ++ text }) |p| try testing.expect(!r.endsWith(p));

    var empty = Rope.fromSlice(gpa, "");
    defer empty.deinit(gpa);
    try testing.expect(empty.startsWith(""));
    try testing.expect(!empty.startsWith("a"));
    try testing.expect(empty.endsWith(""));
    try testing.expect(!empty.endsWith("a"));
}

test "starts with and ends with, random" {
    var prng = std.Random.DefaultPrng.init(0);
    const rng = prng.random();
    for (0..100) |_| {
        const text = util.randomText(gpa, rng, rng.uintLessThan(usize, 100));
        defer gpa.free(text);
        var r = Rope.fromSlice(gpa, text);
        defer r.deinit(gpa);
        for (0..10) |_| {
            const start = util.clipOffset(text, rng.uintAtMost(usize, text.len), .right);
            const end = util.clipOffset(text, rng.intRangeAtMost(usize, start, text.len), .right);
            const prefix = text[0..end];
            const suffix = text[start..];
            try testing.expectEqual(std.mem.startsWith(u8, text, prefix), r.startsWith(prefix));
            try testing.expectEqual(std.mem.endsWith(u8, text, suffix), r.endsWith(suffix));
        }
    }
}

const boundary_fixtures = [_][]const u8{ "地", "", "🔴🟠🟡🟢🔵🟣⚫️⚪️🟤\n🏳️‍⚧️🏁🏳️‍🌈🏴‍☠️⛳️📬📭🏴🏳️🚩" };

test "char boundaries" {
    for (boundary_fixtures) |fixture| {
        var r = Rope.fromSlice(gpa, fixture);
        defer r.deinit(gpa);
        for (0..fixture.len + 1) |b| {
            try testing.expectEqual(isBoundary(fixture, b), r.isCharBoundary(b));
            var floor = b;
            while (!isBoundary(fixture, floor)) floor -= 1;
            var ceil = b;
            while (!isBoundary(fixture, ceil)) ceil += 1;
            try testing.expectEqual(floor, r.floorCharBoundary(b));
            try testing.expectEqual(ceil, r.ceilCharBoundary(b));
        }
    }
}

test "push front" {
    var r = Rope.init(gpa);
    r.pushFront(gpa, "");
    try expectText(&r, "");
    try testing.expectEqual(0, r.len());
    r.pushFront(gpa, "hello");
    try expectText(&r, "hello");
    try testing.expectEqual(5, r.len());
    try testing.expectEqual(Point.init(0, 5), r.maxPoint());
    r.pushFront(gpa, "");
    try expectText(&r, "hello");
    r.deinit(gpa);

    r = Rope.fromSlice(gpa, "hint");
    defer r.deinit(gpa);
    r.pushFront(gpa, " ");
    try expectText(&r, " hint");
    try testing.expectEqual(5, r.len());
}

fn expectSummaryOf(r: *const Rope, expected: []const u8) !void {
    const actual = r.summary();
    const want = TextSummary.fromStr(expected);
    try testing.expectEqual(want.len, actual.len);
    try testing.expectEqual(want.lines, actual.lines);
    try testing.expectEqual(want.chars, actual.chars);
    try testing.expectEqual(want.longest_row, actual.longest_row);
}

test "push front, random" {
    for (0..50) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const rng = prng.random();
        const initial = util.randomText(gpa, rng, rng.uintAtMost(usize, 64));
        var expected: std.ArrayList(u8) = .fromOwnedSlice(initial);
        defer expected.deinit(gpa);
        var r = Rope.fromSlice(gpa, expected.items);
        defer r.deinit(gpa);

        for (0..rng.intRangeAtMost(usize, 1, 10)) |_| {
            const prefix = util.randomText(gpa, rng, rng.uintAtMost(usize, 32));
            defer gpa.free(prefix);
            r.pushFront(gpa, prefix);
            try expected.insertSlice(gpa, 0, prefix);
            try expectText(&r, expected.items);
            try expectSummaryOf(&r, expected.items);
            // Offsets round-trip through points at every character boundary.
            for (0..expected.items.len + 1) |ix| {
                if (!isBoundary(expected.items, ix)) continue;
                try testing.expectEqual(ix, r.pointToOffset(r.offsetToPoint(ix)));
            }
        }
    }
}

test "push front, large prefix" {
    for (0..50) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const rng = prng.random();
        const initial = util.randomText(gpa, rng, rng.uintAtMost(usize, 32));
        defer gpa.free(initial);
        var r = Rope.fromSlice(gpa, initial);
        defer r.deinit(gpa);
        const prefix = util.randomText(gpa, rng, rng.intRangeAtMost(usize, 64, 256));
        defer gpa.free(prefix);
        r.pushFront(gpa, prefix);
        const expected = try std.mem.concat(gpa, u8, &.{ prefix, initial });
        defer gpa.free(expected);
        try expectText(&r, expected);
        try expectSummaryOf(&r, expected);
    }
}

// Beyond upstream: the parts of the API its tests do not reach.

test "replace, slice, rows, clone and chars" {
    var r = Rope.fromSlice(gpa, "one\ntwo\nthree\nfour");
    defer r.deinit(gpa);
    var copy = r.clone(gpa);
    defer copy.deinit(gpa);

    r.replace(gpa, 4, 7, "2️⃣");
    try expectText(&r, "one\n2️⃣\nthree\nfour");
    try expectText(&copy, "one\ntwo\nthree\nfour");

    var rows = r.sliceRows(gpa, 1, 3);
    defer rows.deinit(gpa);
    try expectText(&rows, "2️⃣\nthree\n");

    var s = r.slice(gpa, 2, 5);
    defer s.deinit(gpa);
    try expectText(&s, "e\n2");

    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("one\n2️⃣\nthree\nfour", try std.fmt.bufPrint(&buf, "{f}", .{r}));

    var chars = r.charsAt(4);
    try testing.expectEqual('2', chars.next().?);
    try testing.expectEqual(0xFE0F, chars.next().?);
    var back = r.reversedCharsAt(4);
    try testing.expectEqual('\n', back.next().?);
    try testing.expectEqual('e', back.next().?);

    var b = r.reversedBytesInRange(0, 3);
    var out: [3]u8 = undefined;
    try testing.expectEqual(3, b.read(&out));
    try testing.expectEqualStrings("eno", &out);
}

test "chars count matches the iterator" {
    var rng_state: std.Random.DefaultPrng = .init(0x63686172_7300);
    const rng = rng_state.random();
    for ([_]usize{ 0, 1, 7, 8, 23, 24, 25, 32, 191, 192, 193, 1000, 4096 }) |len| {
        const text = util.randomStringWithUtf8Len(gpa, rng, len);
        defer gpa.free(text);
        var r = Rope.fromSlice(gpa, text);
        defer r.deinit(gpa);
        var it = r.chars();
        var want: usize = 0;
        while (it.next()) |_| want += 1;
        var counted = r.chars();
        try testing.expectEqual(want, counted.count());
        var reversed = r.reversedCharsAt(r.len());
        try testing.expectEqual(want, reversed.count());

        // The rest of a partly consumed iterator counts the same.
        var started = r.chars();
        _ = started.next();
        var rest = r.chars();
        _ = rest.next();
        var rest_want: usize = 0;
        while (rest.next()) |_| rest_want += 1;
        try testing.expectEqual(rest_want, started.count());
    }
}

test "cursor summaries in each dimension" {
    const text = "ab\n🏀c\nd";
    var r = Rope.fromSlice(gpa, text);
    defer r.deinit(gpa);
    var c = r.cursor(gpa, 1);
    defer c.deinit();
    try testing.expectEqual(2, c.summary(dim.Offset, 3));
    try testing.expectEqual(OffsetUtf16.init(3), c.summary(dim.OffsetUtf16, 8));
    const pair = c.summary(dim.Pair(dim.Point, dim.PointUtf16), text.len);
    try testing.expectEqual(Point.init(1, 1), pair.@"0");
    try testing.expectEqual(PointUtf16.init(1, 1), pair.@"1");
}

test "chunks with bitmaps" {
    var r = Rope.fromSlice(gpa, "a\tb\nc\td");
    defer r.deinit(gpa);
    var chunks = r.chunksInRange(1, r.len());
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    var tabs: usize = 0;
    var newlines: usize = 0;
    while (chunks.nextWithBitmaps()) |b| {
        try text.appendSlice(gpa, b.text);
        const mask = std.math.shl(rope_.Bitmap, 1, b.text.len) -% 1;
        tabs += @popCount(b.tabs & mask);
        newlines += @popCount(b.newlines & mask);
    }
    try testing.expectEqualStrings("\tb\nc\td", text.items);
    try testing.expectEqual(2, tabs);
    try testing.expectEqual(1, newlines);
}

test "clip point keeps grapheme clusters whole" {
    // On row 1, "e" + combining acute (bytes 0..3), then a flag of two regional indicators
    // (bytes 3..11): all in one 16-byte test chunk, as clusters are found within a chunk.
    const text = "x\ne\u{301}🇯🇵z";
    var r = Rope.fromSlice(gpa, text);
    defer r.deinit(gpa);
    try testing.expectEqual(1, r.tree.summary().text.lines.row);
    // Between "e" and its accent: a character boundary, but inside a cluster.
    try testing.expectEqual(Point.init(1, 0), r.clipPoint(.init(1, 1), .left));
    try testing.expectEqual(Point.init(1, 3), r.clipPoint(.init(1, 1), .right));
    // Between the two regional indicators of the flag.
    try testing.expectEqual(Point.init(1, 3), r.clipPoint(.init(1, 7), .left));
    try testing.expectEqual(Point.init(1, 11), r.clipPoint(.init(1, 7), .right));
    // Cluster boundaries stay put.
    try testing.expectEqual(Point.init(1, 11), r.clipPoint(.init(1, 11), .left));
}
