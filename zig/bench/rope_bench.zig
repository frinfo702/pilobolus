//! The rope benchmarks from `crates/rope/benches/rope_benchmark.rs`, timed on the Zig port
//! against the Rust numbers in `zig/bench/baseline.json`.
//!
//! ```sh
//! zig build bench -Doptimize=ReleaseFast > zig-bench.json
//! python3 zig/bench/compare.py zig/bench/baseline.json zig-bench.json
//! ```
//!
//! Build in release: the debug build is far slower and the numbers mean nothing next to
//! criterion's release ones. This runs as an executable, not a test, so the rope's test-only
//! invariant checks stay out of the measurement.
//!
//! Criterion's warmup and statistical sampling are not reproduced: each case runs a warmup
//! call, then a fixed number of samples (each a small batch), and reports the median and mean
//! of the per-call times. The random text uses Zig's PRNG, not `rand`'s, so the inputs differ;
//! compare the numbers within reach, not to the nanosecond.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const pb = @import("pilobolus");
const Rope = pb.rope.Rope;
const Bias = pb.rope.Bias;
const Point = pb.rope.Point;
const random_text = pb.rope.random_text;
const harness = @import("harness.zig");

const seed = 9999;
const KB = 1024;
const sizes = [_]usize{ 4 * KB, 64 * KB };
const range_max_len = 50;

const Range = struct { start: usize, end: usize };

const PushCtx = struct { gpa: Allocator, text: []const u8 };
fn push(c: *const PushCtx) void {
    var r = Rope.init(c.gpa);
    defer r.deinit(c.gpa);
    for (0..10) |_| r.push(c.gpa, c.text);
}

const AppendCtx = struct { gpa: Allocator, ropes: []Rope };
fn append(c: *const AppendCtx) void {
    var r = Rope.init(c.gpa);
    defer r.deinit(c.gpa);
    for (c.ropes) |*other| r.append(c.gpa, other.clone(c.gpa));
}

const SliceCtx = struct { gpa: Allocator, rope: *const Rope, ranges: []const Range };
fn slice(c: *const SliceCtx) void {
    for (c.ranges) |range| {
        var s = c.rope.slice(c.gpa, range.start, range.end);
        s.deinit(c.gpa);
    }
}

const BytesCtx = struct { rope: *const Rope, ranges: []const Range };
fn bytes(c: *const BytesCtx) void {
    var count: usize = 0;
    for (c.ranges) |range| {
        var it = c.rope.bytesInRange(range.start, range.end);
        while (it.next()) |_| count += 1;
    }
    std.mem.doNotOptimizeAway(count);
}

const CharsCtx = struct { rope: *const Rope };
fn chars(c: *const CharsCtx) void {
    var it = c.rope.chars();
    std.mem.doNotOptimizeAway(it.count());
}

const ClipPointCtx = struct { rope: *const Rope, points: []const Point };
fn clipPoint(c: *const ClipPointCtx) void {
    for (c.points) |p| {
        std.mem.doNotOptimizeAway(c.rope.clipPoint(p, .left));
        std.mem.doNotOptimizeAway(c.rope.clipPoint(p, .right));
    }
}

const PointToOffsetCtx = struct { rope: *const Rope, points: []const Point };
fn pointToOffset(c: *const PointToOffsetCtx) void {
    for (c.points) |p| std.mem.doNotOptimizeAway(c.rope.pointToOffset(p));
}

const CursorCtx = struct { gpa: Allocator, rope: *const Rope, offsets: []const usize };
fn cursor(c: *const CursorCtx) void {
    for (c.offsets) |offset| {
        var cur = c.rope.cursor(c.gpa, offset);
        cur.deinit();
    }
}

const AppendManyCtx = struct { gpa: Allocator, small: Rope };
fn appendManySmallToLarge(c: *const AppendManyCtx) void {
    var r = Rope.init(c.gpa);
    defer r.deinit(c.gpa);
    for (0..100_000) |_| r.append(c.gpa, c.small.clone(c.gpa));
}
fn appendManyLargeToSmall(c: *const AppendManyCtx) void {
    var r = Rope.init(c.gpa);
    defer r.deinit(c.gpa);
    for (0..100_000) |_| {
        const large = r;
        r = c.small.clone(c.gpa);
        r.append(c.gpa, large);
    }
}

const Data = struct {
    text: []u8,
    rope: Rope,
    five: []Rope,
    ranges: []Range,
    points: []Point,
    offsets: []usize,

    fn init(gpa: Allocator, rng: std.Random, size: usize) !Data {
        const text = random_text.randomStringWithUtf8Len(gpa, rng, size);
        errdefer gpa.free(text);
        var data: Data = .{
            .text = text,
            .rope = Rope.fromSlice(gpa, text),
            .five = try gpa.alloc(Rope, 5),
            .ranges = &.{},
            .points = &.{},
            .offsets = &.{},
        };
        for (data.five) |*r| r.* = Rope.fromSlice(gpa, random_text.randomStringWithUtf8Len(gpa, rng, size));
        errdefer data.deinit(gpa);

        var ranges: std.ArrayList(Range) = .empty;
        errdefer ranges.deinit(gpa);
        var start: usize = 0;
        for (0..data.rope.len() / range_max_len) |_| {
            const range_start = data.rope.clipOffset(rng.intRangeAtMost(usize, start, start + range_max_len), .left);
            const range_end = data.rope.clipOffset(rng.intRangeLessThan(usize, range_start, range_start + range_max_len), .right);
            if (range_end > range_start) try ranges.append(gpa, .{ .start = range_start, .end = range_end });
            start = range_end + 1;
        }
        data.ranges = try ranges.toOwnedSlice(gpa);

        const num_points = data.rope.len() / 10;
        data.points = try gpa.alloc(Point, num_points);
        for (data.points) |*p| p.* = data.rope.offsetToPoint(rng.intRangeLessThan(usize, 0, data.rope.len()));
        data.offsets = try gpa.alloc(usize, num_points);
        for (data.offsets) |*o| o.* = rng.intRangeLessThan(usize, 0, data.rope.len());
        return data;
    }

    fn deinit(d: *Data, gpa: Allocator) void {
        gpa.free(d.text);
        d.rope.deinit(gpa);
        for (d.five) |*r| r.deinit(gpa);
        gpa.free(d.five);
        gpa.free(d.ranges);
        gpa.free(d.points);
        gpa.free(d.offsets);
    }
};

pub fn run(gpa: Allocator, io: Io, results: *harness.Results) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const rng = prng.random();

    var data: [sizes.len]Data = undefined;
    var data_len: usize = 0;
    defer for (data[0..data_len]) |*d| d.deinit(gpa);
    for (sizes, 0..) |size, i| {
        data[i] = try Data.init(gpa, rng, size);
        data_len += 1;
    }

    for (data[0..data_len], sizes) |*d, size| {
        var push_ctx = PushCtx{ .gpa = gpa, .text = d.text };
        try results.addSized("push", size, try harness.time(gpa, io, &push_ctx, push, 10, 5));
        var append_ctx = AppendCtx{ .gpa = gpa, .ropes = d.five };
        try results.addSized("append", size, try harness.time(gpa, io, &append_ctx, append, 10, 5));
        var slice_ctx = SliceCtx{ .gpa = gpa, .rope = &d.rope, .ranges = d.ranges };
        try results.addSized("slice", size, try harness.time(gpa, io, &slice_ctx, slice, 10, 5));
        var bytes_ctx = BytesCtx{ .rope = &d.rope, .ranges = d.ranges };
        try results.addSized("bytes_in_range", size, try harness.time(gpa, io, &bytes_ctx, bytes, 10, 5));
        var chars_ctx = CharsCtx{ .rope = &d.rope };
        try results.addSized("chars", size, try harness.time(gpa, io, &chars_ctx, chars, 10, 5));
        var clip_ctx = ClipPointCtx{ .rope = &d.rope, .points = d.points };
        try results.addSized("clip_point", size, try harness.time(gpa, io, &clip_ctx, clipPoint, 10, 5));
        var pto_ctx = PointToOffsetCtx{ .rope = &d.rope, .points = d.points };
        try results.addSized("point_to_offset", size, try harness.time(gpa, io, &pto_ctx, pointToOffset, 10, 5));
        var cursor_ctx = CursorCtx{ .gpa = gpa, .rope = &d.rope, .offsets = d.offsets };
        try results.addSized("cursor", size, try harness.time(gpa, io, &cursor_ctx, cursor, 10, 5));
    }

    const small_text: [128]u8 = @splat('A');
    var many_ctx = AppendManyCtx{ .gpa = gpa, .small = Rope.fromSlice(gpa, &small_text) };
    defer many_ctx.small.deinit(gpa);
    try results.add("append many/small to large", try harness.time(gpa, io, &many_ctx, appendManySmallToLarge, 5, 1));
    try results.add("append many/large to small", try harness.time(gpa, io, &many_ctx, appendManyLargeToSmall, 5, 1));
}
