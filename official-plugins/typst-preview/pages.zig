//! Which page `:typst-preview-page` asks to jump to. Kept apart from the plugin, which
//! runs only as WebAssembly, so that the tests run it natively.

const std = @import("std");

/// The page `how` (`next`, empty, `prev` or a number) asks for, from page `current`.
pub fn wanted(current: u32, how: []const u8) error{ NotAPage, PageZero }!u32 {
    const want: u32 = if (std.mem.eql(u8, how, "next") or how.len == 0)
        current +| 1
    else if (std.mem.eql(u8, how, "prev"))
        @max(current, 2) - 1
    else
        std.fmt.parseInt(u32, how, 10) catch return error.NotAPage;
    return if (want == 0) error.PageZero else want;
}

const t = std.testing;

test "typst-preview: a page argument" {
    try t.expectEqual(4, try wanted(3, "next"));
    try t.expectEqual(4, try wanted(3, ""));
    try t.expectEqual(2, try wanted(3, "prev"));
    try t.expectEqual(1, try wanted(1, "prev"));
    try t.expectEqual(7, try wanted(3, "7"));
    try t.expectError(error.PageZero, wanted(3, "0"));
    try t.expectError(error.NotAPage, wanted(3, "last"));
    try t.expectError(error.NotAPage, wanted(3, "-1"));
}
