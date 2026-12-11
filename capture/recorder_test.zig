//! Replays `testdata/capture/recorder.jsonl`: each case drives a `Recorder` step by step and
//! must emit, after every step, exactly the events the Rust recorder did (how output is split
//! into events included), and report the same working directory and screen.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const testdata = @import("../testdata.zig");
const serde = @import("../protocol/root.zig").serde;
const CaptureEvent = @import("../protocol/root.zig").events.CaptureEvent;
const Recorder = @import("recorder.zig").Recorder;

test "the recorder matches the Rust fixtures" {
    var cases = testdata.lines(testdata.capture_recorder);
    var n: usize = 0;
    while (cases.next()) |line| : (n += 1) try replayCase(std.testing.allocator, line, .report);
    try std.testing.expect(n >= 150);
}

test "a fixture mismatch is caught" {
    // The replay must notice a wrong event: feed one case a different stream.
    const case =
        \\{"name":"m","id_base":0,"steps":[{"op":{"start":{"command":"x","cwd":null}},"events":[{"kind":"start","id":0,"command":"x"}],"cwd":null,"alt":false},{"op":{"feed":[97,10]},"events":[{"kind":"output","id":0,"text":"b\n"}],"cwd":null,"alt":false}]}
    ;
    try std.testing.expectError(error.EventsMismatch, replayCase(std.testing.allocator, case, .quiet));
}

const Reporting = enum { report, quiet };

fn replayCase(gpa: Allocator, line: []const u8, reporting: Reporting) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // Numbers stay text: ids reach `u64::MAX`, past what `std.json` holds as an integer.
    const root = try std.json.parseFromSliceLeaky(Value, a, line, .{ .parse_numbers = false });
    const name = root.object.get("name").?.string;
    const id_base = try int(u64, root.object.get("id_base").?);

    var r: Recorder = .init(gpa, id_base);
    defer r.deinit();
    for (root.object.get("steps").?.array.items, 0..) |step, i| {
        runStep(&r, a, step.object, reporting) catch |err| {
            if (reporting == .report) std.debug.print("case {s}, step {d}: {t}\n", .{ name, i, err });
            return err;
        };
    }
}

fn runStep(r: *Recorder, a: Allocator, step: std.json.ObjectMap, reporting: Reporting) !void {
    const op = step.get("op").?.object;
    const kind = op.keys()[0];
    const arg = op.values()[0];
    const events: []const CaptureEvent = if (std.mem.eql(u8, kind, "feed")) blk: {
        const bytes = try a.alloc(u8, arg.array.items.len);
        for (bytes, arg.array.items) |*b, v| b.* = try int(u8, v);
        break :blk try r.feed(bytes);
    } else if (std.mem.eql(u8, kind, "start")) blk: {
        const cwd = arg.object.get("cwd").?;
        break :blk try r.startCommand(arg.object.get("command").?.string, if (cwd == .string) cwd.string else null);
    } else if (std.mem.eql(u8, kind, "end"))
        try r.endCommand(if (arg == .null) null else try int(i32, arg))
    else if (std.mem.eql(u8, kind, "width")) blk: {
        r.setWidth(try int(u16, arg));
        break :blk &.{};
    } else return error.UnknownOp;

    var json: std.Io.Writer.Allocating = .init(a);
    try serde.write(&json.writer, events);
    const got = try std.json.parseFromSliceLeaky(Value, a, json.written(), .{ .parse_numbers = false });
    if (!testdata.jsonEql(got, step.get("events").?)) {
        if (reporting == .report) std.debug.print("got {s}\n", .{json.written()});
        return error.EventsMismatch;
    }
    const want_cwd = step.get("cwd").?;
    if (want_cwd == .string) {
        try std.testing.expectEqualStrings(want_cwd.string, r.cwd() orelse return error.CwdMismatch);
    } else if (r.cwd() != null) return error.CwdMismatch;
    try std.testing.expectEqual(step.get("alt").?.bool, r.inAltScreen());
}

fn int(comptime T: type, v: Value) !T {
    return std.fmt.parseInt(T, v.number_string, 10);
}
