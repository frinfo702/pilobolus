//! A message for the user, without the logging prefix.

const std = @import("std");

pub fn note(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch return;
    var rest = msg;
    while (rest.len > 0) {
        const n = std.c.write(2, rest.ptr, rest.len);
        if (n <= 0) return;
        rest = rest[@intCast(n)..];
    }
}
