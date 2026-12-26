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

fn sampleText(lang: LanguageId) []const u8 {
    return switch (lang) {
        .rust => "fn main() { let x: i32 = 42; }\n",
        .lua => "local function f(x) return x + 1 end\n",
        .toml => "[package]\nname = \"pilobolus\"\n",
        .json => "{\"enabled\": true, \"count\": 3}\n",
        .python => "def f(x):\n    return x + 1\n",
        .zig => "fn main() void {}\n",
        .javascript => "function f(x) { return x + 1; }\n",
        .typescript => "function f(x: number): number { return x + 1; }\n",
        .tsx => "function f(x: number) { return <div>{x}</div>; }\n",
        .go => "package main\nfunc main() { x := 1; _ = x }\n",
        .c => "int main(void) { return 0; }\n",
        .cpp => "class A { public: int x; };\n",
        .csharp => "class A { void Main() { var x = 1; } }\n",
        .java => "class A { int x = 1; }\n",
        .bash => "if true; then echo hi; fi\n",
        .html => "<div class=\"a\">hi</div>\n",
        .css => "body { color: red; }\n",
        .yaml => "key: value\nflag: true\n",
        .ruby => "def foo(x)\n  x + 1\nend\n",
        .kotlin => "fun main() { val x = 1 }\n",
        .swift => "func main() { let x = 1 }\n",
        .php => "<?php\nfunction f($x) { return $x + 1; }\n",
        .nix => "let x = 1; in x\n",
        .scala => "def main(args: Array[String]): Unit = ()\n",
        .dart => "void main() { var x = 1; }\n",
        .r => "f <- function(x) {\n  x + 1\n}\n",
        .haskell => "main :: IO ()\nmain = putStrLn \"hi\"\n",
        .elixir => "defmodule A do\n  def f(x), do: x + 1\nend\n",
        .markdown => "# Title\n",
        .typst => "#let x = 1\n",
        .dockerfile => "FROM alpine\n",
        .ocaml => "let x = 1\n",
        .ocaml_interface => "val x : int\n",
        .clojure => "(def x 1)\n",
        .cmake => "set(A 1)\n",
        .svelte => "<div>{x}</div>\n",
        .proto => "message A { int32 x = 1; }\n",
    };
}

test "all built-in language grammars compile and highlight" {
    const gpa = t.allocator;
    for (LanguageId.all) |lang| {
        const text = sampleText(lang);
        var rope: Rope = .fromSlice(gpa, text);
        defer rope.deinit(gpa);
        var syn = try parsed(gpa, &rope, lang);
        defer syn.deinit(gpa);
        const lines = syn.highlightLines(gpa, &rope, 0, rope.maxPoint().row + 1);
        defer syntax.freeLines(gpa, lines);
        try t.expect(lines.len > 0);
        var meaningful = false;
        for (lines) |spans| for (spans) |span| {
            if (span.kind != .punctuation) meaningful = true;
        };
        t.expect(meaningful) catch |err| {
            std.debug.print("expected non-punctuation highlight spans for {t}\n", .{lang});
            return err;
        };
    }
}

test "zig and tsx highlight keywords, functions and tags" {
    const gpa = t.allocator;
    {
        var rope: Rope = .fromSlice(gpa, "fn main() void {}\n");
        defer rope.deinit(gpa);
        var syn = try parsed(gpa, &rope, .zig);
        defer syn.deinit(gpa);
        const lines = syn.highlightLines(gpa, &rope, 0, 1);
        defer syntax.freeLines(gpa, lines);
        try t.expectEqual(SpanKind.keyword, kindAt(lines, 0).?);
        try t.expectEqual(SpanKind.function, kindAt(lines, 3).?);
    }
    {
        const text = "function f() { return <div>x</div>; }\n";
        var rope: Rope = .fromSlice(gpa, text);
        defer rope.deinit(gpa);
        var syn = try parsed(gpa, &rope, .tsx);
        defer syn.deinit(gpa);
        const lines = syn.highlightLines(gpa, &rope, 0, 1);
        defer syntax.freeLines(gpa, lines);
        try t.expectEqual(SpanKind.keyword, kindAt(lines, 0).?);
        try t.expectEqual(SpanKind.function, kindAt(lines, @intCast(std.mem.indexOf(u8, text, "div").?)).?);
    }
}

test "language names are standard LSP identifiers" {
    try t.expectEqualStrings("csharp", LanguageId.csharp.name());
    try t.expectEqualStrings("shellscript", LanguageId.bash.name());
    try t.expectEqualStrings("typescriptreact", LanguageId.tsx.name());
    try t.expectEqualStrings("typescript", LanguageId.typescript.name());
    // Hover fences code with `name()` and the popup reads it back with `fromName()`.
    for (LanguageId.all) |l| try t.expectEqual(l, LanguageId.fromName(l.name()));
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
    try t.expectEqual(LanguageId.zig, LanguageId.fromPath("src/main.zig"));
    try t.expectEqual(LanguageId.zig, LanguageId.fromPath("build.zig.zon"));
    try t.expectEqual(LanguageId.typescript, LanguageId.fromPath("a.ts"));
    try t.expectEqual(LanguageId.tsx, LanguageId.fromPath("a.tsx"));
    try t.expectEqual(LanguageId.bash, LanguageId.fromPath("run.sh"));
    try t.expectEqual(LanguageId.rust, LanguageId.fromName(" RS\n"));
    try t.expectEqual(LanguageId.toml, LanguageId.fromName("\u{3000}toml\u{85}"));
    try t.expectEqual(LanguageId.csharp, LanguageId.fromName("CS"));
    try t.expectEqual(LanguageId.csharp, LanguageId.fromName("csharp"));
    try t.expectEqual(LanguageId.bash, LanguageId.fromName("shellscript"));
    try t.expectEqual(LanguageId.tsx, LanguageId.fromName("typescriptreact"));
    try t.expectEqual(null, LanguageId.fromName("cobol"));
    try t.expectEqual(LanguageId.dockerfile, LanguageId.fromPath("a/Dockerfile"));
    try t.expectEqual(LanguageId.dockerfile, LanguageId.fromPath("Containerfile"));
    try t.expectEqual(LanguageId.dockerfile, LanguageId.fromPath("api.dockerfile"));
    try t.expectEqual(LanguageId.cmake, LanguageId.fromPath("a/CMakeLists.txt"));
    try t.expectEqual(LanguageId.ocaml_interface, LanguageId.fromPath("a.mli"));
    try t.expectEqual(LanguageId.ocaml_interface, LanguageId.fromName("ocaml.interface"));
    try t.expectEqualStrings("ocaml.interface", LanguageId.ocaml_interface.name());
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
