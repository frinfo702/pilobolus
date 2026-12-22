//! `pb plugin`: install, list, and remove Wasm plugins stored under
//! `$XDG_DATA_HOME/pilobolus/plugins` (or `$HOME/.local/share/pilobolus/plugins`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const loader = @import("../plugin/loader.zig");
const manifest_mod = @import("../plugin/manifest.zig");

const usage =
    \\pb plugin — manage Pilobolus Wasm plugins
    \\
    \\USAGE:
    \\    pb plugin list
    \\    pb plugin install <local-dir | file.wasm | https://...>
    \\    pb plugin remove <id>
    \\
    \\Plugins are stored in $XDG_DATA_HOME/pilobolus/plugins/<id>/
    \\(default: ~/.local/share/pilobolus/plugins/<id>/).
    \\
;

pub fn main(gpa: Allocator, io: Io, env: *const std.process.Environ.Map, args: []const [:0]const u8) !u8 {
    var out = Io.File.stdout().writerStreaming(io, &.{});
    var err_out = Io.File.stderr().writerStreaming(io, &.{});

    if (args.len == 0 or std.mem.eql(u8, args[0], "-h") or std.mem.eql(u8, args[0], "--help")) {
        try out.interface.writeAll(usage);
        return 0;
    }

    const plugin_dir = (try loader.defaultPluginDir(gpa, env)) orelse {
        try err_out.interface.writeAll("error: neither XDG_DATA_HOME nor HOME is set\n");
        return 1;
    };
    defer gpa.free(plugin_dir);

    const sub = args[0];
    if (std.mem.eql(u8, sub, "list")) {
        return cmdList(gpa, io, plugin_dir, &out.interface);
    }
    if (std.mem.eql(u8, sub, "install")) {
        if (args.len < 2) {
            try err_out.interface.writeAll("usage: pb plugin install <local-dir | file.wasm | https://...>\n");
            return 2;
        }
        return cmdInstall(gpa, io, plugin_dir, args[1], &out.interface, &err_out.interface);
    }
    if (std.mem.eql(u8, sub, "remove")) {
        if (args.len < 2) {
            try err_out.interface.writeAll("usage: pb plugin remove <id>\n");
            return 2;
        }
        return cmdRemove(gpa, io, plugin_dir, args[1], &out.interface, &err_out.interface);
    }

    try err_out.interface.print("unknown plugin subcommand: {s}\n", .{sub});
    return 2;
}

fn cmdList(gpa: Allocator, io: Io, plugin_dir: []const u8, w: *Io.Writer) !u8 {
    const installed = try loader.discoverInstalled(gpa, io, plugin_dir);
    defer {
        for (installed) |*p| p.deinit(gpa);
        gpa.free(installed);
    }
    if (installed.len == 0) {
        try w.print("no plugins installed in {s}\n", .{plugin_dir});
        return 0;
    }
    for (installed) |p| {
        try w.print("{s}\t{s}\t(lsp={any}, exec=", .{
            p.manifest.id,
            p.manifest.version,
            p.manifest.permissions.lsp,
        });
        try writeList(w, p.manifest.permissions.exec);
        try w.writeAll(", client_env=");
        try writeList(w, p.manifest.permissions.client_env);
        try w.writeAll(")\n");
    }
    return 0;
}

fn cmdInstall(gpa: Allocator, io: Io, plugin_dir: []const u8, source: []const u8, w: *Io.Writer, ew: *Io.Writer) !u8 {
    Io.Dir.cwd().createDirPath(io, plugin_dir) catch |e| {
        try ew.print("failed to create {s}: {t}\n", .{ plugin_dir, e });
        return 1;
    };

    if (std.mem.startsWith(u8, source, "http://")) {
        try ew.writeAll("error: insecure http:// URLs are not supported; use https://\n");
        return 1;
    }
    if (std.mem.startsWith(u8, source, "https://")) {
        return installFromUrl(gpa, io, plugin_dir, source, w, ew);
    }

    const st = Io.Dir.cwd().statFile(io, source, .{}) catch |e| {
        try ew.print("cannot open {s}: {t}\n", .{ source, e });
        return 1;
    };

    if (st.kind == .directory) {
        const toml_src = try std.fs.path.join(gpa, &.{ source, "plugin.toml" });
        defer gpa.free(toml_src);
        const toml_bytes = Io.Dir.cwd().readFileAlloc(io, toml_src, gpa, .limited(loader.max_manifest_bytes)) catch |e| {
            try ew.print("missing or unreadable plugin.toml in {s}: {t}\n", .{ source, e });
            return 1;
        };
        defer gpa.free(toml_bytes);
        var m = manifest_mod.parse(gpa, toml_bytes) catch |e| {
            try ew.print("invalid plugin.toml: {t}\n", .{e});
            return 1;
        };
        defer m.deinit(gpa);

        const wasm_src = try std.fs.path.join(gpa, &.{ source, m.entry });
        defer gpa.free(wasm_src);
        const wasm_bytes = Io.Dir.cwd().readFileAlloc(io, wasm_src, gpa, .limited(loader.max_wasm_bytes)) catch |e| {
            try ew.print("missing or unreadable {s}: {t}\n", .{ wasm_src, e });
            return 1;
        };
        defer gpa.free(wasm_bytes);
        if (!isWasmBinary(wasm_bytes)) {
            try ew.print("error: {s} is not a WebAssembly binary (expected \\0asm header)\n", .{wasm_src});
            return 1;
        }

        try warnPermissionExpansion(gpa, io, plugin_dir, &m, ew);
        try writeInstalledPlugin(gpa, io, plugin_dir, &m, toml_bytes, wasm_bytes);
        try printInstallSummary(w, &m, plugin_dir);
        return 0;
    }

    // Bare `.wasm` file.
    const wasm_bytes = Io.Dir.cwd().readFileAlloc(io, source, gpa, .limited(loader.max_wasm_bytes)) catch |e| {
        try ew.print("cannot read {s}: {t}\n", .{ source, e });
        return 1;
    };
    defer gpa.free(wasm_bytes);
    if (!isWasmBinary(wasm_bytes)) {
        try ew.print("error: {s} is not a WebAssembly binary (expected \\0asm header)\n", .{source});
        return 1;
    }
    return installBare(gpa, io, plugin_dir, source, wasm_bytes, w, ew);
}

/// Installs a `.wasm` that came without a `plugin.toml`, with every permission denied.
fn installBare(gpa: Allocator, io: Io, plugin_dir: []const u8, source: []const u8, wasm_bytes: []const u8, w: *Io.Writer, ew: *Io.Writer) !u8 {
    const id = try sanitizeId(gpa, bareStem(source));
    defer gpa.free(id);

    var m = try manifest_mod.Manifest.defaultForId(gpa, id, "plugin.wasm");
    defer m.deinit(gpa);
    const toml_bytes = try std.fmt.allocPrint(gpa, "id = \"{s}\"\nversion = \"0.0.0\"\nabi_version = 1\nentry = \"plugin.wasm\"\n", .{id});
    defer gpa.free(toml_bytes);

    try warnPermissionExpansion(gpa, io, plugin_dir, &m, ew);
    try writeInstalledPlugin(gpa, io, plugin_dir, &m, toml_bytes, wasm_bytes);
    try printInstallSummary(w, &m, plugin_dir);
    return 0;
}

/// `plugin.wasm` names nothing, so such a file is called after its directory.
fn bareStem(source: []const u8) []const u8 {
    const base = std.fs.path.basename(source);
    if (std.mem.eql(u8, base, "plugin.wasm")) {
        if (std.fs.path.dirname(source)) |dir| return std.fs.path.basename(dir);
    }
    return if (std.mem.endsWith(u8, base, ".wasm")) base[0 .. base.len - 5] else base;
}

fn curl(gpa: Allocator, io: Io, url: []const u8, limit: usize) !std.process.RunResult {
    return std.process.run(gpa, io, .{
        .argv = &.{ "curl", "-fsSL", url },
        .stdout_limit = .limited(limit),
        .stderr_limit = .limited(64 * 1024),
    });
}

fn exitCode(term: std.process.Child.Term) ?u8 {
    return switch (term) {
        .exited => |code| code,
        else => null,
    };
}

fn installFromUrl(gpa: Allocator, io: Io, plugin_dir: []const u8, url: []const u8, w: *Io.Writer, ew: *Io.Writer) !u8 {
    const res = curl(gpa, io, url, loader.max_wasm_bytes) catch |e| {
        try ew.print("failed to run curl: {t}\n", .{e});
        return 1;
    };
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    if (exitCode(res.term) != 0) {
        try ew.print("download failed: {s}\n", .{res.stderr});
        return 1;
    }
    if (!isWasmBinary(res.stdout)) {
        try ew.writeAll("error: downloaded file is not a WebAssembly binary (expected \\0asm header)\n");
        return 1;
    }

    // A `.../plugin.wasm` may publish its `plugin.toml` alongside, as the official site does.
    if (std.mem.endsWith(u8, url, "/plugin.wasm")) {
        const toml_url = try std.fmt.allocPrint(gpa, "{s}toml", .{url[0 .. url.len - "wasm".len]});
        defer gpa.free(toml_url);
        const toml = curl(gpa, io, toml_url, loader.max_manifest_bytes) catch |e| {
            try ew.print("failed to run curl: {t}\n", .{e});
            return 1;
        };
        defer gpa.free(toml.stdout);
        defer gpa.free(toml.stderr);
        switch (exitCode(toml.term) orelse 1) {
            0 => {
                var m = manifest_mod.parse(gpa, toml.stdout) catch |e| {
                    try ew.print("invalid plugin.toml: {t}\n", .{e});
                    return 1;
                };
                defer m.deinit(gpa);
                try warnPermissionExpansion(gpa, io, plugin_dir, &m, ew);
                try writeInstalledPlugin(gpa, io, plugin_dir, &m, toml.stdout, res.stdout);
                try printInstallSummary(w, &m, plugin_dir);
                return 0;
            },
            22 => {}, // HTTP error: no manifest published
            else => {
                try ew.print("download failed: {s}\n", .{toml.stderr});
                return 1;
            },
        }
    }
    return installBare(gpa, io, plugin_dir, url, res.stdout, w, ew);
}

fn writeInstalledPlugin(
    gpa: Allocator,
    io: Io,
    plugin_dir: []const u8,
    m: *const manifest_mod.Manifest,
    toml_bytes: []const u8,
    wasm_bytes: []const u8,
) !void {
    const dest_dir = try std.fs.path.join(gpa, &.{ plugin_dir, m.id });
    defer gpa.free(dest_dir);
    try Io.Dir.cwd().createDirPath(io, dest_dir);

    const toml_dst = try std.fs.path.join(gpa, &.{ dest_dir, "plugin.toml" });
    defer gpa.free(toml_dst);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = toml_dst, .data = toml_bytes });

    const wasm_dst = try std.fs.path.join(gpa, &.{ dest_dir, m.entry });
    defer gpa.free(wasm_dst);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = wasm_dst, .data = wasm_bytes });
}

fn writeList(w: *Io.Writer, list: []const []u8) !void {
    if (list.len == 0) {
        try w.writeAll("none");
        return;
    }
    try w.writeByte('[');
    for (list, 0..) |item, i| {
        if (i > 0) try w.writeAll(", ");
        try w.writeAll(item);
    }
    try w.writeByte(']');
}

fn contains(list: []const []u8, name: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, name)) return true;
    return false;
}

fn warnPermissionExpansion(
    gpa: Allocator,
    io: Io,
    plugin_dir: []const u8,
    next: *const manifest_mod.Manifest,
    ew: *Io.Writer,
) !void {
    const prev_toml = try std.fs.path.join(gpa, &.{ plugin_dir, next.id, "plugin.toml" });
    defer gpa.free(prev_toml);
    const bytes = Io.Dir.cwd().readFileAlloc(io, prev_toml, gpa, .limited(loader.max_manifest_bytes)) catch return;
    defer gpa.free(bytes);
    var prev = manifest_mod.parse(gpa, bytes) catch return;
    defer prev.deinit(gpa);

    const lsp_added = !prev.permissions.lsp and next.permissions.lsp;
    const fs_added = !prev.permissions.fs_read and next.permissions.fs_read;
    var exec_added = false;
    for (next.permissions.exec) |cmd| {
        if (!prev.permissions.allowsExec(cmd)) {
            exec_added = true;
            break;
        }
    }
    const env_added = for (next.permissions.client_env) |name| {
        if (!contains(prev.permissions.client_env, name)) break true;
    } else false;
    if (!lsp_added and !fs_added and !exec_added and !env_added) return;

    try ew.print("warning: reinstalling '{s}' expands permissions:", .{next.id});
    if (lsp_added) try ew.writeAll(" lsp=false->true");
    if (fs_added) try ew.writeAll(" fs_read=false->true");
    if (exec_added) {
        try ew.writeAll(" exec+=[");
        var first = true;
        for (next.permissions.exec) |cmd| {
            if (prev.permissions.allowsExec(cmd)) continue;
            if (!first) try ew.writeAll(", ");
            first = false;
            try ew.writeAll(cmd);
        }
        try ew.writeByte(']');
    }
    if (env_added) {
        try ew.writeAll(" client_env+=[");
        var first = true;
        for (next.permissions.client_env) |name| {
            if (contains(prev.permissions.client_env, name)) continue;
            if (!first) try ew.writeAll(", ");
            first = false;
            try ew.writeAll(name);
        }
        try ew.writeByte(']');
    }
    try ew.writeByte('\n');
}

fn printInstallSummary(w: *Io.Writer, m: *const manifest_mod.Manifest, plugin_dir: []const u8) !void {
    try w.print("installed plugin '{s}' ({s}) into {s}/{s}\n", .{ m.id, m.version, plugin_dir, m.id });
    try w.print("permissions: lsp={any}, exec=", .{m.permissions.lsp});
    try writeList(w, m.permissions.exec);
    try w.print(", fs_read={any}, client_env=", .{m.permissions.fs_read});
    try writeList(w, m.permissions.client_env);
    try w.writeByte('\n');
}

fn cmdRemove(gpa: Allocator, io: Io, plugin_dir: []const u8, id: []const u8, w: *Io.Writer, ew: *Io.Writer) !u8 {
    if (!manifest_mod.isValidId(id)) {
        try ew.print("invalid plugin id: {s}\n", .{id});
        return 2;
    }
    const target = try std.fs.path.join(gpa, &.{ plugin_dir, id });
    defer gpa.free(target);
    Io.Dir.cwd().deleteTree(io, target) catch |e| {
        try ew.print("failed to remove {s}: {t}\n", .{ target, e });
        return 1;
    };
    try w.print("removed plugin '{s}'\n", .{id});
    return 0;
}

fn isWasmBinary(bytes: []const u8) bool {
    return bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], "\x00asm");
}

fn sanitizeId(gpa: Allocator, raw: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (raw) |c| {
        if (c >= 'A' and c <= 'Z') {
            try out.append(gpa, c + ('a' - 'A'));
        } else if ((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '-' or c == '_') {
            try out.append(gpa, c);
        } else {
            try out.append(gpa, '-');
        }
        if (out.items.len >= 64) break;
    }
    if (out.items.len == 0) try out.appendSlice(gpa, "plugin");
    return out.toOwnedSlice(gpa);
}

const testing = std.testing;

test "plugin_cli: sanitizeId normalizes characters, empty input, and length" {
    const a = testing.allocator;
    const s1 = try sanitizeId(a, "My.Plugin v1!");
    defer a.free(s1);
    try testing.expectEqualStrings("my-plugin-v1-", s1);

    const s2 = try sanitizeId(a, "");
    defer a.free(s2);
    try testing.expectEqualStrings("plugin", s2);

    const long: [80]u8 = @splat('a');
    const s3 = try sanitizeId(a, &long);
    defer a.free(s3);
    try testing.expectEqual(@as(usize, 64), s3.len);
}

test "plugin_cli: a plugin.wasm is named after its directory" {
    try testing.expectEqualStrings("ty", bareStem("https://example.com/plugins/ty/plugin.wasm"));
    try testing.expectEqualStrings("ty", bareStem("official-plugins/ty/plugin.wasm"));
    try testing.expectEqualStrings("plugin", bareStem("plugin.wasm"));
    try testing.expectEqualStrings("MyTool", bareStem("/tmp/MyTool.wasm"));
}

test "plugin_cli: install, list, remove, and validation" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    defer a.free(root);
    const plugin_dir = try std.fs.path.join(a, &.{ root, "plugins" });
    defer a.free(plugin_dir);

    var out_buf: std.Io.Writer.Allocating = .init(a);
    defer out_buf.deinit();
    var err_buf: std.Io.Writer.Allocating = .init(a);
    defer err_buf.deinit();

    // Reject http:// URLs.
    const http_rc = try cmdInstall(a, testing.io, plugin_dir, "http://example.com/foo.wasm", &out_buf.writer, &err_buf.writer);
    try testing.expectEqual(@as(u8, 1), http_rc);
    try testing.expect(std.mem.indexOf(u8, err_buf.written(), "https://") != null);

    // Reject non-Wasm local file.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bad.wasm", .data = "not wasm" });
    const bad_path = try std.fs.path.join(a, &.{ root, "bad.wasm" });
    defer a.free(bad_path);
    err_buf.clearRetainingCapacity();
    const bad_rc = try cmdInstall(a, testing.io, plugin_dir, bad_path, &out_buf.writer, &err_buf.writer);
    try testing.expectEqual(@as(u8, 1), bad_rc);
    try testing.expect(std.mem.indexOf(u8, err_buf.written(), "not a WebAssembly binary") != null);

    // Install bare .wasm file with valid header.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "MyTool.wasm", .data = "\x00asm\x01\x00\x00\x00" });
    const bare_path = try std.fs.path.join(a, &.{ root, "MyTool.wasm" });
    defer a.free(bare_path);
    out_buf.clearRetainingCapacity();
    const bare_rc = try cmdInstall(a, testing.io, plugin_dir, bare_path, &out_buf.writer, &err_buf.writer);
    try testing.expectEqual(@as(u8, 0), bare_rc);
    try testing.expect(std.mem.indexOf(u8, out_buf.written(), "installed plugin 'mytool'") != null);

    // Install from local plugin directory with plugin.toml.
    try tmp.dir.createDirPath(testing.io, "dir-plugin");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "dir-plugin/plugin.toml",
        .data = "id = \"dir-plug\"\nversion = \"1.2.3\"\nabi_version = 1\nentry = \"plugin.wasm\"\n[permissions]\nlsp = false\nexec = [\"zls\"]\n",
    });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "dir-plugin/plugin.wasm",
        .data = "\x00asm\x01\x00\x00\x00",
    });
    const dir_src = try std.fs.path.join(a, &.{ root, "dir-plugin" });
    defer a.free(dir_src);
    out_buf.clearRetainingCapacity();
    const dir_rc = try cmdInstall(a, testing.io, plugin_dir, dir_src, &out_buf.writer, &err_buf.writer);
    try testing.expectEqual(@as(u8, 0), dir_rc);
    try testing.expect(std.mem.indexOf(u8, out_buf.written(), "exec=[zls]") != null);

    // Reinstalling with expanded permissions warns with the diff.
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "dir-plugin/plugin.toml",
        .data = "id = \"dir-plug\"\nversion = \"1.2.4\"\nabi_version = 1\nentry = \"plugin.wasm\"\n[permissions]\nlsp = true\nexec = [\"zls\", \"zig\"]\nclient_env = [\"TERM\"]\n",
    });
    err_buf.clearRetainingCapacity();
    const upgrade_rc = try cmdInstall(a, testing.io, plugin_dir, dir_src, &out_buf.writer, &err_buf.writer);
    try testing.expectEqual(@as(u8, 0), upgrade_rc);
    try testing.expect(std.mem.indexOf(u8, err_buf.written(), "expands permissions") != null);
    try testing.expect(std.mem.indexOf(u8, err_buf.written(), "lsp=false->true") != null);
    try testing.expect(std.mem.indexOf(u8, err_buf.written(), "exec+=[zig]") != null);
    try testing.expect(std.mem.indexOf(u8, err_buf.written(), "client_env+=[TERM]") != null);
    try testing.expect(std.mem.indexOf(u8, out_buf.written(), "client_env=[TERM]") != null);

    // List installed plugins shows command names.
    out_buf.clearRetainingCapacity();
    const list_rc = try cmdList(a, testing.io, plugin_dir, &out_buf.writer);
    try testing.expectEqual(@as(u8, 0), list_rc);
    try testing.expect(std.mem.indexOf(u8, out_buf.written(), "mytool") != null);
    try testing.expect(std.mem.indexOf(u8, out_buf.written(), "dir-plug\t1.2.4\t(lsp=true, exec=[zls, zig], client_env=[TERM])") != null);

    // Reject invalid id on remove.
    err_buf.clearRetainingCapacity();
    const inv_rc = try cmdRemove(a, testing.io, plugin_dir, "../escape", &out_buf.writer, &err_buf.writer);
    try testing.expectEqual(@as(u8, 2), inv_rc);

    // Remove installed plugin and verify list no longer contains it.
    out_buf.clearRetainingCapacity();
    const rem_rc = try cmdRemove(a, testing.io, plugin_dir, "mytool", &out_buf.writer, &err_buf.writer);
    try testing.expectEqual(@as(u8, 0), rem_rc);

    out_buf.clearRetainingCapacity();
    _ = try cmdList(a, testing.io, plugin_dir, &out_buf.writer);
    try testing.expect(std.mem.indexOf(u8, out_buf.written(), "mytool") == null);
    try testing.expect(std.mem.indexOf(u8, out_buf.written(), "dir-plug") != null);
}
