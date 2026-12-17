//! The index end to end: scanning, queries, incremental updates, restarts, overlays, edges.
//! Port of `crates/editor_index/tests/index.rs`.

const std = @import("std");
const t = std.testing;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const index = @import("index.zig");
const query = @import("query.zig");
const lang = @import("lang.zig");
const store = @import("store.zig");
const sqlite = @import("sqlite.zig");

const Overlay = query.Overlay;
const Hit = query.Hit;

/// A workspace and an index cache in a temporary directory; an arena for everything else.
const Ws = struct {
    tmp: t.TmpDir,
    arena_state: *std.heap.ArenaAllocator,
    arena: Allocator,
    root: []const u8,
    cache: []const u8,
    registry: *lang.LanguageRegistry,

    fn init() !Ws {
        var tmp = t.tmpDir(.{});
        errdefer tmp.cleanup();
        const arena_state = try t.allocator.create(std.heap.ArenaAllocator);
        arena_state.* = .init(t.allocator);
        const arena = arena_state.allocator();
        const base = try tmp.dir.realPathFileAlloc(t.io, ".", arena);
        const root = try std.fs.path.join(arena, &.{ base, "ws" });
        try Io.Dir.cwd().createDirPath(t.io, root);
        const registry = try t.allocator.create(lang.LanguageRegistry);
        registry.* = .builtin(t.allocator);
        return .{
            .tmp = tmp,
            .arena_state = arena_state,
            .arena = arena,
            .root = root,
            .cache = try std.fs.path.join(arena, &.{ base, "cache" }),
            .registry = registry,
        };
    }

    fn deinit(ws: *Ws) void {
        ws.registry.deinit();
        t.allocator.destroy(ws.registry);
        ws.arena_state.deinit();
        t.allocator.destroy(ws.arena_state);
        ws.tmp.cleanup();
    }

    fn path(ws: *const Ws, rel: []const u8) []const u8 {
        return std.fs.path.join(ws.arena, &.{ ws.root, rel }) catch unreachable;
    }

    fn write(ws: *const Ws, rel: []const u8, text: []const u8) []const u8 {
        const p = ws.path(rel);
        Io.Dir.cwd().createDirPath(t.io, std.fs.path.dirname(p).?) catch unreachable;
        Io.Dir.cwd().writeFile(t.io, .{ .sub_path = p, .data = text }) catch unreachable;
        return p;
    }

    fn opts(ws: *const Ws) index.Options {
        return .{ .root = ws.root, .dir = ws.cache, .threads = 2, .registry = ws.registry };
    }

    fn open(ws: *const Ws) !*index.Index {
        return openWith(ws.opts());
    }
};

fn openWith(opts: index.Options) !*index.Index {
    const i = try index.Index.open(t.allocator, t.io, opts);
    i.handle().sync();
    return i;
}

fn sample(ws: *const Ws) void {
    _ = ws.write("src/lib.rs", "mod geo;\nuse crate::geo::Circle;\n\npub fn area_of(c: &Circle) -> f64 {\n    c.area()\n}\n");
    _ = ws.write("src/geo.rs", "pub struct Circle { r: f64 }\n\nimpl Circle {\n    pub fn area(&self) -> f64 { 3.14 * self.r * self.r }\n}\n");
    _ = ws.write("lua/pb/util.lua", "local M = {}\nfunction M.area_of(c) return c end\nreturn M\n");
    _ = ws.write("lua/main.lua", "local util = require('pb.util')\nprint(util.area_of(1))\n");
    _ = ws.write("py/pkg/__init__.py", "");
    _ = ws.write("py/pkg/shapes.py", "class Square:\n    def area(self):\n        return 1\n");
    _ = ws.write("py/app.py", "from pkg.shapes import Square\nprint(Square().area())\n");
    _ = ws.write(".gitignore", "target/\n");
    _ = ws.write("target/gen.rs", "fn area_of() {}\n");
}

fn locs(arena: Allocator, hits: []const Hit) []const []const u8 {
    const out = arena.alloc([]const u8, hits.len) catch unreachable;
    for (hits, out) |h, *o| o.* = std.fmt.allocPrint(arena, "{s}:{d}:{d}", .{ h.path, h.span.line + 1, h.span.col + 1 }) catch unreachable;
    return out;
}

fn expectLocs(want: []const []const u8, arena: Allocator, hits: []const Hit) !void {
    const got = locs(arena, hits);
    if (got.len == want.len) {
        for (got, want) |g, w| {
            if (!std.mem.eql(u8, g, w)) break;
        } else return;
    }
    std.debug.print("want {any}\n got {any}\n", .{ want, got });
    return error.TestExpectedEqual;
}

fn grepFor(h: index.Handle, arena: Allocator, pattern: []const u8, overlay: *const Overlay) ![]Hit {
    return query.grep(h, arena, .{ .pattern = pattern, .limit = 10 }, overlay);
}

fn noneIn(hits: []const Hit, prefix: []const u8) bool {
    for (hits) |h| if (std.mem.startsWith(u8, h.path, prefix)) return false;
    return true;
}

const none: Overlay = .empty;

test "symbols, definitions, references, grep and deps" {
    var ws = try Ws.init();
    defer ws.deinit();
    sample(&ws);
    const idx = try ws.open();
    defer idx.close();
    const h = idx.handle();
    const a = ws.arena;

    const defs = try query.definitions(h, a, "area_of", &.{}, &none);
    try expectLocs(&.{ "lua/pb/util.lua:2:12", "src/lib.rs:4:8" }, a, defs);
    for (defs) |d| try t.expectEqual(query.Source.tags, d.source);

    try expectLocs(&.{ "py/pkg/shapes.py:2:9", "src/geo.rs:4:12" }, a, try query.symbols(h, a, "area", .exact, &.{.method}, 10, &none));
    try t.expectEqualStrings("Circle", (try query.symbols(h, a, "Ci", .prefix, &.{}, 10, &none))[0].name.?);
    try t.expectEqualStrings("Square", (try query.symbols(h, a, "sqr", .fuzzy, &.{}, 10, &none))[0].name.?);

    try expectLocs(&.{ "py/app.py:2:16", "src/lib.rs:5:7" }, a, try query.tagReferences(h, a, "area", 100, &none));

    const g = try grepFor(h, a, "self.r", &none);
    query.fillText(h, a, g, &none);
    try expectLocs(&.{"src/geo.rs:4:40"}, a, g);
    try t.expect(std.mem.indexOf(u8, g[0].text, "3.14") != null);
    const re = try query.grep(h, a, .{ .pattern = "area\\(\\w*\\)", .regex = true, .limit = 10 }, &none);
    try expectLocs(&.{ "py/app.py:2:16", "py/pkg/shapes.py:2:9", "src/lib.rs:5:7" }, a, re);
    // Ignored files stay out.
    try t.expectEqual(0, (try grepFor(h, a, "fn area_of()", &none)).len);

    const deps = try query.deps(h, a, "src/lib.rs", .imports, &none);
    try t.expectEqual(2, deps.len);
    for (deps) |d| {
        try t.expectEqual(1, d.to.len);
        try t.expectEqualStrings("src/geo.rs", d.to[0]);
    }
    const importers = try query.deps(h, a, "py/pkg/shapes.py", .importers, &none);
    try t.expectEqual(1, importers.len);
    try t.expectEqualStrings("py/app.py", importers[0].from);
    const lua = try query.deps(h, a, "lua/main.lua", .imports, &none);
    try t.expectEqualStrings("lua/pb/util.lua", lua[0].to[0]);

    const status = h.status(a);
    // Hidden files stay out; empty files count.
    try t.expectEqual(7, status.files);
    try t.expect(status.db_bytes > 0);
}

test "relative imports of other languages resolve" {
    var ws = try Ws.init();
    defer ws.deinit();
    _ = ws.write("web/app.js", "import x from \"./util.js\";\n");
    _ = ws.write("web/util.js", "export const x = 1;\n");
    _ = ws.write("styles/main.css", "@import \"./theme.css\";\n");
    _ = ws.write("styles/theme.css", "body {}\n");
    _ = ws.write("src/main.zig", "const util = @import(\"zutil.zig\");\n");
    _ = ws.write("src/zutil.zig", "pub fn f() void {}\n");
    _ = ws.write("other/zutil.zig", "pub fn g() void {}\n");
    _ = ws.write("web/main.ts", "import { C } from \"./components\";\n");
    _ = ws.write("web/components/index.ts", "export const C = 1;\n");
    const idx = try ws.open();
    defer idx.close();
    const h = idx.handle();
    const a = ws.arena;

    const js = try query.deps(h, a, "web/app.js", .imports, &none);
    try t.expectEqual(1, js.len);
    try t.expectEqualStrings("web/util.js", js[0].to[0]);
    const js_back = try query.deps(h, a, "web/util.js", .importers, &none);
    try t.expectEqual(1, js_back.len);
    try t.expectEqualStrings("web/app.js", js_back[0].from);

    const css = try query.deps(h, a, "styles/main.css", .imports, &none);
    try t.expectEqual(1, css.len);
    try t.expectEqualStrings("styles/theme.css", css[0].to[0]);

    const zig = try query.deps(h, a, "src/main.zig", .imports, &none);
    try t.expectEqual(1, zig.len);
    try t.expectEqual(1, zig[0].to.len);
    try t.expectEqualStrings("src/zutil.zig", zig[0].to[0]);

    const dir = try query.deps(h, a, "web/main.ts", .imports, &none);
    try t.expectEqual(1, dir.len);
    try t.expectEqual(1, dir[0].to.len);
    try t.expectEqualStrings("web/components/index.ts", dir[0].to[0]);
    const dir_back = try query.deps(h, a, "web/components/index.ts", .importers, &none);
    try t.expectEqual(1, dir_back.len);
    try t.expectEqualStrings("web/main.ts", dir_back[0].from);
}

test "a Scala import of several selectors resolves to each of them, both ways" {
    var ws = try Ws.init();
    defer ws.deinit();
    _ = ws.write("src/app/Main.scala", "import a.b.{C, D => E}\nimport a.b._\n");
    _ = ws.write("src/a/b/C.scala", "package a.b\nclass C\n");
    _ = ws.write("src/a/b/D.scala", "package a.b\nclass D\n");
    const idx = try ws.open();
    defer idx.close();
    const h = idx.handle();
    const a = ws.arena;

    const deps = try query.deps(h, a, "src/app/Main.scala", .imports, &none);
    var to: std.ArrayList([]const u8) = .empty;
    for (deps) |d| if (d.line == 0) for (d.to) |p| try to.append(a, p);
    try t.expectEqual(2, to.items.len);
    try t.expectEqualStrings("src/a/b/C.scala", to.items[0]);
    try t.expectEqualStrings("src/a/b/D.scala", to.items[1]);

    for ([_][]const u8{ "src/a/b/C.scala", "src/a/b/D.scala" }) |rel| {
        const back = try query.deps(h, a, rel, .importers, &none);
        try t.expectEqual(1, back.len);
        try t.expectEqualStrings("src/app/Main.scala", back[0].from);
        try t.expectEqual(0, back[0].line);
    }
}

test "relative imports of dotfiles resolve both ways" {
    var ws = try Ws.init();
    defer ws.deinit();
    // Hidden files are indexed only when an ignore file lets them in.
    _ = ws.write(".ignore", "!.env.sh\n!.hidden\n");
    _ = ws.write("scripts/run.sh", "source \"./.env.sh\"\n");
    _ = ws.write("scripts/.env.sh", "X=1\n");
    _ = ws.write("a/b.css", "@import \"x/.hidden\";\n");
    _ = ws.write("a/x/.hidden", "body {}\n");
    const idx = try ws.open();
    defer idx.close();
    const h = idx.handle();
    const a = ws.arena;

    const sh = try query.deps(h, a, "scripts/run.sh", .imports, &none);
    try t.expectEqual(1, sh.len);
    try t.expectEqual(1, sh[0].to.len);
    try t.expectEqualStrings("scripts/.env.sh", sh[0].to[0]);
    const sh_back = try query.deps(h, a, "scripts/.env.sh", .importers, &none);
    try t.expectEqual(1, sh_back.len);
    try t.expectEqualStrings("scripts/run.sh", sh_back[0].from);

    const css = try query.deps(h, a, "a/b.css", .imports, &none);
    try t.expectEqual(1, css.len);
    try t.expectEqual(1, css[0].to.len);
    try t.expectEqualStrings("a/x/.hidden", css[0].to[0]);
    const css_back = try query.deps(h, a, "a/x/.hidden", .importers, &none);
    try t.expectEqual(1, css_back.len);
    try t.expectEqualStrings("a/b.css", css_back[0].from);
}

test "changes on disk apply incrementally" {
    var ws = try Ws.init();
    defer ws.deinit();
    sample(&ws);
    const idx = try ws.open();
    defer idx.close();
    const h = idx.handle();
    const a = ws.arena;
    const before = h.generation();

    const p = ws.write("src/geo.rs", "pub struct Circle { r: f64 }\npub fn perimeter() {}\n");
    const gone = ws.path("py/app.py");
    try Io.Dir.cwd().deleteFile(t.io, gone);
    const new = ws.write("src/extra/mod.rs", "pub fn perimeter_twice() {}\n");
    h.notifyPaths(&.{ p, gone, std.fs.path.dirname(new).? });
    h.sync();

    try t.expect(h.generation() > before);
    try expectLocs(&.{"src/geo.rs:2:8"}, a, try query.definitions(h, a, "perimeter", &.{}, &none));
    try t.expect(noneIn(try query.definitions(h, a, "area", &.{.method}, &none), "src/geo.rs"));
    try expectLocs(&.{"src/extra/mod.rs:1:8"}, a, try query.definitions(h, a, "perimeter_twice", &.{}, &none));
    try t.expect(noneIn(try query.tagReferences(h, a, "area", 10, &none), "py/app.py"));
    try t.expectEqual(0, (try grepFor(h, a, "Square().area", &none)).len);
    try expectLocs(&.{"src/extra/mod.rs:1:8"}, a, try grepFor(h, a, "perimeter_twice", &none));

    // A .gitignore change rescans: newly ignored files leave the index.
    h.notifyPaths(&.{ws.write(".gitignore", "target/\nlua/\n")});
    h.sync();
    try t.expect(noneIn(try query.definitions(h, a, "area_of", &.{}, &none), "lua/"));

    // Rewritten at the same size: the content hash, not the size, says it changed.
    h.notifyPaths(&.{ws.write("src/geo.rs", "pub struct Circle { r: f64 }\npub fn perimetre() {}\n")});
    h.sync();
    try expectLocs(&.{"src/geo.rs:2:8"}, a, try query.definitions(h, a, "perimetre", &.{}, &none));
    try t.expectEqual(0, (try query.definitions(h, a, "perimeter", &.{}, &none)).len);

    // An event for an ignored file indexes nothing.
    h.notifyPaths(&.{ws.write("target/new.rs", "fn ignored_new() {}\n")});
    h.sync();
    try t.expectEqual(0, (try query.definitions(h, a, "ignored_new", &.{}, &none)).len);

    // A directory removed with its files.
    const extra = std.fs.path.dirname(new).?;
    try Io.Dir.cwd().deleteTree(t.io, extra);
    h.notifyPaths(&.{extra});
    h.sync();
    try t.expectEqual(0, (try query.definitions(h, a, "perimeter_twice", &.{}, &none)).len);
    try t.expectEqual(0, (try grepFor(h, a, "perimeter_twice", &none)).len);

    // A file removed, then written again as it was.
    const lib = ws.path("src/lib.rs");
    const text = try Io.Dir.cwd().readFileAlloc(t.io, lib, a, .unlimited);
    try Io.Dir.cwd().deleteFile(t.io, lib);
    h.notifyPaths(&.{lib});
    h.sync();
    try t.expectEqual(0, (try query.definitions(h, a, "area_of", &.{}, &none)).len);
    h.notifyPaths(&.{ws.write("src/lib.rs", text)});
    h.sync();
    try expectLocs(&.{"src/lib.rs:4:8"}, a, try query.definitions(h, a, "area_of", &.{}, &none));
}

test "a restart with other limits reindexes the files whose tier changed" {
    var ws = try Ws.init();
    defer ws.deinit();
    const a = ws.arena;
    _ = ws.write("big.rs", try std.fmt.allocPrint(a, "fn huge() {{}}\n// {s}\n", .{repeat(a, 'x', 200)}));
    var opts = ws.opts();
    opts.limits = .{ .max_full_bytes = 100, .max_trigram_bytes = 1000 };
    {
        const idx = try openWith(opts);
        defer idx.close();
        try t.expectEqual(0, (try query.definitions(idx.handle(), a, "huge", &.{}, &none)).len);
    }
    const idx = try ws.open();
    defer idx.close();
    try t.expectEqual(1, (try query.definitions(idx.handle(), a, "huge", &.{}, &none)).len);
}

test "imports resolve to other files than the importer" {
    var ws = try Ws.init();
    defer ws.deinit();
    sample(&ws);
    const a = ws.arena;
    // Named after the module it imports: it is not its own dependency.
    _ = ws.write("py/logging.py", "import logging\n");
    // A relative import of another `shapes`.
    _ = ws.write("lib/shapes.py", "x = 1\n");
    _ = ws.write("lib/main.py", "from .shapes import x\nimport shapes\n");
    // Found by the `shapes` key, resolved elsewhere.
    _ = ws.write("lib/shapes/inner.py", "y = 2\n");
    _ = ws.write("lib/user.py", "import shapes.inner\n");
    const idx = try ws.open();
    defer idx.close();
    const h = idx.handle();
    const own = try query.deps(h, a, "py/logging.py", .imports, &none);
    try t.expectEqual(1, own.len);
    try t.expectEqual(0, own[0].to.len);
    var from: std.ArrayList([]const u8) = .empty;
    for (try query.deps(h, a, "py/pkg/shapes.py", .importers, &none)) |d| try from.append(a, d.from);
    // `import shapes` matches both files named `shapes`; the relative import only its own.
    try t.expectEqual(2, from.items.len);
    try t.expectEqualStrings("lib/main.py", from.items[0]);
    try t.expectEqualStrings("py/app.py", from.items[1]);
    for (try query.deps(h, a, "lib/shapes.py", .importers, &none)) |d| try t.expectEqualStrings("lib/main.py", d.from);
    const inner = try query.deps(h, a, "lib/shapes/inner.py", .importers, &none);
    try t.expectEqual(1, inner.len);
    try t.expectEqualStrings("lib/user.py", inner[0].from);
}

fn noTrigramDiff(lines: []const []const u8) bool {
    for (lines) |l| if (std.mem.startsWith(u8, l, "trigram files differ")) return false;
    return true;
}

test "a restart reuses the index and reindexes only what changed" {
    var ws = try Ws.init();
    defer ws.deinit();
    sample(&ws);
    const a = ws.arena;
    const gen1 = blk: {
        const idx = try ws.open();
        defer idx.close();
        break :blk idx.handle().generation();
    };
    // Nothing changed: the startup pass commits nothing.
    {
        const idx = try ws.open();
        defer idx.close();
        try t.expectEqual(gen1, idx.handle().generation());
    }
    // Changed while the editor was closed.
    _ = ws.write("src/lib.rs", "pub fn renamed() {}\n");
    const idx = try ws.open();
    defer idx.close();
    const h = idx.handle();
    try t.expect(h.generation() > gen1);
    try expectLocs(&.{"src/lib.rs:1:8"}, a, try query.definitions(h, a, "renamed", &.{}, &none));
    try expectLocs(&.{"lua/pb/util.lua:2:12"}, a, try query.definitions(h, a, "area_of", &.{}, &none));
    try t.expect(noTrigramDiff(try query.dump(h, a)));
}

test "queries answer from the previous run before the scan finishes" {
    var ws = try Ws.init();
    defer ws.deinit();
    sample(&ws);
    const a = ws.arena;
    (try ws.open()).close();
    // A read-only handle (as `pb query` uses without a server) sees the stored index.
    const ro = try index.ReadOnly.open(t.allocator, t.io, ws.root, ws.cache, ws.registry);
    defer ro.close();
    const h = ro.handle();
    try t.expectEqual(1, (try query.definitions(h, a, "Circle", &.{}, &none)).len);
    try t.expectEqual(4, (try query.symbols(h, a, "are", .prefix, &.{}, 10, &none)).len);
    try t.expectEqualStrings("Circle", (try query.symbols(h, a, "crcl", .fuzzy, &.{}, 10, &none))[0].name.?);
    try expectLocs(
        &.{ "py/app.py:1:24", "py/app.py:2:7", "py/pkg/shapes.py:1:7" },
        a,
        try query.grep(h, a, .{ .pattern = "SQUARE", .case_insensitive = true, .limit = 5 }, &none),
    );
}

test "a read-only open without an index fails" {
    var ws = try Ws.init();
    defer ws.deinit();
    try t.expectError(error.NoIndex, index.ReadOnly.open(t.allocator, t.io, ws.root, ws.cache, ws.registry));
}

test "unsaved buffers overlay the disk" {
    var ws = try Ws.init();
    defer ws.deinit();
    sample(&ws);
    const idx = try ws.open();
    defer idx.close();
    const h = idx.handle();
    const a = ws.arena;
    var overlay: Overlay = .empty;
    defer overlay.deinit(t.allocator);
    const file = query.OverlayFile.create(t.allocator, "pub struct Circle;\npub fn unsaved_fn() { area_of(); }\n");
    defer file.release();
    try overlay.put(t.allocator, "src/geo.rs", file);

    try expectLocs(&.{"src/geo.rs:2:8"}, a, try query.definitions(h, a, "unsaved_fn", &.{}, &overlay));
    try t.expect(noneIn(try query.definitions(h, a, "area", &.{.method}, &overlay), "src/geo.rs"));
    try expectLocs(&.{"src/geo.rs:1:12"}, a, try query.definitions(h, a, "Circle", &.{}, &overlay));
    try t.expectEqual(0, (try query.definitions(h, a, "Circle", &.{.function}, &overlay)).len);
    const refs = locs(a, try query.tagReferences(h, a, "area_of", 10, &overlay));
    const found = for (refs) |r| {
        if (std.mem.eql(u8, r, "src/geo.rs:2:23")) break true;
    } else false;
    try t.expect(found);
    const g = try query.grep(h, a, .{ .pattern = "unsaved_fn", .limit = 5 }, &overlay);
    query.fillText(h, a, g, &overlay);
    try t.expectEqualStrings("pub fn unsaved_fn() { area_of(); }", g[0].text);
    try t.expectEqual(0, (try query.grep(h, a, .{ .pattern = "3.14", .limit = 5 }, &overlay)).len);
}

fn site(h: index.Handle, a: Allocator, rel: []const u8, line: u32, col: u32, end_col: u32) store.Site {
    return .{ .path = rel, .span = .{ .line = line, .col = col, .end_line = line, .end_col = end_col }, .hash = query.hashOf(h, a, rel, &none).? };
}

test "edges go stale when either end changes" {
    var ws = try Ws.init();
    defer ws.deinit();
    sample(&ws);
    const idx = try ws.open();
    defer idx.close();
    const h = idx.handle();
    const a = ws.arena;
    const def = site(h, a, "src/geo.rs", 3, 11, 15);
    const edge: store.Edge = .{ .kind = .reference, .name = "area", .def = def, .site = site(h, a, "src/lib.rs", 4, 6, 10) };
    h.recordEdges(&.{edge}, &.{.{ .kind = .reference, .site = def }});
    h.sync();
    const refs = try query.edgesFromDef(h, a, "src/geo.rs", 3, 11, .reference, &none);
    try expectLocs(&.{"src/lib.rs:5:7"}, a, refs);
    try t.expectEqual(query.Source.edge, refs[0].source);
    try t.expect(!refs[0].stale);

    var ov: Overlay = .empty;
    defer ov.deinit(t.allocator);
    const changed = query.OverlayFile.create(t.allocator, "changed");
    defer changed.release();
    try ov.put(t.allocator, "src/lib.rs", changed);
    try t.expect((try query.edgesFromDef(h, a, "src/geo.rs", 3, 11, .reference, &ov))[0].stale);

    h.notifyPaths(&.{ws.write("src/geo.rs", "pub struct Circle;\n")});
    h.sync();
    try t.expect((try query.edgesFromDef(h, a, "src/geo.rs", 3, 11, .reference, &none))[0].stale);
    // And from the use's side.
    const back = try query.edgesFromSite(h, a, "src/lib.rs", 4, 6, .reference, &none);
    try expectLocs(&.{"src/geo.rs:4:12"}, a, back);
    try t.expect(back[0].stale);
}

test "size tiers and permissions" {
    var ws = try Ws.init();
    defer ws.deinit();
    const a = ws.arena;
    _ = ws.write("small.rs", "fn tiny() {}\n");
    _ = ws.write("big.rs", try std.fmt.allocPrint(a, "fn huge() {{}}\n// {s}\n", .{repeat(a, 'x', 200)}));
    _ = ws.write("bigger.rs", try std.fmt.allocPrint(a, "fn skipped() {{}}\n// {s}\n", .{repeat(a, 'y', 2000)}));
    var opts = ws.opts();
    opts.limits = .{ .max_full_bytes = 100, .max_trigram_bytes = 1000 };
    const idx = try openWith(opts);
    defer idx.close();
    const h = idx.handle();
    try t.expectEqual(1, (try query.definitions(h, a, "tiny", &.{}, &none)).len);
    try t.expectEqual(0, (try query.definitions(h, a, "huge", &.{}, &none)).len);
    try t.expectEqual(1, (try grepFor(h, a, "fn huge", &none)).len);
    try t.expectEqual(0, (try grepFor(h, a, "fn skipped", &none)).len);

    const mode = struct {
        fn of(p: []const u8) !u32 {
            const st = try Io.Dir.cwd().statFile(t.io, p, .{});
            return @as(u32, @intCast(st.permissions.toMode())) & 0o777;
        }
    }.of;
    try t.expectEqual(0o700, try mode(ws.cache));
    try t.expectEqual(0o700, try mode(try std.fs.path.join(a, &.{ ws.cache, "trigram" })));
    var cache = try Io.Dir.cwd().openDir(t.io, ws.cache, .{ .iterate = true });
    defer cache.close(t.io);
    var it = cache.iterate();
    while (try it.next(t.io)) |e| {
        if (e.kind != .file) continue;
        const p = try std.fs.path.join(a, &.{ ws.cache, e.name });
        if (try mode(p) & 0o077 != 0) {
            std.debug.print("{s} is readable by others\n", .{p});
            return error.TestUnexpectedResult;
        }
    }
    // Nothing was written inside the workspace.
    var root = try Io.Dir.cwd().openDir(t.io, ws.root, .{ .iterate = true });
    defer root.close(t.io);
    var names: std.ArrayList([]const u8) = .empty;
    var rit = root.iterate();
    while (try rit.next(t.io)) |e| try names.append(a, try a.dupe(u8, e.name));
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lessThan);
    try t.expectEqual(3, names.items.len);
    for (names.items, [_][]const u8{ "big.rs", "bigger.rs", "small.rs" }) |got, want| try t.expectEqualStrings(want, got);
}

fn repeat(a: Allocator, c: u8, n: usize) []const u8 {
    const out = a.alloc(u8, n) catch unreachable;
    @memset(out, c);
    return out;
}

test "a second open of the same index is refused" {
    var ws = try Ws.init();
    defer ws.deinit();
    sample(&ws);
    const first = try ws.open();
    defer first.close();
    try t.expectError(error.InUse, index.Index.open(t.allocator, t.io, ws.opts()));
}

test "a schema mismatch or damage rebuilds" {
    var ws = try Ws.init();
    defer ws.deinit();
    sample(&ws);
    const a = ws.arena;
    (try ws.open()).close();
    const db = try std.fs.path.join(a, &.{ ws.cache, "index.db" });
    {
        const conn = try sqlite.Conn.open(db, sqlite.OPEN_READWRITE);
        defer conn.close();
        try conn.exec("UPDATE meta SET value = 999 WHERE key='schema_version'");
    }
    {
        const idx = try ws.open();
        defer idx.close();
        try t.expectEqual(1, (try query.definitions(idx.handle(), a, "Circle", &.{}, &none)).len);
    }
    // Damage a trigram segment.
    {
        const seg_dir = try std.fs.path.join(a, &.{ ws.cache, "trigram" });
        var dir = try Io.Dir.cwd().openDir(t.io, seg_dir, .{ .iterate = true });
        defer dir.close(t.io);
        var it = dir.iterate();
        var damaged: usize = 0;
        while (try it.next(t.io)) |e| {
            if (!std.mem.startsWith(u8, e.name, "seg-")) continue;
            const bytes = try dir.readFileAlloc(t.io, e.name, a, .unlimited);
            bytes[0] ^= 0xFF;
            try dir.writeFile(t.io, .{ .sub_path = e.name, .data = bytes });
            damaged += 1;
        }
        try t.expect(damaged > 0);
    }
    {
        const idx = try ws.open();
        defer idx.close();
        try t.expectEqual(1, (try grepFor(idx.handle(), a, "self.r", &none)).len);
        // Loading checks a segment's footer only: the damage is found by the full check, and
        // the store rebuilt.
        try idx.shared.text.verify();
    }
    // Damage pages in the middle of the database: only the full check, which runs after the
    // index has opened, finds them.
    {
        // Move everything from the write-ahead log into the file first.
        const conn = try sqlite.Conn.open(db, sqlite.OPEN_READWRITE);
        defer conn.close();
        try conn.exec("PRAGMA wal_checkpoint(TRUNCATE)");
    }
    const bytes = try Io.Dir.cwd().readFileAlloc(t.io, db, a, .unlimited);
    const page = 4096;
    const pages = bytes.len / page;
    try t.expect(pages > 4);
    // Page 1 is the schema and page 2 the `meta` table the open reads; the rest is data.
    for (2..pages) |p| @memset(bytes[p * page ..][0..8], 0xFF);
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = db, .data = bytes });
    const idx = try ws.open();
    defer idx.close();
    const h = idx.handle();
    try t.expectEqual(1, (try query.definitions(h, a, "Circle", &.{}, &none)).len);
    try t.expectEqual(1, (try grepFor(h, a, "self.r", &none)).len);
}

test "limited results are the first by path whatever the file ids" {
    var ws = try Ws.init();
    defer ws.deinit();
    const a = ws.arena;
    // `b.rs` is indexed first, so it has the lower file id.
    _ = ws.write("b.rs", "fn shared_name() {}\nfn caller() { shared_name(); }\n");
    const idx = try ws.open();
    defer idx.close();
    const h = idx.handle();
    h.notifyPaths(&.{ws.write("a.rs", "fn other() { shared_name(); }\n")});
    h.sync();
    try expectLocs(&.{"a.rs:1:14"}, a, try query.grep(h, a, .{ .pattern = "shared_name()", .limit = 1 }, &none));
    try expectLocs(&.{"a.rs:1:14"}, a, try query.tagReferences(h, a, "shared_name", 1, &none));
}

test "grep text cut inside a character drops its remains" {
    var ws = try Ws.init();
    defer ws.deinit();
    const a = ws.arena;
    const xs = repeat(a, 'x', 505);
    _ = ws.write("cut.txt", try std.fmt.allocPrint(a, "needle{s}é tail\n", .{xs}));
    const idx = try ws.open();
    defer idx.close();
    const hits = try grepFor(idx.handle(), a, "needle", &none);
    try t.expectEqual(1, hits.len);
    try t.expectEqualStrings(try std.fmt.allocPrint(a, "needle{s}", .{xs}), hits[0].text);
}

test "sync waits for work queued behind file events" {
    var ws = try Ws.init();
    defer ws.deinit();
    const a = ws.arena;
    for (0..300) |i| _ = ws.write(try std.fmt.allocPrint(a, "src/f{d}.rs", .{i}), try std.fmt.allocPrint(a, "pub fn f{d}() {{}}\n", .{i}));
    const idx = try ws.open();
    defer idx.close();
    const h = idx.handle();
    const def = site(h, a, "src/f0.rs", 0, 7, 9);
    const edge: store.Edge = .{ .kind = .reference, .name = "f0", .def = def, .site = site(h, a, "src/f1.rs", 0, 7, 9) };
    // The rescan keeps the writer busy while the rest queues up behind it: a file event, then
    // edges, then the barrier.
    h.rescan();
    h.notifyPaths(&.{ws.path("src/f2.rs")});
    h.recordEdges(&.{edge}, &.{.{ .kind = .reference, .site = def }});
    h.sync();
    try expectLocs(&.{"src/f1.rs:1:8"}, a, try query.edgesFromDef(h, a, "src/f0.rs", 0, 7, .reference, &none));
}

test "a rebuild starts over from the files" {
    var ws = try Ws.init();
    defer ws.deinit();
    sample(&ws);
    const a = ws.arena;
    const idx = try ws.open();
    defer idx.close();
    const h = idx.handle();
    const before = try query.dump(h, a);
    h.rebuild();
    h.sync();
    const after = try query.dump(h, a);
    try t.expectEqual(before.len, after.len);
    for (before, after) |x, y| try t.expectEqualStrings(x, y);
    try t.expect(noTrigramDiff(after));
    try t.expectEqual(.idle, h.status(a).state);
}
