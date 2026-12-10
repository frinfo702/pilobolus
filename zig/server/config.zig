//! The validated configuration schema `init.lua` returns, and the sandboxed evaluation that
//! produces it. Port of the schema part of `crates/editor_server/src/config.rs`.
//!
//! Lua tables follow serde's shape: booleans, integers, strings, arrays for sequences, and
//! maps for tables with named keys. Unknown keys are errors, as `deny_unknown_fields` makes
//! them. `theme`, `keymap` and `plugins` are accepted but not applied yet (their ports are
//! their own pieces); the config says so instead of silently ignoring them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const lua = @import("../lua/lua.zig");
const Value = std.json.Value;
const oom = @import("../sum_tree/sum_tree.zig").oom;

pub const memory_limit_bytes: usize = 16 * 1024 * 1024;
pub const instruction_limit: u64 = 1_000_000;

pub const Dialect = enum { helix, vim };

/// One language server under `lsp.servers.<language>`.
pub const Server = struct {
    enabled: bool = true,
    /// Owned.
    command: ?[]u8 = null,
    /// Owned slice and strings.
    args: [][]u8 = &.{},
    /// Owned slice and strings; null keeps the built-in markers.
    root_markers: ?[][]u8 = null,
    /// In the config's JSON arena.
    init_options: ?Value = null,
    /// In the config's JSON arena.
    settings: ?Value = null,

    fn deinit(s: *Server, gpa: Allocator) void {
        if (s.command) |cmd| gpa.free(cmd);
        for (s.args) |a| gpa.free(a);
        gpa.free(s.args);
        if (s.root_markers) |m| {
            for (m) |x| gpa.free(x);
            gpa.free(m);
        }
    }
};

pub const Plugin = struct {
    enabled: bool = true,
    /// Owned slice and strings.
    allow: [][]u8 = &.{},

    fn deinit(p: *Plugin, gpa: Allocator) void {
        for (p.allow) |a| gpa.free(a);
        gpa.free(p.allow);
    }
};

pub const Config = struct {
    gpa: Allocator,
    dialect: Dialect = .helix,
    tab_width: u8 = 4,
    insert_spaces: bool = true,
    syntax_enabled: bool = true,
    syntax_highlight: bool = true,
    syntax_selection: bool = true,
    line_numbers: bool = true,
    relative_line_numbers: bool = false,
    statusline: bool = true,
    watch: bool = true,
    debounce_ms: u16 = 20,
    index_enabled: bool = true,
    /// Owned slice and strings.
    index_exclude: [][]u8 = &.{},
    index_threads: u16 = 0,
    lsp_enabled: bool = true,
    lsp_timeout_ms: u32 = 2000,
    lsp_max_restarts: u32 = 5,
    lsp_servers: std.StringArrayHashMapUnmanaged(Server) = .empty,
    capture_enabled: bool = true,
    capture_max_records: u32 = 1000,
    capture_max_bytes: u64 = 64 << 20,
    plugins: std.StringArrayHashMapUnmanaged(Plugin) = .empty,
    plugin_workers: u32 = 2,
    /// JSON values (`init_options`, `settings`) live here.
    json: std.heap.ArenaAllocator,
    /// Sections accepted but not applied yet, reported once each.
    warnings: std.ArrayList([]u8) = .empty,

    pub fn init(gpa: Allocator) Config {
        return .{ .gpa = gpa, .json = .init(gpa) };
    }

    pub fn deinit(c: *Config) void {
        for (c.index_exclude) |s| c.gpa.free(s);
        c.gpa.free(c.index_exclude);
        var servers = c.lsp_servers.iterator();
        while (servers.next()) |e| {
            c.gpa.free(e.key_ptr.*);
            e.value_ptr.deinit(c.gpa);
        }
        c.lsp_servers.deinit(c.gpa);
        var plugins = c.plugins.iterator();
        while (plugins.next()) |e| {
            c.gpa.free(e.key_ptr.*);
            e.value_ptr.deinit(c.gpa);
        }
        c.plugins.deinit(c.gpa);
        for (c.warnings.items) |w| c.gpa.free(w);
        c.warnings.deinit(c.gpa);
        c.json.deinit();
        c.* = undefined;
    }
};

/// Evaluates `source` inside the sandbox and validates the schema it returns. On failure
/// `why` is an owned message the caller frees with `gpa`.
pub const EvalError = error{ Config, OutOfMemory };

pub fn eval(gpa: Allocator, source: []const u8, why: *[]const u8) EvalError!Config {
    why.* = "";
    var vm = lua.Vm.init(gpa, memory_limit_bytes, instruction_limit) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Lua => return failMsg(gpa, why, "failed to initialize sandboxed Lua VM", .{}),
    };
    defer vm.deinit();
    vm.sandbox();
    vm.installPb();
    vm.eval(source) catch {
        const text = vm.errorText(gpa);
        defer gpa.free(text);
        return failMsg(gpa, why, "lua config error: {s}", .{text});
    };

    var c: Config = .init(gpa);
    errdefer c.deinit();
    // The result is on top; a nil result means the config went through `pb.setup`.
    if (vm.isNil(-1)) {
        vm.pop(1);
        vm.pushPbConfig();
    }
    defer vm.pop(1);
    switch (lua.lua_type(vm.L, -1)) {
        lua.tnil => return c,
        lua.ttable => try parse(&c, &vm, why),
        else => return failMsg(gpa, why, "config must return a table, got {s}", .{typeName(&vm, -1)}),
    }
    return c;
}

fn failMsg(gpa: Allocator, why: *[]const u8, comptime fmt: []const u8, args: anytype) error{Config} {
    why.* = std.fmt.allocPrint(gpa, fmt, args) catch oom();
    return error.Config;
}

/// The Lua type name of the value at `idx`, as Lua spells it.
fn typeName(vm: *lua.Vm, idx: c_int) []const u8 {
    return std.mem.span(lua.lua_typename(vm.L, lua.lua_type(vm.L, idx)));
}

const Parser = struct {
    c: *Config,
    vm: *lua.Vm,
    why: *[]const u8,

    fn fail(p: *Parser, comptime fmt: []const u8, args: anytype) error{Config} {
        return failMsg(p.c.gpa, p.why, fmt, args);
    }

    fn gpa(p: *Parser) Allocator {
        return p.c.gpa;
    }

    fn typeNameAt(p: *Parser, idx: c_int) []const u8 {
        return typeName(p.vm, idx);
    }

    /// Errors on any key of the table at `idx` that is not in `keys`.
    fn checkKeys(p: *Parser, idx: c_int, comptime keys: []const []const u8) error{Config}!void {
        const abs = lua.lua_absindex(p.vm.L, idx);
        lua.lua_pushnil(p.vm.L);
        while (lua.lua_next(p.vm.L, abs) != 0) {
            defer p.vm.pop(1);
            var len: usize = 0;
            const key = p.vm.string(-2, &len) orelse
                return p.fail("a config section's keys must be strings", .{});
            var known = false;
            inline for (keys) |k| {
                if (std.mem.eql(u8, key, k)) known = true;
            }
            if (!known) return p.fail("unknown field `{s}`", .{key});
        }
    }

    /// The table field `name` of the table at `idx`; leaves it on the stack when it is one.
    fn table(p: *Parser, idx: c_int, name: []const u8) error{Config}!bool {
        p.vm.getfield(idx, name);
        switch (lua.lua_type(p.vm.L, -1)) {
            lua.tnil => {
                p.vm.pop(1);
                return false;
            },
            lua.ttable => return true,
            else => {
                const got = p.typeNameAt(-1);
                p.vm.pop(1);
                return p.fail("`{s}` must be a table, got {s}", .{ name, got });
            },
        }
    }

    /// Reads the boolean field `name`; leaves `out` alone when it is absent.
    fn boolean(p: *Parser, idx: c_int, name: []const u8, out: *bool) error{Config}!void {
        p.vm.getfield(idx, name);
        defer p.vm.pop(1);
        if (p.vm.isNil(-1)) return;
        if (lua.lua_type(p.vm.L, -1) != lua.tboolean)
            return p.fail("`{s}` must be a boolean, got {s}", .{ name, p.typeNameAt(-1) });
        out.* = p.vm.boolean(-1);
    }

    /// Reads the integer field `name`, checked against `min..=max`; absent leaves `out`.
    fn int(p: *Parser, idx: c_int, name: []const u8, min: i64, max: i64, out: anytype) error{Config}!void {
        p.vm.getfield(idx, name);
        defer p.vm.pop(1);
        if (p.vm.isNil(-1)) return;
        const n = p.vm.integer(-1) orelse
            return p.fail("`{s}` must be an integer, got {s}", .{ name, p.typeNameAt(-1) });
        if (n < min or n > max)
            return p.fail("`{s}` must be in {d}..={d}, got {d}", .{ name, min, max, n });
        out.* = @intCast(n);
    }

    /// Reads the string field `name`; copied into the config's allocator.
    fn string(p: *Parser, idx: c_int, name: []const u8) error{Config}!?[]u8 {
        p.vm.getfield(idx, name);
        defer p.vm.pop(1);
        if (p.vm.isNil(-1)) return null;
        if (lua.lua_type(p.vm.L, -1) != lua.tstring)
            return p.fail("`{s}` must be a string, got {s}", .{ name, p.typeNameAt(-1) });
        var len: usize = 0;
        const s = p.vm.string(-1, &len).?;
        return p.gpa().dupe(u8, s) catch oom();
    }

    /// Reads the string list field `name`; owned by the config. Null when absent.
    fn stringList(p: *Parser, idx: c_int, name: []const u8) error{Config}!?[][]u8 {
        p.vm.getfield(idx, name);
        defer p.vm.pop(1);
        if (p.vm.isNil(-1)) return null;
        if (lua.lua_type(p.vm.L, -1) != lua.ttable)
            return p.fail("`{s}` must be an array of strings, got {s}", .{ name, p.typeNameAt(-1) });
        const arr = lua.lua_absindex(p.vm.L, -1);
        const n = lua.lua_rawlen(p.vm.L, arr);
        const out = p.gpa().alloc([]u8, n) catch oom();
        var filled: usize = 0;
        errdefer {
            for (out[0..filled]) |s| p.gpa().free(s);
            p.gpa().free(out);
        }
        for (0..n) |i| {
            _ = lua.lua_rawgeti(p.vm.L, arr, @intCast(i + 1));
            defer p.vm.pop(1);
            if (lua.lua_type(p.vm.L, -1) != lua.tstring)
                return p.fail("`{s}` entries must be strings, got {s}", .{ name, p.typeNameAt(-1) });
            var len: usize = 0;
            const s = p.vm.string(-1, &len).?;
            out[i] = p.gpa().dupe(u8, s) catch oom();
            filled += 1;
        }
        return out;
    }
};

fn parse(c: *Config, vm: *lua.Vm, why: *[]const u8) error{Config}!void {
    var p: Parser = .{ .c = c, .vm = vm, .why = why };
    const root = lua.lua_absindex(vm.L, -1);
    try p.checkKeys(root, &.{
        "dialect", "editor",  "syntax", "ui",      "external",       "index",
        "lsp",     "capture", "theme",  "plugins", "plugin_workers", "keymap",
    });

    vm.getfield(root, "dialect");
    if (!vm.isNil(-1)) {
        var len: usize = 0;
        const d = vm.string(-1, &len) orelse
            return p.fail("`dialect` must be \"helix\" or \"vim\", got {s}", .{p.typeNameAt(-1)});
        if (std.mem.eql(u8, d, "helix")) {
            c.dialect = .helix;
        } else if (std.mem.eql(u8, d, "vim")) {
            c.dialect = .vim;
        } else return p.fail("`dialect` must be \"helix\" or \"vim\", got \"{s}\"", .{d});
    }
    vm.pop(1);

    if (try p.table(root, "editor")) {
        defer vm.pop(1);
        try p.checkKeys(-1, &.{ "tab_width", "insert_spaces" });
        try p.int(-1, "tab_width", 1, 16, &c.tab_width);
        try p.boolean(-1, "insert_spaces", &c.insert_spaces);
    }
    if (try p.table(root, "syntax")) {
        defer vm.pop(1);
        try p.checkKeys(-1, &.{ "enabled", "highlight", "selection" });
        try p.boolean(-1, "enabled", &c.syntax_enabled);
        try p.boolean(-1, "highlight", &c.syntax_highlight);
        try p.boolean(-1, "selection", &c.syntax_selection);
    }
    if (try p.table(root, "ui")) {
        defer vm.pop(1);
        try p.checkKeys(-1, &.{ "line_numbers", "relative_line_numbers", "statusline" });
        try p.boolean(-1, "line_numbers", &c.line_numbers);
        try p.boolean(-1, "relative_line_numbers", &c.relative_line_numbers);
        try p.boolean(-1, "statusline", &c.statusline);
    }
    if (try p.table(root, "external")) {
        defer vm.pop(1);
        try p.checkKeys(-1, &.{ "watch", "debounce_ms" });
        try p.boolean(-1, "watch", &c.watch);
        // `MAX_WATCH_BATCH_DELAY_MS`.
        try p.int(-1, "debounce_ms", 0, 250, &c.debounce_ms);
    }
    if (try p.table(root, "index")) {
        defer vm.pop(1);
        try p.checkKeys(-1, &.{ "enabled", "exclude", "threads" });
        try p.boolean(-1, "enabled", &c.index_enabled);
        if (try p.stringList(-1, "exclude")) |list| {
            var kept = false;
            defer if (!kept) {
                for (list) |s| p.gpa().free(s);
                p.gpa().free(list);
            };
            for (list) |pattern| {
                if (std.mem.trim(u8, pattern, " \t\r\n").len == 0)
                    return p.fail("index.exclude patterns must not be empty", .{});
            }
            c.index_exclude = list;
            kept = true;
        }
        try p.int(-1, "threads", 0, std.math.maxInt(u16), &c.index_threads);
    }
    if (try p.table(root, "lsp")) {
        defer vm.pop(1);
        try p.checkKeys(-1, &.{ "enabled", "timeout_ms", "max_restarts", "servers" });
        try p.boolean(-1, "enabled", &c.lsp_enabled);
        try p.int(-1, "timeout_ms", 100, 60_000, &c.lsp_timeout_ms);
        try p.int(-1, "max_restarts", 0, 20, &c.lsp_max_restarts);
        if (try p.table(-1, "servers")) {
            defer vm.pop(1);
            const servers = lua.lua_absindex(vm.L, -1);
            lua.lua_pushnil(vm.L);
            while (lua.lua_next(vm.L, servers) != 0) {
                defer vm.pop(1);
                var len: usize = 0;
                const lang = vm.string(-2, &len) orelse
                    return p.fail("lsp.servers keys must be language names", .{});
                if (lua.lua_type(vm.L, -1) != lua.ttable)
                    return p.fail("lsp.servers.{s} must be a table, got {s}", .{ lang, p.typeNameAt(-1) });
                const owned_lang = p.gpa().dupe(u8, lang) catch oom();
                var lang_kept = false;
                defer if (!lang_kept) p.gpa().free(owned_lang);
                var srv: Server = .{};
                var srv_kept = false;
                defer if (!srv_kept) srv.deinit(p.gpa());
                const srv_idx = lua.lua_absindex(vm.L, -1);
                try p.checkKeys(srv_idx, &.{ "enabled", "command", "args", "root_markers", "init_options", "settings" });
                try p.boolean(srv_idx, "enabled", &srv.enabled);
                srv.command = try p.string(srv_idx, "command");
                if (srv.command) |cmd| {
                    if (std.mem.trim(u8, cmd, " \t\r\n").len == 0)
                        return p.fail("lsp.servers.{s}.command must not be empty", .{owned_lang});
                }
                srv.args = try p.stringList(srv_idx, "args") orelse &.{};
                srv.root_markers = try p.stringList(srv_idx, "root_markers");
                srv.init_options = try jsonField(&p, srv_idx, "init_options");
                srv.settings = try jsonField(&p, srv_idx, "settings");
                c.lsp_servers.put(p.gpa(), owned_lang, srv) catch oom();
                lang_kept = true;
                srv_kept = true;
            }
        }
    }
    if (try p.table(root, "capture")) {
        defer vm.pop(1);
        try p.checkKeys(-1, &.{ "enabled", "max_records", "max_bytes" });
        try p.boolean(-1, "enabled", &c.capture_enabled);
        try p.int(-1, "max_records", 1, 100_000, &c.capture_max_records);
        // Any u64 from 4096 up.
        vm.getfield(-1, "max_bytes");
        defer vm.pop(1);
        if (!vm.isNil(-1)) {
            const n = vm.integer(-1) orelse
                return p.fail("`max_bytes` must be an integer, got {s}", .{p.typeNameAt(-1)});
            if (n < 4096) return p.fail("capture.max_bytes must be at least 4096, got {d}", .{n});
            c.capture_max_bytes = @intCast(n);
        }
    }
    if (try p.table(root, "plugins")) {
        defer vm.pop(1);
        const plugins = lua.lua_absindex(vm.L, -1);
        lua.lua_pushnil(vm.L);
        while (lua.lua_next(vm.L, plugins) != 0) {
            defer vm.pop(1);
            var len: usize = 0;
            const name = vm.string(-2, &len) orelse
                return p.fail("plugin names must be strings", .{});
            if (!validPluginName(name))
                return p.fail("plugins.{s}: a plugin name must match [a-z0-9_-]+", .{name});
            if (lua.lua_type(vm.L, -1) != lua.ttable)
                return p.fail("plugins.{s} must be a table, got {s}", .{ name, p.typeNameAt(-1) });
            const owned_name = p.gpa().dupe(u8, name) catch oom();
            var name_kept = false;
            defer if (!name_kept) p.gpa().free(owned_name);
            var plugin: Plugin = .{};
            var plugin_kept = false;
            defer if (!plugin_kept) plugin.deinit(p.gpa());
            const idx = lua.lua_absindex(vm.L, -1);
            try p.checkKeys(idx, &.{ "enabled", "allow" });
            try p.boolean(idx, "enabled", &plugin.enabled);
            if (try p.stringList(idx, "allow")) |allow| {
                var allow_kept = false;
                defer if (!allow_kept) {
                    for (allow) |a| p.gpa().free(a);
                    p.gpa().free(allow);
                };
                for (allow) |a| {
                    if (!std.mem.eql(u8, a, "buffer.read") and !std.mem.eql(u8, a, "buffer.edit") and
                        !std.mem.eql(u8, a, "query") and !std.mem.eql(u8, a, "lsp"))
                        return p.fail("plugins.{s}.allow: unknown permission \"{s}\"", .{ owned_name, a });
                }
                plugin.allow = allow;
                allow_kept = true;
            }
            c.plugins.put(p.gpa(), owned_name, plugin) catch oom();
            name_kept = true;
            plugin_kept = true;
        }
    }
    try p.int(root, "plugin_workers", 1, 16, &c.plugin_workers);

    // Accepted, not applied yet: say so once each.
    for ([_][]const u8{ "theme", "keymap" }) |section| {
        vm.getfield(root, section);
        defer vm.pop(1);
        if (!vm.isNil(-1)) c.warnings.append(p.gpa(), std.fmt.allocPrint(p.gpa(), "the Zig server does not apply `{s}` yet", .{section}) catch oom()) catch oom();
    }
    if (c.plugins.count() > 0) c.warnings.append(p.gpa(), p.gpa().dupe(u8, "the Zig server does not run plugins yet") catch oom()) catch oom();
}

/// The field `name` of the table at `idx` as JSON; null when absent.
fn jsonField(p: *Parser, idx: c_int, name: []const u8) error{Config}!?Value {
    p.vm.getfield(idx, name);
    defer p.vm.pop(1);
    if (p.vm.isNil(-1)) return null;
    return try toJson(p, p.c.json.allocator(), -1);
}

/// A Lua value as the JSON `serde_json` would carry it: sequences become arrays, other
/// tables objects, and anything else is an error.
fn toJson(p: *Parser, arena: Allocator, idx: c_int) error{Config}!Value {
    switch (lua.lua_type(p.vm.L, idx)) {
        lua.tnil => return .null,
        lua.tboolean => return .{ .bool = p.vm.boolean(idx) },
        lua.tnumber => {
            if (p.vm.integer(idx)) |n| return .{ .integer = n };
            return .{ .float = p.vm.number(idx) orelse 0 };
        },
        lua.tstring => {
            var len: usize = 0;
            const s = p.vm.string(idx, &len).?;
            return .{ .string = arena.dupe(u8, s) catch oom() };
        },
        lua.ttable => {},
        else => return p.fail("a config table must hold only plain values, got {s}", .{p.typeNameAt(idx)}),
    }
    const abs = lua.lua_absindex(p.vm.L, idx);
    const n = lua.lua_rawlen(p.vm.L, abs);
    // A sequence: integer keys `1..n`, and nothing else.
    var count: usize = 0;
    var sequence = true;
    lua.lua_pushnil(p.vm.L);
    while (lua.lua_next(p.vm.L, abs) != 0) {
        defer p.vm.pop(1);
        count += 1;
        const key = p.vm.integer(-2);
        if (key == null or key.? < 1 or key.? > @as(i64, @intCast(n))) sequence = false;
    }
    if (sequence and count == n) {
        var arr: std.json.Array = .init(arena);
        for (0..n) |i| {
            _ = lua.lua_rawgeti(p.vm.L, abs, @intCast(i + 1));
            defer p.vm.pop(1);
            arr.append(try toJson(p, arena, -1)) catch oom();
        }
        return .{ .array = arr };
    }
    var obj: std.json.ObjectMap = .empty;
    lua.lua_pushnil(p.vm.L);
    while (lua.lua_next(p.vm.L, abs) != 0) {
        defer p.vm.pop(1);
        var len: usize = 0;
        const key = p.vm.string(-2, &len) orelse
            return p.fail("a config map's keys must be strings or 1..n integers", .{});
        obj.put(arena, arena.dupe(u8, key) catch oom(), try toJson(p, arena, -1)) catch oom();
    }
    return .{ .object = obj };
}

fn validPluginName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '_' and c != '-') return false;
    }
    return true;
}

const t = std.testing;

fn evalOk(source: []const u8) !Config {
    var why: []const u8 = "";
    return eval(t.allocator, source, &why) catch |e| {
        std.debug.print("config error: {s}\n", .{why});
        t.allocator.free(why);
        return e;
    };
}

fn expectRejected(source: []const u8, want: []const u8) !void {
    var why: []const u8 = "";
    const result = eval(t.allocator, source, &why);
    defer t.allocator.free(why);
    if (result) |cfg| {
        var c = cfg;
        c.deinit();
        return error.TestUnexpectedResult;
    } else |_| {}
    try t.expect(std.mem.indexOf(u8, why, want) != null);
}

test "defaults, a dialect, and the editor, syntax and ui sections" {
    {
        var c = try evalOk("");
        c.deinit();
    }
    var d = try evalOk("return {}");
    try t.expectEqual(Dialect.helix, d.dialect);
    try t.expectEqual(@as(u8, 4), d.tab_width);
    try t.expect(d.insert_spaces);
    try t.expect(d.line_numbers);
    try t.expect(!d.relative_line_numbers);
    try t.expect(d.statusline);

    d.deinit();
    d = try evalOk("return { dialect = 'vim', editor = { tab_width = 8, insert_spaces = false }, syntax = { highlight = false }, ui = { line_numbers = false, relative_line_numbers = true, statusline = false } }");
    defer d.deinit();
    try t.expectEqual(Dialect.vim, d.dialect);
    try t.expectEqual(@as(u8, 8), d.tab_width);
    try t.expect(!d.insert_spaces);
    try t.expect(d.syntax_enabled);
    try t.expect(!d.syntax_highlight);
    try t.expect(!d.line_numbers);
    try t.expect(d.relative_line_numbers);
    try t.expect(!d.statusline);

    try expectRejected("return { editor = { tab_width = 99 } }", "1..=16");
    try expectRejected("return { editor = { tab_width = 0 } }", "1..=16");
    try expectRejected("return { dialect = 'kakoune' }", "helix");
    try expectRejected("return { ui = { color = true } }", "unknown field");
}

test "external, index and capture sections and their limits" {
    var c = try evalOk("return { external = { watch = false, debounce_ms = 250 }, index = { enabled = false, exclude = { 'vendor/', '*.min.js' }, threads = 2 }, capture = { max_records = 10 } }");
    defer c.deinit();
    try t.expect(!c.watch);
    try t.expectEqual(@as(u16, 250), c.debounce_ms);
    try t.expect(!c.index_enabled);
    try t.expectEqual(@as(usize, 2), c.index_exclude.len);
    try t.expectEqualStrings("vendor/", c.index_exclude[0]);
    try t.expectEqual(@as(u16, 2), c.index_threads);
    try t.expectEqual(@as(u32, 10), c.capture_max_records);

    try expectRejected("return { external = { debounce_ms = 251 } }", "0..=250");
    try expectRejected("return { capture = { max_records = 0 } }", "1..=100000");
    try expectRejected("return { capture = { max_bytes = 4095 } }", "at least 4096");
    try expectRejected("return { index = { exclude = { '' } } }", "must not be empty");
}

test "lsp servers follow the built-in choices and the user's" {
    var c = try evalOk(
        \\return {
        \\    lsp = {
        \\        timeout_ms = 500,
        \\        servers = {
        \\            rust = { command = "ra-wrapper", args = { "--log" } },
        \\            lua = { enabled = false },
        \\            zig = { command = "zls", root_markers = { "build.zig" }, init_options = { a = 1 } },
        \\        },
        \\    },
        \\}
    );
    defer c.deinit();
    try t.expectEqual(@as(u32, 500), c.lsp_timeout_ms);
    const rust = c.lsp_servers.get("rust").?;
    try t.expectEqualStrings("ra-wrapper", rust.command.?);
    try t.expectEqual(@as(usize, 1), rust.args.len);
    try t.expectEqualStrings("--log", rust.args[0]);
    try t.expect(!c.lsp_servers.get("lua").?.enabled);
    const zig = c.lsp_servers.get("zig").?;
    try t.expectEqualStrings("zls", zig.command.?);
    try t.expectEqualStrings("build.zig", zig.root_markers.?[0]);
    try t.expectEqual(@as(i64, 1), zig.init_options.?.object.get("a").?.integer);

    try expectRejected("return { lsp = { timeout_ms = 5 } }", "100..=60000");
    try expectRejected("return { lsp = { servers = { rust = { cmd = 'x' } } } }", "unknown field");
    try expectRejected("return { lsp = { servers = { rust = { command = '  ' } } } }", "must not be empty");
}

test "plugins and plugin_workers" {
    var c = try evalOk("return { plugin_workers = 3, plugins = { todo = { allow = { 'buffer.read', 'query' } } } }");
    defer c.deinit();
    try t.expectEqual(@as(u32, 3), c.plugin_workers);
    const todo = c.plugins.get("todo").?;
    try t.expect(todo.enabled);
    try t.expectEqual(@as(usize, 2), todo.allow.len);
    try t.expect(c.warnings.items.len > 0);

    try expectRejected("return { plugin_workers = 0 }", "1..=16");
    try expectRejected("return { plugins = { Bad = {} } }", "[a-z0-9_-]+");
    try expectRejected("return { plugins = { ok = { allow = { 'root' } } } }", "unknown permission");
}

test "pb.setup carries the config when the chunk returns nothing" {
    var c = try evalOk("pb.setup({ dialect = 'vim', editor = { tab_width = 2 } })\nreturn nil");
    defer c.deinit();
    try t.expectEqual(Dialect.vim, c.dialect);
    try t.expectEqual(@as(u8, 2), c.tab_width);

    // The packet's return value wins when there is one.
    var r = try evalOk("pb.setup({ dialect = 'vim' })\nreturn { dialect = 'helix' }");
    defer r.deinit();
    try t.expectEqual(Dialect.helix, r.dialect);
}

test "the sandbox has no file, OS, package or print access" {
    var c = try evalOk("return { plugin_workers = (print == nil and io == nil and os == nil and require == nil and dofile == nil) and 3 or 1 }");
    defer c.deinit();
    try t.expectEqual(@as(u32, 3), c.plugin_workers);

    try expectRejected("return { plugin_workers = os.time() }", "lua config error");
    try expectRejected("while true do end", "instruction limit");
    try expectRejected("local t = {} for i = 1, 1000000 do t[i] = ('x'):rep(64) end", "not enough memory");
}

test "theme and keymap are accepted and reported" {
    var c = try evalOk("return { theme = { keyword = 'red' }, keymap = { helix = { normal = {} } } }");
    defer c.deinit();
    try t.expectEqual(@as(usize, 2), c.warnings.items.len);
}

test "a non-table result is an error" {
    try expectRejected("return 42", "config must return a table");
}
