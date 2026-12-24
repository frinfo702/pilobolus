//! The notebook plugin's formats and rendering, free of host calls (tested natively).
//!
//! A buffer is in the "percent" format (`# %%` starts a cell, `# %% [markdown]` a markdown
//! one, its lines commented out), which is what a `.py` file with cells already is and what
//! a `.ipynb` is edited as. Outputs are not text: they travel as blocks.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

pub const marker = "# %%";

pub const Style = enum { normal, muted, @"error" };
pub const Line = struct { text: []const u8, style: Style = .normal };

/// Output rows shown under a cell; `:nb-output` has the rest.
const shown_rows = 30;

pub const Kind = enum { code, markdown, raw };

pub const Cell = struct {
    kind: Kind,
    title: []const u8,
    /// The marker's row (0 for code above the first marker).
    head: u32,
    /// The row after the cell's last.
    end: u32,
    /// As the notebook holds it (markdown uncommented).
    source: []const u8,
};

/// The cells of a percent-format `text`.
// ponytail: a line starting with `# %%` inside a string literal also splits, as in jupytext
// without escaping; a tokenizer would be needed to tell.
pub fn parse(a: Allocator, text: []const u8) ![]Cell {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| try lines.append(a, l);
    // The final newline ends the last line rather than starting one.
    if (lines.items.len > 0 and lines.items[lines.items.len - 1].len == 0) _ = lines.pop();

    var cells: std.ArrayList(Cell) = .empty;
    var start: usize = 0;
    while (start < lines.items.len) {
        const first = lines.items[start];
        const marked = std.mem.startsWith(u8, first, marker);
        var end = start + 1;
        while (end < lines.items.len and !std.mem.startsWith(u8, lines.items[end], marker)) end += 1;

        var kind: Kind = .code;
        var title: []const u8 = "";
        if (marked) {
            title = std.mem.trim(u8, first[marker.len..], " \t\r");
            inline for (.{ .{ "[markdown]", Kind.markdown }, .{ "[md]", Kind.markdown }, .{ "[raw]", Kind.raw } }) |tag| {
                if (std.mem.startsWith(u8, title, tag[0])) {
                    kind = tag[1];
                    title = std.mem.trim(u8, title[tag[0].len..], " \t");
                }
            }
        }
        var body = lines.items[if (marked) start + 1 else start..end];
        // The blank line that sets the next marker apart is not the cell's.
        if (end < lines.items.len and body.len > 0 and body[body.len - 1].len == 0) body = body[0 .. body.len - 1];

        var source: std.ArrayList(u8) = .empty;
        for (body, 0..) |line, i| {
            if (i > 0) try source.append(a, '\n');
            try source.appendSlice(a, if (kind == .code) line else uncomment(line));
        }
        // Blank lines above the first marker are not a cell.
        if (marked or std.mem.trim(u8, source.items, " \t\r\n").len > 0)
            try cells.append(a, .{ .kind = kind, .title = title, .head = @intCast(start), .end = @intCast(end), .source = source.items });
        start = end;
    }
    return cells.items;
}

/// The cell holding row `line`.
pub fn cellAt(cells: []const Cell, line: u32) ?usize {
    for (cells, 0..) |c, i| if (line >= c.head and line < c.end) return i;
    return null;
}

fn uncomment(line: []const u8) []const u8 {
    if (std.mem.startsWith(u8, line, "# ")) return line[2..];
    if (std.mem.startsWith(u8, line, "#")) return line[1..];
    return line;
}

// ---------------------------------------------------------------------------------------
// .ipynb

pub const Block = struct {
    line: u32,
    lines: []const Line,
    until: []const u8 = marker,
    /// `{"execution_count": …, "outputs": […]}`
    data: []const u8,
};

pub const Decoded = struct { text: []const u8, blocks: []const Block };

fn get(v: Value, name: []const u8) ?Value {
    return if (v == .object) v.object.get(name) else null;
}

fn str(v: ?Value) []const u8 {
    return if (v) |x| (if (x == .string) x.string else "") else "";
}

/// A notebook's "multiline string": a string, or an array of them.
fn joined(a: Allocator, v: ?Value) ![]const u8 {
    const x = v orelse return "";
    if (x == .string) return x.string;
    if (x != .array) return "";
    var out: std.ArrayList(u8) = .empty;
    for (x.array.items) |part| try out.appendSlice(a, str(part));
    return out.items;
}

pub fn decode(a: Allocator, ipynb: []const u8) !Decoded {
    var out: std.ArrayList(u8) = .empty;
    var blocks: std.ArrayList(Block) = .empty;
    // A new file is an empty notebook.
    if (std.mem.trim(u8, ipynb, " \t\r\n").len == 0) return .{ .text = marker ++ "\n", .blocks = &.{} };
    const root = try std.json.parseFromSliceLeaky(Value, a, ipynb, .{});
    const cells = get(root, "cells") orelse return error.NotANotebook;
    if (cells != .array) return error.NotANotebook;
    var row: u32 = 0;
    for (cells.array.items, 0..) |cell, i| {
        if (i > 0) {
            try out.append(a, '\n');
            row += 1;
        }
        const kind = std.meta.stringToEnum(Kind, str(get(cell, "cell_type"))) orelse .raw;
        const head = row;
        try out.appendSlice(a, marker);
        if (kind != .code) try out.print(a, " [{t}]", .{kind});
        const title = str(if (get(cell, "metadata")) |m| get(m, "title") else null);
        if (title.len > 0) try out.print(a, " {s}", .{title});
        try out.append(a, '\n');
        row += 1;

        const source = try joined(a, get(cell, "source"));
        if (source.len > 0) {
            var it = std.mem.splitScalar(u8, source, '\n');
            while (it.next()) |line| {
                if (kind != .code) try out.appendSlice(a, if (line.len > 0) "# " else "#");
                try out.appendSlice(a, line);
                try out.append(a, '\n');
                row += 1;
            }
        }
        if (kind != .code) continue;
        const outputs = get(cell, "outputs") orelse continue;
        const count = get(cell, "execution_count") orelse .null;
        if (outputs != .array or (outputs.array.items.len == 0 and count == .null)) continue;
        try blocks.append(a, .{
            .line = head,
            .lines = try render(a, outputs.array.items, count, false),
            .data = try std.json.Stringify.valueAlloc(a, .{ .execution_count = count, .outputs = outputs }, .{}),
        });
    }
    return .{ .text = out.items, .blocks = blocks.items };
}

pub const Saved = struct { line: u32, data: []const u8 };

/// The notebook for buffer `text`: `previous` gives what the text does not say (metadata,
/// cell ids, attachments), `blocks` the outputs.
pub fn encode(a: Allocator, text: []const u8, previous: []const u8, blocks: []const Saved) ![]const u8 {
    var root: Value = if (std.mem.trim(u8, previous, " \t\r\n").len == 0)
        try std.json.parseFromSliceLeaky(Value, a,
            \\{"cells":[],"metadata":{"kernelspec":{"display_name":"Python 3","language":"python","name":"python3"},"language_info":{"name":"python"}},"nbformat":4,"nbformat_minor":5}
        , .{})
    else
        try std.json.parseFromSliceLeaky(Value, a, previous, .{});
    const old_cells = get(root, "cells") orelse return error.NotANotebook;
    if (old_cells != .array) return error.NotANotebook;
    const old = old_cells.array.items;
    const minor = get(root, "nbformat_minor") orelse .null;
    const wants_ids = minor == .integer and minor.integer >= 5;

    const cells = try parse(a, text);
    // Each new cell's old one: the same kind and source first, else the next of its kind.
    const from = try a.alloc(?usize, cells.len);
    const taken = try a.alloc(bool, old.len);
    @memset(taken, false);
    @memset(from, null);
    for ([_]bool{ true, false }) |same_source| {
        for (cells, from) |c, *match| {
            if (match.* != null) continue;
            for (old, 0..) |o, i| {
                if (taken[i] or !std.mem.eql(u8, str(get(o, "cell_type")), @tagName(c.kind))) continue;
                if (same_source and !std.mem.eql(u8, try joined(a, get(o, "source")), c.source)) continue;
                match.* = i;
                taken[i] = true;
                break;
            }
        }
    }

    var out: std.json.Array = .init(a);
    for (cells, from, 0..) |c, match, ix| {
        const prior: Value = if (match) |i| old[i] else .null;
        var cell: ObjectMap = .empty;
        if (get(prior, "attachments")) |v| try cell.put(a, "attachments", v);
        try cell.put(a, "cell_type", .{ .string = @tagName(c.kind) });

        var saved: Value = .null;
        if (c.kind == .code) for (blocks) |b| {
            if (b.line >= c.head and b.line < c.end) saved = try std.json.parseFromSliceLeaky(Value, a, b.data, .{});
        };
        if (c.kind == .code) try cell.put(a, "execution_count", get(saved, "execution_count") orelse .null);

        if (get(prior, "id")) |id| {
            try cell.put(a, "id", id);
        } else if (wants_ids) {
            var seed = std.hash.Wyhash.init(ix);
            seed.update(c.source);
            try cell.put(a, "id", .{ .string = try std.fmt.allocPrint(a, "{x:0>16}", .{seed.final()}) });
        }

        var metadata: ObjectMap = if (get(prior, "metadata")) |m| (if (m == .object) m.object else .empty) else .empty;
        if (c.title.len > 0) {
            try metadata.put(a, "title", .{ .string = c.title });
        } else _ = metadata.orderedRemove("title");
        try cell.put(a, "metadata", .{ .object = metadata });

        if (c.kind == .code) try cell.put(a, "outputs", get(saved, "outputs") orelse .{ .array = .init(a) });

        // The notebook keeps a source as lines, each with its newline.
        var source: std.json.Array = .init(a);
        var rest = c.source;
        while (rest.len > 0) {
            const end = if (std.mem.indexOfScalar(u8, rest, '\n')) |n| n + 1 else rest.len;
            try source.append(.{ .string = rest[0..end] });
            rest = rest[end..];
        }
        try cell.put(a, "source", .{ .array = source });
        try out.append(.{ .object = cell });
    }
    try root.object.put(a, "cells", .{ .array = out });
    // As Jupyter writes it, so that saving in either makes a small diff.
    return std.mem.concat(a, u8, &.{ try std.json.Stringify.valueAlloc(a, root, .{ .whitespace = .indent_1 }), "\n" });
}

// ---------------------------------------------------------------------------------------
// Outputs

/// `text` without ANSI escape sequences, and with `\r` overwriting as a terminal would
/// (progress bars).
fn plain(a: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var line_start: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == 0x1b and i + 1 < text.len and text[i + 1] == '[') {
            i += 2;
            while (i < text.len and (text[i] < 0x40 or text[i] > 0x7e)) i += 1;
        } else if (c == '\r') {
            if (i + 1 < text.len and text[i + 1] != '\n') out.shrinkRetainingCapacity(line_start);
        } else {
            try out.append(a, c);
            if (c == '\n') line_start = out.items.len;
        }
    }
    return out.items;
}

fn addText(a: Allocator, rows: *std.ArrayList(Line), text: []const u8, style: Style) !void {
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, try plain(a, text), "\n"), '\n');
    while (it.next()) |line| try rows.append(a, .{ .text = try std.fmt.allocPrint(a, "│ {s}", .{line}), .style = style });
}

/// The rows under a cell for its nbformat `outputs`; all of them when `full`.
pub fn render(a: Allocator, outputs: []const Value, count: Value, full: bool) ![]const Line {
    var rows: std.ArrayList(Line) = .empty;
    for (outputs) |o| {
        const kind = str(get(o, "output_type"));
        if (std.mem.eql(u8, kind, "stream")) {
            const err = std.mem.eql(u8, str(get(o, "name")), "stderr");
            try addText(a, &rows, try joined(a, get(o, "text")), if (err) .@"error" else .normal);
        } else if (std.mem.eql(u8, kind, "error")) {
            const trace = get(o, "traceback") orelse .null;
            if (trace == .array) for (trace.array.items) |frame| try addText(a, &rows, str(frame), .@"error") else {};
            if (trace != .array or trace.array.items.len == 0)
                try addText(a, &rows, try std.fmt.allocPrint(a, "{s}: {s}", .{ str(get(o, "ename")), str(get(o, "evalue")) }), .@"error");
        } else {
            const data = get(o, "data") orelse continue;
            if (data != .object) continue;
            var has_image = false;
            var types = data.object.iterator();
            while (types.next()) |e| if (std.mem.startsWith(u8, e.key_ptr.*, "image/")) {
                has_image = true;
                try rows.append(a, .{ .text = try std.fmt.allocPrint(a, "│ [{s}]  :nb-open shows it", .{e.key_ptr.*}), .style = .muted });
            };
            // A figure's text is only its repr.
            if (!has_image) try addText(a, &rows, try joined(a, data.object.get("text/plain")), .normal);
        }
    }
    const label = if (count == .integer)
        try std.fmt.allocPrint(a, "└ [{d}]", .{count.integer})
    else
        "└ [ ]";
    if (!full and rows.items.len > shown_rows) {
        const hidden = rows.items.len - shown_rows;
        rows.shrinkRetainingCapacity(shown_rows);
        try rows.append(a, .{ .text = try std.fmt.allocPrint(a, "│ … {d} more lines (:nb-output)", .{hidden}), .style = .muted });
    }
    try rows.append(a, .{ .text = label, .style = .muted });
    return rows.items;
}

/// The first image of `outputs`, as base64, with its MIME subtype.
pub fn image(a: Allocator, outputs: []const Value) !?struct { kind: []const u8, base64: []const u8 } {
    for (outputs) |o| {
        const data = get(o, "data") orelse continue;
        if (data != .object) continue;
        for ([_][]const u8{ "image/png", "image/jpeg" }) |mime| {
            if (data.object.get(mime)) |v| return .{ .kind = mime["image/".len..], .base64 = try joined(a, v) };
        }
    }
    return null;
}

const testing = std.testing;

const sample =
    \\{
    \\ "cells": [
    \\  {
    \\   "cell_type": "markdown",
    \\   "id": "a",
    \\   "metadata": {},
    \\   "source": [
    \\    "# Title\n",
    \\    "\n",
    \\    "text"
    \\   ]
    \\  },
    \\  {
    \\   "cell_type": "code",
    \\   "execution_count": 3,
    \\   "id": "b",
    \\   "metadata": {
    \\    "tags": [
    \\     "keep"
    \\    ]
    \\   },
    \\   "outputs": [
    \\    {
    \\     "name": "stdout",
    \\     "output_type": "stream",
    \\     "text": [
    \\      "1\n"
    \\     ]
    \\    }
    \\   ],
    \\   "source": [
    \\    "x = 1\n",
    \\    "\n",
    \\    "print(x)"
    \\   ]
    \\  },
    \\  {
    \\   "cell_type": "code",
    \\   "execution_count": null,
    \\   "id": "c",
    \\   "metadata": {},
    \\   "outputs": [],
    \\   "source": []
    \\  }
    \\ ],
    \\ "metadata": {},
    \\ "nbformat": 4,
    \\ "nbformat_minor": 5
    \\}
    \\
;

test "a notebook comes back byte for byte" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try decode(a, sample);
    try testing.expectEqualStrings(
        \\# %% [markdown]
        \\# # Title
        \\#
        \\# text
        \\
        \\# %%
        \\x = 1
        \\
        \\print(x)
        \\
        \\# %%
        \\
    , got.text);
    try testing.expectEqual(1, got.blocks.len);
    try testing.expectEqual(5, got.blocks[0].line);
    try testing.expectEqualStrings("│ 1", got.blocks[0].lines[0].text);
    const saved = [_]Saved{.{ .line = got.blocks[0].line, .data = got.blocks[0].data }};
    try testing.expectEqualStrings(sample, try encode(a, got.text, sample, &saved));
}

test "editing keeps ids and metadata, and a removed block clears the output" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try encode(a, "# %%\ny = 2\n\n# %% [markdown]\n# # Title\n#\n# text\n", sample, &.{});
    const root = try std.json.parseFromSliceLeaky(Value, a, out, .{});
    const cells = root.object.get("cells").?.array.items;
    try testing.expectEqual(2, cells.len);
    try testing.expectEqualStrings("b", str(get(cells[0], "id")));
    try testing.expectEqualStrings("y = 2", try joined(a, get(cells[0], "source")));
    try testing.expectEqual(0, get(cells[0], "outputs").?.array.items.len);
    try testing.expectEqualStrings("keep", get(cells[0], "metadata").?.object.get("tags").?.array.items[0].string);
    try testing.expectEqualStrings("a", str(get(cells[1], "id")));
}

test "a python file's cells" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const cells = try parse(arena.allocator(), "import os\n\n# %% load\na = 1\n# %%\nb\n");
    try testing.expectEqual(3, cells.len);
    try testing.expectEqualStrings("import os", cells[0].source);
    try testing.expectEqualStrings("load", cells[1].title);
    try testing.expectEqual(1, cellAt(cells, 3).?);
}

test "output loses escapes and keeps a progress bar's last state" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("red\n100%\n", try plain(arena.allocator(), "\x1b[31mred\x1b[0m\r\n10%\r100%\n"));
}
