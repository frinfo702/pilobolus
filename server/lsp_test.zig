//! What the server tells the language servers, against the fake server: opens, changes,
//! saves and closes, the status report, and raw requests.

const std = @import("std");
const t = std.testing;
const Io = std.Io;
const gpa = t.allocator;
const protocol = @import("../protocol/root.zig");
const input = protocol.input;
const sup = @import("../lsp/supervisor.zig");
const lsp_manager = @import("../lsp/manager.zig");
const server_ = @import("server.zig");
const Server = server_.Server;
const services = @import("services.zig");
const lang = @import("../index/lang.zig");
const fake_path = @import("build_options").fake_lsp;

fn languageOf(_: ?*anyopaque, path: []const u8) ?[]const u8 {
    if (std.mem.endsWith(u8, path, ".rs")) return "rust";
    return null;
}

/// The server's side of the language-server events.
const Events = struct {
    messages: usize = 0,

    fn events(e: *Events) sup.Events {
        return .{ .ctx = e, .diagnostics = diagnostics, .message = message };
    }

    fn diagnostics(_: *anyopaque, _: []const u8, _: sup.FileDiagnostics) void {}

    fn message(ctx: *anyopaque, _: sup.MessageLevel, _: []const u8, _: []const u8, _: bool) void {
        const e: *Events = @ptrCast(@alignCast(ctx));
        e.messages += 1;
    }
};

const Fixture = struct {
    tmp: t.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    registry: lang.LanguageRegistry,
    events: Events = .{},
    spec: [1]sup.ServerSpec,
    manager: *lsp_manager.Manager,
    services: services.Services,
    server: Server,

    fn create() !*Fixture {
        const fx = try gpa.create(Fixture);
        fx.* = .{
            .tmp = t.tmpDir(.{}),
            .arena = .init(gpa),
            .root = undefined,
            .registry = .builtin(gpa),
            .spec = undefined,
            .manager = undefined,
            .services = undefined,
            .server = undefined,
        };
        errdefer {
            fx.registry.deinit();
            fx.arena.deinit();
            fx.tmp.cleanup();
            gpa.destroy(fx);
        }
        const a = fx.arena.allocator();
        fx.root = try fx.tmp.dir.realPathFileAlloc(t.io, ".", a);
        try fx.tmp.dir.writeFile(t.io, .{ .sub_path = "a.rs", .data = "pub fn one() {}\n" });
        // Absolute: the fake server runs in the root.
        fx.spec = .{.{ .language = "rust", .command = try Io.Dir.cwd().realPathFileAlloc(t.io, fake_path, a) }};
        fx.manager = .create(gpa, t.io, .{
            .root = fx.root,
            .timeout_ms = 5000,
            .max_restarts = 3,
            .servers = &fx.spec,
            .language_of = .{ .func = languageOf },
        }, fx.events.events());
        fx.services = .init(gpa, t.io, fx.root, &fx.registry);
        fx.services.setLsp(fx.manager);
        fx.server = .init(gpa, t.io);
        fx.server.setWorkspaceRoot(fx.root);
        fx.server.setLspTracking(true);
        return fx;
    }

    fn destroy(fx: *Fixture) void {
        // `deinit` stops and frees the manager through `shutdown`.
        fx.services.deinit();
        fx.server.deinit();
        fx.registry.deinit();
        fx.arena.deinit();
        fx.tmp.cleanup();
        gpa.destroy(fx);
    }

    fn path(fx: *Fixture, rel: []const u8) []const u8 {
        return std.fs.path.join(fx.arena.allocator(), &.{ fx.root, rel }) catch unreachable;
    }
};

fn freeSyncs(syncs: []sup.DocSync) void {
    for (syncs) |*ev| ev.deinit(gpa);
    gpa.free(syncs);
}

fn sendKeys(fx: *Fixture, view_id: protocol.view.ViewId, keys: []const u8) !void {
    const events = try input.parseKeyNotation(gpa, keys);
    defer gpa.free(events);
    for (events, 1..) |ev, seq| {
        var o = fx.server.handle(.{ .input = .{ .view_id = view_id, .seq = seq, .event = .{ .key = ev } } });
        o.deinit();
    }
}

test "opens, changes, saves and closes reach the language servers" {
    const fx = try Fixture.create();
    defer fx.destroy();
    const path = fx.path("a.rs");
    var o = fx.server.handle(.{ .attach_view = .{ .document = path, .size = .{ .width = 30, .height = 8 } } });
    const v = o.attached_view.?;
    o.deinit();
    const doc_id = fx.server.viewDocument(v).?;

    // The first look at the document opens it in its language.
    {
        const syncs = fx.server.takeLspSync();
        try t.expectEqual(@as(usize, 1), syncs.len);
        const open = syncs[0].open;
        try t.expectEqual(@as(u64, @backingInt(doc_id)), open.doc);
        try t.expectEqualStrings(path, open.path);
        try t.expectEqualStrings("rust", open.language);
        // The manager takes the events over; the slice itself is the server's.
        fx.manager.sync(syncs);
        gpa.free(syncs);
    }
    // Nothing else to say.
    {
        const syncs = fx.server.takeLspSync();
        defer freeSyncs(syncs);
        try t.expectEqual(@as(usize, 0), syncs.len);
    }

    // An edit is a change.
    try sendKeys(fx, v, "ix<esc>");
    {
        const syncs = fx.server.takeLspSync();
        try t.expectEqual(@as(usize, 1), syncs.len);
        try t.expectEqual(@as(u64, @backingInt(doc_id)), syncs[0].change.doc);
        fx.manager.sync(syncs);
        gpa.free(syncs);
    }

    // A save is a save.
    try sendKeys(fx, v, ":w<ret>");
    {
        const syncs = fx.server.takeLspSync();
        try t.expectEqual(@as(usize, 1), syncs.len);
        try t.expectEqual(@as(u64, @backingInt(doc_id)), syncs[0].save);
        fx.manager.sync(syncs);
        gpa.free(syncs);
    }

    // Closing the document closes it in the servers.
    fx.server.removeDocument(fx.server.viewDocument(v).?);
    {
        const syncs = fx.server.takeLspSync();
        try t.expectEqual(@as(usize, 1), syncs.len);
        try t.expectEqual(@as(u64, @backingInt(doc_id)), syncs[0].close);
        fx.manager.sync(syncs);
        gpa.free(syncs);
    }
}

test "definitions, hover and document symbols come from the language server" {
    const fx = try Fixture.create();
    defer fx.destroy();
    const path = fx.path("a.rs");
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = "a.rs", .data = "fn alpha() {}\nfn beta() { alpha(); }\n" });

    // Open the document in the fake server: the answers below read its texts.
    var o = fx.server.handle(.{ .attach_view = .{ .document = path, .size = .{ .width = 30, .height = 8 } } });
    o.deinit();
    {
        const syncs = fx.server.takeLspSync();
        fx.manager.sync(syncs);
        gpa.free(syncs);
    }

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const ctx: services.QueryContext = .{};

    // The call of `alpha` on line 1 defines at line 0.
    var req: services.ViewRequest = .{ .query = .{ .definition = .{ .target = .{ .position = .{ .path = path, .line = 1, .col = 12 } } } } };
    const def = fx.services.runViewRequest(a, &req, &ctx);
    const hits = def.reply.reply.hits;
    try t.expectEqual(@as(usize, 1), hits.len);
    try t.expectEqual(@as(u32, 0), hits[0].line);
    try t.expectEqual(@as(u32, 3), hits[0].col);
    try t.expectEqual(protocol.query.ResultSource.lsp, hits[0].source);

    // Hover says what the fake says about it.
    req = .{ .hover = .{ .path = path, .line = 1, .col = 12 } };
    const hover = fx.services.runViewRequest(a, &req, &ctx);
    try t.expect(hover.hover.lines.len > 0);

    // Document symbols are the file's `fn`s, named.
    req = .{ .query = .{ .document_symbols = .{ .path = path } } };
    const symbols = fx.services.runViewRequest(a, &req, &ctx);
    const sym_hits = symbols.reply.reply.hits;
    try t.expectEqual(@as(usize, 2), sym_hits.len);
    try t.expectEqualStrings("alpha", sym_hits[0].name.?);
    try t.expectEqualStrings("function", sym_hits[0].symbol_kind.?);
}

test "a language-server request becomes a job that owns its parameters" {
    var s: Server = .init(gpa, t.io);
    defer s.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const params = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), "{\"a\":{\"b\":1}}", .{});
    var o = s.handle(.{ .lsp_request = .{ .id = 3, .path = "src/a.rs", .method = "custom/method", .params = params } });
    defer o.deinit();
    try t.expectEqual(@as(usize, 0), o.direct_replies.items.len);
    try t.expectEqual(@as(usize, 1), o.jobs.items.len);
    const job = o.jobs.items[0].lsp;
    try t.expectEqual(@as(u64, 3), job.id);
    try t.expectEqualStrings("src/a.rs", job.path);
    try t.expectEqualStrings("custom/method", job.method);
    try t.expectEqual(@as(i64, 1), job.params.object.get("a").?.object.get("b").?.integer);
    // The request outlives the message that carried it: its parameters are its own copy.
    try t.expect(@intFromPtr(&job.params.object.get("a").?) != @intFromPtr(&params.object.get("a").?));
}

test "the status reports the configured servers and raw requests need one" {
    const fx = try Fixture.create();
    defer fx.destroy();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const report = fx.services.status(a, &services.QueryContext{});
    try t.expectEqual(@as(usize, 1), report.lsp.len);
    try t.expectEqualStrings("rust", report.lsp[0].language);
    try t.expectEqualStrings("stopped", report.lsp[0].state);

    // A raw request for a file no server covers says which file.
    const missing = fx.services.lspRaw(a, fx.path("notes.txt"), "textDocument/hover", .null);
    const want = try std.fmt.allocPrint(a, "no language server covers {s}", .{fx.path("notes.txt")});
    try t.expectEqualStrings(want, missing.err);
}

test "without a manager every language-server query says so" {
    var registry: lang.LanguageRegistry = .builtin(gpa);
    defer registry.deinit();
    var sx: services.Services = .init(gpa, t.io, null, &registry);
    defer sx.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const answer = sx.lspRaw(arena_state.allocator(), "/x/a.rs", "textDocument/hover", .null);
    try t.expectEqualStrings("no language servers are enabled", answer.err);
}

test "typing in insert mode shows completions and Enter accepts the selected one" {
    const fx = try Fixture.create();
    defer fx.destroy();
    fx.server.config.lsp_specs = &fx.spec;
    fx.server.config.tab_bar = true;
    fx.server.config.breadcrumb = true;
    const path = fx.path("a.rs");
    var o = fx.server.handle(.{ .attach_view = .{ .document = path, .size = .{ .width = 80, .height = 24 } } });
    const v = o.attached_view.?;
    o.deinit();
    const doc_id = fx.server.viewDocument(v).?;
    {
        const syncs = fx.server.takeLspSync();
        fx.manager.sync(syncs);
        gpa.free(syncs);
    }
    const keys = try input.parseKeyNotation(gpa, "icursor.se");
    defer gpa.free(keys);
    for (keys, 1..) |ev, seq| {
        var step = fx.server.handle(.{ .input = .{ .view_id = v, .seq = seq, .event = .{ .key = ev } } });
        defer step.deinit();
        for (step.jobs.items) |job| switch (job) {
            .view => |j| {
                var arena_state: std.heap.ArenaAllocator = .init(gpa);
                defer arena_state.deinit();
                const answer = fx.services.runViewRequest(arena_state.allocator(), &j.request, &j.ctx);
                var done: server_.Outcome = .init(gpa);
                defer done.deinit();
                fx.server.finishViewQuery(&done, j.view, j.token, answer);
            },
            else => {},
        };
        const syncs = fx.server.takeLspSync();
        if (syncs.len > 0) fx.manager.sync(syncs);
        gpa.free(syncs);
    }
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const diff = fx.server.fullViewDiff(a, v).?;
    try t.expectEqualStrings("cursor.sepub fn one() {}\n", fx.server.document(doc_id).?.snapshot().text(a));
    try t.expectEqual(@as(usize, 1), diff.tabs.len);
    try t.expect(diff.tabs[0].active);
    try t.expectEqualStrings("a.rs", diff.tabs[0].title);
    try t.expectEqualStrings("a.rs", diff.breadcrumb.?);
    const completion = diff.completion orelse return error.MissingCompletion;
    try t.expectEqual(@as(usize, 5), completion.items.len);
    try t.expectEqual(@as(u32, 0), completion.selected);
    try t.expectEqualStrings("seek", completion.items[0].label);
    try t.expect(completion.items[0].documentation.len > 0);

    // Down moves the selection and Enter replaces the word under the cursor.
    try sendKeys(fx, v, "<down><ret>");
    try t.expectEqualStrings("cursor.seek_forwardpub fn one() {}\n", fx.server.document(doc_id).?.snapshot().text(a));
    const after = fx.server.fullViewDiff(a, v).?;
    try t.expect(after.completion == null);
}

test "a completion answer after leaving insert mode is dropped" {
    const fx = try Fixture.create();
    defer fx.destroy();
    fx.server.config.lsp_specs = &fx.spec;
    const path = fx.path("a.rs");
    var attached = fx.server.handle(.{ .attach_view = .{ .document = path, .size = .{ .width = 80, .height = 24 } } });
    const v = attached.attached_view.?;
    attached.deinit();
    {
        const syncs = fx.server.takeLspSync();
        fx.manager.sync(syncs);
        gpa.free(syncs);
    }
    const keys = try input.parseKeyNotation(gpa, "is");
    defer gpa.free(keys);
    var pending: server_.Outcome = .init(gpa);
    defer pending.deinit();
    for (keys, 1..) |ev, seq| {
        var step = fx.server.handle(.{ .input = .{ .view_id = v, .seq = seq, .event = .{ .key = ev } } });
        if (step.jobs.items.len > 0) {
            if (pending.jobs.items.len > 0) pending.deinit();
            pending = step;
        } else {
            step.deinit();
        }
    }
    try t.expect(pending.jobs.items.len > 0);
    const job = pending.jobs.items[0].view;
    // Leave insert mode before the answer arrives: the request is cancelled with the menu.
    try sendKeys(fx, v, "<esc>");
    try t.expect(fx.server.views.get(v).?.nav.pending == null);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try t.expect(fx.server.fullViewDiff(a, v).?.completion == null);
    const answer = fx.services.runViewRequest(a, &job.request, &job.ctx);
    var done: server_.Outcome = .init(gpa);
    defer done.deinit();
    fx.server.finishViewQuery(&done, job.view, job.token, answer);
    try t.expect(fx.server.fullViewDiff(a, v).?.completion == null);
}

test "a view too small for the completion menu requests none" {
    const fx = try Fixture.create();
    defer fx.destroy();
    fx.server.config.lsp_specs = &fx.spec;
    const path = fx.path("a.rs");
    var attached = fx.server.handle(.{ .attach_view = .{ .document = path, .size = .{ .width = 15, .height = 24 } } });
    const v = attached.attached_view.?;
    attached.deinit();
    const keys = try input.parseKeyNotation(gpa, "is");
    defer gpa.free(keys);
    for (keys, 1..) |ev, seq| {
        var step = fx.server.handle(.{ .input = .{ .view_id = v, .seq = seq, .event = .{ .key = ev } } });
        defer step.deinit();
        try t.expectEqual(@as(usize, 0), step.jobs.items.len);
    }
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    try t.expect(fx.server.fullViewDiff(arena_state.allocator(), v).?.completion == null);
}
