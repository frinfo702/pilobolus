//! The notebook plugin's formats and rendering, free of host calls (tested natively).
//!
//! A buffer is in the "percent" format (`# %%` starts a cell, `# %% [markdown]` a markdown
//! one, its lines commented out), which is what a `.py` file with cells already is. A
//! `.ipynb` is edited as the same without the comment marks, and its marker lines are never
//! shown: views draw cells instead. Outputs are not text: they travel as blocks.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

pub const marker = "# %%";

/// Which of the two a buffer is.
pub const Form = enum {
    script,
    notebook,

    pub fn of(path: []const u8) Form {
        return if (std.ascii.endsWithIgnoreCase(path, ".ipynb")) .notebook else .script;
    }
};

pub const Style = enum { normal, muted, @"error" };
/// A row under a cell. With `image`, the image's rows take its place in a terminal that
/// draws images, and the text is what the others show.
pub const Line = struct { text: []const u8, style: Style = .normal, image: ?Image = null };
/// A PNG (standard base64) drawn in `rows` rows of `cols` columns.
pub const Image = struct { png: []const u8, cols: u16, rows: u16 };

/// An image is drawn at its size in cells of 8 × 16 pixels (as a browser shows it at 100%),
/// at most this wide; the client fits it to the cells the terminal has.
const image_max_cols = 80;
const image_cell_px = [2]u32{ 8, 16 };
/// A larger PNG is only named: it and the output that holds it must fit in a host call.
const image_max_base64 = 1024 * 1024;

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
pub fn parse(a: Allocator, text: []const u8, form: Form) ![]Cell {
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
            try source.appendSlice(a, if (kind == .code or form == .notebook) line else uncomment(line));
        }
        // Blank lines above the first marker are not a cell.
        if (marked or std.mem.trim(u8, source.items, " \t\r\n").len > 0)
            try cells.append(a, .{ .kind = kind, .title = title, .head = @intCast(start), .end = @intCast(end), .source = source.items });
        start = end;
    }
    return cells.items;
}

/// The cell holding row `line`; the last one also has the empty row after the final newline.
pub fn cellAt(cells: []const Cell, line: u32) ?usize {
    for (cells, 0..) |c, i| if (line >= c.head and (line < c.end or i + 1 == cells.len)) return i;
    return null;
}

// ---------------------------------------------------------------------------------------
// Edits to the buffer. They leave the marker lines of the cells that stay in place, since
// the outputs are attached to those.

pub const Point = struct { line: u32, col: u32 = 0 };
/// As `editor.apply_edits` takes it.
pub const Edit = struct { start: Point, end: Point, new_text: []const u8 };

fn rowsOf(a: Allocator, text: []const u8) ![]const []const u8 {
    var rows: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |row| try rows.append(a, row);
    return rows.items;
}

/// The cell as text, without the blank lines after it: what copying takes.
pub fn cellText(a: Allocator, text: []const u8, c: Cell) ![]const u8 {
    const rows = try rowsOf(a, text);
    const body = std.mem.trimEnd(u8, try std.mem.join(a, "\n", rows[c.head..c.end]), " \t\r\n");
    const marked = std.mem.startsWith(u8, body, marker);
    return std.mem.concat(a, u8, &.{ if (marked) "" else marker ++ "\n", body, "\n" });
}

pub const Inserted = struct { edit: Edit, head: u32 };

/// Puts `cell` (its marker first, a newline last) at row `at`, where a cell starts or the
/// text ends.
pub fn insertCell(a: Allocator, text: []const u8, at: u32, cell: []const u8) !Inserted {
    const rows = try rowsOf(a, text);
    if (at < rows.len and !(at + 1 == rows.len and rows[at].len == 0)) return .{
        .edit = .{ .start = .{ .line = at }, .end = .{ .line = at }, .new_text = try std.mem.concat(a, u8, &.{ cell, "\n" }) },
        .head = at,
    };
    // After the last line: end it if need be, and leave a blank one between.
    const last: u32 = @intCast(rows.len - 1);
    const end: Point = .{ .line = last, .col = @intCast(rows[last].len) };
    const ended = rows[last].len == 0;
    const blank = text.len == 0 or (ended and last > 0 and rows[last - 1].len == 0);
    const gap = if (blank) "" else if (ended) "\n" else "\n\n";
    return .{
        .edit = .{ .start = end, .end = end, .new_text = try std.mem.concat(a, u8, &.{ gap, cell }) },
        .head = last + @as(u32, @intCast(gap.len)),
    };
}

pub fn removeCell(a: Allocator, text: []const u8, c: Cell) !Edit {
    const rows = try rowsOf(a, text);
    const last: u32 = @intCast(rows.len - 1);
    if (c.end < last or (c.end == last and rows[last].len > 0)) return .{ .start = .{ .line = c.head }, .end = .{ .line = c.end }, .new_text = "" };
    // The last cell: the blank line that set it apart goes too, or the cell above keeps it.
    const head = if (c.head > 0 and rows[c.head - 1].len == 0) c.head - 1 else c.head;
    return .{ .start = .{ .line = head }, .end = .{ .line = last, .col = @intCast(rows[last].len) }, .new_text = "" };
}

/// Makes `c` a cell of kind `to`, in a script commenting its lines out or back in.
pub fn convertCell(a: Allocator, text: []const u8, c: Cell, to: Kind, form: Form) ![]const Edit {
    if (c.kind == to) return &.{};
    const rows = try rowsOf(a, text);
    var edits: std.ArrayList(Edit) = .empty;
    const marked = std.mem.startsWith(u8, rows[c.head], marker);
    const head = try std.mem.concat(a, u8, &.{
        if (to == .code) "" else try std.fmt.allocPrint(a, " [{t}]", .{to}),
        if (c.title.len > 0) " " else "",
        c.title,
    });
    if (marked) {
        try edits.append(a, .{ .start = .{ .line = c.head, .col = marker.len }, .end = .{ .line = c.head, .col = @intCast(rows[c.head].len) }, .new_text = head });
    } else {
        try edits.append(a, .{ .start = .{ .line = c.head }, .end = .{ .line = c.head }, .new_text = try std.mem.concat(a, u8, &.{ marker, head, "\n" }) });
    }
    if (form == .notebook or (c.kind != .code and to != .code)) return edits.items;
    var end = c.end;
    while (end > c.head + 1 and rows[end - 1].len == 0) end -= 1;
    for (rows[0..end], 0..) |row, i| {
        if (i < c.head + @intFromBool(marked)) continue;
        const line: u32 = @intCast(i);
        const cut: u32 = if (to == .code) @intCast(row.len - uncomment(row).len) else 0;
        const add = if (to == .code) "" else if (row.len > 0) "# " else "#";
        if (cut == 0 and add.len == 0) continue;
        try edits.append(a, .{ .start = .{ .line = line }, .end = .{ .line = line, .col = cut }, .new_text = add });
    }
    return edits.items;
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
    lines: []const Line = &.{},
    until: []const u8 = marker,
    badge: []const u8 = "",
    /// `{"execution_count": …, "outputs": […]}`, or the cell's `identity`.
    data: []const u8,
};

const identity_prefix = "{\"cell\":";

/// Whether a block's data is a cell's `identity`, not its outputs.
pub fn isIdentity(data: []const u8) bool {
    return std.mem.startsWith(u8, data, identity_prefix);
}

const kernelspec_prefix = "{\"kernelspec\":";

/// Whether a block's data is the notebook's `{"kernelspec": {…}}`, chosen in the editor and
/// put into its metadata on save.
pub fn isKernelspec(data: []const u8) bool {
    return std.mem.startsWith(u8, data, kernelspec_prefix);
}

/// What a cell is besides its text and outputs (id, attachments, metadata), as
/// `{"cell": {…}}`. A block on its marker carries it, unseen, so that a save gives it back
/// to the same cell wherever the cell went.
fn identity(a: Allocator, cell: Value) ![]const u8 {
    var copy: ObjectMap = .empty;
    if (cell == .object) {
        var it = cell.object.iterator();
        while (it.next()) |e| {
            const key = e.key_ptr.*;
            if (std.mem.eql(u8, key, "source") or std.mem.eql(u8, key, "outputs") or std.mem.eql(u8, key, "execution_count")) continue;
            try copy.put(a, key, e.value_ptr.*);
        }
    }
    return std.json.Stringify.valueAlloc(a, .{ .cell = Value{ .object = copy } }, .{});
}

pub const Decoded = struct { text: []const u8, blocks: []const Block };

fn get(v: Value, name: []const u8) ?Value {
    return if (v == .object) v.object.get(name) else null;
}

/// Every parse keeps numbers as written: through f64, saving would turn 1.0 into 1.
pub const keep_numbers: std.json.ParseOptions = .{ .parse_numbers = false };

/// `v` as an integer, as written or parsed.
pub fn int(v: ?Value) ?i64 {
    const x = v orelse return null;
    return switch (x) {
        .integer => |n| n,
        .number_string => |n| std.fmt.parseInt(i64, n, 10) catch null,
        else => null,
    };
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
    const root = try std.json.parseFromSliceLeaky(Value, a, ipynb, keep_numbers);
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
        // Its first line: another would be a line no row counts.
        const title = std.mem.sliceTo(str(if (get(cell, "metadata")) |m| get(m, "title") else null), '\n');
        if (title.len > 0) try out.print(a, " {s}", .{title});
        try out.append(a, '\n');
        row += 1;
        try blocks.append(a, .{ .line = head, .data = try identity(a, cell) });

        const source = try joined(a, get(cell, "source"));
        if (source.len > 0) {
            var it = std.mem.splitScalar(u8, source, '\n');
            while (it.next()) |line| {
                try out.appendSlice(a, line);
                try out.append(a, '\n');
                row += 1;
            }
        } else if (i + 1 < cells.array.items.len) {
            // A line to type in.
            try out.append(a, '\n');
            row += 1;
        }
        if (kind != .code) continue;
        const outputs = get(cell, "outputs") orelse continue;
        const count = get(cell, "execution_count") orelse .null;
        if (outputs != .array or (outputs.array.items.len == 0 and count == .null)) continue;
        try blocks.append(a, .{
            .line = head,
            .lines = try render(a, outputs.array.items, count, false, .notebook),
            .badge = try badge(a, count),
            .data = try std.json.Stringify.valueAlloc(a, .{ .execution_count = count, .outputs = outputs }, .{}),
        });
    }
    return .{ .text = out.items, .blocks = blocks.items };
}

pub const Saved = struct { line: u32, data: []const u8 };

/// The file, and the `identity` blocks for the buffer's markers that had none (a new cell's
/// id, say) or whose id the save changed (none yet, or another cell's), to take the place
/// of theirs.
pub const Encoded = struct { text: []const u8, blocks: []const Saved };

/// The notebook for buffer `text`: `blocks` give the outputs and what the cells were (see
/// `identity`), `previous` the rest (the notebook's metadata, and cells without a block).
pub fn encode(a: Allocator, text: []const u8, previous: []const u8, blocks: []const Saved) !Encoded {
    var root: Value = if (std.mem.trim(u8, previous, " \t\r\n").len == 0)
        try std.json.parseFromSliceLeaky(Value, a,
            \\{"cells":[],"metadata":{"kernelspec":{"display_name":"Python 3","language":"python","name":"python3"},"language_info":{"name":"python"}},"nbformat":4,"nbformat_minor":5}
        , .{})
    else
        try std.json.parseFromSliceLeaky(Value, a, previous, keep_numbers);
    const old_cells = get(root, "cells") orelse return error.NotANotebook;
    if (old_cells != .array) return error.NotANotebook;
    const old = old_cells.array.items;
    const wants_ids = (int(get(root, "nbformat_minor")) orelse 0) >= 5;

    const cells = try parse(a, text, .notebook);
    // A cell's blocks: what it was, carried on its marker, and its outputs. A block waiting
    // for its first output has no data yet.
    const prior = try a.alloc(Value, cells.len);
    const saved = try a.alloc(Value, cells.len);
    const has_block = try a.alloc(bool, cells.len);
    @memset(prior, .null);
    @memset(saved, .null);
    @memset(has_block, false);
    // What the blocks carry, by id, or whole for a cell without one: a block changes only
    // with its id, so the file's cell may since have another title or kind.
    var carried: std.StringHashMapUnmanaged(void) = .empty;
    for (cells, prior, saved, has_block) |c, *was, *outputs, *has| for (blocks) |b| {
        if (b.line < c.head or b.line >= c.end or b.data.len == 0 or isKernelspec(b.data)) continue;
        const v = try std.json.parseFromSliceLeaky(Value, a, b.data, keep_numbers);
        if (get(v, "cell")) |cell| {
            was.* = cell;
            has.* = true;
            const id = str(get(cell, "id"));
            try carried.put(a, if (id.len > 0) id else b.data, {});
        } else if (c.kind == .code) outputs.* = v;
    };
    // A cell without one (new, or pasted back) is the old cell of its kind and source that
    // no other cell is.
    const taken = try a.alloc(bool, old.len);
    for (old, taken) |o, *t| {
        const id = str(get(o, "id"));
        t.* = carried.contains(if (id.len > 0) id else try identity(a, o));
    }
    for (cells, prior) |c, *was| {
        if (was.* != .null) continue;
        for (old, taken) |o, *t| {
            if (t.* or !std.mem.eql(u8, str(get(o, "cell_type")), @tagName(c.kind))) continue;
            if (!std.mem.eql(u8, try joined(a, get(o, "source")), c.source)) continue;
            was.* = o;
            t.* = true;
            break;
        }
    }
    // Ids stay unique, as nbformat 4.5 wants: a new cell's is one no other cell has.
    var used: std.StringHashMapUnmanaged(void) = .empty;
    const ids = try a.alloc(?[]const u8, cells.len);
    for (prior, ids) |was, *id| {
        const old_id = str(get(was, "id"));
        id.* = if (old_id.len > 0 and !used.contains(old_id)) old_id else null;
        if (id.*) |got| try used.put(a, got, {});
    }
    if (wants_ids) for (cells, ids, 0..) |c, *id, ix| {
        if (id.* != null) continue;
        var attempt: u64 = 0;
        const got = while (true) : (attempt += 1) {
            var seed = std.hash.Wyhash.init(ix ^ (attempt << 32));
            seed.update(c.source);
            const candidate = try std.fmt.allocPrint(a, "{x:0>16}", .{seed.final()});
            if (!used.contains(candidate)) break candidate;
        };
        try used.put(a, got, {});
        id.* = got;
    };

    var out: std.json.Array = .init(a);
    var added: std.ArrayList(Saved) = .empty;
    for (cells, prior, saved, ids, has_block) |c, was, outputs, id, has| {
        var cell: ObjectMap = .empty;
        // nbformat allows them on markdown and raw cells only.
        if (c.kind != .code) if (get(was, "attachments")) |v| try cell.put(a, "attachments", v);
        try cell.put(a, "cell_type", .{ .string = @tagName(c.kind) });
        if (c.kind == .code) try cell.put(a, "execution_count", get(outputs, "execution_count") orelse .null);
        if (id) |got| try cell.put(a, "id", .{ .string = got });

        // A copy: `was` keeps its own, which a block may still carry.
        var metadata: ObjectMap = if (get(was, "metadata")) |m| (if (m == .object) try m.object.clone(a) else .empty) else .empty;
        // The marker shows a title's first line; the rest stays while that does.
        const old_title = str(metadata.get("title"));
        if (c.title.len > 0 and std.mem.eql(u8, std.mem.sliceTo(old_title, '\n'), c.title)) {
            // Kept.
        } else if (c.title.len > 0) {
            try metadata.put(a, "title", .{ .string = c.title });
        } else _ = metadata.orderedRemove("title");
        try cell.put(a, "metadata", .{ .object = metadata });

        if (c.kind == .code) try cell.put(a, "outputs", get(outputs, "outputs") orelse .{ .array = .init(a) });

        // The notebook keeps a source as lines, each with its newline.
        var source: std.json.Array = .init(a);
        var rest = c.source;
        while (rest.len > 0) {
            const end = if (std.mem.indexOfScalar(u8, rest, '\n')) |n| n + 1 else rest.len;
            try source.append(.{ .string = rest[0..end] });
            rest = rest[end..];
        }
        try cell.put(a, "source", .{ .array = source });
        // A cell that has its block keeps what it carries: the file may hold less (a code
        // cell's attachments), and the cell can turn back. Only an id it was given changes.
        if (!has) {
            try added.append(a, .{ .line = c.head, .data = try identity(a, .{ .object = cell }) });
        } else if (!std.mem.eql(u8, str(get(was, "id")), id orelse "")) {
            var kept: ObjectMap = if (was == .object) try was.object.clone(a) else .empty;
            if (id) |got| try kept.put(a, "id", .{ .string = got }) else _ = kept.orderedRemove("id");
            try added.append(a, .{ .line = c.head, .data = try identity(a, .{ .object = kept }) });
        }
        try out.append(.{ .object = cell });
    }
    try root.object.put(a, "cells", .{ .array = out });
    for (blocks) |b| if (isKernelspec(b.data)) {
        const v = try std.json.parseFromSliceLeaky(Value, a, b.data, keep_numbers);
        const metadata = try root.object.getOrPut(a, "metadata");
        if (!metadata.found_existing or metadata.value_ptr.* != .object) metadata.value_ptr.* = .{ .object = .empty };
        try metadata.value_ptr.object.put(a, "kernelspec", get(v, "kernelspec").?);
    };
    // As Jupyter writes it, so that saving in either makes a small diff.
    return .{
        .text = try std.mem.concat(a, u8, &.{ try std.json.Stringify.valueAlloc(a, root, .{ .whitespace = .indent_1 }), "\n" }),
        .blocks = added.items,
    };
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
    while (it.next()) |line| try rows.append(a, .{ .text = line, .style = style });
}

/// JupyterLab's prompt, for an `execution_count`.
pub fn badge(a: Allocator, count: Value) ![]const u8 {
    return if (int(count)) |n| std.fmt.allocPrint(a, "[{d}]", .{n}) else "[ ]";
}

/// The rows under a cell for its nbformat `outputs`; all of them when `full`. In a script
/// they stand out from the text by a bar, with the count at its foot; a notebook's cells
/// are framed and carry the count themselves.
pub fn render(a: Allocator, outputs: []const Value, count: Value, full: bool, form: Form) ![]const Line {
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
                const png = std.mem.eql(u8, e.key_ptr.*, "image/png");
                // A PNG is drawn in its place; where it cannot be, and for a JPEG, the row
                // names the command that opens it in the system's viewer.
                const how = if (png or std.mem.eql(u8, e.key_ptr.*, "image/jpeg")) "  :nb-open opens it" else "";
                try rows.append(a, .{
                    .text = try std.fmt.allocPrint(a, "[{s}]{s}", .{ e.key_ptr.*, how }),
                    .style = .muted,
                    .image = if (png) try cellImage(a, try joined(a, e.value_ptr.*)) else null,
                });
            };
            // A figure's text is only its repr.
            if (!has_image) try addText(a, &rows, try joined(a, data.object.get("text/plain")), .normal);
        }
    }
    if (!full and rows.items.len > shown_rows) {
        const hidden = rows.items.len - shown_rows;
        rows.shrinkRetainingCapacity(shown_rows);
        try rows.append(a, .{ .text = try std.fmt.allocPrint(a, "… {d} more lines (:nb-output)", .{hidden}), .style = .muted });
    }
    if (form == .script) {
        for (rows.items) |*row| row.text = try std.mem.concat(a, u8, &.{ "│ ", row.text });
        try rows.append(a, .{ .text = try std.mem.concat(a, u8, &.{ "└ ", try badge(a, count) }), .style = .muted });
    }
    return rows.items;
}

/// A PNG output as it is drawn under its cell: its size in cells of `image_cell_px`, at
/// most `image_max_cols` wide. Null when it is too large to send, or not a PNG.
fn cellImage(a: Allocator, saved: []const u8) !?Image {
    const png = try compactBase64(a, saved);
    if (png.len > image_max_base64 or png.len < 32) return null;
    var head: [24]u8 = undefined;
    std.base64.standard.Decoder.decode(&head, png[0..32]) catch return null;
    if (!std.mem.eql(u8, head[0..8], "\x89PNG\r\n\x1a\n") or !std.mem.eql(u8, head[12..16], "IHDR")) return null;
    const w: u64 = @max(std.mem.readInt(u32, head[16..20], .big), 1);
    const h: u64 = @max(std.mem.readInt(u32, head[20..24], .big), 1);
    const cols = std.math.clamp((w + image_cell_px[0] - 1) / image_cell_px[0], 1, image_max_cols);
    // Its height at that width, rounded.
    const rows = (2 * h * cols * image_cell_px[0] + w * image_cell_px[1]) / (2 * w * image_cell_px[1]);
    return .{ .png = png, .cols = @intCast(cols), .rows = @intCast(std.math.clamp(rows, 1, 60)) };
}

/// `b64` without the line breaks a saved notebook may wrap it in.
pub fn compactBase64(a: Allocator, b64: []const u8) ![]const u8 {
    if (std.mem.indexOfAny(u8, b64, " \t\r\n") == null) return b64;
    var out: std.ArrayList(u8) = try .initCapacity(a, b64.len);
    for (b64) |ch| if (!std.ascii.isWhitespace(ch)) out.appendAssumeCapacity(ch);
    return out.items;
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

/// A PNG's signature and header, `w` × `h` pixels, in base64.
fn pngHead(buf: *[32]u8, w: u32, h: u32) []const u8 {
    var head: [24]u8 = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR".* ++ @as([8]u8, undefined);
    std.mem.writeInt(u32, head[16..20], w, .big);
    std.mem.writeInt(u32, head[20..24], h, .big);
    return std.base64.standard.Encoder.encode(buf, &head);
}

test "a PNG output is drawn under its cell at its size in cells, and other images are named" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var small: [32]u8 = undefined;
    var wide: [32]u8 = undefined;
    const json = try std.fmt.allocPrint(a,
        \\[{{"output_type":"display_data","data":{{"image/png":"{s}","text/plain":"<Figure>"}}}},
        \\ {{"output_type":"display_data","data":{{"image/png":["{s}","{s}"]}}}},
        \\ {{"output_type":"display_data","data":{{"image/jpeg":"A"}}}},
        \\ {{"output_type":"display_data","data":{{"image/png":"bm90IGEgcG5n"}}}}]
    , .{ pngHead(&small, 600, 400), pngHead(&wide, 4000, 1000)[0..16], pngHead(&wide, 4000, 1000)[16..] });
    const outputs = try std.json.parseFromSliceLeaky(Value, a, json, .{});
    const rows = try render(a, outputs.array.items, .null, false, .notebook);
    try testing.expectEqual(4, rows.len);
    // 600 × 400 pixels: 75 columns, and 25 rows of twice their width.
    try testing.expectEqualStrings("[image/png]  :nb-open opens it", rows[0].text);
    try testing.expectEqual(75, rows[0].image.?.cols);
    try testing.expectEqual(25, rows[0].image.?.rows);
    // A wide one is cut to 80 columns, its height with it; saved in lines, it is joined.
    try testing.expectEqual(80, rows[1].image.?.cols);
    try testing.expectEqual(10, rows[1].image.?.rows);
    try testing.expectEqualStrings(pngHead(&wide, 4000, 1000), rows[1].image.?.png);
    try testing.expectEqualStrings("[image/jpeg]  :nb-open opens it", rows[2].text);
    try testing.expectEqual(null, rows[2].image);
    // Not a PNG after all: only named.
    try testing.expectEqual(null, rows[3].image);
}

test "an image's base64 loses the line breaks it was saved with" {
    const a = testing.allocator;
    try testing.expectEqualStrings("iVBORw0K", try compactBase64(a, "iVBORw0K"));
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    try testing.expectEqualStrings("iVBORw0KGgo=", try compactBase64(arena.allocator(), "iVBO\nRw0K\r\nGgo=\n"));
}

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
    \\    "scale": 1.0,
    \\    "tags": [
    \\     "keep"
    \\    ],
    \\    "tolerance": 1e-07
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
        \\# Title
        \\
        \\text
        \\
        \\# %%
        \\x = 1
        \\
        \\print(x)
        \\
        \\# %%
        \\
    , got.text);
    // One per cell for what it is, and one for the output.
    try testing.expectEqual(4, got.blocks.len);
    try testing.expect(isIdentity(got.blocks[0].data));
    const output = got.blocks[2];
    try testing.expectEqual(5, output.line);
    try testing.expectEqualStrings("1", output.lines[0].text);
    try testing.expectEqualStrings("[3]", output.badge);
    const script = try render(a, (try std.json.parseFromSliceLeaky(Value, a, output.data, .{})).object.get("outputs").?.array.items, .{ .integer = 3 }, false, .script);
    try testing.expectEqualStrings("│ 1", script[0].text);
    try testing.expectEqualStrings("└ [3]", script[1].text);
    try testing.expectEqualStrings(sample, (try encode(a, got.text, sample, try saving(a, got.blocks))).text);
}

fn saving(a: Allocator, blocks: []const Block) ![]Saved {
    const out = try a.alloc(Saved, blocks.len);
    for (out, blocks) |*o, b| o.* = .{ .line = b.line, .data = b.data };
    return out;
}

test "a cell running for the first time saves without output" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try decode(a, sample);
    var blocks = try saving(a, got.blocks);
    blocks[2].data = "";
    const root = try std.json.parseFromSliceLeaky(Value, a, (try encode(a, got.text, sample, blocks)).text, .{});
    try testing.expectEqual(0, get(root.object.get("cells").?.array.items[1], "outputs").?.array.items.len);
}

test "a cell keeps what it was wherever it goes, and new ids are unique" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const notebook =
        \\{"cells":[{"attachments":{"i.png":{}},"cell_type":"markdown","id":"m","metadata":{},"source":["![](attachment:i.png)"]}],"metadata":{},"nbformat":4,"nbformat_minor":5}
    ;
    const got = try decode(a, notebook);
    // A markdown cell added above, and both edited: the marker that was row 0 is row 3.
    const text = "# %% [markdown]\nnew\n\n# %% [markdown]\n![](attachment:i.png) edited\n";
    const saved = (try encode(a, text, notebook, &.{.{ .line = 3, .data = got.blocks[0].data }})).text;
    const cells = (try std.json.parseFromSliceLeaky(Value, a, saved, .{})).object.get("cells").?.array.items;
    try testing.expect(get(cells[0], "attachments") == null);
    try testing.expect(!std.mem.eql(u8, "m", str(get(cells[0], "id"))));
    try testing.expectEqualStrings("m", str(get(cells[1], "id")));
    try testing.expect(get(cells[1], "attachments") != null);
    // Made a code cell, it keeps its id but cannot have attachments.
    const code = (try encode(a, "# %%\n![](attachment:i.png)\n", notebook, &.{.{ .line = 0, .data = got.blocks[0].data }})).text;
    const as_code = (try std.json.parseFromSliceLeaky(Value, a, code, .{})).object.get("cells").?.array.items[0];
    try testing.expectEqualStrings("m", str(get(as_code, "id")));
    try testing.expect(get(as_code, "attachments") == null);

    // A new cell, saved, with an empty one at the end (a file reads back without its line);
    // the blocks the save gives the markers that had none, which the server adds; the cell
    // edited and moved below the one with attachments, its block with it.
    const saved_first = try encode(a, "# %%\na = 1\n\n" ++ text ++ "\n# %%\n\n", notebook, &.{.{ .line = 6, .data = got.blocks[0].data }});
    const first = saved_first.text;
    try testing.expectEqual(3, saved_first.blocks.len);
    try testing.expectEqual(0, saved_first.blocks[0].line);
    try testing.expectEqual(3, saved_first.blocks[1].line);
    const moved = (try encode(a, text ++ "\n# %%\na = 2\n", first, &.{
        .{ .line = 3, .data = got.blocks[0].data },
        .{ .line = 6, .data = saved_first.blocks[0].data },
    })).text;
    const before = (try std.json.parseFromSliceLeaky(Value, a, first, .{})).object.get("cells").?.array.items;
    const after = (try std.json.parseFromSliceLeaky(Value, a, moved, .{})).object.get("cells").?.array.items;
    try testing.expectEqualStrings(str(get(before[0], "id")), str(get(after[2], "id")));
    try testing.expectEqualStrings("m", str(get(after[1], "id")));
    try testing.expect(get(after[1], "attachments") != null);

    // Cells a, b and an empty one; a cut; an empty one added at the end.
    var previous = (try encode(a, "# %%\na\n\n# %%\nb\n\n# %%\n", "", &.{})).text;
    previous = (try encode(a, "# %%\nb\n\n# %%\n", previous, &.{})).text;
    const last = (try encode(a, "# %%\nb\n\n# %%\n\n# %%\n", previous, &.{})).text;
    const ids = (try std.json.parseFromSliceLeaky(Value, a, last, .{})).object.get("cells").?.array.items;
    try testing.expect(!std.mem.eql(u8, str(get(ids[1], "id")), str(get(ids[2], "id"))));

    // A 4.5 cell read without an id: the save gives its block one, which an edit keeps.
    const no_id =
        \\{"cells":[{"cell_type":"code","execution_count":null,"metadata":{},"outputs":[],"source":["x"]}],"metadata":{},"nbformat":4,"nbformat_minor":5}
    ;
    const bare = try decode(a, no_id);
    const given = try encode(a, bare.text, no_id, try saving(a, bare.blocks));
    try testing.expectEqual(1, given.blocks.len);
    const edited = (try encode(a, "# %%\ny\n", given.text, given.blocks)).text;
    try testing.expectEqualStrings(
        str(get((try std.json.parseFromSliceLeaky(Value, a, given.text, .{})).object.get("cells").?.array.items[0], "id")),
        str(get((try std.json.parseFromSliceLeaky(Value, a, edited, .{})).object.get("cells").?.array.items[0], "id")),
    );

    // Two cells carrying the same id (cut, undo, paste): the second's block takes the new
    // one, keeping its attachments, and an edit keeps it.
    const twice = "# %% [markdown]\n![](attachment:i.png) edited\n\n" ++ text;
    const split = try encode(a, twice, notebook, &.{
        .{ .line = 0, .data = got.blocks[0].data },
        .{ .line = 6, .data = got.blocks[0].data },
    });
    try testing.expectEqual(2, split.blocks.len);
    try testing.expectEqual(3, split.blocks[0].line);
    try testing.expectEqual(6, split.blocks[1].line);
    try testing.expect(std.mem.indexOf(u8, split.blocks[1].data, "i.png") != null);
    const again = (try encode(a, "# %% [markdown]\n![](attachment:i.png) edited\n\n" ++ text ++ "more\n", split.text, &.{
        .{ .line = 0, .data = got.blocks[0].data },
        .{ .line = 6, .data = split.blocks[1].data },
    })).text;
    const one = (try std.json.parseFromSliceLeaky(Value, a, split.text, .{})).object.get("cells").?.array.items;
    const two = (try std.json.parseFromSliceLeaky(Value, a, again, .{})).object.get("cells").?.array.items;
    try testing.expectEqualStrings("m", str(get(two[0], "id")));
    try testing.expectEqualStrings(str(get(one[2], "id")), str(get(two[2], "id")));
    try testing.expect(get(two[2], "attachments") != null);
}

test "a title taken off leaves what the block carries whole" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A 4.5 cell without an id: the save gives it one, so its block is copied.
    const notebook =
        \\{"cells":[{"cell_type":"code","execution_count":null,"metadata":{"title":"T","tags":["k"]},"outputs":[],"source":["x"]}],"metadata":{},"nbformat":4,"nbformat_minor":5}
    ;
    const got = try decode(a, notebook);
    try testing.expectEqualStrings("# %% T\nx\n", got.text);
    const saved = try encode(a, "# %%\nx\n", notebook, try saving(a, got.blocks));
    try testing.expectEqual(1, saved.blocks.len);
    try testing.expect(std.mem.indexOf(u8, saved.blocks[0].data, "\"title\":\"T\"") != null);
    try testing.expectEqual(1, std.mem.count(u8, saved.blocks[0].data, "tags"));
    // And the next save reads it.
    _ = try encode(a, "# %%\nx\n", saved.text, saved.blocks);
}

test "a title of several lines shows its first and is kept whole" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const notebook =
        \\{"cells":[{"cell_type":"code","execution_count":null,"id":"a","metadata":{"title":"T\nmore"},"outputs":[],"source":["x"]},{"cell_type":"code","execution_count":1,"id":"b","metadata":{},"outputs":[],"source":["y"]}],"metadata":{},"nbformat":4,"nbformat_minor":5}
    ;
    const got = try decode(a, notebook);
    try testing.expectEqualStrings("# %% T\nx\n\n# %%\ny\n", got.text);
    // The second cell's blocks are on its marker's line.
    try testing.expectEqual(3, got.blocks[got.blocks.len - 1].line);
    const saved = try encode(a, got.text, notebook, try saving(a, got.blocks));
    try testing.expect(std.mem.indexOf(u8, saved.text, "\"title\": \"T\\nmore\"") != null);
}

test "a cell with an id is matched by it, whatever its block says of the rest" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const notebook =
        \\{"cells":[{"cell_type":"code","execution_count":null,"id":"orig","metadata":{},"outputs":[],"source":["x"]}],"metadata":{},"nbformat":4,"nbformat_minor":5}
    ;
    const got = try decode(a, notebook);
    // Titled: the id stays, so the block does not change.
    const titled = try encode(a, "# %% T\nx\n", notebook, try saving(a, got.blocks));
    try testing.expectEqual(0, titled.blocks.len);
    // A copy without a block above it does not take the cell's id.
    const out = (try encode(a, "# %% T\nx\n\n# %% T\nx\n", titled.text, &.{.{ .line = 3, .data = got.blocks[0].data }})).text;
    const cells = (try std.json.parseFromSliceLeaky(Value, a, out, .{})).object.get("cells").?.array.items;
    try testing.expectEqualStrings("orig", str(get(cells[1], "id")));
    try testing.expect(!std.mem.eql(u8, "orig", str(get(cells[0], "id"))));
}

test "a kernelspec block goes into the notebook's metadata, not the cell's outputs" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const previous = (try encode(a, "# %%\nx\n", "", &.{})).text;
    // After the outputs, where it would replace them.
    const blocks = [_]Saved{
        .{ .line = 0, .data = "{\"execution_count\":1,\"outputs\":[{\"name\":\"stdout\",\"output_type\":\"stream\",\"text\":[\"1\"]}]}" },
        .{ .line = 0, .data = "{\"kernelspec\":{\"name\":\"ir\",\"display_name\":\"R\",\"language\":\"R\"}}" },
    };
    const root = try std.json.parseFromSliceLeaky(Value, a, (try encode(a, "# %%\nx\n", previous, &blocks)).text, .{});
    try testing.expectEqualStrings("ir", get(get(get(root, "metadata").?, "kernelspec").?, "name").?.string);
    try testing.expectEqual(1, get(get(root, "cells").?.array.items[0], "outputs").?.array.items.len);
}

test "editing keeps ids and metadata, and a removed block clears the output" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try decode(a, sample);
    // The cells swapped, each carrying what it was; the output block is gone.
    const out = (try encode(a, "# %%\ny = 2\n\n# %% [markdown]\n# Title\n\ntext\n", sample, &.{
        .{ .line = 0, .data = got.blocks[1].data },
        .{ .line = 3, .data = got.blocks[0].data },
    })).text;
    const root = try std.json.parseFromSliceLeaky(Value, a, out, .{});
    const cells = root.object.get("cells").?.array.items;
    try testing.expectEqual(2, cells.len);
    try testing.expectEqualStrings("b", str(get(cells[0], "id")));
    try testing.expectEqualStrings("y = 2", try joined(a, get(cells[0], "source")));
    try testing.expectEqual(0, get(cells[0], "outputs").?.array.items.len);
    try testing.expectEqualStrings("keep", get(cells[0], "metadata").?.object.get("tags").?.array.items[0].string);
    try testing.expectEqualStrings("a", str(get(cells[1], "id")));
}

test "a notebook's markdown is not commented, and an empty cell has a line" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try decode(a,
        \\{"cells":[{"cell_type":"code","source":[]},{"cell_type":"markdown","source":["# a"]}]}
    );
    try testing.expectEqualStrings("# %%\n\n\n# %% [markdown]\n# a\n", got.text);
    const cells = try parse(a, got.text, .notebook);
    try testing.expectEqualStrings("", cells[0].source);
    try testing.expectEqualStrings("# a", cells[1].source);
    try testing.expectEqual(1, (try convertCell(a, got.text, cells[1], .code, .notebook)).len);
}

test "a python file's cells" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const cells = try parse(arena.allocator(), "import os\n\n# %% load\na = 1\n# %%\nb\n", .script);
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

/// `text` with `edits`, whose places are all in `text`, in order.
fn applied(a: Allocator, text: []const u8, edits: []const Edit) ![]const u8 {
    const rows = try rowsOf(a, text);
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    for (edits) |e| {
        var ends: [2]usize = undefined;
        for (&ends, [_]Point{ e.start, e.end }) |*offset, p| {
            offset.* = p.col;
            for (rows[0..p.line]) |row| offset.* += row.len + 1;
        }
        try out.appendSlice(a, text[at..ends[0]]);
        try out.appendSlice(a, e.new_text);
        at = ends[1];
    }
    try out.appendSlice(a, text[at..]);
    return out.items;
}

test "cells are added, removed and converted in place" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const eql = std.testing.expectEqualStrings;
    const two = "# %%\na\n\n# %% t\nb\n";
    const cells = try parse(a, two, .script);

    const above = try insertCell(a, two, cells[1].head, "# %%\nx\n");
    try eql("# %%\na\n\n# %%\nx\n\n# %% t\nb\n", try applied(a, two, &.{above.edit}));
    for ([_][]const u8{ two, two[0 .. two.len - 1], two ++ "\n" }) |text| {
        const below = try insertCell(a, text, (try parse(a, text, .script))[1].end, "# %%\nx\n");
        const got = try applied(a, text, &.{below.edit});
        try eql(two ++ "\n# %%\nx\n", got);
        try std.testing.expectEqual(@as(u32, 6), below.head);
    }
    try eql("# %%\nx\n", try applied(a, "", &.{(try insertCell(a, "", 0, "# %%\nx\n")).edit}));

    try eql("# %% t\nb\n", try applied(a, two, &.{try removeCell(a, two, cells[0])}));
    for ([_][]const u8{ two, two[0 .. two.len - 1] }) |text| {
        const left = try applied(a, text, &.{try removeCell(a, text, (try parse(a, text, .script))[1])});
        try eql("# %%\na\n", left);
        try eql("a", (try parse(a, left, .notebook))[0].source);
    }
    try eql("# %%\na\n", try cellText(a, two, cells[0]));

    const markdown = try applied(a, two, try convertCell(a, two, cells[1], .markdown, .script));
    try eql("# %%\na\n\n# %% [markdown] t\n# b\n", markdown);
    try eql(two, try applied(a, markdown, try convertCell(a, markdown, (try parse(a, markdown, .script))[1], .code, .script)));
    // Code above the first marker gets one.
    try eql("# %% [raw]\n# a\n", try applied(a, "a\n", try convertCell(a, "a\n", (try parse(a, "a\n", .script))[0], .raw, .script)));
    try std.testing.expectEqual(@as(?usize, 1), cellAt(cells, 5));
}
