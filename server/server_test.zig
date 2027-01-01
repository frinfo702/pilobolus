//! Unit tests of the server core, ported from `crates/editor_server/src/server.rs`.

const std = @import("std");
const t = std.testing;
const protocol = @import("../protocol/root.zig");
const input = protocol.input;
const sup = @import("../lsp/supervisor.zig");
const server_ = @import("server.zig");
const Server = server_.Server;
const Outcome = server_.Outcome;

fn attachScratch(s: *Server, text: []const u8) !protocol.view.ViewId {
    _ = s.openScratchDocument(text);
    var o = s.handle(.{ .attach_view = .{ .document = null, .size = .{ .width = 40, .height = 10 } } });
    defer o.deinit();
    return o.attached_view.?;
}

fn sendKeys(s: *Server, view_id: protocol.view.ViewId, keys: []const u8) !void {
    const events = try input.parseKeyNotation(t.allocator, keys);
    defer t.allocator.free(events);
    for (events, 1..) |ev, seq| {
        var o = s.handle(.{ .input = .{ .view_id = view_id, .seq = seq, .event = .{ .key = ev } } });
        o.deinit();
    }
}

fn expectText(s: *Server, view_id: protocol.view.ViewId, want: []const u8) !void {
    const doc = s.document(s.viewDocument(view_id).?).?;
    const text = doc.text(t.allocator);
    defer t.allocator.free(text);
    try t.expectEqualStrings(want, text);
}

test "attach, type and detach" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attachScratch(&s, "hello");
    try sendKeys(&s, v, "ihey <esc>");
    try expectText(&s, v, "hey hello");
    {
        var o: Outcome = .init(t.allocator);
        defer o.deinit();
        try t.expect(s.detachView(&o, v));
    }
    try t.expectEqual(0, s.activeViewCount());
}

fn attach(s: *Server, path: ?[]const u8) !protocol.view.ViewId {
    var o = s.handle(.{ .attach_view = .{ .document = path, .size = .{ .width = 30, .height = 8 } } });
    defer o.deinit();
    return o.attached_view orelse error.NotAttached;
}

fn mode(s: *Server, view_id: protocol.view.ViewId) input.Mode {
    return s.views.get(view_id).?.ctx.mode;
}

fn docText(s: *Server, doc_id: protocol.view.DocumentId, want: []const u8) !void {
    const text = s.document(doc_id).?.text(t.allocator);
    defer t.allocator.free(text);
    try t.expectEqualStrings(want, text);
}

test "detaching mid-insert commits the transaction and the next view starts in normal mode" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const doc = s.openScratchDocument("hello");
    const v1 = try attach(&s, null);
    try sendKeys(&s, v1, "iabc");
    try docText(&s, doc, "abchello");
    try t.expectEqual(.insert, mode(&s, v1));

    var detach = s.handle(.{ .detach_view = .{ .view_id = v1 } });
    defer detach.deinit();
    try t.expectEqual(v1, detach.detached_view.?);
    try t.expectEqual(0, s.activeViewCount());

    const v2 = try attach(&s, null);
    try t.expectEqual(.normal, mode(&s, v2));
    try sendKeys(&s, v2, "A!<esc>");
    try docText(&s, doc, "abchello!");
    // The first `u` undoes only `!`: the abandoned insert was committed on detach.
    try sendKeys(&s, v2, "u");
    try docText(&s, doc, "abchello");
    try sendKeys(&s, v2, "u");
    try docText(&s, doc, "hello");
}

test "detaching in select mode with a pending prefix resets the mode" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    _ = s.openScratchDocument("alpha\nbeta");
    const v1 = try attach(&s, null);
    try sendKeys(&s, v1, "vlg");
    try t.expectEqual(.select, mode(&s, v1));
    {
        var o: Outcome = .init(t.allocator);
        defer o.deinit();
        try t.expect(s.detachView(&o, v1));
    }
    const v2 = try attach(&s, null);
    try t.expectEqual(.normal, mode(&s, v2));
}

/// A scratch directory under `.zig-cache/tmp`, by its real path.
const Tmp = struct {
    tmp: t.TmpDir,
    root: [:0]u8,

    fn init() !Tmp {
        var tmp = t.tmpDir(.{});
        errdefer tmp.cleanup();
        return .{ .tmp = tmp, .root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator) };
    }

    fn deinit(d: *Tmp) void {
        t.allocator.free(d.root);
        d.tmp.cleanup();
    }

    fn path(d: *const Tmp, name: []const u8) ![]u8 {
        return std.fs.path.join(t.allocator, &.{ d.root, name });
    }
};

fn writeFile(path: []const u8, data: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(t.io, .{ .sub_path = path, .data = data });
}

fn expectFile(path: []const u8, want: []const u8) !void {
    const got = try std.Io.Dir.cwd().readFileAlloc(t.io, path, t.allocator, .unlimited);
    defer t.allocator.free(got);
    try t.expectEqualStrings(want, got);
}

/// What the watcher would do on a change to `path`: read it and merge it.
fn ingest(s: *Server, path: []const u8) !Outcome {
    const target = s.diskWatchTarget(path) orelse return error.NotWatched;
    const text = s.readDiskText(path) orelse return error.Unreadable;
    defer t.allocator.free(text);
    var o: Outcome = .init(t.allocator);
    s.ingestDiskChange(&o, target, text);
    return o;
}

fn expectWatchChanges(s: *Server, want: []const server_.WatchChange) !void {
    const got = s.takeWatchChanges();
    defer {
        for (got) |c| t.allocator.free(c.path());
        t.allocator.free(got);
    }
    try t.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try t.expectEqual(std.meta.activeTag(w), std.meta.activeTag(g));
        try t.expectEqualStrings(w.path(), g.path());
    }
}

test "an ingested disk write merges into unsaved edits" {
    var d: Tmp = try .init();
    defer d.deinit();
    const path = try d.path("a.txt");
    defer t.allocator.free(path);
    try writeFile(path, "one\ntwo\nthree\n");
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attach(&s, path);
    const doc = s.viewDocument(v).?;

    try sendKeys(&s, v, "2jA // mine<esc>");
    try writeFile(path, "ONE\ntwo\nthree\n");
    var o = try ingest(&s, path);
    defer o.deinit();
    try t.expectEqual(1, o.broadcasts.items.len);
    try t.expect(o.broadcasts.items[0].msg.view_update.dirty);
    try docText(&s, doc, "ONE\ntwo\nthree // mine\n");
    // The human's undo leaves the agent's line alone.
    try sendKeys(&s, v, "u");
    try docText(&s, doc, "ONE\ntwo\nthree\n");
}

test "ingesting ignores our own save and reads a save overtook" {
    var d: Tmp = try .init();
    defer d.deinit();
    const path = try d.path("a.txt");
    defer t.allocator.free(path);
    try writeFile(path, "one\n");
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attach(&s, path);
    const doc = s.viewDocument(v).?;

    // The watcher sees our save come back and finds nothing to merge.
    try sendKeys(&s, v, "A!<esc>");
    var save = s.handle(.{ .save = .{ .view_id = v } });
    save.deinit();
    var o = try ingest(&s, path);
    defer o.deinit();
    try t.expectEqual(0, o.broadcasts.items.len);

    // A read taken before a save is dropped rather than diffed backwards.
    const stale = s.diskWatchTarget(path).?;
    try sendKeys(&s, v, "A?<esc>");
    var save2 = s.handle(.{ .save = .{ .view_id = v } });
    save2.deinit();
    var o2: Outcome = .init(t.allocator);
    defer o2.deinit();
    s.ingestDiskChange(&o2, stale, "one!\n");
    try t.expectEqual(0, o2.broadcasts.items.len);
    try docText(&s, doc, "one!?\n");
}

test "a save merges a write the watcher has not delivered" {
    var d: Tmp = try .init();
    defer d.deinit();
    const path = try d.path("a.txt");
    defer t.allocator.free(path);
    try writeFile(path, "one\ntwo\n");
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attach(&s, path);
    const other = try attach(&s, path);

    try sendKeys(&s, v, "jA // mine<esc>");
    try writeFile(path, "agent\none\ntwo\n");
    var o = s.handle(.{ .save = .{ .view_id = v } });
    defer o.deinit();
    try expectFile(path, "agent\none\ntwo // mine\n");
    // The other pane on the document hears about the merge and the clean state.
    for (o.broadcasts.items) |b| {
        if (b.view_id != other) continue;
        try t.expect(!b.msg.view_update.dirty);
        try t.expect(b.msg.view_update.line_ops.len > 0);
        break;
    } else return error.NoBroadcast;
}

test "a failed save leaves the old file intact" {
    if (std.c.getuid() == 0) return error.SkipZigTest;
    var d: Tmp = try .init();
    defer d.deinit();
    const path = try d.path("a.txt");
    defer t.allocator.free(path);
    try writeFile(path, "one\n");
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attach(&s, path);
    try sendKeys(&s, v, "A!<esc>");

    // No temporary file can be created here, so the save fails before touching the file.
    try t.expectEqual(0, std.c.chmod(d.root, 0o500));
    defer _ = std.c.chmod(d.root, 0o700);

    var saved = s.handle(.{ .save = .{ .view_id = v } });
    defer saved.deinit();
    try t.expect(saved.direct_replies.items.len > 0);
    try expectFile(path, "one\n");
}

test "save-as overwrites instead of merging" {
    var d: Tmp = try .init();
    defer d.deinit();
    const src = try d.path("a.txt");
    defer t.allocator.free(src);
    const dst = try d.path("b.txt");
    defer t.allocator.free(dst);
    try writeFile(src, "mine\n");
    try writeFile(dst, "unrelated\n");
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attach(&s, src);
    const keys = try std.fmt.allocPrint(t.allocator, ":w {s}<ret>", .{dst});
    defer t.allocator.free(keys);
    try sendKeys(&s, v, keys);
    try expectFile(dst, "mine\n");
}

test "save-as refuses a file open in another buffer" {
    var d: Tmp = try .init();
    defer d.deinit();
    const a = try d.path("a.txt");
    defer t.allocator.free(a);
    const b = try d.path("b.txt");
    defer t.allocator.free(b);
    const c = try d.path("c.txt");
    defer t.allocator.free(c);
    try writeFile(a, "a\n");
    try writeFile(b, "b\n");
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const va = try attach(&s, a);
    const vb = try attach(&s, b);
    const doc_a = s.viewDocument(va).?;

    const save_as = try std.fmt.allocPrint(t.allocator, ":w {s}<ret>", .{a});
    defer t.allocator.free(save_as);
    try sendKeys(&s, vb, save_as);
    try expectFile(a, "a\n");

    // Dropping b's buffer leaves a.txt bound to its own document.
    const edit = try std.fmt.allocPrint(t.allocator, ":e! {s}<ret>", .{c});
    defer t.allocator.free(edit);
    try sendKeys(&s, vb, edit);
    try t.expectEqual(doc_a, s.diskWatchTarget(a).?.document_id);
}

test "a file created after opening it under a symlink is found by the watcher" {
    var d: Tmp = try .init();
    defer d.deinit();
    try d.tmp.dir.createDir(t.io, "real", .default_dir);
    try d.tmp.dir.symLink(t.io, "real", "link", .{ .is_directory = true });
    const real = try d.path("real");
    defer t.allocator.free(real);
    const path = try d.path("link/new.txt");
    defer t.allocator.free(path);
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attach(&s, path);
    const doc = s.viewDocument(v).?;
    // The real directory is watched, so event paths that start with it (inotify) match too.
    try expectWatchChanges(&s, &.{.{ .watch = real }});

    // The watcher reports the canonical path, through no symlink.
    try writeFile(path, "agent\n");
    const reported = try d.path("real/new.txt");
    defer t.allocator.free(reported);
    try t.expectEqual(doc, s.diskWatchTargetOfKey(reported).?.document_id);
    // A path through the link finds it too.
    try t.expectEqual(doc, s.diskWatchTarget(path).?.document_id);
}

test "a save asks again for a directory it creates" {
    var d: Tmp = try .init();
    defer d.deinit();
    const new_dir = try d.path("new");
    defer t.allocator.free(new_dir);
    const path = try d.path("new/a.txt");
    defer t.allocator.free(path);
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attach(&s, path);
    // The watcher cannot watch the directory yet; this request fails there.
    try expectWatchChanges(&s, &.{.{ .watch = new_dir }});

    try sendKeys(&s, v, "ihi<esc>:w<ret>");
    try expectFile(path, "hi");
    try expectWatchChanges(&s, &.{.{ .watch = new_dir }});

    // Once the directory exists, saving asks for nothing.
    try sendKeys(&s, v, ":w<ret>");
    try expectWatchChanges(&s, &.{});
}

test "save-as its own path keeps the watch" {
    var d: Tmp = try .init();
    defer d.deinit();
    const path = try d.path("a.txt");
    defer t.allocator.free(path);
    try writeFile(path, "a\n");
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attach(&s, path);
    try expectWatchChanges(&s, &.{.{ .watch = d.root }});

    const keys = try std.fmt.allocPrint(t.allocator, ":w {s}<ret>", .{path});
    defer t.allocator.free(keys);
    try sendKeys(&s, v, keys);
    try expectWatchChanges(&s, &.{});
    try t.expect(s.diskWatchTarget(path) != null);
}

test "watch changes count the documents in each directory" {
    var d: Tmp = try .init();
    defer d.deinit();
    const a = try d.path("a.txt");
    defer t.allocator.free(a);
    const b = try d.path("b.txt");
    defer t.allocator.free(b);
    try writeFile(a, "a\n");
    try writeFile(b, "b\n");
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const va = try attach(&s, a);
    _ = try attach(&s, b);
    try expectWatchChanges(&s, &.{.{ .watch = d.root }});

    // Dropping one of two documents keeps the directory; dropping both releases it.
    s.removeDocument(s.viewDocument(va).?);
    try expectWatchChanges(&s, &.{});
    s.removeDocument(s.diskWatchTarget(b).?.document_id);
    try expectWatchChanges(&s, &.{.{ .unwatch = d.root }});
    try t.expect(s.diskWatchTarget(b) == null);
}

test "diagnostics are anchored in the text and drawn in the view" {
    var d: Tmp = try .init();
    defer d.deinit();
    const path = try d.path("a.rs");
    defer t.allocator.free(path);
    try writeFile(path, "let bad = 1;\nlet fine = 2;\n");
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attach(&s, path);

    var o: Outcome = .init(t.allocator);
    defer o.deinit();
    const event = s.setDiagnostics(&o, "rust", .{
        .path = path,
        .basis = null,
        .items = &.{.{ .start = .{ .row = 0, .column = 4 }, .end = .{ .row = 0, .column = 7 }, .severity = .@"error", .message = "bad name" }},
    });
    // The views of the document get the marks, and subscribers the event.
    try t.expectEqual(@as(usize, 1), o.broadcasts.items.len);
    const diff = o.broadcasts.items[0].msg.view_update;
    try t.expectEqual(@as(usize, 1), diff.line_ops[0].splice.insert[0].marks.len);
    try t.expectEqual(@as(u32, 4), diff.line_ops[0].splice.insert[0].marks[0].start_byte);
    try t.expectEqual(@as(u32, 7), diff.line_ops[0].splice.insert[0].marks[0].end_byte);
    try t.expectEqual(protocol.events.Severity.@"error", diff.line_ops[0].splice.insert[0].gutter.?);
    const diag_event = event.diagnostics;
    try t.expectEqualStrings(path, diag_event.path);
    try t.expectEqual(@as(usize, 1), diag_event.items.len);
    try t.expectEqualStrings("bad name", diag_event.items[0].message);
    try t.expectEqualStrings("rust", diag_event.items[0].source);

    // An edit above the diagnostic moves it: line 0 becomes line 1.
    try sendKeys(&s, v, "ggOnew line<esc>");
    var fresh: Outcome = .init(t.allocator);
    defer fresh.deinit();
    const moved = s.fullViewDiff(fresh.arena(), v).?;
    const lines = moved.line_ops[0].splice.insert;
    try t.expectEqual(@as(usize, 0), lines[0].marks.len);
    try t.expectEqual(@as(usize, 1), lines[1].marks.len);
    try t.expectEqual(@as(u32, 4), lines[1].marks[0].start_byte);
}

test "republishing the same diagnostics broadcasts nothing" {
    var d: Tmp = try .init();
    defer d.deinit();
    const path = try d.path("a.rs");
    defer t.allocator.free(path);
    try writeFile(path, "let bad = 1;\n");
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    _ = try attach(&s, path);
    const items = [_]sup.Diagnostic{
        .{ .start = .{ .row = 0, .column = 4 }, .end = .{ .row = 0, .column = 7 }, .severity = .@"error", .message = "bad name" },
    };
    var first: Outcome = .init(t.allocator);
    defer first.deinit();
    _ = s.setDiagnostics(&first, "rust", .{ .path = path, .basis = null, .items = &items });
    try t.expectEqual(@as(usize, 1), first.broadcasts.items.len);
    var again: Outcome = .init(t.allocator);
    defer again.deinit();
    _ = s.setDiagnostics(&again, "rust", .{ .path = path, .basis = null, .items = &items });
    try t.expectEqual(@as(usize, 0), again.broadcasts.items.len);
}

test "a line shows its most severe diagnostic's first line, and the view counts them" {
    var d: Tmp = try .init();
    defer d.deinit();
    const path = try d.path("a.rs");
    defer t.allocator.free(path);
    try writeFile(path, "let bad = 1;\nlet fine = 2;\n");
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attach(&s, path);

    var o: Outcome = .init(t.allocator);
    defer o.deinit();
    _ = s.setDiagnostics(&o, "rust", .{
        .path = path,
        .basis = null,
        .items = &.{
            .{ .start = .{ .row = 0, .column = 0 }, .end = .{ .row = 0, .column = 3 }, .severity = .warning, .message = "unused" },
            .{ .start = .{ .row = 0, .column = 4 }, .end = .{ .row = 0, .column = 7 }, .severity = .@"error", .message = "bad name\nsecond line" },
            .{ .start = .{ .row = 1, .column = 4 }, .end = .{ .row = 1, .column = 8 }, .severity = .hint, .message = "fine" },
        },
    });
    var fresh: Outcome = .init(t.allocator);
    defer fresh.deinit();
    const diff = s.fullViewDiff(fresh.arena(), v).?;
    const lines = diff.line_ops[0].splice.insert;
    try t.expectEqual(protocol.events.Severity.@"error", lines[0].diagnostic.?.severity);
    try t.expectEqualStrings("bad name", lines[0].diagnostic.?.message);
    try t.expectEqualStrings("fine", lines[1].diagnostic.?.message);
    try t.expectEqual(null, lines[2].diagnostic);
    try t.expectEqualDeep(protocol.view.DiagnosticCounts{ .errors = 1, .warnings = 1, .hints = 1 }, diff.diagnostics.?);
}

test "the : prompt offers the commands its word starts, and Tab cycles through them" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attachScratch(&s, "x");
    try sendKeys(&s, v, ":b");
    var o: Outcome = .init(t.allocator);
    defer o.deinit();
    var p = s.fullViewDiff(o.arena(), v).?.prompt.?;
    try t.expectEqual(5, p.completions.len);
    try t.expectEqualStrings("buffer", p.completions[0].label);
    try t.expectEqual(null, p.completion_selected);

    // Tab puts the first in the input and keeps offering the same list.
    try sendKeys(&s, v, "<tab><tab>");
    p = s.fullViewDiff(o.arena(), v).?.prompt.?;
    try t.expectEqualStrings("buffers", p.input);
    try t.expectEqual(5, p.completions.len);
    try t.expectEqual(@as(?u32, 1), p.completion_selected);
    try sendKeys(&s, v, "<S-tab><S-tab>");
    p = s.fullViewDiff(o.arena(), v).?.prompt.?;
    try t.expectEqualStrings("bdelete", p.input);

    // Typing ends the cycle; the list follows the input again.
    try sendKeys(&s, v, "<bs><bs><bs><bs><bs><bs>n");
    p = s.fullViewDiff(o.arena(), v).?.prompt.?;
    try t.expectEqualStrings("bn", p.input);
    try t.expectEqual(1, p.completions.len);
    try t.expectEqualStrings("bnext", p.completions[0].label);
    try sendKeys(&s, v, "<space>");
    try t.expectEqual(0, s.fullViewDiff(o.arena(), v).?.prompt.?.completions.len);
    try sendKeys(&s, v, "<esc>");
}

test "keymap bindings run command lines and keep other keys typing" {
    const config = @import("config.zig");
    var why: []const u8 = "";
    var cfg = try config.eval(t.allocator, "return { keymap = { helix = { normal = { ['<space>d'] = 'dialect vim' } } } }", &why);
    defer cfg.deinit();
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.keymap = cfg.keymap;
    cfg.keymap = .{};
    const v = try attachScratch(&s, "hello");
    try t.expectEqual(.helix, s.views.get(v).?.dialect_kind);

    // `<space>` starts a binding: it waits for the next key.
    var pending = s.handle(.{ .input = .{ .view_id = v, .seq = 1, .event = .{ .key = .{ .code = .{ .char = .of(' ') }, .modifiers = .{} } } } });
    pending.deinit();
    try t.expectEqual(@as(usize, 1), s.views.get(v).?.keys_pending.items.len);
    try t.expectEqual(.helix, s.views.get(v).?.dialect_kind);

    // `d` finishes it: the command line runs as if typed after `:`.
    try sendKeys(&s, v, "d");
    try t.expectEqual(.vim, s.views.get(v).?.dialect_kind);
    try t.expectEqualStrings("dialect: vim", s.views.get(v).?.status_message.?);

    // A key that starts nothing is handled by the editor as usual.
    try sendKeys(&s, v, "ihey<esc>");
    try expectText(&s, v, "heyhello");
}

/// Runs `:line<ret>` and returns the outcome of its final key.
fn runCommand(s: *Server, view_id: protocol.view.ViewId, line: []const u8) !Outcome {
    const keys = try std.fmt.allocPrint(t.allocator, ":{s}<ret>", .{line});
    defer t.allocator.free(keys);
    const events = try input.parseKeyNotation(t.allocator, keys);
    defer t.allocator.free(events);
    var i: usize = 0;
    while (i < events.len) : (i += 1) {
        var o = s.handle(.{ .input = .{ .view_id = view_id, .seq = @intCast(i + 1), .event = .{ .key = events[i] } } });
        if (i + 1 == events.len) return o;
        o.deinit();
    }
    unreachable;
}

test ":theme switches modes and presets, and its picker lists them" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.theme_mode = .system;
    s.config.theme_light = .{ .preset = .zed };
    s.config.theme_dark = .{ .preset = .quiet };
    const v = try attachScratch(&s, "hello");
    const v2 = try attachScratch(&s, "other");

    // Hello carries the configured mode and both themes.
    var hello = s.handle(.{ .hello = .{ .protocol_version = protocol.protocol_version, .client_name = "test" } });
    defer hello.deinit();
    const cfg = hello.direct_replies.items[1].client_config;
    try t.expectEqual(@as(?protocol.view.ThemeMode, .system), cfg.theme_mode);
    try t.expectEqual(protocol.view.ThemePreset.zed, cfg.theme_light.?.preset.?);
    try t.expectEqual(protocol.view.ThemePreset.quiet, cfg.theme_dark.?.preset.?);

    // `:theme dark` changes the mode and sends the new config to every view.
    var o = try runCommand(&s, v, "theme dark");
    defer o.deinit();
    try t.expectEqualStrings("theme: dark", s.views.get(v).?.status_message.?);
    try t.expectEqual(@as(?protocol.view.ThemeMode, .dark), s.theme_mode_override);
    try t.expectEqual(@as(?protocol.view.ThemePreset, null), s.theme_preset_override);
    var saw_v = false;
    var saw_v2 = false;
    for (o.broadcasts.items) |b| switch (b.msg) {
        .client_config => |bc| {
            try t.expectEqual(@as(?protocol.view.ThemeMode, .dark), bc.theme_mode);
            if (b.view_id == v) saw_v = true;
            if (b.view_id == v2) saw_v2 = true;
        },
        else => {},
    };
    try t.expect(saw_v and saw_v2);

    // A preset override changes every configured theme's preset and keeps the mode.
    var o2 = try runCommand(&s, v, "theme quiet");
    defer o2.deinit();
    try t.expectEqualStrings("theme: quiet", s.views.get(v).?.status_message.?);
    try t.expectEqual(@as(?protocol.view.ThemePreset, .quiet), s.theme_preset_override);
    try t.expectEqual(@as(?protocol.view.ThemeMode, .dark), s.theme_mode_override);
    var saw_quiet = false;
    for (o2.broadcasts.items) |b| if (b.view_id == v) switch (b.msg) {
        .client_config => |bc| {
            try t.expectEqual(@as(?protocol.view.ThemeMode, .dark), bc.theme_mode);
            try t.expectEqual(protocol.view.ThemePreset.quiet, bc.theme.preset.?);
            try t.expectEqual(protocol.view.ThemePreset.quiet, bc.theme_light.?.preset.?);
            try t.expectEqual(protocol.view.ThemePreset.quiet, bc.theme_dark.?.preset.?);
            saw_quiet = true;
        },
        else => {},
    };
    try t.expect(saw_quiet);

    // A later mode change keeps the preset override.
    var o3 = try runCommand(&s, v, "theme light");
    defer o3.deinit();
    try t.expectEqual(@as(?protocol.view.ThemeMode, .light), s.theme_mode_override);
    try t.expectEqual(@as(?protocol.view.ThemePreset, .quiet), s.theme_preset_override);
    var saw_light = false;
    for (o3.broadcasts.items) |b| if (b.view_id == v) switch (b.msg) {
        .client_config => |bc| {
            try t.expectEqual(@as(?protocol.view.ThemeMode, .light), bc.theme_mode);
            try t.expectEqual(protocol.view.ThemePreset.quiet, bc.theme.preset.?);
            try t.expectEqual(protocol.view.ThemePreset.quiet, bc.theme_light.?.preset.?);
            try t.expectEqual(protocol.view.ThemePreset.quiet, bc.theme_dark.?.preset.?);
            saw_light = true;
        },
        else => {},
    };
    try t.expect(saw_light);

    // `:theme` without an argument opens a picker with all six entries, starting on the
    // current mode; choosing an entry applies it.
    var o4 = try runCommand(&s, v, "theme");
    defer o4.deinit();
    const picker = s.views.get(v).?.nav.picker.?;
    try t.expectEqualStrings("theme", picker.title);
    try t.expectEqual(@as(usize, 6), picker.entries.items.len);
    try t.expectEqual(@as(usize, 1), picker.selected);
    try t.expectEqualStrings("light", picker.entries.items[picker.selected].label);
    try t.expectEqualStrings("dark", picker.entries.items[2].label);
    try sendKeys(&s, v, "dark<ret>");
    try t.expectEqualStrings("theme: dark", s.views.get(v).?.status_message.?);
    try t.expectEqual(@as(?protocol.view.ThemeMode, .dark), s.theme_mode_override);
    try t.expectEqual(@as(?protocol.view.ThemePreset, .quiet), s.theme_preset_override);

    // Unknown arguments are refused.
    var o5 = try runCommand(&s, v, "theme nope");
    defer o5.deinit();
    try t.expectEqual(1, o5.direct_replies.items.len);
    const msg = o5.direct_replies.items[0].@"error".message;
    try t.expect(std.mem.startsWith(u8, msg, "usage: :theme"));
}

test ":theme on a static theme refuses modes and lists only presets" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.theme = .{ .preset = .quiet };
    const v = try attachScratch(&s, "hello");

    // `:theme dark` needs light/dark variants and changes nothing.
    var o = try runCommand(&s, v, "theme dark");
    defer o.deinit();
    try t.expectEqual(@as(usize, 1), o.direct_replies.items.len);
    const msg = o.direct_replies.items[0].@"error".message;
    try t.expect(std.mem.indexOf(u8, msg, "theme.light") != null);
    try t.expectEqual(@as(?protocol.view.ThemeMode, null), s.theme_mode_override);
    try t.expectEqual(@as(?protocol.view.ThemePreset, null), s.theme_preset_override);

    // The picker lists the three presets and starts on the configured one.
    var o2 = try runCommand(&s, v, "theme");
    defer o2.deinit();
    const picker = s.views.get(v).?.nav.picker.?;
    try t.expectEqual(@as(usize, 3), picker.entries.items.len);
    try t.expectEqualStrings("zed", picker.entries.items[0].label);
    try t.expectEqualStrings("quiet", picker.entries.items[1].label);
    try t.expectEqualStrings("bare", picker.entries.items[2].label);
    try t.expectEqual(@as(usize, 1), picker.selected);
    try sendKeys(&s, v, "<esc>");

    // A preset command works, and reopening the picker selects it.
    var o3 = try runCommand(&s, v, "theme bare");
    defer o3.deinit();
    try t.expectEqualStrings("theme: bare", s.views.get(v).?.status_message.?);
    try t.expectEqual(@as(?protocol.view.ThemePreset, .bare), s.theme_preset_override);
    var o4 = try runCommand(&s, v, "theme");
    defer o4.deinit();
    try t.expectEqual(@as(usize, 2), s.views.get(v).?.nav.picker.?.selected);
}

test "the statusline indicators reach every view when they change" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v1 = try attach(&s, null);
    const v2 = try attach(&s, null);

    var o: Outcome = .init(t.allocator);
    defer o.deinit();
    s.setIndicators(&o, &.{.{ .text = "index 40%", .level = .busy }});
    // Both views are told; the diff carries the indicators.
    try t.expectEqual(@as(usize, 2), o.broadcasts.items.len);
    try t.expectEqualStrings("index 40%", o.broadcasts.items[0].msg.view_update.indicators[0].text);
    try t.expectEqualStrings("index 40%", viewOf(&s, v2).indicators[0].text);

    // Nothing changes: no broadcast, and an equal set is a no-op.
    var o2: Outcome = .init(t.allocator);
    defer o2.deinit();
    s.setIndicators(&o2, &.{.{ .text = "index 40%", .level = .busy }});
    try t.expectEqual(@as(usize, 0), o2.broadcasts.items.len);

    // Cleared once the index is idle again.
    var o3: Outcome = .init(t.allocator);
    defer o3.deinit();
    s.setIndicators(&o3, &.{});
    try t.expectEqual(@as(usize, 2), o3.broadcasts.items.len);
    try t.expectEqual(@as(usize, 0), viewOf(&s, v1).indicators.len);
}

test "a plugin indicator for a document shows only in views of it" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attach(&s, null);
    const here = s.views.get(v).?.document_id;
    const elsewhere = s.openScratchDocument("");

    var o: Outcome = .init(t.allocator);
    defer o.deinit();
    // The same id in two documents is two indicators.
    s.setPluginIndicator(&o, "p", "kernel", "elsewhere", .normal, elsewhere);
    try t.expectEqual(@as(usize, 0), s.fullViewDiff(o.arena(), v).?.indicators.len);
    s.setPluginIndicator(&o, "p", "kernel", "here", .normal, here);
    const shown = s.fullViewDiff(o.arena(), v).?.indicators;
    try t.expectEqual(@as(usize, 1), shown.len);
    try t.expectEqualStrings("here", shown[0].text);
    try t.expectEqual(@as(usize, 2), s.plugin_indicators.items.len);

    s.setPluginIndicator(&o, "p", "kernel", null, .normal, here);
    try t.expectEqual(@as(usize, 0), s.fullViewDiff(o.arena(), v).?.indicators.len);
    try t.expectEqual(@as(usize, 1), s.plugin_indicators.items.len);

    // Closing a document takes its indicator, and leaves another document's.
    s.setPluginIndicator(&o, "p", "kernel", "here", .normal, here);
    s.removeDocument(elsewhere);
    try t.expectEqual(@as(usize, 1), s.plugin_indicators.items.len);
    try t.expectEqual(here, s.plugin_indicators.items[0].document_id.?);
    // And one set for it after that is not kept.
    s.setPluginIndicator(&o, "p", "kernel", "late", .normal, elsewhere);
    try t.expectEqual(@as(usize, 1), s.plugin_indicators.items.len);
}

fn viewOf(s: *Server, view_id: protocol.view.ViewId) protocol.view.ViewDiff {
    var o: Outcome = .init(t.allocator);
    defer o.deinit();
    const diff = s.fullViewDiff(o.arena(), view_id).?;
    return diff;
}

fn expectStatus(s: *Server, view_id: protocol.view.ViewId, want: ?[]const u8) !void {
    const got = s.views.get(view_id).?.status_message;
    if (want == null or got == null) return t.expectEqual(want == null, got == null);
    try t.expectEqualStrings(want.?, got.?);
}

test "gf says what it could not open" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    _ = s.openScratchDocument(" see nosuch.txt:3\n");
    const v = try attach(&s, null);
    try sendKeys(&s, v, "gf");
    try expectStatus(&s, v, "no path under the cursor");
    try sendKeys(&s, v, "wgf");
    try expectStatus(&s, v, "no file see");
    try sendKeys(&s, v, "wwgf");
    try expectStatus(&s, v, "no file nosuch.txt");
    // Any other key clears the status.
    try sendKeys(&s, v, "h");
    try expectStatus(&s, v, null);
}

test "gf looks in the workspace root after the document's directory" {
    var d: Tmp = try .init();
    defer d.deinit();
    const sub = try d.path("sub");
    defer t.allocator.free(sub);
    try std.Io.Dir.cwd().createDirPath(t.io, sub);
    const notes = try d.path("sub/notes.txt");
    defer t.allocator.free(notes);
    try writeFile(notes, "see top.txt\n");
    const top = try d.path("top.txt");
    defer t.allocator.free(top);
    try writeFile(top, "top\n");

    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attach(&s, notes);
    try sendKeys(&s, v, "wwgf");
    try expectStatus(&s, v, "no file top.txt");
    s.setWorkspaceRoot(d.root);
    try sendKeys(&s, v, "gf");
    // Now that the root is set, the file opens and the view jumps to it.
    const top_doc = s.diskWatchTarget(top) orelse return error.NotOpened;
    try t.expectEqual(top_doc.document_id, s.viewDocument(v).?);
}

test "a query leaves the server as a job with the open files' contents" {
    var d: Tmp = try .init();
    defer d.deinit();
    const saved = try d.path("saved.txt");
    defer t.allocator.free(saved);
    try writeFile(saved, "one\n");
    const edited = try d.path("edited.txt");
    defer t.allocator.free(edited);
    try writeFile(edited, "two\n");

    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    _ = try attach(&s, saved);
    const v = try attach(&s, edited);
    try sendKeys(&s, v, "ix<esc>");
    _ = s.openScratchDocument("no path\n");
    var o = s.handle(.{ .query = .{ .id = 7, .query = .{ .grep = .{ .pattern = "x", .limit = 3 } } } });
    defer o.deinit();
    try t.expectEqual(0, o.direct_replies.items.len);
    try t.expectEqual(1, o.jobs.items.len);
    const job = o.jobs.items[0].query;
    try t.expectEqual(7, job.id);
    try t.expectEqualStrings("x", job.query.grep.pattern);
    // Documents without a path are left out; each keeps its text as of the query.
    try t.expectEqual(2, job.ctx.docs.len);
    try sendKeys(&s, v, "iy<esc>");
    for (job.ctx.docs) |doc| {
        const text = doc.rope.toOwnedSlice(t.allocator);
        defer t.allocator.free(text);
        if (std.mem.eql(u8, doc.path, edited)) {
            try t.expectEqualStrings("xtwo\n", text);
            try t.expect(doc.dirty);
        } else {
            try t.expectEqualStrings(saved, doc.path);
            try t.expectEqualStrings("one\n", text);
            try t.expect(!doc.dirty);
        }
        try t.expect(doc.version.eql(&s.document(doc.id).?.snapshot().version) == !doc.dirty);
    }
}

fn primaryRange(s: *Server, view_id: protocol.view.ViewId) [2]usize {
    const v = s.views.get(view_id).?;
    var sel = s.document(v.document_id).?.selectionsFor(&v.ctx);
    defer sel.deinit(t.allocator);
    return .{ sel.primary().from(), sel.primary().to() };
}

fn statusIs(s: *Server, view_id: protocol.view.ViewId, want: []const u8) !void {
    const msg = s.views.get(view_id).?.status_message orelse return error.NoStatus;
    try t.expectEqualStrings(want, msg);
}

test "helix s and S select and split on a regex" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attachScratch(&s, "aa b a,b,c");
    try sendKeys(&s, v, "%sa+<ret>cX<esc>");
    try expectText(&s, v, "X b X,b,c");
    try sendKeys(&s, v, "%S[ ,]<ret>cY<esc>");
    try expectText(&s, v, "Y Y Y,Y,Y");
}

test "regex search, backward search and smart case" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attachScratch(&s, "Foo1 foo22 foo3");
    try sendKeys(&s, v, "/foo\\d\\d<ret>");
    try t.expectEqual([2]usize{ 5, 10 }, primaryRange(&s, v));
    // All lower case ignores case, so backward from `foo22` finds `Foo1`.
    try sendKeys(&s, v, "?foo<ret>");
    try t.expectEqual([2]usize{ 0, 3 }, primaryRange(&s, v));
    // After `?`, `n` keeps going backward (wrapping to the end).
    try sendKeys(&s, v, "n");
    try t.expectEqual([2]usize{ 11, 14 }, primaryRange(&s, v));
    // An upper-case letter makes the search exact.
    try sendKeys(&s, v, "/Foo<ret>");
    try t.expectEqual([2]usize{ 0, 3 }, primaryRange(&s, v));
    try sendKeys(&s, v, "/a(<ret>");
    try t.expect(std.mem.startsWith(u8, s.views.get(v).?.status_message.?, "invalid regex a("));
}

test ":s replaces on the cursor line, :%s everywhere, in one undo step" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attachScratch(&s, "foo foo\nfoo\n");
    try sendKeys(&s, v, ":s/o+/0<ret>");
    try expectText(&s, v, "f0 foo\nfoo\n");
    try statusIs(&s, v, "1 substitution");
    try sendKeys(&s, v, ":%s/o+/[&]/g<ret>");
    try expectText(&s, v, "f0 f[oo]\nf[oo]\n");
    try statusIs(&s, v, "2 substitutions");
    try sendKeys(&s, v, "u");
    try expectText(&s, v, "f0 foo\nfoo\n");
    try sendKeys(&s, v, ":%s/^/> /<ret>");
    try expectText(&s, v, "> f0 foo\n> foo\n");
    try sendKeys(&s, v, ":%s/zzz/y<ret>");
    try statusIs(&s, v, "pattern not found: zzz");
    try sendKeys(&s, v, ":s/a/\\1<ret>");
    try expectText(&s, v, "> f0 foo\n> foo\n");
}

test "vim: : in visual mode substitutes on the selected lines and leaves visual mode" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.dialect = .vim;
    const v = try attachScratch(&s, "a\na\na\na");
    try sendKeys(&s, v, "jVj:");
    try t.expectEqualStrings("'<,'>", s.views.get(v).?.prompt.?.input.items);
    try t.expectEqual(.normal, mode(&s, v));
    try sendKeys(&s, v, "s/a/b/<ret>");
    try expectText(&s, v, "a\nb\nb\na");
    // `'<,'>` stays the last visual selection.
    try sendKeys(&s, v, "gg:'<,'>s/b/c<ret>");
    try expectText(&s, v, "a\nc\nc\na");
}

test "vim * and # search the word under the cursor" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.dialect = .vim;
    const v = try attachScratch(&s, "foo foobar foo x");
    try sendKeys(&s, v, "*");
    try t.expectEqual(@as(usize, 11), primaryRange(&s, v)[0]);
    try sendKeys(&s, v, "n");
    try t.expectEqual(@as(usize, 0), primaryRange(&s, v)[0]);
    try sendKeys(&s, v, "#");
    try t.expectEqual(@as(usize, 11), primaryRange(&s, v)[0]);
    // `#` searches backward: `n` goes on backward, `N` forward.
    try sendKeys(&s, v, "n");
    try t.expectEqual(@as(usize, 0), primaryRange(&s, v)[0]);
    try sendKeys(&s, v, "N");
    try t.expectEqual(@as(usize, 11), primaryRange(&s, v)[0]);
}

fn command(s: *Server, view_id: protocol.view.ViewId, comptime fmt: []const u8, args: anytype) !void {
    const line = try std.fmt.allocPrint(t.allocator, ":" ++ fmt ++ "<ret>", args);
    defer t.allocator.free(line);
    try sendKeys(s, view_id, line);
}

test "hidden buffers: :e leaves an unsaved buffer open, :b and the picker come back to it" {
    var d: Tmp = try .init();
    defer d.deinit();
    const a = try d.path("a.txt");
    defer t.allocator.free(a);
    const b = try d.path("b.txt");
    defer t.allocator.free(b);
    try writeFile(a, "alpha\nbeta\n");
    try writeFile(b, "bravo\n");
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attach(&s, a);
    const doc_a = s.viewDocument(v).?;
    try sendKeys(&s, v, "jiX<esc>");
    try command(&s, v, "e {s}", .{b});
    const doc_b = s.viewDocument(v).?;
    try t.expect(doc_a != doc_b);
    try docText(&s, doc_a, "alpha\nXbeta\n");

    // Back by name: the cursor is where it was.
    try command(&s, v, "b a.t", .{});
    try t.expectEqual(doc_a, s.viewDocument(v).?);
    try t.expectEqual(@as(usize, 7), primaryRange(&s, v)[0]);
    try command(&s, v, "bn", .{});
    try t.expectEqual(doc_b, s.viewDocument(v).?);
    try command(&s, v, "bp", .{});
    try t.expectEqual(doc_a, s.viewDocument(v).?);

    // The picker lists the other buffer first.
    try sendKeys(&s, v, "<space>b");
    const p = &s.views.get(v).?.nav.picker.?;
    try t.expectEqualStrings("buffers", p.title);
    try t.expectEqual(doc_b, p.current().?.doc.?);
    try sendKeys(&s, v, "<ret>");
    try t.expectEqual(doc_b, s.viewDocument(v).?);

    // `a.txt` is also part of `ba.txt`'s name, but names it exactly.
    const ba = try d.path("ba.txt");
    defer t.allocator.free(ba);
    try writeFile(ba, "");
    try command(&s, v, "e {s}", .{ba});
    try command(&s, v, "b a.txt", .{});
    try t.expectEqual(doc_a, s.viewDocument(v).?);
    try command(&s, v, "b .txt", .{});
    try t.expectEqual(doc_a, s.viewDocument(v).?);
    try command(&s, v, "b {s}", .{b});
    try t.expectEqual(doc_b, s.viewDocument(v).?);
    try command(&s, v, "b nope", .{});
    try t.expectEqual(doc_b, s.viewDocument(v).?);
    try command(&s, v, "b 9999", .{});
    try t.expectEqual(doc_b, s.viewDocument(v).?);
}

test ":e! reverts, undoably; :bd closes a buffer; :wa and :qa" {
    var d: Tmp = try .init();
    defer d.deinit();
    const a = try d.path("a.txt");
    defer t.allocator.free(a);
    const b = try d.path("b.txt");
    defer t.allocator.free(b);
    try writeFile(a, "one\ntwo\n");
    try writeFile(b, "bee\n");
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attach(&s, a);
    const doc_a = s.viewDocument(v).?;
    try sendKeys(&s, v, "jA!<esc>");
    try command(&s, v, "e!", .{});
    try docText(&s, doc_a, "one\ntwo\n");
    try t.expect(!s.document(doc_a).?.isDirty());
    try sendKeys(&s, v, "u");
    try docText(&s, doc_a, "one\ntwo!\n");

    // :bd refuses unsaved changes, then closes and shows the other buffer.
    try command(&s, v, "e {s}", .{b});
    const doc_b = s.viewDocument(v).?;
    try command(&s, v, "b a.txt", .{});
    try command(&s, v, "bd", .{});
    try t.expectEqual(doc_a, s.viewDocument(v).?);
    // :qa refuses while a.txt is unsaved; :wa writes it.
    try command(&s, v, "qa", .{});
    try t.expectEqual(1, s.activeViewCount());
    try command(&s, v, "wa", .{});
    try expectFile(a, "one\ntwo!\n");
    try command(&s, v, "bd", .{});
    try t.expectEqual(doc_b, s.viewDocument(v).?);
    try t.expect(s.document(doc_a) == null);
    // The last buffer gives way to a scratch buffer.
    try command(&s, v, "bd", .{});
    try t.expect(s.document(doc_b) == null);
    try t.expect(s.document(s.viewDocument(v).?) != null);
    try command(&s, v, "qa", .{});
    try t.expectEqual(0, s.activeViewCount());
}

/// Types `keys` and returns the text of every `set_clipboard` the server replied with,
/// joined by `|`.
fn clipboardReplies(s: *Server, view_id: protocol.view.ViewId, keys: []const u8) ![]u8 {
    const events = try input.parseKeyNotation(t.allocator, keys);
    defer t.allocator.free(events);
    var out: std.ArrayList(u8) = .empty;
    for (events, 1..) |ev, seq| {
        var o = s.handle(.{ .input = .{ .view_id = view_id, .seq = seq, .event = .{ .key = ev } } });
        defer o.deinit();
        for (o.direct_replies.items) |r| if (r == .set_clipboard) {
            if (out.items.len > 0) try out.append(t.allocator, '|');
            try out.appendSlice(t.allocator, r.set_clipboard.text);
        };
    }
    return out.toOwnedSlice(t.allocator);
}

test "a plugin's reconnect goes to the client of the view" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attachScratch(&s, "x");
    var o: Outcome = .init(t.allocator);
    defer o.deinit();
    try s.reconnectView(&o, v, &.{ "docker", "exec", "-i", "c1", "pb", "proxy" }, "/w/a.zig");
    try t.expectEqual(1, o.broadcasts.items.len);
    try t.expectEqual(v, o.broadcasts.items[0].view_id);
    const r = o.broadcasts.items[0].msg.reconnect;
    try t.expectEqualStrings("docker", r.command[0]);
    try t.expectEqualStrings("/w/a.zig", r.document.?);

    // Unsaved changes would stay behind in this server, so the client stays too.
    try sendKeys(&s, v, "iy<esc>");
    var o2: Outcome = .init(t.allocator);
    defer o2.deinit();
    try t.expectError(error.Unsaved, s.reconnectView(&o2, v, &.{"docker"}, null));
    try t.expectEqual(0, o2.broadcasts.items.len);
}

test "a yank into + or * is sent to the client for the system clipboard" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attachScratch(&s, "one two\nthree");
    // An ordinary yank stays in the editor.
    const plain = try clipboardReplies(&s, v, "wy");
    defer t.allocator.free(plain);
    try t.expectEqualStrings("", plain);
    const plus = try clipboardReplies(&s, v, "\"+y");
    defer t.allocator.free(plus);
    try t.expectEqualStrings("one ", plus);
    // Helix `space y`, with two selections: one per line.
    const both = try clipboardReplies(&s, v, "%s[a-z]+e<ret><space>y");
    defer t.allocator.free(both);
    try t.expectEqualStrings("one\nthree", both);

    s.config.clipboard = .none;
    const none = try clipboardReplies(&s, v, "\"+y");
    defer t.allocator.free(none);
    try t.expectEqualStrings("", none);
}

test "vim: space opens the same menu as Helix" {
    var d: Tmp = try .init();
    defer d.deinit();
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.setWorkspaceRoot(d.root);
    s.config.dialect = .vim;
    const v = try attachScratch(&s, "one two\nthree");
    // `space y` is `"+y`: it waits for a motion, and keeps a count.
    const word = try clipboardReplies(&s, v, "<space>yiw");
    defer t.allocator.free(word);
    try t.expectEqualStrings("one", word);
    const lines = try clipboardReplies(&s, v, "2<space>yy");
    defer t.allocator.free(lines);
    try t.expectEqualStrings("one two\nthree", lines);
    // In visual mode it yanks the selection and leaves visual mode.
    const sel = try clipboardReplies(&s, v, "wv$<space>y");
    defer t.allocator.free(sel);
    try t.expectEqualStrings("two", sel);
    try t.expectEqual(.normal, mode(&s, v));
    // `space P` pastes the clipboard before the cursor.
    s.config.clipboard_provider = .{ .name = "fake", .copy = &.{"true"}, .paste = &.{ "printf", "%s", "X" } };
    try sendKeys(&s, v, "gg<space>P");
    try expectText(&s, v, "Xone two\nthree");
    // `space f` opens the file picker; a key the menu lacks does nothing.
    try sendKeys(&s, v, "<space>f");
    try t.expectEqualStrings("files", s.views.get(v).?.nav.picker.?.title);
    try sendKeys(&s, v, "<esc>");
    try t.expectEqual(null, s.views.get(v).?.nav.picker);
    try sendKeys(&s, v, "<space>z");
    try t.expectEqual(null, s.views.get(v).?.nav.picker);
    try expectText(&s, v, "Xone two\nthree");
    // In visual mode `space P` / `space p` paste before / after the selection.
    try sendKeys(&s, v, "gg0v$<space>P");
    try expectText(&s, v, "XXone two\nthree");
    try sendKeys(&s, v, "<esc>gg0v$<space>p");
    try expectText(&s, v, "XXone twoX\nthree");
    // `.` repeats the paste as the last change.
    try sendKeys(&s, v, "<esc>.");
    try expectText(&s, v, "XXone twoXX\nthree");
}

test "key hints list the space menu in the modal dialects, unless turned off" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attachScratch(&s, "x");
    try t.expectEqual(null, viewOf(&s, v).key_hints);
    for ([_][]const u8{ ":dialect helix<ret>", ":dialect vim<ret>", ":dialect kakoune<ret>" }) |switch_dialect| {
        try sendKeys(&s, v, switch_dialect);
        try sendKeys(&s, v, "<space>");
        var o: Outcome = .init(t.allocator);
        defer o.deinit();
        const hints = s.fullViewDiff(o.arena(), v).?.key_hints.?;
        try t.expectEqualStrings("space", hints.title);
        try t.expectEqualStrings("f", hints.hints[0].key);
        try t.expectEqualStrings("file picker", hints.hints[0].label);
        try sendKeys(&s, v, "<esc>");
        try t.expectEqual(null, viewOf(&s, v).key_hints);
    }
    s.config.key_hints = false;
    try sendKeys(&s, v, "<space>");
    try t.expectEqual(null, viewOf(&s, v).key_hints);
}

test "key hints put keymap bindings under a prefix before the space menu" {
    const config = @import("config.zig");
    var why: []const u8 = "";
    var cfg = try config.eval(t.allocator,
        \\return { keymap = { vim = { normal = {
        \\  ['<space>w'] = 'write', ['<space>f'] = 'buffers', ['<space>gg'] = 'quit',
        \\} } } }
    , &why);
    defer cfg.deinit();
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.dialect = .vim;
    s.config.keymap = cfg.keymap;
    cfg.keymap = .{};
    const v = try attachScratch(&s, "x");
    try sendKeys(&s, v, "<space>");
    var o: Outcome = .init(t.allocator);
    defer o.deinit();
    const hints = s.fullViewDiff(o.arena(), v).?.key_hints.?;
    try t.expectEqualStrings("space", hints.title);
    try t.expectEqualStrings("f", hints.hints[0].key);
    try t.expectEqualStrings("buffers", hints.hints[0].label);
    try t.expectEqualStrings("g", hints.hints[1].key);
    try t.expectEqualStrings("+more", hints.hints[1].label);
    try t.expectEqualStrings("w", hints.hints[2].key);
    try t.expectEqualStrings("write", hints.hints[2].label);
    // The space menu fills in the keys the keymap leaves free; `f` is the keymap's.
    for (hints.hints[3..]) |h| try t.expect(!std.mem.eql(u8, h.key, "f"));
    try t.expectEqualStrings("b", hints.hints[3].key);

    // A key the keymap does not bind goes on to the space menu.
    try sendKeys(&s, v, "b");
    try t.expect(s.views.get(v).?.nav.picker != null);
}

test "a plugin mode sits on normal mode, takes the editing keys and marks its section" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.dialect = .vim;
    try t.expectEqual(null, s.plugin_keys.addMode("nb", .{ .name = "cell", .label = "CELL", .section = "# %%" }));
    try t.expectEqual(null, s.plugin_keys.addKeymap("nb", .{
        .files = .{ .line_prefix = "# %%" },
        .bindings = &.{
            .{ .keys = "<esc>", .mode = "cell" },
            .{ .keys = "<space>f", .command = "buffers", .label = "cells" },
            .{ .keys = "<space>r", .command = "buffers", .label = "run" },
        },
    }));
    try t.expectEqual(null, s.plugin_keys.addKeymap("nb", .{ .mode = "insert", .bindings = &.{.{ .keys = "<S-ret>", .mode = "cell" }} }));
    try t.expectEqual(null, s.plugin_keys.addKeymap("nb", .{ .mode = "cell", .bindings = &.{
        .{ .keys = "<ret>", .mode = "normal" },
        .{ .keys = "e", .mode = "insert" },
        .{ .keys = "z", .send = "u" },
        .{ .keys = "dd", .command = "s/one/two/", .label = "change" },
    } }));

    const v = try attachScratch(&s, "# %%\none\n\n# %%\nlast\n");
    // One Escape ends insert mode, the next enters the plugin's.
    try sendKeys(&s, v, "ji<esc>");
    try t.expectEqual(null, viewOf(&s, v).mode_label);
    try sendKeys(&s, v, "<esc>");
    var o: Outcome = .init(t.allocator);
    defer o.deinit();
    const diff = s.fullViewDiff(o.arena(), v).?;
    try t.expectEqualStrings("CELL", diff.mode_label.?);
    try t.expectEqual(protocol.view.LineRange{ .start = 0, .end = 1 }, diff.section.?);
    // Unbound keys and a sequence left unfinished do not edit; `send` does.
    try sendKeys(&s, v, "xDdx<esc>");
    try expectText(&s, v, "# %%\none\n\n# %%\nlast\n");
    try sendKeys(&s, v, "d");
    try t.expectEqualStrings("change", s.fullViewDiff(o.arena(), v).?.key_hints.?.hints[0].label);
    try sendKeys(&s, v, "d");
    try expectText(&s, v, "# %%\ntwo\n\n# %%\nlast\n");
    try sendKeys(&s, v, "z");
    try expectText(&s, v, "# %%\none\n\n# %%\nlast\n");
    // The space menu is the editor's, with the plugin's entries over it.
    try sendKeys(&s, v, "<space>");
    const hints = s.fullViewDiff(o.arena(), v).?.key_hints.?.hints;
    try t.expectEqualStrings("cells", hints[0].label);
    try t.expectEqualStrings("run", hints[1].label);
    try t.expectEqualStrings("buffer picker", hints[2].label);
    try sendKeys(&s, v, "<esc>");

    try sendKeys(&s, v, "e<S-ret>");
    try t.expect(viewOf(&s, v).mode_label != null);
    try sendKeys(&s, v, "eX<esc>");
    try t.expectEqual(null, viewOf(&s, v).mode_label);
    try sendKeys(&s, v, "<esc><ret>x");
    try expectText(&s, v, "# %%\none\n\n# %%\nlast\n");

    // A buffer without cells has none of this.
    try sendKeys(&s, v, ":%s/# %%/x/<ret><esc>");
    try t.expectEqual(null, viewOf(&s, v).mode_label);
}

test "a plugin mode under emacs takes the plain keys, and leaving it types again" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.dialect = .emacs;
    try t.expectEqual(null, s.plugin_keys.addMode("nb", .{ .name = "cell", .label = "CELL" }));
    try t.expectEqual(null, s.plugin_keys.addKeymap("nb", .{ .mode = "insert", .bindings = &.{.{ .keys = "<S-ret>", .mode = "cell" }} }));
    try t.expectEqual(null, s.plugin_keys.addKeymap("nb", .{ .mode = "cell", .bindings = &.{
        .{ .keys = "e", .mode = "insert" },
        .{ .keys = "z", .send = "u" },
    } }));
    const v = try attachScratch(&s, "x");
    try sendKeys(&s, v, "ab<S-ret>q w");
    try t.expectEqual(true, viewOf(&s, v).mode_label != null);
    try expectText(&s, v, "abx");
    try sendKeys(&s, v, "z");
    try expectText(&s, v, "x");
    try sendKeys(&s, v, ":");
    try t.expect(s.views.get(v).?.prompt != null);
    try sendKeys(&s, v, "<C-g>eq w");
    try expectText(&s, v, "q wx");
}

test "key hints see the menu through a multi-key prefix ending in space" {
    const config = @import("config.zig");
    var why: []const u8 = "";
    var cfg = try config.eval(t.allocator,
        \\return { keymap = { vim = { normal = {
        \\  ['<C-x><space>w'] = 'write',
        \\} } } }
    , &why);
    defer cfg.deinit();
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.dialect = .vim;
    s.config.keymap = cfg.keymap;
    cfg.keymap = .{};
    const v = try attachScratch(&s, "x");
    try sendKeys(&s, v, "<C-x><space>");
    var o: Outcome = .init(t.allocator);
    defer o.deinit();
    const hints = s.fullViewDiff(o.arena(), v).?.key_hints.?;
    try t.expectEqualStrings("<C-x> space", hints.title);
    try t.expectEqualStrings("w", hints.hints[0].key);
    try t.expectEqualStrings("write", hints.hints[0].label);
    try t.expectEqualStrings("f", hints.hints[1].key);
    try t.expectEqualStrings("file picker", hints.hints[1].label);
    try t.expectEqualStrings("b", hints.hints[2].key);
}

test "key hints leave the space menu out when a keymap prefix opens a prompt" {
    const config = @import("config.zig");
    var why: []const u8 = "";
    var cfg = try config.eval(t.allocator,
        \\return { keymap = { vim = { normal = {
        \\  [':<space>w'] = 'write', ['/<space>w'] = 'write',
        \\} } } }
    , &why);
    defer cfg.deinit();
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.dialect = .vim;
    s.config.keymap = cfg.keymap;
    cfg.keymap = .{};
    const v = try attachScratch(&s, "x");
    try sendKeys(&s, v, ":<space>");
    var o: Outcome = .init(t.allocator);
    defer o.deinit();
    const hints = s.fullViewDiff(o.arena(), v).?.key_hints.?;
    try t.expectEqualStrings(": space", hints.title);
    try t.expectEqual(@as(usize, 1), hints.hints.len);
    try t.expectEqualStrings("w", hints.hints[0].key);
    try t.expectEqualStrings("write", hints.hints[0].label);
    try sendKeys(&s, v, "z");
    var o2: Outcome = .init(t.allocator);
    defer o2.deinit();
    try t.expectEqualStrings(" z", s.fullViewDiff(o2.arena(), v).?.prompt.?.input);

    const v2 = try attachScratch(&s, "x");
    try sendKeys(&s, v2, "/<space>");
    const slash_hints = s.fullViewDiff(o.arena(), v2).?.key_hints.?;
    try t.expectEqualStrings("/ space", slash_hints.title);
    try t.expectEqual(@as(usize, 1), slash_hints.hints.len);
    try t.expectEqualStrings("w", slash_hints.hints[0].key);
}

test "a paste from + takes the system clipboard when there is a clipboard command" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.clipboard_provider = .{ .name = "fake", .copy = &.{"true"}, .paste = &.{ "printf", "%s", "from system" } };
    const v = try attachScratch(&s, "x\n");
    try sendKeys(&s, v, "<space>p");
    try expectText(&s, v, "xfrom system\n");
    // A failing command leaves the register as it was.
    s.config.clipboard_provider = .{ .name = "broken", .copy = &.{"true"}, .paste = &.{"false"} };
    try sendKeys(&s, v, "\"+P");
    try expectText(&s, v, "xfrom systemfrom system\n");
}

test "a view attached beside another starts on its buffer and cursor" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    _ = s.openScratchDocument("first");
    const second = s.openScratchDocument("a\nb\nc\nd");
    const v = try attach(&s, null);
    s.views.get(v).?.document_id = second;
    try sendKeys(&s, v, "jj");
    var o = s.handle(.{ .attach_view = .{ .document = null, .size = .{ .width = 30, .height = 8 }, .beside = v } });
    defer o.deinit();
    const beside = o.attached_view.?;
    try t.expectEqual(second, s.viewDocument(beside).?);
    var o2: Outcome = .init(t.allocator);
    defer o2.deinit();
    try t.expectEqual(2, s.activeViewSnapshot(o2.arena(), beside).?.line);
}

test "scrolling an empty popup in a float leaves it at the top" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attachScratch(&s, "hello");
    {
        var o: Outcome = .init(t.allocator);
        defer o.deinit();
        try t.expect(s.showPopupForView(&o, v, null, &.{}));
    }
    var o = s.handle(.{ .attach_view = .{ .document = null, .size = .{ .width = 30, .height = 8 }, .float_of = v } });
    defer o.deinit();
    const float = o.attached_view.?;
    try sendKeys(&s, float, "j");
    try t.expectEqual(0, s.floats.get(float).?.scroll);
}

/// The image `o` sends to `to`: null when it sends none, `.{}` when it takes it away.
fn imageSentTo(o: *const Outcome, to: protocol.view.ViewId) ??protocol.view.ImageView {
    for (o.broadcasts.items) |b| if (b.view_id == to and b.msg == .image) return b.msg.image.image;
    return null;
}

const test_png = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAAB";

test "an image nobody claimed is drawn beside the view, and goes when closed" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attachScratch(&s, "hello");
    var o: Outcome = .init(t.allocator);
    defer o.deinit();
    try t.expect(s.showImageForView(&o, "p", v, test_png, 40));
    try t.expectEqual(@as(u8, 40), imageSentTo(&o, v).?.?.width_percent);
    try t.expectEqual(0, o.jobs.items.len);
    var o2: Outcome = .init(t.allocator);
    defer o2.deinit();
    try t.expect(s.showImageForView(&o2, "p", v, null, 0));
    try t.expectEqual(@as(?protocol.view.ImageView, null), imageSentTo(&o2, v).?);
    try t.expectEqual(null, s.views.get(v).?.image);
}

test "a claimed image waits for its window, which takes it from the view and closes it" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.claimSurface("rex", .image);
    const v = try attachScratch(&s, "hello");
    var o: Outcome = .init(t.allocator);
    defer o.deinit();
    try t.expect(s.showImageForView(&o, "typst", v, test_png, 40));
    // The plugin is asked for a window; the view draws nothing meanwhile.
    try t.expectEqual(null, imageSentTo(&o, v));
    const ask = o.jobs.items[0].plugin.kind.surface_open;
    try t.expectEqual(server_.Surface.image, ask.surface);
    try t.expectEqual(@as(u8, 40), ask.width_percent);
    try t.expect(s.surfaceWaiting(v, ask.token));

    // None came in time: the view draws it, until a window attaches after all.
    var o2: Outcome = .init(t.allocator);
    defer o2.deinit();
    s.declineSurface(&o2, v, ask.token);
    try t.expect(imageSentTo(&o2, v).? != null);
    var o3 = s.handle(.{ .attach_view = .{ .document = null, .size = .{ .width = 30, .height = 8 }, .image_of = v } });
    defer o3.deinit();
    const window = o3.attached_view.?;
    try t.expectEqual(@as(?protocol.view.ImageView, null), imageSentTo(&o3, v).?);
    try t.expectEqual(@as(u8, 100), imageSentTo(&o3, window).?.?.width_percent);

    // A new image goes to the window alone; so does one after a resize.
    var o4: Outcome = .init(t.allocator);
    defer o4.deinit();
    try t.expect(s.showImageForView(&o4, "typst", v, test_png, 40));
    try t.expectEqual(null, imageSentTo(&o4, v));
    try t.expect(imageSentTo(&o4, window).? != null);
    var o5 = s.handle(.{ .resize = .{ .view_id = window, .size = .{ .width = 50, .height = 20 } } });
    defer o5.deinit();
    try t.expect(imageSentTo(&o5, window).? != null);

    // Closing the window closes the image, and the plugin that showed it hears of it.
    var o6 = s.handle(.{ .detach_view = .{ .view_id = window } });
    defer o6.deinit();
    try t.expectEqual(null, s.views.get(v).?.image);
    try t.expectEqualStrings("typst", o6.jobs.items[0].plugin.kind.image_closed.plugin_id);
}

test "an image's window goes with the image, and with the view" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.claimSurface("rex", .image);
    const v = try attachScratch(&s, "hello");
    // No image: the window is sent away at once.
    var none = s.handle(.{ .attach_view = .{ .document = null, .size = .{ .width = 30, .height = 8 }, .image_of = v } });
    defer none.deinit();
    try t.expect(none.direct_replies.items[1] == .view_detached);

    var o: Outcome = .init(t.allocator);
    defer o.deinit();
    try t.expect(s.showImageForView(&o, "typst", v, test_png, 50));
    var o2 = s.handle(.{ .attach_view = .{ .document = null, .size = .{ .width = 30, .height = 8 }, .image_of = v } });
    defer o2.deinit();
    const window = o2.attached_view.?;
    var o3: Outcome = .init(t.allocator);
    defer o3.deinit();
    try t.expect(s.showImageForView(&o3, "typst", v, null, 0));
    try t.expect(o3.broadcasts.items[0].view_id == window and o3.broadcasts.items[0].msg == .view_detached);
    try t.expectEqual(0, s.image_windows.count());

    var o4: Outcome = .init(t.allocator);
    defer o4.deinit();
    try t.expect(s.showImageForView(&o4, "typst", v, test_png, 50));
    var o5 = s.handle(.{ .attach_view = .{ .document = null, .size = .{ .width = 30, .height = 8 }, .image_of = v } });
    defer o5.deinit();
    const window2 = o5.attached_view.?;
    var o6 = s.handle(.{ .detach_view = .{ .view_id = v } });
    defer o6.deinit();
    try t.expect(o6.broadcasts.items[0].view_id == window2 and o6.broadcasts.items[0].msg == .view_detached);
    try t.expectEqual(0, s.image_windows.count());
}

test "a virtual buffer opened with split uses Surface.split when claimed and falls back on decline" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attachScratch(&s, "source\n");
    const src_doc = s.viewDocument(v).?;
    s.claimSurface("rex", .split);

    var o: Outcome = .init(t.allocator);
    defer o.deinit();
    const vdoc = switch (s.openVirtualBufferWith(&o, v, "*preview*", "Page 1", .{
        .read_only = true,
        .split = true,
        .width_percent = 45,
        .focus = false,
        .owner_plugin = "typst-preview",
    })) {
        .ok => |id| id,
        else => return error.TestUnexpectedResult,
    };
    // Original view stays on its source document; a split surface_open job is emitted for rex.
    try t.expectEqual(src_doc, s.viewDocument(v).?);
    try t.expectEqual(@as(usize, 1), o.jobs.items.len);
    const ask = o.jobs.items[0].plugin.kind.surface_open;
    try t.expectEqual(@import("server.zig").Surface.split, ask.surface);
    try t.expectEqualStrings("rex", ask.plugin_id);
    try t.expectEqual(vdoc, ask.document_id.?);
    try t.expectEqual(@as(u8, 45), ask.width_percent);
    try t.expect(!ask.focus);
    try t.expect(s.surfaceWaiting(v, ask.token));

    // When a split client attaches to `vdoc`, the pending split clears and both views coexist.
    var o2 = s.handle(.{ .attach_view = .{ .document = null, .document_id = vdoc, .size = .{ .width = 40, .height = 10 } } });
    defer o2.deinit();
    const split_v = o2.attached_view.?;
    try t.expectEqual(vdoc, s.viewDocument(split_v).?);
    try t.expectEqual(src_doc, s.viewDocument(v).?);
    try t.expect(!s.surfaceWaiting(v, ask.token));

    // Only the owning plugin may update or close a virtual buffer; another plugin cannot
    // overwrite or close it, nor can a plugin modify or close a user's scratch buffer.
    var o_cur: Outcome = .init(t.allocator);
    defer o_cur.deinit();
    try t.expectEqual(Server.VirtualBufferResult.invalid_document, s.openVirtualBufferWith(&o_cur, null, "*preview*", "hijack", .{ .document_id = vdoc, .owner_plugin = "other-plugin" }));
    try t.expectEqual(Server.VirtualBufferResult.invalid_document, s.openVirtualBufferWith(&o_cur, null, "*scratch*", "hijack", .{ .document_id = src_doc, .owner_plugin = "typst-preview" }));
    try t.expect(!s.closeVirtualBuffer(&o_cur, vdoc, "other-plugin"));
    try t.expect(!s.closeVirtualBuffer(&o_cur, src_doc, "typst-preview"));

    // Updating the virtual buffer's text leaves it clean (not dirty) and moves cursor by
    // document_id, positioning the target line at the top of the viewport.
    try t.expectEqual(@as(Server.VirtualBufferResult, .{ .ok = vdoc }), s.openVirtualBufferWith(&o_cur, null, "*preview*", "Page 1\nPage 2", .{ .document_id = vdoc, .owner_plugin = "typst-preview" }));
    try t.expect(!s.activeViewSnapshot(o_cur.arena(), split_v).?.dirty);
    try t.expect(s.setCursorForView(&o_cur, null, vdoc, 1, 0));
    try t.expectEqual(@as(u32, 1), s.activeViewSnapshot(o_cur.arena(), split_v).?.line);
    try t.expectEqual(@as(u32, 1), s.views.get(split_v).?.scroll.top_line);
    try t.expectEqual(@as(u32, 0), s.activeViewSnapshot(o_cur.arena(), v).?.line);

    // Updating an existing unshown virtual buffer with `split = true` and an unknown
    // `view_id` returns `.no_view` without mutating the document or emitting diffs.
    var o_noview: Outcome = .init(t.allocator);
    defer o_noview.deinit();
    const vdoc_unshown = switch (s.openVirtualBufferWith(&o_noview, v, "*unshown*", "orig", .{
        .read_only = true,
        .split = true,
        .owner_plugin = "typst-preview",
    })) {
        .ok => |id| id,
        else => return error.TestUnexpectedResult,
    };
    o_noview.broadcasts.clearRetainingCapacity();
    try t.expectEqual(Server.VirtualBufferResult.no_view, s.openVirtualBufferWith(&o_noview, @fromBackingInt(999999), "*unshown*", "changed", .{
        .split = true,
        .document_id = vdoc_unshown,
        .owner_plugin = "typst-preview",
    }));
    try t.expectEqualStrings("orig", s.documentText(o_noview.arena(), vdoc_unshown, null, null).?);
    try t.expectEqual(@as(usize, 0), o_noview.broadcasts.items.len);
    try t.expect(s.closeVirtualBuffer(&o_noview, vdoc_unshown, "typst-preview"));

    // Detaching the last view showing a plugin-owned virtual buffer removes it and notifies the plugin.
    var o_det = s.handle(.{ .detach_view = .{ .view_id = split_v } });
    defer o_det.deinit();
    try t.expect(!s.documents.contains(vdoc));
    try t.expectEqual(@as(usize, 1), o_det.jobs.items.len);
    const closed_ev = o_det.jobs.items[0].plugin.kind.virtual_buffer_closed;
    try t.expectEqualStrings("typst-preview", closed_ev.plugin_id);
    try t.expectEqual(vdoc, closed_ev.document_id);

    // Explicit closeVirtualBuffer detaches a dedicated split pane without emitting virtual_buffer_closed.
    var o_reopen: Outcome = .init(t.allocator);
    defer o_reopen.deinit();
    const vdoc_ex = switch (s.openVirtualBufferWith(&o_reopen, v, "*preview*", "Page 1", .{
        .read_only = true,
        .split = true,
        .owner_plugin = "typst-preview",
    })) {
        .ok => |id| id,
        else => return error.TestUnexpectedResult,
    };
    var o_att = s.handle(.{ .attach_view = .{ .document = null, .document_id = vdoc_ex, .size = .{ .width = 40, .height = 10 } } });
    defer o_att.deinit();
    const split_v2 = o_att.attached_view.?;
    // A non-dedicated extra view opened on the same virtual buffer (e.g. `pb --beside`)
    // also has empty MRU history, so closing the virtual buffer must switch it to another
    // buffer rather than detaching it.
    var o_beside = s.handle(.{ .attach_view = .{ .document = null, .beside = split_v2, .size = .{ .width = 40, .height = 10 } } });
    defer o_beside.deinit();
    const beside_v = o_beside.attached_view.?;
    try t.expectEqual(vdoc_ex, s.viewDocument(beside_v).?);

    var o_close: Outcome = .init(t.allocator);
    defer o_close.deinit();
    try t.expect(!s.closeVirtualBuffer(&o_close, vdoc_ex, "other-plugin"));
    try t.expect(s.closeVirtualBuffer(&o_close, vdoc_ex, "typst-preview"));
    try t.expect(!s.documents.contains(vdoc_ex));
    try t.expect(s.views.get(split_v2) == null);
    try t.expect(s.views.get(beside_v) != null);
    try t.expectEqual(src_doc, s.viewDocument(beside_v).?);
    try t.expectEqual(@as(usize, 0), o_close.jobs.items.len);
    var saw_detached = false;
    var beside_detached = false;
    for (o_close.broadcasts.items) |b| {
        if (b.view_id == split_v2 and b.msg == .view_detached) saw_detached = true;
        if (b.view_id == beside_v and b.msg == .view_detached) beside_detached = true;
    }
    try t.expect(saw_detached);
    try t.expect(!beside_detached);
    var o_det_beside = s.handle(.{ .detach_view = .{ .view_id = beside_v } });
    defer o_det_beside.deinit();

    // When a split request is declined, the original view falls back to showing the buffer,
    // and closing it returns the view to its previous buffer.
    var o3: Outcome = .init(t.allocator);
    defer o3.deinit();
    const vdoc2 = switch (s.openVirtualBufferWith(&o3, v, "*preview2*", "Page 1", .{
        .read_only = true,
        .split = true,
    })) {
        .ok => |id| id,
        else => return error.TestUnexpectedResult,
    };
    const token2 = o3.jobs.items[0].plugin.kind.surface_open.token;
    var o4: Outcome = .init(t.allocator);
    defer o4.deinit();
    s.declineSurface(&o4, v, token2);
    try t.expectEqual(vdoc2, s.viewDocument(v).?);
    try t.expect(!s.surfaceWaiting(v, token2));

    var o5: Outcome = .init(t.allocator);
    defer o5.deinit();
    try t.expect(s.closeVirtualBuffer(&o5, vdoc2, null));
    try t.expect(!s.documents.contains(vdoc2));
    try t.expectEqual(src_doc, s.viewDocument(v).?);
}

test "pending split virtual buffer is cleaned up on view switch, detach, and buffer delete" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attachScratch(&s, "source\n");
    const other_doc = s.openScratchDocument("other\n");
    s.claimSurface("rex", .split);

    // 1. Switching buffers while a split is pending cancels the pending split, cleans up
    //    the orphaned virtual buffer, and prevents a later declineSurface from clobbering `v`.
    var o1: Outcome = .init(t.allocator);
    defer o1.deinit();
    const vdoc1 = switch (s.openVirtualBufferWith(&o1, v, "*p1*", "Page 1", .{
        .read_only = true,
        .split = true,
        .owner_plugin = "typst-preview",
    })) {
        .ok => |id| id,
        else => return error.TestUnexpectedResult,
    };
    const tok1 = o1.jobs.items[0].plugin.kind.surface_open.token;
    try t.expect(s.surfaceWaiting(v, tok1));

    var o_sw = try runCommand(&s, v, "bn");
    defer o_sw.deinit();
    try t.expectEqual(other_doc, s.viewDocument(v).?);
    try t.expect(!s.surfaceWaiting(v, tok1));
    try t.expect(!s.documents.contains(vdoc1));
    try t.expectEqual(@as(usize, 1), o_sw.jobs.items.len);
    try t.expectEqual(vdoc1, o_sw.jobs.items[0].plugin.kind.virtual_buffer_closed.document_id);

    var o_dec: Outcome = .init(t.allocator);
    defer o_dec.deinit();
    s.declineSurface(&o_dec, v, tok1);
    try t.expectEqual(other_doc, s.viewDocument(v).?);

    // 2. Detaching a view while a split is pending cleans up the orphaned virtual buffer.
    const v_det = try attachScratch(&s, "temp\n");
    var o2: Outcome = .init(t.allocator);
    defer o2.deinit();
    const vdoc2 = switch (s.openVirtualBufferWith(&o2, v_det, "*p2*", "Page 1", .{
        .read_only = true,
        .split = true,
        .owner_plugin = "typst-preview",
    })) {
        .ok => |id| id,
        else => return error.TestUnexpectedResult,
    };
    var o_det = s.handle(.{ .detach_view = .{ .view_id = v_det } });
    defer o_det.deinit();
    try t.expect(!s.documents.contains(vdoc2));
    try t.expectEqual(@as(usize, 1), o_det.jobs.items.len);
    try t.expectEqual(vdoc2, o_det.jobs.items[0].plugin.kind.virtual_buffer_closed.document_id);

    // 3. Deleting a virtual buffer via `:bd` clears any pending_split referencing it.
    var o3: Outcome = .init(t.allocator);
    defer o3.deinit();
    const vdoc3 = switch (s.openVirtualBufferWith(&o3, v, "*p3*", "Page 1", .{
        .read_only = true,
        .split = true,
        .owner_plugin = "typst-preview",
    })) {
        .ok => |id| id,
        else => return error.TestUnexpectedResult,
    };
    const tok3 = o3.jobs.items[0].plugin.kind.surface_open.token;
    const v_other = try attachScratch(&s, "extra\n");
    s.views.get(v_other).?.pending_split = .{ .token = tok3 + 1, .doc_id = vdoc3 };
    // Attach a dedicated split view to vdoc3 and run `:bd!` on it: it detaches the
    // dedicated split pane, removes the virtual buffer, clears pending_split, and notifies
    // the owning plugin once.
    var o_att = s.handle(.{ .attach_view = .{ .document = null, .document_id = vdoc3, .size = .{ .width = 40, .height = 10 } } });
    defer o_att.deinit();
    const split_v = o_att.attached_view.?;
    var o_bd = try runCommand(&s, split_v, "bd!");
    defer o_bd.deinit();
    try t.expect(!s.documents.contains(vdoc3));
    try t.expect(s.views.get(split_v) == null);
    try t.expect(!s.surfaceWaiting(v_other, tok3 + 1));
    try t.expectEqual(@as(usize, 1), o_bd.jobs.items.len);
    try t.expectEqual(vdoc3, o_bd.jobs.items[0].plugin.kind.virtual_buffer_closed.document_id);
    var bd_detached = false;
    for (o_bd.direct_replies.items) |msg| {
        if (msg == .view_detached and msg.view_detached.view_id == split_v) bd_detached = true;
    }
    try t.expect(bd_detached);
}

test "switching away from a displayed plugin-owned virtual buffer cleans it up when unreferenced" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attachScratch(&s, "source\n");
    const src_doc = s.viewDocument(v).?;
    s.claimSurface("rex", .split);

    var o1: Outcome = .init(t.allocator);
    defer o1.deinit();
    const vdoc = switch (s.openVirtualBufferWith(&o1, v, "*preview*", "Page 1", .{
        .read_only = true,
        .split = true,
        .owner_plugin = "typst-preview",
    })) {
        .ok => |id| id,
        else => return error.TestUnexpectedResult,
    };

    var o_att = s.handle(.{ .attach_view = .{ .document = null, .document_id = vdoc, .size = .{ .width = 40, .height = 10 } } });
    defer o_att.deinit();
    const split_v = o_att.attached_view.?;

    var o_beside = s.handle(.{ .attach_view = .{ .document = null, .beside = split_v, .size = .{ .width = 40, .height = 10 } } });
    defer o_beside.deinit();
    const beside_v = o_beside.attached_view.?;
    try t.expectEqual(vdoc, s.viewDocument(split_v).?);
    try t.expectEqual(vdoc, s.viewDocument(beside_v).?);

    // Switching one of two views away keeps the virtual buffer alive.
    var o_sw1 = try runCommand(&s, beside_v, "bn");
    defer o_sw1.deinit();
    try t.expectEqual(src_doc, s.viewDocument(beside_v).?);
    try t.expect(s.documents.contains(vdoc));
    try t.expectEqual(@as(usize, 0), o_sw1.jobs.items.len);

    // Switching the last view away removes the virtual buffer and notifies the owning plugin.
    var o_sw2 = try runCommand(&s, split_v, "bn");
    defer o_sw2.deinit();
    try t.expectEqual(src_doc, s.viewDocument(split_v).?);
    try t.expect(!s.documents.contains(vdoc));
    try t.expectEqual(@as(usize, 1), o_sw2.jobs.items.len);
    const closed_ev = o_sw2.jobs.items[0].plugin.kind.virtual_buffer_closed;
    try t.expectEqualStrings("typst-preview", closed_ev.plugin_id);
    try t.expectEqual(vdoc, closed_ev.document_id);
}

test "switching away from a dirty editable plugin-owned virtual buffer keeps it alive" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attachScratch(&s, "source\n");
    const src_doc = s.viewDocument(v).?;

    var o1: Outcome = .init(t.allocator);
    defer o1.deinit();
    const vdoc = switch (s.openVirtualBufferWith(&o1, v, "*notes*", "hello", .{
        .read_only = false,
        .split = false,
        .owner_plugin = "notes",
    })) {
        .ok => |id| id,
        else => return error.TestUnexpectedResult,
    };
    try t.expectEqual(vdoc, s.viewDocument(v).?);

    // Edit the virtual buffer so it becomes dirty.
    try sendKeys(&s, v, "i!");
    var o_esc = s.handle(.{ .input = .{ .view_id = v, .seq = 3, .event = .{ .key = .{ .code = .escape, .modifiers = .{} } } } });
    defer o_esc.deinit();
    try t.expect(s.documents.get(vdoc).?.doc.isDirty());

    // Switching the only view away does not discard unsaved edits or notify the plugin.
    var o_sw = try runCommand(&s, v, "bn");
    defer o_sw.deinit();
    try t.expectEqual(src_doc, s.viewDocument(v).?);
    try t.expect(s.documents.contains(vdoc));
    try t.expectEqual(@as(usize, 0), o_sw.jobs.items.len);
}

test "claimed split virtual buffer preserves cursor set before the split view attaches" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attachScratch(&s, "source\n");
    s.claimSurface("rex", .split);

    // 1. Dedicated split attach path.
    var o1: Outcome = .init(t.allocator);
    defer o1.deinit();
    const vdoc = switch (s.openVirtualBufferWith(&o1, v, "*preview*", "Page 1\nPage 2\nPage 3", .{
        .read_only = true,
        .split = true,
        .owner_plugin = "typst-preview",
    })) {
        .ok => |id| id,
        else => return error.TestUnexpectedResult,
    };
    // Before `pb --document` attaches, `setCursorForView` records the target cursor on `pending_split`.
    var o_cur: Outcome = .init(t.allocator);
    defer o_cur.deinit();
    try t.expect(s.setCursorForView(&o_cur, null, vdoc, 2, 0));

    var o_att = s.handle(.{ .attach_view = .{ .document = null, .document_id = vdoc, .size = .{ .width = 40, .height = 10 } } });
    defer o_att.deinit();
    const split_v = o_att.attached_view.?;
    try t.expectEqual(vdoc, s.viewDocument(split_v).?);
    var saw_page_3 = false;
    for (o_att.direct_replies.items) |msg| {
        if (msg == .view_update) {
            const sels = msg.view_update.selections;
            if (sels.len > 0 and sels[0].cursor.line == 2 and msg.view_update.viewport.top_line == 2) {
                saw_page_3 = true;
            }
        }
    }
    try t.expect(saw_page_3);

    // 2. Declined split fallback path also preserves the pending cursor.
    var o2: Outcome = .init(t.allocator);
    defer o2.deinit();
    const vdoc2 = switch (s.openVirtualBufferWith(&o2, v, "*preview2*", "Page 1\nPage 2\nPage 3", .{
        .read_only = true,
        .split = true,
        .owner_plugin = "typst-preview",
    })) {
        .ok => |id| id,
        else => return error.TestUnexpectedResult,
    };
    const tok2 = o2.jobs.items[0].plugin.kind.surface_open.token;
    var o_cur2: Outcome = .init(t.allocator);
    defer o_cur2.deinit();
    try t.expect(s.setCursorForView(&o_cur2, null, vdoc2, 1, 0));

    var o_dec: Outcome = .init(t.allocator);
    defer o_dec.deinit();
    s.declineSurface(&o_dec, v, tok2);
    try t.expectEqual(vdoc2, s.viewDocument(v).?);
    var saw_page_2 = false;
    for (o_dec.broadcasts.items) |b| {
        if (b.view_id == v and b.msg == .view_update) {
            const sels = b.msg.view_update.selections;
            if (sels.len > 0 and sels[0].cursor.line == 1 and b.msg.view_update.viewport.top_line == 1) {
                saw_page_2 = true;
            }
        }
    }
    try t.expect(saw_page_2);
}

test "a popup replaced in a float starts from its top" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attachScratch(&s, "hello");
    {
        var o: Outcome = .init(t.allocator);
        defer o.deinit();
        try t.expect(s.showPopupForView(&o, v, null, &.{ "a", "b", "c" }));
    }
    var o = s.handle(.{ .attach_view = .{ .document = null, .size = .{ .width = 30, .height = 8 }, .float_of = v } });
    defer o.deinit();
    const float = o.attached_view.?;
    try sendKeys(&s, float, "jj");
    try t.expectEqual(2, s.floats.get(float).?.scroll);
    var o2: Outcome = .init(t.allocator);
    defer o2.deinit();
    try t.expect(s.showPopupForView(&o2, v, null, &.{"short"}));
    try t.expectEqual(0, s.floats.get(float).?.scroll);
}

test ":34 goes to the first non-blank of an absolute line, with relative numbers too" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.relative_line_numbers = true;
    const v = try attachScratch(&s, "a\nb\n  c\nd");
    try command(&s, v, "3", .{});
    try t.expectEqual(@as(usize, 6), primaryRange(&s, v)[0]);
    try command(&s, v, "$", .{});
    try t.expectEqual(@as(usize, 8), primaryRange(&s, v)[0]);
    // Past the end is the last line; 0 the first.
    try command(&s, v, "99", .{});
    try t.expectEqual(@as(usize, 8), primaryRange(&s, v)[0]);
    try command(&s, v, "0", .{});
    try t.expectEqual(@as(usize, 0), primaryRange(&s, v)[0]);
    // The jump list has where it came from.
    try sendKeys(&s, v, "<C-o>");
    try t.expectEqual(@as(usize, 8), primaryRange(&s, v)[0]);
}

test ":34 on a line of only blanks goes to its last blank, not the newline" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attachScratch(&s, "a\n   \nb");
    try command(&s, v, "dialect vim", .{});
    try command(&s, v, "2", .{});
    try t.expectEqual(@as(usize, 4), primaryRange(&s, v)[0]);
    try sendKeys(&s, v, "x");
    try expectText(&s, v, "a\n  \nb");
}

test ":row-down and :row-up move by the rows the view wraps a line into" {
    const config = @import("config.zig");
    var why: []const u8 = "";
    var cfg = try config.eval(t.allocator, "return { keymap = { vim = { normal = { j = 'row-down', k = 'row-up' }, select = { j = 'row-down' } } } }", &why);
    defer cfg.deinit();
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.keymap = cfg.keymap;
    cfg.keymap = .{};
    var text: [102]u8 = undefined;
    @memset(text[0..100], 'a');
    text[100..102].* = "\nb".*;
    const v = try attachScratch(&s, &text);
    try command(&s, v, "dialect vim", .{});
    // The view is 40 columns wide, less the gutter: `j` stays on the long line.
    try sendKeys(&s, v, "j");
    const row_width = primaryRange(&s, v)[0];
    try t.expect(row_width > 30 and row_width < 40);
    try command(&s, v, "row-down 2", .{});
    try t.expectEqual(@as(usize, 101), primaryRange(&s, v)[0]);
    try sendKeys(&s, v, "k");
    try t.expect(primaryRange(&s, v)[0] < 100);
    // A count goes to the dialect: `1j` moves by lines.
    try sendKeys(&s, v, "gg1j");
    try t.expectEqual(@as(usize, 101), primaryRange(&s, v)[0]);
    // Visual mode extends, by the binding as by `gj`.
    try sendKeys(&s, v, "ggvgj");
    try t.expectEqual([2]usize{ 0, row_width + 1 }, primaryRange(&s, v));
    try sendKeys(&s, v, "<esc>ggvj");
    try t.expectEqual([2]usize{ 0, row_width + 1 }, primaryRange(&s, v));
}

test ":e path:line opens the file at that line" {
    var d: Tmp = try .init();
    defer d.deinit();
    const a = try d.path("a.txt");
    defer t.allocator.free(a);
    try writeFile(a, "one\ntwo\nthree\n");
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attachScratch(&s, "");
    try command(&s, v, "e {s}:3:2", .{a});
    try expectText(&s, v, "one\ntwo\nthree\n");
    try t.expectEqual(@as(usize, 9), primaryRange(&s, v)[0]);
}

test "with editor.path_line off, :e path:line opens the path as typed" {
    var d: Tmp = try .init();
    defer d.deinit();
    const a = try d.path("a.txt");
    defer t.allocator.free(a);
    try writeFile(a, "one\ntwo\nthree\n");
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.path_line = false;
    const v = try attachScratch(&s, "");
    try command(&s, v, "e {s}:3", .{a});
    try expectText(&s, v, "");
    try statusIs(&s, v, "a.txt:3 [new file]");
}

/// The message of the error reply in `o`.
fn errorOf(o: *const Outcome) ![]const u8 {
    for (o.direct_replies.items) |r| if (r == .@"error") return r.@"error".message;
    return error.NoErrorReply;
}

fn expectError(o: *const Outcome, want: []const u8) !void {
    const got = try errorOf(o);
    if (std.mem.indexOf(u8, got, want) == null) {
        std.debug.print("error reply: {s}\n", .{got});
        return error.TestUnexpectedResult;
    }
}

test "saving a file without write permission says why, and the view marks it" {
    if (std.c.getuid() == 0) return error.SkipZigTest;
    var d: Tmp = try .init();
    defer d.deinit();
    const a = try d.path("ro.txt");
    defer t.allocator.free(a);
    try writeFile(a, "one\n");
    const file = try std.Io.Dir.cwd().openFile(t.io, a, .{});
    try file.setPermissions(t.io, .fromMode(0o444));
    file.close(t.io);
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attach(&s, a);
    try statusIs(&s, v, "ro.txt [readonly]: no write permission");
    try t.expect(viewOf(&s, v).read_only);
    // The first change warns; typing on is allowed.
    try sendKeys(&s, v, "ix");
    try statusIs(&s, v, "warning: changing ro.txt, which has no write permission");
    try sendKeys(&s, v, "<esc>");
    var o = try runCommand(&s, v, "w");
    defer o.deinit();
    try expectError(&o, "ro.txt is read-only (no write permission); :w <path> saves it under another path");
    try expectFile(a, "one\n");
}

test ":e! checks the write permission again" {
    if (std.c.getuid() == 0) return error.SkipZigTest;
    var d: Tmp = try .init();
    defer d.deinit();
    const a = try d.path("rw.txt");
    defer t.allocator.free(a);
    try writeFile(a, "one\n");
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attach(&s, a);
    try t.expect(!viewOf(&s, v).read_only);
    const file = try std.Io.Dir.cwd().openFile(t.io, a, .{});
    defer file.close(t.io);
    try file.setPermissions(t.io, .fromMode(0o444));
    try command(&s, v, "e!", .{});
    try t.expect(viewOf(&s, v).read_only);
    try sendKeys(&s, v, "ix");
    try statusIs(&s, v, "warning: changing rw.txt, which has no write permission");
    try sendKeys(&s, v, "<esc>");
    try file.setPermissions(t.io, .fromMode(0o644));
    try command(&s, v, "e!", .{});
    try t.expect(!viewOf(&s, v).read_only);
}

test "a paste or :s into a file without write permission warns too" {
    if (std.c.getuid() == 0) return error.SkipZigTest;
    var d: Tmp = try .init();
    defer d.deinit();
    const a = try d.path("ro.txt");
    defer t.allocator.free(a);
    try writeFile(a, "one\n");
    const file = try std.Io.Dir.cwd().openFile(t.io, a, .{});
    try file.setPermissions(t.io, .fromMode(0o444));
    file.close(t.io);
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attach(&s, a);
    {
        var o = s.handle(.{ .input = .{ .view_id = v, .seq = 1, .event = .{ .paste = "x" } } });
        defer o.deinit();
    }
    try statusIs(&s, v, "warning: changing ro.txt, which has no write permission");
    try command(&s, v, "e!", .{});
    try command(&s, v, "s/one/two/", .{});
    try statusIs(&s, v, "warning: changing ro.txt, which has no write permission");
    // As do edits from a formatter or a language server.
    try command(&s, v, "e!", .{});
    var o: Outcome = .init(t.allocator);
    defer o.deinit();
    const Point = @import("../rope/rope.zig").Point;
    const edit = [_]@import("../lsp/manager.zig").TextEdit{.{ .start = Point.init(0, 0), .end = Point.init(0, 0), .new_text = "x" }};
    _ = try s.applyTextEdits(&o, s.views.get(v).?.document_id, &edit);
    try statusIs(&s, v, "warning: changing ro.txt, which has no write permission");
}

test ":w, :wa and :wqa that find a file read-only mark every view on it, once each" {
    if (std.c.getuid() == 0) return error.SkipZigTest;
    for ([_][]const u8{ "w", "wa", "wqa" }) |cmd| {
        var d: Tmp = try .init();
        defer d.deinit();
        const a = try d.path("late.txt");
        defer t.allocator.free(a);
        try writeFile(a, "one\n");
        var s: Server = .init(t.allocator, t.io);
        defer s.deinit();
        const v = try attach(&s, a);
        const other = try attach(&s, a);
        try t.expect(!viewOf(&s, v).read_only);
        try command(&s, v, "s/one/two/", .{});
        const file = try std.Io.Dir.cwd().openFile(t.io, a, .{});
        try file.setPermissions(t.io, .fromMode(0o444));
        file.close(t.io);
        var o = try runCommand(&s, v, cmd);
        defer o.deinit();
        try expectError(&o, "late.txt is read-only");
        // The saving view gets one diff, as a direct reply: a broadcast one would reach the
        // client after it and look like a revision from the past.
        var direct: usize = 0;
        for (o.direct_replies.items) |r| if (r == .view_update) {
            try t.expectEqual(v, r.view_update.view_id);
            try t.expect(r.view_update.read_only);
            direct += 1;
        };
        try t.expectEqual(@as(usize, 1), direct);
        var others: usize = 0;
        for (o.broadcasts.items) |b| if (b.msg == .view_update) {
            try t.expectEqual(other, b.view_id);
            try t.expect(b.msg.view_update.read_only);
            others += 1;
        };
        try t.expectEqual(@as(usize, 1), others);
    }
}

test "a file that is not text, or a directory, says so when opened" {
    var d: Tmp = try .init();
    defer d.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const bin = try d.path("x.bin");
    defer t.allocator.free(bin);
    try writeFile(bin, "\xff\xfe\x00");
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attachScratch(&s, "");
    {
        var o = try runCommand(&s, v, try std.fmt.allocPrint(arena.allocator(), "e {s}", .{bin}));
        defer o.deinit();
        try expectError(&o, "not UTF-8 text (a binary file?)");
    }
    {
        var o = try runCommand(&s, v, try std.fmt.allocPrint(arena.allocator(), "e {s}", .{d.root}));
        defer o.deinit();
        try expectError(&o, "is a directory");
    }
    const fresh = try d.path("new.txt");
    defer t.allocator.free(fresh);
    try command(&s, v, "e {s}", .{fresh});
    try statusIs(&s, v, "new.txt [new file]");
}

test "undo, paste and search say when they have nothing to do" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attachScratch(&s, "foo bar\nfoo");
    try command(&s, v, "dialect vim", .{});
    try sendKeys(&s, v, "u");
    try statusIs(&s, v, "already at oldest change");
    try sendKeys(&s, v, "<C-r>");
    try statusIs(&s, v, "already at newest change");
    try sendKeys(&s, v, "\"ap");
    try statusIs(&s, v, "nothing in register a");
    try sendKeys(&s, v, "n");
    try statusIs(&s, v, "no previous search pattern");
    try sendKeys(&s, v, "/zzz<ret>");
    try statusIs(&s, v, "pattern not found: zzz");
    try sendKeys(&s, v, "/foo<ret>");
    try t.expectEqual(@as(usize, 8), primaryRange(&s, v)[0]);
    try sendKeys(&s, v, "n");
    try statusIs(&s, v, "search hit BOTTOM, continuing at TOP");
    try sendKeys(&s, v, "N");
    try statusIs(&s, v, "search hit TOP, continuing at BOTTOM");
}

test "a search that selects a longer match says when it wrapped to the match it started on" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attachScratch(&s, "foo bar");
    try command(&s, v, "dialect helix", .{});
    // The match `foo` is selected as [0, 3), its cursor on the `o` past where the search began.
    try sendKeys(&s, v, "/foo<ret>");
    try t.expectEqual([2]usize{ 0, 3 }, primaryRange(&s, v));
    try statusIs(&s, v, "search hit BOTTOM, continuing at TOP");
    try sendKeys(&s, v, "N");
    try statusIs(&s, v, "search hit TOP, continuing at BOTTOM");
}

test "a search that extends the selection says it wrapped only when it did" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attachScratch(&s, "x foo bar foo baz");
    try command(&s, v, "dialect vim", .{});
    try sendKeys(&s, v, "/foo<ret>v");
    // The selection grows to the next `foo` while its start stays on the first.
    try sendKeys(&s, v, "n");
    try t.expectEqual(@as(usize, 2), primaryRange(&s, v)[0]);
    try t.expect(primaryRange(&s, v)[1] > 10);
    try t.expectEqual(@as(?[]const u8, null), s.views.get(v).?.status_message);
    try sendKeys(&s, v, "n");
    try statusIs(&s, v, "search hit BOTTOM, continuing at TOP");

    // Helix's select mode extends the same way.
    try sendKeys(&s, v, "<esc>");
    try command(&s, v, "dialect helix", .{});
    try sendKeys(&s, v, "gg/foo<ret>vn");
    try t.expectEqual(@as(usize, 2), primaryRange(&s, v)[0]);
    try t.expect(primaryRange(&s, v)[1] > 10);
    try t.expectEqual(@as(?[]const u8, null), s.views.get(v).?.status_message);
    try sendKeys(&s, v, "n");
    try statusIs(&s, v, "search hit BOTTOM, continuing at TOP");
}

test "a search says it wrapped to a match inside the selection it started from" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attachScratch(&s, "xaax");
    try command(&s, v, "dialect helix", .{});
    // Forward from the cursor on the last `x`, the next `a` is the one at 1, past the end.
    try sendKeys(&s, v, "/a<ret>%n");
    try t.expectEqual([2]usize{ 1, 2 }, primaryRange(&s, v));
    try statusIs(&s, v, "search hit BOTTOM, continuing at TOP");
}

test "an unknown command suggests the one it is likely a typo of" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attachScratch(&s, "");
    var o = try runCommand(&s, v, "wrte");
    defer o.deinit();
    try expectError(&o, "unknown command: wrte (did you mean :write?)");
}

test "a mistyped command with ! suggests one that takes it" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attachScratch(&s, "");
    {
        var o = try runCommand(&s, v, "qut!");
        defer o.deinit();
        try expectError(&o, "unknown command: qut! (did you mean :quit!?)");
    }
    var o = try runCommand(&s, v, "write!");
    defer o.deinit();
    try expectError(&o, ":write does not take !");
}

test "a popup's placement is its anchor's cell on the view's screen and its text's size" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attachScratch(&s, "a\nb\nccc hello");
    var o: Outcome = .init(t.allocator);
    defer o.deinit();
    try t.expect(s.showPopupForView(&o, v, .{ .line = 2, .column_byte = 4 }, &.{ "ab", "hello" }));
    const p = s.popupPlacement(o.arena(), s.views.get(v).?).?;
    // Two columns of line numbers ("3 ") come first.
    try t.expectEqual(2, p.anchor.row);
    try t.expectEqual(6, p.anchor.col);
    try t.expectEqual(40, p.view_size.width);
    try t.expectEqual(7, p.content.width);
    try t.expectEqual(2, p.content.height);
}

test "a popup's placement counts its long lines wrapped at words in the view's width" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attachScratch(&s, "hello");
    var o: Outcome = .init(t.allocator);
    defer o.deinit();
    const w8 = "word word word word word word word word ";
    // 160 columns in a 40-column view: 38 for text, seven words a row, five rows.
    try t.expect(s.showPopupForView(&o, v, .{ .line = 0, .column_byte = 0 }, &.{w8 ++ w8 ++ w8 ++ w8}));
    const p = s.popupPlacement(o.arena(), s.views.get(v).?).?;
    try t.expectEqual(40, p.view_size.width);
    try t.expectEqual(40, p.content.width);
    try t.expectEqual(5, p.content.height);
}

test "file-scoped plugin commands hide from completion and reject mismatched buffers" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a.txt", .data = "plain\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a.typ", .data = "= Title\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a.ipynb", .data = "# %%\n1 + 1\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "plain.py", .data = "x = 1\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "cells.py", .data = "# %%\nx = 1\n" });
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(dir);

    const p_txt = try std.fs.path.join(t.allocator, &.{ dir, "a.txt" });
    defer t.allocator.free(p_txt);
    const p_typ = try std.fs.path.join(t.allocator, &.{ dir, "a.typ" });
    defer t.allocator.free(p_typ);
    const p_ipynb = try std.fs.path.join(t.allocator, &.{ dir, "a.ipynb" });
    defer t.allocator.free(p_ipynb);
    const p_plain_py = try std.fs.path.join(t.allocator, &.{ dir, "plain.py" });
    defer t.allocator.free(p_plain_py);
    const p_cells_py = try std.fs.path.join(t.allocator, &.{ dir, "cells.py" });
    defer t.allocator.free(p_cells_py);

    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    try t.expect(s.registerPluginCommand("typst-preview", "typst-preview", "preview typst", &.{
        .{ .extensions = &.{"typ"} },
    }));
    try t.expect(s.registerPluginCommand("notebook", "nb-kernel", "select kernel", &.{
        .{ .extensions = &.{"ipynb"} },
        .{ .extensions = &.{"py"}, .line_prefix = "# %%" },
    }));
    try t.expect(s.registerPluginCommand("notebook", "nb-run", "run cell", &.{
        .{ .extensions = &.{"ipynb"} },
        .{ .extensions = &.{"py"}, .line_prefix = "# %%" },
    }));
    try t.expect(s.registerPluginCommand("rex", "term", "open terminal", &.{}));

    // On a .txt file: scoped commands are absent from completions, typo suggestions, and fail directly.
    const v_txt = try attach(&s, p_txt);
    {
        var o: Outcome = .init(t.allocator);
        defer o.deinit();
        try sendKeys(&s, v_txt, ":typ");
        try t.expectEqual(@as(usize, 0), s.fullViewDiff(o.arena(), v_txt).?.prompt.?.completions.len);
        try sendKeys(&s, v_txt, "<esc>:nb-");
        try t.expectEqual(@as(usize, 0), s.fullViewDiff(o.arena(), v_txt).?.prompt.?.completions.len);
        try sendKeys(&s, v_txt, "<esc>:ter");
        const comps = s.fullViewDiff(o.arena(), v_txt).?.prompt.?.completions;
        try t.expectEqual(@as(usize, 1), comps.len);
        try t.expectEqualStrings("term", comps[0].label);
        try sendKeys(&s, v_txt, "<esc>");
    }
    {
        var o = try runCommand(&s, v_txt, "typst-preview");
        defer o.deinit();
        try t.expectEqual(@as(usize, 0), o.jobs.items.len);
        try expectError(&o, ":typst-preview is only available for .typ files");
    }
    {
        var o = try runCommand(&s, v_txt, "nb-kernel");
        defer o.deinit();
        try t.expectEqual(@as(usize, 0), o.jobs.items.len);
        try expectError(&o, ":nb-kernel is only available for .ipynb, .py (# %%) files");
    }
    {
        var o = try runCommand(&s, v_txt, "typst-prevew");
        defer o.deinit();
        try t.expectEqualStrings("unknown command: typst-prevew", try errorOf(&o));
    }

    // On a .typ file: typst-preview completes and dispatches, while nb-kernel stays blocked.
    const v_typ = try attach(&s, p_typ);
    {
        var o: Outcome = .init(t.allocator);
        defer o.deinit();
        try sendKeys(&s, v_typ, ":typ");
        const comps = s.fullViewDiff(o.arena(), v_typ).?.prompt.?.completions;
        try t.expectEqual(@as(usize, 1), comps.len);
        try t.expectEqualStrings("typst-preview", comps[0].label);
        try sendKeys(&s, v_typ, "<esc>");
    }
    {
        var o = try runCommand(&s, v_typ, "typst-preview");
        defer o.deinit();
        try t.expectEqual(@as(usize, 1), o.jobs.items.len);
        try t.expectEqualStrings("typst-preview", o.jobs.items[0].plugin.kind.command.name);
    }

    // A virtual buffer owned by typst-preview also allows typst-preview commands.
    {
        var o_vb: Outcome = .init(t.allocator);
        defer o_vb.deinit();
        const res = s.openVirtualBufferWith(&o_vb, v_typ, "*typst-preview: a.typ*", "Page 1", .{
            .owner_plugin = "typst-preview",
        });
        try t.expect(res == .ok);
        var o_cmd = try runCommand(&s, v_typ, "typst-preview");
        defer o_cmd.deinit();
        try t.expectEqual(@as(usize, 1), o_cmd.jobs.items.len);
    }

    // Plain .py without `# %%` hides and rejects nb-*; .py with `# %%` and .ipynb allow them.
    const v_plain_py = try attach(&s, p_plain_py);
    {
        var o: Outcome = .init(t.allocator);
        defer o.deinit();
        try sendKeys(&s, v_plain_py, ":nb-");
        try t.expectEqual(@as(usize, 0), s.fullViewDiff(o.arena(), v_plain_py).?.prompt.?.completions.len);
        try sendKeys(&s, v_plain_py, "<esc>");
    }
    {
        var o = try runCommand(&s, v_plain_py, "nb-kernel");
        defer o.deinit();
        try t.expectEqual(@as(usize, 0), o.jobs.items.len);
        try expectError(&o, ":nb-kernel is only available for .ipynb, .py (# %%) files");
    }
    const v_cells_py = try attach(&s, p_cells_py);
    {
        var o: Outcome = .init(t.allocator);
        defer o.deinit();
        try sendKeys(&s, v_cells_py, ":nb-");
        const comps = s.fullViewDiff(o.arena(), v_cells_py).?.prompt.?.completions;
        try t.expectEqual(@as(usize, 2), comps.len);
        try t.expectEqualStrings("nb-kernel", comps[0].label);
        try t.expectEqualStrings("nb-run", comps[1].label);
        try sendKeys(&s, v_cells_py, "<esc>");
    }
    {
        var o = try runCommand(&s, v_cells_py, "nb-kernel");
        defer o.deinit();
        try t.expectEqual(@as(usize, 1), o.jobs.items.len);
    }
    const v_ipynb = try attach(&s, p_ipynb);
    {
        var o = try runCommand(&s, v_ipynb, "nb-kernel");
        defer o.deinit();
        try t.expectEqual(@as(usize, 1), o.jobs.items.len);
    }
}

test "emacs: prefixes save, switch buffers and open prompts" {
    var d: Tmp = try .init();
    defer d.deinit();
    const a = try d.path("a.txt");
    defer t.allocator.free(a);
    const b = try d.path("b.txt");
    defer t.allocator.free(b);
    try writeFile(a, "alpha\n");
    try writeFile(b, "beta\n");
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.dialect = .emacs;
    const v = try attach(&s, a);
    try t.expectEqual(.insert, mode(&s, v));
    try t.expectEqual(true, viewOf(&s, v).ctrl_s_is_key);
    try sendKeys(&s, v, "X<C-x><C-s>");
    try expectFile(a, "Xalpha\n");

    // `M-x` is the command line, and another buffer is typed in at once.
    const open = try std.fmt.allocPrint(t.allocator, "<A-x>edit {s}<ret>Y", .{b});
    defer t.allocator.free(open);
    try sendKeys(&s, v, open);
    try expectText(&s, v, "Ybeta\n");
    try sendKeys(&s, v, "<C-x>b");
    try t.expect(s.views.get(v).?.nav.picker != null);
    try sendKeys(&s, v, "<C-g>");
    try t.expect(s.views.get(v).?.nav.picker == null);
    try sendKeys(&s, v, "<C-x><left>Z");
    try expectText(&s, v, "XZalpha\n");

    // Another dialect and back.
    try sendKeys(&s, v, "<A-x>dialect vim<ret>");
    try t.expectEqual(.normal, mode(&s, v));
    try t.expectEqual(null, viewOf(&s, v).ctrl_s_is_key);
    try sendKeys(&s, v, "0:dialect emacs<ret>W");
    try expectText(&s, v, "WXZalpha\n");
}

test "emacs: searching puts the point around the match" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.dialect = .emacs;
    const v = try attachScratch(&s, "foo bar foo");
    const at = struct {
        fn f(srv: *Server, id: protocol.view.ViewId, want: usize) !void {
            try t.expectEqual([2]usize{ want, want }, primaryRange(srv, id));
        }
    }.f;
    try sendKeys(&s, v, "<C-s>foo<ret>");
    try at(&s, v, 3);
    try sendKeys(&s, v, "<C-s><ret>");
    try at(&s, v, 11);
    try sendKeys(&s, v, "<C-s><ret>");
    try at(&s, v, 3);
    try statusIs(&s, v, "search hit BOTTOM, continuing at TOP");
    try sendKeys(&s, v, "<C-r>bar<C-g>");
    try at(&s, v, 3);
    try sendKeys(&s, v, "<C-e><C-r>bar<ret>");
    try at(&s, v, 4);
    try sendKeys(&s, v, "<C-s>nope<ret>");
    try at(&s, v, 4);
    try statusIs(&s, v, "pattern not found: nope");
}

test "emacs: the cursor is shown at the point, and a click ends the mark" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.dialect = .emacs;
    const v = try attachScratch(&s, "abcdef");
    try sendKeys(&s, v, "<C-space><C-f><C-f>");
    var o: Outcome = .init(t.allocator);
    defer o.deinit();
    try t.expectEqual(2, s.fullViewDiff(o.arena(), v).?.selections[0].cursor.column_byte);
    var click = s.handle(.{ .input = .{ .view_id = v, .seq = 9, .event = .{ .mouse = .{ .kind = .press, .point = .{ .line = 0, .column_byte = 4 } } } } });
    click.deinit();
    try sendKeys(&s, v, "<C-f><C-w>");
    try expectText(&s, v, "abcdef");
}

test "emacs: a keymap sequence shares its prefix with the built-in keys" {
    const config = @import("config.zig");
    var why: []const u8 = "";
    var cfg = try config.eval(t.allocator, "return { keymap = { emacs = { insert = { ['<C-x>v'] = 'dialect vim' } } } }", &why);
    defer cfg.deinit();
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.dialect = .emacs;
    s.config.keymap = cfg.keymap;
    cfg.keymap = .{};
    const v = try attachScratch(&s, "ab");
    try sendKeys(&s, v, "<C-x>h<C-w>");
    try expectText(&s, v, "");
    try sendKeys(&s, v, "<C-x>v");
    try t.expectEqual(.vim, s.views.get(v).?.dialect_kind);
}

fn mouse(s: *Server, view_id: protocol.view.ViewId, kind: input.MouseKind, col: u32) void {
    var o = s.handle(.{ .input = .{ .view_id = view_id, .seq = 1, .event = .{ .mouse = .{ .kind = kind, .point = .{ .line = 0, .column_byte = col } } } } });
    o.deinit();
}

test "emacs: a paste leaves the region's text alone and is an undo step of its own" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.dialect = .emacs;
    const v = try attachScratch(&s, "abcdef");
    try sendKeys(&s, v, "<C-space><C-f><C-f>");
    var o = s.handle(.{ .input = .{ .view_id = v, .seq = 1, .event = .{ .paste = "X" } } });
    o.deinit();
    try expectText(&s, v, "abXcdef");
    // The mark ended with it.
    try sendKeys(&s, v, "<C-f><C-w>yz<C-/>");
    try expectText(&s, v, "abXcdef");
    try sendKeys(&s, v, "<C-/>");
    try expectText(&s, v, "abcdef");
}

test "emacs: a click ends a run of typing and of kills" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.dialect = .emacs;
    const v = try attachScratch(&s, "ab cd ef");
    try sendKeys(&s, v, "xy");
    mouse(&s, v, .press, 10);
    try sendKeys(&s, v, "zw<C-/>");
    try expectText(&s, v, "xyab cd ef");
    try sendKeys(&s, v, "<C-/>");
    try expectText(&s, v, "ab cd ef");

    mouse(&s, v, .press, 0);
    try sendKeys(&s, v, "<A-d>");
    mouse(&s, v, .press, 3);
    try sendKeys(&s, v, "<A-d><C-y>");
    try expectText(&s, v, " cd ef");
}

test "emacs: a drag selects up to the pointer, either way" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.dialect = .emacs;
    const v = try attachScratch(&s, "abcdef");
    mouse(&s, v, .press, 0);
    mouse(&s, v, .drag, 1);
    mouse(&s, v, .drag, 2);
    try t.expectEqual([2]usize{ 0, 2 }, primaryRange(&s, v));
    try sendKeys(&s, v, "<C-w>");
    try expectText(&s, v, "cdef");
    mouse(&s, v, .press, 3);
    mouse(&s, v, .drag, 1);
    try sendKeys(&s, v, "<C-w>");
    try expectText(&s, v, "cf");
}

test "emacs: a search extends the region from the mark" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.dialect = .emacs;
    const v = try attachScratch(&s, "one two three");
    try sendKeys(&s, v, "<C-space><C-s>two<ret>");
    try t.expectEqual([2]usize{ 0, 7 }, primaryRange(&s, v));
    try sendKeys(&s, v, "<C-s>x<C-g><C-w>");
    try expectText(&s, v, " three");
    try sendKeys(&s, v, "<C-e><C-space><C-r>r<ret><C-w>");
    try expectText(&s, v, " th");
}

test "kakoune: n goes forward and alt-n backward after a search either way" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.dialect = .kakoune;
    const v = try attachScratch(&s, "foo1 foo2 foo3 foo4");
    const cases = [_]struct { []const u8, usize }{
        .{ "/foo<ret>", 5 },
        .{ "n", 10 },
        .{ "<A-n>", 5 },
        .{ "gg<A-/>foo<ret>", 15 },
        .{ "n", 0 },
        .{ "<A-n>", 15 },
        .{ "<A-n>", 10 },
        .{ "2n", 0 },
    };
    for (cases) |c| {
        errdefer std.debug.print("after {s}\n", .{c[0]});
        try sendKeys(&s, v, c[0]);
        try t.expectEqual(c[1], primaryRange(&s, v)[0]);
    }
    try statusIs(&s, v, "search hit BOTTOM, continuing at TOP");
}

test "emacs: the keys a binding sends are one normal-mode sequence" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.dialect = .emacs;
    try t.expectEqual(null, s.plugin_keys.addKeymap("p", .{ .mode = "insert", .bindings = &.{
        .{ .keys = "<A-1>", .send = "gg" },
        .{ .keys = "<A-2>", .send = "2wd" },
        .{ .keys = "<A-3>", .send = "fcd" },
        .{ .keys = "<A-4>", .send = "iZ" },
        .{ .keys = "<A-5>", .send = "<esc>" },
        .{ .keys = "<A-6>", .send = ":dialect vim<ret>" },
        .{ .keys = "<A-7>", .send = ":q!<ret>x" },
    } }));
    const v = try attachScratch(&s, "one\nab cd");
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "<C-n><C-e><A-1>X", "Xone\nab cd" },
        .{ "<C-n><C-a><A-3>Y", "Xone\nab Yd" },
        .{ "<C-/>", "Xone\nab d" },
        .{ "<C-/>", "Xone\nab cd" },
        // What was sent is a step of its own, and typing goes on after it.
        .{ "<C-a><A-4>ab<C-/>", "Xone\nZab cd" },
        .{ "<C-/>", "Xone\nab cd" },
        .{ "<C-e><A-5>12<C-/>", "Xone\nab cd" },
        .{ "<C-a><A-2>", "Xone\nab " },
        .{ "<C-/>", "Xone\nab cd" },
    };
    for (cases) |c| {
        errdefer std.debug.print("after {s}\n", .{c[0]});
        try sendKeys(&s, v, c[0]);
        try expectText(&s, v, c[1]);
        try t.expectEqual(.insert, mode(&s, v));
        try t.expectEqual(.emacs, s.views.get(v).?.dialect_kind);
    }
    try sendKeys(&s, v, "<A-6>");
    try t.expectEqual(.vim, s.views.get(v).?.dialect_kind);
    try sendKeys(&s, v, ":dialect emacs<ret>");
    // The key after the one that closes the view goes nowhere, not to a view that is gone.
    const quit = try input.parseKeyNotation(t.allocator, "<A-7>");
    defer t.allocator.free(quit);
    var o = s.handle(.{ .input = .{ .view_id = v, .seq = 1, .event = .{ .key = quit[0] } } });
    defer o.deinit();
    try t.expectEqual(null, s.views.get(v));
    for (o.direct_replies.items) |r| try t.expect(r != .@"error");
}

test "emacs: a view attached beside a region starts at its point" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.dialect = .emacs;
    const v = try attachScratch(&s, "abcdef");
    try sendKeys(&s, v, "<C-space><C-e><C-b>");
    try t.expectEqual([2]usize{ 0, 5 }, primaryRange(&s, v));
    var o = s.handle(.{ .attach_view = .{ .document = null, .size = .{ .width = 30, .height = 8 }, .beside = v } });
    defer o.deinit();
    try t.expectEqual([2]usize{ 5, 5 }, primaryRange(&s, o.attached_view.?));
}

test "emacs: C-n and C-p cycle through the prompt's completions" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.dialect = .emacs;
    const v = try attachScratch(&s, "x");
    try sendKeys(&s, v, "<A-x>b<C-n><C-n>");
    try t.expectEqualStrings("buffers", s.views.get(v).?.prompt.?.input.items);
    try sendKeys(&s, v, "<C-p><C-p>");
    try t.expectEqualStrings("bdelete", s.views.get(v).?.prompt.?.input.items);
}

test "emacs: a bound command is an undo step apart from the typing around it" {
    const config = @import("config.zig");
    var why: []const u8 = "";
    var cfg = try config.eval(t.allocator, "return { keymap = { emacs = { insert = { ['<C-x>g'] = 's/a/b/' } } } }", &why);
    defer cfg.deinit();
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.dialect = .emacs;
    s.config.keymap = cfg.keymap;
    cfg.keymap = .{};
    const v = try attachScratch(&s, "-a");
    try sendKeys(&s, v, "xy<C-x>gzw");
    try expectText(&s, v, "xyzw-b");
    for ([_][]const u8{ "xy-b", "xy-a", "-a" }) |want| {
        try sendKeys(&s, v, "<C-/>");
        try expectText(&s, v, want);
    }
}

test "emacs: a command line opened from a plugin mode does not join the typing before it" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.dialect = .emacs;
    try t.expectEqual(null, s.plugin_keys.addMode("nb", .{ .name = "cell", .label = "CELL" }));
    try t.expectEqual(null, s.plugin_keys.addKeymap("nb", .{ .mode = "insert", .bindings = &.{.{ .keys = "<S-ret>", .mode = "cell" }} }));
    const v = try attachScratch(&s, "a");
    try sendKeys(&s, v, "xy<S-ret>:s/a/b/<ret>");
    try expectText(&s, v, "xyb");
    try sendKeys(&s, v, "<C-/>");
    try expectText(&s, v, "xya");
}

test "emacs: a drag sets the mark" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.dialect = .emacs;
    const v = try attachScratch(&s, "abcdef");
    mouse(&s, v, .press, 1);
    mouse(&s, v, .drag, 3);
    try sendKeys(&s, v, "<C-f>");
    try t.expectEqual([2]usize{ 1, 4 }, primaryRange(&s, v));
    try sendKeys(&s, v, "<C-x><C-x><C-b><C-w>");
    try expectText(&s, v, "ef");
}

test "emacs: a chord after a prefix is not the plain key" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.dialect = .emacs;
    const v = try attachScratch(&s, "ab");
    for ([_][]const u8{ "<C-x>p<C-b>", "<C-x>p<A-b>", "<C-x><A-b>", "<C-x><C-A-b>", "<A-g><C-g>" }) |keys| {
        errdefer std.debug.print("after {s}\n", .{keys});
        try sendKeys(&s, v, keys);
        try t.expect(s.views.get(v).?.nav.picker == null and s.views.get(v).?.prompt == null);
        try t.expect(!s.views.get(v).?.dialect.hasPendingInput());
    }
    try sendKeys(&s, v, "<C-x>pb");
    try t.expect(s.views.get(v).?.nav.picker != null);
}
