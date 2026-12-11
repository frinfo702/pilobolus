//! The tests of upstream's `crates/text/src/tests.rs`, ported with their logic on Zig's
//! PRNG. GPL-3.0-or-later.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const text_ = @import("text.zig");
const clock = @import("../clock/clock.zig");
const Network = @import("network.zig").Network;
const Buffer = text_.Buffer;
const BufferSnapshot = text_.BufferSnapshot;
const BufferId = text_.BufferId;
const EditSpec = text_.EditSpec;
const Operation = text_.Operation;
const Anchor = text_.Anchor;
const Point = text_.Point;
const TextSummary = text_.TextSummary;
const OffsetUtf16 = text_.OffsetUtf16;
const LineEnding = text_.LineEnding;
const Range = text_.Range;
const Rope = text_.Rope;
const Lamport = clock.Lamport;
const ReplicaId = clock.ReplicaId;
const dim = text_.dim;

const gpa = testing.allocator;
const ms = std.time.ns_per_ms;

fn bufferId() BufferId {
    return BufferId.init(1) catch unreachable;
}

fn newBuffer(replica_id: ReplicaId, base_text: []const u8) Buffer {
    return Buffer.init(gpa, replica_id, bufferId(), base_text);
}

fn ed(start: usize, end: usize, new_text: []const u8) EditSpec {
    return .{ .start = start, .end = end, .text = new_text };
}

/// Edits and drops the operation.
fn edit(b: *Buffer, edits: []const EditSpec) void {
    var op = b.edit(gpa, edits);
    op.deinit(gpa);
}

fn expectText(expected: []const u8, s: *const BufferSnapshot) !void {
    const t = s.text(gpa);
    defer gpa.free(t);
    try testing.expectEqualStrings(expected, t);
}

fn undo(b: *Buffer) void {
    if (b.undo(gpa)) |r| {
        var op = r.op;
        op.deinit(gpa);
    }
}

fn redo(b: *Buffer) void {
    if (b.redo(gpa)) |r| {
        var op = r.op;
        op.deinit(gpa);
    }
}

fn endTransactionAt(b: *Buffer, at: text_.Instant) ?text_.TransactionId {
    var ended = b.endTransactionAt(gpa, at) orelse return null;
    ended.since.deinit(gpa);
    return ended.id;
}

fn repeat(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    comptime {
        @setEvalBranchQuota(1_000_000);
        var out: [s.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(out[i * s.len ..][0..s.len], s);
        const final = out;
        return &final;
    }
}

fn randomString(rng: std.Random, n: usize) []u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..n) |_| {
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(text_.randomChar(rng), &buf) catch unreachable;
        out.appendSlice(gpa, buf[0..len]) catch unreachable;
    }
    return out.toOwnedSlice(gpa) catch unreachable;
}

test "edit" {
    var buffer = newBuffer(.local, "abc");
    defer buffer.deinit(gpa);
    try expectText("abc", &buffer.snapshot);
    edit(&buffer, &.{ed(3, 3, "def")});
    try expectText("abcdef", &buffer.snapshot);
    edit(&buffer, &.{ed(0, 0, "ghi")});
    try expectText("ghiabcdef", &buffer.snapshot);
    edit(&buffer, &.{ed(5, 5, "jkl")});
    try expectText("ghiabjklcdef", &buffer.snapshot);
    edit(&buffer, &.{ed(6, 7, "")});
    try expectText("ghiabjlcdef", &buffer.snapshot);
    edit(&buffer, &.{ed(4, 9, "mno")});
    try expectText("ghiamnoef", &buffer.snapshot);
}

fn offsetsFor(s: *const BufferSnapshot, anchors: []const Anchor) ![]usize {
    const out = try gpa.alloc(usize, anchors.len);
    for (out, anchors) |*o, *a| o.* = s.offsetForAnchor(a);
    return out;
}

fn pointsFor(s: *const BufferSnapshot, anchors: []const Anchor) ![]Point {
    const out = try gpa.alloc(Point, anchors.len);
    for (out, anchors) |*o, *a| o.* = s.summaryForAnchor(dim.Point, a);
    return out;
}

test "summaries for unordered anchors" {
    {
        var buffer = newBuffer(.local, "ab\ncdef");
        defer buffer.deinit(gpa);
        const old_right = buffer.snapshot.anchorBefore(6);
        const old_left = buffer.snapshot.anchorBefore(2);
        edit(&buffer, &.{ed(3, 3, "é\n")});

        const snapshot = &buffer.snapshot;
        const anchors = [_]Anchor{
            snapshot.anchorBefore(6),
            snapshot.anchorBefore(5),
            old_right,
            snapshot.anchorAfter(snapshot.len()),
            old_left,
            snapshot.anchorBefore(0),
            snapshot.anchorBefore(5),
        };
        const offsets = try offsetsFor(snapshot, &anchors);
        defer gpa.free(offsets);
        try testing.expectEqualSlices(usize, &.{ 6, 5, 9, 10, 2, 0, 5 }, offsets);

        const points = try pointsFor(snapshot, &anchors);
        defer gpa.free(points);
        const unordered_points = snapshot.summariesForAnchorsUnordered(dim.Point, gpa, &anchors);
        defer gpa.free(unordered_points);
        try testing.expectEqualSlices(Point, points, unordered_points);
        const unordered_offsets = snapshot.summariesForAnchorsUnordered(dim.Offset, gpa, &anchors);
        defer gpa.free(unordered_offsets);
        try testing.expectEqualSlices(usize, &.{ 6, 5, 9, 10, 2, 0, 5 }, unordered_offsets);

        const ordered = [_]Anchor{ old_left, snapshot.anchorBefore(5), old_right };
        const a = snapshot.summariesForAnchorsUnordered(dim.Point, gpa, &ordered);
        defer gpa.free(a);
        const b = snapshot.summariesForAnchors(dim.Point, gpa, &ordered);
        defer gpa.free(b);
        try testing.expectEqualSlices(Point, b, a);
    }
    {
        var buffer = newBuffer(.local, "abcdefgh");
        defer buffer.deinit(gpa);
        const deleted_anchor = buffer.snapshot.anchorBefore(5);
        edit(&buffer, &.{ed(3, 6, "")});
        const snapshot = &buffer.snapshot;
        const anchors = [_]Anchor{ snapshot.anchorBefore(4), deleted_anchor, snapshot.anchorBefore(1) };
        const points = try pointsFor(snapshot, &anchors);
        defer gpa.free(points);
        const unordered = snapshot.summariesForAnchorsUnordered(dim.Point, gpa, &anchors);
        defer gpa.free(unordered);
        try testing.expectEqualSlices(Point, points, unordered);
    }
}

test "summaries for unordered anchors across chunks" {
    var buffer = newBuffer(.local, comptime repeat("abcdefghij\n", 100));
    defer buffer.deinit(gpa);
    const deleted_anchor = buffer.snapshot.anchorBefore(6);
    const old_anchor = buffer.snapshot.anchorAfter(310);
    edit(&buffer, &.{ ed(4, 8, ""), ed(120, 120, "é") });

    const snapshot = &buffer.snapshot;
    var anchors: std.ArrayList(Anchor) = .empty;
    defer anchors.deinit(gpa);
    for (0..100) |row| {
        try anchors.append(gpa, snapshot.anchorBefore(Point.init(@intCast(row), 1)));
        try anchors.append(gpa, snapshot.anchorAfter(Point.init(@intCast(row), 1)));
    }
    try anchors.appendSlice(gpa, &.{ deleted_anchor, old_anchor, snapshot.anchorBefore(0), snapshot.anchorAfter(snapshot.len()), deleted_anchor });
    var prng: std.Random.DefaultPrng = .init(42);
    prng.random().shuffle(Anchor, anchors.items);

    const points = try pointsFor(snapshot, anchors.items);
    defer gpa.free(points);
    const unordered_points = snapshot.summariesForAnchorsUnordered(dim.Point, gpa, anchors.items);
    defer gpa.free(unordered_points);
    try testing.expectEqualSlices(Point, points, unordered_points);

    const offsets = try offsetsFor(snapshot, anchors.items);
    defer gpa.free(offsets);
    const unordered_offsets = snapshot.summariesForAnchorsUnordered(dim.Offset, gpa, anchors.items);
    defer gpa.free(unordered_offsets);
    try testing.expectEqualSlices(usize, offsets, unordered_offsets);
}

test "point for row and column from external source" {
    var buffer = newBuffer(.local, "aéøbcdef\nsecond");
    defer buffer.deinit(gpa);
    const snapshot = &buffer.snapshot;
    try testing.expectEqual(Point.init(0, 0), snapshot.pointFromExternalInput(0, 0));
    try testing.expectEqual(Point.init(0, 6), snapshot.pointFromExternalInput(0, 4));
    try testing.expectEqual(Point.init(0, 10), snapshot.pointFromExternalInput(0, 100));
    try testing.expectEqual(Point.init(1, 3), snapshot.pointFromExternalInput(1, 3));
}

const Version = struct {
    snapshot: BufferSnapshot,
    subscription: text_.Subscription(usize),
};

/// Applies `edits` (in `new`'s coordinates for their new ranges) to `base`, taking the new
/// text from `new`.
fn applyEdits(base: *Rope, new: *const BufferSnapshot, edits: []const text_.Edit(usize)) void {
    for (edits) |e| {
        const new_text = new.textForRangeAlloc(gpa, e.new.start, e.new.end);
        defer gpa.free(new_text);
        base.replace(gpa, e.new.start, e.new.start + e.oldLen(), new_text);
    }
}

fn collectEdits(edits: anytype) ![]text_.Edit(usize) {
    var out: std.ArrayList(text_.Edit(usize)) = .empty;
    while (edits.next()) |e| try out.append(gpa, e);
    return out.toOwnedSlice(gpa);
}

test "random edits" {
    const operations = 10;
    for (0..100) |seed| {
        randomEditsIter(seed, operations) catch |err| {
            std.debug.print("seed {d}\n", .{seed});
            return err;
        };
    }
}

fn randomEditsIter(seed: u64, operations: usize) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const rng = prng.random();

    const initial = randomString(rng, rng.uintLessThan(usize, 3));
    defer gpa.free(initial);
    var buffer = newBuffer(.local, initial);
    defer buffer.deinit(gpa);
    var reference: std.ArrayList(u8) = .empty;
    defer reference.deinit(gpa);
    const normalized = LineEnding.normalize(gpa, initial);
    defer gpa.free(normalized);
    try reference.appendSlice(gpa, normalized);

    buffer.setGroupInterval(@intCast(rng.intRangeAtMost(u64, 0, 200) * ms));
    var versions: std.ArrayList(Version) = .empty;
    defer {
        for (versions.items) |*v| {
            v.snapshot.deinit(gpa);
            v.subscription.deinit(gpa);
        }
        versions.deinit(gpa);
    }

    for (0..operations) |_| {
        var r = buffer.randomlyEdit(gpa, rng, 5);
        defer r.deinit(gpa);
        var i = r.edits.len;
        while (i > 0) {
            i -= 1;
            const e = r.edits[i];
            try reference.replaceRange(gpa, e.start, e.end - e.start, e.text);
        }
        try expectText(reference.items, &buffer.snapshot);

        if (rng.float(f64) < 0.25) {
            const ops = buffer.randomlyUndoRedo(gpa, rng);
            for (ops) |*op| op.deinit(gpa);
            gpa.free(ops);
            const t = buffer.snapshot.text(gpa);
            defer gpa.free(t);
            reference.clearRetainingCapacity();
            try reference.appendSlice(gpa, t);
        }

        const range = buffer.randomByteRange(0, rng);
        const summary = buffer.snapshot.textSummaryForRange(dim.TextSummary, range.start, range.end);
        try testing.expect(summary.eql(TextSummary.fromStr(reference.items[range.start..range.end])));

        buffer.checkInvariants(gpa);

        if (rng.float(f64) < 0.3) {
            try versions.append(gpa, .{ .snapshot = buffer.snapshot.clone(gpa), .subscription = buffer.subscribe(gpa) });
        }
    }

    const current = buffer.snapshot.text(gpa);
    defer gpa.free(current);
    for (versions.items) |*v| {
        const old = &v.snapshot;
        {
            var it = buffer.snapshot.editsSince(dim.Offset, gpa, &old.version);
            defer it.deinit();
            const edits = try collectEdits(&it);
            defer gpa.free(edits);
            var r = old.visible_text.clone(gpa);
            defer r.deinit(gpa);
            applyEdits(&r, &buffer.snapshot, edits);
            const t = r.toOwnedSlice(gpa);
            defer gpa.free(t);
            try testing.expectEqualStrings(current, t);
        }
        {
            var r = buffer.snapshot.ropeForVersion(gpa, &old.version);
            defer r.deinit(gpa);
            const t = r.toOwnedSlice(gpa);
            defer gpa.free(t);
            try expectText(t, old);
        }

        for (0..5) |_| {
            const end_ix = old.clipOffset(rng.intRangeAtMost(usize, 0, old.len()), .right);
            const start_ix = old.clipOffset(rng.intRangeAtMost(usize, 0, end_ix), .left);
            const start = old.anchorBefore(start_ix);
            const end = old.anchorAfter(end_ix);
            const old_text = old.textForRangeAlloc(gpa, start, end);
            defer gpa.free(old_text);
            var it = buffer.snapshot.editsSinceInRange(dim.Offset, gpa, &old.version, start, end);
            defer it.deinit();
            const edits = try collectEdits(&it);
            defer gpa.free(edits);

            const new_text = buffer.snapshot.textForRangeAlloc(gpa, start, end);
            defer gpa.free(new_text);
            var patched: std.ArrayList(u8) = .empty;
            defer patched.deinit(gpa);
            try patched.appendSlice(gpa, old_text);
            for (edits) |e| {
                try patched.replaceRange(gpa, e.new.start, e.oldLen(), new_text[e.new.start..e.new.end]);
            }
            try testing.expectEqualStrings(new_text, patched.items);
        }

        {
            var it = buffer.snapshot.editsSince(dim.Offset, gpa, &old.version);
            defer it.deinit();
            try testing.expectEqual(it.next() != null, buffer.snapshot.hasEditsSince(&old.version));
        }

        var subscription_edits = v.subscription.consume();
        defer subscription_edits.deinit(gpa);
        var r = old.visible_text.clone(gpa);
        defer r.deinit(gpa);
        applyEdits(&r, &buffer.snapshot, subscription_edits.items());
        const t = r.toOwnedSlice(gpa);
        defer gpa.free(t);
        try testing.expectEqualStrings(current, t);
    }
}

test "line endings" {
    try testing.expectEqual(LineEnding.unix, LineEnding.detect(comptime repeat("🍐✅\n", 1000)));
    try testing.expectEqual(LineEnding.unix, LineEnding.detect(comptime repeat("abcd\n", 1000)));
    try testing.expectEqual(LineEnding.windows, LineEnding.detect(comptime repeat("🍐✅\r\n", 1000)));
    try testing.expectEqual(LineEnding.windows, LineEnding.detect(comptime repeat("abcd\r\n", 1000)));

    var buffer = newBuffer(.local, "one\r\ntwo\rthree");
    defer buffer.deinit(gpa);
    try expectText("one\ntwo\nthree", &buffer.snapshot);
    try testing.expectEqual(LineEnding.windows, buffer.snapshot.lineEnding());
    buffer.checkInvariants(gpa);

    const len = buffer.snapshot.len();
    edit(&buffer, &.{ed(len, len, "\r\nfour")});
    edit(&buffer, &.{ed(0, 0, "zero\r\n")});
    try expectText("zero\none\ntwo\nthree\nfour", &buffer.snapshot);
    try testing.expectEqual(LineEnding.windows, buffer.snapshot.lineEnding());
    buffer.checkInvariants(gpa);

    const with_endings = buffer.snapshot.textWithLineEndings(gpa);
    defer gpa.free(with_endings);
    try testing.expectEqualStrings("zero\r\none\r\ntwo\r\nthree\r\nfour", with_endings);
}

test "line len" {
    var buffer = newBuffer(.local, "");
    defer buffer.deinit(gpa);
    edit(&buffer, &.{ed(0, 0, "abcd\nefg\nhij")});
    edit(&buffer, &.{ed(12, 12, "kl\nmno")});
    edit(&buffer, &.{ed(18, 18, "\npqrs\n")});
    edit(&buffer, &.{ed(18, 21, "\nPQ")});

    const expected = [_]u32{ 4, 3, 5, 3, 4, 0 };
    for (expected, 0..) |len, row| try testing.expectEqual(len, buffer.snapshot.lineLen(@intCast(row)));
}

test "common prefix at position" {
    const text = "a = str; b = δα";
    var buffer = newBuffer(.local, text);
    defer buffer.deinit(gpa);
    const s = &buffer.snapshot;

    const helpers = struct {
        fn offsetAfter(t: []const u8, part: []const u8) usize {
            return std.mem.indexOf(u8, t, part).? + part.len;
        }
        fn rangeOf(t: []const u8, part: []const u8) Range(usize) {
            const start = std.mem.indexOf(u8, t, part).?;
            return .init(start, start + part.len);
        }
    };
    const offset1 = helpers.offsetAfter(text, "str");
    const offset2 = helpers.offsetAfter(text, "δα");

    // The preceding word is a prefix of the suggestion.
    try testing.expectEqual(helpers.rangeOf(text, "str"), s.commonPrefixAt(offset1, "string"));
    // A suffix of the preceding word is a prefix of the suggestion.
    try testing.expectEqual(helpers.rangeOf(text, "tr"), s.commonPrefixAt(offset1, "tree"));
    // The preceding word is a substring of the suggestion, but not a prefix.
    try testing.expectEqual(Range(usize).init(offset1, offset1), s.commonPrefixAt(offset1, "astro"));

    // Prefix matching is case insensitive.
    try testing.expectEqual(helpers.rangeOf(text, "str"), s.commonPrefixAt(offset1, "Strαngε"));
    try testing.expectEqual(helpers.rangeOf(text, "δα"), s.commonPrefixAt(offset2, "ΔΑΜΝ"));
}

fn textSummary(len: usize, lines: Point, first_line_chars: u32, last_line_chars: u32, longest_row: u32, longest_row_chars: u32) TextSummary {
    return .{
        .len = len,
        .chars = len,
        .len_utf16 = .init(len),
        .lines = lines,
        .first_line_chars = first_line_chars,
        .last_line_chars = last_line_chars,
        .last_line_len_utf16 = last_line_chars,
        .longest_row = longest_row,
        .longest_row_chars = longest_row_chars,
    };
}

test "text summary for range" {
    var buffer = newBuffer(.local, "ab\nefg\nhklm\nnopqrs\ntuvwxyz");
    defer buffer.deinit(gpa);
    const s = &buffer.snapshot;
    const cases = [_]struct { usize, usize, TextSummary }{
        .{ 0, 2, textSummary(2, .init(0, 2), 2, 2, 0, 2) },
        .{ 1, 3, textSummary(2, .init(1, 0), 1, 0, 0, 1) },
        .{ 1, 12, textSummary(11, .init(3, 0), 1, 0, 2, 4) },
        .{ 0, 20, textSummary(20, .init(4, 1), 2, 1, 3, 6) },
        .{ 0, 22, textSummary(22, .init(4, 3), 2, 3, 3, 6) },
        .{ 7, 22, textSummary(15, .init(2, 3), 4, 3, 1, 6) },
    };
    for (cases) |c| try testing.expectEqual(c[2], s.textSummaryForRange(dim.TextSummary, c[0], c[1]));
}

fn expectChars(expected: []const u8, chars: anytype) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var it = chars;
    while (it.next()) |c| {
        var buf: [4]u8 = undefined;
        const n = try std.unicode.utf8Encode(c, &buf);
        try out.appendSlice(gpa, buf[0..n]);
    }
    try testing.expectEqualStrings(expected, out.items);
}

test "chars at" {
    {
        var buffer = newBuffer(.local, "");
        defer buffer.deinit(gpa);
        edit(&buffer, &.{ed(0, 0, "abcd\nefgh\nij")});
        edit(&buffer, &.{ed(12, 12, "kl\nmno")});
        edit(&buffer, &.{ed(18, 18, "\npqrs")});
        edit(&buffer, &.{ed(18, 21, "\nPQ")});
        const s = &buffer.snapshot;
        try expectChars("abcd\nefgh\nijkl\nmno\nPQrs", s.charsAt(Point.init(0, 0)));
        try expectChars("efgh\nijkl\nmno\nPQrs", s.charsAt(Point.init(1, 0)));
        try expectChars("ijkl\nmno\nPQrs", s.charsAt(Point.init(2, 0)));
        try expectChars("mno\nPQrs", s.charsAt(Point.init(3, 0)));
        try expectChars("PQrs", s.charsAt(Point.init(4, 0)));
    }
    {
        // Regression test:
        var buffer = newBuffer(.local, "");
        defer buffer.deinit(gpa);
        edit(&buffer, &.{ed(0, 0, "[workspace]\nmembers = [\n    \"xray_core\",\n    \"xray_server\",\n    \"xray_cli\",\n    \"xray_wasm\",\n]\n")});
        edit(&buffer, &.{ed(60, 60, "\n")});
        try expectChars("    \"xray_wasm\",\n]\n", buffer.snapshot.charsAt(Point.init(6, 0)));
    }
}

test "anchors" {
    var buffer = newBuffer(.local, "");
    defer buffer.deinit(gpa);
    const s = &buffer.snapshot;
    edit(&buffer, &.{ed(0, 0, "abc")});
    const left_anchor = s.anchorBefore(2);
    const right_anchor = s.anchorAfter(2);

    edit(&buffer, &.{ed(1, 1, "def\n")});
    try expectText("adef\nbc", s);
    try testing.expectEqual(6, s.toOffset(left_anchor));
    try testing.expectEqual(6, s.toOffset(right_anchor));
    try testing.expectEqual(Point.init(1, 1), s.toPoint(left_anchor));
    try testing.expectEqual(Point.init(1, 1), s.toPoint(right_anchor));

    edit(&buffer, &.{ed(2, 3, "")});
    try expectText("adf\nbc", s);
    try testing.expectEqual(5, s.toOffset(left_anchor));
    try testing.expectEqual(5, s.toOffset(right_anchor));
    try testing.expectEqual(Point.init(1, 1), s.toPoint(left_anchor));
    try testing.expectEqual(Point.init(1, 1), s.toPoint(right_anchor));

    edit(&buffer, &.{ed(5, 5, "ghi\n")});
    try expectText("adf\nbghi\nc", s);
    try testing.expectEqual(5, s.toOffset(left_anchor));
    try testing.expectEqual(9, s.toOffset(right_anchor));
    try testing.expectEqual(Point.init(1, 1), s.toPoint(left_anchor));
    try testing.expectEqual(Point.init(2, 0), s.toPoint(right_anchor));

    edit(&buffer, &.{ed(7, 9, "")});
    try expectText("adf\nbghc", s);
    try testing.expectEqual(5, s.toOffset(left_anchor));
    try testing.expectEqual(7, s.toOffset(right_anchor));
    try testing.expectEqual(Point.init(1, 1), s.toPoint(left_anchor));
    try testing.expectEqual(Point.init(1, 3), s.toPoint(right_anchor));

    // Ensure anchoring to a point is equivalent to anchoring to an offset.
    const points = [_]struct { u32, u32, usize }{
        .{ 0, 0, 0 }, .{ 0, 1, 1 }, .{ 0, 2, 2 }, .{ 0, 3, 3 }, .{ 1, 0, 4 },
        .{ 1, 1, 5 }, .{ 1, 2, 6 }, .{ 1, 3, 7 }, .{ 1, 4, 8 },
    };
    for (points) |p| {
        try testing.expect(s.anchorBefore(Point.init(p[0], p[1])).eql(s.anchorBefore(p[2])));
    }

    // Comparison between anchors.
    const anchors = [_]Anchor{ s.anchorBefore(0), s.anchorBefore(1), s.anchorBefore(2) };
    for (&anchors, 0..) |*a, i| {
        for (&anchors, 0..) |*b, j| try testing.expectEqual(std.math.order(i, j), a.cmp(b, s));
    }
}

test "anchors at start and end" {
    var buffer = newBuffer(.local, "");
    defer buffer.deinit(gpa);
    const s = &buffer.snapshot;
    const before_start_anchor = s.anchorBefore(0);
    const after_end_anchor = s.anchorAfter(0);

    edit(&buffer, &.{ed(0, 0, "abc")});
    try expectText("abc", s);
    try testing.expectEqual(0, s.toOffset(before_start_anchor));
    try testing.expectEqual(3, s.toOffset(after_end_anchor));

    const after_start_anchor = s.anchorAfter(0);
    const before_end_anchor = s.anchorBefore(3);

    edit(&buffer, &.{ed(3, 3, "def")});
    edit(&buffer, &.{ed(0, 0, "ghi")});
    try expectText("ghiabcdef", s);
    try testing.expectEqual(0, s.toOffset(before_start_anchor));
    try testing.expectEqual(3, s.toOffset(after_start_anchor));
    try testing.expectEqual(6, s.toOffset(before_end_anchor));
    try testing.expectEqual(9, s.toOffset(after_end_anchor));
}

fn undoOrRedo(b: *Buffer, entry: *const text_.HistoryEntry) void {
    var op = b.undoOrRedo(gpa, entry.transaction.clone(gpa));
    op.deinit(gpa);
}

test "undo redo" {
    var buffer = newBuffer(.local, "1234");
    defer buffer.deinit(gpa);
    // Set group interval to zero so as to not group edits in the undo stack.
    buffer.setGroupInterval(0);

    edit(&buffer, &.{ed(1, 1, "abx")});
    edit(&buffer, &.{ed(3, 4, "yzef")});
    edit(&buffer, &.{ed(3, 5, "cd")});
    try expectText("1abcdef234", &buffer.snapshot);

    const entries = buffer.history.undo_stack.items;
    try testing.expectEqual(3, entries.len);

    undoOrRedo(&buffer, &entries[0]);
    try expectText("1cdef234", &buffer.snapshot);
    undoOrRedo(&buffer, &entries[0]);
    try expectText("1abcdef234", &buffer.snapshot);

    undoOrRedo(&buffer, &entries[1]);
    try expectText("1abcdx234", &buffer.snapshot);
    undoOrRedo(&buffer, &entries[2]);
    try expectText("1abx234", &buffer.snapshot);
    undoOrRedo(&buffer, &entries[1]);
    try expectText("1abyzef234", &buffer.snapshot);
    undoOrRedo(&buffer, &entries[2]);
    try expectText("1abcdef234", &buffer.snapshot);

    undoOrRedo(&buffer, &entries[2]);
    try expectText("1abyzef234", &buffer.snapshot);
    undoOrRedo(&buffer, &entries[0]);
    try expectText("1yzef234", &buffer.snapshot);
    undoOrRedo(&buffer, &entries[1]);
    try expectText("1234", &buffer.snapshot);
}

test "history" {
    var now: text_.Instant = 1_000 * ms;
    var buffer = newBuffer(.local, "123456");
    defer buffer.deinit(gpa);
    buffer.setGroupInterval(300 * ms);
    const s = &buffer.snapshot;

    const transaction_1 = buffer.startTransactionAt(gpa, now).?;
    edit(&buffer, &.{ed(2, 4, "cd")});
    _ = endTransactionAt(&buffer, now);
    try expectText("12cd56", s);

    _ = buffer.startTransactionAt(gpa, now);
    edit(&buffer, &.{ed(4, 5, "e")});
    _ = endTransactionAt(&buffer, now).?;
    try expectText("12cde6", s);

    now += buffer.transactionGroupInterval() + ms;
    _ = buffer.startTransactionAt(gpa, now);
    edit(&buffer, &.{ed(0, 1, "a")});
    edit(&buffer, &.{ed(1, 1, "b")});
    _ = endTransactionAt(&buffer, now).?;
    try expectText("ab2cde6", s);

    // Last transaction happened past the group interval, undo it on its own.
    undo(&buffer);
    try expectText("12cde6", s);

    // First two transactions happened within the group interval, undo them together.
    undo(&buffer);
    try expectText("123456", s);

    // Redo the first two transactions together.
    redo(&buffer);
    try expectText("12cde6", s);

    // Redo the last transaction on its own.
    redo(&buffer);
    try expectText("ab2cde6", s);

    _ = buffer.startTransactionAt(gpa, now);
    try testing.expect(endTransactionAt(&buffer, now) == null);
    undo(&buffer);
    try expectText("12cde6", s);

    // Redo stack gets cleared after performing an edit.
    _ = buffer.startTransactionAt(gpa, now);
    edit(&buffer, &.{ed(0, 0, "X")});
    _ = endTransactionAt(&buffer, now);
    try expectText("X12cde6", s);
    redo(&buffer);
    try expectText("X12cde6", s);
    undo(&buffer);
    try expectText("12cde6", s);
    undo(&buffer);
    try expectText("123456", s);

    // Transactions can be grouped manually.
    redo(&buffer);
    redo(&buffer);
    try expectText("X12cde6", s);
    buffer.groupUntilTransaction(gpa, transaction_1);
    undo(&buffer);
    try expectText("123456", s);
    redo(&buffer);
    try expectText("X12cde6", s);
}

test "finalize last transaction" {
    const now: text_.Instant = 1_000 * ms;
    var buffer = newBuffer(.local, "123456");
    defer buffer.deinit(gpa);
    buffer.history.group_interval = ms;
    const s = &buffer.snapshot;

    _ = buffer.startTransactionAt(gpa, now);
    edit(&buffer, &.{ed(2, 4, "cd")});
    _ = endTransactionAt(&buffer, now);
    try expectText("12cd56", s);

    _ = buffer.finalizeLastTransaction(gpa);
    _ = buffer.startTransactionAt(gpa, now);
    edit(&buffer, &.{ed(4, 5, "e")});
    _ = endTransactionAt(&buffer, now).?;
    try expectText("12cde6", s);

    _ = buffer.startTransactionAt(gpa, now);
    edit(&buffer, &.{ed(0, 1, "a")});
    edit(&buffer, &.{ed(1, 1, "b")});
    _ = endTransactionAt(&buffer, now).?;
    try expectText("ab2cde6", s);

    undo(&buffer);
    try expectText("12cd56", s);

    undo(&buffer);
    try expectText("123456", s);

    redo(&buffer);
    try expectText("12cd56", s);

    redo(&buffer);
    try expectText("ab2cde6", s);
}

fn expectRanges(expected: []const Range(usize), actual: []Range(usize)) !void {
    defer gpa.free(actual);
    try testing.expectEqualSlices(Range(usize), expected, actual);
}

test "edited ranges for transaction" {
    const now: text_.Instant = 1_000 * ms;
    var buffer = newBuffer(.local, "1234567");
    defer buffer.deinit(gpa);

    _ = buffer.startTransactionAt(gpa, now);
    edit(&buffer, &.{ed(2, 4, "cd")});
    edit(&buffer, &.{ed(6, 6, "efg")});
    _ = endTransactionAt(&buffer, now);
    try expectText("12cd56efg7", &buffer.snapshot);

    var tx = buffer.finalizeLastTransaction(gpa).?.clone(gpa);
    defer tx.deinit(gpa);
    try expectRanges(&.{ .init(2, 4), .init(6, 9) }, buffer.editedRangesForTransaction(dim.Offset, gpa, &tx));

    edit(&buffer, &.{ed(5, 5, "hijk")});
    try expectText("12cd5hijk6efg7", &buffer.snapshot);
    try expectRanges(&.{ .init(2, 4), .init(10, 13) }, buffer.editedRangesForTransaction(dim.Offset, gpa, &tx));

    edit(&buffer, &.{ed(4, 4, "l")});
    try expectText("12cdl5hijk6efg7", &buffer.snapshot);
    try expectRanges(&.{ .init(2, 4), .init(11, 14) }, buffer.editedRangesForTransaction(dim.Offset, gpa, &tx));
}

fn applyOp(b: *Buffer, op: *const Operation) void {
    var ops = [_]Operation{op.clone(gpa)};
    b.applyOps(gpa, &ops);
}

test "concurrent edits" {
    const text = "abcdef";
    var buffer1 = newBuffer(.init(1), text);
    defer buffer1.deinit(gpa);
    var buffer2 = newBuffer(.init(2), text);
    defer buffer2.deinit(gpa);
    var buffer3 = newBuffer(.init(3), text);
    defer buffer3.deinit(gpa);

    var buf1_op = buffer1.edit(gpa, &.{ed(1, 2, "12")});
    defer buf1_op.deinit(gpa);
    try expectText("a12cdef", &buffer1.snapshot);
    var buf2_op = buffer2.edit(gpa, &.{ed(3, 4, "34")});
    defer buf2_op.deinit(gpa);
    try expectText("abc34ef", &buffer2.snapshot);
    var buf3_op = buffer3.edit(gpa, &.{ed(5, 6, "56")});
    defer buf3_op.deinit(gpa);
    try expectText("abcde56", &buffer3.snapshot);

    applyOp(&buffer1, &buf2_op);
    applyOp(&buffer1, &buf3_op);
    applyOp(&buffer2, &buf1_op);
    applyOp(&buffer2, &buf3_op);
    applyOp(&buffer3, &buf1_op);
    applyOp(&buffer3, &buf2_op);

    try expectText("a12c34e56", &buffer1.snapshot);
    try expectText("a12c34e56", &buffer2.snapshot);
    try expectText("a12c34e56", &buffer3.snapshot);
}

// Regression test: applying a remote edit whose full-offset range partially overlaps a
// fragment that was already deleted (observed but not visible) used to leave the fragment
// unsplit, causing the rope builder to read past the end of the rope.
test "edit partially intersecting a deleted fragment" {
    var buffer = newBuffer(.init(1), "abcdefgh");
    defer buffer.deinit(gpa);

    // Delete "cde", creating a single deleted fragment at full offsets 2..5. After this the
    // fragment layout is "ab" (visible, 0..2), "cde" (deleted, 2..5), "fgh" (visible, 5..8).
    edit(&buffer, &.{ed(2, 5, "")});
    try expectText("abfgh", &buffer.snapshot);

    // A synthetic remote edit whose version includes the deletion (so the "cde" fragment
    // is observed and deleted) but whose range only partially overlaps it: it covers "b"
    // (1..2) and only "cd" (2..4), leaving "e" (4..5) out. This state arises in production
    // when concurrent edits cause different fragment splits on different replicas.
    const synthetic_timestamp: Lamport = .{ .replica_id = .init(2), .value = 10 };
    const ranges = try gpa.dupe(Range(text_.FullOffset), &.{.init(1, 4)});
    const new_text = try gpa.alloc([]const u8, 1);
    new_text[0] = try gpa.dupe(u8, "");
    var ops = [_]Operation{.{ .edit = .{
        .timestamp = synthetic_timestamp,
        .version = buffer.version(gpa),
        .ranges = ranges,
        .new_text = new_text,
    } }};

    // Without the fix this panics with "cannot summarize past end of rope" because the
    // full 3-byte "cde" fragment is consumed from the deleted rope instead of only the
    // 2-byte intersection.
    buffer.applyOps(gpa, &ops);
    try expectText("afgh", &buffer.snapshot);

    const counts = try gpa.dupe(text_.UndoCount, &.{.{ .edit_id = synthetic_timestamp, .count = std.math.maxInt(u32) }});
    var undo_op = buffer.undoOperations(gpa, counts);
    undo_op.deinit(gpa);
    try expectText("abfgh", &buffer.snapshot);
}

test "random concurrent edits" {
    for (0..100) |seed| {
        randomConcurrentEditsIter(seed, 5, 10) catch |err| {
            std.debug.print("seed {d}\n", .{seed});
            return err;
        };
    }
}

fn freeOps(ops: []Operation) void {
    for (ops) |*op| op.deinit(gpa);
    gpa.free(ops);
}

fn randomConcurrentEditsIter(seed: u64, peers: usize, operations: usize) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const rng = prng.random();

    const base_text = randomString(rng, rng.uintLessThan(usize, 10));
    defer gpa.free(base_text);
    var buffers: std.ArrayList(Buffer) = .empty;
    defer {
        for (buffers.items) |*b| b.deinit(gpa);
        buffers.deinit(gpa);
    }
    // The network draws from a copy of the generator, as upstream's `rng.clone()`.
    var network_prng = prng;
    var network = Network(Operation).init(network_prng.random());
    defer network.deinit(gpa);

    for (0..peers) |i| {
        var buffer = newBuffer(.init(@intCast(i)), base_text);
        buffer.history.group_interval = @intCast(rng.intRangeAtMost(u64, 0, 200) * ms);
        try buffers.append(gpa, buffer);
        network.addPeer(gpa, .init(@intCast(i)));
    }

    var mutation_count = operations;
    while (true) {
        const replica_index = rng.uintLessThan(usize, peers);
        const replica_id: ReplicaId = .init(@intCast(replica_index));
        const buffer = &buffers.items[replica_index];
        const choice = rng.intRangeAtMost(u8, 0, 100);
        if (choice <= 50 and mutation_count != 0) {
            var r = buffer.randomlyEdit(gpa, rng, 5);
            defer r.deinit(gpa);
            network.broadcast(gpa, buffer.replicaId(), (&r.op)[0..1]);
            mutation_count -= 1;
        } else if (choice >= 51 and choice <= 70 and mutation_count != 0) {
            const ops = buffer.randomlyUndoRedo(gpa, rng);
            defer freeOps(ops);
            network.broadcast(gpa, buffer.replicaId(), ops);
            mutation_count -= 1;
        } else if (choice >= 71 and network.hasUnreceived(replica_id)) {
            const ops = network.receive(gpa, replica_id);
            defer gpa.free(ops);
            buffer.applyOps(gpa, ops);
        }
        buffer.checkInvariants(gpa);

        if (mutation_count == 0 and network.isIdle()) break;
    }

    const first = buffers.items[0].snapshot.text(gpa);
    defer gpa.free(first);
    for (buffers.items[1..]) |*buffer| {
        expectText(first, &buffer.snapshot) catch |err| {
            std.debug.print("replica {d} text != replica 0 text\n", .{buffer.replicaId().int()});
            return err;
        };
        buffer.checkInvariants(gpa);
    }
}

test "new normalized splits large base text" {
    // ASCII text that exceeds `max_insertion_len`.
    const text = comptime repeat("abcdefghij", 10);
    var buffer = Buffer.initNormalized(gpa, .local, bufferId(), .unix, .fromSlice(gpa, text));
    defer buffer.deinit(gpa);
    try expectText(text, &buffer.snapshot);
    buffer.checkInvariants(gpa);

    // Verify anchors at various positions, including across chunk boundaries.
    for ([_]usize{ 0, 1, 15, 16, 17, 50, 99 }) |offset| {
        try testing.expectEqual(offset, buffer.snapshot.toOffset(buffer.snapshot.anchorBefore(offset)));
        try testing.expectEqual(offset, buffer.snapshot.toOffset(buffer.snapshot.anchorAfter(offset)));
    }

    // Verify editing works after a split initialization.
    edit(&buffer, &.{ed(50, 60, "XYZ")});
    try expectText(text[0..50] ++ "XYZ" ++ text[60..], &buffer.snapshot);
    buffer.checkInvariants(gpa);
}

test "new normalized splits large base text with multibyte chars" {
    // Multi-byte chars (é is 2 bytes) so that a naive byte-level split would land in the
    // middle of a character.
    const text = comptime repeat("ééééééééé", 6);
    var buffer = Buffer.initNormalized(gpa, .local, bufferId(), .unix, .fromSlice(gpa, text));
    defer buffer.deinit(gpa);
    try expectText(text, &buffer.snapshot);
    buffer.checkInvariants(gpa);

    // Every anchor resolves even though chunks had to be rounded down to a char boundary.
    var offset: usize = 0;
    while (offset < text.len) : (offset += 2) {
        try testing.expectEqual(offset, buffer.snapshot.toOffset(buffer.snapshot.anchorBefore(offset)));
    }
}

test "new normalized small text unchanged" {
    // Text that fits in a single chunk should produce exactly one fragment.
    const text = "hello world";
    var buffer = Buffer.initNormalized(gpa, .local, bufferId(), .unix, .fromSlice(gpa, text));
    defer buffer.deinit(gpa);
    try expectText(text, &buffer.snapshot);
    buffer.checkInvariants(gpa);
    const items = buffer.snapshot.fragments.items(gpa);
    defer {
        for (items) |*f| f.deinit(gpa);
        gpa.free(items);
    }
    try testing.expectEqual(1, items.len);
}

test "edit splits large insertion" {
    var buffer = newBuffer(.local, "abcdefghij");
    defer buffer.deinit(gpa);
    const large_text = comptime repeat("X", 100);
    edit(&buffer, &.{ed(3, 7, large_text)});

    const expected = "abc" ++ large_text ++ "hij";
    try expectText(expected, &buffer.snapshot);
    buffer.checkInvariants(gpa);

    // Anchors resolve throughout the buffer.
    for ([_]usize{ 0, 3, 50, 103, expected.len }) |offset| {
        try testing.expectEqual(offset, buffer.snapshot.toOffset(buffer.snapshot.anchorBefore(offset)));
    }
}

test "edit splits large insertion with multibyte chars" {
    var buffer = newBuffer(.local, "abcdefghij");
    defer buffer.deinit(gpa);
    // 4-byte chars so that naive byte splits would land mid-character.
    const large_text = comptime repeat("😀", 30);
    edit(&buffer, &.{ed(5, 5, large_text)});
    try expectText("abcde" ++ large_text ++ "fghij", &buffer.snapshot);
    buffer.checkInvariants(gpa);
}

test "edit splits large insertion among multiple edits" {
    var buffer = newBuffer(.local, "ABCDEFGHIJ");
    defer buffer.deinit(gpa);
    const large_text = comptime repeat("x", 60);
    // Three edits: small, large, small. The large one must be split while preserving the
    // positions of the surrounding edits.
    edit(&buffer, &.{ ed(1, 2, "y"), ed(4, 6, large_text), ed(9, 9, "z") });
    try expectText("AyCD" ++ large_text ++ "GHIzJ", &buffer.snapshot);
    buffer.checkInvariants(gpa);
}

test "edit splits multiple large insertions" {
    var buffer = newBuffer(.local, "ABCDE");
    defer buffer.deinit(gpa);
    const text1 = comptime repeat("a", 40);
    const text2 = comptime repeat("b", 40);
    edit(&buffer, &.{ ed(1, 2, text1), ed(3, 4, text2) });
    try expectText("A" ++ text1 ++ "C" ++ text2 ++ "E", &buffer.snapshot);
    buffer.checkInvariants(gpa);
}

test "edit undo after split" {
    var buffer = newBuffer(.local, "hello world");
    defer buffer.deinit(gpa);
    buffer.setGroupInterval(0);

    edit(&buffer, &.{ed(5, 6, comptime repeat("Z", 50))});
    buffer.checkInvariants(gpa);

    // Undo restores the original text even though the edit was split into several
    // fragments.
    undo(&buffer);
    try expectText("hello world", &buffer.snapshot);
    buffer.checkInvariants(gpa);
}

// Not upstream's: how Pilobolus merges a write from outside the editor (`editor_core`'s
// `apply_external_disk_write`). A branch tracks the file on disk; the agent's edit is made
// against it, applied to both, and undone by count without touching the human's edits.
test "external write merged through a branch" {
    var buffer = newBuffer(.local, "one\ntwo\nthree\n");
    defer buffer.deinit(gpa);
    buffer.setGroupInterval(0);
    var disk = buffer.branch(gpa);
    defer disk.deinit(gpa);
    try testing.expectEqual(ReplicaId.local_branch, disk.replicaId());

    // The human edits the first line and has not saved.
    const tx1 = buffer.startTransaction(gpa).?;
    edit(&buffer, &.{ed(0, 3, "ONE")});
    _ = endTransaction(&buffer);
    const human_anchor = buffer.snapshot.anchorBefore(1);

    // The agent rewrites the last line on disk.
    var agent_clock = Lamport.init(.agent);
    agent_clock.observe(buffer.lamport_clock);
    const timestamp = agent_clock.tick();
    const op = disk.snapshot.createEditOperation(gpa, &.{ed(8, 13, "THREE")}, timestamp);
    var to_disk = [_]Operation{.{ .edit = op.clone(gpa) }};
    disk.applyOps(gpa, &to_disk);
    var to_buffer = [_]Operation{.{ .edit = op }};
    buffer.applyOps(gpa, &to_buffer);
    try expectText("one\ntwo\nTHREE\n", &disk.snapshot);
    try expectText("ONE\ntwo\nTHREE\n", &buffer.snapshot);

    // The disk replica never saw the human's edit, so it cannot resolve the human's anchors.
    try testing.expect(buffer.snapshot.canResolve(&human_anchor));
    try testing.expect(!disk.snapshot.canResolve(&human_anchor));
    try testing.expect(disk.snapshot.canResolve(&Anchor.minForBuffer(bufferId())));
    const other_buffer: BufferId = try .init(2);
    try testing.expect(!buffer.snapshot.canResolve(&Anchor.minForBuffer(other_buffer)));

    // Undo the agent's edit alone.
    const counts = try gpa.dupe(text_.UndoCount, &.{.{ .edit_id = timestamp, .count = 1 }});
    var undo_op = buffer.undoOperations(gpa, counts);
    undo_op.deinit(gpa);
    try expectText("ONE\ntwo\nthree\n", &buffer.snapshot);

    // Merged transactions undo together.
    const tx2 = buffer.startTransaction(gpa).?;
    edit(&buffer, &.{ed(4, 7, "TWO")});
    _ = endTransaction(&buffer);
    buffer.mergeTransactions(gpa, tx2, tx1);
    undo(&buffer);
    try expectText("one\ntwo\nthree\n", &buffer.snapshot);
    redo(&buffer);
    try expectText("ONE\nTWO\nthree\n", &buffer.snapshot);
}

fn endTransaction(b: *Buffer) void {
    if (b.endTransaction(gpa)) |ended| {
        var since = ended.since;
        since.deinit(gpa);
    }
}

// Not upstream's: case folding uses the full Unicode mappings, as Rust's
// `flat_map(char::to_lowercase)`. The expected ranges are what Rust returns.
test "common prefix at position beyond simple scripts" {
    // Armenian.
    var armenian = newBuffer(.local, "a Աբ");
    defer armenian.deinit(gpa);
    try testing.expectEqual(Range(usize).init(2, 6), armenian.snapshot.commonPrefixAt(6, "աԲգ"));
    // Ὰ (U+1FBA) lowercases to ὰ (U+1F70).
    var greek = newBuffer(.local, "Ὰ");
    defer greek.deinit(gpa);
    try testing.expectEqual(Range(usize).init(0, 3), greek.snapshot.commonPrefixAt(3, "ὰν"));
    // Both sides are cut at the same byte length, so "İ" (2 bytes) never matches its
    // lowercase "i̇" (3 bytes).
    var dotted = newBuffer(.local, "x İs");
    defer dotted.deinit(gpa);
    try testing.expectEqual(Range(usize).init(5, 5), dotted.snapshot.commonPrefixAt(5, "i\u{307}st"));
}
