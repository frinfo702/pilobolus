//! Replays `testdata/core/dialects.jsonl`: each key through the Zig dialect must emit the
//! commands the fixture records (compared as their Rust `Debug` text) and leave it in the
//! same mode, with the same pending input. The fixture started as the Rust one's; cases
//! whose behavior was corrected since record the Zig behavior. `PB_UPDATE_FIXTURES=1`
//! rewrites it from the current implementation.

const std = @import("std");
const t = std.testing;
const Value = std.json.Value;
const testdata = @import("../../testdata.zig");
const serde = @import("../../protocol/serde.zig");
const KeyEvent = @import("../../protocol/input.zig").KeyEvent;
const command = @import("../command.zig");
const Dialect = @import("dialect.zig").Dialect;

fn modeName(m: command.Mode) []const u8 {
    return switch (m) {
        .normal => "Normal",
        .select => "Select",
        .insert => "Insert",
    };
}

test "dialects match the Rust fixtures" {
    const gpa = t.allocator;
    const update = if (std.c.getenv("PB_UPDATE_FIXTURES")) |v| std.mem.eql(u8, std.mem.span(v), "1") else false;
    var cases = testdata.lines(testdata.core_dialects);
    var n: usize = 0;
    var out: std.ArrayList(command.Command) = .empty;
    defer out.deinit(gpa);
    var text: std.Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    var file: std.ArrayList(u8) = .empty;
    defer file.deinit(gpa);
    while (cases.next()) |line| : (n += 1) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const root = try std.json.parseFromSliceLeaky(Value, arena.allocator(), line, .{});
        const case = root.object;
        const kind: command.DialectKind = if (std.mem.eql(u8, case.get("dialect").?.string, "Vim")) .vim else .helix;
        var dialect = Dialect.init(kind);
        defer dialect.deinit(gpa);
        // Preserve the fixture's key order: update the parsed steps in place.
        const steps = root.object.getPtr("steps").?.array.items;
        for (steps, 0..) |*step_value, i| {
            const step = step_value.object;
            errdefer std.debug.print("case {d} ({s}), step {d}: {f}\n", .{ n, @tagName(kind), i, std.json.fmt(step_value.*, .{}) });
            if (step.get("reset") != null) {
                dialect.reset();
            } else {
                const key = try serde.read(KeyEvent, arena.allocator(), step.get("key").?);
                out.clearRetainingCapacity();
                dialect.onKey(gpa, key, &out);
                if (update) {
                    var cmds = std.json.Array.init(arena.allocator());
                    for (out.items) |cmd| {
                        text.clearRetainingCapacity();
                        try cmd.format(&text.writer);
                        try cmds.append(.{ .string = try arena.allocator().dupe(u8, text.written()) });
                    }
                    try step_value.object.put(arena.allocator(), "cmds", .{ .array = cmds });
                } else {
                    const want = step.get("cmds").?.array.items;
                    for (want, 0..) |w, j| {
                        if (j >= out.items.len) return error.TestExpectedEqual;
                        text.clearRetainingCapacity();
                        try out.items[j].format(&text.writer);
                        try t.expectEqualStrings(w.string, text.written());
                    }
                    try t.expectEqual(want.len, out.items.len);
                }
            }
            try step_value.object.put(arena.allocator(), "mode", .{ .string = modeName(dialect.mode()) });
            try step_value.object.put(arena.allocator(), "pending", .{ .bool = dialect.hasPendingInput() });
        }
        if (update) {
            var encoded: std.Io.Writer.Allocating = .init(gpa);
            defer encoded.deinit();
            try std.json.Stringify.value(root, .{}, &encoded.writer);
            try file.appendSlice(gpa, encoded.written());
            try file.append(gpa, '\n');
        }
    }
    try t.expectEqual(300, n);
    if (update) try std.Io.Dir.cwd().writeFile(t.io, .{ .sub_path = "testdata/core/dialects.jsonl", .data = file.items });
}
