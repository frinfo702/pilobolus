//! The `editor_core` benchmarks from `crates/editor_core/benches/core_benchmark.rs`, timed
//! on the Zig port against the Rust numbers in `zig/bench/baseline.json`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const pb = @import("pilobolus");
const Document = pb.core.Document;
const Dialect = pb.core.Dialect;
const Command = pb.core.Command;
const input = pb.protocol.input;
const harness = @import("harness.zig");

fn sampleSource(gpa: Allocator, approx_bytes: usize) ![]u8 {
    const line = "fn process_item(idx: usize, value: &str) -> usize { idx + value.len() }\n";
    const repeats = @max(approx_bytes / line.len, 1);
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(gpa);
    for (0..repeats) |_| try text.appendSlice(gpa, line);
    return text.toOwnedSlice(gpa);
}

const KeystrokeCtx = struct {
    gpa: Allocator,
    doc: *Document,
    dialect: *Dialect,
    key: input.KeyEvent,
    cmds: *std.ArrayList(Command),
};

fn keystroke(c: *const KeystrokeCtx) void {
    c.cmds.clearRetainingCapacity();
    c.dialect.onKey(c.gpa, c.key, c.cmds);
    c.doc.executeAll(c.cmds.items);
    var set = c.doc.selections();
    defer set.deinit(c.gpa);
    const p = set.primary();
    if (p.to() + 64 >= c.doc.len()) {
        c.doc.execute(.{ .select = .{ .goto_line = .{ .line_1_based = 1, .behavior = .move } } });
    }
}

const MultiCursorCtx = struct { gpa: Allocator, text: []const u8, keys: []const input.KeyEvent };

fn multicursor(c: *const MultiCursorCtx) void {
    var doc = Document.init(c.gpa, c.text);
    defer doc.deinit();
    var helix = Dialect.init(.helix);
    var cmds: std.ArrayList(Command) = .empty;
    defer cmds.deinit(c.gpa);
    for (c.keys) |key| {
        cmds.clearRetainingCapacity();
        helix.onKey(c.gpa, key, &cmds);
        doc.executeAll(cmds.items);
    }
    doc.execute(.{ .edit = .{ .insert_text = "pub " } });
    doc.execute(.{ .edit = .{ .delete_backward = .{ .count = 4 } } });
    std.mem.doNotOptimizeAway(doc.len());
}

const ExternalCtx = struct { doc: *Document, disk: *const pb.text.BufferSnapshot, modified: []const u8 };

fn external(c: *const ExternalCtx) void {
    _ = c.doc.applyExternalTextDiff(c.disk, c.modified);
    _ = c.doc.undoActor(.external);
}

pub fn run(gpa: Allocator, io: Io, results: *harness.Results) !void {
    const source = try sampleSource(gpa, 100 * 1024);
    defer gpa.free(source);
    const keys = try input.parseKeyNotation(gpa, "w");
    defer gpa.free(keys);
    var doc = Document.init(gpa, source);
    defer doc.deinit();
    var helix = Dialect.init(.helix);
    var cmds: std.ArrayList(Command) = .empty;
    defer cmds.deinit(gpa);
    var key_ctx = KeystrokeCtx{ .gpa = gpa, .doc = &doc, .dialect = &helix, .key = keys[0], .cmds = &cmds };
    try results.add("helix_single_keystroke_100kb", try harness.time(gpa, io, &key_ctx, keystroke, 20, 5));

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (0..150) |i| {
        const line = try std.fmt.allocPrint(gpa, "line_{d:0>3} = value;\n", .{i});
        defer gpa.free(line);
        try text.appendSlice(gpa, line);
    }
    const multi_keys = try input.parseKeyNotation(gpa, "99C");
    defer gpa.free(multi_keys);
    // The timed routine must really edit 100 cursors; check the setup once, outside it.
    {
        var check_doc = Document.init(gpa, text.items);
        defer check_doc.deinit();
        var check_helix = Dialect.init(.helix);
        var check_cmds: std.ArrayList(Command) = .empty;
        defer check_cmds.deinit(gpa);
        for (multi_keys) |key| {
            check_cmds.clearRetainingCapacity();
            check_helix.onKey(gpa, key, &check_cmds);
            check_doc.executeAll(check_cmds.items);
        }
        var set = check_doc.selections();
        defer set.deinit(gpa);
        std.debug.assert(set.len() == 100);
    }
    var multi_ctx = MultiCursorCtx{ .gpa = gpa, .text = text.items, .keys = multi_keys };
    try results.add("multicursor_100_insert_and_delete", try harness.time(gpa, io, &multi_ctx, multicursor, 5, 1));

    const base = try sampleSource(gpa, 20 * 1024);
    defer gpa.free(base);
    var ext_doc = Document.init(gpa, base);
    defer ext_doc.deinit();
    var disk = ext_doc.snapshot().clone(gpa);
    defer disk.deinit(gpa);
    ext_doc.execute(.{ .select = .{ .goto_line = .{ .line_1_based = 150, .behavior = .move } } });
    ext_doc.execute(.{ .edit = .{ .insert_text = "// human\n" } });
    const modified = try std.mem.concat(gpa, u8, &.{
        "// External header added by agent\n",
        base,
        "// External footer added by agent\n",
    });
    defer gpa.free(modified);
    var ext_ctx = ExternalCtx{ .doc = &ext_doc, .disk = &disk, .modified = modified };
    try results.add("external_diff_merge_and_actor_undo_20kb", try harness.time(gpa, io, &ext_ctx, external, 10, 1));
}
