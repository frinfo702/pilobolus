//! Which page the preview shows: the page a `typst-preview-page` argument asks for, and the
//! search for the last page when it asks for one past the end. Kept apart from the plugin,
//! which runs only as WebAssembly, so that the tests run it natively.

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

/// Finds the page to show for a wanted one, which may be past the end: going back a page
/// at a time a few times (the document got a little shorter), then halving the gap
/// between the last page known to exist and the first known not to.
pub const Search = struct {
    /// The page to compile next.
    want: u32,
    /// The last page known to exist; 0: none yet.
    found: u32 = 0,
    /// The first page known not to exist.
    missing: ?u32 = null,
    tries: u32 = 0,

    pub const Step = union(enum) {
        /// Compile this page and pass whether it exists to `next`.
        compile: u32,
        /// Show this page, the last one that existed.
        show: u32,
        no_pages,
    };

    pub fn init(page: u32) Search {
        return .{ .want = page };
    }

    /// `exists`: whether page `want` compiled to an image.
    pub fn next(s: *Search, exists: bool) Step {
        if (exists) s.found = s.want else s.missing = s.want;
        const end = s.missing orelse return .{ .show = s.found };
        if (s.found + 1 >= end) return if (s.found == 0) .no_pages else .{ .show = s.found };
        s.want = if (s.found == 0 and s.tries < 3) end - 1 else s.found + (end - s.found) / 2;
        s.tries += 1;
        return .{ .compile = s.want };
    }
};

const t = std.testing;

/// What a search for `page` in a document of `pages` pages shows, and how many pages it
/// compiled.
fn search(page: u32, pages: u32) struct { Search.Step, u32 } {
    var s: Search = .init(page);
    var compiled: u32 = 1;
    while (true) : (compiled += 1) switch (s.next(s.want <= pages)) {
        .compile => {},
        else => |step| return .{ step, compiled },
    };
}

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

test "typst-preview: a page that exists is shown after one compile" {
    try t.expectEqual(.{ Search.Step{ .show = 3 }, 1 }, search(3, 5));
    try t.expectEqual(.{ Search.Step{ .show = 5 }, 1 }, search(5, 5));
}

test "typst-preview: the page after the last shows the last" {
    // `next` on the last page: one compile past it, one back.
    try t.expectEqual(.{ Search.Step{ .show = 5 }, 2 }, search(6, 5));
    // A document a few pages shorter: back a page at a time.
    try t.expectEqual(.{ Search.Step{ .show = 5 }, 3 }, search(7, 5));
}

test "typst-preview: a page far past the end halves the gap" {
    try t.expectEqual(Search.Step{ .show = 5 }, search(1000, 5)[0]);
    try t.expectEqual(Search.Step{ .show = 1 }, search(1000, 1)[0]);
    // Three steps back, then a bisection: about log2(1000) more, not a thousand.
    try t.expect(search(1000, 5)[1] < 20);
    try t.expectEqual(Search.Step{ .show = 996 }, search(1000, 996)[0]);
}

test "typst-preview: a document without pages" {
    try t.expectEqual(Search.Step.no_pages, search(1, 0)[0]);
    try t.expectEqual(Search.Step.no_pages, search(10, 0)[0]);
}
