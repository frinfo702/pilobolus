//! Page navigation and cursor-to-page mapping for `typst-preview`. Kept apart from the
//! plugin, which runs only as WebAssembly, so that the tests run it natively.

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

/// Maps 0-based source lines to 1-based compiled pages using:
/// 1. Exact `(line, page)` heading anchors from `typst eval` (inspired by `typst-ide`'s
///    `jump_from_cursor`), when available.
/// 2. Explicit `#pagebreak(...)` boundaries and proportional interpolation between anchors.
pub const PageMap = struct {
    pub const SourceHeading = struct {
        line: u32,
        level: u32,
    };

    pub const HeadingPage = struct {
        level: u32,
        page: u32,
    };

    pub const Anchor = struct {
        line: u32,
        page: u32,
    };

    /// 0-based starting line of each `#pagebreak(...)` section (always starts with 0 when populated).
    starts: std.ArrayList(u32) = .empty,
    /// Headings parsed from the source in document order.
    headings: std.ArrayList(SourceHeading) = .empty,
    /// Exact `(line, page)` anchors matched from compiled `query(heading)` output.
    anchors: std.ArrayList(Anchor) = .empty,
    /// Total number of lines in the source buffer (at least 1).
    total_lines: u32 = 1,

    pub fn deinit(m: *PageMap, gpa: std.mem.Allocator) void {
        m.starts.deinit(gpa);
        m.headings.deinit(gpa);
        m.anchors.deinit(gpa);
    }

    pub fn update(m: *PageMap, gpa: std.mem.Allocator, src: []const u8) void {
        m.starts.clearRetainingCapacity();
        m.headings.clearRetainingCapacity();
        m.anchors.clearRetainingCapacity();
        m.starts.append(gpa, 0) catch return;
        var line: u32 = 0;
        var in_fence = false;
        var it = std.mem.splitScalar(u8, src, '\n');
        while (it.next()) |raw| : (line += 1) {
            const trimmed = std.mem.trim(u8, raw, " \t\r");
            if (std.mem.startsWith(u8, trimmed, "```")) {
                in_fence = !in_fence;
                continue;
            }
            if (in_fence or std.mem.startsWith(u8, trimmed, "//")) continue;
            if (hasPagebreak(trimmed)) {
                m.starts.append(gpa, line + 1) catch break;
            }
            if (headingLevel(trimmed)) |lvl| {
                m.headings.append(gpa, .{ .line = line, .level = lvl }) catch {};
            }
        }
        m.total_lines = @max(line, 1);
    }

    /// Matches compiled `query(heading)` results against source headings in order by level
    /// to establish exact `(line, page)` anchors.
    pub fn applyHeadingPages(m: *PageMap, gpa: std.mem.Allocator, compiled: []const HeadingPage) void {
        m.anchors.clearRetainingCapacity();
        var ci: usize = 0;
        var last_page: u32 = 1;
        for (m.headings.items) |sh| {
            var match: ?usize = null;
            for (compiled[ci..], ci..) |ch, idx| {
                if (ch.level == sh.level and ch.page >= last_page) {
                    match = idx;
                    break;
                }
            }
            if (match) |idx| {
                const page = @max(compiled[idx].page, 1);
                m.anchors.append(gpa, .{ .line = sh.line, .page = page }) catch break;
                last_page = page;
                ci = idx + 1;
            }
        }
    }

    pub fn pageForLine(m: *const PageMap, line: u32, total_pages: u32) u32 {
        if (total_pages <= 1) return 1;

        var lo_line: u32 = 0;
        var lo_page: u32 = 1;
        var hi_line: u32 = m.total_lines;
        var hi_page: u32 = total_pages;

        for (m.anchors.items) |a| {
            const clamped_page = std.math.clamp(a.page, 1, total_pages);
            if (a.line <= line) {
                lo_line = a.line;
                lo_page = clamped_page;
            } else {
                hi_line = a.line;
                hi_page = @max(clamped_page, lo_page);
                break;
            }
        }
        if (lo_page >= hi_page) return lo_page;
        return m.interpolateRange(lo_line, hi_line, lo_page, hi_page, line);
    }

    fn interpolateRange(m: *const PageMap, lo_line: u32, hi_line: u32, lo_page: u32, hi_page: u32, line: u32) u32 {
        const span_pages: u32 = hi_page - lo_page + 1;
        if (span_pages <= 1) return lo_page;

        // Collect `#pagebreak()` section starts inside `(lo_line, hi_line)`.
        var sec_buf: [64]u32 = undefined;
        var n_sec: usize = 1;
        sec_buf[0] = lo_line;
        for (m.starts.items) |s| {
            if (s > lo_line and s < hi_line and n_sec < sec_buf.len) {
                sec_buf[n_sec] = s;
                n_sec += 1;
            }
        }
        const starts = sec_buf[0..n_sec];

        var sec_idx: u32 = 0;
        for (starts, 0..) |s, i| {
            if (line >= s) sec_idx = @intCast(i) else break;
        }
        const n_sec_u32: u32 = @intCast(n_sec);
        if (n_sec_u32 >= span_pages) {
            return @min(lo_page + sec_idx, hi_page);
        }

        const extra: u64 = span_pages - n_sec_u32;
        const range_lines: u64 = @max(hi_line -| lo_line, 1);
        var page_start: u32 = lo_page;
        var assigned: u32 = 0;
        for (0..n_sec) |i| {
            const s = starts[i];
            const e = if (i + 1 < n_sec) starts[i + 1] else hi_line;
            const sec_len: u64 = @max(e -| s, 1);
            const remaining_secs: u32 = n_sec_u32 - 1 - @as(u32, @intCast(i));
            const sec_pages: u32 = if (i + 1 == n_sec)
                span_pages - assigned
            else
                @min(
                    span_pages - assigned - remaining_secs,
                    1 + @as(u32, @intCast((extra * sec_len + range_lines / 2) / range_lines)),
                );
            if (i == sec_idx) {
                const offset: u64 = line -| s;
                const sub: u32 = @intCast((offset * sec_pages) / sec_len);
                return @min(page_start + @min(sub, sec_pages - 1), hi_page);
            }
            page_start += sec_pages;
            assigned += sec_pages;
        }
        return hi_page;
    }
};

fn hasPagebreak(trimmed: []const u8) bool {
    return std.mem.indexOf(u8, trimmed, "#pagebreak(") != null or
        std.mem.startsWith(u8, trimmed, "pagebreak(");
}

fn headingLevel(trimmed: []const u8) ?u32 {
    if (trimmed.len >= 2 and trimmed[0] == '=') {
        var lvl: u32 = 0;
        while (lvl < trimmed.len and trimmed[lvl] == '=') : (lvl += 1) {}
        if (lvl > 0 and lvl < trimmed.len and (trimmed[lvl] == ' ' or trimmed[lvl] == '\t')) {
            return lvl;
        }
    }
    if (std.mem.startsWith(u8, trimmed, "#heading(")) return 1;
    return null;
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

test "typst-preview: pageForLine with explicit pagebreaks" {
    var pm: PageMap = .{};
    defer pm.deinit(t.allocator);
    const src =
        \\= Page 1
        \\body
        \\// #pagebreak() commented out
        \\#pagebreak()
        \\= Page 2
        \\#pagebreak()
        \\= Page 3
    ;
    pm.update(t.allocator, src);
    try t.expectEqual(@as(u32, 1), pm.pageForLine(0, 3));
    try t.expectEqual(@as(u32, 1), pm.pageForLine(3, 3));
    try t.expectEqual(@as(u32, 2), pm.pageForLine(4, 3));
    try t.expectEqual(@as(u32, 2), pm.pageForLine(5, 3));
    try t.expectEqual(@as(u32, 3), pm.pageForLine(6, 3));
}

test "typst-preview: pageForLine proportional without pagebreaks" {
    var pm: PageMap = .{};
    defer pm.deinit(t.allocator);
    // 4 lines -> 4 pages => 1 line per page.
    pm.update(t.allocator, "a\nb\nc\nd");
    try t.expectEqual(@as(u32, 1), pm.pageForLine(0, 4));
    try t.expectEqual(@as(u32, 2), pm.pageForLine(1, 4));
    try t.expectEqual(@as(u32, 3), pm.pageForLine(2, 4));
    try t.expectEqual(@as(u32, 4), pm.pageForLine(3, 4));
}

test "typst-preview: pageForLine mixes pagebreaks and multi-page sections" {
    var pm: PageMap = .{};
    defer pm.deinit(t.allocator);
    // Section 0: 6 lines (0..5), Section 1: 2 lines (6..7). With 4 pages => 3 pages + 1 page.
    pm.update(t.allocator, "1\n2\n3\n4\n5\n#pagebreak()\n7\n8");
    try t.expectEqual(@as(u32, 1), pm.pageForLine(0, 4));
    try t.expectEqual(@as(u32, 2), pm.pageForLine(2, 4));
    try t.expectEqual(@as(u32, 3), pm.pageForLine(4, 4));
    try t.expectEqual(@as(u32, 4), pm.pageForLine(6, 4));
    try t.expectEqual(@as(u32, 4), pm.pageForLine(7, 4));
}

test "typst-preview: pageForLine uses exact heading anchors from typst eval" {
    var pm: PageMap = .{};
    defer pm.deinit(t.allocator);
    // Natural page breaks (no `#pagebreak()`), 10-page document where headings land on pages 1, 4, 8.
    const src =
        \\= Intro
        \\line 1
        \\line 2
        \\== Background
        \\line 4
        \\line 5
        \\line 6
        \\= Method
        \\line 8
        \\line 9
    ;
    pm.update(t.allocator, src);
    pm.applyHeadingPages(t.allocator, &.{
        .{ .level = 1, .page = 1 },
        .{ .level = 2, .page = 4 },
        .{ .level = 1, .page = 8 },
    });
    try t.expectEqual(@as(u32, 1), pm.pageForLine(0, 10));
    try t.expectEqual(@as(u32, 4), pm.pageForLine(3, 10));
    try t.expectEqual(@as(u32, 8), pm.pageForLine(7, 10));
    // Interpolates between Background (line 3 -> p.4) and Method (line 7 -> p.8).
    try t.expectEqual(@as(u32, 6), pm.pageForLine(5, 10));
    // Interpolates after last heading (line 7 -> p.8 .. line 10 -> p.10).
    try t.expectEqual(@as(u32, 10), pm.pageForLine(9, 10));
}
