//! End-to-end tests for the Wasm plugin system:
//! - Backend API: dynamic language + LSP registration, inline diagnostics, and `:format`
//! - UI API: dynamic `:` command completion/execution, status messages, popups, and permissions

const std = @import("std");
const t = std.testing;
const Io = std.Io;
const posix = std.posix;
const gpa = t.allocator;
const build_options = @import("build_options");
const protocol = @import("../protocol/root.zig");
const codec = protocol.codec;
const view_ = protocol.view;
const ipc = @import("ipc.zig");
const server_ = @import("server.zig");
const services_ = @import("services.zig");
const lang = @import("../index/lang.zig");
const plugin_manifest = @import("../plugin/manifest.zig");
const server_config = @import("config.zig");

const Client = struct {
    stream: Io.net.Stream,
    rbuf: [64 * 1024]u8 = undefined,
    wbuf: [8192]u8 = undefined,
    reader: Io.net.Stream.Reader = undefined,
    writer: Io.net.Stream.Writer = undefined,
    enc: codec.Encoder,

    fn connect(path: []const u8) !*Client {
        const addr: Io.net.UnixAddress = try .init(path);
        const stream = try addr.connect(t.io);
        const c = try gpa.create(Client);
        c.* = .{ .stream = stream, .enc = .init(gpa) };
        c.reader = stream.reader(t.io, &c.rbuf);
        c.writer = stream.writer(t.io, &c.wbuf);
        return c;
    }

    fn close(c: *Client) void {
        c.enc.deinit();
        c.stream.close(t.io);
        gpa.destroy(c);
    }

    fn send(c: *Client, msg: view_.ClientMessage) !void {
        try c.enc.writeFrame(&c.writer.interface, msg);
    }

    fn recv(c: *Client) !protocol.serde.Parsed(view_.ServerMessage) {
        if (c.reader.interface.bufferedLen() == 0) {
            var fds = [_]posix.pollfd{.{ .fd = c.stream.socket.handle, .events = posix.POLL.IN, .revents = 0 }};
            if (try posix.poll(&fds, 5000) == 0) return error.Timeout;
        }
        return try codec.readMessage(view_.ServerMessage, &c.reader.interface, gpa) orelse error.EndOfStream;
    }

    fn sendKeys(c: *Client, view_id: view_.ViewId, seq: *u64, text: []const u8) !void {
        for (text) |ch| {
            seq.* += 1;
            try c.send(.{ .input = .{
                .view_id = view_id,
                .seq = seq.*,
                .event = .{ .key = .{ .code = .{ .char = .{ .cp = ch } }, .modifiers = .{} } },
            } });
        }
    }

    fn sendEnter(c: *Client, view_id: view_.ViewId, seq: *u64) !void {
        seq.* += 1;
        try c.send(.{ .input = .{
            .view_id = view_id,
            .seq = seq.*,
            .event = .{ .key = .{ .code = .enter, .modifiers = .{} } },
        } });
    }
};

const Harness = struct {
    tmp: t.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    sock_path: []const u8,
    registry: lang.LanguageRegistry,
    services: services_.Services,
    socket: *ipc.SocketServer,
    thread: ?std.Thread = null,
    sample_name: []const u8,

    fn create(with_lsp_perm: bool) !*Harness {
        return createMode(with_lsp_perm, false, false);
    }

    fn createTool() !*Harness {
        return createMode(true, true, false);
    }

    /// The plugin claims pickers and popups and may read PB_TEST_FLOAT.
    fn createClaiming() !*Harness {
        return createMode(false, false, true);
    }

    fn createMode(with_lsp_perm: bool, tool_mode: bool, claim: bool) !*Harness {
        const h = try gpa.create(Harness);
        h.* = .{
            .tmp = t.tmpDir(.{}),
            .arena = .init(gpa),
            .root = undefined,
            .sock_path = undefined,
            .registry = .builtin(gpa),
            .services = undefined,
            .socket = undefined,
            .sample_name = if (tool_mode) "sample.cpp" else "sample.fake",
        };
        errdefer {
            h.registry.deinit();
            h.arena.deinit();
            h.tmp.cleanup();
            gpa.destroy(h);
        }
        const a = h.arena.allocator();
        h.root = try h.tmp.dir.realPathFileAlloc(t.io, ".", a);
        h.sock_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/pb.sock", .{&h.tmp.sub_path});
        try h.tmp.dir.writeFile(t.io, .{ .sub_path = h.sample_name, .data = "let x = ERR;   \n" });

        h.services = .init(gpa, t.io, h.root, &h.registry);
        var srv = server_.Server.init(gpa, t.io);
        srv.setWorkspaceRoot(h.root);
        srv.config.index_enabled = false;
        srv.config.watch = false;
        srv.config.lsp_timeout_ms = 5000;
        if (tool_mode) {
            const refs = try a.alloc(server_config.LspServerRef, 1);
            refs[0] = .{ .language = "cpp", .tool = "fake-tool" };
            srv.config.lsp_server_refs = refs;
        }

        h.socket = try ipc.SocketServer.bind(gpa, t.io, h.sock_path, srv, &h.services);

        const wasm_bytes = try Io.Dir.cwd().readFileAlloc(t.io, build_options.test_plugin_wasm, gpa, .limited(4 * 1024 * 1024));
        defer gpa.free(wasm_bytes);

        const fake_abs = try Io.Dir.cwd().realPathFileAlloc(t.io, build_options.fake_lsp, a);
        var m = try plugin_manifest.Manifest.defaultForId(gpa, "test-plugin", "plugin.wasm");
        defer m.deinit(gpa);
        m.permissions.lsp = with_lsp_perm;
        if (with_lsp_perm) {
            const exec_list = try gpa.alloc([]u8, 1);
            exec_list[0] = try gpa.dupe(u8, fake_abs);
            m.permissions.exec = exec_list;
        }
        if (claim) {
            const names = try gpa.alloc([]u8, 1);
            names[0] = try gpa.dupe(u8, "PB_TEST_FLOAT");
            m.permissions.client_env = names;
        }
        const cfg_json = if (claim)
            "{\"claim\":true}"
        else if (tool_mode)
            try std.json.Stringify.valueAlloc(a, .{
                .lsp_tool = true,
                .id = "fake-tool",
                .command = fake_abs,
                .args = &[_][]const u8{},
                .root_markers = &[_][]const u8{".git"},
            }, .{})
        else
            try std.json.Stringify.valueAlloc(a, .{
                .fake_lsp = true,
                .language = "fake",
                .command = fake_abs,
                .args = &[_][]const u8{},
                .root_markers = &[_][]const u8{".git"},
            }, .{});
        try h.socket.loadPlugin(m, wasm_bytes, cfg_json);

        h.thread = try std.Thread.spawn(.{}, struct {
            fn run(s: *ipc.SocketServer) void {
                s.run() catch {};
            }
        }.run, .{h.socket});
        return h;
    }

    fn destroy(h: *Harness) void {
        h.socket.requestShutdown();
        if (h.thread) |th| th.join();
        h.socket.destroy();
        h.services.deinit();
        h.registry.deinit();
        h.arena.deinit();
        h.tmp.cleanup();
        gpa.destroy(h);
    }

    fn samplePath(h: *Harness) []const u8 {
        return std.fs.path.join(h.arena.allocator(), &.{ h.root, h.sample_name }) catch unreachable;
    }
};

test "Plugin E2E: registers language + fake LSP, displays inline diagnostics, and formats buffer" {
    if (!@hasDecl(build_options, "test_plugin_wasm")) return;
    const h = try Harness.create(true);
    defer h.destroy();

    const c = try Client.connect(h.sock_path);
    defer c.close();

    try c.send(.{ .hello = .{ .protocol_version = view_.protocol_version, .client_name = "test" } });
    try c.send(.{ .attach_view = .{
        .document = h.samplePath(),
        .size = .{ .width = 80, .height = 24 },
    } });

    var view_id: view_.ViewId = undefined;
    var got_attach = false;
    var got_inline_diag = false;
    for (0..30) |_| {
        const msg = try c.recv();
        defer msg.deinit();
        switch (msg.value) {
            .view_attached => |va| {
                view_id = va.view_id;
                got_attach = true;
            },
            .view_update => |vu| {
                for (vu.line_ops) |op| switch (op) {
                    .splice => |sp| for (sp.insert) |line| {
                        if (line.diagnostic) |d| {
                            if (d.severity == .@"error" and std.mem.indexOf(u8, d.message, "found ERR") != null) {
                                got_inline_diag = true;
                            }
                        }
                    },
                };
                if (got_attach and got_inline_diag) break;
            },
            else => {},
        }
    }
    try t.expect(got_attach);
    try t.expect(got_inline_diag);

    // Run `:format` and verify trailing spaces are removed by fake_lsp's textDocument/formatting.
    var seq: u64 = 0;
    try c.sendKeys(view_id, &seq, ":format");
    try c.sendEnter(view_id, &seq);

    var got_formatted = false;
    for (0..40) |_| {
        const msg = try c.recv();
        defer msg.deinit();
        if (msg.value == .view_update) {
            for (msg.value.view_update.line_ops) |op| switch (op) {
                .splice => |sp| for (sp.insert) |line| {
                    if (std.mem.eql(u8, line.text, "let x = ERR;")) {
                        got_formatted = true;
                    }
                },
            };
            if (got_formatted) break;
        }
    }
    try t.expect(got_formatted);
}

test "Plugin E2E: lsp.servers links a language to a plugin-registered tool" {
    if (!@hasDecl(build_options, "test_plugin_wasm")) return;
    const h = try Harness.createTool();
    defer h.destroy();

    const c = try Client.connect(h.sock_path);
    defer c.close();

    try c.send(.{ .hello = .{ .protocol_version = view_.protocol_version, .client_name = "test" } });
    try c.send(.{ .attach_view = .{
        .document = h.samplePath(),
        .size = .{ .width = 80, .height = 24 },
    } });

    var got_attach = false;
    var got_inline_diag = false;
    for (0..30) |_| {
        const msg = try c.recv();
        defer msg.deinit();
        switch (msg.value) {
            .view_attached => got_attach = true,
            .view_update => |vu| {
                for (vu.line_ops) |op| switch (op) {
                    .splice => |sp| for (sp.insert) |line| {
                        if (line.diagnostic) |d| {
                            if (d.severity == .@"error" and std.mem.indexOf(u8, d.message, "found ERR") != null) {
                                got_inline_diag = true;
                            }
                        }
                    },
                };
                if (got_attach and got_inline_diag) break;
            },
            else => {},
        }
    }
    try t.expect(got_attach);
    try t.expect(got_inline_diag);
}

test "Plugin E2E: UI API command completion, status, popup, and lsp permission denial" {
    if (!@hasDecl(build_options, "test_plugin_wasm")) return;
    const h = try Harness.create(false);
    defer h.destroy();

    const c = try Client.connect(h.sock_path);
    defer c.close();

    try c.send(.{ .hello = .{ .protocol_version = view_.protocol_version, .client_name = "test" } });
    try c.send(.{ .attach_view = .{
        .document = h.samplePath(),
        .size = .{ .width = 80, .height = 24 },
    } });

    // Without lsp permission, backend.register_lsp must have been denied during loadPlugin.
    try t.expectEqual(@as(usize, 0), h.socket.plugins.?.lsp_specs.items.len);

    var view_id: view_.ViewId = undefined;
    for (0..10) |_| {
        const msg = try c.recv();
        defer msg.deinit();
        if (msg.value == .view_attached) {
            view_id = msg.value.view_attached.view_id;
            break;
        }
    }

    // Type `:he` and verify plugin command `hello` appears in prompt completions.
    var seq: u64 = 0;
    try c.sendKeys(view_id, &seq, ":he");

    var saw_completion = false;
    for (0..20) |_| {
        const msg = try c.recv();
        defer msg.deinit();
        if (msg.value == .view_update) {
            if (msg.value.view_update.prompt) |pr| {
                for (pr.completions) |comp| {
                    if (std.mem.eql(u8, comp.label, "hello")) saw_completion = true;
                }
                if (std.mem.eql(u8, pr.input, "he")) break;
            }
        }
    }
    try t.expect(saw_completion);

    // Finish `:hello` and confirm status + popup arrive from the Wasm plugin worker thread.
    try c.sendKeys(view_id, &seq, "llo");
    try c.sendEnter(view_id, &seq);

    var saw_status = false;
    var saw_popup = false;
    for (0..40) |_| {
        const msg = try c.recv();
        defer msg.deinit();
        if (msg.value == .view_update) {
            if (msg.value.view_update.status_message) |st| {
                if (std.mem.eql(u8, st, "hello from wasm")) saw_status = true;
            }
            if (msg.value.view_update.popup) |pop| {
                if (pop.lines.len == 2 and std.mem.eql(u8, pop.lines[0], "Popup from Wasm")) saw_popup = true;
            }
            if (saw_status and saw_popup) break;
        }
    }
    try t.expect(saw_status);
    try t.expect(saw_popup);
}

test "Plugin E2E: the official icons plugin puts icons in the file picker" {
    if (!@hasDecl(build_options, "icons_wasm")) return;
    const h = try Harness.create(false);
    defer h.destroy();

    // The official theme is embedded in the plugin and registered during `pb_init`.
    const wasm = try Io.Dir.cwd().readFileAlloc(t.io, build_options.icons_wasm, gpa, .limited(4 * 1024 * 1024));
    defer gpa.free(wasm);
    var manifest = try plugin_manifest.Manifest.defaultForId(gpa, "icons", "plugin.wasm");
    defer manifest.deinit(gpa);
    try h.socket.loadPlugin(manifest, wasm, "{}");
    try t.expectEqualStrings("Zed (Default)", h.socket.server.activeIconTheme().?.name);

    try h.tmp.dir.writeFile(t.io, .{ .sub_path = "zed.rs", .data = "fn main() {}\n" });
    try h.tmp.dir.writeFile(t.io, .{ .sub_path = "page-toc.js", .data = "console.log(1);\n" });
    try h.tmp.dir.writeFile(t.io, .{ .sub_path = "general.css", .data = "body {}\n" });
    try h.tmp.dir.writeFile(t.io, .{ .sub_path = "docs.yml", .data = "name: docs\n" });

    const c = try Client.connect(h.sock_path);
    defer c.close();
    try c.send(.{ .hello = .{ .protocol_version = view_.protocol_version, .client_name = "test" } });
    try c.send(.{ .attach_view = .{
        .document = h.samplePath(),
        .size = .{ .width = 80, .height = 24 },
    } });

    var view_id: view_.ViewId = undefined;
    for (0..10) |_| {
        const msg = try c.recv();
        defer msg.deinit();
        if (msg.value == .view_attached) {
            view_id = msg.value.view_attached.view_id;
            break;
        }
    }

    var seq: u64 = 0;
    try c.sendKeys(view_id, &seq, ":files");
    try c.sendEnter(view_id, &seq);
    var held: ?protocol.serde.Parsed(view_.ServerMessage) = null;
    for (0..60) |_| {
        const msg = try c.recv();
        if (msg.value == .view_update) {
            if (msg.value.view_update.picker) |picker| {
                if (!picker.loading and picker.items.len >= 4) {
                    held = msg;
                    break;
                }
            }
        }
        msg.deinit();
    }
    try t.expect(held != null);
    defer held.?.deinit();
    const picker = held.?.value.view_update.picker.?;
    var saw_rs = false;
    var saw_js = false;
    var saw_css = false;
    var saw_yml = false;
    var saw_default = false;
    var glyphs: std.StringHashMapUnmanaged(void) = .empty;
    defer glyphs.deinit(gpa);
    for (picker.items) |item| {
        try t.expect(item.icon != null);
        try t.expect(item.icon.?.glyph.len > 0);
        try t.expect(item.icon.?.color != null);
        try glyphs.put(gpa, item.icon.?.glyph, {});
        if (std.mem.eql(u8, item.label, "zed.rs")) saw_rs = true;
        if (std.mem.eql(u8, item.label, "page-toc.js")) saw_js = true;
        if (std.mem.eql(u8, item.label, "general.css")) saw_css = true;
        if (std.mem.eql(u8, item.label, "docs.yml")) saw_yml = true;
        if (std.mem.eql(u8, item.label, "sample.fake")) saw_default = true;
    }
    try t.expect(saw_rs and saw_js and saw_css and saw_yml and saw_default);
    // Rust, JavaScript, and the fallback each get their own icon.
    try t.expect(glyphs.count() >= 4);

    // Close the file picker before typing a command.
    seq += 1;
    try c.send(.{ .input = .{
        .view_id = view_id,
        .seq = seq,
        .event = .{ .key = .{ .code = .escape, .modifiers = .{} } },
    } });
    // `:icons` lists the theme the plugin registered.
    try c.sendKeys(view_id, &seq, ":icons");
    try c.sendEnter(view_id, &seq);
    var saw_theme_picker = false;
    for (0..40) |_| {
        const msg = try c.recv();
        defer msg.deinit();
        if (msg.value == .view_update) {
            const p = msg.value.view_update.picker orelse continue;
            if (std.mem.eql(u8, p.title, "icon themes")) {
                try t.expectEqual(@as(usize, 1), p.items.len);
                try t.expectEqualStrings("Zed (Default)", p.items[0].label);
                saw_theme_picker = true;
                break;
            }
        }
    }
    try t.expect(saw_theme_picker);
}

test "Plugin E2E: picker open -> Enter -> picker_select callback and cleanup" {
    if (!@hasDecl(build_options, "test_plugin_wasm")) return;
    const h = try Harness.create(false);
    defer h.destroy();

    const c = try Client.connect(h.sock_path);
    defer c.close();

    try c.send(.{ .hello = .{ .protocol_version = view_.protocol_version, .client_name = "test" } });
    try c.send(.{ .attach_view = .{
        .document = h.samplePath(),
        .size = .{ .width = 80, .height = 24 },
    } });

    var view_id: view_.ViewId = undefined;
    for (0..10) |_| {
        const msg = try c.recv();
        defer msg.deinit();
        if (msg.value == .view_attached) {
            view_id = msg.value.view_attached.view_id;
            break;
        }
    }

    // Hyphenated command completion (`:open-` -> `open-picker`).
    var seq: u64 = 0;
    try c.sendKeys(view_id, &seq, ":open-");
    var saw_hyphen_completion = false;
    for (0..20) |_| {
        const msg = try c.recv();
        defer msg.deinit();
        if (msg.value == .view_update) {
            if (msg.value.view_update.prompt) |pr| {
                for (pr.completions) |comp| {
                    if (std.mem.eql(u8, comp.label, "open-picker")) saw_hyphen_completion = true;
                }
                if (std.mem.eql(u8, pr.input, "open-")) break;
            }
        }
    }
    try t.expect(saw_hyphen_completion);

    // Run `:open-picker` and wait for the picker to appear.
    try c.sendKeys(view_id, &seq, "picker");
    try c.sendEnter(view_id, &seq);

    var saw_picker = false;
    for (0..40) |_| {
        const msg = try c.recv();
        defer msg.deinit();
        if (msg.value == .view_update) {
            if (msg.value.view_update.picker) |pk| {
                if (std.mem.eql(u8, pk.title, "Wasm Picker") and pk.items.len == 2) {
                    saw_picker = true;
                    break;
                }
            }
        }
    }
    try t.expect(saw_picker);

    // Press Enter to select the first item ("a") and confirm picker closes and callback runs.
    try c.sendEnter(view_id, &seq);

    var picker_closed = false;
    var saw_picked_status = false;
    for (0..40) |_| {
        const msg = try c.recv();
        defer msg.deinit();
        if (msg.value == .view_update) {
            if (msg.value.view_update.picker == null) picker_closed = true;
            if (msg.value.view_update.status_message) |st| {
                if (std.mem.eql(u8, st, "picked:42:a")) saw_picked_status = true;
            }
            if (picker_closed and saw_picked_status) break;
        }
    }
    try t.expect(picker_closed);
    try t.expect(saw_picked_status);
}

test "Plugin E2E: pb_init trap rolls back language, LSP, formats, and commands" {
    if (!@hasDecl(build_options, "test_plugin_wasm")) return;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const sock_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/pb.sock", .{&tmp.sub_path});
    var registry: lang.LanguageRegistry = .builtin(gpa);
    defer registry.deinit();
    var services: services_.Services = .init(gpa, t.io, root, &registry);
    defer services.deinit();

    var srv = server_.Server.init(gpa, t.io);
    srv.setWorkspaceRoot(root);
    srv.config.index_enabled = false;
    srv.config.watch = false;

    const socket = try ipc.SocketServer.bind(gpa, t.io, sock_path, srv, &services);
    defer socket.destroy();

    const wasm_bytes = try Io.Dir.cwd().readFileAlloc(t.io, build_options.test_plugin_wasm, gpa, .limited(4 * 1024 * 1024));
    defer gpa.free(wasm_bytes);

    const fake_abs = try Io.Dir.cwd().realPathFileAlloc(t.io, build_options.fake_lsp, a);
    var m = try plugin_manifest.Manifest.defaultForId(gpa, "trapping-plugin", "plugin.wasm");
    defer m.deinit(gpa);
    m.permissions.lsp = true;
    const exec_list = try gpa.alloc([]u8, 1);
    exec_list[0] = try gpa.dupe(u8, fake_abs);
    m.permissions.exec = exec_list;
    const cfg_json = try std.json.Stringify.valueAlloc(a, .{
        .fake_lsp = true,
        .lsp_tool = true,
        .trap_init = true,
        .language = "fake",
        .command = fake_abs,
        .args = &[_][]const u8{},
        .root_markers = &[_][]const u8{".git"},
    }, .{});

    try t.expectError(error.Trap, socket.loadPlugin(m, wasm_bytes, cfg_json));
    try t.expectEqual(@as(usize, 0), socket.plugins.?.lsp_specs.items.len);
    try t.expectEqual(@as(usize, 0), socket.plugins.?.lsp_tools.items.len);
    try t.expectEqual(@as(usize, 0), socket.plugins.?.formats.items.len);
    try t.expectEqual(@as(?[]const u8, null), socket.server.lang_registry.languageForPath("sample.fake"));
    try t.expectEqual(@as(usize, 0), socket.server.plugin_commands.items.len);
}

test "Plugin Server: applyTextEdits errors and no-op indicator/status deduplication" {
    var srv = server_.Server.init(gpa, t.io);
    defer srv.deinit();

    var attach_out = srv.handle(.{ .attach_view = .{
        .document = null,
        .size = .{ .width = 80, .height = 24 },
    } });
    defer attach_out.deinit();

    var o: server_.Outcome = .init(gpa);
    defer o.deinit();

    const missing_id: view_.DocumentId = @fromBackingInt(999);
    try t.expectError(error.DocumentNotFound, srv.applyTextEdits(&o, missing_id, &.{}));

    const vdoc = srv.openVirtualBuffer(&o, null, "*ro*", "immutable\n", true).?;
    try t.expectError(error.ReadOnly, srv.applyTextEdits(&o, vdoc, &.{}));

    // Repeated identical indicator or status updates should not broadcast redundant diffs.
    var o1: server_.Outcome = .init(gpa);
    defer o1.deinit();
    srv.setPluginIndicator(&o1, "p", "ind", "ready", .normal, null);
    try t.expect(o1.broadcasts.items.len > 0);

    var o2: server_.Outcome = .init(gpa);
    defer o2.deinit();
    srv.setPluginIndicator(&o2, "p", "ind", "ready", .normal, null);
    try t.expectEqual(@as(usize, 0), o2.broadcasts.items.len);

    var o3: server_.Outcome = .init(gpa);
    defer o3.deinit();
    try t.expect(srv.setStatusForView(&o3, null, "same status"));
    try t.expect(o3.broadcasts.items.len > 0);

    var o4: server_.Outcome = .init(gpa);
    defer o4.deinit();
    try t.expect(srv.setStatusForView(&o4, null, "same status"));
    try t.expectEqual(@as(usize, 0), o4.broadcasts.items.len);
}

test "Plugin Server: :format discards stale edits when buffer changes while in flight" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "race.txt", .data = "let x = 1;   \n" });
    const file_path = try std.fs.path.join(gpa, &.{ root, "race.txt" });
    defer gpa.free(file_path);

    var srv = server_.Server.init(gpa, t.io);
    defer srv.deinit();
    srv.setWorkspaceRoot(root);

    var attach_out = srv.handle(.{ .attach_view = .{
        .document = file_path,
        .size = .{ .width = 80, .height = 24 },
    } });
    defer attach_out.deinit();
    const view_id = srv.views.keys()[0];

    // Type `:format<Enter>` to queue an in-flight format job.
    var seq: u64 = 0;
    for (":format") |ch| {
        seq += 1;
        var out = srv.handle(.{ .input = .{
            .view_id = view_id,
            .seq = seq,
            .event = .{ .key = .{ .code = .{ .char = .{ .cp = ch } }, .modifiers = .{} } },
        } });
        out.deinit();
    }
    seq += 1;
    var fmt_out = srv.handle(.{ .input = .{
        .view_id = view_id,
        .seq = seq,
        .event = .{ .key = .{ .code = .enter, .modifiers = .{} } },
    } });
    defer fmt_out.deinit();

    var format_token: ?u64 = null;
    for (fmt_out.jobs.items) |job| {
        if (job == .view and job.view.request == .format) {
            format_token = job.view.token;
        }
    }
    try t.expect(format_token != null);

    // Edit the buffer before the format response arrives (enter insert mode, type "X", escape).
    const doc_id = srv.views.get(view_id).?.document_id;
    var edit_out: server_.Outcome = .init(gpa);
    defer edit_out.deinit();
    const user_edit = [_]@import("../lsp/manager.zig").TextEdit{.{
        .start = @import("../rope/rope.zig").Point.init(0, 0),
        .end = @import("../rope/rope.zig").Point.init(0, 0),
        .new_text = "/*user*/ ",
    }};
    _ = try srv.applyTextEdits(&edit_out, doc_id, &user_edit);

    // Deliver the now-stale format edits computed against the pre-edit coordinates.
    var fin_out: server_.Outcome = .init(gpa);
    defer fin_out.deinit();
    const stale_edit = [_]@import("../lsp/manager.zig").TextEdit{.{
        .start = @import("../rope/rope.zig").Point.init(0, 10),
        .end = @import("../rope/rope.zig").Point.init(0, 13),
        .new_text = "",
    }};
    srv.finishViewQuery(&fin_out, view_id, format_token.?, .{ .format = .{ .edits = &stale_edit } });

    // Buffer must keep the user's edit untouched and report the stale format status.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const text = srv.documentText(arena_state.allocator(), doc_id, null, null).?;
    try t.expectEqualStrings("/*user*/ let x = 1;   \n", text);
    try t.expectEqualStrings("buffer changed; :format again", srv.views.get(view_id).?.status_message.?);
}

/// Reads until a view update satisfies `ok`.
fn waitUpdate(c: *Client, ctx: anytype, ok: fn (@TypeOf(ctx), view_.ViewDiff) bool) !void {
    for (0..60) |_| {
        const msg = try c.recv();
        defer msg.deinit();
        if (msg.value == .view_update and ok(ctx, msg.value.view_update)) return;
    }
    return error.NoSuchUpdate;
}

fn attachTo(c: *Client, attach: @FieldType(view_.ClientMessage, "attach_view")) !view_.ViewId {
    try c.send(.{ .hello = .{ .protocol_version = view_.protocol_version, .client_name = "test" } });
    try c.send(.{ .attach_view = attach });
    for (0..10) |_| {
        const msg = try c.recv();
        defer msg.deinit();
        if (msg.value == .view_attached) return msg.value.view_attached.view_id;
    }
    return error.NotAttached;
}

fn waitDetached(c: *Client) !void {
    for (0..60) |_| {
        const msg = try c.recv();
        defer msg.deinit();
        if (msg.value == .view_detached) return;
    }
    return error.NotDetached;
}

const test_size: view_.ViewportSize = .{ .width = 80, .height = 24 };

fn showsPicker(_: void, d: view_.ViewDiff) bool {
    return d.picker != null and d.picker.?.items.len == 2;
}
fn showsPopup(_: void, d: view_.ViewDiff) bool {
    return d.popup != null and d.popup.?.lines.len == 2;
}
fn hasStatus(want: []const u8, d: view_.ViewDiff) bool {
    // The editor's own client never draws what the float shows.
    if (d.picker != null or d.popup != null) return false;
    return if (d.status_message) |m| std.mem.eql(u8, m, want) else false;
}

test "Plugin E2E: a claimed picker and popup show in a float client" {
    if (!@hasDecl(build_options, "test_plugin_wasm")) return;
    const h = try Harness.createClaiming();
    defer h.destroy();
    const c = try Client.connect(h.sock_path);
    defer c.close();
    const id = try attachTo(c, .{ .document = h.samplePath(), .size = test_size });
    try c.send(.{ .client_env = .{ .view_id = id, .vars = &.{
        .{ .name = "PB_TEST_FLOAT", .value = "1" },
        .{ .name = "PB_TEST_SECRET", .value = "x" },
    } } });

    // The float gets the picker; what is typed there picks in the parent view.
    var seq: u64 = 0;
    try c.sendKeys(id, &seq, ":open-picker");
    try c.sendEnter(id, &seq);
    var float_seq: u64 = 0;
    {
        try waitSurface(h, id);
        const f = try Client.connect(h.sock_path);
        defer f.close();
        const fid = try attachTo(f, .{ .document = null, .size = test_size, .float_of = id });
        try waitUpdate(f, {}, showsPicker);
        try f.sendKeys(fid, &float_seq, "bet");
        try f.sendEnter(fid, &float_seq);
        try waitDetached(f);
    }
    try waitUpdate(c, @as([]const u8, "picked:42:b"), hasStatus);

    // Closing the float's window cancels what it showed.
    try c.sendKeys(id, &seq, ":open-picker");
    try c.sendEnter(id, &seq);
    try waitSurface(h, id);
    {
        const f = try Client.connect(h.sock_path);
        defer f.close();
        _ = try attachTo(f, .{ .document = null, .size = test_size, .float_of = id });
        try waitUpdate(f, {}, showsPicker);
    }
    try waitClosed(h, id);

    // A popup, closed from the float.
    try c.sendKeys(id, &seq, ":hello");
    try c.sendEnter(id, &seq);
    try waitSurface(h, id);
    const f = try Client.connect(h.sock_path);
    defer f.close();
    const fid = try attachTo(f, .{ .document = null, .size = test_size, .float_of = id });
    try waitUpdate(f, {}, showsPopup);
    try f.sendKeys(fid, &float_seq, "jq");
    try waitDetached(f);
    try waitClosed(h, id);

    // With nothing open, a float that comes late is sent away.
    const late = try Client.connect(h.sock_path);
    defer late.close();
    _ = try attachTo(late, .{ .document = null, .size = test_size, .float_of = id });
    try waitDetached(late);

    // A float goes with the view it belongs to.
    try c.sendKeys(id, &seq, ":open-picker");
    try c.sendEnter(id, &seq);
    try waitSurface(h, id);
    const last = try Client.connect(h.sock_path);
    defer last.close();
    _ = try attachTo(last, .{ .document = null, .size = test_size, .float_of = id });
    try waitUpdate(last, {}, showsPicker);
    try c.send(.{ .detach_view = .{ .view_id = id } });
    try waitDetached(last);
}

test "Plugin E2E: an overlay its plugin declines is drawn in the view" {
    if (!@hasDecl(build_options, "test_plugin_wasm")) return;
    const h = try Harness.createClaiming();
    defer h.destroy();
    const c = try Client.connect(h.sock_path);
    defer c.close();
    const id = try attachTo(c, .{ .document = h.samplePath(), .size = test_size });
    var seq: u64 = 0;
    try c.sendKeys(id, &seq, ":open-picker");
    try c.sendEnter(id, &seq);
    try waitUpdate(c, {}, showsPicker);
}

test "Plugin E2E: an overlay whose window never attaches is drawn in the view" {
    if (!@hasDecl(build_options, "test_plugin_wasm")) return;
    const h = try Harness.createClaiming();
    defer h.destroy();
    const c = try Client.connect(h.sock_path);
    defer c.close();
    const id = try attachTo(c, .{ .document = h.samplePath(), .size = test_size });
    try c.send(.{ .client_env = .{ .view_id = id, .vars = &.{.{ .name = "PB_TEST_FLOAT", .value = "1" }} } });
    var seq: u64 = 0;
    try c.sendKeys(id, &seq, ":open-picker");
    try c.sendEnter(id, &seq);
    try waitUpdate(c, {}, showsPicker);
}

test "Plugin E2E: an overlay whose plugin does not answer is drawn in the view" {
    if (!@hasDecl(build_options, "test_plugin_wasm")) return;
    const h = try Harness.createClaiming();
    defer h.destroy();
    const c = try Client.connect(h.sock_path);
    defer c.close();
    const id = try attachTo(c, .{ .document = h.samplePath(), .size = test_size });
    try c.send(.{ .client_env = .{ .view_id = id, .vars = &.{.{ .name = "PB_TEST_FLOAT", .value = "hang" }} } });
    var seq: u64 = 0;
    const started = Io.Clock.Timestamp.now(t.io, .awake);
    try c.sendKeys(id, &seq, ":open-picker");
    try c.sendEnter(id, &seq);
    try waitUpdate(c, {}, showsPicker);
    // Well before the host gives up on the call, after 15 s.
    try t.expect(started.untilNow(t.io).raw.toMilliseconds() < 10_000);

    // A window that attaches after that still takes the overlay over.
    const late = try Client.connect(h.sock_path);
    defer late.close();
    _ = try attachTo(late, .{ .document = null, .size = test_size, .float_of = id });
    try waitUpdate(late, {}, showsPicker);
}

fn surfaceOf(h: *Harness, id: view_.ViewId) ?server_.Surface {
    h.socket.server_mutex.lockUncancelable(t.io);
    defer h.socket.server_mutex.unlock(t.io);
    return h.socket.server.views.get(id).?.surface;
}

fn waitSurface(h: *Harness, id: view_.ViewId) !void {
    for (0..200) |_| {
        if (surfaceOf(h, id) != null) return;
        try Io.sleep(t.io, .fromMilliseconds(10), .awake);
    }
    return error.NothingOpened;
}

fn waitClosed(h: *Harness, id: view_.ViewId) !void {
    for (0..200) |_| {
        if (surfaceOf(h, id) == null) return;
        try Io.sleep(t.io, .fromMilliseconds(10), .awake);
    }
    return error.StillOpen;
}

fn sendKeys(s: *server_.Server, view_id: view_.ViewId, keys: []const u8) !void {
    const events = try protocol.input.parseKeyNotation(gpa, keys);
    defer gpa.free(events);
    for (events, 1..) |ev, seq| {
        var o = s.handle(.{ .input = .{ .view_id = view_id, .seq = seq, .event = .{ .key = ev } } });
        o.deinit();
    }
}

const notebook_empty = "{\"cells\":[],\"metadata\":{},\"nbformat\":4,\"nbformat_minor\":5}\n";

test "Plugin: the notebook plugin reads and writes .ipynb through its format" {
    if (!@hasDecl(build_options, "notebook_wasm")) return;
    const plugin_host = @import("../plugin/host.zig");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", gpa);
    defer gpa.free(root);

    var plugins = plugin_host.Manager.init(gpa, t.io, root, .{});
    defer plugins.deinit();
    const wasm = try Io.Dir.cwd().readFileAlloc(t.io, build_options.notebook_wasm, gpa, .limited(4 * 1024 * 1024));
    defer gpa.free(wasm);
    var manifest = try plugin_manifest.Manifest.defaultForId(gpa, "notebook", "plugin.wasm");
    defer manifest.deinit(gpa);
    try plugins.loadPlugin(manifest, wasm, "{}");

    var server: server_.Server = .init(gpa, t.io);
    defer server.deinit();
    server.formats = &plugins;
    var o: server_.Outcome = .init(gpa);
    defer o.deinit();

    try tmp.dir.writeFile(t.io, .{ .sub_path = "a.ipynb", .data =
        \\{"cells":[{"cell_type":"code","execution_count":null,"metadata":{},"outputs":[],"source":["1+1"]}],"metadata":{},"nbformat":4,"nbformat_minor":4}
    });
    const path = try std.fs.path.join(gpa, &.{ root, "a.ipynb" });
    defer gpa.free(path);
    var why: []const u8 = "";
    const doc = try server.openFile(&o, path, &why);
    const opened = server.document(doc).?.text(gpa);
    defer gpa.free(opened);
    try t.expectEqualStrings("# %%\n1+1\n", opened);

    _ = server.setBlock(&o, "notebook", doc, null, .{
        .line = 0,
        .until = "# %%",
        .lines = &.{.{ .text = "2" }},
        .data =
        \\{"execution_count":1,"outputs":[{"data":{"text/plain":["2"]},"execution_count":1,"metadata":{},"output_type":"execute_result"}]}
        ,
    }).?;
    try server.saveDocument(&o, doc, &why);
    const saved = try tmp.dir.readFileAlloc(t.io, "a.ipynb", gpa, .limited(64 * 1024));
    defer gpa.free(saved);
    try t.expect(std.mem.indexOf(u8, saved, "\"execution_count\": 1") != null);
    try t.expect(std.mem.indexOf(u8, saved, "\"text/plain\"") != null);

    // Another plugin's block is none of the format's business: it neither makes the buffer
    // modified nor reaches the codec, whose JSON it is not.
    _ = server.setBlock(&o, "other", doc, null, .{ .line = 0, .data = "not json" }).?;
    try t.expect(!server.documents.get(doc).?.blocks_dirty);
    _ = server.setBlock(&o, "notebook", doc, null, .{ .line = 0, .data = "" }).?;
    try server.saveDocument(&o, doc, &why);

    // A file the format cannot read now (a merge's conflict markers) is not written over.
    const conflicted = try std.mem.concat(gpa, u8, &.{ "<<<<<<< HEAD\n", saved });
    defer gpa.free(conflicted);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a.ipynb", .data = conflicted });
    _ = server.setBlock(&o, "notebook", doc, null, .{ .line = 0, .data = "" }).?;
    if (server.saveDocument(&o, doc, &why)) |_| return error.TestUnexpectedResult else |_| {}
    const untouched = try tmp.dir.readFileAlloc(t.io, "a.ipynb", gpa, .limited(64 * 1024));
    defer gpa.free(untouched);
    try t.expectEqualStrings(conflicted, untouched);

    // Views get cells: never a marker, the prompt from the block, a line number per cell.
    try tmp.dir.writeFile(t.io, .{ .sub_path = "c.ipynb", .data =
        \\{"cells":[{"cell_type":"code","execution_count":7,"metadata":{},"outputs":[{"name":"stdout","output_type":"stream","text":["out"]}],"source":["1"]},
        \\{"cell_type":"markdown","metadata":{},"source":["it's (\n","b"]}],"metadata":{},"nbformat":4,"nbformat_minor":4}
    });
    const cells = try std.fs.path.join(gpa, &.{ root, "c.ipynb" });
    defer gpa.free(cells);
    server.config.dialect = .vim;
    server.setLspTracking(true);
    var attached = server.handle(.{ .attach_view = .{ .document = cells, .size = .{ .width = 40, .height = 20 } } });
    defer attached.deinit();
    const v = attached.attached_view.?;
    var diff = server.fullViewDiff(o.arena(), v).?;
    const lines = diff.line_ops[0].splice.insert;
    try t.expectEqualStrings("[7]", lines[0].text);
    try t.expectEqual(.head, lines[0].cell.?.part);
    try t.expectEqual(1, lines[1].cell.?.number);
    try t.expectEqual(.frame, lines[1].below[0].style);
    try t.expectEqualStrings("out", lines[1].below[1].text);
    try t.expectEqual(.gap, lines[2].cell.?.part);
    try t.expectEqualStrings("Markdown", lines[3].text);
    try t.expectEqualStrings("it's (", lines[4].text);
    try t.expectEqual(2, lines[5].cell.?.number);
    try t.expectEqual(protocol.view.TextPoint{ .line = 1, .column_byte = 0 }, diff.selections[0].cursor);
    // Language servers see the markdown as comments.
    const syncs = server.takeLspSync();
    defer {
        for (syncs) |*sync| sync.deinit(gpa);
        gpa.free(syncs);
    }
    for (syncs) |sync| if (std.mem.eql(u8, sync.open.path, cells))
        try t.expectEqualStrings("# %%\n1\n\n# %% [markdown]\n#t's (\n#\n", sync.open.masked.?);

    // The cursor passes over what is between cells, and a marker cannot be joined.
    try sendKeys(&server, v, "j");
    diff = server.fullViewDiff(o.arena(), v).?;
    try t.expectEqual(4, diff.selections[0].cursor.line);
    try sendKeys(&server, v, "i<backspace><esc>k");
    diff = server.fullViewDiff(o.arena(), v).?;
    try t.expectEqual(1, diff.selections[0].cursor.line);
    // And back the way it came.
    for ([_]u32{ 4, 1, 4, 1 }, "jkjk") |want, key| {
        try sendKeys(&server, v, &[_]u8{key});
        try t.expectEqual(want, server.fullViewDiff(o.arena(), v).?.selections[0].cursor.line);
    }
    // A cell always has a line and a blank one under it, and one undo brings back what it had.
    const id = server.path_index.get(cells).?;
    const original = "# %%\n1\n\n# %% [markdown]\nit's (\nb\n";
    const emptied = "# %%\n\n\n# %% [markdown]\nit's (\nb\n";
    for ([_]struct { []const u8, []const u8 }{
        .{ "dd", emptied },
        .{ "u", original },
        .{ "dddd", emptied },
        .{ "uu", original },
        // What is typed in a cleared cell stays in it.
        .{ "ddix<ret>y<esc>", "# %%\nx\ny\n\n# %% [markdown]\nit's (\nb\n" },
        .{ "uu", original },
        .{ "dddj", emptied },
        // Nothing takes the marker of the next cell, which is not shown, with a line.
        .{ "d2j", emptied },
        .{ "uu", original },
        .{ "3J", original },
        .{ "<C-r>", original },
        .{ "c2j<esc>", original },
        // A selection is the user's to delete, markers and all.
        .{ "Vjjd", "# %%\nit's (\nb\n" },
        .{ "u", original },
        .{ ":%s/%%/x/g<ret>", original },
        // Paragraphs end at markers, so they take a cell's text and never its marker.
        .{ "ggdip", emptied },
        .{ "u", original },
        .{ "ggdap", emptied },
        .{ "u", original },
        .{ "ggcipz<esc>", "# %%\nz\n\n# %% [markdown]\nit's (\nb\n" },
        .{ "u", original },
        .{ "Gdip", "# %%\n1\n\n# %% [markdown]\n" },
        .{ "u", original },
        // As at the end of any file, `cip` takes the last line break.
        .{ "Gcipz<esc>", "# %%\n1\n\n# %% [markdown]\nz" },
        .{ "u", original },
        // A blank line's paragraph stops at the marker below it.
        .{ "ggo<ret><esc>cipZ<esc>", "# %%\n1\n\nZ\n\n# %% [markdown]\nit's (\nb\n" },
        .{ "uu", original },
        .{ "ggyipP", "# %%\n1\n1\n\n# %% [markdown]\nit's (\nb\n" },
        .{ "u", original },
    }) |case| {
        try sendKeys(&server, v, case[0]);
        const now = server.document(id).?.text(gpa);
        defer gpa.free(now);
        t.expectEqualStrings(case[1], now) catch |e| {
            std.debug.print("after {s}\n", .{case[0]});
            return e;
        };
    }
    // Emacs kills keep to the cell too, unless they take a region.
    try sendKeys(&server, v, "gg:dialect emacs<ret>");
    for ([_]struct { []const u8, []const u8 }{
        .{ "<C-k>", emptied },
        .{ "<C-k><C-k><C-d>", emptied },
        .{ "xy", "# %%\nxy\n\n# %% [markdown]\nit's (\nb\n" },
        .{ "<C-a><C-k>", emptied },
        .{ "<C-/>", "# %%\nxy\n\n# %% [markdown]\nit's (\nb\n" },
        .{ "<C-/>", emptied },
        .{ "1<C-a><C-space><C-n><C-n><C-n><C-w>", "# %%\nit's (\nb\n" },
        .{ "<C-/>", original },
        // With a region too: only `C-w` takes it. The point goes to the second marker.
        .{ "<C-x>h<C-x><C-x><C-p><C-p><C-p><C-k>", original },
        .{ "<C-x>h<C-x><C-x><C-p><C-p><C-p><C-d>", original },
        .{ "<C-x>h<C-x><C-x><C-p><C-p><C-p><A-d>", original },
        .{ "<C-x>h<C-x><C-x><C-p><C-p><C-p><A-u>", original },
        .{ "<C-x>h<C-x><C-x><C-p><C-p><C-p><C-w>", "# %% [markdown]\nit's (\nb\n" },
        .{ "<C-/>", original },
    }) |case| {
        try sendKeys(&server, v, case[0]);
        const now = server.document(id).?.text(gpa);
        defer gpa.free(now);
        t.expectEqualStrings(case[1], now) catch |e| {
            std.debug.print("after {s}\n", .{case[0]});
            return e;
        };
    }
    try sendKeys(&server, v, "<A-x>dialect vim<ret>");
    // Saved as Python, the markdown is a comment; as a notebook, text again. Undo does not
    // take the comments back.
    try sendKeys(&server, v, "ggA2<esc>");
    for ([_][]const u8{ "py", "ipynb" }) |ext| {
        const line = try std.fmt.allocPrint(gpa, ":w {s}/d.{s}<ret>", .{ root, ext });
        defer gpa.free(line);
        try sendKeys(&server, v, line);
        if (std.mem.eql(u8, ext, "py")) {
            try sendKeys(&server, v, "u");
            const now = server.document(id).?.text(gpa);
            defer gpa.free(now);
            try t.expectEqualStrings("# %%\n1\n\n# %% [markdown]\n# it's (\n# b\n", now);
        }
    }
    const script = try tmp.dir.readFileAlloc(t.io, "d.py", gpa, .limited(1024));
    defer gpa.free(script);
    try t.expectEqualStrings("# %%\n12\n\n# %% [markdown]\n# it's (\n# b\n", script);
    const back = try tmp.dir.readFileAlloc(t.io, "d.ipynb", gpa, .limited(4096));
    defer gpa.free(back);
    try t.expect(std.mem.indexOf(u8, back, "\"it's (\\n\"") != null);
    // Its metadata is c.ipynb's, not a new notebook's.
    try t.expect(std.mem.indexOf(u8, back, "kernelspec") == null);

    // A kernel picked on a new cell's marker is saved, and the save gives that block the
    // cell's id in its place: the plugin must then leave it, not take it for the kernel.
    try tmp.dir.writeFile(t.io, .{ .sub_path = "k.ipynb", .data = notebook_empty });
    const kpath = try std.fs.path.join(gpa, &.{ root, "k.ipynb" });
    defer gpa.free(kpath);
    var k_view = server.handle(.{ .attach_view = .{ .document = kpath, .size = .{ .width = 40, .height = 20 } } });
    defer k_view.deinit();
    const kv = k_view.attached_view.?;
    const kid = server.views.get(kv).?.document_id;
    try sendKeys(&server, kv, "i# %%<ret>1<esc>");
    const picked = server.setBlock(&o, "notebook", kid, null, .{ .line = 0, .until = "# %%", .data =
        \\{"kernelspec":{"name":"julia","display_name":"Julia","language":"julia"}}
    }).?;
    try sendKeys(&server, kv, ":w<ret>");
    const with_kernel = try tmp.dir.readFileAlloc(t.io, "k.ipynb", gpa, .limited(4096));
    defer gpa.free(with_kernel);
    try t.expect(std.mem.indexOf(u8, with_kernel, "\"julia\"") != null);
    var replaced = false;
    for (server.getBlocks(o.arena(), "notebook", kid).?) |blk| if (blk.id == picked) {
        replaced = std.mem.startsWith(u8, blk.data, "{\"cell\":");
    };
    try t.expect(replaced);

    // A script saved as a notebook gets its cells filled, so Enter adds a line to the cell.
    try tmp.dir.writeFile(t.io, .{ .sub_path = "e.py", .data = "# %%\na\n# %%\nb\n" });
    const py = try std.fs.path.join(gpa, &.{ root, "e.py" });
    defer gpa.free(py);
    var py_view = server.handle(.{ .attach_view = .{ .document = py, .size = .{ .width = 40, .height = 20 } } });
    defer py_view.deinit();
    const pv = py_view.attached_view.?;
    const save_as = try std.fmt.allocPrint(gpa, ":w {s}/e.ipynb<ret>", .{root});
    defer gpa.free(save_as);
    try sendKeys(&server, pv, save_as);
    try sendKeys(&server, pv, "ggA<ret>X<esc>");
    const py_id = server.views.get(pv).?.document_id;
    const typed = server.document(py_id).?.text(gpa);
    defer gpa.free(typed);
    try t.expectEqualStrings("# %%\na\nX\n\n# %%\nb\n", typed);

    // A new cell keeps the id its first save gave it, however it is edited after.
    try tmp.dir.writeFile(t.io, .{ .sub_path = "f.ipynb", .data =
        \\{"cells":[{"cell_type":"code","execution_count":null,"id":"x","metadata":{},"outputs":[],"source":["a"]}],"metadata":{},"nbformat":4,"nbformat_minor":5}
    });
    const ids_path = try std.fs.path.join(gpa, &.{ root, "f.ipynb" });
    defer gpa.free(ids_path);
    const ids_doc = try server.openFile(&o, ids_path, &why);
    // A cell added below, and an empty one at the end (the file reads back without its
    // line), saved; it edited, saved; the first one edited, saved.
    const rounds = [_]@import("../lsp/manager.zig").TextEdit{
        .{ .start = .init(2, 0), .end = .init(2, 0), .new_text = "\n# %%\nb = 1\n\n# %%\n\n" },
        .{ .start = .init(4, 4), .end = .init(4, 5), .new_text = "2" },
        .{ .start = .init(1, 1), .end = .init(1, 1), .new_text = "0" },
    };
    var first_id: [16]u8 = undefined;
    for (rounds, 0..) |change, round| {
        _ = try server.applyTextEdits(&o, ids_doc, &.{change});
        try server.saveDocument(&o, ids_doc, &why);
        const file = try tmp.dir.readFileAlloc(t.io, "f.ipynb", gpa, .limited(4096));
        defer gpa.free(file);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, file, .{});
        defer parsed.deinit();
        const saved_cells = parsed.value.object.get("cells").?.array.items;
        try t.expectEqual(3, saved_cells.len);
        try t.expectEqualStrings("x", saved_cells[0].object.get("id").?.string);
        const new_id = saved_cells[1].object.get("id").?.string;
        if (round == 0) @memcpy(&first_id, new_id) else try t.expectEqualStrings(&first_id, new_id);
    }

    // A markdown cell made a code cell and saved, then made markdown again and saved, keeps
    // its attachments, which the code cell in the file could not hold.
    try tmp.dir.writeFile(t.io, .{ .sub_path = "g.ipynb", .data =
        \\{"cells":[{"attachments":{"i.png":{}},"cell_type":"markdown","id":"m","metadata":{},"source":["![](attachment:i.png)"]}],"metadata":{},"nbformat":4,"nbformat_minor":5}
    });
    const att_path = try std.fs.path.join(gpa, &.{ root, "g.ipynb" });
    defer gpa.free(att_path);
    const att_doc = try server.openFile(&o, att_path, &why);
    const turns = [_]@import("../lsp/manager.zig").TextEdit{
        .{ .start = .init(0, 4), .end = .init(0, 15), .new_text = "" },
        .{ .start = .init(0, 4), .end = .init(0, 4), .new_text = " [markdown]" },
    };
    for (turns) |turn| {
        _ = try server.applyTextEdits(&o, att_doc, &.{turn});
        try server.saveDocument(&o, att_doc, &why);
    }
    const att_file = try tmp.dir.readFileAlloc(t.io, "g.ipynb", gpa, .limited(4096));
    defer gpa.free(att_file);
    const att = try std.json.parseFromSlice(std.json.Value, gpa, att_file, .{});
    defer att.deinit();
    const att_cell = att.value.object.get("cells").?.array.items[0].object;
    try t.expectEqualStrings("markdown", att_cell.get("cell_type").?.string);
    try t.expect(att_cell.get("attachments") != null);

    // A file the format cannot read stays as it is, and is saved as text.
    try tmp.dir.writeFile(t.io, .{ .sub_path = "bad.ipynb", .data = "not json\n" });
    const bad = try std.fs.path.join(gpa, &.{ root, "bad.ipynb" });
    defer gpa.free(bad);
    const raw = try server.openFile(&o, bad, &why);
    try server.saveDocument(&o, raw, &why);
    const kept = try tmp.dir.readFileAlloc(t.io, "bad.ipynb", gpa, .limited(1024));
    defer gpa.free(kept);
    try t.expectEqualStrings("not json\n", kept);

    // Its text repaired and saved under another notebook name is written as it is, not
    // wrapped in a cell.
    const notebook = "{\"cells\":[],\"metadata\":{},\"nbformat\":4,\"nbformat_minor\":5}\n";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "conflict.ipynb", .data = "<<<<<<< HEAD\n" ++ notebook });
    const conflict = try std.fs.path.join(gpa, &.{ root, "conflict.ipynb" });
    defer gpa.free(conflict);
    var conflict_view = server.handle(.{ .attach_view = .{ .document = conflict, .size = .{ .width = 40, .height = 20 } } });
    defer conflict_view.deinit();
    const fixed_cmd = try std.fmt.allocPrint(gpa, "ggdd:w {s}/fixed.ipynb<ret>", .{root});
    defer gpa.free(fixed_cmd);
    try sendKeys(&server, conflict_view.attached_view.?, fixed_cmd);
    const fixed = try tmp.dir.readFileAlloc(t.io, "fixed.ipynb", gpa, .limited(1024));
    defer gpa.free(fixed);
    try t.expectEqualStrings(notebook, fixed);
    // It is JSON, not the format's Python.
    const fixed_path = try std.fs.path.join(gpa, &.{ root, "fixed.ipynb" });
    defer gpa.free(fixed_path);
    const fixed_doc = server.documents.get(try server.openFile(&o, fixed_path, &why)).?;
    try t.expect(fixed_doc.raw);
    try t.expectEqual(null, fixed_doc.doc.language());

    // Under a name without a format it is plain text, which a notebook's name then converts.
    const script_cmd = try std.fmt.allocPrint(gpa, "ggdd:w {s}/plain.py<ret>i# %%<ret>x = 1<esc>:w {s}/again.ipynb<ret>", .{ root, root });
    defer gpa.free(script_cmd);
    try sendKeys(&server, conflict_view.attached_view.?, script_cmd);
    const again = try tmp.dir.readFileAlloc(t.io, "again.ipynb", gpa, .limited(4096));
    defer gpa.free(again);
    const again_json = try std.json.parseFromSlice(std.json.Value, gpa, again, .{});
    defer again_json.deinit();
    try t.expectEqual(1, again_json.value.object.get("cells").?.array.items.len);
}

fn typstInstalled() bool {
    const res = std.process.run(gpa, t.io, .{ .argv = &.{ "typst", "--version" } }) catch return false;
    gpa.free(res.stdout);
    gpa.free(res.stderr);
    return res.term == .exited and res.term.exited == 0;
}

/// The PNG of the next non-null block_image message (owned).
fn waitBlockImage(c: *Client) ![]u8 {
    for (0..400) |_| {
        const msg = try c.recv();
        defer msg.deinit();
        if (msg.value != .block_image) continue;
        const png = msg.value.block_image.png_base64 orelse continue;
        return try gpa.dupe(u8, png);
    }
    return error.NoImage;
}

test "Plugin E2E: typst-preview opens a scrollable preview buffer with block images and updates on edits" {
    if (!@hasDecl(build_options, "typst_preview_wasm")) return;
    if (!typstInstalled()) return error.SkipZigTest;
    const plugin_host = @import("../plugin/host.zig");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const sock = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/pb.sock", .{&tmp.sub_path});
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a.typ", .data = "= Hello\n#pagebreak()\n= Page 2\n" });

    var registry: lang.LanguageRegistry = .builtin(gpa);
    defer registry.deinit();
    var services: services_.Services = .init(gpa, t.io, root, &registry);
    defer services.deinit();
    var srv = server_.Server.init(gpa, t.io);
    srv.setWorkspaceRoot(root);
    srv.config.index_enabled = false;
    srv.config.watch = false;
    const socket = try ipc.SocketServer.bind(gpa, t.io, sock, srv, &services);
    defer socket.destroy();

    const wasm = try Io.Dir.cwd().readFileAlloc(t.io, build_options.typst_preview_wasm, gpa, .limited(4 * 1024 * 1024));
    defer gpa.free(wasm);
    var m = try plugin_manifest.Manifest.defaultForId(gpa, "typst-preview", "plugin.wasm");
    defer m.deinit(gpa);
    const exec_list = try gpa.alloc([]u8, 1);
    exec_list[0] = try gpa.dupe(u8, "typst");
    m.permissions.exec = exec_list;
    try socket.loadPlugin(m, wasm, "{\"width\":40}");
    const thread = try std.Thread.spawn(.{}, struct {
        fn run(s: *ipc.SocketServer) void {
            s.run() catch {};
        }
    }.run, .{socket});
    defer thread.join();
    defer socket.requestShutdown();

    const c = try Client.connect(sock);
    defer c.close();
    const path = try std.fs.path.join(a, &.{ root, "a.typ" });
    const v = try attachTo(c, .{ .document = path, .size = test_size });
    // A second view on the source file so we can edit it while `v` shows the preview buffer.
    const c_edit = try Client.connect(sock);
    defer c_edit.close();
    const v_edit = try attachTo(c_edit, .{ .document = path, .size = test_size });

    var seq: u64 = 0;
    try c.sendKeys(v, &seq, ":typst-preview");
    try c.sendEnter(v, &seq);
    try c.writer.interface.flush();
    const first = try waitBlockImage(c);
    defer gpa.free(first);
    try t.expect(plugin_host.isBase64Png(first));

    // Running `:typst-preview-page next` from the source view moves the preview view's
    // cursor to page 2 (line 1) and scrolls line 1 to the top so page 2's image is visible.
    var edit_seq: u64 = 0;
    try c_edit.sendKeys(v_edit, &edit_seq, ":typst-preview-page next");
    try c_edit.sendEnter(v_edit, &edit_seq);
    try c_edit.writer.interface.flush();
    var moved_to_page_2 = false;
    for (0..400) |_| {
        const msg = try c.recv();
        defer msg.deinit();
        if (msg.value == .view_update) {
            const sels = msg.value.view_update.selections;
            if (sels.len > 0 and sels[0].cursor.line == 1) {
                try t.expectEqual(@as(u32, 1), msg.value.view_update.viewport.top_line);
                moved_to_page_2 = true;
                break;
            }
        }
    }
    try t.expect(moved_to_page_2);

    // An unsaved edit on the visible page (page 2) that keeps the page count at 2 updates
    // its block image in place (`reset_blocks == false`) without resetting the preview buffer.
    try c_edit.sendKeys(v_edit, &edit_seq, "GA updated");
    edit_seq += 1;
    try c_edit.send(.{ .input = .{ .view_id = v_edit, .seq = edit_seq, .event = .{ .key = .{ .code = .escape, .modifiers = .{} } } } });
    try c_edit.writer.interface.flush();
    var updated_page_2: ?[]u8 = null;
    defer if (updated_page_2) |u| gpa.free(u);
    for (0..400) |_| {
        const msg = try c.recv();
        defer msg.deinit();
        if (msg.value == .block_image) {
            if (msg.value.block_image.png_base64) |png| {
                if (!std.mem.eql(u8, png, first)) {
                    try t.expect(plugin_host.isBase64Png(png));
                    updated_page_2 = try gpa.dupe(u8, png);
                    break;
                }
            }
        }
    }
    try t.expect(updated_page_2 != null);

    // An unsaved edit that adds a 3rd page triggers `reset_blocks` and keeps the preview clean.
    try c_edit.sendKeys(v_edit, &edit_seq, "Go#pagebreak()");
    try c_edit.sendEnter(v_edit, &edit_seq);
    try c_edit.sendKeys(v_edit, &edit_seq, "= Page 3");
    edit_seq += 1;
    try c_edit.send(.{ .input = .{ .view_id = v_edit, .seq = edit_seq, .event = .{ .key = .{ .code = .escape, .modifiers = .{} } } } });
    try c_edit.writer.interface.flush();
    var saw_three_pages = false;
    var saw_third_image = false;
    for (0..400) |_| {
        const msg = try c.recv();
        defer msg.deinit();
        if (msg.value == .view_update) {
            if (msg.value.view_update.viewport.total_lines == 3) {
                try t.expect(!msg.value.view_update.dirty);
                saw_three_pages = true;
            }
        } else if (msg.value == .block_image) {
            if (msg.value.block_image.png_base64) |png| {
                try t.expect(plugin_host.isBase64Png(png));
                saw_third_image = true;
            }
        }
        if (saw_three_pages and saw_third_image) break;
    }
    try t.expect(saw_three_pages and saw_third_image);

    // Moving the cursor in the source file syncs the preview buffer to the matching page.
    try c_edit.sendKeys(v_edit, &edit_seq, "gg");
    try c_edit.writer.interface.flush();
    var synced_to_page_1 = false;
    for (0..400) |_| {
        const msg = try c.recv();
        defer msg.deinit();
        if (msg.value == .view_update) {
            const sels = msg.value.view_update.selections;
            if (sels.len > 0 and sels[0].cursor.line == 0) {
                synced_to_page_1 = true;
                break;
            }
        }
    }
    try t.expect(synced_to_page_1);

    try c_edit.sendKeys(v_edit, &edit_seq, "G");
    try c_edit.writer.interface.flush();
    var synced_to_page_3 = false;
    for (0..400) |_| {
        const msg = try c.recv();
        defer msg.deinit();
        if (msg.value == .view_update) {
            const sels = msg.value.view_update.selections;
            if (sels.len > 0 and sels[0].cursor.line == 2) {
                synced_to_page_3 = true;
                break;
            }
        }
    }
    try t.expect(synced_to_page_3);

    // Switching the source view to another `.typ` file updates the preview buffer in place.
    try tmp.dir.writeFile(t.io, .{ .sub_path = "b.typ", .data = "= File B\n" });
    const b_path = try std.fs.path.join(a, &.{ root, "b.typ" });
    try c_edit.sendKeys(v_edit, &edit_seq, try std.fmt.allocPrint(a, ":e {s}", .{b_path}));
    try c_edit.sendEnter(v_edit, &edit_seq);
    try c_edit.writer.interface.flush();
    var switched_to_b = false;
    for (0..400) |_| {
        const msg = try c.recv();
        defer msg.deinit();
        if (msg.value == .view_update) {
            if (msg.value.view_update.title) |title| {
                if (std.mem.eql(u8, title, "*typst-preview: b.typ*")) {
                    switched_to_b = true;
                    break;
                }
            }
        }
    }
    try t.expect(switched_to_b);

    // Running `:typst-preview` again closes the preview buffer and returns `v` to `a.typ`.
    try c_edit.sendKeys(v_edit, &edit_seq, ":typst-preview");
    try c_edit.sendEnter(v_edit, &edit_seq);
    try c_edit.writer.interface.flush();
    var returned_to_source = false;
    for (0..400) |_| {
        const msg = try c.recv();
        defer msg.deinit();
        if (msg.value == .view_update) {
            if (msg.value.view_update.title) |title| {
                if (std.mem.endsWith(u8, title, "a.typ")) {
                    returned_to_source = true;
                    break;
                }
            }
        }
    }
    try t.expect(returned_to_source);
}

test "Plugin: a watched document reports its opening, its changes and its closing" {
    if (!@hasDecl(build_options, "typst_preview_wasm")) return;
    const plugin_host = @import("../plugin/host.zig");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", gpa);
    defer gpa.free(root);
    var plugins = plugin_host.Manager.init(gpa, t.io, root, .{});
    defer plugins.deinit();
    const wasm = try Io.Dir.cwd().readFileAlloc(t.io, build_options.typst_preview_wasm, gpa, .limited(4 * 1024 * 1024));
    defer gpa.free(wasm);
    var manifest = try plugin_manifest.Manifest.defaultForId(gpa, "typst-preview", "plugin.wasm");
    defer manifest.deinit(gpa);
    // It watches `.typ` files from `pb_init`.
    try plugins.loadPlugin(manifest, wasm, "{}");

    var server: server_.Server = .init(gpa, t.io);
    defer server.deinit();
    server.formats = &plugins;
    var o: server_.Outcome = .init(gpa);
    defer o.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a.typ", .data = "= A\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "b.txt", .data = "b\n" });
    var why: []const u8 = "";
    const doc = try server.openFile(&o, try std.fs.path.join(a, &.{ root, "a.typ" }), &why);
    _ = try server.openFile(&o, try std.fs.path.join(a, &.{ root, "b.txt" }), &why);

    const opened = server.takeDocumentEvents(a);
    try t.expectEqual(1, opened.len);
    try t.expectEqual(.changed, opened[0].kind);
    try t.expectEqual(@backingInt(doc), opened[0].document_id);
    try t.expect(std.mem.endsWith(u8, opened[0].path, "a.typ"));
    try t.expectEqual(0, server.takeDocumentEvents(a).len);

    const edit = [_]@import("../lsp/manager.zig").TextEdit{.{
        .start = @import("../rope/rope.zig").Point.init(0, 0),
        .end = @import("../rope/rope.zig").Point.init(0, 0),
        .new_text = "x",
    }};
    _ = try server.applyTextEdits(&o, doc, &edit);
    const changed = server.takeDocumentEvents(a);
    try t.expectEqual(1, changed.len);
    try t.expectEqual(.changed, changed[0].kind);

    server.removeDocument(doc);
    const closed = server.takeDocumentEvents(a);
    try t.expectEqual(1, closed.len);
    try t.expectEqual(.closed, closed[0].kind);
    try t.expectEqual(0, server.takeDocumentEvents(a).len);
}

test "Plugin: watched views emit cursor_moved and close drops pending cursor events" {
    if (!@hasDecl(build_options, "typst_preview_wasm")) return;
    const plugin_host = @import("../plugin/host.zig");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", gpa);
    defer gpa.free(root);
    var plugins = plugin_host.Manager.init(gpa, t.io, root, .{});
    defer plugins.deinit();
    const wasm = try Io.Dir.cwd().readFileAlloc(t.io, build_options.typst_preview_wasm, gpa, .limited(4 * 1024 * 1024));
    defer gpa.free(wasm);
    var manifest = try plugin_manifest.Manifest.defaultForId(gpa, "typst-preview", "plugin.wasm");
    defer manifest.deinit(gpa);
    try plugins.loadPlugin(manifest, wasm, "{}");

    var server: server_.Server = .init(gpa, t.io);
    defer server.deinit();
    server.formats = &plugins;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a.typ", .data = "= Page 1\nline 2\nline 3\n" });
    const a_path = try std.fs.path.join(a, &.{ root, "a.typ" });

    var o_att = server.handle(.{ .attach_view = .{ .document = a_path, .size = test_size } });
    defer o_att.deinit();
    const vid = o_att.attached_view.?;
    const doc = server.viewDocument(vid).?;

    // Initial attach emits both document `changed` and view `cursor_moved` at line 0.
    const initial = server.takeDocumentEvents(a);
    var saw_changed = false;
    var saw_cursor_0 = false;
    for (initial) |ev| {
        if (ev.kind == .changed and ev.document_id == @backingInt(doc)) saw_changed = true;
        if (ev.kind == .cursor_moved and ev.view_id == @backingInt(vid) and ev.line == 0) saw_cursor_0 = true;
    }
    try t.expect(saw_changed and saw_cursor_0);
    try t.expectEqual(@as(usize, 0), server.takeDocumentEvents(a).len);

    // Moving cursor to line 2 emits a single `cursor_moved` event at line 2.
    var o_cur: server_.Outcome = .init(gpa);
    defer o_cur.deinit();
    try t.expect(server.setCursorForView(&o_cur, vid, null, 2, 0));
    const moved = server.takeDocumentEvents(a);
    try t.expectEqual(@as(usize, 1), moved.len);
    try t.expectEqual(.cursor_moved, moved[0].kind);
    try t.expectEqual(@as(u32, 2), moved[0].line);

    // Queueing a cursor move followed immediately by a close drops the stale cursor move.
    plugins.queueDocumentEvents(&.{
        .{ .document_id = @backingInt(doc), .path = a_path, .kind = .cursor_moved, .view_id = @backingInt(vid), .line = 1 },
        .{ .document_id = @backingInt(doc), .path = a_path, .kind = .cursor_moved, .view_id = @backingInt(vid), .line = 2 },
        .{ .document_id = @backingInt(doc), .path = a_path, .kind = .closed },
    });
}

/// What `choose` needs of the editor, straight to a `Server` (no socket, no lock).
const NotebookBridge = struct {
    const plugin_host = @import("../plugin/host.zig");
    const blocks_ = @import("blocks.zig");

    fn of(ctx: ?*anyopaque) *server_.Server {
        return @ptrCast(@alignCast(ctx.?));
    }
    fn activeView(ctx: ?*anyopaque, arena: std.mem.Allocator, view_id: ?u64) ?plugin_host.ActiveViewResult {
        const info = of(ctx).activeViewSnapshot(arena, if (view_id) |v| @fromBackingInt(v) else null) orelse return null;
        return .{
            .view_id = @backingInt(info.view_id),
            .document_id = @backingInt(info.document_id),
            .path = info.path,
            .language = info.language,
            .line = info.line,
            .column_byte = info.column_byte,
            .dirty = info.dirty,
        };
    }
    fn bufferText(ctx: ?*anyopaque, arena: std.mem.Allocator, doc_id: u64, from: ?u32, to: ?u32) ?[]const u8 {
        return of(ctx).documentText(arena, @fromBackingInt(doc_id), from, to);
    }
    fn setBlock(ctx: ?*anyopaque, plugin_id: []const u8, doc_id: u64, id: ?u64, spec: blocks_.Spec) ?u64 {
        var o: server_.Outcome = .init(gpa);
        defer o.deinit();
        return of(ctx).setBlock(&o, plugin_id, @fromBackingInt(doc_id), id, spec);
    }
    fn removeBlocks(ctx: ?*anyopaque, plugin_id: []const u8, doc_id: u64, id: ?u64) bool {
        var o: server_.Outcome = .init(gpa);
        defer o.deinit();
        return of(ctx).removeBlocks(&o, plugin_id, @fromBackingInt(doc_id), id);
    }
    fn getBlocks(ctx: ?*anyopaque, arena: std.mem.Allocator, plugin_id: []const u8, doc_id: u64) ?[]const blocks_.Info {
        return of(ctx).getBlocks(arena, plugin_id, @fromBackingInt(doc_id));
    }
};

test "Plugin: a notebook's PNG output is drawn under its cell, and named where images are not drawn" {
    if (!@hasDecl(build_options, "notebook_wasm")) return;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", gpa);
    defer gpa.free(root);

    var server: server_.Server = .init(gpa, t.io);
    defer server.deinit();
    var plugins = NotebookBridge.plugin_host.Manager.init(gpa, t.io, root, .{
        .ctx = &server,
        .get_active_view = NotebookBridge.activeView,
        .get_buffer_text = NotebookBridge.bufferText,
        .set_block = NotebookBridge.setBlock,
        .remove_blocks = NotebookBridge.removeBlocks,
        .get_blocks = NotebookBridge.getBlocks,
    });
    defer plugins.deinit();
    const wasm = try Io.Dir.cwd().readFileAlloc(t.io, build_options.notebook_wasm, gpa, .limited(4 * 1024 * 1024));
    defer gpa.free(wasm);
    var manifest = try plugin_manifest.Manifest.defaultForId(gpa, "notebook", "plugin.wasm");
    defer manifest.deinit(gpa);
    try plugins.loadPlugin(manifest, wasm, "{}");
    server.formats = &plugins;

    // A 600 x 400 figure, as Jupyter saves it: 75 columns and 25 rows under the cell.
    const head = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x02\x58\x00\x00\x01\x90";
    var b64: [32]u8 = undefined;
    const png = std.base64.standard.Encoder.encode(&b64, head);
    const notebook = try std.fmt.allocPrint(gpa,
        \\{{"cells":[
        \\{{"cell_type":"code","execution_count":1,"id":"a","metadata":{{}},"outputs":[{{"output_type":"display_data","data":{{"image/png":"{s}","text/plain":"<Figure>"}},"metadata":{{}}}}],"source":["plot()"]}}
        \\],"metadata":{{}},"nbformat":4,"nbformat_minor":5}}
    , .{png});
    defer gpa.free(notebook);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "i.ipynb", .data = notebook });
    const path = try std.fs.path.join(gpa, &.{ root, "i.ipynb" });
    defer gpa.free(path);
    var attached = server.handle(.{ .attach_view = .{ .document = path, .size = .{ .width = 100, .height = 40 } } });
    defer attached.deinit();
    const v = attached.attached_view.?;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const rowsUnder = struct {
        fn f(s: *server_.Server, arena: std.mem.Allocator, view_id: view_.ViewId) []const view_.BlockLine {
            const diff = s.fullViewDiff(arena, view_id).?;
            var out: std.ArrayList(view_.BlockLine) = .empty;
            for (diff.line_ops[0].splice.insert) |line| out.appendSlice(arena, line.below) catch unreachable;
            return out.items;
        }
    }.f;

    const drawn = rowsUnder(&server, a, v);
    var image_rows: usize = 0;
    var id: u64 = 0;
    for (drawn) |row| if (row.image) |img| {
        if (img.row == 0) id = img.id;
        try t.expectEqual(75, img.cols);
        try t.expectEqual(25, img.rows);
        image_rows += 1;
    };
    try t.expectEqual(25, image_rows);
    // The view is sent the picture once, with its first update.
    var sent: usize = 0;
    for (attached.broadcasts.items) |b| if (b.msg == .block_image) {
        try t.expectEqual(id, b.msg.block_image.id);
        try t.expectEqualStrings(png, b.msg.block_image.png_base64.?);
        sent += 1;
    };
    try t.expectEqual(1, sent);
    var again = server.handle(.{ .request_full_sync = .{ .view_id = v } });
    defer again.deinit();

    // A terminal that draws no images gets the row that names it.
    var plain = server.handle(.{ .graphics = .{ .view_id = v, .supported = false } });
    defer plain.deinit();
    const named = rowsUnder(&server, a, v);
    for (named) |row| try t.expectEqual(null, row.image);
    const has_name = for (named) |row| {
        if (std.mem.eql(u8, row.text, "[image/png]  :nb-open opens it")) break true;
    } else false;
    try t.expect(has_name);
}

test "Plugin: a kernel picked again, before and after a save, keeps one kernelspec block and the cell's" {
    if (!@hasDecl(build_options, "notebook_wasm")) return;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", gpa);
    defer gpa.free(root);

    var server: server_.Server = .init(gpa, t.io);
    defer server.deinit();
    var plugins = NotebookBridge.plugin_host.Manager.init(gpa, t.io, root, .{
        .ctx = &server,
        .get_active_view = NotebookBridge.activeView,
        .get_buffer_text = NotebookBridge.bufferText,
        .set_block = NotebookBridge.setBlock,
        .remove_blocks = NotebookBridge.removeBlocks,
        .get_blocks = NotebookBridge.getBlocks,
    });
    defer plugins.deinit();
    const wasm = try Io.Dir.cwd().readFileAlloc(t.io, build_options.notebook_wasm, gpa, .limited(4 * 1024 * 1024));
    defer gpa.free(wasm);
    var manifest = try plugin_manifest.Manifest.defaultForId(gpa, "notebook", "plugin.wasm");
    defer manifest.deinit(gpa);
    try plugins.loadPlugin(manifest, wasm, "{}");
    server.formats = &plugins;

    try tmp.dir.writeFile(t.io, .{ .sub_path = "k.ipynb", .data = notebook_empty });
    const path = try std.fs.path.join(gpa, &.{ root, "k.ipynb" });
    defer gpa.free(path);
    var attached = server.handle(.{ .attach_view = .{ .document = path, .size = .{ .width = 40, .height = 20 } } });
    defer attached.deinit();
    const v = attached.attached_view.?;
    const doc = server.views.get(v).?.document_id;
    try sendKeys(&server, v, "i# %%<ret>1<esc>");

    // The name each pick saves, and whether a save comes after it.
    for ([_]struct { []const u8, bool }{ .{ "julia", false }, .{ "ir", true }, .{ "deno", true }, .{ "ir", true } }, 0..) |step, i| {
        const item = try std.fmt.allocPrint(gpa,
            \\{{"kernel":"{s}","kernelspec":{{"name":"{s}","display_name":"{s}","language":"x"}}}}
        , .{ step[0], step[0], step[0] });
        defer gpa.free(item);
        plugins.dispatchPickerSelect("notebook", 1, item, @backingInt(v));
        if (step[1]) try sendKeys(&server, v, ":w<ret>");

        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var kernelspecs: usize = 0;
        var cells: usize = 0;
        for (server.getBlocks(arena.allocator(), "notebook", doc).?) |b| {
            if (std.mem.startsWith(u8, b.data, "{\"kernelspec\":")) kernelspecs += 1;
            if (std.mem.startsWith(u8, b.data, "{\"cell\":")) cells += 1;
        }
        // The first save gives the block to the new cell; after that the cell has its own,
        // and each pick takes the last one's block away.
        try t.expectEqual(@as(usize, if (i == 1) 0 else 1), kernelspecs);
        try t.expectEqual(@as(usize, if (i == 0) 0 else 1), cells);
        if (step[1]) {
            const file = try tmp.dir.readFileAlloc(t.io, "k.ipynb", gpa, .limited(4096));
            defer gpa.free(file);
            const want = try std.fmt.allocPrint(gpa, "\"name\": \"{s}\"", .{step[0]});
            defer gpa.free(want);
            try t.expect(std.mem.indexOf(u8, file, want) != null);
        }
    }
}
