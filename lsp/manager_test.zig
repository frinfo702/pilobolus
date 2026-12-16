//! The manager against the fake server: navigation in byte points (from
//! `crates/editor_lsp/tests/lsp.rs`) and routing by language.

const std = @import("std");
const Io = std.Io;
const Value = std.json.Value;
const text_mod = @import("../text/root.zig");
const Point = @import("../rope/rope.zig").Point;
const sup = @import("supervisor.zig");
const manager = @import("manager.zig");
const fake_path = @import("build_options").fake_lsp;

const t = std.testing;
const gpa = t.allocator;

fn noDiagnostics(_: *anyopaque, _: []const u8, _: sup.FileDiagnostics) void {}
fn noMessage(_: *anyopaque, _: sup.MessageLevel, _: []const u8, _: []const u8, _: bool) void {}

/// `.rs` files are `fake`; `.py` files `python`, which no server covers.
fn languageOf(_: ?*anyopaque, path: []const u8) ?[]const u8 {
    if (std.mem.endsWith(u8, path, ".rs")) return "fake";
    if (std.mem.endsWith(u8, path, ".py")) return "python";
    return null;
}

const Fixture = struct {
    tmp: t.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    spec: [1]sup.ServerSpec,
    lsp: *manager.Manager,
    ctx: u8 = 0,

    fn create() !*Fixture {
        const fx = try gpa.create(Fixture);
        fx.* = .{ .tmp = t.tmpDir(.{}), .arena = .init(gpa), .root = undefined, .spec = undefined, .lsp = undefined };
        const a = fx.arena.allocator();
        fx.root = try fx.tmp.dir.realPathFileAlloc(t.io, ".", a);
        // Absolute: the server runs in the root.
        fx.spec = .{.{ .language = "fake", .command = try Io.Dir.cwd().realPathFileAlloc(t.io, fake_path, a) }};
        fx.lsp = .create(gpa, t.io, .{
            .root = fx.root,
            .timeout_ms = 5000,
            .max_restarts = 3,
            .servers = &fx.spec,
            .language_of = .{ .func = languageOf },
        }, .{ .ctx = &fx.ctx, .diagnostics = noDiagnostics, .message = noMessage });
        return fx;
    }

    fn destroy(fx: *Fixture) void {
        fx.lsp.destroy();
        fx.arena.deinit();
        fx.tmp.cleanup();
        gpa.destroy(fx);
    }

    fn open(fx: *Fixture, doc: sup.DocKey, rel: []const u8, language: []const u8, text: []const u8) ![]const u8 {
        const path = try std.fs.path.join(fx.arena.allocator(), &.{ fx.root, rel });
        try fx.tmp.dir.writeFile(t.io, .{ .sub_path = rel, .data = text });
        var buf: text_mod.Buffer = .init(gpa, .local, try .init(1), text);
        defer buf.deinit(gpa);
        var events = [_]sup.DocSync{.opened(gpa, doc, path, language, &buf.snapshot)};
        fx.lsp.sync(&events);
        return path;
    }
};

fn ok(comptime T: type, r: ?manager.Result(T)) !T {
    return switch (r orelse return error.NoServer) {
        .ok => |v| v,
        .err => |e| {
            std.debug.print("request failed: {s}\n", .{e});
            return error.TestUnexpectedResult;
        },
    };
}

test "navigation answers in byte points" {
    const fx = try Fixture.create();
    defer fx.destroy();
    const a = fx.arena.allocator();
    // `é` is 2 bytes and 1 UTF-16 unit, `😀` 4 bytes and 2 units.
    const pa = try fx.open(1, "a.rs", "fake", "fn éhelper() {}\nfn other() {}\n");
    const pb = try fx.open(2, "b.rs", "fake", "// é\nfn main() { /*😀*/ éhelper(); éhelper() }\n");
    // Cursor inside the second `éhelper` call of b.rs (it starts at byte 33).
    const at: Point = .init(1, 35);
    const defs = try ok([]manager.Location, fx.lsp.locations(a, "textDocument/definition", pb, at));
    try t.expectEqual(1, defs.len);
    try t.expectEqualStrings(pa, defs[0].path);
    try t.expectEqual(Point.init(0, 3), defs[0].start);
    try t.expectEqual(Point.init(0, 11), defs[0].end);
    const refs = try ok([]manager.Location, fx.lsp.locations(a, "textDocument/references", pa, .init(0, 5)));
    try t.expectEqual(2, refs.len);
    std.mem.sort(manager.Location, refs, {}, struct {
        fn lt(_: void, x: manager.Location, y: manager.Location) bool {
            return x.start.column < y.start.column;
        }
    }.lt);
    try t.expectEqual(Point.init(1, 21), refs[0].start);
    try t.expectEqual(Point.init(1, 33), refs[1].start);
    const hover = try ok([]const []const u8, fx.lsp.hover(a, pb, at));
    try t.expectEqual(3, hover.len);
    try t.expectEqualStrings("fn éhelper", hover[1]);
    const completions = try ok([]manager.CompletionItem, fx.lsp.completion(a, pb, at));
    try t.expectEqual(5, completions.len);
    try t.expectEqualStrings("seek", completions[0].label);
    try t.expectEqualStrings("seek", completions[0].insert_text);
    try t.expectEqualStrings("fn(&mut self, &D, Bias) → bool", completions[0].detail);
    try t.expect(completions[0].documentation.len > 0);
    const symbols = try ok([]manager.Symbol, fx.lsp.documentSymbols(a, pa));
    try t.expectEqual(2, symbols.len);
    try t.expectEqualStrings("éhelper", symbols[0].name);
    try t.expectEqualStrings("function", symbols[0].kind);
    try t.expectEqual(Point.init(0, 3), symbols[0].location.start);
    try t.expectEqualStrings("other", symbols[1].name);
    try t.expectEqual(Point.init(1, 3), symbols[1].location.start);
    const ws = try ok([]manager.Symbol, fx.lsp.workspaceSymbols(a, "main"));
    try t.expectEqual(1, ws.len);
    try t.expectEqualStrings(pb, ws[0].location.path);
    try t.expectEqual(Point.init(1, 3), ws[0].location.start);
    // A file no server covers.
    try t.expectEqual(null, fx.lsp.locations(a, "textDocument/definition", try std.fs.path.join(a, &.{ fx.root, "x.py" }), at));
}

test "documents and requests go to the server of their language" {
    const fx = try Fixture.create();
    defer fx.destroy();
    const a = fx.arena.allocator();
    try t.expect(fx.lsp.hasLanguage("fake"));
    try t.expect(!fx.lsp.hasLanguage("python"));
    // Nothing runs yet, and a document no server covers starts none.
    try t.expectEqual(null, fx.lsp.workspaceSymbols(a, ""));
    _ = try fx.open(1, "a.py", "python", "def a(): pass\n");
    try t.expectEqualStrings("stopped", fx.lsp.status(a)[0].state);
    try t.expectEqual(null, fx.lsp.encodingFor(try std.fs.path.join(a, &.{ fx.root, "a.py" })));
    // A change to a document never opened is dropped.
    var buf: text_mod.Buffer = .init(gpa, .local, try .init(1), "x");
    defer buf.deinit(gpa);
    var stray = [_]sup.DocSync{.changed(gpa, 9, &buf.snapshot)};
    fx.lsp.sync(&stray);
    try t.expectEqualStrings("stopped", fx.lsp.status(a)[0].state);
    const path = try fx.open(2, "b.rs", "fake", "fn b() {}\n");
    try t.expectEqual(.utf16, fx.lsp.encodingFor(path).?);
    // A raw request, its answer copied out.
    var params: std.json.ObjectMap = .empty;
    try params.put(a, "query", .{ .string = "b" });
    const raw = try ok(Value, fx.lsp.rawRequest(a, path, "workspace/symbol", .{ .object = params }));
    try t.expectEqualStrings("b", raw.array.items[0].object.get("name").?.string);
    try t.expectEqualStrings("running", fx.lsp.status(a)[0].state);
    // Closing goes to the same server: its copy is gone.
    var close = [_]sup.DocSync{.{ .close = 2 }};
    fx.lsp.sync(&close);
    const syms = try ok([]manager.Symbol, fx.lsp.workspaceSymbols(a, "b"));
    try t.expectEqual(0, syms.len);
    fx.lsp.shutdown();
    try t.expectEqualStrings("stopped", fx.lsp.status(a)[0].state);
}
