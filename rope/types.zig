//! Ported from zed-industries/zed@344bcda06a42124147911e689684d48a8853ef6b,
//! `crates/rope/src/{point,point_utf16,offset_utf16}.rs` and `TextSummary` from
//! `crates/rope/src/rope.rs` (vendored here as `crates/rope`). GPL-3.0-or-later.
//!
//! `Unclipped<T>` is not ported: functions that accept a point which may lie past its row or
//! inside a character say so in their name (`unclippedPointUtf16ToPoint`) or doc comment.

const std = @import("std");
const Order = std.math.Order;
const Writer = std.Io.Writer;

/// A zero-based row and a column in bytes.
pub const Point = Position(.bytes);
/// A zero-based row and a column in UTF-16 code units.
pub const PointUtf16 = Position(.utf16);

fn Position(comptime unit: enum { bytes, utf16 }) type {
    return struct {
        row: u32 = 0,
        column: u32 = 0,

        const Self = @This();

        pub const zero: Self = .{};
        pub const max: Self = .{ .row = std.math.maxInt(u32), .column = std.math.maxInt(u32) };

        pub fn init(row: u32, column: u32) Self {
            return .{ .row = row, .column = column };
        }

        pub fn isZero(p: Self) bool {
            return p.row == 0 and p.column == 0;
        }

        /// The point `b` reaches when measured from `a`: a `b` on row 0 extends `a`'s row.
        pub fn add(a: Self, b: Self) Self {
            return if (b.row == 0) .init(a.row, a.column + b.column) else .init(a.row + b.row, b.column);
        }

        pub fn addAssign(a: *Self, b: Self) void {
            a.* = a.add(b);
        }

        /// The inverse of `add`: `b.add(a.sub(b)) == a`, for `b <= a`.
        pub fn sub(a: Self, b: Self) Self {
            std.debug.assert(b.order(a) != .gt);
            return if (a.row == b.row) .init(0, a.column - b.column) else .init(a.row - b.row, a.column);
        }

        pub fn saturatingSub(a: Self, b: Self) Self {
            return if (a.order(b) == .lt) zero else a.sub(b);
        }

        pub fn order(a: Self, b: Self) Order {
            const x = (@as(u64, a.row) << 32) | a.column;
            const y = (@as(u64, b.row) << 32) | b.column;
            return std.math.order(x, y);
        }

        pub fn eql(a: Self, b: Self) bool {
            return a.row == b.row and a.column == b.column;
        }

        pub fn format(p: Self, w: *Writer) Writer.Error!void {
            switch (unit) {
                .bytes => try w.print("Point({d}:{d})", .{ p.row, p.column }),
                .utf16 => try w.print("PointUtf16 {{ row: {d}, column: {d} }}", .{ p.row, p.column }),
            }
        }

        /// The point at the end of `s`.
        pub const parseStr = if (unit == .bytes) parseStrImpl else @compileError("Point only");

        fn parseStrImpl(s: []const u8) Self {
            var point: Self = .zero;
            var lines = std.mem.splitScalar(u8, s, '\n');
            var row: u32 = 0;
            while (lines.next()) |line| : (row += 1) point = .init(row, @intCast(line.len));
            return point;
        }
    };
}

/// An offset in UTF-16 code units.
pub const OffsetUtf16 = struct {
    value: usize = 0,

    pub const zero: OffsetUtf16 = .{};

    pub fn init(value: usize) OffsetUtf16 {
        return .{ .value = value };
    }

    pub fn add(a: OffsetUtf16, b: OffsetUtf16) OffsetUtf16 {
        return .init(a.value + b.value);
    }

    pub fn addAssign(a: *OffsetUtf16, b: OffsetUtf16) void {
        a.value += b.value;
    }

    pub fn sub(a: OffsetUtf16, b: OffsetUtf16) OffsetUtf16 {
        return .init(a.value - b.value);
    }

    pub fn order(a: OffsetUtf16, b: OffsetUtf16) Order {
        return std.math.order(a.value, b.value);
    }

    pub fn eql(a: OffsetUtf16, b: OffsetUtf16) bool {
        return a.value == b.value;
    }

    pub fn format(o: OffsetUtf16, w: *Writer) Writer.Error!void {
        try w.print("OffsetUtf16({d})", .{o.value});
    }
};

/// What a string measures: its length in bytes, characters, UTF-16 code units and lines,
/// and its longest row.
pub const TextSummary = struct {
    /// The length in bytes.
    len: usize = 0,
    /// The number of characters (Unicode scalar values).
    chars: usize = 0,
    /// The length in UTF-16 code units.
    len_utf16: OffsetUtf16 = .zero,
    /// The point after the last byte: the number of newlines, and the last line's length.
    lines: Point = .zero,
    /// The characters in the first line.
    first_line_chars: u32 = 0,
    /// The characters in the last line.
    last_line_chars: u32 = 0,
    /// The UTF-16 code units in the last line.
    last_line_len_utf16: u32 = 0,
    /// The first of the longest rows.
    longest_row: u32 = 0,
    /// The characters in the longest row.
    longest_row_chars: u32 = 0,

    pub fn zero() TextSummary {
        return .{};
    }

    pub fn linesUtf16(s: *const TextSummary) PointUtf16 {
        return .init(s.lines.row, s.last_line_len_utf16);
    }

    pub fn newline() TextSummary {
        return .{ .len = 1, .chars = 1, .len_utf16 = .init(1), .lines = .init(1, 0) };
    }

    /// The summary of `text`, valid UTF-8.
    pub fn fromStr(text: []const u8) TextSummary {
        var s: TextSummary = .{ .len = text.len };
        var it = std.unicode.Utf8View.initUnchecked(text).iterator();
        while (it.nextCodepoint()) |c| {
            const utf16_len: u32 = if (c >= 0x10000) 2 else 1;
            s.chars += 1;
            s.len_utf16.value += utf16_len;
            if (c == '\n') {
                s.lines.addAssign(.init(1, 0));
                s.last_line_len_utf16 = 0;
                s.last_line_chars = 0;
            } else {
                s.lines.column += std.unicode.utf8CodepointSequenceLength(c) catch unreachable;
                s.last_line_len_utf16 += utf16_len;
                s.last_line_chars += 1;
            }
            if (s.lines.row == 0) s.first_line_chars = s.last_line_chars;
            if (s.last_line_chars > s.longest_row_chars) {
                s.longest_row = s.lines.row;
                s.longest_row_chars = s.last_line_chars;
            }
        }
        return s;
    }

    /// Extends `s` with the summary of the text that follows it.
    pub fn addAssign(s: *TextSummary, other: *const TextSummary) void {
        const joined_chars = s.last_line_chars + other.first_line_chars;
        if (joined_chars > s.longest_row_chars) {
            s.longest_row = s.lines.row;
            s.longest_row_chars = joined_chars;
        }
        if (other.longest_row_chars > s.longest_row_chars) {
            s.longest_row = s.lines.row + other.longest_row;
            s.longest_row_chars = other.longest_row_chars;
        }
        if (s.lines.row == 0) s.first_line_chars += other.first_line_chars;
        if (other.lines.row == 0) {
            s.last_line_chars += other.first_line_chars;
            s.last_line_len_utf16 += other.last_line_len_utf16;
        } else {
            s.last_line_chars = other.last_line_chars;
            s.last_line_len_utf16 = other.last_line_len_utf16;
        }
        s.chars += other.chars;
        s.len += other.len;
        s.len_utf16.addAssign(other.len_utf16);
        s.lines.addAssign(other.lines);
    }

    pub fn add(a: TextSummary, b: TextSummary) TextSummary {
        var s = a;
        s.addAssign(&b);
        return s;
    }

    /// Rust's `ContextLessSummary::add_summary`, so that a text summary is a sum tree summary.
    pub fn addSummary(s: *TextSummary, other: *const TextSummary) void {
        s.addAssign(other);
    }

    pub fn eql(a: TextSummary, b: TextSummary) bool {
        return std.meta.eql(a, b);
    }
};

test "point arithmetic" {
    const p = Point.init(2, 5);
    try std.testing.expectEqual(Point.init(2, 8), p.add(.init(0, 3)));
    try std.testing.expectEqual(Point.init(3, 1), p.add(.init(1, 1)));
    try std.testing.expectEqual(Point.init(0, 3), Point.init(2, 8).sub(p));
    try std.testing.expectEqual(Point.init(1, 1), Point.init(3, 1).sub(p));
    try std.testing.expectEqual(Point.zero, Point.init(1, 0).saturatingSub(p));
    try std.testing.expectEqual(Order.lt, Point.init(1, 99).order(.init(2, 0)));
    try std.testing.expectEqual(Point.init(2, 3), Point.parseStr("ab\n\nxyz"));
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Point(2:5)", try std.fmt.bufPrint(&buf, "{f}", .{p}));
    try std.testing.expectEqualStrings("PointUtf16 { row: 1, column: 2 }", try std.fmt.bufPrint(&buf, "{f}", .{PointUtf16.init(1, 2)}));
}
