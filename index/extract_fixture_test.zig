//! Checks extraction against what the Rust index extracted from the same files
//! (`testdata/index/*.jsonl`, written by `crates/editor_index/tests/zig_fixtures.rs`).

const std = @import("std");
const t = std.testing;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const testdata = @import("../testdata.zig");
const lang = @import("lang.zig");
const extract = @import("extract.zig");

fn tagsJson(w: *std.json.Stringify, tags: []const lang.Tag) !void {
    try w.beginArray();
    for (tags) |tag| {
        try w.beginArray();
        try w.write(tag.name);
        try w.write(tag.kind.name());
        try w.write([_]u32{ tag.span.line, tag.span.col, tag.span.end_line, tag.span.end_col });
        try w.endArray();
    }
    try w.endArray();
}

/// What the generator writes for one case, from the Zig extraction.
fn caseJson(gpa: Allocator, out: *std.Io.Writer, d: *const extract.FileData, rel: []const u8) !void {
    var w: std.json.Stringify = .{ .writer = out };
    try w.beginObject();
    try w.objectField("hash");
    try w.print("\"{d}\"", .{d.hash});
    try w.objectField("size");
    try w.write(d.size);
    try w.objectField("tier");
    try w.write(if (d.tier) |tier| @tagName(tier) else null);
    try w.objectField("lang");
    try w.write(d.lang);
    try w.objectField("module");
    try w.write(d.module);
    try w.objectField("defs");
    try tagsJson(&w, d.tags.defs);
    try w.objectField("refs");
    try tagsJson(&w, d.tags.refs);
    try w.objectField("imports");
    try w.beginArray();
    for (d.tags.imports) |i| {
        try w.beginArray();
        try w.write(i.module);
        try w.write(i.line);
        try w.write(i.relative);
        try w.endArray();
    }
    try w.endArray();
    try w.objectField("keys");
    try w.beginArray();
    for (d.imports) |i| {
        try w.beginArray();
        try w.write(i.module);
        try w.write(i.key);
        try w.write(i.stem);
        try w.write(i.line);
        try w.endArray();
    }
    try w.endArray();
    try w.objectField("trigram_count");
    try w.write(d.trigrams.len);
    try w.objectField("trigram_hash");
    try w.print("\"{d}\"", .{extract.contentHash(std.mem.sliceAsBytes(d.trigrams))});
    try w.objectField("trigrams");
    try w.write(if (d.trigrams.len <= 64) d.trigrams else null);
    try w.objectField("dotted");
    const dotted = extract.dottedPath(gpa, rel);
    defer gpa.free(dotted);
    try w.write(dotted);
    try w.objectField("stem");
    try w.write(extract.moduleStem(rel));
    try w.endObject();
}

test "extraction matches the Rust index" {
    comptime std.debug.assert(@import("builtin").cpu.arch.endian() == .little);
    const gpa = t.allocator;
    var registry: lang.LanguageRegistry = .builtin(gpa);
    defer registry.deinit();
    var scratch: extract.Scratch = .init(gpa);
    defer scratch.deinit();

    var lines = testdata.lines(testdata.index_extract);
    var n: usize = 0;
    while (lines.next()) |line| : (n += 1) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const want = try std.json.parseFromSliceLeaky(Value, arena.allocator(), line, .{});
        const rel = want.object.get("rel").?.string;
        const text = want.object.get("text").?.string;
        const limits_v = want.object.get("limits").?.array.items;
        const limits: extract.Limits = .{
            .max_full_bytes = @intCast(limits_v[0].integer),
            .max_trigram_bytes = @intCast(limits_v[1].integer),
        };
        var d = extract.extractFile(gpa, &scratch, &registry, limits, rel, text);
        defer d.deinit();

        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try caseJson(gpa, &out.writer, &d, rel);
        const got = try std.json.parseFromSliceLeaky(Value, arena.allocator(), out.written(), .{});
        for (got.object.keys(), got.object.values()) |k, v| {
            const w = want.object.get(k) orelse return error.MissingField;
            if (!testdata.jsonEql(v, w)) {
                std.debug.print("case {d} ({s}): {s} differs\n got  {f}\n want {f}\n", .{ n, rel, k, std.json.fmt(v, .{}), std.json.fmt(w, .{}) });
                return error.Mismatch;
            }
        }
    }
    try t.expect(n >= 80);
}

test "import keys match the Rust index" {
    var lines = testdata.lines(testdata.index_import_keys);
    var n: usize = 0;
    while (lines.next()) |line| : (n += 1) {
        const parsed = try std.json.parseFromSlice(Value, t.allocator, line, .{});
        defer parsed.deinit();
        const o = parsed.value.object;
        const key = extract.importKey(t.allocator, o.get("lang").?.string, o.get("module").?.string);
        defer t.allocator.free(key);
        try t.expectEqualStrings(o.get("key").?.string, key);
    }
    try t.expect(n >= 30);
}
