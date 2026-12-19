//! The editor settings at work in the server: per-language and `.editorconfig` settings,
//! what a save does to the text and its line endings, scrolloff, sideways scrolling and the
//! mouse.

const std = @import("std");
const t = std.testing;
const protocol = @import("../protocol/root.zig");
const input = protocol.input;
const view = protocol.view;
const server_ = @import("server.zig");
const Server = server_.Server;
const Outcome = server_.Outcome;
const settings = @import("editor_settings.zig");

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

fn attach(s: *Server, path: ?[]const u8, vsize: view.ViewportSize) !view.ViewId {
    var o = s.handle(.{ .attach_view = .{ .document = path, .size = vsize } });
    defer o.deinit();
    return o.attached_view orelse error.NotAttached;
}

fn sendKeys(s: *Server, view_id: view.ViewId, keys: []const u8) !void {
    const events = try input.parseKeyNotation(t.allocator, keys);
    defer t.allocator.free(events);
    for (events) |ev| {
        var o = s.handle(.{ .input = .{ .view_id = view_id, .seq = 1, .event = .{ .key = ev } } });
        o.deinit();
    }
}

fn sendMouse(s: *Server, view_id: view.ViewId, kind: input.MouseKind, point: ?view.TextPoint) void {
    var o = s.handle(.{ .input = .{ .view_id = view_id, .seq = 1, .event = .{ .mouse = .{ .kind = kind, .point = point } } } });
    o.deinit();
}

fn save(s: *Server, view_id: view.ViewId) void {
    var o = s.handle(.{ .save = .{ .view_id = view_id } });
    o.deinit();
}

fn expectText(s: *Server, view_id: view.ViewId, want: []const u8) !void {
    const text = s.document(s.viewDocument(view_id).?).?.text(t.allocator);
    defer t.allocator.free(text);
    try t.expectEqualStrings(want, text);
}

/// The primary cursor's line and byte.
fn cursor(s: *Server, view_id: view.ViewId) view.TextPoint {
    var o: Outcome = .init(t.allocator);
    defer o.deinit();
    const diff = s.fullViewDiff(o.arena(), view_id).?;
    for (diff.selections) |sel| if (sel.is_primary) return sel.cursor;
    unreachable;
}

fn scrollOf(s: *Server, view_id: view.ViewId) @import("viewport.zig").Scroll {
    return s.views.get(view_id).?.scroll;
}

fn repeat(comptime n: usize, comptime text: []const u8) []const u8 {
    comptime {
        var out: []const u8 = "";
        for (0..n) |_| out = out ++ text;
        return out;
    }
}

fn lines(comptime n: usize, comptime text: []const u8) []const u8 {
    return comptime repeat(n, text ++ "\n");
}

const size: view.ViewportSize = .{ .width = 40, .height = 10 };

test "a save trims trailing whitespace, adds the final newline and keeps CRLF and the BOM" {
    var d: Tmp = try .init();
    defer d.deinit();
    const path = try d.path("a.txt");
    defer t.allocator.free(path);
    try writeFile(path, "\xEF\xBB\xBFone  \r\ntwo\t\r\nthree");
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.editor.trim_trailing_whitespace = true;
    s.config.editor.insert_final_newline = true;
    const v = try attach(&s, path, size);
    // The buffer holds the text without the CRLF and the BOM.
    try expectText(&s, v, "one  \ntwo\t\nthree");
    try sendKeys(&s, v, "ix<esc>");
    save(&s, v);
    try expectFile(path, "\xEF\xBB\xBFxone\r\ntwo\r\nthree\r\n");
    try expectText(&s, v, "xone\ntwo\nthree\n");
    try t.expect(!s.document(s.viewDocument(v).?).?.isDirty());
    // The cleanup is one undo step of its own.
    try sendKeys(&s, v, "u");
    try expectText(&s, v, "xone  \ntwo\t\nthree");
}

test "a file that mixes line endings is saved with its first line's" {
    var d: Tmp = try .init();
    defer d.deinit();
    const path = try d.path("a.txt");
    defer t.allocator.free(path);
    try writeFile(path, "a\r\nb\n");
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const v = try attach(&s, path, size);
    try sendKeys(&s, v, "ix<esc>");
    save(&s, v);
    try expectFile(path, "xa\r\nb\r\n");
}

test "a language's settings and the file's .editorconfig lay over the editor's" {
    var d: Tmp = try .init();
    defer d.deinit();
    const go = try d.path("main.go");
    defer t.allocator.free(go);
    const py = try d.path("a.py");
    defer t.allocator.free(py);
    const ec = try d.path(".editorconfig");
    defer t.allocator.free(ec);
    try writeFile(go, "x");
    try writeFile(py, "x");
    try writeFile(ec, "root = true\n[*.py]\nindent_size = 2\nend_of_line = crlf\ninsert_final_newline = false\n");
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const langs = [_]settings.LanguageOverride{
        .{ .language = "go", .override = .{ .tab_width = 8, .insert_spaces = false, .soft_wrap = false } },
        .{ .language = "python", .override = .{ .tab_width = 6 } },
    };
    s.config.languages = &langs;
    s.config.editorconfig = true;
    s.config.editor.insert_final_newline = true;

    const vg = try attach(&s, go, size);
    try sendKeys(&s, vg, "o<tab>y<esc>");
    try expectText(&s, vg, "x\n\ty");
    var o: Outcome = .init(t.allocator);
    defer o.deinit();
    const diff = s.fullViewDiff(o.arena(), vg).?;
    try t.expectEqual(@as(?u8, 8), diff.viewport.tab_width);
    try t.expectEqual(@as(?u32, 0), diff.viewport.left_col);
    save(&s, vg);
    try expectFile(go, "x\n\ty\n");

    // The .editorconfig wins over the language: two spaces, CRLF, no final newline.
    const vp = try attach(&s, py, size);
    try sendKeys(&s, vp, "o<tab>y<esc>");
    save(&s, vp);
    try expectFile(py, "x\r\n  y");
}

test "scrolloff keeps rows between the cursor and the edges, except at the ends" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.scrolloff = 3;
    s.config.statusline = false;
    _ = s.openScratchDocument(lines(50, "x"));
    const v = try attach(&s, null, size);
    // Ten rows: the cursor may go down to row 6 before the view moves.
    try sendKeys(&s, v, "6j");
    try t.expectEqual(@as(u32, 0), scrollOf(&s, v).top_line);
    try sendKeys(&s, v, "j");
    try t.expectEqual(@as(u32, 1), scrollOf(&s, v).top_line);
    // Up again: the view moves once the cursor is within three rows of the top.
    try sendKeys(&s, v, "3k");
    try t.expectEqual(@as(u32, 1), scrollOf(&s, v).top_line);
    try sendKeys(&s, v, "k");
    try t.expectEqual(@as(u32, 0), scrollOf(&s, v).top_line);
    // At the end of the document the cursor reaches the last row.
    try sendKeys(&s, v, "ge");
    try t.expectEqual(@as(u32, 50 - 10 + 1), scrollOf(&s, v).top_line);
}

test "without soft wrap the view scrolls sideways to the cursor" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.editor.soft_wrap = false;
    s.config.line_numbers = false;
    _ = s.openScratchDocument(comptime repeat(100, "a") ++ "\nb\n");
    const v = try attach(&s, null, size);
    try sendKeys(&s, v, "gl");
    try t.expectEqual(@as(u32, 99 - 39), scrollOf(&s, v).left_col);
    try sendKeys(&s, v, "gh");
    try t.expectEqual(@as(u32, 0), scrollOf(&s, v).left_col);
    var o: Outcome = .init(t.allocator);
    defer o.deinit();
    const diff = s.fullViewDiff(o.arena(), v).?;
    // One row for the long line: it does not wrap.
    try t.expectEqual(@as(u32, 3), diff.viewport.total_lines);
    try t.expectEqual(@as(?u32, 0), diff.viewport.left_col);
}

test "a click moves the cursor, a drag selects and the wheel scrolls" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.statusline = false;
    _ = s.openScratchDocument(lines(30, "hello"));
    const v = try attach(&s, null, size);
    sendMouse(&s, v, .press, .{ .line = 2, .column_byte = 3 });
    try t.expectEqual(view.TextPoint{ .line = 2, .column_byte = 3 }, cursor(&s, v));
    sendMouse(&s, v, .drag, .{ .line = 3, .column_byte = 1 });
    try t.expectEqual(view.TextPoint{ .line = 3, .column_byte = 1 }, cursor(&s, v));
    var o: Outcome = .init(t.allocator);
    defer o.deinit();
    const diff = s.fullViewDiff(o.arena(), v).?;
    try t.expectEqual(view.TextPoint{ .line = 2, .column_byte = 3 }, diff.selections[0].start);
    // A click past the end of a line lands at its end; outside the text, nowhere.
    sendMouse(&s, v, .press, .{ .line = 0, .column_byte = 99 });
    try t.expectEqual(view.TextPoint{ .line = 0, .column_byte = 5 }, cursor(&s, v));
    sendMouse(&s, v, .press, null);
    try t.expectEqual(view.TextPoint{ .line = 0, .column_byte = 5 }, cursor(&s, v));

    // The wheel scrolls three lines and takes the cursor along from the top.
    sendMouse(&s, v, .scroll_down, null);
    try t.expectEqual(@as(u32, 3), scrollOf(&s, v).top_line);
    try t.expectEqual(@as(u32, 3), cursor(&s, v).line);
    sendMouse(&s, v, .scroll_up, null);
    try t.expectEqual(@as(u32, 0), scrollOf(&s, v).top_line);
    try t.expectEqual(@as(u32, 3), cursor(&s, v).line);
}

test "format_on_save without a language server saves at once" {
    var d: Tmp = try .init();
    defer d.deinit();
    const path = try d.path("a.txt");
    defer t.allocator.free(path);
    try writeFile(path, "a\n");
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    s.config.editor.format_on_save = true;
    const v = try attach(&s, path, size);
    try sendKeys(&s, v, "ix<esc>");
    var o = s.handle(.{ .save = .{ .view_id = v } });
    defer o.deinit();
    try t.expectEqual(0, o.jobs.items.len);
    try expectFile(path, "xa\n");
}

test "a save waiting for formatting still saves when typing asks the server for more" {
    var d: Tmp = try .init();
    defer d.deinit();
    const path = try d.path("a.py");
    defer t.allocator.free(path);
    try writeFile(path, "a\n");
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    const spec = [_]@import("../lsp/supervisor.zig").ServerSpec{.{ .language = "python", .command = "none" }};
    s.config.lsp_specs = &spec;
    s.config.editor.format_on_save = true;
    const v = try attach(&s, path, size);
    try sendKeys(&s, v, "ix");
    {
        var o = s.handle(.{ .save = .{ .view_id = v } });
        defer o.deinit();
        // The save waits for the format answer.
        try t.expectEqual(1, o.jobs.items.len);
    }
    try expectFile(path, "a\n");
    // Typing asks for completions, which takes the format answer's place: the buffer, with
    // what was just typed, is saved.
    try sendKeys(&s, v, "y");
    try expectFile(path, "xya\n");
}

test "the client is told the display settings, and nothing new when they are unset" {
    var s: Server = .init(t.allocator, t.io);
    defer s.deinit();
    try t.expectEqual(null, s.config.clientSpec().display);
    s.config.wrap_indicator = .of("> ");
    s.config.whitespace.tab = .of("→");
    s.config.mouse = true;
    const spec = s.config.clientSpec().display.?;
    try t.expectEqualStrings("> ", spec.wrap_indicator.?);
    try t.expectEqualStrings("→", spec.whitespace_tab.?);
    try t.expectEqual(null, spec.whitespace_space);
    try t.expectEqual(@as(?bool, true), spec.mouse);
    try t.expectEqual(@as(u16, 2), s.config.wrapIndent());
}
