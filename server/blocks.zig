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

/// A block as plugins hand it over and get it back.
pub const Spec = struct {
    line: u32,
    lines: []const view.BlockLine = &.{},
    until: ?[]const u8 = null,
    /// Labels the cell the line is in, in a document shown as cells ("[3]").
    badge: []const u8 = "",
    /// Never shown; the codec gets it on save.
    data: []const u8 = "",
};

pub const Info = struct { id: u64, line: u32, data: []const u8 };

const Block = struct {
    id: u64,
    plugin_id: []u8,
    anchor: text_mod.Anchor,
    lines: []view.BlockLine,
    until: ?[]u8,
    badge: []u8,
    data: []u8,

    fn deinit(b: *Block, gpa: Allocator) void {
        gpa.free(b.plugin_id);
        for (b.lines) |l| gpa.free(l.text);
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
        const lines = gpa.alloc(view.BlockLine, @min(spec.lines.len, max_rows)) catch oom();
        for (lines, spec.lines[0..lines.len]) |*dst, src| dst.* = .{ .text = sanitize(gpa, src.text), .style = src.style };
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

    pub fn clear(s: *Blocks, gpa: Allocator) void {
        for (s.list.items) |*b| b.deinit(gpa);
        s.list.clearRetainingCapacity();
    }

    /// The blocks whose line is still there (of `plugin_id`, or everyone's), with the line
    /// each is on now. Data is borrowed.
    pub fn infos(s: *const Blocks, arena: Allocator, snapshot: *const text_mod.BufferSnapshot, plugin_id: ?[]const u8) []Info {
        var out: std.ArrayList(Info) = .empty;
        for (s.list.items) |*b| {
            if (plugin_id) |p| if (!std.mem.eql(u8, b.plugin_id, p)) continue;
            const row = rowOf(snapshot, b) orelse continue;
            out.append(arena, .{ .id = b.id, .line = row, .data = b.data }) catch oom();
        }
        return out.items;
    }

    /// The rows to draw, by line, sorted.
    pub fn layout(s: *const Blocks, arena: Allocator, snapshot: *const text_mod.BufferSnapshot) []const viewport.Block {
        if (s.list.items.len == 0) return &.{};
        const rope = &snapshot.visible_text;
        var out: std.ArrayList(viewport.Block) = .empty;
        for (s.list.items) |*b| {
            if (b.lines.len == 0 and b.badge.len == 0) continue;
            var row = rowOf(snapshot, b) orelse continue;
            if (b.until) |prefix| row = sectionEnd(rope, row, prefix);
            const rows = arena.alloc(view.BlockLine, b.lines.len) catch oom();
            for (rows, b.lines) |*dst, src| dst.* = .{ .text = arena.dupe(u8, src.text) catch oom(), .style = src.style };
            out.append(arena, .{ .line = row, .rows = rows, .badge = arena.dupe(u8, b.badge) catch oom() }) catch oom();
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

/// Whether `row` starts with `prefix`.
pub fn lineStartsWith(rope: *const Rope, row: u32, prefix: []const u8) bool {
    if (rope.lineLen(row) < prefix.len) return false;
    const start = rope.pointToOffset(.{ .row = row, .column = 0 });
    var chunks = rope.chunksInRange(start, start + prefix.len);
    var n: usize = 0;
    while (chunks.next()) |chunk| : (n += chunk.len) if (!std.mem.eql(u8, chunk, prefix[n..][0..chunk.len])) return false;
    return true;
}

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
    try std.testing.expectEqual(1, blocks.layout(a, doc.snapshot())[0].line);

    var ctx = doc.newViewContext();
    defer ctx.deinit(gpa);
    defer doc.closeViewContext(&ctx);
    _ = try doc.applyPointEditsFor(&ctx, &.{.{ .start = .{ .row = 1, .column = 5 }, .end = .{ .row = 1, .column = 5 }, .new_text = "\nc = 2" }});
    try std.testing.expectEqual(2, blocks.layout(a, doc.snapshot())[0].line);

    _ = try doc.applyPointEditsFor(&ctx, &.{.{ .start = .{ .row = 0, .column = 0 }, .end = .{ .row = 1, .column = 0 }, .new_text = "" }});
    try std.testing.expectEqual(0, blocks.layout(a, doc.snapshot()).len);
    try std.testing.expect(blocks.remove(gpa, "p", id));
}
