//! Replays `testdata/core/syntax.jsonl`: highlights, syntax text objects, expanding and
//! shrinking, and highlights through incremental edits must be what the Rust code returned.

const std = @import("std");
const t = std.testing;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const testdata = @import("../../testdata.zig");
const Rope = @import("../../rope/rope.zig").Rope;
const Edit = @import("../../text/patch.zig").Edit;
const SpanKind = @import("../../protocol/view.zig").SpanKind;
const command = @import("../command.zig");
const syntax = @import("syntax.zig");
const DocumentSyntax = syntax.DocumentSyntax;

const kinds = [_]command.SyntaxNodeKind{ .function, .parameter, .block, .type, .statement, .comment };

fn expectRange(want: Value, got: ?command.ByteRange) !void {
    switch (want) {
        .null => try t.expectEqual(null, got),
        else => {
            const g = got orelse return error.TestExpectedEqual;
            try t.expectEqual(want.array.items[0].integer, @as(i64, @intCast(g.start)));
            try t.expectEqual(want.array.items[1].integer, @as(i64, @intCast(g.end)));
        },
    }
}

fn expectHighlight(gpa: Allocator, want: Value, syn: *const DocumentSyntax, rope: *const Rope) !void {
    try expectLines(gpa, want, syn, rope, 0, rope.maxPoint().row + 1);
}

fn expectLines(gpa: Allocator, want: Value, syn: *const DocumentSyntax, rope: *const Rope, start: u32, end: u32) !void {
    const lines = syn.highlightLines(gpa, rope, start, end);
    defer syntax.freeLines(gpa, lines);
    try t.expectEqual(want.array.items.len, lines.len);
    for (want.array.items, lines, 0..) |w, got, row| {
        errdefer std.debug.print("line {d}: want {f}\n", .{ row, std.json.fmt(w, .{}) });
        try t.expectEqual(w.array.items.len, got.len);
        for (w.array.items, got) |span, g| {
            try t.expectEqual(span.array.items[0].integer, g.start_byte);
            try t.expectEqual(span.array.items[1].integer, g.end_byte);
            try t.expect(std.ascii.eqlIgnoreCase(span.array.items[2].string, @tagName(g.kind)));
        }
    }
}

fn parseNow(gpa: Allocator, syn: *DocumentSyntax, rope: *const Rope) !void {
    if (syn.takeParseJob(gpa, rope)) |job| try t.expect(syn.finishParse(job.run(gpa)));
}

/// `text` with a sorted, disjoint patch (`[old_start, old_end, insert]`s) applied, and its
/// edits with new ranges in new-text coordinates.
fn splice(arena: Allocator, text: []const u8, patch: []const Value) !struct { []const u8, []const Edit(usize) } {
    var out: std.ArrayList(u8) = .empty;
    const edits = try arena.alloc(Edit(usize), patch.len);
    var prev: usize = 0;
    for (patch, edits) |p, *e| {
        const start: usize = @intCast(p.array.items[0].integer);
        const end: usize = @intCast(p.array.items[1].integer);
        const insert = p.array.items[2].string;
        try out.appendSlice(arena, text[prev..start]);
        const new_start = out.items.len;
        try out.appendSlice(arena, insert);
        e.* = .init(start, end, new_start, out.items.len);
        prev = end;
    }
    try out.appendSlice(arena, text[prev..]);
    return .{ out.items, edits };
}

test "syntax matches the Rust fixtures" {
    const gpa = t.allocator;
    var lines = testdata.lines(testdata.core_syntax);
    var n: usize = 0;
    while (lines.next()) |line| : (n += 1) {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const case = (try std.json.parseFromSliceLeaky(Value, arena, line, .{})).object;
        errdefer std.debug.print("case {d} ({s})\n", .{ n, case.get("lang").?.string });
        const lang = syntax.LanguageId.fromName(case.get("lang").?.string).?;
        const text = case.get("text").?.string;

        var rope: Rope = .fromSlice(gpa, text);
        defer rope.deinit(gpa);
        var syn: DocumentSyntax = .init(.{});
        defer syn.deinit(gpa);
        syn.setLanguage(lang);
        try parseNow(gpa, &syn, &rope);

        try expectHighlight(gpa, case.get("highlight").?, &syn, &rope);
        for (case.get("windows").?.array.items) |w| {
            const a = w.array.items;
            errdefer std.debug.print("window {d}..{d}\n", .{ a[0].integer, a[1].integer });
            try expectLines(gpa, a[2], &syn, &rope, @intCast(a[0].integer), @intCast(a[1].integer));
        }
        for (case.get("objects").?.array.items) |o| {
            const a = o.array.items;
            errdefer std.debug.print("object {f}\n", .{std.json.fmt(o, .{})});
            const scope: command.TextObjectScope = if (a[2].bool) .around else .inside;
            try expectRange(a[3], syn.syntaxObjectRange(&rope, @intCast(a[0].integer), kinds[@intCast(a[1].integer)], scope));
        }
        for (case.get("expands").?.array.items) |e| {
            const a = e.array.items;
            errdefer std.debug.print("expand {f}\n", .{std.json.fmt(e, .{})});
            try expectRange(a[2], syn.expandSyntaxSelection(.{ .start = @intCast(a[0].integer), .end = @intCast(a[1].integer) }));
        }
        for (case.get("shrinks").?.array.items) |e| {
            const a = e.array.items;
            errdefer std.debug.print("shrink {f}\n", .{std.json.fmt(e, .{})});
            try expectRange(a[2], syn.shrinkSyntaxSelection(.{ .start = @intCast(a[0].integer), .end = @intCast(a[1].integer) }));
        }

        var cur_text = text;
        var cur = rope.clone(gpa);
        defer cur.deinit(gpa);
        for (case.get("steps").?.array.items, 0..) |step_value, i| {
            const step = step_value.object;
            errdefer std.debug.print("step {d}\n", .{i});
            var job: ?syntax.ParseJob = null;
            errdefer if (job) |*j| j.deinit(gpa);
            for (step.get("patches").?.array.items, 0..) |patch, p| {
                const next_text, const edits = try splice(arena, cur_text, patch.array.items);
                var next: Rope = .fromSlice(gpa, next_text);
                syn.applyPatch(gpa, &cur, &next, edits);
                cur.deinit(gpa);
                cur = next;
                cur_text = next_text;
                if (i == 1 and p == 0) job = syn.takeParseJob(gpa, &cur) orelse return error.NoJob;
            }
            try expectHighlight(gpa, step.get("shifted").?, &syn, &cur);
            if (job) |j| {
                job = null;
                try t.expect(syn.finishParse(j.run(gpa)));
            }
            try expectHighlight(gpa, step.get("replayed").?, &syn, &cur);
            try parseNow(gpa, &syn, &cur);
            try expectHighlight(gpa, step.get("reparsed").?, &syn, &cur);
        }
    }
    try t.expectEqual(40, n);
}
