//! Replays `testdata/core/regex.jsonl`: each pattern must answer as Rust's `regex` crate did,
//! and `\d` must match exactly the scalars it does.

const std = @import("std");
const t = std.testing;
const testdata = @import("../../testdata.zig");
const regex = @import("../../regex/regex.zig");
const Regex = regex.Regex;

test "regexes match the Rust fixtures" {
    const gpa = t.allocator;
    var lines = testdata.lines(testdata.core_regex);
    var patterns: usize = 0;
    var digit_checked = false;
    var scratch: regex.Scratch = .init(gpa);
    defer scratch.deinit();
    while (lines.next()) |line| {
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, line, .{});
        defer parsed.deinit();
        const case = parsed.value.object;
        if (case.get("digit_runs")) |runs| {
            var digit = try Regex.compile(gpa, "^\\d$", .{});
            defer digit.deinit();
            var buf: [4]u8 = undefined;
            var next: u21 = 0;
            for (runs.array.items) |run| {
                const first: u21 = @intCast(run.array.items[0].integer);
                const last: u21 = @intCast(run.array.items[1].integer);
                var cp = next;
                while (cp <= last) : (cp += 1) {
                    if (cp >= 0xD800 and cp <= 0xDFFF) continue;
                    const len = try std.unicode.utf8Encode(cp, &buf);
                    t.expectEqual(cp >= first, digit.isMatch(&scratch, buf[0..len])) catch |err| {
                        std.debug.print("\\d on U+{X}\n", .{cp});
                        return err;
                    };
                }
                next = last + 1;
            }
            var cp = next;
            while (cp <= 0x10FFFF) : (cp += 1) {
                if (cp >= 0xD800 and cp <= 0xDFFF) continue;
                const len = try std.unicode.utf8Encode(cp, &buf);
                try t.expect(!digit.isMatch(&scratch, buf[0..len]));
            }
            digit_checked = true;
            continue;
        }
        const pattern = case.get("pattern").?.string;
        var re = try Regex.compile(gpa, pattern, .{});
        defer re.deinit();
        for (case.get("checks").?.array.items) |check| {
            const text = check.array.items[0].string;
            t.expectEqual(check.array.items[1].bool, re.isMatch(&scratch, text)) catch |err| {
                std.debug.print("pattern {s} on {f}\n", .{ pattern, std.json.fmt(text, .{}) });
                return err;
            };
        }
        patterns += 1;
    }
    try t.expect(digit_checked);
    try t.expectEqual(23, patterns);
}
