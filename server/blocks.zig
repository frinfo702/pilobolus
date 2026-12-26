//! Blocks: virtual rows plugins attach under a document's lines (a notebook cell's output),
//! with opaque data a format codec writes back into the file.
//!
//! A block is anchored to the first character of its line, so it follows that line through
//! edits and hides while the line is deleted (undo brings it back). With `until`, the line
//! heads a section and the rows are drawn after the section's last non-blank line, the
//! section ending before the next line that starts with `until`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const text_mod = @import("../text/root.zig");
const Rope = @import("../rope/rope.zig").Rope;
const view = @import("../protocol/view.zig");
const viewport = @import("viewport.zig");

/// A block shows at most this many rows, and a row at most this many bytes.
const max_rows = 200;
const max_row_bytes = 4096;

/// A row of a block as plugins hand it over: with `image`, the image's rows take its place
/// in views whose terminal draws images, and its text is what the others show.
pub const SpecLine = struct {
    text: []const u8,
    style: view.BlockStyle = .normal,
    image: ?SpecImage = null,
};

/// A PNG, standard base64, shown in `rows` rows of `cols` columns.
pub const SpecImage = struct {
    png: []const u8,
    cols: u16,
    rows: u16,
};

/// An image takes at most this many rows and columns.
const max_image_rows = 100;
const max_image_cols = 500;

/// Image ids are unique on the server, as clients keep images by id across buffers.
var next_image_id: std.atomic.Value(u64) = .init(1);

/// A block as plugins hand it over and get it back.
pub const Spec = struct {
    line: u32,
    lines: []const SpecLine = &.{},
    until: ?[]const u8 = null,
    /// Labels the cell the line is in, in a document shown as cells ("[3]").
    badge: []const u8 = "",
    /// Never shown; the codec gets it on save.
    data: []const u8 = "",
};

pub const Info = struct { id: u64, line: u32, badge: []const u8, data: []const u8 };

pub const Image = struct {
    id: u64,
    /// Owned.
    png: []u8,
    cols: u16,
    rows: u16,
};

const Line = struct {
    text: []u8,
    style: view.BlockStyle,
    image: ?Image = null,
};

const Block = struct {
    id: u64,
    plugin_id: []u8,
    anchor: text_mod.Anchor,
    lines: []Line,
    until: ?[]u8,
    badge: []u8,
    data: []u8,

    fn deinit(b: *Block, gpa: Allocator) void {
        gpa.free(b.plugin_id);
        for (b.lines) |l| {
            gpa.free(l.text);
            if (l.image) |img| gpa.free(img.png);
        }
        gpa.free(b.lines);
        if (b.until) |u| gpa.free(u);
        gpa.free(b.badge);
        gpa.free(b.data);
    }
};

pub const Blocks = struct {
    list: std.ArrayList(Block) = .empty,
    next_id: u64 = 1,

    pub fn deinit(s: *Blocks, gpa: Allocator) void {
        for (s.list.items) |*b| b.deinit(gpa);
        s.list.deinit(gpa);
    }

    /// Adds a block, or replaces `plugin_id`'s block `id`; its id, or null when there is no
    /// such block.
    pub fn set(s: *Blocks, gpa: Allocator, snapshot: *const text_mod.BufferSnapshot, plugin_id: []const u8, id: ?u64, spec: Spec) ?u64 {
        const old: ?usize = if (id) |want| for (s.list.items, 0..) |b, i| {
            if (b.id == want and std.mem.eql(u8, b.plugin_id, plugin_id)) break i;
        } else return null else null;
        const rope = &snapshot.visible_text;
        const offset = rope.pointToOffset(.{ .row = @min(spec.line, rope.maxPoint().row), .column = 0 });
        const lines = gpa.alloc(Line, @min(spec.lines.len, max_rows)) catch oom();
        const before: []const Line = if (old) |i| s.list.items[i].lines else &.{};
        for (lines, spec.lines[0..lines.len]) |*dst, src| dst.* = .{
            .text = sanitize(gpa, src.text),
            .style = src.style,
            .image = if (src.image) |img| storeImage(gpa, img, before) else null,
        };
        var block: Block = .{
            .id = id orelse s.next_id,
            .plugin_id = gpa.dupe(u8, plugin_id) catch oom(),
            // At the very end there is no character to hold on to.
            .anchor = if (offset == snapshot.len()) snapshot.anchorBefore(offset) else snapshot.anchorAfter(offset),
            .lines = lines,
            .until = if (spec.until) |u| gpa.dupe(u8, u) catch oom() else null,
            .badge = sanitize(gpa, spec.badge),
            .data = gpa.dupe(u8, spec.data) catch oom(),
        };
        if (old) |i| {
            // Data alone may change; the block stays where its line went.
            block.anchor = s.list.items[i].anchor;
            s.list.items[i].deinit(gpa);
            s.list.items[i] = block;
        } else {
            s.next_id += 1;
            s.list.append(gpa, block) catch oom();
        }
        return block.id;
    }

    /// Removes `plugin_id`'s block `id`, or all of them; whether any went.
    pub fn remove(s: *Blocks, gpa: Allocator, plugin_id: []const u8, id: ?u64) bool {
        var removed = false;
        var i = s.list.items.len;
        while (i > 0) {
            i -= 1;
            const b = &s.list.items[i];
            if (!std.mem.eql(u8, b.plugin_id, plugin_id)) continue;
            if (id) |want| if (b.id != want) continue;
            b.deinit(gpa);
            _ = s.list.orderedRemove(i);
            removed = true;
        }
        return removed;
    }

    /// The blocks whose line is still there (of `plugin_id`, or everyone's), with the line
    /// each is on now. Data is borrowed.
    pub fn infos(s: *const Blocks, arena: Allocator, snapshot: *const text_mod.BufferSnapshot, plugin_id: ?[]const u8) []Info {
        var out: std.ArrayList(Info) = .empty;
        for (s.list.items) |*b| {
            if (plugin_id) |p| if (!std.mem.eql(u8, b.plugin_id, p)) continue;
            const row = rowOf(snapshot, b) orelse continue;
            out.append(arena, .{ .id = b.id, .line = row, .badge = b.badge, .data = b.data }) catch oom();
        }
        return out.items;
    }

    /// The image `id`, if a block still has it. Borrowed.
    pub fn image(s: *const Blocks, id: u64) ?Image {
        for (s.list.items) |b| for (b.lines) |l| if (l.image) |img| if (img.id == id) return img;
        return null;
    }

    /// The rows to draw, by line, sorted. An image takes its rows when `graphics` (the
    /// view's terminal draws images); otherwise its line shows its text.
    pub fn layout(s: *const Blocks, arena: Allocator, snapshot: *const text_mod.BufferSnapshot, graphics: bool) []const viewport.Block {
        if (s.list.items.len == 0) return &.{};
        const rope = &snapshot.visible_text;
        var out: std.ArrayList(viewport.Block) = .empty;
        for (s.list.items) |*b| {
            if (b.lines.len == 0 and b.badge.len == 0) continue;
            var row = rowOf(snapshot, b) orelse continue;
            if (b.until) |prefix| row = sectionEnd(rope, row, prefix);
            var rows: std.ArrayList(view.BlockLine) = .empty;
            for (b.lines) |src| {
                const img = (if (graphics) src.image else null) orelse {
                    rows.append(arena, .{ .text = arena.dupe(u8, src.text) catch oom(), .style = src.style }) catch oom();
                    continue;
                };
                for (0..img.rows) |r| rows.append(arena, .{ .text = "", .image = .{
                    .id = img.id,
                    .row = @intCast(r),
                    .rows = img.rows,
                    .cols = img.cols,
                } }) catch oom();
            }
            out.append(arena, .{ .line = row, .rows = rows.items, .badge = arena.dupe(u8, b.badge) catch oom() }) catch oom();
        }
        std.mem.sort(viewport.Block, out.items, {}, struct {
            fn f(_: void, a: viewport.Block, b: viewport.Block) bool {
                return a.line < b.line;
            }
        }.f);
        // One entry per line.
        var n: usize = 0;
        for (out.items) |b| {
            if (n > 0 and out.items[n - 1].line == b.line) {
                out.items[n - 1].rows = std.mem.concat(arena, view.BlockLine, &.{ out.items[n - 1].rows, b.rows }) catch oom();
                if (b.badge.len > 0) out.items[n - 1].badge = b.badge;
            } else {
                out.items[n] = b;
                n += 1;
            }
        }
        return out.items[0..n];
    }

    fn rowOf(snapshot: *const text_mod.BufferSnapshot, b: *const Block) ?u32 {
        if (!b.anchor.isValid(snapshot)) return null;
        return snapshot.visible_text.offsetToPoint(snapshot.offsetForAnchor(&b.anchor)).row;
    }
};

const lineStartsWith = @import("../core/grapheme.zig").lineStartsWith;

fn isBlank(rope: *const Rope, row: u32) bool {
    const start = rope.pointToOffset(.{ .row = row, .column = 0 });
    var chunks = rope.chunksInRange(start, start + rope.lineLen(row));
    while (chunks.next()) |chunk| if (std.mem.indexOfNone(u8, chunk, " \t") != null) return false;
    return true;
}

/// The last non-blank line of the section that `head` starts.
// ponytail: scans the section on every view update; cache by buffer version if long
// sections ever show up in a profile.
fn sectionEnd(rope: *const Rope, head: u32, prefix: []const u8) u32 {
    var last = head;
    var row = head + 1;
    while (row <= rope.maxPoint().row and !lineStartsWith(rope, row, prefix)) : (row += 1) {
        if (!isBlank(rope, row)) last = row;
    }
    return last;
}

/// The section holding `row`: from the line starting with `prefix` at or above it (or the
/// first line) to its last non-blank line.
pub fn section(rope: *const Rope, row: u32, prefix: []const u8) view.LineRange {
    var head = row;
    while (head > 0 and !lineStartsWith(rope, head, prefix)) head -= 1;
    return .{ .start = head, .end = sectionEnd(rope, head, prefix) };
}

/// `img` kept, under the id of the same image in `before` (the lines it replaces) so that
/// clients that have it are not sent it again; null when it is not a PNG.
fn storeImage(gpa: Allocator, img: SpecImage, before: []const Line) ?Image {
    if (!isBase64Png(img.png)) return null;
    const id = for (before) |l| {
        if (l.image) |had| if (std.mem.eql(u8, had.png, img.png)) break had.id;
    } else next_image_id.fetchAdd(1, .monotonic);
    return .{
        .id = id,
        .png = gpa.dupe(u8, img.png) catch oom(),
        .cols = std.math.clamp(img.cols, 1, max_image_cols),
        .rows = std.math.clamp(img.rows, 1, max_image_rows),
    };
}

/// Whether `s` is padded standard base64 of a file starting with PNG's signature and
/// header. Clients pass it on to their terminal as it is, so nothing else may be in it.
pub fn isBase64Png(s: []const u8) bool {
    // The signature, then IHDR's length, type, width and height: 24 bytes, 32 characters.
    if (s.len < 32 or s.len % 4 != 0) return false;
    for (s, 0..) |c, i| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '+', '/' => {},
        // Only at the end, at most two.
        '=' => if (i < s.len - 2 or (i == s.len - 2 and s[s.len - 1] != '=')) return false,
        else => return false,
    };
    var head: [24]u8 = undefined;
    std.base64.standard.Decoder.decode(&head, s[0..32]) catch return false;
    return std.mem.eql(u8, head[0..8], "\x89PNG\r\n\x1a\n") and std.mem.eql(u8, head[12..16], "IHDR");
}

/// `text` as it may reach a terminal: tabs expanded and control characters dropped, so a
/// program's output cannot send escape sequences to the client.
pub fn sanitize(gpa: Allocator, text: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len and out.items.len < max_row_bytes) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const seq = text[i..@min(i + n, text.len)];
        i += seq.len;
        if (seq[0] == '\t') {
            out.appendSlice(gpa, "    ") catch oom();
        } else if (seq[0] < 0x20 or seq[0] == 0x7f or (seq.len == 2 and seq[0] == 0xc2 and seq[1] < 0xa0)) {
            continue;
        } else out.appendSlice(gpa, seq) catch oom();
    }
    return out.toOwnedSlice(gpa) catch oom();
}

test "sanitize drops escape sequences and expands tabs" {
    const gpa = std.testing.allocator;
    const got = sanitize(gpa, "a\x1b[31mb\tc\u{9b}d\r\n");
    defer gpa.free(got);
    try std.testing.expectEqualStrings("a[31mb    cd", got);
}

test "a block follows its section and hides with its line" {
    const gpa = std.testing.allocator;
    const Document = @import("../core/document.zig").Document;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var doc: Document = .init(gpa, "# %%\na = 1\n\n# %%\nb\n");
    defer doc.deinit();
    var blocks: Blocks = .{};
    defer blocks.deinit(gpa);
    const id = blocks.set(gpa, doc.snapshot(), "p", null, .{ .line = 0, .until = "# %%", .lines = &.{.{ .text = "1" }} }).?;
    try std.testing.expectEqual(1, blocks.layout(a, doc.snapshot(), true)[0].line);

    var ctx = doc.newViewContext();
    defer ctx.deinit(gpa);
    defer doc.closeViewContext(&ctx);
    _ = try doc.applyPointEditsFor(&ctx, &.{.{ .start = .{ .row = 1, .column = 5 }, .end = .{ .row = 1, .column = 5 }, .new_text = "\nc = 2" }});
    try std.testing.expectEqual(2, blocks.layout(a, doc.snapshot(), true)[0].line);

    _ = try doc.applyPointEditsFor(&ctx, &.{.{ .start = .{ .row = 0, .column = 0 }, .end = .{ .row = 1, .column = 0 }, .new_text = "" }});
    try std.testing.expectEqual(0, blocks.layout(a, doc.snapshot(), true).len);
    try std.testing.expect(blocks.remove(gpa, "p", id));
}

test "an image takes its rows where terminals draw images, its line's text elsewhere, and keeps its id" {
    const gpa = std.testing.allocator;
    const Document = @import("../core/document.zig").Document;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var doc: Document = .init(gpa, "# %%\nplot()\n");
    defer doc.deinit();
    var blocks: Blocks = .{};
    defer blocks.deinit(gpa);
    var b64: [32]u8 = undefined;
    const png = std.base64.standard.Encoder.encode(&b64, "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x02\x00\x00\x00\x01");
    const lines = [_]SpecLine{
        .{ .text = "out" },
        .{ .text = "[image/png]", .style = .muted, .image = .{ .png = png, .cols = 10, .rows = 3 } },
        // Not a PNG: only its text shows.
        .{ .text = "[bad]", .image = .{ .png = "AAAA", .cols = 10, .rows = 3 } },
    };
    const id = blocks.set(gpa, doc.snapshot(), "p", null, .{ .line = 0, .until = "# %%", .lines = &lines }).?;

    const drawn = blocks.layout(a, doc.snapshot(), true)[0].rows;
    try std.testing.expectEqual(5, drawn.len);
    try std.testing.expectEqualStrings("out", drawn[0].text);
    const img = drawn[1].image.?;
    try std.testing.expectEqual(0, img.row);
    try std.testing.expectEqual(2, drawn[3].image.?.row);
    try std.testing.expectEqual(10, img.cols);
    try std.testing.expectEqualStrings("[bad]", drawn[4].text);
    try std.testing.expectEqualStrings(png, blocks.image(img.id).?.png);

    const plain = blocks.layout(a, doc.snapshot(), false)[0].rows;
    try std.testing.expectEqual(3, plain.len);
    try std.testing.expectEqualStrings("[image/png]", plain[1].text);
    try std.testing.expectEqual(null, plain[1].image);

    // Set again with the same picture, it keeps its id; with another, it gets a new one.
    _ = blocks.set(gpa, doc.snapshot(), "p", id, .{ .line = 0, .until = "# %%", .lines = &lines });
    try std.testing.expectEqual(img.id, blocks.layout(a, doc.snapshot(), true)[0].rows[1].image.?.id);
    var other_b64: [32]u8 = undefined;
    const other = std.base64.standard.Encoder.encode(&other_b64, "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x03\x00\x00\x00\x01");
    _ = blocks.set(gpa, doc.snapshot(), "p", id, .{ .line = 0, .until = "# %%", .lines = &.{.{ .text = "", .image = .{ .png = other, .cols = 10, .rows = 3 } }} });
    const next = blocks.layout(a, doc.snapshot(), true)[0].rows[0].image.?.id;
    try std.testing.expect(next != img.id);
    try std.testing.expectEqual(null, blocks.image(img.id));
}
