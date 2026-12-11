//! Replays `testdata/core/document.jsonl`: the same keys through the same dialect, and the
//! same outside rewrites, disk writes, saves, outside edits and undos, must leave the Zig
//! document exactly as the fixture records after every step. The fixture started as the Rust
//! one's; cases whose behavior was corrected since record the Zig behavior.
//! `PB_UPDATE_FIXTURES=1` rewrites it from the current implementation.
//!
//! At full size only: the small test build splits insertions into 16-byte fragments, and
//! where an edit lands next to deleted text (before it or after) depends on the fragments
//! around it, in Rust's `apply_edit_internal` as in the port. Rust wrote the fixture with
//! insertions whole.

const std = @import("std");
const t = std.testing;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const testdata = @import("../testdata.zig");
const serde = @import("../protocol/serde.zig");
const KeyEvent = @import("../protocol/input.zig").KeyEvent;
const command = @import("command.zig");
const Dialect = @import("dialect/dialect.zig").Dialect;
const document = @import("document.zig");
const Document = document.Document;
const syntax = @import("syntax/syntax.zig");
const build_options = @import("build_options");

const registers = [_]u21{ '"', 'a', 'b', '0', '/' };

fn modeName(m: command.Mode) []const u8 {
    return switch (m) {
        .normal => "Normal",
        .select => "Select",
        .insert => "Insert",
    };
}

fn int(v: Value) usize {
    return @intCast(v.integer);
}

test "the document matches the Rust fixtures at full size" {
    if (build_options.small_sizes) return error.SkipZigTest;
    const gpa = t.allocator;
    const update = if (std.c.getenv("PB_UPDATE_FIXTURES")) |v| std.mem.eql(u8, std.mem.span(v), "1") else false;
    var cases = testdata.lines(testdata.core_document);
    var n: usize = 0;
    var cmds: std.ArrayList(command.Command) = .empty;
    defer cmds.deinit(gpa);
    var file: std.ArrayList(u8) = .empty;
    defer file.deinit(gpa);
    while (cases.next()) |line| : (n += 1) {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var root = try std.json.parseFromSliceLeaky(Value, arena, line, .{});
        const case = root.object;
        const kind: command.DialectKind = if (std.mem.eql(u8, case.get("dialect").?.string, "Vim")) .vim else .helix;
        const initial = case.get("text").?.string;

        var doc: Document = .init(gpa, initial);
        defer doc.deinit();
        switch (case.get("language").?) {
            .string => |name| doc.setLanguage(if (std.mem.eql(u8, name, "Rust")) .rust else if (std.mem.eql(u8, name, "Lua")) .lua else unreachable),
            else => {},
        }
        doc.parseSyntaxNow();
        switch (case.get("tab").?) {
            .array => |a| doc.setTabConfig(@intCast(a.items[0].integer), a.items[1].bool),
            else => {},
        }
        var dialect: Dialect = .init(kind);
        defer dialect.deinit(gpa);
        var ctx = doc.newViewContext();
        defer ctx.deinit(gpa);
        var regs: document.RegisterBank = .{};
        defer regs.deinit(gpa);
        var stale = doc.snapshot().clone(gpa);
        defer stale.deinit(gpa);
        // The last text, disk text and registers the fixture recorded (it records them only
        // when they change).
        var want_text: Value = .{ .string = initial };
        var want_disk: Value = .{ .string = initial };
        var want_regs: Value = .null;

        const steps = root.object.getPtr("steps").?.array.items;
        for (steps, 0..) |*step_value, i| {
            errdefer std.debug.print("case {d} ({s}), step {d}: {f}\n", .{ n, @tagName(kind), i, std.json.fmt(step_value.object.get("step").?, .{}) });
            const step = step_value.object.get("step").?.object;
            const want_result = step_value.object.get("result") orelse Value.null;
            var got_result: ?Value = null;
            if (step.get("keys")) |keys| {
                for (keys.array.items) |k| {
                    const key = try serde.read(KeyEvent, arena, k);
                    cmds.clearRetainingCapacity();
                    dialect.onKey(gpa, key, &cmds);
                    doc.executeAllFor(&ctx, &regs, cmds.items);
                }
            } else if (step.get("diff")) |new| {
                const tx = doc.applyExternalTextDiff(&stale, new.string);
                got_result = txValue(tx);
                if (!update) try expectTx(want_result, tx);
            } else if (step.get("disk")) |new| {
                const tx = doc.applyExternalDiskWrite(new.string);
                got_result = txValue(tx);
                if (!update) try expectTx(want_result, tx);
            } else if (step.get("save") != null) {
                doc.resetDiskSnapshotToBuffer();
            } else if (step.get("undo")) |undo| {
                const actor: command.Actor = if (std.mem.eql(u8, step.get("actor").?.string, "Human")) .human else .external;
                const done = if (undo.bool) doc.undoActorFor(&ctx, actor) else doc.redoActorFor(&ctx, actor);
                got_result = .{ .bool = done };
                if (!update) try t.expectEqual(want_result.bool, done);
            } else if (step.get("stale") != null) {
                stale.deinit(gpa);
                stale = doc.snapshot().clone(gpa);
            } else if (step.get("edits")) |edits| {
                const list = try arena.alloc(document.ExternalEdit, edits.array.items.len);
                for (edits.array.items, list) |e, *out| out.* = .{
                    .start = int(e.array.items[0]),
                    .end = int(e.array.items[1]),
                    .text = e.array.items[2].string,
                };
                if (doc.applyExternalEdits(&stale, list)) |tx| {
                    got_result = txValue(tx);
                    if (!update) try expectTx(want_result, tx);
                } else |_| {
                    got_result = .{ .string = "err" };
                    if (!update) try t.expectEqualStrings("err", want_result.string);
                }
            } else if (step.get("search")) |pattern| {
                regs.setSearchPattern(gpa, pattern.string);
            } else if (step.get("reopen") != null) {
                doc.closeViewContext(&ctx);
                ctx.deinit(gpa);
                ctx = doc.newViewContext();
            } else if (step.get("cursor")) |offset| {
                doc.setCursorFor(&ctx, int(offset));
            } else unreachable;
            doc.parseSyntaxNow();

            if (update) {
                if (got_result) |r| try step_value.object.put(arena, "result", r);
                try step_value.object.put(arena, "state", try actualState(arena, &doc, &ctx, &regs));
            } else {
                const state = step_value.object.get("state").?.object;
                if (state.get("text")) |v| want_text = v;
                if (state.get("disk")) |v| want_disk = v;
                if (state.get("regs")) |v| want_regs = v;
                try expectState(gpa, state, &doc, &ctx, &regs, want_text.string, want_disk.string, want_regs);
            }
        }

        if (update) {
            try root.object.put(arena, "highlight", try actualHighlight(arena, &doc));
            var encoded: std.Io.Writer.Allocating = .init(gpa);
            defer encoded.deinit();
            try std.json.Stringify.value(root, .{}, &encoded.writer);
            try file.appendSlice(gpa, encoded.written());
            try file.append(gpa, '\n');
        } else {
            const lines = doc.highlightLines(0, doc.rope().maxPoint().row + 1);
            defer syntax.freeLines(gpa, lines);
            const want = case.get("highlight").?.array.items;
            try t.expectEqual(want.len, lines.len);
            for (want, lines) |w, got| {
                try t.expectEqual(w.array.items.len, got.len);
                for (w.array.items, got) |span, g| {
                    try t.expectEqual(int(span.array.items[0]), g.start_byte);
                    try t.expectEqual(int(span.array.items[1]), g.end_byte);
                    try t.expect(std.ascii.eqlIgnoreCase(span.array.items[2].string, @tagName(g.kind)));
                }
            }
        }
    }
    try t.expectEqual(120, n);
    if (update) try std.Io.Dir.cwd().writeFile(t.io, .{ .sub_path = "testdata/core/document.jsonl", .data = file.items });
}

fn txValue(tx: ?u64) Value {
    return if (tx) |id| .{ .integer = @intCast(id) } else .null;
}

const fixture_registers = [_]u21{ '"', 'a', 'b', '0', '/' };

fn actualState(a: Allocator, doc: *const Document, ctx: *const document.ViewContext, regs: *const document.RegisterBank) !Value {
    var state: std.json.ObjectMap = .{};
    try state.put(a, "text", .{ .string = doc.text(a) });
    try state.put(a, "disk", .{ .string = doc.diskText(a) });
    var sel = doc.selectionsFor(ctx);
    defer sel.deinit(doc.gpa);
    var sels = std.json.Array.init(a);
    for (sel.items()) |r| {
        var s = std.json.Array.init(a);
        try s.append(.{ .integer = @intCast(r.anchor) });
        try s.append(.{ .integer = @intCast(r.head) });
        if (r.goal_column) |goal| try s.append(.{ .integer = @intCast(goal) }) else try s.append(.null);
        try sels.append(.{ .array = s });
    }
    try state.put(a, "sels", .{ .array = sels });
    try state.put(a, "primary", .{ .integer = @intCast(sel.primary_index) });
    try state.put(a, "mode", .{ .string = modeName(ctx.mode) });
    try state.put(a, "dirty", .{ .bool = doc.isDirty() });
    try state.put(a, "deferred", .{ .bool = doc.hasDeferredOps() });
    var ext = std.json.Array.init(a);
    try ext.append(.{ .integer = @intCast(doc.externalUndoDepth()) });
    try ext.append(.{ .integer = @intCast(doc.externalRedoDepth()) });
    if (doc.lastExternalTxId()) |id| try ext.append(.{ .integer = @intCast(id) }) else try ext.append(.null);
    try state.put(a, "ext", .{ .array = ext });
    var bank = std.json.Array.init(a);
    for (fixture_registers) |reg| {
        if (regs.get(reg)) |value| {
            var o: std.json.ObjectMap = .{};
            try o.put(a, "linewise", .{ .bool = value.linewise });
            var values = std.json.Array.init(a);
            for (value.values) |s| try values.append(.{ .string = try a.dupe(u8, s) });
            try o.put(a, "values", .{ .array = values });
            try bank.append(.{ .object = o });
        } else try bank.append(.null);
    }
    try state.put(a, "regs", .{ .array = bank });
    return .{ .object = state };
}

fn actualHighlight(a: Allocator, doc: *const Document) !Value {
    const lines = doc.highlightLines(0, doc.rope().maxPoint().row + 1);
    defer syntax.freeLines(doc.gpa, lines);
    var out = std.json.Array.init(a);
    for (lines) |spans| {
        var line = std.json.Array.init(a);
        for (spans) |span| {
            var s = std.json.Array.init(a);
            try s.append(.{ .integer = @intCast(span.start_byte) });
            try s.append(.{ .integer = @intCast(span.end_byte) });
            try s.append(.{ .string = @tagName(span.kind) });
            try line.append(.{ .array = s });
        }
        try out.append(.{ .array = line });
    }
    return .{ .array = out };
}

fn expectTx(want: Value, got: ?u64) !void {
    switch (want) {
        .null => try t.expectEqual(null, got),
        .integer => |id| try t.expectEqual(@as(?u64, @intCast(id)), got),
        else => return error.TestUnexpectedResult,
    }
}

fn expectState(
    gpa: Allocator,
    state: std.json.ObjectMap,
    doc: *const Document,
    ctx: *const document.ViewContext,
    regs: *const document.RegisterBank,
    want_text: []const u8,
    want_disk: []const u8,
    want_regs: Value,
) !void {
    const text = doc.text(gpa);
    defer gpa.free(text);
    try t.expectEqualStrings(want_text, text);
    const disk = doc.diskText(gpa);
    defer gpa.free(disk);
    try t.expectEqualStrings(want_disk, disk);

    var sel = doc.selectionsFor(ctx);
    defer sel.deinit(gpa);
    const want_sels = state.get("sels").?.array.items;
    errdefer printSelections(&sel);
    try t.expectEqual(want_sels.len, sel.items().len);
    for (want_sels, sel.items()) |w, r| {
        try t.expectEqual(int(w.array.items[0]), r.anchor);
        try t.expectEqual(int(w.array.items[1]), r.head);
        const goal: ?u32 = switch (w.array.items[2]) {
            .integer => |c| @intCast(c),
            else => null,
        };
        try t.expectEqual(goal, r.goal_column);
    }
    try t.expectEqual(int(state.get("primary").?), sel.primary_index);
    try t.expectEqualStrings(state.get("mode").?.string, modeName(ctx.mode));
    try t.expectEqual(state.get("dirty").?.bool, doc.isDirty());
    try t.expectEqual(state.get("deferred").?.bool, doc.hasDeferredOps());

    const ext = state.get("ext").?.array.items;
    try t.expectEqual(int(ext[0]), doc.externalUndoDepth());
    try t.expectEqual(int(ext[1]), doc.externalRedoDepth());
    try expectTx(ext[2], doc.lastExternalTxId());

    for (registers, want_regs.array.items) |reg, w| {
        errdefer std.debug.print("register {u}\n", .{reg});
        const got = regs.get(reg);
        switch (w) {
            .null => try t.expect(got == null),
            .object => |o| {
                const v = got orelse return error.TestExpectedEqual;
                try t.expectEqual(o.get("linewise").?.bool, v.linewise);
                const vals = o.get("values").?.array.items;
                try t.expectEqual(vals.len, v.values.len);
                for (vals, v.values) |a, b| try t.expectEqualStrings(a.string, b);
            },
            else => unreachable,
        }
    }
}

fn printSelections(sel: *const @import("selection.zig").SelectionSet) void {
    std.debug.print("got selections (primary {d}):", .{sel.primary_index});
    for (sel.items()) |r| std.debug.print(" [{d}, {d}, {?d}]", .{ r.anchor, r.head, r.goal_column });
    std.debug.print("\n", .{});
}
