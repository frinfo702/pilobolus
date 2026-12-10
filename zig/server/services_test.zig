//! Services over a real index of a small workspace: every query kind, unsaved documents,
//! the index's states, and the errors a query can meet.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const protocol = @import("../protocol/root.zig");
const text_mod = @import("../text/root.zig");
const Rope = @import("../rope/rope.zig").Rope;
const index_mod = @import("../index/index.zig");
const lang = @import("../index/lang.zig");
const paths = @import("../index/paths.zig");
const services = @import("services.zig");

const t = std.testing;
const gpa = t.allocator;
const Q = protocol.query;
const Services = services.Services;
const QueryContext = services.QueryContext;

const Ws = struct {
    tmp: t.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    root: []const u8,
    cache: []const u8,
    registry: lang.LanguageRegistry,

    /// A workspace of Rust, Lua and Python files, not yet indexed.
    fn create() !*Ws {
        const ws = try gpa.create(Ws);
        ws.* = .{ .tmp = t.tmpDir(.{}), .arena_state = .init(gpa), .root = undefined, .cache = undefined, .registry = .builtin(gpa) };
        const a = ws.arena_state.allocator();
        const base = try ws.tmp.dir.realPathFileAlloc(t.io, ".", a);
        ws.root = try std.fs.path.join(a, &.{ base, "ws" });
        ws.cache = try std.fs.path.join(a, &.{ base, "cache" });
        ws.write(".git/HEAD", "");
        ws.write("src/lib.rs", "mod geo;\nuse crate::geo::Circle;\n\npub fn area_of(c: &Circle) -> f64 {\n    c.area()\n}\n\nfn unit() -> f64 { Circle(1.0).area() }\n");
        ws.write("src/geo.rs", "pub struct Circle { r: f64 }\n\nimpl Circle {\n    pub fn area(&self) -> f64 { 3.14 * self.r * self.r }\n}\n");
        ws.write("lua/pb/util.lua", "local M = {}\nfunction M.area_of(c) return c end\nreturn M\n");
        ws.write("lua/main.lua", "local util = require('pb.util')\nprint(util.area_of(1))\n");
        return ws;
    }

    fn destroy(ws: *Ws) void {
        ws.registry.deinit();
        ws.arena_state.deinit();
        ws.tmp.cleanup();
        gpa.destroy(ws);
    }

    fn path(ws: *Ws, rel: []const u8) []const u8 {
        return std.fs.path.join(ws.arena_state.allocator(), &.{ ws.root, rel }) catch unreachable;
    }

    fn write(ws: *Ws, rel: []const u8, text: []const u8) void {
        const p = ws.path(rel);
        Io.Dir.cwd().createDirPath(t.io, std.fs.path.dirname(p).?) catch unreachable;
        Io.Dir.cwd().writeFile(t.io, .{ .sub_path = p, .data = text }) catch unreachable;
    }

    /// Indexes the workspace and waits for it.
    fn index(ws: *Ws) !*index_mod.Index {
        const dir = try paths.indexDir(ws.arena_state.allocator(), t.io, ws.cache, ws.root);
        const i = try index_mod.Index.open(gpa, t.io, .{ .root = ws.root, .dir = dir, .threads = 1, .registry = &ws.registry });
        i.handle().sync();
        return i;
    }
};

/// `path:line:col` (1-based, relative to the root) of each hit.
fn locs(a: Allocator, ws: *Ws, hits: []const Q.QueryHit) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (hits, 0..) |h, n| {
        if (n > 0) out.appendSlice(a, " ") catch unreachable;
        out.print(a, "{s}:{d}:{d}", .{ h.path[ws.root.len + 1 ..], h.line + 1, h.col + 1 }) catch unreachable;
    }
    return out.items;
}

fn hitsOf(answer: services.Answer) ![]const Q.QueryHit {
    return switch (answer) {
        .reply => |r| switch (r) {
            .hits => |h| h,
            else => error.TestUnexpectedResult,
        },
        .err => |e| {
            std.debug.print("query failed: {s}\n", .{e});
            return error.TestUnexpectedResult;
        },
    };
}

fn errOf(answer: services.Answer) ![]const u8 {
    return switch (answer) {
        .reply => error.TestUnexpectedResult,
        .err => |e| e,
    };
}

test "queries answer from the index" {
    const ws = try Ws.create();
    defer ws.destroy();
    const index = try ws.index();
    defer index.close();
    var s: Services = .init(gpa, t.io, ws.root, &ws.registry);
    defer s.deinit();
    s.setIndex(index.handle());
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const none: QueryContext = .{};

    const circle = try hitsOf(s.runQuery(a, .{ .symbol = .{ .query = "Circle", .mode = .exact, .limit = 10 } }, &none));
    try t.expectEqualStrings("src/geo.rs:1:12", locs(a, ws, circle));
    try t.expectEqualStrings("pub struct Circle { r: f64 }", circle[0].text);
    try t.expectEqualStrings("class", circle[0].symbol_kind.?);
    try t.expectEqual(Q.ResultSource.tags, circle[0].source);
    // Kinds filter, and must be known.
    try t.expectEqual(0, (try hitsOf(s.runQuery(a, .{ .symbol = .{ .query = "Circle", .mode = .exact, .kinds = &.{"function"}, .limit = 10 } }, &none))).len);
    try t.expectEqualStrings("unknown symbol kind \"thing\"", try errOf(s.runQuery(a, .{ .symbol = .{ .query = "Circle", .kinds = &.{"thing"}, .limit = 10 } }, &none)));

    const grep = try hitsOf(s.runQuery(a, .{ .grep = .{ .pattern = "area_of(", .limit = 10 } }, &none));
    try t.expectEqualStrings("lua/main.lua:2:12 lua/pb/util.lua:2:12 src/lib.rs:4:8", locs(a, ws, grep));
    try t.expectEqualStrings("print(util.area_of(1))", grep[0].text);
    try t.expectEqualStrings("invalid pattern \"a(b\": regex parse error", try errOf(s.runQuery(a, .{ .grep = .{ .pattern = "a(b", .regex = true, .limit = 10 } }, &none)));
    try t.expect(std.mem.startsWith(u8, try errOf(s.runQuery(a, .{ .grep = .{ .pattern = "\\p{Han}", .regex = true, .limit = 10 } }, &none)), "invalid pattern \"\\\\p{Han}\": not supported"));
    // Literal by default: the same text is no pattern.
    try t.expectEqual(0, (try hitsOf(s.runQuery(a, .{ .grep = .{ .pattern = "a(b", .limit = 10 } }, &none))).len);

    const deps = s.runQuery(a, .{ .deps = .{ .path = "lua/main.lua" } }, &none).reply.deps;
    try t.expectEqual(1, deps.len);
    try t.expectEqualStrings(ws.path("lua/main.lua"), deps[0].path);
    try t.expectEqualStrings("pb.util", deps[0].module);
    try t.expectEqualStrings(ws.path("lua/pb/util.lua"), deps[0].targets[0]);
    const importers = s.runQuery(a, .{ .deps = .{ .path = ws.path("lua/pb/util.lua"), .direction = .importers } }, &none).reply.deps;
    try t.expectEqualStrings(ws.path("lua/main.lua"), importers[0].path);
    try t.expectEqualStrings("/elsewhere is outside the workspace", try errOf(s.runQuery(a, .{ .deps = .{ .path = "/elsewhere" } }, &none)));

    const outline = try hitsOf(s.runQuery(a, .{ .document_symbols = .{ .path = "src/geo.rs" } }, &none));
    // Definitions only: `impl Circle` is a reference.
    try t.expectEqualStrings("src/geo.rs:1:12 src/geo.rs:4:12", locs(a, ws, outline));

    // By name, and at a position (a call of `area_of` in main.lua).
    const by_name = try hitsOf(s.runQuery(a, .{ .definition = .{ .target = .{ .name = "area_of" } } }, &none));
    try t.expectEqualStrings("lua/pb/util.lua:2:12 src/lib.rs:4:8", locs(a, ws, by_name));
    const at = try hitsOf(s.runQuery(a, .{ .definition = .{ .target = .{ .position = .{ .path = "lua/main.lua", .line = 1, .col = 13 } } } }, &none));
    try t.expectEqualStrings(locs(a, ws, by_name), locs(a, ws, at));
    // Between words, nothing.
    try t.expectEqual(0, (try hitsOf(s.runQuery(a, .{ .definition = .{ .target = .{ .position = .{ .path = "lua/main.lua", .line = 1, .col = 5 } } } }, &none))).len);
    const refs = try hitsOf(s.runQuery(a, .{ .references = .{ .target = .{ .name = "area_of" }, .limit = 10 } }, &none));
    try t.expectEqualStrings("lua/main.lua:2:12", locs(a, ws, refs));
    try t.expectEqualStrings("call", refs[0].symbol_kind.?);
    const refs_at = try hitsOf(s.runQuery(a, .{ .references = .{ .target = .{ .position = .{ .path = "lua/pb/util.lua", .line = 1, .col = 12 } }, .limit = 10 } }, &none));
    try t.expectEqualStrings(locs(a, ws, refs), locs(a, ws, refs_at));
    // A limit of 0 is taken as 1, as Rust does.
    try t.expectEqual(1, (try hitsOf(s.runQuery(a, .{ .references = .{ .target = .{ .name = "area_of" }, .limit = 0 } }, &none))).len);
    // Of the references to `Circle` (a call and an `impl`), the `impl`.
    try t.expectEqual(2, (try hitsOf(s.runQuery(a, .{ .references = .{ .target = .{ .name = "Circle" }, .limit = 10 } }, &none))).len);
    const impls = try hitsOf(s.runQuery(a, .{ .implementation = .{ .target = .{ .name = "Circle" } } }, &none));
    try t.expectEqualStrings("src/geo.rs:3:6", locs(a, ws, impls));
    try t.expectEqual(0, (try hitsOf(s.runQuery(a, .{ .type_definition = .{ .target = .{ .name = "Circle" } } }, &none))).len);

    const status = s.runQuery(a, .status, &none).reply.status;
    try t.expectEqualStrings(ws.root, status.root.?);
    try t.expectEqualStrings("idle", status.index.?.state);
    try t.expectEqual(4, status.index.?.files);
    try t.expectEqual(0, s.indicators(a).len);
}

test "unsaved documents stand in for their files, converted once per version" {
    const ws = try Ws.create();
    defer ws.destroy();
    const index = try ws.index();
    defer index.close();
    var s: Services = .init(gpa, t.io, ws.root, &ws.registry);
    defer s.deinit();
    s.setIndex(index.handle());
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var buf: text_mod.Buffer = .init(gpa, .local, try .init(1), "pub struct Circle { r: f64 }\n");
    defer buf.deinit(gpa);
    var op = buf.edit(gpa, &.{.{ .start = 29, .end = 29, .text = "pub fn unsaved_fn() {}\n" }});
    op.deinit(gpa);
    var rope = buf.snapshot.asRope().clone(gpa);
    defer rope.deinit(gpa);
    const doc: services.OpenDoc = .{ .id = @fromBackingInt(@intCast(1)), .path = ws.path("src/geo.rs"), .version = buf.snapshot.version, .rope = rope, .dirty = true };
    const ctx: QueryContext = .{ .docs = &.{doc} };
    const q: Q.Query = .{ .symbol = .{ .query = "unsaved_fn", .mode = .exact, .limit = 10 } };
    const hits = try hitsOf(s.runQuery(a, q, &ctx));
    try t.expectEqualStrings("src/geo.rs:2:8", locs(a, ws, hits));
    try t.expectEqualStrings("pub fn unsaved_fn() {}", hits[0].text);
    const first = s.overlay_cache.get(@fromBackingInt(@intCast(1))).?.file;
    _ = try hitsOf(s.runQuery(a, q, &ctx));
    try t.expectEqual(first, s.overlay_cache.get(@fromBackingInt(@intCast(1))).?.file);
    // Saved again (not dirty): the file on disk, and the cache forgets it.
    var saved = doc;
    saved.dirty = false;
    try t.expectEqual(0, (try hitsOf(s.runQuery(a, q, &.{ .docs = &.{saved} }))).len);
    try t.expectEqual(0, s.overlay_cache.count());
    // Texts of open documents come from their buffers, dirty or not.
    var other = Rope.fromSlice(gpa, "pub struct Circle { r: f32 }\n");
    defer other.deinit(gpa);
    saved.rope = other;
    const circle = try hitsOf(s.runQuery(a, .{ .symbol = .{ .query = "Circle", .mode = .exact, .limit = 10 } }, &.{ .docs = &.{saved} }));
    try t.expectEqualStrings("pub struct Circle { r: f32 }", circle[0].text);
}

test "a definition waits for an index that is still opening" {
    const ws = try Ws.create();
    defer ws.destroy();
    // A previous run's index.
    (try ws.index()).close();
    var s: Services = .init(gpa, t.io, ws.root, &ws.registry);
    defer s.deinit();
    s.index_enabled = true;
    const opener = try std.Thread.spawn(.{}, struct {
        fn run(sv: *Services, cache: []const u8) void {
            Io.Clock.Duration.sleep(.{ .raw = .fromMilliseconds(200), .clock = .awake }, t.io) catch {};
            sv.startIndex(.{ .threads = 1, .cache_base = cache });
        }
    }.run, .{ &s, ws.cache });
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const hits = try hitsOf(s.runQuery(a, .{ .definition = .{ .target = .{ .name = "Circle" } } }, &.{}));
    opener.join();
    try t.expectEqual(1, hits.len);
}

test "without an index, queries say why" {
    var registry: lang.LanguageRegistry = .builtin(gpa);
    defer registry.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const q: Q.Query = .{ .grep = .{ .pattern = "x", .limit = 1 } };
    {
        var s: Services = .init(gpa, t.io, "/nowhere", &registry);
        defer s.deinit();
        try t.expectEqualStrings("the index is disabled (index.enabled = false)", try errOf(s.runQuery(a, q, &.{})));
        try t.expectEqual(null, s.runQuery(a, .status, &.{}).reply.status.index);
    }
    {
        // Enabled, but its root cannot be indexed: the failure is the answer and the status.
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const base = try tmp.dir.realPathFileAlloc(t.io, ".", a);
        const cache = try std.fs.path.join(a, &.{ base, "cache" });
        // The cache is a file, so the index directory cannot be made.
        try tmp.dir.writeFile(t.io, .{ .sub_path = "cache", .data = "" });
        var s: Services = .init(gpa, t.io, base, &registry);
        defer s.deinit();
        s.index_enabled = true;
        s.startIndex(.{ .cache_base = cache });
        const why = try errOf(s.runQuery(a, q, &.{}));
        try t.expect(std.mem.startsWith(u8, why, "index unavailable: "));
        const status = s.runQuery(a, .status, &.{}).reply.status.index.?;
        try t.expectEqualStrings("failed", status.state);
        try t.expectEqualStrings(why, status.last_error.?);
        try t.expectEqual(.@"error", s.indicators(a)[0].level);
        const posted = s.runQuery(a, .{ .messages = .{ .min_level = .warning, .limit = 5 } }, &.{}).reply.messages;
        try t.expectEqualStrings(why, posted[0].text);
    }
}
