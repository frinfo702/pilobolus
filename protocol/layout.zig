//! Viewport geometry and soft wrapping, shared by server and client.
//! Port of `crates/editor_protocol/src/layout.rs`.

const std = @import("std");
const grapheme = @import("../unicode/grapheme.zig");
const width = @import("width.zig");

/// Layout settings the server sends the client (`ClientConfigSpec.layout`). The optional
/// chrome flags may be absent on the wire and take their defaults; `default` is what the
/// server uses unconfigured.
pub const LayoutOptions = struct {
    line_numbers: bool,
    relative_line_numbers: bool,
    statusline: bool,
    tab_width: u8,
    /// The tab strip across the top, when the terminal is large enough.
    tab_bar: bool = false,
    /// The path row under the tabs, when the terminal is large enough.
    breadcrumb: bool = false,

    pub const default: LayoutOptions = .{
        .line_numbers = true,
        .relative_line_numbers = false,
        .statusline = true,
        .tab_width = @intCast(width.tab_width),
        .tab_bar = false,
        .breadcrumb = false,
    };

    /// Writes the new chrome flags only when enabled, so layouts without them keep the old
    /// wire shape.
    pub fn serdeWrite(l: LayoutOptions, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{{\"line_numbers\":{},\"relative_line_numbers\":{},\"statusline\":{},\"tab_width\":{d}", .{
            l.line_numbers, l.relative_line_numbers, l.statusline, l.tab_width,
        });
        if (l.tab_bar) try w.writeAll(",\"tab_bar\":true");
        if (l.breadcrumb) try w.writeAll(",\"breadcrumb\":true");
        try w.writeByte('}');
    }
};

/// Rows for text: all of them, less the bottom one when a statusline fits (height ≥ 2).
pub fn editorRowsFor(viewport_height: u16, statusline: bool) u16 {
    if (statusline and viewport_height >= 2) return viewport_height - 1;
    return @max(viewport_height, 1);
}

/// The tab strip and breadcrumb only fit on a normal-sized terminal; tiny views keep every
/// row for text.
pub fn hasChromeFor(viewport_width: u16, viewport_height: u16) bool {
    return viewport_width >= 40 and viewport_height >= 12;
}

/// Header rows above the text: the tab strip and breadcrumb.
pub fn headerRowsFor(viewport_width: u16, viewport_height: u16, opts: LayoutOptions) u16 {
    if (!hasChromeFor(viewport_width, viewport_height)) return 0;
    return @as(u16, @intFromBool(opts.tab_bar)) + @as(u16, @intFromBool(opts.breadcrumb));
}

/// Rows for text with the full layout: less the header and statusline rows.
pub fn editorRowsForLayout(viewport_width: u16, viewport_height: u16, opts: LayoutOptions) u16 {
    const header = headerRowsFor(viewport_width, viewport_height, opts);
    const status: u16 = if (hasStatuslineFor(viewport_height, opts.statusline)) 1 else 0;
    return @max(viewport_height -| header -| status, 1);
}

/// Whether a completion menu fits on the screen: wide enough for its box and with room for
/// at least one item row plus borders in the text area. The server and client share this.
pub fn completionFits(viewport_width: u16, viewport_height: u16, opts: LayoutOptions) bool {
    return viewport_width >= 16 and editorRowsForLayout(viewport_width, viewport_height, opts) >= 4;
}

/// Whether the bottom row is a statusline.
pub fn hasStatuslineFor(viewport_height: u16, statusline: bool) bool {
    return statusline and viewport_height >= 2;
}

/// Lines a picker preview shows at least when the screen allows: the client's picker is
/// tall enough for them, and the server sends more only to fill a taller list's height.
pub const picker_preview_rows: u16 = 16;

/// Width of the line-number gutter (digits plus one space), or 0 when line numbers are off
/// or would leave fewer than three text columns.
pub fn gutterWidthFor(total_lines: u32, viewport_width: u16, line_numbers: bool) u16 {
    if (!line_numbers) return 0;
    const digits: u16 = std.math.log10_int(@max(total_lines, 1)) + 1;
    const desired = digits + 1;
    return if (viewport_width > desired + 2) desired else 0;
}

/// Columns left for text beside the gutter; at least 1.
pub fn textAreaWidthFor(total_lines: u32, viewport_width: u16, line_numbers: bool) u16 {
    const w = @max(viewport_width, 1);
    return w - gutterWidthFor(total_lines, w, line_numbers);
}

/// Where text goes on a row: its first column and how many there are.
pub const TextArea = struct { left: u16, width: u16 };

/// The text beside the gutter and, in a document shown as cells (`framed`), inside the
/// frame: its left edge and a space, and its right edge in the last column. A narrow view
/// has no side edges.
pub fn textAreaFor(total_lines: u32, viewport_width: u16, line_numbers: bool, framed: bool) TextArea {
    const left = gutterWidthFor(total_lines, @max(viewport_width, 1), line_numbers);
    const text_w = textAreaWidthFor(total_lines, viewport_width, line_numbers);
    if (!framed or text_w < 16) return .{ .left = left, .width = text_w };
    return .{ .left = left + 2, .width = text_w - 3 };
}

/// One grapheme cluster placed on a visual row.
pub const Cell = struct {
    byte_start: u32,
    byte_end: u32,
    col: u16,
    width: u8,
    /// What to draw: the cluster, spaces for a tab, U+FFFD or U+2026. Borrows the line or a
    /// static string.
    display: []const u8,
};

/// The extent of one visual row of a logical line.
pub const RowEnd = struct {
    byte_start: u32,
    byte_end: u32,
    /// Only on the last row of the line: where a cursor at the end of the line sits.
    has_eol_slot: bool,
    /// Column of that slot, `0..text_width`.
    eol_col: u16,
};

/// How lines are laid out into rows: the row width, the tab size, and the columns a
/// continuation row leaves for the wrap indicator.
pub const Wrap = struct {
    width: u16,
    tab_size: u32,
    /// Columns at the start of every row but a line's first, where the client draws the
    /// wrap indicator. Ignored when it would leave no room for text.
    indent: u16 = 0,

    /// Rows of `text_width` cells, or, with `soft_wrap` off, rows as wide as the wire's
    /// columns go, so that a line stays one row and the view scrolls sideways instead.
    pub fn of(text_width: u16, tab_size: u32, indent: u16, soft_wrap: bool) Wrap {
        if (!soft_wrap) return .{ .width = std.math.maxInt(u16), .tab_size = tab_size };
        return .{ .width = text_width, .tab_size = tab_size, .indent = indent };
    }
};

/// Soft-wraps one logical line (without its `\n`) into rows of `text_width` cells, as a
/// stream of cells, each row's cells followed by its `RowEnd`.
///
/// - There is always at least one row.
/// - Every cell ends within the row: `col + width <= text_width`.
/// - A line that fills its last row exactly gets one more, empty row holding the end-of-line
///   slot, so a cursor after the last character never overflows the row.
/// - Rows after the first start at column `indent` (see `Wrap.indent`).
pub const Wrapper = struct {
    line: []const u8,
    max_w: u16,
    tab_size: u32,
    /// Where continuation rows start.
    indent: u16 = 0,
    clusters: grapheme.Iterator,
    row_byte_start: u32 = 0,
    col: u16 = 0,
    /// Where the current row's text starts: 0 on the line's first row, `indent` after.
    row_start: u16 = 0,
    finished: bool = false,
    /// A cluster yields at most a row break, its cell and another row break.
    pending: [3]Event = undefined,
    pending_len: u8 = 0,
    pending_pos: u8 = 0,

    pub const Event = union(enum) { cell: Cell, row: RowEnd };

    pub fn init(line: []const u8, text_width: u16, tab_size: u32) Wrapper {
        return initWrap(line, .{ .width = text_width, .tab_size = tab_size });
    }

    pub fn initWrap(line: []const u8, wrap: Wrap) Wrapper {
        const max_w = @max(wrap.width, 1);
        return .{
            .line = line,
            .max_w = max_w,
            .tab_size = @max(wrap.tab_size, 1),
            // A continuation row keeps at least half the width for text.
            .indent = if (wrap.indent <= max_w / 2) wrap.indent else 0,
            .clusters = grapheme.iterate(line),
        };
    }

    pub fn next(w: *Wrapper) ?Event {
        if (w.pending_pos == w.pending_len) {
            w.pending_pos = 0;
            w.pending_len = 0;
            while (w.pending_len == 0) {
                const g = w.clusters.next() orelse {
                    if (w.finished) return null;
                    w.finished = true;
                    w.breakRow(@intCast(w.line.len), true);
                    break;
                };
                w.place(g);
            }
        }
        defer w.pending_pos += 1;
        return w.pending[w.pending_pos];
    }

    fn push(w: *Wrapper, e: Event) void {
        w.pending[w.pending_len] = e;
        w.pending_len += 1;
    }

    /// Ends the current row at `byte_end` and starts the next one there.
    fn breakRow(w: *Wrapper, byte_end: u32, last: bool) void {
        w.push(.{ .row = .{
            .byte_start = w.row_byte_start,
            .byte_end = byte_end,
            .has_eol_slot = last,
            .eol_col = w.col,
        } });
        w.row_byte_start = byte_end;
        w.row_start = w.indent;
        w.col = w.indent;
    }

    fn place(w: *Wrapper, g: []const u8) void {
        const byte_start: u32 = @intCast(@intFromPtr(g.ptr) - @intFromPtr(w.line.ptr));
        const byte_end: u32 = byte_start + @as(u32, @intCast(g.len));
        var d = width.sanitize(g, w.col, w.tab_size);
        if (d.width == 0) return;

        // Arithmetic in u32: a row can be up to 65535 cells wide.
        const max_w: u32 = w.max_w;
        if (std.mem.eql(u8, g, "\t")) {
            const rem = max_w - w.col;
            if (d.width > rem) {
                if (w.col > w.row_start) {
                    // The tab does not fit after other cells: wrap and expand it from the
                    // next row's start, clamped to the row.
                    w.breakRow(byte_start, false);
                    const d0 = width.sanitize(g, w.col, w.tab_size);
                    const clamped: u8 = @intCast(@min(d0.width, max_w - w.col));
                    d = .{ .text = d0.text[0..clamped], .width = clamped };
                } else {
                    // A row narrower than one tab: the tab fills it.
                    const clamped: u8 = @intCast(rem);
                    d = .{ .text = d.text[0..clamped], .width = clamped };
                }
            }
        } else {
            if (w.col + @as(u32, d.width) > max_w and w.col > w.row_start) w.breakRow(byte_start, false);
            // A wide cluster in a row too narrow for it: an ellipsis keeps the wrap making
            // progress.
            if (w.col + @as(u32, d.width) > max_w) d = .{ .text = "\u{2026}", .width = 1 };
        }

        w.push(.{ .cell = .{
            .byte_start = byte_start,
            .byte_end = byte_end,
            .col = w.col,
            .width = d.width,
            .display = d.text,
        } });
        w.col += d.width;
        if (w.col == w.max_w) w.breakRow(byte_end, false);
    }
};

/// A visual row with its cells.
pub const Row = struct {
    byte_start: u32,
    byte_end: u32,
    has_eol_slot: bool,
    eol_col: u16,
    cells: []const Cell,
};

/// The rows of one wrapped line. `rows[i].cells` are slices of `cells`.
pub const Wrapped = struct {
    rows: []Row,
    cells: []Cell,

    pub fn deinit(self: Wrapped, gpa: std.mem.Allocator) void {
        gpa.free(self.rows);
        gpa.free(self.cells);
    }
};

/// Soft-wraps `line` into rows; see `Wrapper` for the guarantees.
pub fn wrapLine(gpa: std.mem.Allocator, line: []const u8, text_width: u16, tab_size: u32) !Wrapped {
    return wrapLineWith(gpa, line, .{ .width = text_width, .tab_size = tab_size });
}

/// `wrapLine` with every `Wrap` setting.
pub fn wrapLineWith(gpa: std.mem.Allocator, line: []const u8, wrap: Wrap) !Wrapped {
    var cells: std.ArrayList(Cell) = .empty;
    defer cells.deinit(gpa);
    // Each row with the index in `cells` where its cells end. Row slices are taken once
    // `cells` has stopped growing and moving.
    const Pending = struct { row: RowEnd, cells_end: usize };
    var pending: std.ArrayList(Pending) = .empty;
    defer pending.deinit(gpa);

    var it = Wrapper.initWrap(line, wrap);
    while (it.next()) |e| switch (e) {
        .cell => |c| try cells.append(gpa, c),
        .row => |r| try pending.append(gpa, .{ .row = r, .cells_end = cells.items.len }),
    };

    const owned_cells = try cells.toOwnedSlice(gpa);
    errdefer gpa.free(owned_cells);
    const rows = try gpa.alloc(Row, pending.items.len);
    var start: usize = 0;
    for (rows, pending.items) |*row, p| {
        row.* = .{
            .byte_start = p.row.byte_start,
            .byte_end = p.row.byte_end,
            .has_eol_slot = p.row.has_eol_slot,
            .eol_col = p.row.eol_col,
            .cells = owned_cells[start..p.cells_end],
        };
        start = p.cells_end;
    }
    return .{ .rows = rows, .cells = owned_cells };
}

/// How many visual rows `line` takes at `text_width`.
pub fn visualRowCount(line: []const u8, text_width: u16, tab_size: u32) u32 {
    return visualRowCountWith(line, .{ .width = text_width, .tab_size = tab_size });
}

/// `visualRowCount` with every `Wrap` setting.
pub fn visualRowCountWith(line: []const u8, wrap: Wrap) u32 {
    var n: u32 = 0;
    var it = Wrapper.initWrap(line, wrap);
    while (it.next()) |e| {
        if (e == .row) n += 1;
    }
    return n;
}

pub const VisualPos = struct { row: u16, col: u16 };

/// Where byte offset `byte_col` of `line` (clamped to its length) appears: the row of the
/// line it wraps onto, and the column within the text area.
pub fn byteColToVisualPos(line: []const u8, byte_col: u32, text_width: u16, tab_size: u32) VisualPos {
    return byteColToVisualPosWith(line, byte_col, .{ .width = text_width, .tab_size = tab_size });
}

/// `byteColToVisualPos` with every `Wrap` setting.
pub fn byteColToVisualPosWith(line: []const u8, byte_col: u32, wrap: Wrap) VisualPos {
    const clamped = @min(byte_col, @as(u32, @intCast(line.len)));
    // Count rows in u32: a very long line can wrap past 65,535 rows, and the wire's u16
    // row saturates rather than panicking in safe builds.
    var row: u32 = 0;
    var it = Wrapper.initWrap(line, wrap);
    while (it.next()) |e| switch (e) {
        .cell => |c| if (clamped >= c.byte_start and clamped < c.byte_end) {
            return .{ .row = saturateRow(row), .col = c.col };
        },
        .row => |r| {
            if (r.has_eol_slot) return .{ .row = saturateRow(row), .col = r.eol_col };
            row += 1;
        },
    };
    unreachable; // the last row always has the end-of-line slot
}

/// The largest row `VisualPos` and the wire can carry.
fn saturateRow(row: u32) u16 {
    return @intCast(@min(row, std.math.maxInt(u16)));
}

/// Where an anchor is drawn: its visual row from the text area's top and its column from
/// the text's left edge.
pub const AnchorCell = struct { row: u16, col: u16 };

/// Where the place `line`:`column_byte` is drawn in a view showing `lines` (each with its
/// `text` and the block rows `below` it) from `top_line`, `sub_line_row_offset` wrapped rows
/// down and `left_col` columns across, in `ed_rows` rows of `text_w` columns. Null when it
/// is not on screen. The client places its popups with it and the server its floats.
pub fn anchorCell(lines: anytype, top_line: u32, sub_line_row_offset: u32, left_col: u32, wrap: Wrap, line: u32, column_byte: u32, ed_rows: u16, text_w: u16) ?AnchorCell {
    if (line < top_line) return null;
    const target: u32 = line - top_line;
    if (target >= lines.len) return null;
    var row: u32 = 0;
    var i: u32 = 0;
    while (i < target) : (i += 1) {
        const n = visualRowCountWith(lines[i].text, wrap) +| @as(u32, @intCast(lines[i].below.len));
        const skip: u32 = if (i == 0) sub_line_row_offset else 0;
        row +|= n -| skip;
    }
    const pos = byteColToVisualPosWith(lines[target].text, column_byte, wrap);
    const skip: u32 = if (target == 0) sub_line_row_offset else 0;
    if (pos.row < skip or row + (pos.row - skip) >= ed_rows) return null;
    const col: u16 = @intCast(@min(pos.col -| left_col, text_w -| 1));
    return .{ .row = @intCast(row + (pos.row - skip)), .col = col };
}

/// The most columns of text a popup shows across, and the most of its lines a popup box
/// shows. The client's popup box and the server's float placement share them.
pub const popup_text_width: u16 = 80;
pub const popup_rows: u16 = 12;

/// Greedy word wrapping into rows of at most `max_w` cells. Blanks between rows are
/// dropped; a word wider than a row is split by clusters.
pub const WordWrap = struct {
    text: []const u8,
    max_w: u16,
    pos: usize = 0,

    pub fn next(it: *WordWrap) ?[]const u8 {
        while (it.pos < it.text.len and (it.text[it.pos] == ' ' or it.text[it.pos] == '\t')) it.pos += 1;
        if (it.pos >= it.text.len) return null;
        const start = it.pos;
        var i = start;
        var w: u16 = 0;
        var first = true;
        var prev_end = start;
        while (i < it.text.len) {
            const word_start = i;
            var word_w: u16 = 0;
            while (i < it.text.len and it.text[i] != ' ' and it.text[i] != '\t') {
                const g = grapheme.decode(it.text[i..]);
                word_w +|= @intCast(width.strWidth(it.text[i .. i + g.len], width.tab_width));
                i += g.len;
            }
            if (first) {
                if (word_w > it.max_w) {
                    var k = word_start;
                    var kw: u16 = 0;
                    while (k < i) {
                        const g = grapheme.decode(it.text[k..]);
                        const gw: u16 = @intCast(width.strWidth(it.text[k .. k + g.len], width.tab_width));
                        if (kw > 0 and kw +| gw > it.max_w) break;
                        kw +|= gw;
                        k += g.len;
                    }
                    it.pos = k;
                    return it.text[word_start..k];
                }
                w = word_w;
                first = false;
            } else if (w + 1 + word_w <= it.max_w) {
                w += 1 + word_w;
            } else {
                it.pos = word_start;
                return std.mem.trimEnd(u8, it.text[start..prev_end], " \t");
            }
            const word_end = i;
            var j = i;
            while (j < it.text.len and (it.text[j] == ' ' or it.text[j] == '\t')) j += 1;
            if (j >= it.text.len) {
                it.pos = it.text.len;
                return std.mem.trimEnd(u8, it.text[start..word_end], " \t");
            }
            prev_end = word_end;
            i = j;
        }
        it.pos = it.text.len;
        return std.mem.trimEnd(u8, it.text[start..i], " \t");
    }
};

/// Whether a popup line is drawn as it is in a float with `text_w` columns for text, keeping
/// its indentation; a longer one is word-wrapped.
pub fn floatLineFits(line: []const u8, text_w: u16) bool {
    return width.strWidth(line, width.tab_width) <= text_w;
}

/// Rows a popup line takes in a float with `text_w` columns for text.
pub fn floatLineRows(line: []const u8, text_w: u16) u32 {
    if (floatLineFits(line, text_w)) return 1;
    var n: u32 = 0;
    var it: WordWrap = .{ .text = line, .max_w = text_w };
    while (it.next() != null) n += 1;
    return n;
}

/// The cells a popup's `lines` take as a float on a terminal at most `max_w` columns wide:
/// its text, at most `popup_text_width` across, with one column of margin each side, and the
/// rows it wraps onto at that width, at most `popup_rows`. Never wider than `max_w`; below
/// three columns there is no room for text and the float is drawn empty.
pub fn popupFloatSize(lines: []const []const u8, max_w: u16) struct { width: u16, height: u16 } {
    const text_w = @max(@min(popup_text_width, max_w -| 2), 1);
    var widest: u16 = 0;
    var rows: u32 = 0;
    for (lines) |l| {
        widest = @max(widest, @as(u16, @intCast(@min(width.strWidth(l, width.tab_width), text_w))));
        rows +|= floatLineRows(l, text_w);
    }
    return .{ .width = @min(widest + 2, @max(max_w, 1)), .height = @intCast(@min(rows, popup_rows)) };
}

const testing = std.testing;
const testdata = @import("../testdata.zig");

test "a popup float's size counts the rows its long lines wrap onto at the width it gets" {
    const w8 = "word word word word word word word word ";
    const long = w8 ++ w8 ++ w8 ++ w8; // 160 columns, the last a blank
    // An 80-column window: a 77-column terminal, 75 for text, three rows for 160 columns.
    try testing.expectEqual(@as(u16, 77), popupFloatSize(&.{long}, 77).width);
    try testing.expectEqual(@as(u16, 3), popupFloatSize(&.{long}, 77).height);
    // Wide enough: 80 columns of text, two rows.
    try testing.expectEqual(@as(u16, 82), popupFloatSize(&.{long}, 200).width);
    try testing.expectEqual(@as(u16, 2), popupFloatSize(&.{long}, 200).height);
    // Narrow ones: "word word" takes 9 columns, so 8 hold one word a row and 9 hold two.
    try testing.expectEqual(@as(u16, 10), popupFloatSize(&.{"word word word"}, 10).width);
    try testing.expectEqual(@as(u16, 3), popupFloatSize(&.{"word word word"}, 10).height);
    try testing.expectEqual(@as(u16, 2), popupFloatSize(&.{"word word word"}, 11).height);
    // Long text still stops at the row limit.
    try testing.expectEqual(@as(u16, 12), popupFloatSize(&.{ long, "" }, 10).height);
    // Too narrow for text: no wider than the terminal.
    try testing.expectEqual(@as(u16, 2), popupFloatSize(&.{"ab"}, 2).width);
    try testing.expectEqual(@as(u16, 1), popupFloatSize(&.{"ab"}, 1).width);
    // A wrapped line loses its indentation: "x y z" fits one row of 5.
    try testing.expectEqual(@as(u16, 3), popupFloatSize(&.{ "ab", "  x y z", "" }, 7).height);
}

fn int(comptime T: type, v: std.json.Value) T {
    return @intCast(v.integer);
}

test "header rows count only on a normal terminal and leave room for text" {
    const opts: LayoutOptions = .{
        .line_numbers = true,
        .relative_line_numbers = false,
        .statusline = true,
        .tab_width = 4,
        .tab_bar = true,
        .breadcrumb = true,
    };
    try testing.expectEqual(@as(u16, 2), headerRowsFor(80, 24, opts));
    try testing.expectEqual(@as(u16, 21), editorRowsForLayout(80, 24, opts));
    // Tiny views keep every text row and drop the chrome.
    try testing.expectEqual(@as(u16, 0), headerRowsFor(20, 6, opts));
    try testing.expectEqual(@as(u16, 5), editorRowsForLayout(20, 6, opts));
    try testing.expectEqual(@as(u16, 1), headerRowsFor(80, 24, .{
        .line_numbers = true,
        .relative_line_numbers = false,
        .statusline = true,
        .tab_width = 4,
        .tab_bar = false,
        .breadcrumb = true,
    }));
    try testing.expect(completionFits(16, 24, .default));
    try testing.expect(!completionFits(15, 24, .default));
    try testing.expect(!completionFits(80, 4, .default));
    try testing.expect(completionFits(80, 5, .default));
}

test "wrapping matches the Rust rows, cells and cursor positions" {
    const gpa = testing.allocator;
    var lines = testdata.lines(testdata.layout);
    var cases: usize = 0;
    while (lines.next()) |json_line| {
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, json_line, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        const line = obj.get("line").?.string;
        const text_width = int(u16, obj.get("text_width").?);
        const tab_size = int(u32, obj.get("tab_size").?);
        errdefer std.debug.print("line {f} at width {d}, tab {d}\n", .{ std.json.fmt(line, .{}), text_width, tab_size });

        const wrapped = try wrapLine(gpa, line, text_width, tab_size);
        defer wrapped.deinit(gpa);
        const want_rows = obj.get("rows").?.array.items;
        try testing.expectEqual(want_rows.len, wrapped.rows.len);
        try testing.expectEqual(@as(u32, @intCast(want_rows.len)), visualRowCount(line, text_width, tab_size));
        for (want_rows, wrapped.rows) |want_row, row| {
            const w = want_row.array.items;
            try testing.expectEqual(int(u32, w[0]), row.byte_start);
            try testing.expectEqual(int(u32, w[1]), row.byte_end);
            try testing.expectEqual(w[2].bool, row.has_eol_slot);
            try testing.expectEqual(int(u16, w[3]), row.eol_col);
            const want_cells = w[4].array.items;
            try testing.expectEqual(want_cells.len, row.cells.len);
            for (want_cells, row.cells) |want_cell, cell| {
                const c = want_cell.array.items;
                try testing.expectEqual(int(u32, c[0]), cell.byte_start);
                try testing.expectEqual(int(u32, c[1]), cell.byte_end);
                try testing.expectEqual(int(u16, c[2]), cell.col);
                try testing.expectEqual(int(u8, c[3]), cell.width);
                try testing.expectEqualStrings(c[4].string, cell.display);
            }
        }
        for (obj.get("positions").?.array.items, 0..) |want_pos, byte_col| {
            const p = byteColToVisualPos(line, @intCast(byte_col), text_width, tab_size);
            try testing.expectEqual(int(u16, want_pos.array.items[0]), p.row);
            try testing.expectEqual(int(u16, want_pos.array.items[1]), p.col);
        }
        cases += 1;
    }
    try testing.expect(cases > 500);
}

test "gutter and text-area widths match Rust" {
    var lines = testdata.lines(testdata.width);
    while (lines.next()) |json_line| {
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json_line, .{});
        defer parsed.deinit();
        const gutters = parsed.value.object.get("gutters") orelse continue;
        for (gutters.array.items) |g| {
            const v = g.array.items;
            const total = int(u32, v[0]);
            const vw = int(u16, v[1]);
            try testing.expectEqual(int(u16, v[3]), gutterWidthFor(total, vw, v[2].bool));
            try testing.expectEqual(int(u16, v[4]), textAreaWidthFor(total, vw, v[2].bool));
        }
        return;
    }
    return error.TestUnexpectedResult;
}

test "an empty line is one row with the end-of-line slot at column 0" {
    const wrapped = try wrapLine(testing.allocator, "", 4, 4);
    defer wrapped.deinit(testing.allocator);
    try testing.expectEqual(1, wrapped.rows.len);
    try testing.expect(wrapped.rows[0].has_eol_slot);
    try testing.expectEqual(0, wrapped.rows[0].eol_col);
}

test "a wrapped tab stays visible on rows 256 cells or wider" {
    const a: [255]u8 = @splat('a');
    const line = a ++ "\t";
    const wrapped = try wrapLine(testing.allocator, line, 256, 3);
    defer wrapped.deinit(testing.allocator);
    const tab = wrapped.rows[1].cells[0];
    try testing.expectEqual(3, tab.width);
    try testing.expectEqualStrings("   ", tab.display);
}

test "continuation rows start after the wrap indicator's columns" {
    const gpa = testing.allocator;
    const wrap: Wrap = .{ .width = 6, .tab_size = 4, .indent = 2 };
    const wrapped = try wrapLineWith(gpa, "abcdefghij", wrap);
    defer wrapped.deinit(gpa);
    // 6 cells, then 4 a row after the indent.
    try testing.expectEqual(3, wrapped.rows.len);
    try testing.expectEqual(6, wrapped.rows[0].cells.len);
    try testing.expectEqual(@as(u16, 2), wrapped.rows[1].cells[0].col);
    try testing.expectEqual(4, wrapped.rows[1].cells.len);
    try testing.expectEqual(@as(u32, 10), wrapped.rows[1].byte_end);
    // The last row is the end-of-line slot, after the indent too.
    try testing.expect(wrapped.rows[2].has_eol_slot);
    try testing.expectEqual(@as(u16, 2), wrapped.rows[2].eol_col);
    try testing.expectEqual(@as(u32, 3), visualRowCountWith("abcdefghij", wrap));
    try testing.expectEqual(VisualPos{ .row = 1, .col = 3 }, byteColToVisualPosWith("abcdefghij", 7, wrap));
    // An indent over half the row is dropped, and no indent is what `wrapLine` does.
    try testing.expectEqual(@as(u32, 2), visualRowCountWith("abcdefghij", .{ .width = 6, .tab_size = 4, .indent = 4 }));
    try testing.expectEqual(VisualPos{ .row = 0, .col = 9 }, byteColToVisualPosWith("abcdefghij", 9, .of(6, 4, 2, false)));
}

test "a tab or wide character that does not fit wraps to after the indent" {
    const gpa = testing.allocator;
    const tab = try wrapLineWith(gpa, "abcd\tx", .{ .width = 5, .tab_size = 4, .indent = 1 });
    defer tab.deinit(gpa);
    try testing.expectEqual(@as(u16, 1), tab.rows[1].cells[0].col);
    // Expanded from column 1 to the next tab stop.
    try testing.expectEqual(3, tab.rows[1].cells[0].width);
    const wide = try wrapLineWith(gpa, "ab日", .{ .width = 3, .tab_size = 4, .indent = 1 });
    defer wide.deinit(gpa);
    try testing.expectEqual(@as(u16, 1), wide.rows[1].cells[0].col);
    try testing.expectEqual(2, wide.rows[1].cells[0].width);
}

test "a line taller than u16 rows saturates instead of overflowing" {
    const line: [65_537]u8 = @splat('a');
    const pos = byteColToVisualPos(&line, line.len, 1, 4);
    try testing.expectEqual(std.math.maxInt(u16), pos.row);
    try testing.expectEqual(std.math.maxInt(u16), byteColToVisualPos(&line, 65_536, 1, 4).row);
}
