//! Number parsing as Rust's `str::parse` does it, for escape sequence parameters: an
//! optional `+` and ASCII digits, nothing else (no sign, no `_`, no blanks).

const std = @import("std");

pub fn decimal(comptime T: type, s: []const u8) ?T {
    const digits = if (std.mem.startsWith(u8, s, "+")) s[1..] else s;
    if (digits.len == 0) return null;
    var n: T = 0;
    for (digits) |c| {
        if (c < '0' or c > '9') return null;
        n = std.math.mul(T, n, 10) catch return null;
        n = std.math.add(T, n, c - '0') catch return null;
    }
    return n;
}

test "parses like Rust's str::parse" {
    const t = std.testing;
    try t.expectEqual(42, decimal(u16, "42"));
    try t.expectEqual(7, decimal(u16, "+7"));
    try t.expectEqual(null, decimal(u16, ""));
    try t.expectEqual(null, decimal(u16, "+"));
    try t.expectEqual(null, decimal(u16, "-1"));
    try t.expectEqual(null, decimal(u16, "1_0"));
    try t.expectEqual(null, decimal(u16, "65536"));
}
