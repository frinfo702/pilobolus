//! Navigation through a real index: goto definition, document and workspace symbols, grep,
//! hover and the jump list, as `crates/editor_server/src/nav.rs`'s callers drive them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const protocol = @import("../protocol/root.zig");
const input = protocol.input;
const text_mod = @import("../text/root.zig");
const index_mod = @import("../index/index.zig");
const lang = @import("../index/lang.zig");
const paths = @import("../index/paths.zig");
const server_ = @import("server.zig");
const Server = server_.Server;
const services = @import("services.zig");

const t = std.testing;
const gpa = t.allocator;

/// A workspace like `services_test.zig`'s, with the server attached to its index.
const Ws = struct {
    tmp: t.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    root: []const u8,
    server: Server,
    svcs: services.Services,
    registry: lang.LanguageRegistry,
    index: *index_mod.Index,

    fn create() !*Ws {
        const ws = try gpa.create(Ws);
        ws.* = .{
            .tmp = t.tmpDir(.{}),
            .arena_state = .init(gpa),
            .root = undefined,
            .server = .init(gpa, t.io),
            .svcs = undefined,
            .registry = .builtin(gpa),
            .index = undefined,
        };
        errdefer {
            ws.svcs.deinit();
            ws.server.deinit();
            ws.registry.deinit();
            ws.arena_state.deinit();
            ws.tmp.cleanup();
            gpa.destroy(ws);
        }
        const a = ws.arena_state.allocator();
        const base = try ws.tmp.dir.realPathFileAlloc(t.io, ".", a);
        ws.root = try std.fs.path.join(a, &.{ base, "ws" });
        ws.write(".git/HEAD", "");
        ws.write("src/lib.rs", "mod geo;\nuse crate::geo::Circle;\n\npub fn area_of(c: &Circle) -> f64 {\n    c.area()\n}\n");
        ws.write("src/geo.rs", "pub struct Circle { r: f64 }\n\nimpl Circle {\n    pub fn area(&self) -> f64 { 3.14 * self.r * self.r }\n}\n");
        const cache = try std.fs.path.join(a, &.{ base, "cache" });
        const dir = try paths.indexDir(a, t.io, cache, ws.root);
        const index = try index_mod.Index.open(gpa, t.io, .{ .root = ws.root, .dir = dir, .threads = 1, .registry = &ws.registry });
        index.handle().sync();
        ws.index = index;
        ws.svcs = .init(gpa, t.io, ws.root, &ws.registry);
        ws.svcs.setIndex(index.handle());
        ws.server.setWorkspaceRoot(ws.root);
        return ws;
    }

    fn destroy(ws: *Ws) void {
        ws.svcs.deinit();
        ws.index.close();
        ws.server.deinit();
        ws.registry.deinit();
        ws.arena_state.deinit();
        ws.tmp.cleanup();
        gpa.destroy(ws);
    }

    fn write(ws: *Ws, rel: []const u8, text: []const u8) void {
        const p = ws.path(rel);
        Io.Dir.cwd().createDirPath(t.io, std.fs.path.dirname(p).?) catch unreachable;
        Io.Dir.cwd().writeFile(t.io, .{ .sub_path = p, .data = text }) catch unreachable;
    }

    fn path(ws: *Ws, rel: []const u8) []const u8 {
        return std.fs.path.join(ws.arena_state.allocator(), &.{ ws.root, rel }) catch unreachable;
    }
};

fn attach(ws: *Ws, rel: []const u8) !protocol.view.ViewId {
    var o = ws.server.handle(.{ .attach_view = .{ .document = ws.path(rel), .size = .{ .width = 40, .height = 10 } } });
    defer o.deinit();
    return o.attached_view orelse error.NotAttached;
}

fn sendKeys(ws: *Ws, view_id: protocol.view.ViewId, keys: []const u8) !server_.Outcome {
    const events = try input.parseKeyNotation(gpa, keys);
    defer gpa.free(events);
    var o: server_.Outcome = .init(gpa);
    for (events, 1..) |ev, seq| {
        o.deinit();
        o = ws.server.handle(.{ .input = .{ .view_id = view_id, .seq = seq, .event = .{ .key = ev } } });
    }
    return o;
}

/// Runs a view job through the services and the server, as the socket server does off the
/// lock, and returns the outcome it produced.
fn answer(ws: *Ws, job: server_.Job) !server_.Outcome {
    const j = job.view;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const res = ws.svcs.runViewRequest(arena_state.allocator(), &j.request, &j.ctx);
    var o: server_.Outcome = .init(gpa);
    ws.server.finishViewQuery(&o, j.view, j.token, res);
    return o;
}

/// The cursor's line and column of a view, 0-based.
fn cursorOf(ws: *Ws, view_id: protocol.view.ViewId) protocol.view.TextPoint {
    const v = ws.server.views.get(view_id).?;
    const m = ws.server.documents.get(v.document_id).?;
    var sel = m.doc.selectionsFor(&v.ctx);
    defer sel.deinit(gpa);
    const rope = m.doc.rope();
    const point = rope.offsetToPoint(sel.primary().cursor(rope));
    return .{ .line = point.row, .column_byte = point.column };
}

fn viewOf(o: *const server_.Outcome) protocol.view.ViewDiff {
    for (o.broadcasts.items) |b| if (b.msg == .view_update) return b.msg.view_update;
    for (o.direct_replies.items) |r| if (r == .view_update) return r.view_update;
    unreachable;
}

test "gd jumps to the definition" {
    const ws = try Ws.create();
    defer ws.destroy();
    const v = try attach(ws, "src/lib.rs");
    // Onto `Circle` in `use crate::geo::Circle;` (line 1, column 17).
    var pre = try sendKeys(ws, v, "j17l");
    defer pre.deinit();
    try t.expectEqual(@as(u32, 1), cursorOf(ws, v).line);
    try t.expectEqual(@as(u32, 17), cursorOf(ws, v).column_byte);

    var o = try sendKeys(ws, v, "gd");
    defer o.deinit();
    try t.expectEqual(@as(usize, 1), o.jobs.items.len);
    const job = o.jobs.items[0].view;

    var done = try answer(ws, .{ .view = job });
    defer done.deinit();
    // One hit: the view jumps to it, into src/geo.rs on the struct's line.
    const diff = viewOf(&done);
    try t.expectEqualStrings("geo.rs", std.fs.path.basename(diff.title.?));
    const rope = ws.server.documents.get(diff.document_id).?.doc.rope();
    var sel = ws.server.documents.get(diff.document_id).?.doc.selectionsFor(&ws.server.views.get(v).?.ctx);
    defer sel.deinit(gpa);
    const point = rope.offsetToPoint(sel.primary().cursor(rope));
    try t.expectEqual(@as(u32, 0), point.row);
    // The place it left is in the jump list, so Ctrl+O comes back.
    var back = try sendKeys(ws, v, "<C-o>");
    defer back.deinit();
    try t.expectEqual(@as(usize, 0), back.jobs.items.len);
    const lib = ws.server.diskWatchTarget(ws.path("src/lib.rs")).?.document_id;
    try t.expectEqual(lib, ws.server.viewDocument(v).?);
    const lib_rope = ws.server.documents.get(lib).?.doc.rope();
    var sel2 = ws.server.documents.get(lib).?.doc.selectionsFor(&ws.server.views.get(v).?.ctx);
    defer sel2.deinit(gpa);
    const back_at = lib_rope.offsetToPoint(sel2.primary().cursor(lib_rope));
    try t.expectEqual(@as(u32, 1), back_at.row);
    try t.expectEqual(@as(u32, 17), back_at.column);
}

test "the workspace symbols picker queries as it is typed" {
    const ws = try Ws.create();
    defer ws.destroy();
    const v = try attach(ws, "src/lib.rs");

    var o = try sendKeys(ws, v, "<space>S");
    defer o.deinit();
    try t.expectEqual(@as(usize, 0), o.jobs.items.len);
    // The picker is open and empty; typing queries the index.
    const diff = viewOf(&o);
    try t.expect(diff.picker != null);
    try t.expectEqualStrings("workspace symbols", diff.picker.?.title);

    var typed = try sendKeys(ws, v, "ar");
    defer typed.deinit();
    try t.expectEqual(@as(usize, 1), typed.jobs.items.len);
    const job = typed.jobs.items[0].view;
    try t.expectEqualStrings("ar", job.request.query.symbol.query);

    var done = try answer(ws, .{ .view = job });
    defer done.deinit();
    const updated = viewOf(&done);
    try t.expect(updated.picker != null);
    try t.expect(updated.picker.?.items.len > 0);
    try t.expect(!updated.picker.?.loading);

    // Enter accepts the selected entry and jumps to it.
    var enter = try sendKeys(ws, v, "<ret>");
    defer enter.deinit();
    try t.expect(enter.jobs.items.len == 0 or enter.jobs.items[0] != .view);
}

test "hover shows the definitions the index knows" {
    const ws = try Ws.create();
    defer ws.destroy();
    const v = try attach(ws, "src/lib.rs");
    // Onto `Circle` in `use crate::geo::Circle;`.
    var pre = try sendKeys(ws, v, "j17l");
    defer pre.deinit();

    var o = try sendKeys(ws, v, "<space>k");
    defer o.deinit();
    try t.expectEqual(@as(usize, 1), o.jobs.items.len);
    const job = o.jobs.items[0].view;

    var done = try answer(ws, .{ .view = job });
    defer done.deinit();
    const diff = viewOf(&done);
    try t.expect(diff.popup != null);
    try t.expect(diff.popup.?.lines.len >= 2);
    // The definition's code is fenced in its file's language and highlighted.
    var highlighted = false;
    for (diff.popup.?.spans) |s| highlighted = highlighted or s.len > 0;
    try t.expect(highlighted);
}

test "the document symbols picker lists the file's symbols" {
    const ws = try Ws.create();
    defer ws.destroy();
    const v = try attach(ws, "src/geo.rs");

    var o = try sendKeys(ws, v, "<space>s");
    defer o.deinit();
    try t.expectEqual(@as(usize, 1), o.jobs.items.len);
    const job = o.jobs.items[0].view;

    var done = try answer(ws, .{ .view = job });
    defer done.deinit();
    const diff = viewOf(&done);
    try t.expect(diff.picker != null);
    try t.expect(diff.picker.?.items.len > 0);
    try t.expectEqualStrings("document symbols", diff.picker.?.title);
}

test "grep searches the workspace from a picker" {
    const ws = try Ws.create();
    defer ws.destroy();
    const v = try attach(ws, "src/lib.rs");

    var o = try sendKeys(ws, v, "<space>/");
    defer o.deinit();
    const opened = viewOf(&o);
    try t.expect(opened.picker != null);
    try t.expectEqualStrings("grep", opened.picker.?.title);

    var typed = try sendKeys(ws, v, "3.14");
    defer typed.deinit();
    try t.expectEqual(@as(usize, 1), typed.jobs.items.len);
    const job = typed.jobs.items[0].view;
    try t.expectEqualStrings("3.14", job.request.query.grep.pattern);

    var done = try answer(ws, .{ .view = job });
    defer done.deinit();
    const updated = viewOf(&done);
    try t.expect(updated.picker != null);
    try t.expect(updated.picker.?.items.len > 0);
}

test "an answer the view moved on from is dropped" {
    const ws = try Ws.create();
    defer ws.destroy();
    const v = try attach(ws, "src/lib.rs");

    var o = try sendKeys(ws, v, "gd");
    defer o.deinit();
    const job = o.jobs.items[0].view;
    // Another navigation replaces the pending one; the stale answer changes nothing.
    var o2 = try sendKeys(ws, v, "<space>s");
    defer o2.deinit();
    var done = try answer(ws, .{ .view = job });
    defer done.deinit();
    try t.expectEqual(@as(usize, 0), done.broadcasts.items.len);
    const v_session = ws.server.views.get(v).?;
    try t.expect(v_session.nav.pending != null);
    try t.expect(v_session.nav.picker == null);
}

fn pickerLabels(ws: *Ws, view_id: protocol.view.ViewId, arena: Allocator) ![]const []const u8 {
    const p = &(ws.server.views.get(view_id).?.nav.picker orelse return error.NoPicker);
    const out = try arena.alloc([]const u8, p.visible.items.len);
    for (out, p.visible.items) |*o, i| o.* = p.entries.items[i].label;
    return out;
}

test "the file picker lists the workspace and returns to an open file where it was" {
    const ws = try Ws.create();
    defer ws.destroy();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const v = try attach(ws, "src/lib.rs");
    var pre = try sendKeys(ws, v, "jj");
    pre.deinit();

    var o = try sendKeys(ws, v, "<space>f");
    defer o.deinit();
    try t.expectEqual(@as(usize, 1), o.jobs.items.len);
    var done = try answer(ws, o.jobs.items[0]);
    done.deinit();
    const all = try pickerLabels(ws, v, arena_state.allocator());
    try t.expectEqual(@as(usize, 2), all.len);
    try t.expectEqualStrings("src/geo.rs", all[0]);
    try t.expectEqualStrings("src/lib.rs", all[1]);

    var typed = try sendKeys(ws, v, "geo<ret>");
    typed.deinit();
    const geo = ws.server.diskWatchTarget(ws.path("src/geo.rs")).?.document_id;
    try t.expectEqual(geo, ws.server.viewDocument(v).?);

    // lib.rs is open: picking it goes back to line 2.
    var again = try sendKeys(ws, v, ":files<ret>");
    defer again.deinit();
    var done2 = try answer(ws, again.jobs.items[0]);
    done2.deinit();
    var pick = try sendKeys(ws, v, "lib<ret>");
    pick.deinit();
    const lib = ws.server.diskWatchTarget(ws.path("src/lib.rs")).?.document_id;
    try t.expectEqual(lib, ws.server.viewDocument(v).?);
    try t.expectEqual(@as(u32, 2), cursorOf(ws, v).line);
}

test "the file picker draws the active icon theme and :icons switches it" {
    const ws = try Ws.create();
    defer ws.destroy();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const demo = std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"name":"Demo","author":"Pilobolus","themes":[{
        \\  "name":"Demo","appearance":"dark",
        \\  "file_suffixes":{"rs":"rust"},
        \\  "file_icons":{"rust":{"glyph":"R","color":"#c4632a"},"default":{"glyph":"F","color":"#8a8f98"}}
        \\}]}
    , .{}) catch unreachable;
    try t.expectEqual(null, ws.server.registerIconTheme("demo", demo, a));
    const other = std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"name":"Other","themes":[{
        \\  "name":"Other",
        \\  "file_suffixes":{"rs":"rust"},
        \\  "file_icons":{"rust":{"glyph":"X","color":"#519aba"}}
        \\}]}
    , .{}) catch unreachable;
    try t.expectEqual(null, ws.server.registerIconTheme("other", other, a));
    // With no `icon_theme` set, the first registered theme is active.
    try t.expectEqualStrings("Demo", ws.server.activeIconTheme().?.name);
    const v = try attach(ws, "src/lib.rs");

    var o = try sendKeys(ws, v, "<space>f");
    defer o.deinit();
    var done = try answer(ws, o.jobs.items[0]);
    defer done.deinit();
    const items = viewOf(&done).picker.?.items;
    try t.expect(items.len > 0);
    for (items) |item| {
        try t.expectEqualStrings("R", item.icon.?.glyph);
        try t.expectEqual(protocol.view.WireColor{ .rgb = .{ 0xc4, 0x63, 0x2a } }, item.icon.?.color.?);
    }
    var esc = try sendKeys(ws, v, "<esc>");
    esc.deinit();

    // `:icons Other` switches the active theme; the next picker draws its glyph.
    var choose = try sendKeys(ws, v, ":icons Other<ret>");
    defer choose.deinit();
    try t.expectEqualStrings("icon theme: Other", ws.server.views.get(v).?.status_message.?);
    var again = try sendKeys(ws, v, "<space>f");
    defer again.deinit();
    var done2 = try answer(ws, again.jobs.items[0]);
    defer done2.deinit();
    const other_items = viewOf(&done2).picker.?.items;
    try t.expect(other_items.len > 0);
    try t.expectEqualStrings("X", other_items[0].icon.?.glyph);
    try t.expectEqual(protocol.view.WireColor{ .rgb = .{ 0x51, 0x9a, 0xba } }, other_items[0].icon.?.color.?);
    var esc2 = try sendKeys(ws, v, "<esc>");
    esc2.deinit();

    // `:icons` lists the themes, starts on the active one, and applies the choice.
    var list = try sendKeys(ws, v, ":icons<ret>");
    defer list.deinit();
    const picker = &ws.server.views.get(v).?.nav.picker.?;
    try t.expectEqualStrings("icon themes", picker.title);
    try t.expectEqual(@as(usize, 2), picker.entries.items.len);
    try t.expectEqual(@as(usize, 1), picker.selected);
    try t.expectEqualStrings("Other", picker.entries.items[picker.selected].label);
    try t.expectEqualStrings("dark · by Pilobolus", picker.entries.items[0].detail);
    var back = try sendKeys(ws, v, "Demo<ret>");
    back.deinit();
    try t.expectEqualStrings("Demo", ws.server.activeIconTheme().?.name);
    try t.expectEqualStrings("icon theme: Demo", ws.server.views.get(v).?.status_message.?);

    // A name that no plugin registered is refused.
    var bad = try sendKeys(ws, v, ":icons nope<ret>");
    defer bad.deinit();
    try t.expect(std.mem.indexOf(u8, bad.direct_replies.items[0].@"error".message, "no icon theme named") != null);
}

test "icon_theme in the config selects a registered icon theme" {
    const ws = try Ws.create();
    defer ws.destroy();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try t.expectEqual(null, ws.server.registerIconTheme("demo", std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"name":"Demo","themes":[{"name":"Demo","file_icons":{"default":{"glyph":"D"}}}]}
    , .{}) catch unreachable, a));
    try t.expectEqual(null, ws.server.registerIconTheme("other", std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"name":"Other","themes":[{"name":"Other","file_icons":{"default":{"glyph":"O"}}}]}
    , .{}) catch unreachable, a));
    ws.server.config.icon_theme = "Other";
    const v = try attach(ws, "src/lib.rs");
    var o = try sendKeys(ws, v, "<space>f");
    defer o.deinit();
    var done = try answer(ws, o.jobs.items[0]);
    defer done.deinit();
    const items = viewOf(&done).picker.?.items;
    try t.expect(items.len > 0);
    for (items) |item| try t.expectEqualStrings("O", item.icon.?.glyph);
}

test "a file picker query ending in :line opens the file at that line" {
    const ws = try Ws.create();
    defer ws.destroy();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const v = try attach(ws, "src/lib.rs");

    var o = try sendKeys(ws, v, "<space>f");
    defer o.deinit();
    var done = try answer(ws, o.jobs.items[0]);
    done.deinit();
    // The suffix, and the `:` typed on the way to it, leave the matching alone.
    var colon = try sendKeys(ws, v, "geo.rs:");
    colon.deinit();
    try t.expectEqual(@as(usize, 1), (try pickerLabels(ws, v, arena_state.allocator())).len);
    var typed = try sendKeys(ws, v, "4:5");
    typed.deinit();
    const labels = try pickerLabels(ws, v, arena_state.allocator());
    try t.expectEqual(@as(usize, 1), labels.len);
    try t.expectEqualStrings("src/geo.rs", labels[0]);
    var pick = try sendKeys(ws, v, "<ret>");
    pick.deinit();
    const geo = ws.server.diskWatchTarget(ws.path("src/geo.rs")).?.document_id;
    try t.expectEqual(geo, ws.server.viewDocument(v).?);
    try t.expectEqual(@as(u32, 3), cursorOf(ws, v).line);
    try t.expectEqual(@as(u32, 4), cursorOf(ws, v).column_byte);

    // An open file goes to the line too, not where the view left it.
    var again = try sendKeys(ws, v, ":files<ret>");
    defer again.deinit();
    var done2 = try answer(ws, again.jobs.items[0]);
    done2.deinit();
    var lib = try sendKeys(ws, v, "lib.rs:5<ret>");
    lib.deinit();
    try t.expectEqual(ws.server.diskWatchTarget(ws.path("src/lib.rs")).?.document_id, ws.server.viewDocument(v).?);
    try t.expectEqual(@as(u32, 4), cursorOf(ws, v).line);
}

test "with editor.path_line off, :line is part of the file picker's query" {
    const ws = try Ws.create();
    defer ws.destroy();
    ws.server.config.path_line = false;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const v = try attach(ws, "src/lib.rs");
    var o = try sendKeys(ws, v, "<space>f");
    defer o.deinit();
    var done = try answer(ws, o.jobs.items[0]);
    done.deinit();
    var typed = try sendKeys(ws, v, "geo.rs:4");
    typed.deinit();
    try t.expectEqual(@as(usize, 0), (try pickerLabels(ws, v, arena_state.allocator())).len);
}

test "the file picker opens loading and accepts the query before the files arrive" {
    const ws = try Ws.create();
    defer ws.destroy();
    const v = try attach(ws, "src/lib.rs");

    var o = try sendKeys(ws, v, "<space>f");
    defer o.deinit();
    try t.expectEqual(@as(usize, 1), o.jobs.items.len);
    const opened = viewOf(&o).picker.?;
    try t.expectEqualStrings("files", opened.title);
    try t.expect(opened.loading);
    try t.expectEqual(@as(usize, 0), opened.items.len);

    // While the list is still being gathered, typing edits the picker's query.
    var typed = try sendKeys(ws, v, "li");
    defer typed.deinit();
    try t.expectEqual(@as(usize, 0), typed.jobs.items.len);
    const loading = viewOf(&typed).picker.?;
    try t.expect(loading.loading);
    try t.expectEqualStrings("li", loading.query);

    var done = try answer(ws, o.jobs.items[0]);
    defer done.deinit();
    const filled = viewOf(&done).picker.?;
    try t.expect(!filled.loading);
    try t.expectEqualStrings("li", filled.query);
    try t.expectEqual(@as(u32, 1), filled.total);
    try t.expectEqualStrings("src/lib.rs", filled.items[0].label);
}

test "the file picker walks the workspace without an index" {
    const ws = try Ws.create();
    defer ws.destroy();
    ws.write(".gitignore", "target/\n");
    ws.write("target/out.bin", "x");
    ws.write("README.md", "# hi\n");
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var bare: services.Services = .init(gpa, t.io, ws.root, &ws.registry);
    defer bare.deinit();
    const res = bare.runViewRequest(arena_state.allocator(), &.files, &.{});
    const files = res.files.paths;
    // Ignored and hidden files are left out.
    try t.expectEqual(@as(usize, 3), files.len);
    try t.expectEqualStrings("README.md", files[0]);
    try t.expectEqualStrings("src/geo.rs", files[1]);
    try t.expectEqualStrings("src/lib.rs", files[2]);
}

test "the picker previews the selected file: an open buffer as edited, others from disk" {
    const ws = try Ws.create();
    defer ws.destroy();
    const v = try attach(ws, "src/lib.rs");
    var edit = try sendKeys(ws, v, "ihey <esc>");
    edit.deinit();

    var o = try sendKeys(ws, v, "<space>f");
    defer o.deinit();
    var done = try answer(ws, o.jobs.items[0]);
    defer done.deinit();
    // geo.rs is not open: its start, from disk.
    const first = viewOf(&done).picker.?.preview.?;
    try t.expectEqual(@as(u32, 0), first.first_line);
    try t.expectEqual(@as(?u32, 0), first.focus);
    try t.expectEqual(@as(usize, 5), first.lines.len);
    try t.expectEqualStrings("pub struct Circle { r: f64 }", first.lines[0]);

    // lib.rs is open: the buffer, with its unsaved edit.
    var down = try sendKeys(ws, v, "<down>");
    defer down.deinit();
    const second = viewOf(&down).picker.?.preview.?;
    try t.expectEqualStrings("hey mod geo;", second.lines[0]);
    try t.expectEqual(@as(usize, 7), second.lines.len);
}

test "a disk preview is read again when the view grows taller" {
    const ws = try Ws.create();
    defer ws.destroy();
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(gpa);
    for (0..40) |i| try long.print(gpa, "line {d}\n", .{i});
    // geo.rs, the first entry, is not open: its preview comes from disk.
    ws.write("src/geo.rs", long.items);
    const v = try attach(ws, "src/lib.rs");

    var o = try sendKeys(ws, v, "<space>f");
    defer o.deinit();
    var done = try answer(ws, o.jobs.items[0]);
    defer done.deinit();
    const before = viewOf(&done).picker.?.preview.?;
    try t.expectEqualStrings("line 0", before.lines[0]);
    // A 10-row view shows no more than 10 lines of it.
    try t.expect(before.lines.len <= 10);

    var grown = ws.server.handle(.{ .resize = .{ .view_id = v, .size = .{ .width = 80, .height = 40 } } });
    defer grown.deinit();
    const after = viewOf(&grown).picker.?.preview.?;
    try t.expect(after.lines.len > before.lines.len);
    try t.expectEqualStrings("line 0", after.lines[0]);
}

test "the picker previews a result around its line" {
    const ws = try Ws.create();
    defer ws.destroy();
    const v = try attach(ws, "src/lib.rs");
    var o = try sendKeys(ws, v, "<space>/");
    o.deinit();
    var typed = try sendKeys(ws, v, "3.14");
    defer typed.deinit();
    var done = try answer(ws, .{ .view = typed.jobs.items[0].view });
    defer done.deinit();
    const pv = viewOf(&done).picker.?.preview.?;
    // Line 3 of geo.rs, a third of the way down a 10-row view.
    try t.expectEqual(@as(u32, 0), pv.first_line);
    try t.expectEqual(@as(?u32, 3), pv.focus);
    try t.expect(std.mem.indexOf(u8, pv.lines[3], "3.14") != null);
}

test "the picker preview highlights code, from disk and from an open buffer" {
    const ws = try Ws.create();
    defer ws.destroy();
    const v = try attach(ws, "src/lib.rs");
    var parsed: server_.Outcome = .init(gpa);
    defer parsed.deinit();
    ws.server.parseSyntaxNow(&parsed);

    var o = try sendKeys(ws, v, "<space>f");
    defer o.deinit();
    var done = try answer(ws, o.jobs.items[0]);
    defer done.deinit();
    // geo.rs is not open: its disk preview is highlighted too.
    const first = viewOf(&done).picker.?.preview.?;
    try t.expectEqual(first.lines.len, first.spans.len);
    try t.expect(first.spans[0].len > 0);
    try t.expectEqual(@as(u32, 0), first.spans[0][0].start_byte);
    try t.expectEqual(protocol.view.SpanKind.keyword, first.spans[0][0].kind);

    // lib.rs is open: its preview uses the buffer's tree.
    var down = try sendKeys(ws, v, "<down>");
    defer down.deinit();
    const second = viewOf(&down).picker.?.preview.?;
    try t.expectEqual(second.lines.len, second.spans.len);
    try t.expect(second.spans[0].len > 0);
    try t.expectEqual(protocol.view.SpanKind.keyword, second.spans[0][0].kind);
}

test "a picker preview of another open buffer gets its highlights once parsed" {
    const ws = try Ws.create();
    defer ws.destroy();
    const v = try attach(ws, "src/lib.rs");
    _ = try attach(ws, "src/geo.rs");
    var o = try sendKeys(ws, v, "<space>f");
    defer o.deinit();
    var done = try answer(ws, o.jobs.items[0]);
    defer done.deinit();
    // geo.rs is selected: an open buffer whose tree has not been parsed yet.
    const before = viewOf(&done).picker.?.preview.?;
    try t.expectEqual(@as(usize, 0), before.spans.len);

    var parsed: server_.Outcome = .init(gpa);
    defer parsed.deinit();
    ws.server.parseSyntaxNow(&parsed);
    var refreshed = false;
    for (parsed.broadcasts.items) |b| {
        if (b.view_id != v or b.msg != .view_update) continue;
        const pv = b.msg.view_update.picker orelse continue;
        const preview = pv.preview orelse continue;
        if (preview.spans.len == preview.lines.len and preview.spans.len > 0 and preview.spans[0].len > 0) refreshed = true;
    }
    try t.expect(refreshed);
}

test "the picker keeps its shape when nothing matches" {
    const ws = try Ws.create();
    defer ws.destroy();
    const v = try attach(ws, "src/lib.rs");
    var o = try sendKeys(ws, v, "<space>f");
    defer o.deinit();
    var done = try answer(ws, o.jobs.items[0]);
    defer done.deinit();
    const before = viewOf(&done).picker.?;
    try t.expect(before.total > 0);
    try t.expect(before.preview != null);
    var none = try sendKeys(ws, v, "zqzqzqzq");
    defer none.deinit();
    const after = viewOf(&none).picker.?;
    try t.expectEqual(@as(u32, 0), after.total);
    try t.expectEqual(before.rows, after.rows);
    try t.expectEqual(@as(usize, 0), after.preview.?.lines.len);
}

test "ui.picker_rows caps the picker's rows, and so does the view's height" {
    const ws = try Ws.create();
    defer ws.destroy();
    ws.server.config.picker_rows = 2;
    const v = try attach(ws, "src/lib.rs");
    var o = try sendKeys(ws, v, "<space>f");
    defer o.deinit();
    var done = try answer(ws, o.jobs.items[0]);
    defer done.deinit();
    const p = viewOf(&done).picker.?;
    try t.expectEqual(@as(?u32, 2), p.rows);
    try t.expect(p.items.len <= 2);

    ws.server.config.picker_rows = 100;
    var more = try sendKeys(ws, v, "<down>");
    defer more.deinit();
    // A 10-row view: 9 rows of text, less the picker's edges and query line.
    try t.expect(viewOf(&more).picker.?.rows.? <= 5);
}

test "ui.picker_preview = false sends no preview" {
    const ws = try Ws.create();
    defer ws.destroy();
    ws.server.config.picker_preview = false;
    const v = try attach(ws, "src/lib.rs");
    var o = try sendKeys(ws, v, "<space>f");
    defer o.deinit();
    var done = try answer(ws, o.jobs.items[0]);
    defer done.deinit();
    try t.expectEqual(null, viewOf(&done).picker.?.preview);
}
