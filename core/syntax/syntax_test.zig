//! The tests of `syntax.rs`, ported, and tests of what the port adds (text predicates).

const std = @import("std");
const t = std.testing;
const build_options = @import("build_options");
const Rope = @import("../../rope/rope.zig").Rope;
const Edit = @import("../../text/patch.zig").Edit;
const SemanticSpan = @import("../../protocol/view.zig").SemanticSpan;
const SpanKind = @import("../../protocol/view.zig").SpanKind;
const syntax = @import("syntax.zig");
const DocumentSyntax = syntax.DocumentSyntax;
const LanguageId = syntax.LanguageId;
const Query = @import("query.zig").Query;

/// Parses `rope` from scratch as `lang`.
fn parsed(gpa: std.mem.Allocator, rope: *const Rope, lang: LanguageId) !DocumentSyntax {
    var syn: DocumentSyntax = .init(.{});
    errdefer syn.deinit(gpa);
    syn.setLanguage(lang);
    const job = syn.takeParseJob(gpa, rope) orelse return error.NoJob;
    try t.expect(syn.finishParse(job.run(gpa)));
    return syn;
}

test "all four language grammars compile and highlight" {
    const gpa = t.allocator;
    for ([_]struct { LanguageId, []const u8 }{
        .{ .rust, "fn main() { let x: i32 = 42; }\n" },
        .{ .lua, "local function f(x) return x + 1 end\n" },
        .{ .toml, "[package]\nname = \"pilobolus\"\n" },
        .{ .json, "{\"enabled\": true, \"count\": 3}\n" },
    }) |case| {
        var rope: Rope = .fromSlice(gpa, case[1]);
        defer rope.deinit(gpa);
        var syn = try parsed(gpa, &rope, case[0]);
        defer syn.deinit(gpa);
        const lines = syn.highlightLines(gpa, &rope, 0, 1);
        defer syntax.freeLines(gpa, lines);
        try t.expect(lines.len > 0);
        t.expect(lines[0].len > 0) catch |err| {
            std.debug.print("expected highlight spans for {t}\n", .{case[0]});
            return err;
        };
    }
}

test "edits made while a parse job runs are replayed onto its result" {
    const gpa = t.allocator;
    var v0: Rope = .fromSlice(gpa, "fn a() {}\n");
    defer v0.deinit(gpa);
    var syn: DocumentSyntax = .init(.{});
    defer syn.deinit(gpa);
    syn.setLanguage(.rust);
    const job = syn.takeParseJob(gpa, &v0) orelse return error.NoJob;

    // The user keeps typing while the job parses `v0`.
    var v1: Rope = .fromSlice(gpa, "fn b() {}\nfn a() {}\n");
    defer v1.deinit(gpa);
    syn.applyPatch(gpa, &v0, &v1, &.{.init(0, 0, 0, 10)});
    try t.expectEqual(null, syn.takeParseJob(gpa, &v1)); // One job in flight at a time.

    try t.expect(syn.finishParse(job.run(gpa)));
    const shifted = syn.rootNode().?;
    try t.expectEqual(10, shifted.child(0).?.startByte());
    try t.expectEqual(19, shifted.child(0).?.endByte());

    // The replayed edit leaves the tree stale, so a follow-up job brings it up to date.
    const again = syn.takeParseJob(gpa, &v1) orelse return error.NoJob;
    try t.expect(syn.finishParse(again.run(gpa)));
    const root = syn.rootNode().?;
    try t.expectEqual(2, root.namedChildCount());
    try t.expectEqual(10, root.child(1).?.startByte());
    try t.expectEqual(19, root.child(1).?.endByte());
    try t.expectEqual(null, syn.takeParseJob(gpa, &v1)); // Nothing left to parse.
}

// At full size: with the small test chunks a 10 MiB rope takes seconds to build.
test "oversized buffers never get a parse job at full size" {
    if (build_options.small_sizes) return error.SkipZigTest;
    const gpa = t.allocator;
    const text = try gpa.alloc(u8, syntax.max_syntax_bytes + 1);
    defer gpa.free(text);
    @memset(text, 'x');
    var big: Rope = .fromSlice(gpa, text);
    defer big.deinit(gpa);
    var syn: DocumentSyntax = .init(.{});
    defer syn.deinit(gpa);
    syn.setLanguage(.json);
    try t.expectEqual(null, syn.takeParseJob(gpa, &big));
    try t.expectEqual(null, syn.rootNode());
}

test "a cancelled parse job is handed out again" {
    const gpa = t.allocator;
    var rope: Rope = .fromSlice(gpa, "{}");
    defer rope.deinit(gpa);
    var syn: DocumentSyntax = .init(.{});
    defer syn.deinit(gpa);
    syn.setLanguage(.json);
    const job = syn.takeParseJob(gpa, &rope) orelse return error.NoJob;
    try t.expectEqual(null, syn.takeParseJob(gpa, &rope)); // One job at a time.
    syn.cancelParse(gpa, job);
    const again = syn.takeParseJob(gpa, &rope) orelse return error.NoJob;
    try t.expect(syn.finishParse(again.run(gpa)));
    try t.expect(syn.rootNode() != null);
}

test "an obsolete parse is dropped" {
    const gpa = t.allocator;
    var rope: Rope = .fromSlice(gpa, "{}");
    defer rope.deinit(gpa);
    var syn: DocumentSyntax = .init(.{});
    defer syn.deinit(gpa);
    syn.setLanguage(.json);
    const job = syn.takeParseJob(gpa, &rope) orelse return error.NoJob;
    syn.setLanguage(.toml);
    try t.expect(!syn.finishParse(job.run(gpa)));
    try t.expectEqual(null, syn.rootNode());
}

test "every tags and imports query compiles against its grammar" {
    const gpa = t.allocator;
    for (LanguageId.all) |lang| {
        for ([_]?[]const u8{ lang.tagsQuery(), lang.importsQuery() }) |source| {
            var q = Query.init(gpa, lang.treeSitterLanguage(), source orelse continue, null) catch |err| {
                std.debug.print("{s} query failed: {t}\n", .{ lang.name(), err });
                return err;
            };
            q.deinit(gpa);
        }
    }
    try t.expectEqual(LanguageId.python, LanguageId.fromPath("a/b.py"));
    try t.expectEqual(LanguageId.python, LanguageId.fromName("python"));
}

test "languages from paths and names" {
    try t.expectEqual(LanguageId.json, LanguageId.fromPath("x/events.JSONL"));
    try t.expectEqual(LanguageId.rust, LanguageId.fromPath("a.b/c.d.rs"));
    try t.expectEqual(null, LanguageId.fromPath(".rs"));
    try t.expectEqual(null, LanguageId.fromPath("Makefile"));
    try t.expectEqual(null, LanguageId.fromPath("a."));
    try t.expectEqual(LanguageId.lua, LanguageId.fromPath("dir.lua/init.lua"));
    try t.expectEqual(LanguageId.rust, LanguageId.fromName(" RS\n"));
    try t.expectEqual(LanguageId.toml, LanguageId.fromName("\u{3000}toml\u{85}"));
    try t.expectEqual(null, LanguageId.fromName("ruby"));
}

/// The kind of the span covering column `col` of line 0.
fn kindAt(lines: []const []const SemanticSpan, col: u32) ?SpanKind {
    for (lines[0]) |s| if (s.start_byte <= col and col < s.end_byte) return s.kind;
    return null;
}

test "highlighting applies the text predicates" {
    const gpa = t.allocator;
    {
        // `#eq? self` and `#any-of?` builtins in Lua; `#match?` constants.
        var rope: Rope = .fromSlice(gpa, "print(self, selfx, MAX_2, Max)\n");
        defer rope.deinit(gpa);
        var syn = try parsed(gpa, &rope, .lua);
        defer syn.deinit(gpa);
        const lines = syn.highlightLines(gpa, &rope, 0, 1);
        defer syntax.freeLines(gpa, lines);
        try t.expectEqual(SpanKind.function, kindAt(lines, 0)); // print: function.builtin
        try t.expectEqual(SpanKind.constant, kindAt(lines, 6)); // self: variable.builtin
        try t.expectEqual(SpanKind.variable, kindAt(lines, 12)); // selfx
        try t.expectEqual(SpanKind.constant, kindAt(lines, 19)); // MAX_2
        try t.expectEqual(SpanKind.variable, kindAt(lines, 26)); // Max
    }
    {
        // tree-sitter-rust's all-caps constant pattern never matches (a stray `'` after
        // its `$`), so all-caps names stay constructors (`^[A-Z]`).
        var rope: Rope = .fromSlice(gpa, "fn f() { MAX; lower; }\n");
        defer rope.deinit(gpa);
        var syn = try parsed(gpa, &rope, .rust);
        defer syn.deinit(gpa);
        const lines = syn.highlightLines(gpa, &rope, 0, 1);
        defer syntax.freeLines(gpa, lines);
        try t.expectEqual(SpanKind.type, kindAt(lines, 9));
        try t.expectEqual(null, kindAt(lines, 14)); // Plain identifiers have no capture.
    }
}

/// Every node's points must be the rows and columns of its byte offsets in `rope`.
fn expectPointsMatchBytes(node: @import("ts.zig").Node, rope: *const Rope) !void {
    for ([_]struct { u32, @import("ts.zig").Point }{
        .{ node.startByte(), node.startPoint() },
        .{ node.endByte(), node.endPoint() },
    }) |pair| {
        const want = rope.offsetToPoint(pair[0]);
        t.expectEqual(want.row, pair[1].row) catch |err| return dump(node, err);
        t.expectEqual(want.column, pair[1].column) catch |err| return dump(node, err);
    }
    var i: u32 = 0;
    while (i < node.childCount()) : (i += 1) try expectPointsMatchBytes(node.child(i).?, rope);
}

fn dump(node: @import("ts.zig").Node, err: anyerror) anyerror {
    std.debug.print("{s} at {d}..{d}\n", .{ node.kind(), node.startByte(), node.endByte() });
    return err;
}

test "a patch shifts node points with their bytes" {
    const gpa = t.allocator;
    var v0: Rope = .fromSlice(gpa, "fn a() { 1 }\nfn b() { 2 }\nfn c() {}\n");
    defer v0.deinit(gpa);
    var syn = try parsed(gpa, &v0, .rust);
    defer syn.deinit(gpa);
    // Two edits in one patch, the first inserting lines mid-line, the second joining two.
    var v1: Rope = .fromSlice(gpa, "fn a() { 1, x\nyz\n }\nfn b() { 2 }fn c() {}\n");
    defer v1.deinit(gpa);
    syn.applyPatch(gpa, &v0, &v1, &.{ .init(10, 10, 10, 17), .init(25, 26, 32, 32) });
    try expectPointsMatchBytes(syn.rootNode().?, &v1);
}
