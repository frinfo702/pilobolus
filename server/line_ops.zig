//! The splices that turn the lines a view was last sent into its current ones. Port of
//! `crates/editor_server/src/diff.rs`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const view = @import("../protocol/view.zig");
const VisibleLine = view.VisibleLine;
const LinePatchOp = view.LinePatchOp;
const diff = @import("../diff/diff.zig");

/// Whether two lines would be sent the same: text, spans, marks, gutter and diagnostic.
pub fn lineEql(a: VisibleLine, b: VisibleLine) bool {
    return std.mem.eql(u8, a.text, b.text) and
        sliceEql(view.SemanticSpan, a.spans, b.spans) and
        sliceEql(view.MarkSpan, a.marks, b.marks) and
        a.gutter == b.gutter and
        blocksEql(a.below, b.below) and
        std.meta.eql(a.cell, b.cell) and
        diagnosticEql(a.diagnostic, b.diagnostic);
}

fn diagnosticEql(a: ?view.LineDiagnostic, b: ?view.LineDiagnostic) bool {
    if (a == null or b == null) return a == null and b == null;
    return a.?.severity == b.?.severity and std.mem.eql(u8, a.?.message, b.?.message);
}

fn blocksEql(a: []const view.BlockLine, b: []const view.BlockLine) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x.style != y.style or !std.mem.eql(u8, x.text, y.text) or !std.meta.eql(x.image, y.image)) return false;
    return true;
}

fn sliceEql(comptime T: type, a: []const T, b: []const T) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.meta.eql(x, y)) return false;
    return true;
}

const LinesEql = struct {
    old: []const VisibleLine,
    new: []const VisibleLine,

    pub fn eql(c: LinesEql, i: usize, j: usize) bool {
        return lineEql(c.old[i], c.new[j]);
    }
};

/// `compute_line_ops`: splices, applied in order, that turn `old` into `new`; none when they
/// are equal. The inserted lines are `new`'s (not copied); the ops are allocated in `arena`.
pub fn computeLineOps(arena: Allocator, old: []const VisibleLine, new: []const VisibleLine) []const LinePatchOp {
    if (old.len == new.len) {
        for (old, new) |a, b| {
            if (!lineEql(a, b)) break;
        } else return &.{};
    }
    const ops = diff.captureDiff(arena, LinesEql{ .old = old, .new = new }, old.len, new.len);
    var out: std.ArrayList(LinePatchOp) = .empty;
    // `lines[..pos]` already equals `new[..pos]` and `lines[pos..]` holds the rest of `old`;
    // tracking it avoids the inactive side's index of deletes and inserts.
    var pos: u32 = 0;
    for (ops) |op| {
        const insert = new[op.new_index..][0..op.new_len];
        switch (op.tag) {
            .equal => {
                pos += @intCast(op.old_len);
                continue;
            },
            .delete => out.append(arena, splice(pos, op.old_len, &.{})) catch oom(),
            .insert => out.append(arena, splice(pos, 0, insert)) catch oom(),
            .replace => out.append(arena, splice(pos, op.old_len, insert)) catch oom(),
        }
        pos += @intCast(op.new_len);
    }
    return out.items;
}

fn splice(index: u32, delete_count: usize, insert: []const VisibleLine) LinePatchOp {
    return .{ .splice = .{ .index = index, .delete_count = @intCast(delete_count), .insert = insert } };
}

fn oom() noreturn {
    @panic("out of memory");
}

const t = std.testing;

fn plain(text: []const u8) VisibleLine {
    return .{ .text = text, .spans = &.{} };
}

fn expectPatched(old: []const VisibleLine, new: []const VisibleLine) !void {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lines: std.ArrayList(VisibleLine) = .empty;
    try lines.appendSlice(arena, old);
    for (computeLineOps(arena, old, new)) |op| {
        const s = op.splice;
        try lines.replaceRange(arena, s.index, s.delete_count, s.insert);
    }
    try t.expectEqual(new.len, lines.items.len);
    for (new, lines.items) |want, got| try t.expect(lineEql(want, got));
}

test "identical lines need no ops" {
    const a = [_]VisibleLine{ plain("one"), plain("two") };
    try t.expectEqual(0, computeLineOps(t.allocator, &a, &a).len);
}

test "splices turn the old lines into the new ones" {
    try expectPatched(
        &.{ plain("a"), plain("b"), plain("c"), plain("d") },
        &.{ plain("a"), plain("B1"), plain("B2"), plain("d"), plain("e") },
    );
    try expectPatched(&.{}, &.{ plain("x"), plain("y") });
    try expectPatched(&.{ plain("x"), plain("y") }, &.{});
}

test "splices handle a duplicate prefix insert, and spans count" {
    const kw = [_]view.SemanticSpan{.{ .start_byte = 0, .end_byte = 1, .kind = .keyword }};
    const kw2 = [_]view.SemanticSpan{.{ .start_byte = 2, .end_byte = 3, .kind = .keyword }};
    try expectPatched(
        &.{ .{ .text = "b", .spans = &kw }, plain("pa"), plain("stbeta") },
        &.{ plain("pa"), .{ .text = "stb", .spans = &kw2 }, plain("pa"), plain("stbeta") },
    );
    // Same text, other spans: still a change.
    const a = [_]VisibleLine{.{ .text = "b", .spans = &kw }};
    const b = [_]VisibleLine{plain("b")};
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    try t.expectEqual(1, computeLineOps(arena_state.allocator(), &a, &b).len);
}
