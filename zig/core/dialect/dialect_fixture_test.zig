//! Replays `testdata/core/dialects.jsonl`: each key through the Zig dialect must emit the
//! commands the Rust one did (compared as their Rust `Debug` text) and leave it in the same
//! mode, with the same pending input.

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
    var cases = testdata.lines(testdata.core_dialects);
    var n: usize = 0;
    var out: std.ArrayList(command.Command) = .empty;
    defer out.deinit(gpa);
    var text: std.Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    while (cases.next()) |line| : (n += 1) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const case = (try std.json.parseFromSliceLeaky(Value, arena.allocator(), line, .{})).object;
        const kind: command.DialectKind = if (std.mem.eql(u8, case.get("dialect").?.string, "Vim")) .vim else .helix;
        var dialect = Dialect.init(kind);
        defer dialect.deinit(gpa);
        for (case.get("steps").?.array.items, 0..) |step_value, i| {
            const step = step_value.object;
            errdefer std.debug.print("case {d} ({s}), step {d}: {f}\n", .{ n, @tagName(kind), i, std.json.fmt(step_value, .{}) });
            if (step.get("reset") != null) {
                dialect.reset();
            } else {
                const key = try serde.read(KeyEvent, arena.allocator(), step.get("key").?);
                out.clearRetainingCapacity();
                dialect.onKey(gpa, key, &out);
                const want = step.get("cmds").?.array.items;
                for (want, 0..) |w, j| {
                    if (j >= out.items.len) return error.TestExpectedEqual;
                    text.clearRetainingCapacity();
                    try out.items[j].format(&text.writer);
                    try t.expectEqualStrings(w.string, text.written());
                }
                try t.expectEqual(want.len, out.items.len);
            }
            try t.expectEqualStrings(step.get("mode").?.string, modeName(dialect.mode()));
            try t.expectEqual(step.get("pending").?.bool, dialect.hasPendingInput());
        }
    }
    try t.expectEqual(300, n);
}
