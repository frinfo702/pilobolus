//! Timing and JSON output shared by the benchmarks. Criterion's warmup and statistical
//! sampling are not reproduced: each case runs a warmup call, then a fixed number of samples
//! (each a small batch), and reports the median and mean of the per-call times.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Timing = struct { mean_ns: u64, median_ns: u64 };
pub const Result = struct { name: []const u8, mean_ns: u64, median_ns: u64 };

/// One operation, repeated `samples` times in batches of `batch`; the clock is read once per
/// batch, so its cost is small next to the fastest cases.
pub fn time(gpa: Allocator, io: Io, ctx: anytype, comptime routine: anytype, samples: usize, batch: usize) !Timing {
    routine(ctx);
    const times = try gpa.alloc(u64, samples);
    defer gpa.free(times);
    for (times) |*slot| {
        const started = Io.Clock.Timestamp.now(io, .awake);
        for (0..batch) |_| routine(ctx);
        const elapsed = started.durationTo(Io.Clock.Timestamp.now(io, .awake));
        slot.* = @intCast(@divTrunc(elapsed.raw.nanoseconds, batch));
    }
    std.mem.sort(u64, times, {}, std.sort.asc(u64));
    var sum: u128 = 0;
    for (times) |t| sum += t;
    return .{ .mean_ns = @intCast(sum / times.len), .median_ns = times[times.len / 2] };
}

/// Like `time`, for a routine that needs a fresh state per sample: `setup` and `teardown`
/// run outside the timed region.
pub fn timeWithSetup(gpa: Allocator, io: Io, comptime setup: anytype, comptime teardown: anytype, comptime routine: anytype, samples: usize) !Timing {
    const times = try gpa.alloc(u64, samples);
    defer gpa.free(times);
    for (times) |*slot| {
        var state = try setup(gpa, io);
        defer teardown(gpa, io, &state);
        const started = Io.Clock.Timestamp.now(io, .awake);
        routine(&state);
        const elapsed = started.durationTo(Io.Clock.Timestamp.now(io, .awake));
        slot.* = @intCast(elapsed.raw.nanoseconds);
    }
    std.mem.sort(u64, times, {}, std.sort.asc(u64));
    var sum: u128 = 0;
    for (times) |t| sum += t;
    return .{ .mean_ns = @intCast(sum / times.len), .median_ns = times[times.len / 2] };
}

pub const Results = struct {
    gpa: Allocator,
    items: std.ArrayList(Result) = .empty,

    pub fn init(gpa: Allocator) Results {
        return .{ .gpa = gpa };
    }

    pub fn deinit(r: *Results) void {
        for (r.items.items) |result| r.gpa.free(result.name);
        r.items.deinit(r.gpa);
    }

    pub fn add(r: *Results, name: []const u8, timing: Timing) !void {
        const owned = try r.gpa.dupe(u8, name);
        errdefer r.gpa.free(owned);
        try r.items.append(r.gpa, .{ .name = owned, .mean_ns = timing.mean_ns, .median_ns = timing.median_ns });
    }

    pub fn addSized(r: *Results, name: []const u8, size: usize, timing: Timing) !void {
        const owned = try std.fmt.allocPrint(r.gpa, "{s}/{d}", .{ name, size });
        errdefer r.gpa.free(owned);
        try r.items.append(r.gpa, .{ .name = owned, .mean_ns = timing.mean_ns, .median_ns = timing.median_ns });
    }

    /// `note` is written as-is: it must not contain quotes, backslashes or control
    /// characters (it is a developer-written literal).
    pub fn write(r: *const Results, out: *std.Io.Writer, note: []const u8) !void {
        try out.print("{{\n  \"note\": \"{s}\",\n  \"benches\": {{\n", .{note});
        for (r.items.items, 0..) |result, i| {
            try out.print("    \"{s}\": {{\"mean_ns\": {d}, \"median_ns\": {d}}}{s}\n", .{
                result.name,
                result.mean_ns,
                result.median_ns,
                if (i + 1 < r.items.items.len) "," else "",
            });
        }
        try out.writeAll("  }\n}\n");
    }
};
