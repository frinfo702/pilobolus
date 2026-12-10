//! `pb-zig query` end to end with no server running, answering from the index a previous
//! server left. Port of `crates/pilobolus/tests/phase4_query.rs`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const index_mod = @import("../index/index.zig");
const index_paths = @import("../index/paths.zig");
const lang = @import("../index/lang.zig");
const query_cli = @import("query_cli.zig");

const t = std.testing;
const gpa = t.allocator;

const lib_rs = "mod geo;\nuse crate::geo::Circle;\n\npub fn total(c: &Circle) -> f64 {\n    c.area() + c.area()\n}\n";
const geo_rs = "pub struct Circle {\n    pub r: f64,\n}\n\nimpl Circle {\n    pub fn area(&self) -> f64 {\n        3.14 * self.r * self.r\n    }\n}\n";
const app_py = "from shapes import Square\n\ndef main():\n    return Square().area()\n";
const shapes_py = "class Square:\n    def area(self):\n        return 1\n";

const Fixture = struct {
    tmp: t.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    root: []const u8,
    cache: []const u8,
    socket: []const u8,

    /// A workspace, and the index a previous server run left of it.
    fn create(with_index: bool) !*Fixture {
        const fx = try gpa.create(Fixture);
        fx.* = .{ .tmp = t.tmpDir(.{}), .arena_state = .init(gpa), .root = undefined, .cache = undefined, .socket = undefined };
        const a = fx.arena_state.allocator();
        const base = try fx.tmp.dir.realPathFileAlloc(t.io, ".", a);
        fx.root = try std.fs.path.join(a, &.{ base, "ws" });
        fx.cache = try std.fs.path.join(a, &.{ base, "cache" });
        fx.socket = try std.fs.path.join(a, &.{ base, "pb.sock" });
        for ([_][2][]const u8{
            .{ "src/lib.rs", lib_rs },
            .{ "src/geo.rs", geo_rs },
            .{ "py/app.py", app_py },
            .{ "py/shapes.py", shapes_py },
            .{ ".git/HEAD", "" },
        }) |f| {
            const p = try std.fs.path.join(a, &.{ fx.root, f[0] });
            try Io.Dir.cwd().createDirPath(t.io, std.fs.path.dirname(p).?);
            try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = p, .data = f[1] });
        }
        if (with_index) {
            var registry: lang.LanguageRegistry = .builtin(gpa);
            defer registry.deinit();
            const dir = try index_paths.indexDir(a, t.io, fx.cache, fx.root);
            const index = try index_mod.Index.open(gpa, t.io, .{ .root = fx.root, .dir = dir, .threads = 1, .registry = &registry });
            index.handle().sync();
            index.close();
        }
        return fx;
    }

    fn destroy(fx: *Fixture) void {
        fx.arena_state.deinit();
        fx.tmp.cleanup();
        gpa.destroy(fx);
    }

    const Output = struct { code: u8, out: []const u8, err: []const u8 };

    /// `pb-zig query --socket <none> args…` run in `cwd` (relative to the root).
    fn pb(fx: *Fixture, cwd_rel: []const u8, args: []const []const u8) Output {
        const a = fx.arena_state.allocator();
        const cwd = std.fs.path.join(a, &.{ fx.root, cwd_rel }) catch unreachable;
        var all: std.ArrayList([]const u8) = .empty;
        all.appendSlice(a, &.{ "--socket", fx.socket }) catch unreachable;
        all.appendSlice(a, args) catch unreachable;
        var out: Io.Writer.Allocating = .init(a);
        var err: Io.Writer.Allocating = .init(a);
        const code = query_cli.exec(a, gpa, t.io, all.items, cwd, .{ .cache_base = fx.cache }, &out.writer, &err.writer);
        return .{ .code = code, .out = out.written(), .err = err.written() };
    }

    fn stdout(fx: *Fixture, args: []const []const u8) ![]const u8 {
        const o = fx.pb("", args);
        if (o.code != 0) {
            std.debug.print("pb-zig query {any} exited {d}: {s}\n", .{ args, o.code, o.err });
            return error.TestUnexpectedResult;
        }
        return o.out;
    }
};

/// Replaces `"generation":N` with `"generation":G` so outputs compare across runs.
fn normalize(a: Allocator, s: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = s;
    const key = "\"generation\":";
    while (std.mem.indexOf(u8, rest, key)) |i| {
        out.appendSlice(a, rest[0 .. i + key.len]) catch unreachable;
        out.append(a, 'G') catch unreachable;
        rest = std.mem.trimStart(u8, rest[i + key.len ..], "0123456789");
    }
    out.appendSlice(a, rest) catch unreachable;
    return out.items;
}

test "without a server, query reads the index and starts nothing" {
    const fx = try Fixture.create(true);
    defer fx.destroy();
    const a = fx.arena_state.allocator();

    // Text: path:line:col: text, 1-based, paths relative to the working directory.
    try t.expectEqualStrings("src/geo.rs:1:12: pub struct Circle {\n", try fx.stdout(&.{ "def", "Circle" }));
    try t.expectEqualStrings("src/geo.rs:7:16:         3.14 * self.r * self.r\n", try fx.stdout(&.{ "grep", "self.r" }));
    // JSON Lines: one object per result, fields in a fixed order.
    try t.expectEqualStrings(
        \\{"path":"py/shapes.py","line":1,"col":7,"end_line":1,"end_col":13,"text":"class Square:","name":"Square","kind":"class","source":"tags","stale":false,"generation":G}
        \\
    , normalize(a, try fx.stdout(&.{ "--json", "symbol", "Square", "--exact" })));
    try t.expectEqualStrings(
        \\{"path":"py/app.py","line":4,"col":12,"end_line":4,"end_col":19,"text":"    return Square().area()","source":"trigram","stale":false,"generation":G}
        \\
    , normalize(a, try fx.stdout(&.{ "--json", "grep", "-e", "s[q]uare\\(", "-i" })));
    try t.expectEqualStrings(
        \\{"path":"src/lib.rs","line":1,"module":"geo","targets":["src/geo.rs"],"generation":G}
        \\{"path":"src/lib.rs","line":2,"module":"crate::geo::Circle","targets":["src/geo.rs"],"generation":G}
        \\
    , normalize(a, try fx.stdout(&.{ "--json", "deps", "src/lib.rs" })));
    try t.expectEqualStrings(
        \\src/lib.rs:1:1: geo -> src/geo.rs
        \\src/lib.rs:2:1: crate::geo::Circle -> src/geo.rs
        \\
    , try fx.stdout(&.{ "deps", "src/lib.rs" }));
    // References by position: `area` in `pub fn area` on line 6 of geo.rs.
    try t.expectEqualStrings(
        "py/app.py:4:21:     return Square().area()\nsrc/lib.rs:5:7:     c.area() + c.area()\nsrc/lib.rs:5:18:     c.area() + c.area()\n",
        try fx.stdout(&.{ "refs", "src/geo.rs:6:12" }),
    );
    // Paths are relative to wherever pb runs.
    const in_src = fx.pb("src", &.{ "def", "total" });
    try t.expectEqualStrings("lib.rs:4:8: pub fn total(c: &Circle) -> f64 {\n", in_src.out);
    // Status is one JSON object.
    const status = try std.json.parseFromSliceLeaky(std.json.Value, a, try fx.stdout(&.{ "--json", "status" }), .{});
    try t.expectEqual(4, status.object.get("index").?.object.get("files").?.integer);
    try t.expectEqualStrings("idle", status.object.get("index").?.object.get("state").?.string);
    // No results: exit 1, nothing printed. Bad usage: exit 2.
    const none = fx.pb("", &.{ "def", "no_such_symbol" });
    try t.expectEqual(1, none.code);
    try t.expectEqualStrings("", none.out);
    const bad = fx.pb("", &.{"frobnicate"});
    try t.expectEqual(2, bad.code);
    try t.expectEqualStrings("pb-zig query: unknown query \"frobnicate\" (see pb-zig query --help)\n", bad.err);
    // Messages live only in a server.
    const msgs = fx.pb("", &.{"messages"});
    try t.expectEqual(2, msgs.code);
    try t.expect(std.mem.indexOf(u8, msgs.err, "no server is running") != null);
    // Help is a success.
    const help = fx.pb("", &.{"--help"});
    try t.expectEqual(0, help.code);
    try t.expect(std.mem.startsWith(u8, help.out, "pb-zig query — "));

    try t.expectError(error.FileNotFound, Io.Dir.cwd().access(t.io, fx.socket, .{}));
}

test "without a server or an index, query says so and creates nothing" {
    const fx = try Fixture.create(false);
    defer fx.destroy();
    const out = fx.pb("", &.{ "def", "Circle" });
    try t.expectEqual(2, out.code);
    try t.expect(std.mem.indexOf(u8, out.err, "has no index yet") != null);
    try t.expectError(error.FileNotFound, Io.Dir.cwd().access(t.io, fx.socket, .{}));
    try t.expectError(error.FileNotFound, Io.Dir.cwd().access(t.io, fx.cache, .{}));
}
