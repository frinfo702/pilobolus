//! The validated configuration schema `init.lua` returns, and the sandboxed evaluation that
//! produces it. Port of the schema part of `crates/editor_server/src/config.rs`.
//!
//! Lua tables follow serde's shape: booleans, integers, strings, arrays for sequences, and
//! maps for tables with named keys. Unknown keys are errors, as `deny_unknown_fields` makes
//! them. `theme` and `keymap` are accepted and applied; the other sections are validated and
//! passed to the server.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const lua = @import("../lua/lua.zig");
const sup = @import("../lsp/supervisor.zig");
const view = @import("../protocol/view.zig");
const input = @import("../protocol/input.zig");
const WireColor = view.WireColor;
const WireCellStyle = view.WireCellStyle;
const Value = std.json.Value;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const trust = @import("project_trust.zig");
const settings = @import("editor_settings.zig");
const width = @import("../protocol/width.zig");

pub const memory_limit_bytes: usize = 16 * 1024 * 1024;
pub const instruction_limit: u64 = 1_000_000;

pub const Dialect = @import("../core/command.zig").DialectKind;

/// One language server under `lsp.servers.<language>`.
pub const Server = struct {
    enabled: bool = true,
    /// Owned.
    command: ?[]u8 = null,
    /// Owned slice and strings.
    args: [][]const u8 = &.{},
    /// Whether `args` was present in the table (distinguishes an explicit empty list).
    args_set: bool = false,
    /// Owned slice and strings; null keeps the built-in markers.
    root_markers: ?[][]const u8 = null,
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

/// One language's link to a plugin-registered LSP tool (`lsp.servers.<language> = "clangd"`).
pub const LspServerRef = struct {
    language: []const u8,
    tool: []const u8,
};

/// Per-tool overrides under `lsp.tools.<id>`.
pub const LspTool = struct {
    id: []const u8,
    command: ?[]const u8 = null,
    /// Null keeps the tool's arguments; an empty slice clears them.
    args: ?[]const []const u8 = null,
    root_markers: ?[]const []const u8 = null,
    init_options: ?Value = null,
    settings: ?Value = null,
};

/// The resolved language servers plus the `lsp.servers` tool references that plugins fill in
/// after they load.
pub const ResolvedLsp = struct {
    servers: []sup.ServerSpec = &.{},
    server_refs: []LspServerRef = &.{},
    tools: []LspTool = &.{},
};

/// `keymap`: key sequences to command lines, pre-parsed at load so a key press only
/// compares. Port of `KeymapConfig` and its lookup.
pub const Keymap = struct {
    helix: Modes = .{},
    vim: Modes = .{},
    kakoune: Modes = .{},
    emacs: Modes = .{},

    pub const Mode = enum { normal, select, insert };

    pub const Binding = struct {
        keys: []input.KeyEvent,
        /// Owned.
        command: []u8,
    };

    pub const Modes = struct {
        normal: std.ArrayList(Binding) = .empty,
        select: std.ArrayList(Binding) = .empty,
        insert: std.ArrayList(Binding) = .empty,

        fn bindings(m: *Modes, mode: Mode) *std.ArrayList(Binding) {
            return switch (mode) {
                .normal => &m.normal,
                .select => &m.select,
                .insert => &m.insert,
            };
        }

        fn deinit(m: *Modes, gpa: Allocator) void {
            for ([_]*std.ArrayList(Binding){ &m.normal, &m.select, &m.insert }) |list| {
                for (list.items) |b| {
                    gpa.free(b.keys);
                    gpa.free(b.command);
                }
                list.deinit(gpa);
            }
        }
    };

    /// How the keys typed so far relate to a mode's bindings.
    pub const Match = union(enum) {
        /// They are a binding: run this command line.
        command: []const u8,
        /// They start one or more bindings: wait for the next key.
        prefix,
        none,
    };

    pub fn deinit(k: *Keymap, gpa: Allocator) void {
        for (std.enums.values(Dialect)) |d| k.modes(d).deinit(gpa);
    }

    pub fn modes(k: *Keymap, dialect: Dialect) *Modes {
        return switch (dialect) {
            inline else => |d| &@field(k, @tagName(d)),
        };
    }

    /// `dialect`'s bindings for `mode`.
    pub fn bindingsFor(k: *const Keymap, dialect: Dialect, mode: Mode) []const Binding {
        const m: *const Modes = switch (dialect) {
            inline else => |d| &@field(k, @tagName(d)),
        };
        return switch (mode) {
            .normal => m.normal.items,
            .select => m.select.items,
            .insert => m.insert.items,
        };
    }

    /// Looks `keys` up in `dialect`'s bindings for `mode`.
    pub fn lookup(k: *const Keymap, dialect: Dialect, mode: Mode, keys: []const input.KeyEvent) Match {
        var prefix = false;
        for (k.bindingsFor(dialect, mode)) |b| {
            if (b.keys.len == keys.len and keysEql(b.keys, keys)) return .{ .command = b.command };
            if (b.keys.len > keys.len and keysEql(b.keys[0..keys.len], keys)) prefix = true;
        }
        return if (prefix) .prefix else .none;
    }
};

/// Reads one dialect's `keymap` table (the modes) into `modes`.
fn readKeymap(p: *Parser, modes: *Keymap.Modes, idx: c_int, kind: Dialect) error{Config}!void {
    const dialect = @tagName(kind);
    // Kakoune has no select mode, and Emacs is always in insert mode.
    switch (kind) {
        .helix, .vim => try p.checkKeys(idx, &.{ "normal", "select", "insert" }),
        .kakoune => try p.checkKeys(idx, &.{ "normal", "insert" }),
        .emacs => try p.checkKeys(idx, &.{"insert"}),
    }
    inline for ([_][]const u8{ "normal", "select", "insert" }) |mode_name| {
        if (try p.table(idx, mode_name)) {
            defer p.vm.pop(1);
            const mode: Keymap.Mode = switch (mode_name[0]) {
                'n' => .normal,
                's' => .select,
                else => .insert,
            };
            const list = modes.bindings(mode);
            const table = lua.lua_absindex(p.vm.L, -1);
            lua.lua_pushnil(p.vm.L);
            while (lua.lua_next(p.vm.L, table) != 0) {
                defer p.vm.pop(1);
                var len: usize = 0;
                const notation = p.vm.string(-2, &len) orelse
                    return p.fail("keymap.{s}.{s}: the keys must be strings", .{ dialect, mode_name });
                const notation_copy = p.gpa().dupe(u8, notation) catch oom();
                defer p.gpa().free(notation_copy);
                const where = std.fmt.allocPrint(p.gpa(), "keymap.{s}.{s}[{f}]", .{ dialect, mode_name, debugStr(notation_copy) }) catch oom();
                defer p.gpa().free(where);
                if (lua.lua_type(p.vm.L, -1) != lua.tstring)
                    return p.fail("{s}: the command must be a string, got {s}", .{ where, p.typeNameAt(-1) });
                var clen: usize = 0;
                const command = p.vm.string(-1, &clen).?;
                const keys = input.parseKeyBinding(p.gpa(), notation) catch {
                    return p.fail("{s}: not a key sequence", .{where});
                };
                errdefer p.gpa().free(keys);
                if (keys.len == 0) return p.fail("{s}: not a key sequence", .{where});
                if (std.mem.trim(u8, command, " \t\r\n").len == 0)
                    return p.fail("{s}: the command must not be empty", .{where});
                for (keys) |k| {
                    if (k.code == .char and k.modifiers.shift)
                        return p.fail("{s}: write the shifted character (`X`, not `<S-x>`)", .{where});
                }
                if (mode == .insert) {
                    const chord = keys[0].modifiers.ctrl or keys[0].modifiers.alt;
                    if (kind == .emacs) {
                        if (!chord) return p.fail("{s}: an Emacs binding must start with a key with Ctrl or Alt", .{where});
                    } else if (!chord or keys.len != 1) return p.fail("{s}: an insert-mode binding must be one key with Ctrl or Alt", .{where});
                }
                list.append(p.gpa(), .{
                    .keys = keys,
                    .command = p.gpa().dupe(u8, command) catch oom(),
                }) catch oom();
            }
        }
    }
    // One binding cannot be the start of another: the shorter could never wait.
    inline for ([_][]const u8{ "normal", "select", "insert" }) |mode_name| {
        const list = modes.bindings(switch (mode_name[0]) {
            'n' => .normal,
            's' => .select,
            else => .insert,
        });
        for (list.items, 0..) |a, i| {
            for (list.items, 0..) |b, j| {
                if (i == j or a.keys.len > b.keys.len) continue;
                if (!keysEql(b.keys[0..a.keys.len], a.keys)) continue;
                if (a.keys.len == b.keys.len)
                    return p.fail("keymap.{s}.{s}: {f} and {f} are the same keys", .{ dialect, mode_name, debugStr(a.command), debugStr(b.command) });
                return p.fail("keymap.{s}.{s}: {f} is the start of {f}, so it could never wait for the rest", .{ dialect, mode_name, debugStr(a.command), debugStr(b.command) });
            }
        }
    }
}

/// Whether two key sequences are the same keys.
pub fn keysEql(a: []const input.KeyEvent, b: []const input.KeyEvent) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.meta.eql(x, y)) return false;
    return true;
}

/// `theme`: the preset and the cell style overrides for the client, already as the wire
/// takes them.
pub const Theme = struct {
    syntax_colors: bool = true,
    /// The base theme, used alone unless `light`/`dark` variants are configured.
    styles: view.ThemeWireSpec = .{},
    /// `theme.mode`: `"light"`, `"dark"` or `"system"`; null for a single static theme.
    /// When `light` or `dark` is set without a mode, the mode defaults to `"system"`.
    mode: ?view.ThemeMode = null,
    /// `theme.light` / `theme.dark`: themes for the terminal's two appearances.
    light: ?view.ThemeWireSpec = null,
    dark: ?view.ThemeWireSpec = null,
};

/// The styles `theme` may set: every style field of the wire spec, by name.
const theme_style_names = blk: {
    var names: []const []const u8 = &.{};
    const info = @typeInfo(view.ThemeWireSpec).@"struct";
    for (info.field_names, info.field_types) |name, T| {
        if (T == ?WireCellStyle) names = names ++ .{name};
    }
    break :blk names;
};

/// The palette may give at most this many colors names.
const max_palette = 64;

/// One plugin entry under `plugins.<id>`.
pub const PluginSpec = struct {
    enabled: bool = true,
    /// Optional explicit path to a plugin directory or `.wasm` file (owned).
    path: ?[]u8 = null,
    /// Arbitrary JSON settings passed to `pb_init` (lives in the config's JSON arena).
    settings: ?Value = null,

    fn deinit(ps: *PluginSpec, gpa: Allocator) void {
        if (ps.path) |p| gpa.free(p);
    }
};

pub const Config = struct {
    gpa: Allocator,
    dialect: Dialect = .helix,
    tab_width: u8 = 4,
    insert_spaces: bool = true,
    auto_indent: bool = true,
    auto_pairs: bool = true,
    insert_final_newline: bool = true,
    trim_trailing_whitespace: bool = false,
    format_on_save: bool = false,
    soft_wrap: bool = true,
    rulers: settings.Rulers = .{},
    /// Rows kept between the cursor and the view's top and bottom edges.
    scrolloff: u16 = 5,
    /// The terminal reports clicks and the wheel to the editor.
    mouse: bool = true,
    /// `path:line[:col]` in the file picker and `:e` opens the file at that line.
    path_line: bool = true,
    /// Files' `.editorconfig` settings lay over these and `languages`.
    editorconfig: bool = true,
    /// `languages.<language>`: overrides of the editor settings, by language. Owned keys.
    languages: std.StringArrayHashMapUnmanaged(settings.Override) = .empty,
    /// Drawn at the start of a wrapped line's continuation rows.
    wrap_indicator: settings.Glyph = .of("\u{21aa} "),
    whitespace: settings.Whitespace = .{},
    clipboard: @import("clipboard.zig").Mode = .auto,
    syntax_enabled: bool = true,
    syntax_highlight: bool = true,
    syntax_selection: bool = true,
    line_numbers: bool = true,
    relative_line_numbers: bool = false,
    statusline: bool = true,
    /// The tab strip across the top and the path row under it.
    tab_bar: bool = true,
    breadcrumb: bool = true,
    /// Pickers show what the selected item points at.
    picker_preview: bool = true,
    /// Rows of picker items shown at most (fewer when the screen is shorter).
    picker_rows: u16 = 20,
    /// A box listing what the next key can do while a key sequence waits (after space).
    key_hints: bool = true,
    watch: bool = true,
    debounce_ms: u16 = 20,
    index_enabled: bool = true,
    /// Owned slice and strings.
    index_exclude: [][]const u8 = &.{},
    index_threads: u16 = 0,
    lsp_enabled: bool = true,
    lsp_timeout_ms: u32 = 2000,
    lsp_max_restarts: u32 = 5,
    lsp_servers: std.StringArrayHashMapUnmanaged(Server) = .empty,
    /// `lsp.servers.<language> = "tool"`: languages linked to plugin-registered tools.
    lsp_server_refs: std.StringArrayHashMapUnmanaged([]u8) = .empty,
    /// `lsp.tools.<id>`: overrides for plugin-registered tools.
    lsp_tools: std.StringArrayHashMapUnmanaged(Server) = .empty,
    capture_enabled: bool = true,
    capture_max_records: u32 = 1000,
    capture_max_bytes: u64 = 64 << 20,
    theme: Theme = .{ .styles = .{ .preset = .zed } },
    /// The icon theme pickers use (`icon_theme`); null uses the first registered theme.
    icon_theme: ?[]u8 = null,
    keymap: Keymap = .{},
    plugins_enabled: bool = true,
    plugins: std.StringArrayHashMapUnmanaged(PluginSpec) = .empty,
    /// `project_config = true`: the workspace's `.pilobolus/init.lua`, once trusted, is merged
    /// over this config. Only the user's own config can turn it on.
    project_config: bool = false,
    /// JSON values (`init_options`, `settings`) live here.
    json: std.heap.ArenaAllocator,
    /// Sections accepted but not applied yet, reported once each.
    warnings: std.ArrayList([]u8) = .empty,
    /// The LSP settings resolved for the server (`resolveLsp`), in the JSON arena.
    resolved_lsp: ResolvedLsp = .{},

    pub fn init(gpa: Allocator) Config {
        return .{ .gpa = gpa, .json = .init(gpa) };
    }

    /// The editor settings before any language's overrides.
    pub fn editorSettings(c: *const Config) settings.Settings {
        return .{
            .tab_width = c.tab_width,
            .insert_spaces = c.insert_spaces,
            .auto_indent = c.auto_indent,
            .auto_pairs = c.auto_pairs,
            .insert_final_newline = c.insert_final_newline,
            .trim_trailing_whitespace = c.trim_trailing_whitespace,
            .format_on_save = c.format_on_save,
            .soft_wrap = c.soft_wrap,
            .rulers = c.rulers,
        };
    }

    pub fn deinit(c: *Config) void {
        for (c.languages.keys()) |k| c.gpa.free(k);
        c.languages.deinit(c.gpa);
        for (c.index_exclude) |s| c.gpa.free(s);
        c.gpa.free(c.index_exclude);
        var servers = c.lsp_servers.iterator();
        while (servers.next()) |e| {
            c.gpa.free(e.key_ptr.*);
            e.value_ptr.deinit(c.gpa);
        }
        c.lsp_servers.deinit(c.gpa);
        var refs = c.lsp_server_refs.iterator();
        while (refs.next()) |e| {
            c.gpa.free(e.key_ptr.*);
            c.gpa.free(e.value_ptr.*);
        }
        c.lsp_server_refs.deinit(c.gpa);
        var tools = c.lsp_tools.iterator();
        while (tools.next()) |e| {
            c.gpa.free(e.key_ptr.*);
            e.value_ptr.deinit(c.gpa);
        }
        c.lsp_tools.deinit(c.gpa);
        var plugs = c.plugins.iterator();
        while (plugs.next()) |e| {
            c.gpa.free(e.key_ptr.*);
            e.value_ptr.deinit(c.gpa);
        }
        c.plugins.deinit(c.gpa);
        for (c.warnings.items) |w| c.gpa.free(w);
        c.warnings.deinit(c.gpa);
        if (c.icon_theme) |name| c.gpa.free(name);
        c.keymap.deinit(c.gpa);
        c.json.deinit();
        c.* = undefined;
    }
};

/// Evaluates `source` inside the sandbox and validates the schema it returns. On failure
/// `why` is an owned message the caller frees with `gpa`.
pub const EvalError = error{ Config, OutOfMemory };

pub fn eval(gpa: Allocator, source: []const u8, why: *[]const u8) EvalError!Config {
    return evalLayers(gpa, .{ .source = source }, null, why);
}

/// One config file to evaluate: its source and the chunk name its Lua errors carry.
pub const Layer = struct {
    source: []const u8,
    chunk_name: [*:0]const u8 = "@init.lua",
};

/// Evaluates `base`, merges what `over` returns on top of it (`mergeTables`), and validates
/// the result. Each file runs in a sandboxed VM of its own, so `over` cannot see `base`'s
/// globals. Only `base` decides `project_config`; `over` setting it is ignored with a warning.
///
/// Everything that touches a layer's values after it ran happens inside `Vm.protect`, with raw
/// table access: a metamethod's `error`, or running out of the memory budget while copying,
/// comes back as a config error instead of aborting in Lua's panic handler.
pub fn evalLayers(gpa: Allocator, base: Layer, over: ?Layer, why: *[]const u8) EvalError!Config {
    why.* = "";
    var vm = try sandboxedVm(gpa, why);
    defer vm.deinit();
    try runLayer(&vm, base, "lua config error", why);

    var ignored_project_config = false;
    if (over) |o| {
        var ovm = try sandboxedVm(gpa, why);
        defer ovm.deinit();
        try runLayer(&ovm, o, "lua project config error", why);
        switch (lua.lua_type(ovm.L, -1)) {
            lua.tnil => {},
            lua.ttable => {
                switch (lua.lua_type(vm.L, -1)) {
                    lua.tnil => {
                        vm.pop(1);
                        lua.lua_createtable(vm.L, 0, 0);
                    },
                    lua.ttable => {},
                    else => return failMsg(gpa, why, "config must return a table, got {s}", .{typeName(&vm, -1)}),
                }
                ignored_project_config = try dropProjectConfigKey(&ovm, why);
                try mergeProtected(gpa, &vm, &ovm, why);
            },
            else => return failMsg(gpa, why, "project config must return a table, got {s}", .{typeName(&ovm, -1)}),
        }
    }

    var c: Config = .init(gpa);
    errdefer c.deinit();
    defer vm.pop(1);
    switch (lua.lua_type(vm.L, -1)) {
        lua.tnil => {},
        lua.ttable => try parse(&c, &vm, why),
        else => return failMsg(gpa, why, "config must return a table, got {s}", .{typeName(&vm, -1)}),
    }
    if (ignored_project_config) {
        const w = std.fmt.allocPrint(gpa, "`project_config` in the project config is ignored: only your own config can set it", .{}) catch oom();
        c.warnings.append(gpa, w) catch oom();
    }
    return c;
}

fn sandboxedVm(gpa: Allocator, why: *[]const u8) EvalError!lua.Vm {
    var vm = lua.Vm.init(gpa, memory_limit_bytes, instruction_limit) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Lua => return failMsg(gpa, why, "failed to initialize sandboxed Lua VM", .{}),
    };
    vm.sandbox();
    vm.installPb();
    return vm;
}

/// Runs `layer` and leaves its config on the stack: what it returns, or the table it gave
/// `pb.setup` when it returns nothing.
fn runLayer(vm: *lua.Vm, layer: Layer, comptime what: []const u8, why: *[]const u8) error{Config}!void {
    vm.evalChunk(layer.source, layer.chunk_name) catch return luaFail(vm, what, why);
    if (vm.isNil(-1)) {
        const top = lua.lua_gettop(vm.L);
        vm.protect(pushPbConfigRaw, null, 1, 1) catch {
            defer lua.lua_settop(vm.L, top - 1);
            return luaFail(vm, what, why);
        };
    }
}

/// Fails with the Lua error message on top of `vm`'s stack.
fn luaFail(vm: *lua.Vm, comptime what: []const u8, why: *[]const u8) error{Config} {
    const text = if (lua.lua_type(vm.L, -1) == lua.tstring) vm.errorText(vm.gpa) else vm.gpa.dupe(u8, "stack overflow") catch oom();
    defer vm.gpa.free(text);
    return failMsg(vm.gpa, why, what ++ ": {s}", .{text});
}

/// (protected) `pb.config` read raw, so a metatable on the globals or on `pb` has no say;
/// nil when `pb` is no longer a table.
fn pushPbConfigRaw(L: ?*lua.State) callconv(.c) c_int {
    lua.pushGlobals(L);
    _ = lua.lua_pushlstring(L, "pb", 2);
    if (lua.lua_rawget(L, -2) != lua.ttable) {
        lua.lua_pushnil(L);
        return 1;
    }
    _ = lua.lua_pushlstring(L, "config", 6);
    _ = lua.lua_rawget(L, -2);
    return 1;
}

/// Removes `project_config` from the project table on top of `ovm`, raw, and says whether
/// it was there.
fn dropProjectConfigKey(ovm: *lua.Vm, why: *[]const u8) error{Config}!bool {
    var found = false;
    const top = lua.lua_gettop(ovm.L);
    lua.lua_pushvalue(ovm.L, -1);
    ovm.protect(dropProjectConfigKeyRaw, &found, 1, 0) catch {
        defer lua.lua_settop(ovm.L, top);
        return luaFail(ovm, "lua project config error", why);
    };
    return found;
}

/// (protected) Arguments: `*bool`, the table.
fn dropProjectConfigKeyRaw(L: ?*lua.State) callconv(.c) c_int {
    const found: *bool = @ptrCast(@alignCast(lua.lua_touserdata(L, 1).?));
    _ = lua.lua_pushlstring(L, "project_config", "project_config".len);
    found.* = lua.lua_rawget(L, 2) != lua.tnil;
    lua.lua_settop(L, 2);
    if (found.*) {
        _ = lua.lua_pushlstring(L, "project_config", "project_config".len);
        lua.lua_pushnil(L);
        lua.lua_rawset(L, 2);
    }
    return 0;
}

/// Memory the merge leaves free in the base VM for `parse`, which only interns field names
/// and so stays well inside it.
const parse_reserve_bytes = 256 * 1024;

const MergeCtx = struct {
    gpa: Allocator,
    dst: *lua.Vm,
    src: *lua.Vm,
    why: *[]const u8,
    failed: bool = false,
};

/// Merges the project table on top of `ovm` into the table on top of `vm`. The copy happens
/// in `vm` under `Vm.protect` and must leave `parse_reserve_bytes` of its budget free: running
/// short is a config error, not an abort.
fn mergeProtected(gpa: Allocator, vm: *lua.Vm, ovm: *lua.Vm, why: *[]const u8) error{Config}!void {
    const top = lua.lua_gettop(vm.L);
    const src_top = lua.lua_gettop(ovm.L);
    // The merge may stop part way through; `ovm`'s stack is put back either way.
    defer lua.lua_settop(ovm.L, src_top);
    const limit = vm.budget.limit;
    vm.budget.limit = limit -| parse_reserve_bytes;
    defer vm.budget.limit = limit;

    var ctx: MergeCtx = .{ .gpa = gpa, .dst = vm, .src = ovm, .why = why };
    lua.lua_pushvalue(vm.L, -1);
    vm.protect(mergeRaw, &ctx, 1, 0) catch {
        defer lua.lua_settop(vm.L, top);
        // `mergeRaw` does not raise after setting `why`, so this is Lua's own error.
        return luaFail(vm, "merging the project config failed", why);
    };
    if (ctx.failed) return error.Config;
}

/// (protected) Arguments: `*MergeCtx`, the base table.
fn mergeRaw(L: ?*lua.State) callconv(.c) c_int {
    const ctx: *MergeCtx = @ptrCast(@alignCast(lua.lua_touserdata(L, 1).?));
    mergeTables(ctx.gpa, ctx.dst, 2, ctx.src, -1, 0, ctx.why) catch {
        ctx.failed = true;
    };
    return 0;
}

/// How deep `mergeTables` follows nested tables; deeper (or cyclic) ones are rejected.
const max_merge_depth = 32;

/// Merges the table at `src_idx` of `src` into the table at `dst_idx` of `dst`, changing
/// only the keys `src` sets: where both sides hold a table of named fields, it recurses;
/// anything else (a scalar, or a list such as `args` or `index.exclude`) replaces `dst`'s
/// value whole. A list is a non-empty table whose keys are exactly 1..n, so `{}` over a list
/// empties it. Values must be plain data: tables, strings, numbers or booleans.
fn mergeTables(gpa: Allocator, dst: *lua.Vm, dst_idx: c_int, src: *lua.Vm, src_idx: c_int, depth: usize, why: *[]const u8) error{Config}!void {
    if (depth >= max_merge_depth) return failMsg(gpa, why, "project config nests tables too deeply", .{});
    if (lua.lua_checkstack(dst.L, 8) == 0 or lua.lua_checkstack(src.L, 8) == 0)
        return failMsg(gpa, why, "project config nests tables too deeply", .{});
    const d = lua.lua_absindex(dst.L, dst_idx);
    const s = lua.lua_absindex(src.L, src_idx);
    lua.lua_pushnil(src.L);
    while (lua.lua_next(src.L, s) != 0) {
        defer src.pop(1);
        try copyScalar(gpa, src, -2, dst, why);
        if (lua.lua_type(src.L, -1) == lua.ttable) {
            lua.lua_pushvalue(dst.L, -1);
            _ = lua.lua_rawget(dst.L, d);
            if (lua.lua_type(dst.L, -1) == lua.ttable and !isList(src, -1) and !isList(dst, -1)) {
                defer dst.pop(2);
                try mergeTables(gpa, dst, -1, src, -1, depth + 1, why);
                continue;
            }
            dst.pop(1);
        }
        try copyValue(gpa, src, -1, dst, depth, why);
        lua.lua_rawset(dst.L, d);
    }
}

/// Pushes onto `dst` a deep copy of the value at `idx` of `src`.
fn copyValue(gpa: Allocator, src: *lua.Vm, idx: c_int, dst: *lua.Vm, depth: usize, why: *[]const u8) error{Config}!void {
    if (lua.lua_type(src.L, idx) != lua.ttable) return copyScalar(gpa, src, idx, dst, why);
    if (depth >= max_merge_depth) return failMsg(gpa, why, "project config nests tables too deeply", .{});
    if (lua.lua_checkstack(dst.L, 8) == 0 or lua.lua_checkstack(src.L, 8) == 0)
        return failMsg(gpa, why, "project config nests tables too deeply", .{});
    const s = lua.lua_absindex(src.L, idx);
    lua.lua_createtable(dst.L, 0, 0);
    const d = lua.lua_gettop(dst.L);
    lua.lua_pushnil(src.L);
    while (lua.lua_next(src.L, s) != 0) {
        defer src.pop(1);
        try copyScalar(gpa, src, -2, dst, why);
        try copyValue(gpa, src, -1, dst, depth + 1, why);
        lua.lua_rawset(dst.L, d);
    }
}

/// Pushes onto `dst` the string, number or boolean at `idx` of `src`.
fn copyScalar(gpa: Allocator, src: *lua.Vm, idx: c_int, dst: *lua.Vm, why: *[]const u8) error{Config}!void {
    switch (lua.lua_type(src.L, idx)) {
        lua.tstring => {
            var len: usize = 0;
            const p = lua.lua_tolstring(src.L, idx, &len).?;
            _ = lua.lua_pushlstring(dst.L, p, len);
        },
        lua.tnumber => if (src.integer(idx)) |n|
            lua.lua_pushinteger(dst.L, n)
        else
            lua.lua_pushnumber(dst.L, src.number(idx).?),
        lua.tboolean => lua.lua_pushboolean(dst.L, @intFromBool(src.boolean(idx))),
        else => return failMsg(gpa, why, "project config values must be tables, strings, numbers or booleans, got {s}", .{typeName(src, idx)}),
    }
}

/// Whether the table at `idx` is a non-empty list: its keys are exactly 1..n.
fn isList(vm: *lua.Vm, idx: c_int) bool {
    const t_idx = lua.lua_absindex(vm.L, idx);
    const n = lua.lua_rawlen(vm.L, t_idx);
    if (n == 0) return false;
    var count: usize = 0;
    lua.lua_pushnil(vm.L);
    while (lua.lua_next(vm.L, t_idx) != 0) {
        vm.pop(1);
        count += 1;
        if (lua.lua_type(vm.L, -1) != lua.tnumber or vm.integer(-1) == null) {
            vm.pop(1);
            return false;
        }
    }
    return count == n;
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
    /// `theme.palette`: names a theme's colors may use, overriding the built-in names.
    palette: [max_palette]PaletteColor = undefined,
    palette_len: usize = 0,
    /// The theme table being read, for error messages (`theme`, `theme.light`, ...).
    theme_prefix: []const u8 = "theme",

    const PaletteColor = struct { name: [32]u8, len: u8, color: WireColor };

    fn paletteColor(p: *const Parser, name: []const u8) ?WireColor {
        // Later entries shadow earlier ones, so a variant's palette can override a shared one.
        var i = p.palette_len;
        while (i > 0) {
            i -= 1;
            const e = &p.palette[i];
            if (std.mem.eql(u8, e.name[0..e.len], name)) return e.color;
        }
        return null;
    }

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

    /// Reads a boolean field into an optional; absent leaves null.
    fn optBoolean(p: *Parser, idx: c_int, name: []const u8, out: *?bool) error{Config}!void {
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
    fn stringList(p: *Parser, idx: c_int, name: []const u8) error{Config}!?[][]const u8 {
        p.vm.getfield(idx, name);
        defer p.vm.pop(1);
        if (p.vm.isNil(-1)) return null;
        if (lua.lua_type(p.vm.L, -1) != lua.ttable)
            return p.fail("`{s}` must be an array of strings, got {s}", .{ name, p.typeNameAt(-1) });
        const arr = lua.lua_absindex(p.vm.L, -1);
        const n = lua.lua_rawlen(p.vm.L, arr);
        const out = p.gpa().alloc([]const u8, n) catch oom();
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

    /// Shared parser for one `lsp.servers.<language>` or `lsp.tools.<id>` table.
    fn readLspServer(
        p: *Parser,
        idx: c_int,
        srv: *Server,
        comptime section: []const u8,
        name: []const u8,
        with_enabled: bool,
    ) error{Config}!void {
        if (with_enabled) {
            try p.checkKeys(idx, &.{ "enabled", "command", "args", "root_markers", "init_options", "settings" });
            try p.boolean(idx, "enabled", &srv.enabled);
        } else {
            try p.checkKeys(idx, &.{ "command", "args", "root_markers", "init_options", "settings" });
        }
        srv.command = try p.string(idx, "command");
        if (srv.command) |cmd| {
            if (std.mem.trim(u8, cmd, " \t\r\n").len == 0)
                return p.fail(section ++ ".{s}.command must not be empty", .{name});
        }
        if (try p.stringList(idx, "args")) |args| {
            srv.args = args;
            srv.args_set = true;
        }
        srv.root_markers = try p.stringList(idx, "root_markers");
        srv.init_options = try jsonField(p, idx, "init_options");
        srv.settings = try jsonField(p, idx, "settings");
    }
};

/// `parse_color`: a `theme.palette` name, `"default"`, a named ANSI color, `"ansi:N"`,
/// `"ansi256:N"` or `"#rrggbb"`.
fn parseColor(p: *Parser, raw: []const u8, field: []const u8, sub: ?[]const u8) error{Config}!WireColor {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (p.paletteColor(s)) |c| return c;
    const at = if (sub) |x| std.fmt.allocPrint(p.gpa(), "{s}.{s}.{s}", .{ p.theme_prefix, field, x }) catch oom() else std.fmt.allocPrint(p.gpa(), "{s}.{s}", .{ p.theme_prefix, field }) catch oom();
    defer p.gpa().free(at);
    if (std.ascii.eqlIgnoreCase(s, "default")) return .default;
    var buf: [24]u8 = undefined;
    const lower = if (s.len <= buf.len) blk: {
        for (s, 0..) |ch, i| buf[i] = std.ascii.toLower(ch);
        break :blk buf[0..s.len];
    } else s;
    _ = lower;
    if (std.mem.startsWith(u8, s, "#")) {
        const hex = s[1..];
        if (hex.len != 6) return p.fail("invalid {s} color: hex color \"{s}\" must have 6 hex digits (#rrggbb)", .{ at, s });
        const rgb: [3]u8 = .{
            std.fmt.parseInt(u8, hex[0..2], 16) catch return p.fail("invalid {s} color: \"{s}\"", .{ at, s }),
            std.fmt.parseInt(u8, hex[2..4], 16) catch return p.fail("invalid {s} color: \"{s}\"", .{ at, s }),
            std.fmt.parseInt(u8, hex[4..6], 16) catch return p.fail("invalid {s} color: \"{s}\"", .{ at, s }),
        };
        return .{ .rgb = rgb };
    }
    if (std.mem.startsWith(u8, s, "ansi:")) {
        const idx = std.fmt.parseInt(u8, s[5..], 10) catch
            return p.fail("invalid {s} color: invalid ansi color index \"{s}\"", .{ at, s });
        if (idx > 15) return p.fail("invalid {s} color: ansi color index must be 0..=15, got {d}", .{ at, idx });
        return .{ .ansi = idx };
    }
    if (std.mem.startsWith(u8, s, "ansi256:")) {
        const idx = std.fmt.parseInt(u8, s[8..], 10) catch
            return p.fail("invalid {s} color: invalid ansi256 color index \"{s}\"", .{ at, s });
        return .{ .ansi256 = idx };
    }
    const named = [_]struct { name: []const u8, index: u8 }{
        .{ .name = "black", .index = 0 },         .{ .name = "red", .index = 1 },
        .{ .name = "green", .index = 2 },         .{ .name = "yellow", .index = 3 },
        .{ .name = "blue", .index = 4 },          .{ .name = "magenta", .index = 5 },
        .{ .name = "cyan", .index = 6 },          .{ .name = "white", .index = 7 },
        .{ .name = "bright_black", .index = 8 },  .{ .name = "gray", .index = 8 },
        .{ .name = "grey", .index = 8 },          .{ .name = "bright_red", .index = 9 },
        .{ .name = "bright_green", .index = 10 }, .{ .name = "bright_yellow", .index = 11 },
        .{ .name = "bright_blue", .index = 12 },  .{ .name = "bright_magenta", .index = 13 },
        .{ .name = "bright_cyan", .index = 14 },  .{ .name = "bright_white", .index = 15 },
    };
    for (named) |n| {
        if (std.ascii.eqlIgnoreCase(s, n.name)) return .{ .ansi = n.index };
    }
    return p.fail("invalid {s} color: unknown color \"{s}\"", .{ at, s });
}

/// The color field `name` of the style table at `idx`.
fn colorField(p: *Parser, idx: c_int, name: []const u8, field: []const u8) error{Config}!?WireColor {
    p.vm.getfield(idx, name);
    defer p.vm.pop(1);
    if (p.vm.isNil(-1)) return null;
    if (lua.lua_type(p.vm.L, -1) != lua.tstring)
        return p.fail("`{s}.{s}.{s}` must be a color string, got {s}", .{ p.theme_prefix, field, name, p.typeNameAt(-1) });
    var len: usize = 0;
    const s = p.vm.string(-1, &len).?;
    return try parseColor(p, s, field, name);
}

/// The `theme.<name>` field: a color, or a style table.
fn style(p: *Parser, idx: c_int, name: []const u8) error{Config}!?WireCellStyle {
    p.vm.getfield(idx, name);
    defer p.vm.pop(1);
    switch (lua.lua_type(p.vm.L, -1)) {
        lua.tnil => return null,
        lua.tstring => {
            var len: usize = 0;
            const s = p.vm.string(-1, &len).?;
            return .{ .fg = try parseColor(p, s, name, null) };
        },
        lua.ttable => {},
        else => return p.fail("`{s}.{s}` must be a color or a style table, got {s}", .{ p.theme_prefix, name, p.typeNameAt(-1) }),
    }
    const abs = lua.lua_absindex(p.vm.L, -1);
    try p.checkKeys(abs, &.{ "fg", "bg", "bold", "dim", "italic", "underline", "reverse" });
    var st: WireCellStyle = .{};
    st.fg = try colorField(p, abs, "fg", name);
    st.bg = try colorField(p, abs, "bg", name);
    try p.optBoolean(abs, "bold", &st.bold);
    try p.optBoolean(abs, "dim", &st.dim);
    try p.optBoolean(abs, "italic", &st.italic);
    try p.optBoolean(abs, "underline", &st.underline);
    try p.optBoolean(abs, "reverse", &st.reverse);
    return st;
}

/// `theme.palette` (on top of the stack): color names for the theme's styles.
fn readPalette(p: *Parser) error{Config}!void {
    const abs = lua.lua_absindex(p.vm.L, -1);
    lua.lua_pushnil(p.vm.L);
    while (lua.lua_next(p.vm.L, abs) != 0) {
        defer p.vm.pop(1);
        if (lua.lua_type(p.vm.L, -2) != lua.tstring)
            return p.fail("`{s}.palette` keys must be color names", .{p.theme_prefix});
        var len: usize = 0;
        const name = p.vm.string(-2, &len).?;
        if (lua.lua_type(p.vm.L, -1) != lua.tstring)
            return p.fail("`{s}.palette.{s}` must be a color string, got {s}", .{ p.theme_prefix, name, p.typeNameAt(-1) });
        if (name.len == 0 or name.len > 32)
            return p.fail("`{s}.palette` names must be 1 to 32 bytes, got \"{s}\"", .{ p.theme_prefix, name });
        if (p.palette_len == max_palette)
            return p.fail("`{s}.palette` may name at most {d} colors", .{ p.theme_prefix, max_palette });
        var vlen: usize = 0;
        const value = p.vm.string(-1, &vlen).?;
        // A palette entry is a plain color: it cannot name another entry, whose order
        // Lua does not keep.
        const saved = p.palette_len;
        p.palette_len = 0;
        const color = parseColor(p, value, "palette", name);
        p.palette_len = saved;
        var e: Parser.PaletteColor = .{ .name = undefined, .len = @intCast(name.len), .color = try color };
        @memcpy(e.name[0..name.len], name);
        p.palette[p.palette_len] = e;
        p.palette_len += 1;
    }
}

/// Reads `theme.preset` of the table at `idx`; null when absent.
fn parseThemePreset(p: *Parser, idx: c_int) error{Config}!?view.ThemePreset {
    p.vm.getfield(idx, "preset");
    defer p.vm.pop(1);
    if (p.vm.isNil(-1)) return null;
    var len: usize = 0;
    const name = p.vm.string(-1, &len) orelse
        return p.fail("`{s}.preset` must be \"quiet\", \"bare\" or \"zed\", got {s}", .{ p.theme_prefix, p.typeNameAt(-1) });
    return std.meta.stringToEnum(view.ThemePreset, name) orelse
        return p.fail("`{s}.preset` must be \"quiet\", \"bare\" or \"zed\", got \"{s}\"", .{ p.theme_prefix, name });
}

/// Reads the theme fields of the table at `idx` over `styles`: `preset`, `palette`,
/// `diagnostic_text` and every style. `syntax_colors` is accepted in a variant (a copy of a
/// complete theme file keeps working) but the top-level setting controls syntax colors.
fn readThemeBody(p: *Parser, idx: c_int, styles: *view.ThemeWireSpec, accept_syntax_colors: bool) error{Config}!void {
    const abs = lua.lua_absindex(p.vm.L, idx);
    if (accept_syntax_colors) {
        var ignored = true;
        try p.boolean(abs, "syntax_colors", &ignored);
    }
    if (try parseThemePreset(p, abs)) |preset| styles.preset = preset;
    p.vm.getfield(abs, "palette");
    switch (lua.lua_type(p.vm.L, -1)) {
        lua.tnil => p.vm.pop(1),
        lua.ttable => {
            defer p.vm.pop(1);
            try readPalette(p);
        },
        else => {
            const got = p.typeNameAt(-1);
            p.vm.pop(1);
            return p.fail("`{s}.palette` must be a table, got {s}", .{ p.theme_prefix, got });
        },
    }
    try p.optBoolean(abs, "diagnostic_text", &styles.diagnostic_text);
    inline for (theme_style_names) |name| @field(styles, name) = try style(p, abs, name);
}

/// Reads `theme.<name>`: a theme table or a preset name. The table builds on
/// `default_preset` and can use the shared `theme.palette`.
fn readThemeVariant(p: *Parser, idx: c_int, name: []const u8, default_preset: ?view.ThemePreset) error{Config}!?view.ThemeWireSpec {
    const table_idx = lua.lua_absindex(p.vm.L, idx);
    p.vm.getfield(table_idx, name);
    defer p.vm.pop(1);
    if (p.vm.isNil(-1)) return null;
    const saved_prefix = p.theme_prefix;
    const path = std.fmt.allocPrint(p.gpa(), "{s}.{s}", .{ saved_prefix, name }) catch oom();
    defer p.gpa().free(path);
    p.theme_prefix = path;
    defer p.theme_prefix = saved_prefix;
    switch (lua.lua_type(p.vm.L, -1)) {
        lua.tstring => {
            var len: usize = 0;
            const s = p.vm.string(-1, &len).?;
            return .{ .preset = std.meta.stringToEnum(view.ThemePreset, s) orelse
                return p.fail("`{s}` must be \"quiet\", \"bare\" or \"zed\", got \"{s}\"", .{ path, s }) };
        },
        lua.ttable => {},
        else => return p.fail("`{s}` must be a table or a preset name, got {s}", .{ path, p.typeNameAt(-1) }),
    }
    const abs = lua.lua_absindex(p.vm.L, -1);
    try p.checkKeys(abs, &(.{ "syntax_colors", "preset", "diagnostic_text", "palette" } ++ theme_style_names[0..].*));
    var spec: view.ThemeWireSpec = .{ .preset = default_preset };
    const saved_palette = p.palette_len;
    defer p.palette_len = saved_palette;
    try readThemeBody(p, abs, &spec, true);
    return spec;
}

/// The `editor` keys a language may set under `languages.<language>`.
const language_keys = [_][]const u8{
    "tab_width",      "insert_spaces", "auto_indent", "auto_pairs", "insert_final_newline", "trim_trailing_whitespace",
    "format_on_save", "soft_wrap",     "rulers",
};

/// Reads the `language_keys` fields of the table at `idx` (`where` names it in errors).
fn readOverride(p: *Parser, idx: c_int, o: *settings.Override, where: []const u8) error{Config}!void {
    const abs = lua.lua_absindex(p.vm.L, idx);
    inline for (language_keys) |name| {
        if (comptime std.mem.eql(u8, name, "rulers")) {
            p.vm.getfield(abs, name);
            defer p.vm.pop(1);
            if (!p.vm.isNil(-1)) o.rulers = try readRulers(p, where);
        } else if (comptime std.mem.eql(u8, name, "tab_width")) {
            var n: u8 = 0;
            p.vm.getfield(abs, name);
            const present = !p.vm.isNil(-1);
            p.vm.pop(1);
            if (present) {
                try p.int(abs, name, 1, 16, &n);
                o.tab_width = n;
            }
        } else {
            var b: ?bool = null;
            try p.optBoolean(abs, name, &b);
            if (b) |v| @field(o, name) = v;
        }
    }
}

/// `rulers` (on top of the stack): a list of columns, 1-based.
fn readRulers(p: *Parser, where: []const u8) error{Config}!settings.Rulers {
    if (lua.lua_type(p.vm.L, -1) != lua.ttable)
        return p.fail("`{s}.rulers` must be a list of columns, got {s}", .{ where, p.typeNameAt(-1) });
    const arr = lua.lua_absindex(p.vm.L, -1);
    const n = lua.lua_rawlen(p.vm.L, arr);
    if (n > settings.max_rulers) return p.fail("`{s}.rulers` may list at most {d} columns", .{ where, settings.max_rulers });
    var cols: [settings.max_rulers]u16 = undefined;
    for (0..n) |i| {
        _ = lua.lua_rawgeti(p.vm.L, arr, @intCast(i + 1));
        defer p.vm.pop(1);
        const col = p.vm.integer(-1) orelse
            return p.fail("`{s}.rulers` entries must be integers, got {s}", .{ where, p.typeNameAt(-1) });
        if (col < 1 or col > 1000) return p.fail("`{s}.rulers` columns must be in 1..=1000, got {d}", .{ where, col });
        cols[i] = @intCast(col);
    }
    return .of(cols[0..n]);
}

/// The string field `name` as a glyph at most `max_width` cells wide; null when absent.
fn glyphField(p: *Parser, idx: c_int, name: []const u8, where: []const u8, min_width: u32, max_width: u32) error{Config}!?settings.Glyph {
    const s = try p.string(idx, name) orelse return null;
    defer p.gpa().free(s);
    for (s) |ch| if (ch < 0x20 or ch == 0x7f)
        return p.fail("`{s}` must not hold control characters", .{where});
    const w = width.strWidth(s, 1);
    if (s.len > settings.Glyph.max_len or w > max_width or (s.len > 0 and w < @max(min_width, 1)))
        return p.fail("`{s}` must be at most {d} cell(s) wide, got \"{s}\"", .{ where, max_width, s });
    return .of(s);
}

const dialect_names = "\"helix\", \"vim\", \"kakoune\" or \"emacs\"";

fn hasControl(s: []const u8) bool {
    for (s) |c| if (c < 0x20 or c == 0x7f) return true;
    return false;
}

fn parse(c: *Config, vm: *lua.Vm, why: *[]const u8) error{Config}!void {
    var p: Parser = .{ .c = c, .vm = vm, .why = why };
    const root = lua.lua_absindex(vm.L, -1);
    try p.checkKeys(root, &.{
        "dialect",        "editor",    "syntax", "ui",         "external", "index",
        "lsp",            "capture",   "theme",  "icon_theme", "keymap",   "plugins",
        "project_config", "languages",
    });
    if (try p.string(root, "icon_theme")) |name| {
        if (name.len == 0 or name.len > 128 or hasControl(name)) {
            p.gpa().free(name);
            return p.fail("`icon_theme` must name an icon theme in 1 to 128 bytes without control characters", .{});
        }
        if (c.icon_theme) |old| p.gpa().free(old);
        c.icon_theme = name;
    }
    if (try p.table(root, "languages")) {
        defer vm.pop(1);
        const abs = lua.lua_absindex(vm.L, -1);
        lua.lua_pushnil(vm.L);
        while (lua.lua_next(vm.L, abs) != 0) {
            defer vm.pop(1);
            if (lua.lua_type(vm.L, -2) != lua.tstring)
                return p.fail("`languages` keys must be language names", .{});
            var len: usize = 0;
            const name = vm.string(-2, &len).?;
            if (lua.lua_type(vm.L, -1) != lua.ttable)
                return p.fail("`languages.{s}` must be a table, got {s}", .{ name, p.typeNameAt(-1) });
            const where = std.fmt.allocPrint(p.gpa(), "languages.{s}", .{name}) catch oom();
            defer p.gpa().free(where);
            try p.checkKeys(-1, &language_keys);
            var o: settings.Override = .{};
            try readOverride(&p, -1, &o, where);
            const gop = c.languages.getOrPut(c.gpa, name) catch oom();
            if (!gop.found_existing) gop.key_ptr.* = c.gpa.dupe(u8, name) catch oom();
            gop.value_ptr.* = o;
        }
    }
    try p.boolean(root, "project_config", &c.project_config);

    vm.getfield(root, "dialect");
    if (!vm.isNil(-1)) {
        var len: usize = 0;
        const d = vm.string(-1, &len) orelse
            return p.fail("`dialect` must be " ++ dialect_names ++ ", got {s}", .{p.typeNameAt(-1)});
        c.dialect = std.meta.stringToEnum(Dialect, d) orelse
            return p.fail("`dialect` must be " ++ dialect_names ++ ", got \"{s}\"", .{d});
    }
    vm.pop(1);

    if (try p.table(root, "editor")) {
        defer vm.pop(1);
        try p.checkKeys(-1, &(language_keys ++ .{ "clipboard", "scrolloff", "mouse", "editorconfig", "path_line" }));
        var o: settings.Override = .{};
        try readOverride(&p, -1, &o, "editor");
        var s = c.editorSettings();
        s.apply(o);
        c.tab_width = s.tab_width;
        c.insert_spaces = s.insert_spaces;
        c.auto_indent = s.auto_indent;
        c.auto_pairs = s.auto_pairs;
        c.insert_final_newline = s.insert_final_newline;
        c.trim_trailing_whitespace = s.trim_trailing_whitespace;
        c.format_on_save = s.format_on_save;
        c.soft_wrap = s.soft_wrap;
        c.rulers = s.rulers;
        try p.int(-1, "scrolloff", 0, 1000, &c.scrolloff);
        try p.boolean(-1, "mouse", &c.mouse);
        try p.boolean(-1, "path_line", &c.path_line);
        try p.boolean(-1, "editorconfig", &c.editorconfig);
        if (try p.string(-1, "clipboard")) |mode| {
            defer p.gpa().free(mode);
            c.clipboard = std.meta.stringToEnum(@TypeOf(c.clipboard), mode) orelse
                return p.fail("`editor.clipboard` must be \"auto\", \"osc52\" or \"none\", got \"{s}\"", .{mode});
        }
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
        try p.checkKeys(-1, &.{ "line_numbers", "relative_line_numbers", "statusline", "tab_bar", "breadcrumb", "picker_preview", "picker_rows", "key_hints", "wrap_indicator", "whitespace" });
        if (try glyphField(&p, -1, "wrap_indicator", "ui.wrap_indicator", 0, 8)) |g| c.wrap_indicator = g;
        if (try p.table(-1, "whitespace")) {
            defer vm.pop(1);
            try p.checkKeys(-1, &.{ "tab", "space", "trailing", "eol" });
            inline for (.{ "tab", "space", "trailing", "eol" }) |name| {
                if (try glyphField(&p, -1, name, "ui.whitespace." ++ name, 0, 1)) |g| @field(c.whitespace, name) = g;
            }
        }
        try p.boolean(-1, "line_numbers", &c.line_numbers);
        try p.boolean(-1, "relative_line_numbers", &c.relative_line_numbers);
        try p.boolean(-1, "statusline", &c.statusline);
        try p.boolean(-1, "tab_bar", &c.tab_bar);
        try p.boolean(-1, "breadcrumb", &c.breadcrumb);
        try p.boolean(-1, "picker_preview", &c.picker_preview);
        try p.int(-1, "picker_rows", 1, 500, &c.picker_rows);
        try p.boolean(-1, "key_hints", &c.key_hints);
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
        try p.checkKeys(-1, &.{ "enabled", "timeout_ms", "max_restarts", "servers", "tools" });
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
                const owned_lang = p.gpa().dupe(u8, lang) catch oom();
                var lang_kept = false;
                defer if (!lang_kept) p.gpa().free(owned_lang);
                if (lua.lua_type(vm.L, -1) == lua.tstring) {
                    var vlen: usize = 0;
                    const raw = vm.string(-1, &vlen).?;
                    const tool = std.mem.trim(u8, raw, " \t\r\n");
                    if (tool.len == 0)
                        return p.fail("lsp.servers.{s} must name a tool", .{lang});
                    const owned_tool = p.gpa().dupe(u8, tool) catch oom();
                    c.lsp_server_refs.put(p.gpa(), owned_lang, owned_tool) catch oom();
                    lang_kept = true;
                    continue;
                }
                if (lua.lua_type(vm.L, -1) != lua.ttable)
                    return p.fail("lsp.servers.{s} must be a tool name or table, got {s}", .{ lang, p.typeNameAt(-1) });
                var srv: Server = .{};
                var srv_kept = false;
                defer if (!srv_kept) srv.deinit(p.gpa());
                const srv_idx = lua.lua_absindex(vm.L, -1);
                try p.readLspServer(srv_idx, &srv, "lsp.servers", lang, true);
                c.lsp_servers.put(p.gpa(), owned_lang, srv) catch oom();
                lang_kept = true;
                srv_kept = true;
            }
        }
        if (try p.table(-1, "tools")) {
            defer vm.pop(1);
            const tools = lua.lua_absindex(vm.L, -1);
            lua.lua_pushnil(vm.L);
            while (lua.lua_next(vm.L, tools) != 0) {
                defer vm.pop(1);
                var len: usize = 0;
                const id = vm.string(-2, &len) orelse
                    return p.fail("lsp.tools keys must be tool names", .{});
                if (std.mem.trim(u8, id, " \t\r\n").len == 0)
                    return p.fail("lsp.tools keys must not be empty", .{});
                if (lua.lua_type(vm.L, -1) != lua.ttable)
                    return p.fail("lsp.tools.{s} must be a table, got {s}", .{ id, p.typeNameAt(-1) });
                const owned_id = p.gpa().dupe(u8, id) catch oom();
                var id_kept = false;
                defer if (!id_kept) p.gpa().free(owned_id);
                var srv: Server = .{};
                var srv_kept = false;
                defer if (!srv_kept) srv.deinit(p.gpa());
                const srv_idx = lua.lua_absindex(vm.L, -1);
                try p.readLspServer(srv_idx, &srv, "lsp.tools", id, false);
                c.lsp_tools.put(p.gpa(), owned_id, srv) catch oom();
                id_kept = true;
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
    if (try p.table(root, "theme")) {
        defer vm.pop(1);
        try p.checkKeys(-1, &(.{ "syntax_colors", "preset", "diagnostic_text", "palette", "mode", "light", "dark" } ++ theme_style_names[0..].*));
        try p.boolean(-1, "syntax_colors", &c.theme.syntax_colors);
        vm.getfield(-1, "mode");
        if (!vm.isNil(-1)) {
            var len: usize = 0;
            const name = vm.string(-1, &len) orelse
                return p.fail("`theme.mode` must be \"light\", \"dark\" or \"system\", got {s}", .{p.typeNameAt(-1)});
            c.theme.mode = std.meta.stringToEnum(view.ThemeMode, name) orelse
                return p.fail("`theme.mode` must be \"light\", \"dark\" or \"system\", got \"{s}\"", .{name});
        }
        vm.pop(1);
        const styles = &c.theme.styles;
        try readThemeBody(&p, -1, styles, false);
        const default_preset = styles.preset;
        c.theme.light = try readThemeVariant(&p, -1, "light", default_preset);
        c.theme.dark = try readThemeVariant(&p, -1, "dark", default_preset);
        if (c.theme.mode == null and (c.theme.light != null or c.theme.dark != null)) c.theme.mode = .system;
    }
    if (try p.table(root, "keymap")) {
        defer vm.pop(1);
        try p.checkKeys(-1, std.meta.fieldNames(Dialect));
        inline for (comptime std.enums.values(Dialect)) |d| {
            if (try p.table(-1, @tagName(d))) {
                defer vm.pop(1);
                try readKeymap(&p, c.keymap.modes(d), -1, d);
            }
        }
    }
    if (try p.table(root, "plugins")) {
        defer vm.pop(1);
        const plugs_idx = lua.lua_absindex(vm.L, -1);
        lua.lua_pushnil(vm.L);
        while (lua.lua_next(vm.L, plugs_idx) != 0) {
            defer vm.pop(1);
            var len: usize = 0;
            const key = vm.string(-2, &len) orelse
                return p.fail("plugins keys must be strings", .{});
            if (std.mem.eql(u8, key, "enabled")) {
                if (lua.lua_type(vm.L, -1) != lua.tboolean)
                    return p.fail("`plugins.enabled` must be a boolean, got {s}", .{p.typeNameAt(-1)});
                c.plugins_enabled = vm.boolean(-1);
                continue;
            }
            if (lua.lua_type(vm.L, -1) != lua.ttable)
                return p.fail("plugins.{s} must be a table, got {s}", .{ key, p.typeNameAt(-1) });
            const owned_id = p.gpa().dupe(u8, key) catch oom();
            var id_kept = false;
            defer if (!id_kept) p.gpa().free(owned_id);
            var spec: PluginSpec = .{};
            var spec_kept = false;
            defer if (!spec_kept) spec.deinit(p.gpa());
            const spec_idx = lua.lua_absindex(vm.L, -1);
            try p.checkKeys(spec_idx, &.{ "enabled", "path", "settings" });
            try p.boolean(spec_idx, "enabled", &spec.enabled);
            spec.path = try p.string(spec_idx, "path");
            if (spec.path) |sp| {
                if (std.mem.trim(u8, sp, " \t\r\n").len == 0)
                    return p.fail("plugins.{s}.path must not be empty", .{owned_id});
            }
            spec.settings = try jsonField(&p, spec_idx, "settings");
            c.plugins.put(p.gpa(), owned_id, spec) catch oom();
            id_kept = true;
            spec_kept = true;
        }
    }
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

const Debug = struct {
    s: []const u8,
    pub fn format(d: Debug, w: *Io.Writer) Io.Writer.Error!void {
        try w.writeByte('"');
        try w.writeAll(d.s);
        try w.writeByte('"');
    }
};

fn debugStr(s: []const u8) Debug {
    return .{ .s = s };
}

/// The built-in language servers of `config.rs`, with the root markers it knows.
const builtin = [_]struct {
    language: []const u8,
    command: []const u8,
    args: []const []const u8,
    markers: []const []const u8,
}{
    .{ .language = "rust", .command = "rust-analyzer", .args = &.{}, .markers = &.{ "Cargo.toml", "rust-project.json" } },
    .{ .language = "lua", .command = "lua-language-server", .args = &.{}, .markers = &.{ ".luarc.json", ".luarc.jsonc", ".stylua.toml" } },
    .{ .language = "python", .command = "pyright-langserver", .args = &.{"--stdio"}, .markers = &.{ "pyproject.toml", "setup.py", "setup.cfg", "requirements.txt", "pyrightconfig.json" } },
};

/// The LSP configuration to apply: built-in and inline servers (minus disabled languages and
/// languages that reference a plugin tool), plus the tool references and overrides for the
/// server to resolve after plugins load. Arrays live in the config's JSON arena.
pub fn resolveLsp(c: *Config) ResolvedLsp {
    if (!c.lsp_enabled) return .{};
    if (c.resolved_lsp.servers.len > 0 or c.resolved_lsp.server_refs.len > 0 or c.resolved_lsp.tools.len > 0) return c.resolved_lsp;
    const arena = c.json.allocator();
    var out: std.ArrayList(sup.ServerSpec) = .empty;
    var languages: std.ArrayList([]const u8) = .empty;
    for (builtin) |b| languages.append(arena, b.language) catch oom();
    for (c.lsp_servers.keys()) |lang| {
        var known = false;
        for (builtin) |b| {
            if (std.mem.eql(u8, b.language, lang)) known = true;
        }
        if (!known) languages.append(arena, lang) catch oom();
    }
    for (languages.items) |lang| {
        if (c.lsp_server_refs.contains(lang)) continue;
        const user: ?*const Server = if (c.lsp_servers.getPtr(lang)) |u| u else null;
        if (user) |u| if (!u.enabled) continue;
        const b = blk: {
            for (builtin) |b| if (std.mem.eql(u8, b.language, lang)) break :blk b;
            break :blk null;
        };
        const command = if (user) |u| (u.command orelse if (b) |bb| bb.command else null) else if (b) |bb| bb.command else null;
        const cmd = command orelse continue;
        var args: []const []const u8 = &.{};
        if (user) |u| {
            if (u.args_set or u.args.len > 0) {
                const list = arena.alloc([]const u8, u.args.len) catch oom();
                for (list, u.args) |*o, a| o.* = a;
                args = list;
            } else if (b != null and std.mem.eql(u8, cmd, b.?.command)) {
                // Keep the built-in arguments only when the command is the built-in one.
                args = b.?.args;
            }
        } else if (b) |bb| args = bb.args;
        const base_markers = if (user) |u| (u.root_markers orelse if (b) |bb| bb.markers else &.{}) else if (b) |bb| bb.markers else &.{};
        const markers = sup.withGitRootMarker(arena, base_markers);
        out.append(arena, .{
            .language = lang,
            .command = cmd,
            .args = args,
            .root_markers = markers,
            .init_options = if (user) |u| u.init_options else null,
            .settings = if (user) |u| u.settings else null,
        }) catch oom();
    }

    const refs = arena.alloc(LspServerRef, c.lsp_server_refs.count()) catch oom();
    var ref_it = c.lsp_server_refs.iterator();
    var ref_i: usize = 0;
    while (ref_it.next()) |e| : (ref_i += 1) {
        refs[ref_i] = .{ .language = e.key_ptr.*, .tool = e.value_ptr.* };
    }
    const tools = arena.alloc(LspTool, c.lsp_tools.count()) catch oom();
    var tool_it = c.lsp_tools.iterator();
    var tool_i: usize = 0;
    while (tool_it.next()) |e| : (tool_i += 1) {
        const srv = e.value_ptr;
        tools[tool_i] = .{
            .id = e.key_ptr.*,
            .command = srv.command,
            .args = if (srv.args_set) srv.args else null,
            .root_markers = srv.root_markers,
            .init_options = srv.init_options,
            .settings = srv.settings,
        };
    }
    c.resolved_lsp = .{ .servers = out.items, .server_refs = refs, .tools = tools };
    return c.resolved_lsp;
}

/// The servers to run: the built-ins and the user's choices, minus the disabled, each with
/// `.git` among its root markers when it has none.
pub fn resolveServers(c: *Config) []sup.ServerSpec {
    return resolveLsp(c).servers;
}

/// Where `init.lua` lives when `--config` does not name it.
pub fn configPath(gpa: Allocator, io: Io, explicit: ?[]const u8, env: *const std.process.Environ.Map) Allocator.Error![]u8 {
    const chosen = explicit orelse blk: {
        const env_path = env.get("PB_CONFIG") orelse break :blk null;
        break :blk if (env_path.len > 0) env_path else null;
    };
    if (chosen) |p| {
        if (std.fs.path.isAbsolute(p)) return gpa.dupe(u8, p);
        const cwd = Io.Dir.cwd().realPathFileAlloc(io, ".", gpa) catch return gpa.dupe(u8, p);
        defer gpa.free(cwd);
        return std.fs.path.join(gpa, &.{ cwd, p });
    }
    const base: []const u8 = if (env.get("XDG_CONFIG_HOME")) |x|
        (if (x.len > 0) x else ".")
    else if (env.get("HOME")) |h|
        (if (h.len > 0) h else ".")
    else
        ".";
    const dir = if (env.get("XDG_CONFIG_HOME")) |x| (if (x.len > 0) false else true) else true;
    if (dir) {
        return std.fs.path.join(gpa, &.{ base, ".config", "pilobolus", "init.lua" });
    }
    return std.fs.path.join(gpa, &.{ base, "pilobolus", "init.lua" });
}

/// Where a workspace keeps its project config, relative to the workspace root.
pub const project_config_path = ".pilobolus/init.lua";

/// The project config's part in a loaded config.
pub const ProjectStatus = enum {
    /// The workspace has no project config (or none was looked for).
    none,
    /// There is one, but the user's config does not set `project_config = true`.
    disabled,
    /// Trusted and merged over the user's config.
    applied,
    /// Never reviewed: not applied until the user trusts it.
    untrusted,
    /// Reviewed with other content: not applied until the user trusts this content.
    changed,
    /// The user declined this content.
    denied,
    /// Trusted, but it could not be read or evaluated; `Project.err` says why and the user's
    /// config is used alone.
    failed,
    /// Neither `XDG_STATE_HOME` nor `HOME` is set, so no decision can be looked up.
    no_state_dir,
};

pub const Project = struct {
    status: ProjectStatus = .none,
    /// `<root>/.pilobolus/init.lua` when the workspace has one (owned).
    path: ?[]u8 = null,
    /// The content's digest, the key of its trust decision, when `path` was read.
    digest: ?trust.Digest = null,
    /// Why a trusted project config was not applied (owned), with `status == .failed`.
    err: ?[]u8 = null,

    pub fn deinit(p: *Project, gpa: Allocator) void {
        if (p.path) |x| gpa.free(x);
        if (p.err) |x| gpa.free(x);
        p.* = undefined;
    }
};

/// A loaded config: the validated one, where it came from, whether the file was there, and
/// what became of the workspace's project config.
pub const Loaded = struct {
    config: Config,
    path: []u8,
    from_file: bool,
    project: Project = .{},

    pub fn deinit(l: *Loaded, gpa: Allocator) void {
        gpa.free(l.path);
        l.config.deinit();
        l.project.deinit(gpa);
        l.* = undefined;
    }
};

/// Reads and evaluates the config file; a missing file is the default config, as Rust's
/// loader has it. On failure `why` is an owned message.
///
/// With `project_root`, and `project_config = true` in that config, the workspace's
/// `.pilobolus/init.lua` is merged over it when the user has trusted its current content
/// (`project_trust`). This never asks: an unreviewed, changed or declined project config is
/// left out, and `Loaded.project` says so. A trusted one that fails is left out too, with
/// the reason in `Loaded.project.err`, so it cannot keep the editor from starting.
pub fn load(gpa: Allocator, io: Io, explicit: ?[]const u8, env: *const std.process.Environ.Map, project_root: ?[]const u8, why: *[]const u8) error{ Config, OutOfMemory }!Loaded {
    why.* = "";
    const path = configPath(gpa, io, explicit, env) catch oom();
    var loaded: Loaded = .{ .config = undefined, .path = path, .from_file = false };
    errdefer gpa.free(path);
    const source = Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited) catch |e| switch (e) {
        error.FileNotFound => null,
        else => {
            why.* = std.fmt.allocPrint(gpa, "failed to read {s}: {t}", .{ path, e }) catch oom();
            return error.Config;
        },
    };
    defer if (source) |s| gpa.free(s);
    loaded.from_file = source != null;
    loaded.config = if (source) |s| try eval(gpa, s, why) else .init(gpa);
    const root = project_root orelse return loaded;
    errdefer loaded.project.deinit(gpa);
    errdefer loaded.config.deinit();

    const project_path = try std.fs.path.join(gpa, &.{ root, project_config_path });
    loaded.project.path = project_path;
    const project_source = Io.Dir.cwd().readFileAlloc(io, project_path, gpa, .limited(16 << 20)) catch |e| switch (e) {
        error.FileNotFound, error.NotDir => {
            gpa.free(project_path);
            loaded.project.path = null;
            return loaded;
        },
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            if (!loaded.config.project_config) {
                loaded.project.status = .disabled;
                return loaded;
            }
            loaded.project.status = .failed;
            loaded.project.err = std.fmt.allocPrint(gpa, "failed to read {s}: {t}", .{ project_path, e }) catch oom();
            return loaded;
        },
    };
    defer gpa.free(project_source);
    if (!loaded.config.project_config) {
        loaded.project.status = .disabled;
        return loaded;
    }
    const digest = trust.digest(project_source);
    loaded.project.digest = digest;
    const state_dir = try trust.stateDir(gpa, env) orelse {
        loaded.project.status = .no_state_dir;
        return loaded;
    };
    defer gpa.free(state_dir);
    loaded.project.status = switch (trust.lookup(gpa, io, state_dir, project_path, &digest)) {
        .new => .untrusted,
        .changed => .changed,
        .denied => .denied,
        .trusted => .applied,
    };
    if (loaded.project.status != .applied) return loaded;

    const chunk_name = std.fmt.allocPrintSentinel(gpa, "@{s}", .{project_path}, 0) catch oom();
    defer gpa.free(chunk_name);
    var project_why: []const u8 = "";
    const merged = evalLayers(gpa, .{ .source = source orelse "" }, .{
        .source = project_source,
        .chunk_name = chunk_name,
    }, &project_why) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Config => {
            loaded.project.status = .failed;
            loaded.project.err = @constCast(project_why);
            return loaded;
        },
    };
    loaded.config.deinit();
    loaded.config = merged;
    return loaded;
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
    try t.expect(d.auto_indent);
    try t.expect(d.line_numbers);
    try t.expect(!d.relative_line_numbers);
    try t.expect(d.statusline);
    try t.expect(d.tab_bar);
    try t.expect(d.breadcrumb);
    try t.expect(d.path_line);
    try t.expectEqual(view.ThemePreset.zed, d.theme.styles.preset.?);

    d.deinit();
    d = try evalOk("return { dialect = 'vim', editor = { tab_width = 8, insert_spaces = false, auto_indent = false, clipboard = 'osc52', path_line = false }, syntax = { highlight = false }, ui = { line_numbers = false, relative_line_numbers = true, statusline = false, tab_bar = false, breadcrumb = false } }");
    defer d.deinit();
    try t.expectEqual(Dialect.vim, d.dialect);
    try t.expectEqual(@as(u8, 8), d.tab_width);
    try t.expect(!d.insert_spaces);
    try t.expect(!d.auto_indent);
    try t.expectEqual(.osc52, d.clipboard);
    try t.expect(!d.path_line);
    try t.expect(d.syntax_enabled);
    try t.expect(!d.syntax_highlight);
    try t.expect(!d.line_numbers);
    try t.expect(d.relative_line_numbers);
    try t.expect(!d.statusline);
    try t.expect(!d.tab_bar);
    try t.expect(!d.breadcrumb);

    try expectRejected("return { editor = { tab_width = 99 } }", "1..=16");
    try expectRejected("return { editor = { tab_width = 0 } }", "1..=16");
    try expectRejected("return { editor = { clipboard = 'x11' } }", "`editor.clipboard` must be");
    try expectRejected("return { dialect = 'nano' }", "helix");
    inline for (.{ "kakoune", "emacs" }) |name| {
        var c = try evalOk("return { dialect = '" ++ name ++ "' }");
        defer c.deinit();
        try t.expectEqualStrings(name, @tagName(c.dialect));
    }
    try expectRejected("return { ui = { color = true } }", "unknown field");
}

test "editing, display and per-language settings" {
    var d = try evalOk("return {}");
    try t.expect(d.auto_pairs);
    try t.expect(d.insert_final_newline);
    try t.expect(!d.trim_trailing_whitespace);
    try t.expect(!d.format_on_save);
    try t.expect(d.soft_wrap);
    try t.expectEqual(@as(u16, 5), d.scrolloff);
    try t.expect(d.mouse);
    try t.expect(d.editorconfig);
    try t.expectEqualStrings("\u{21aa} ", d.wrap_indicator.slice());
    try t.expectEqual(0, d.whitespace.tab.len);
    try t.expectEqual(0, d.languages.count());
    d.deinit();

    var c = try evalOk(
        \\return {
        \\  editor = { auto_pairs = false, insert_final_newline = false, trim_trailing_whitespace = true,
        \\    format_on_save = true, soft_wrap = false, rulers = { 80, 100 }, scrolloff = 0, mouse = false,
        \\    editorconfig = false },
        \\  ui = { wrap_indicator = "", whitespace = { tab = "→", trailing = "·" } },
        \\  languages = {
        \\    go = { tab_width = 8, insert_spaces = false },
        \\    markdown = { soft_wrap = true, rulers = {} },
        \\  },
        \\}
    );
    defer c.deinit();
    const s = c.editorSettings();
    try t.expect(!s.auto_pairs and !s.insert_final_newline and s.trim_trailing_whitespace and s.format_on_save and !s.soft_wrap);
    try t.expectEqualSlices(u16, &.{ 80, 100 }, s.rulers.slice());
    try t.expectEqual(@as(u16, 0), c.scrolloff);
    try t.expect(!c.mouse and !c.editorconfig);
    try t.expectEqual(0, c.wrap_indicator.len);
    try t.expectEqualStrings("→", c.whitespace.tab.slice());
    try t.expectEqualStrings("·", c.whitespace.trailing.slice());
    const go = c.languages.get("go").?;
    try t.expectEqual(@as(?u8, 8), go.tab_width);
    try t.expectEqual(@as(?bool, false), go.insert_spaces);
    try t.expectEqual(@as(?bool, null), go.soft_wrap);
    const md = c.languages.get("markdown").?;
    try t.expectEqual(@as(?bool, true), md.soft_wrap);
    try t.expectEqual(0, md.rulers.?.len);

    try expectRejected("return { editor = { rulers = { 0 } } }", "1..=1000");
    try expectRejected("return { editor = { rulers = { 1, 2, 3, 4, 5, 6, 7, 8, 9 } } }", "at most 8");
    try expectRejected("return { editor = { rulers = 80 } }", "list of columns");
    try expectRejected("return { editor = { scrolloff = -1 } }", "scrolloff");
    try expectRejected("return { ui = { wrap_indicator = '>>>>>>>>>' } }", "at most 8");
    try expectRejected("return { ui = { whitespace = { tab = '->' } } }", "at most 1");
    try expectRejected("return { ui = { whitespace = { tab = '\\t' } } }", "control");
    try expectRejected("return { ui = { whitespace = { nbsp = '_' } } }", "unknown field");
    try expectRejected("return { languages = { go = { clipboard = 'none' } } }", "unknown field");
    try expectRejected("return { languages = { go = { tab_width = 0 } } }", "1..=16");
    try expectRejected("return { languages = { go = 4 } }", "must be a table");
}

test "a project config merges language settings over the user's" {
    var c = try evalMergedOk(
        "return { languages = { go = { tab_width = 8 }, lua = { tab_width = 3 } } }",
        "return { languages = { go = { insert_spaces = false } } }",
    );
    defer c.deinit();
    const go = c.languages.get("go").?;
    try t.expectEqual(@as(?u8, 8), go.tab_width);
    try t.expectEqual(@as(?bool, false), go.insert_spaces);
    try t.expectEqual(@as(?u8, 3), c.languages.get("lua").?.tab_width);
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

test "lsp servers select plugin tools and override tool settings" {
    var c = try evalOk(
        \\return {
        \\    lsp = {
        \\        servers = {
        \\            rust = "clangd",
        \\            cpp = "clangd",
        \\            lua = { enabled = false },
        \\        },
        \\        tools = {
        \\            clangd = {
        \\                command = "/opt/clangd/bin/clangd",
        \\                args = { "--background-index" },
        \\                root_markers = { "compile_commands.json" },
        \\                init_options = { a = 1 },
        \\                settings = { b = 2 },
        \\            },
        \\        },
        \\    },
        \\}
    );
    defer c.deinit();
    try t.expectEqualStrings("clangd", c.lsp_server_refs.get("rust").?);
    try t.expectEqualStrings("clangd", c.lsp_server_refs.get("cpp").?);
    const clangd = c.lsp_tools.get("clangd").?;
    try t.expectEqualStrings("/opt/clangd/bin/clangd", clangd.command.?);
    try t.expectEqualStrings("--background-index", clangd.args[0]);
    try t.expect(clangd.args_set);
    const resolved = resolveLsp(&c);
    // The tool references replace the built-in rust server; lua is disabled, leaving python.
    try t.expectEqual(@as(usize, 1), resolved.servers.len);
    try t.expectEqualStrings("python", resolved.servers[0].language);
    try t.expectEqual(@as(usize, 2), resolved.server_refs.len);
    try t.expectEqual(@as(usize, 1), resolved.tools.len);
    const tool = resolved.tools[0];
    try t.expectEqualStrings("clangd", tool.id);
    try t.expectEqualStrings("/opt/clangd/bin/clangd", tool.command.?);
    try t.expectEqualStrings("--background-index", tool.args.?[0]);
    try t.expectEqualStrings("compile_commands.json", tool.root_markers.?[0]);
    try t.expectEqual(@as(i64, 1), tool.init_options.?.object.get("a").?.integer);
    try t.expectEqual(@as(i64, 2), tool.settings.?.object.get("b").?.integer);

    var empty_args = try evalOk("return { lsp = { tools = { clangd = { args = {} } } } }");
    defer empty_args.deinit();
    const cleared = resolveLsp(&empty_args).tools[0];
    try t.expect(cleared.args != null);
    try t.expectEqual(@as(usize, 0), cleared.args.?.len);
    var no_args = try evalOk("return { lsp = { tools = { clangd = { command = 'clangd' } } } }");
    defer no_args.deinit();
    try t.expect(resolveLsp(&no_args).tools[0].args == null);

    try expectRejected("return { lsp = { servers = { cpp = '  ' } } }", "must name a tool");
    try expectRejected("return { lsp = { servers = { cpp = 42 } } }", "tool name or table");
    try expectRejected("return { lsp = { tools = { clangd = { command = '  ' } } } }", "must not be empty");
    try expectRejected("return { lsp = { tools = { clangd = { cmd = 'x' } } } }", "unknown field");
    try expectRejected("return { lsp = { tools = { [''] = {} } } }", "must not be empty");
}

test "unknown plugin settings are rejected" {
    try expectRejected("return { plugin_workers = 3 }", "unknown field");
    try expectRejected("return { plugins = { zig = { bogus = true } } }", "unknown field");
    try expectRejected("return { plugins = { zig = { path = '   ' } } }", "must not be empty");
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
    var c = try evalOk("return { index = { threads = (print == nil and io == nil and os == nil and require == nil and dofile == nil) and 3 or 1 } }");
    defer c.deinit();
    try t.expectEqual(@as(u16, 3), c.index_threads);

    try expectRejected("return { index = { threads = os.time() } }", "lua config error");
    try expectRejected("while true do end", "instruction limit");
    try expectRejected("local t = {} for i = 1, 1000000 do t[i] = ('x'):rep(64) end", "not enough memory");
}

test "the theme section becomes wire styles" {
    var c = try evalOk(
        \\return { theme = {
        \\    syntax_colors = false,
        \\    text = "#ff8800",
        \\    keyword = { fg = "red", bg = "ansi256:120", bold = true },
        \\    statusline = { fg = "ansi:4", reverse = true },
        \\} }
    );
    defer c.deinit();
    try t.expect(!c.theme.syntax_colors);
    try t.expectEqual(WireColor{ .rgb = .{ 0xff, 0x88, 0x00 } }, c.theme.styles.text.?.fg.?);
    const kw = c.theme.styles.keyword.?;
    try t.expectEqual(WireColor{ .ansi = 1 }, kw.fg.?);
    try t.expectEqual(WireColor{ .ansi256 = 120 }, kw.bg.?);
    try t.expectEqual(@as(?bool, true), kw.bold);
    try t.expectEqual(null, kw.italic);
    const st = c.theme.styles.statusline.?;
    try t.expectEqual(WireColor{ .ansi = 4 }, st.fg.?);
    try t.expectEqual(@as(?bool, true), st.reverse);
    try t.expectEqual(null, c.theme.styles.keyword.?.underline);
}

test "a theme starts from a preset and names its colors in a palette" {
    var c = try evalOk(
        \\return { theme = {
        \\    preset = "bare",
        \\    diagnostic_text = true,
        \\    palette = { accent = "#89b4fa", red = "#f38ba8", surface = "ansi256:236" },
        \\    prompt = "accent",
        \\    picker_match = { fg = "accent", bold = true },
        \\    diagnostic_error = { fg = "red", underline = true },
        \\    cursorline = { bg = "surface" },
        \\    gutter = "blue",
        \\} }
    );
    defer c.deinit();
    const s = c.theme.styles;
    try t.expectEqual(view.ThemePreset.bare, s.preset.?);
    try t.expectEqual(@as(?bool, true), s.diagnostic_text);
    try t.expectEqual(WireColor{ .rgb = .{ 0x89, 0xb4, 0xfa } }, s.prompt.?.fg.?);
    try t.expectEqual(WireColor{ .rgb = .{ 0x89, 0xb4, 0xfa } }, s.picker_match.?.fg.?);
    // A palette name shadows the built-in color of that name.
    try t.expectEqual(WireColor{ .rgb = .{ 0xf3, 0x8b, 0xa8 } }, s.diagnostic_error.?.fg.?);
    try t.expectEqual(WireColor{ .ansi256 = 236 }, s.cursorline.?.bg.?);
    try t.expectEqual(WireColor{ .ansi = 4 }, s.gutter.?.fg.?);

    try expectRejected("return { theme = { preset = 'loud' } }", "`theme.preset` must be");
    try expectRejected("return { theme = { palette = { a = 'nope' } } }", "invalid theme.palette.a color");
    try expectRejected("return { theme = { palette = { a = 'red', b = 'a' } } }", "invalid theme.palette.b color");
    try expectRejected("return { theme = { palette = { a = 3 } } }", "must be a color string");
    try expectRejected("return { theme = { prompt = 'accent' } }", "invalid theme.prompt color");
}

test "light and dark themes are selected by mode" {
    var c = try evalOk(
        \\return { theme = {
        \\    palette = { accent = "#89b4fa" },
        \\    light = { preset = "zed", keyword = "accent" },
        \\    dark = "quiet",
        \\} }
    );
    defer c.deinit();
    try t.expectEqual(@as(?view.ThemeMode, .system), c.theme.mode);
    try t.expectEqual(view.ThemePreset.zed, c.theme.light.?.preset.?);
    try t.expectEqual(WireColor{ .rgb = .{ 0x89, 0xb4, 0xfa } }, c.theme.light.?.keyword.?.fg.?);
    try t.expectEqual(view.ThemePreset.quiet, c.theme.dark.?.preset.?);
    try t.expectEqual(@as(?WireCellStyle, null), c.theme.dark.?.keyword);

    // A variant's palette shadows the shared one, and its preset comes from the base.
    var c2 = try evalOk(
        \\return { theme = {
        \\    palette = { accent = "red" },
        \\    mode = "dark",
        \\    dark = { palette = { accent = "#00ff00" }, keyword = "accent" },
        \\} }
    );
    defer c2.deinit();
    try t.expectEqual(@as(?view.ThemeMode, .dark), c2.theme.mode);
    try t.expectEqual(view.ThemePreset.zed, c2.theme.dark.?.preset.?);
    try t.expectEqual(WireColor{ .rgb = .{ 0, 0xff, 0 } }, c2.theme.dark.?.keyword.?.fg.?);

    // A nested table accepts a complete theme file's syntax_colors key.
    var c3 = try evalOk("return { theme = { mode = 'light', light = { syntax_colors = true, diagnostic_text = false } } }");
    defer c3.deinit();
    try t.expectEqual(@as(?view.ThemeMode, .light), c3.theme.mode);
    try t.expectEqual(@as(?bool, false), c3.theme.light.?.diagnostic_text);

    // A config without light/dark variants keeps the single static theme.
    var d = try evalOk("return { theme = { preset = 'bare' } }");
    defer d.deinit();
    try t.expectEqual(@as(?view.ThemeMode, null), d.theme.mode);
    try t.expect(d.theme.light == null);
    try t.expectEqual(view.ThemePreset.bare, d.theme.styles.preset.?);

    try expectRejected("return { theme = { mode = 'auto' } }", "`theme.mode` must be");
    try expectRejected("return { theme = { mode = 3 } }", "`theme.mode` must be");
    try expectRejected("return { theme = { light = 'loud' } }", "`theme.light` must be");
    try expectRejected("return { theme = { light = 3 } }", "`theme.light` must be");
    try expectRejected("return { theme = { dark = { preset = 'loud' } } }", "`theme.dark.preset` must be");
    try expectRejected("return { theme = { dark = { keyword = 'nope' } } }", "invalid theme.dark.keyword color");
    try expectRejected("return { theme = { dark = { light = {} } } }", "unknown field");
    try expectRejected("return { theme = { dark = { palette = { a = 'nope' } } } }", "invalid theme.dark.palette.a color");
}

test "theme colors follow parse_color and its errors" {
    try expectRejected("return { theme = { keyword = 'not_a_color' } }", "invalid theme.keyword color");
    try expectRejected("return { theme = { external_edit = 'red' } }", "unknown field");
    try expectRejected("return { theme = { text = '#12345' } }", "6 hex digits");
    try expectRejected("return { theme = { text = '#zzzzzz' } }", "invalid theme.text color");
    try expectRejected("return { theme = { text = 'ansi:16' } }", "0..=15");
    try expectRejected("return { theme = { text = 'ansi:x' } }", "invalid ansi color index");
    try expectRejected("return { theme = { text = { fg = 'nope' } } }", "invalid theme.text.fg color");
    try expectRejected("return { theme = { text = { blink = true } } }", "unknown field");

    var c = try evalOk("return { theme = { text = { fg = 'Grey' }, gutter = 'Default' } }");
    defer c.deinit();
    try t.expectEqual(WireColor{ .ansi = 8 }, c.theme.styles.text.?.fg.?);
    try t.expectEqual(WireColor.default, c.theme.styles.gutter.?.fg.?);
}

test "keymap bindings parse, validate and look up" {
    var c = try evalOk(
        \\return { keymap = { helix = {
        \\    normal = { ["<space>w"] = "w", ["<C-s>"] = "w" },
        \\    insert = { ["<C-n>"] = "next" },
        \\} } }
    );
    defer c.deinit();
    try t.expectEqual(@as(usize, 2), c.keymap.helix.normal.items.len);
    try t.expectEqual(@as(usize, 1), c.keymap.helix.insert.items.len);
    const binding = c.keymap.helix.normal.items[0];
    try t.expectEqualStrings("w", binding.command);
    const keys = try input.parseKeyNotation(t.allocator, "<space>");
    defer t.allocator.free(keys);
    try t.expect(c.keymap.lookup(.helix, .normal, keys) == .prefix);
    const full = try input.parseKeyNotation(t.allocator, "<space>w");
    defer t.allocator.free(full);
    const got = c.keymap.lookup(.helix, .normal, full);
    try t.expectEqualStrings("w", got.command);
    // A dialect with no bindings matches nothing.
    try t.expect(c.keymap.lookup(.vim, .normal, keys) == .none);
}

test "keymap bindings reject what Rust rejects" {
    try expectRejected("return { keymap = { helix = { normal = { ['g'] = 'x', ['gg'] = 'y' } } } }", "start of");
    try expectRejected("return { keymap = { helix = { normal = { ['<S-a>'] = 'x' } } } }", "shifted character");
    try expectRejected("return { keymap = { helix = { insert = { ['a'] = 'x' } } } }", "Ctrl or Alt");
    try expectRejected("return { keymap = { helix = { normal = { ['<bogus>'] = 'x' } } } }", "not a key sequence");
    try expectRejected("return { keymap = { helix = { normal = { ['x'] = '  ' } } } }", "must not be empty");
    try expectRejected("return { keymap = { helix = { visual = {} } } }", "unknown field");
    // Kakoune has no select mode; Emacs has one mode, whose sequences start with a chord.
    try expectRejected("return { keymap = { kakoune = { select = {} } } }", "unknown field");
    try expectRejected("return { keymap = { emacs = { normal = {} } } }", "unknown field");
    try expectRejected("return { keymap = { emacs = { insert = { ['ab'] = 'x' } } } }", "start with a key with Ctrl or Alt");
}

test "the built-in servers, the user's choices and lsp.enabled" {
    var c = try evalOk("return {}");
    defer c.deinit();
    const all = resolveServers(&c);
    try t.expectEqual(@as(usize, 3), all.len);
    try t.expectEqualStrings("rust-analyzer", all[0].command);
    try t.expectEqualStrings(".git", all[0].root_markers[all[0].root_markers.len - 1]);
    try t.expectEqual(@as(usize, 1), all[2].args.len);
    try t.expectEqualStrings("--stdio", all[2].args[0]);

    var u = try evalOk("return { lsp = { servers = { rust = { command = 'ra-wrapper', args = { '--log' } }, lua = { enabled = false }, zig = { command = 'zls', root_markers = { 'build.zig' } } } } }");
    defer u.deinit();
    const servers = resolveServers(&u);
    try t.expectEqual(@as(usize, 3), servers.len);
    try t.expectEqualStrings("ra-wrapper", servers[0].command);
    try t.expectEqualStrings("--log", servers[0].args[0]);
    // lua is disabled: python takes its place in the list.
    try t.expectEqualStrings("python", servers[1].language);
    try t.expectEqualStrings("pyright-langserver", servers[1].command);
    try t.expectEqualStrings("zig", servers[2].language);
    try t.expectEqualStrings("build.zig", servers[2].root_markers[0]);
    try t.expectEqualStrings(".git", servers[2].root_markers[1]);

    var off = try evalOk("return { lsp = { enabled = false, servers = { cpp = 'clangd' } } }");
    defer off.deinit();
    const disabled = resolveLsp(&off);
    try t.expectEqual(@as(usize, 0), disabled.servers.len);
    try t.expectEqual(@as(usize, 0), disabled.server_refs.len);
    try t.expectEqual(@as(usize, 0), disabled.tools.len);
}

test "the config file's path follows --config, PB_CONFIG, XDG_HOME, then HOME" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();

    const explicit = try configPath(t.allocator, io, "/etc/pb.lua", &env);
    defer t.allocator.free(explicit);
    try t.expectEqualStrings("/etc/pb.lua", explicit);
    try env.put("HOME", "/home/u");
    const fallback = try configPath(t.allocator, io, null, &env);
    defer t.allocator.free(fallback);
    try t.expectEqualStrings("/home/u/.config/pilobolus/init.lua", fallback);
    try env.put("XDG_CONFIG_HOME", "/x");
    const xdg = try configPath(t.allocator, io, null, &env);
    defer t.allocator.free(xdg);
    try t.expectEqualStrings("/x/pilobolus/init.lua", xdg);
    try env.put("PB_CONFIG", "/pb/dev.lua");
    const from_env = try configPath(t.allocator, io, null, &env);
    defer t.allocator.free(from_env);
    try t.expectEqualStrings("/pb/dev.lua", from_env);
    // An explicit option beats the environment.
    const from_arg = try configPath(t.allocator, io, "/etc/pb.lua", &env);
    defer t.allocator.free(from_arg);
    try t.expectEqualStrings("/etc/pb.lua", from_arg);

    // A missing file loads the defaults.
    var why: []const u8 = "";
    const missing = try load(t.allocator, io, "/nonexistent/pb-init.lua", &env, null, &why);
    defer t.allocator.free(missing.path);
    var mc = missing.config;
    defer mc.deinit();
    try t.expect(!missing.from_file);
    try t.expectEqual(Dialect.helix, mc.dialect);
}

test "a config file is read, evaluated and validated" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "init.lua", .data = "return { dialect = 'vim', capture = { max_records = 7 } }\n" });
    const path = try tmp.dir.realPathFileAlloc(t.io, "init.lua", t.allocator);
    defer t.allocator.free(path);
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var why: []const u8 = "";
    const loaded = try load(t.allocator, t.io, path, &env, null, &why);
    defer t.allocator.free(loaded.path);
    var cfg = loaded.config;
    defer cfg.deinit();
    try t.expect(loaded.from_file);
    try t.expectEqualStrings(path, loaded.path);
    try t.expectEqual(Dialect.vim, cfg.dialect);
    try t.expectEqual(@as(u32, 7), cfg.capture_max_records);
}

fn evalMergedOk(base: []const u8, over: []const u8) !Config {
    var why: []const u8 = "";
    return evalLayers(t.allocator, .{ .source = base }, .{ .source = over, .chunk_name = "@.pilobolus/init.lua" }, &why) catch |e| {
        std.debug.print("config error: {s}\n", .{why});
        t.allocator.free(why);
        return e;
    };
}

fn expectMergeRejected(base: []const u8, over: []const u8, want: []const u8) !void {
    var why: []const u8 = "";
    const result = evalLayers(t.allocator, .{ .source = base }, .{ .source = over, .chunk_name = "@.pilobolus/init.lua" }, &why);
    defer t.allocator.free(why);
    if (result) |cfg| {
        var c = cfg;
        c.deinit();
        std.debug.print("accepted, want an error with: {s}\n", .{want});
        return error.TestUnexpectedResult;
    } else |_| {}
    if (std.mem.indexOf(u8, why, want) == null) {
        std.debug.print("unexpected error: {s}\n", .{why});
        return error.TestUnexpectedResult;
    }
}

test "a project config overrides only the fields it sets" {
    var c = try evalMergedOk(
        \\return {
        \\  project_config = true,
        \\  dialect = 'vim',
        \\  editor = { tab_width = 8, insert_spaces = false },
        \\  ui = { line_numbers = false },
        \\  index = { exclude = { 'a', 'b', 'c' } },
        \\  lsp = { servers = { rust = { command = 'ra', args = { '--x', '--y' } } } },
        \\}
    ,
        \\return {
        \\  editor = { tab_width = 2 },
        \\  index = { exclude = { 'z' } },
        \\  lsp = { servers = { rust = { args = { '--z' } }, lua = { command = 'luals' } } },
        \\}
    );
    defer c.deinit();
    // Overridden.
    try t.expectEqual(@as(u8, 2), c.tab_width);
    // Kept: siblings of an overridden field, and sections the project leaves alone.
    try t.expect(!c.insert_spaces);
    try t.expectEqual(Dialect.vim, c.dialect);
    try t.expect(!c.line_numbers);
    try t.expect(c.project_config);
    // Lists are replaced whole, not merged item by item.
    try t.expectEqual(@as(usize, 1), c.index_exclude.len);
    try t.expectEqualStrings("z", c.index_exclude[0]);
    const rust = c.lsp_servers.get("rust").?;
    try t.expectEqualStrings("ra", rust.command.?);
    try t.expectEqual(@as(usize, 1), rust.args.len);
    try t.expectEqualStrings("--z", rust.args[0]);
    try t.expectEqualStrings("luals", c.lsp_servers.get("lua").?.command.?);
}

test "project config merging: pb.setup, empty lists, and what a project may not do" {
    {
        // Both sides may go through `pb.setup`; a nil user config is the defaults.
        var c = try evalMergedOk("pb.setup({ editor = { tab_width = 8, auto_indent = false } })", "pb.setup({ editor = { tab_width = 3 } })");
        defer c.deinit();
        try t.expectEqual(@as(u8, 3), c.tab_width);
        try t.expect(!c.auto_indent);
    }
    {
        var c = try evalMergedOk("", "return { dialect = 'vim' }");
        defer c.deinit();
        try t.expectEqual(Dialect.vim, c.dialect);
    }
    {
        // An empty table over a list empties it; over a section it changes nothing.
        var c = try evalMergedOk("return { index = { exclude = { 'a' } }, ui = { statusline = false } }", "return { index = { exclude = {} }, ui = {} }");
        defer c.deinit();
        try t.expectEqual(@as(usize, 0), c.index_exclude.len);
        try t.expect(!c.statusline);
    }
    {
        // The project cannot turn project configs off (or on).
        var c = try evalMergedOk("return { project_config = true }", "return { project_config = false, editor = { tab_width = 2 } }");
        defer c.deinit();
        try t.expect(c.project_config);
        try t.expectEqual(@as(u8, 2), c.tab_width);
        try t.expectEqual(@as(usize, 1), c.warnings.items.len);
    }
    {
        // It runs in a VM of its own: the user config's globals are not there.
        var c = try evalMergedOk("secret = 'x'; return {}", "return { dialect = secret and 'vim' or 'helix' }");
        defer c.deinit();
        try t.expectEqual(Dialect.helix, c.dialect);
    }
    // The merged result is validated like any config, and errors name the project file.
    try expectMergeRejected("return {}", "return { editor = { tab_width = 'wide' } }", "tab_width");
    try expectMergeRejected("return {}", "return { bogus = 1 }", "unknown field");
    try expectMergeRejected("return {}", "error('boom')", ".pilobolus/init.lua:1: boom");
    try expectMergeRejected("return {}", "return 3", "project config must return a table");
    try expectMergeRejected("return {}", "return { keymap = { f = function() end } }", "got function");
    try expectMergeRejected("return {}", "local t = {}; t.t = t; return { ui = t }", "too deeply");
}

test "a project config's metamethods do not run while it is merged" {
    {
        // __index and __newindex that raise: reading and dropping keys is raw, so neither runs.
        var c = try evalMergedOk("return { project_config = true }",
            \\local boom = { __index = function() error('index') end, __newindex = function() error('newindex') end }
            \\return setmetatable({
            \\  project_config = false,
            \\  editor = setmetatable({ tab_width = 2 }, boom),
            \\}, boom)
        );
        defer c.deinit();
        try t.expectEqual(@as(u8, 2), c.tab_width);
        try t.expect(c.project_config);
    }
    {
        // A key only an __index would supply is not in the table.
        var c = try evalMergedOk("return { project_config = true }", "return setmetatable({}, { __index = { project_config = false, dialect = 'vim' } })");
        defer c.deinit();
        try t.expect(c.project_config);
        try t.expectEqual(Dialect.helix, c.dialect);
        try t.expectEqual(@as(usize, 0), c.warnings.items.len);
    }
    {
        // pb.setup's table is read raw too, after the project replaced pb.
        var c = try evalMergedOk("return {}", "pb.setup({ dialect = 'vim' }); setmetatable(pb, { __index = function() error('pb') end })");
        defer c.deinit();
        try t.expectEqual(Dialect.vim, c.dialect);
    }
    {
        var c = try evalMergedOk("return {}", "pb = setmetatable({}, { __index = function() error('pb') end })");
        defer c.deinit();
        try t.expectEqual(Dialect.helix, c.dialect);
    }
}

test "a merge past the memory limit is a config error" {
    // Each side fits on its own (about 9 MiB of 16), built from small strings so that no
    // single allocation is large; copying the project's values into the user's VM does not fit.
    const base =
        \\big = {}
        \\for i = 1, 9 * 1024 do big[i] = string.rep('x', 1000) .. i end
        \\return { project_config = true }
    ;
    const over =
        \\local t = {}
        \\for i = 1, 9 * 1024 do t[i] = string.rep('y', 1000) .. i end
        \\return { index = { exclude = t } }
    ;
    // The memory error comes from the merge, not from either file.
    try expectMergeRejected(base, over, "merging the project config failed: not enough memory");
    // Each side alone is no problem.
    var alone = try evalMergedOk("return {}", over);
    alone.deinit();
    var c = try evalMergedOk(base, "return { editor = { tab_width = 2 } }");
    defer c.deinit();
    try t.expectEqual(@as(u8, 2), c.tab_width);
}

test "load merges a trusted project config and leaves others out" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "ws/.pilobolus");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "user.lua", .data = "return { project_config = true, dialect = 'vim', editor = { tab_width = 8 } }" });
    const project = "return { editor = { tab_width = 2 } }";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "ws/.pilobolus/init.lua", .data = project });
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(base);
    const user = try std.fs.path.join(t.allocator, &.{ base, "user.lua" });
    defer t.allocator.free(user);
    const root = try std.fs.path.join(t.allocator, &.{ base, "ws" });
    defer t.allocator.free(root);
    const state = try std.fs.path.join(t.allocator, &.{ base, "state" });
    defer t.allocator.free(state);
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    try env.put("XDG_STATE_HOME", state);
    var why: []const u8 = "";

    {
        var l = try load(t.allocator, t.io, user, &env, root, &why);
        defer l.deinit(t.allocator);
        try t.expectEqual(ProjectStatus.untrusted, l.project.status);
        try t.expectEqual(@as(u8, 8), l.config.tab_width);
    }
    const project_path = try std.fs.path.join(t.allocator, &.{ root, project_config_path });
    defer t.allocator.free(project_path);
    const state_dir = try std.fs.path.join(t.allocator, &.{ state, "pilobolus" });
    defer t.allocator.free(state_dir);
    try trust.record(t.allocator, t.io, state_dir, project_path, &trust.digest(project), .trusted);
    {
        var l = try load(t.allocator, t.io, user, &env, root, &why);
        defer l.deinit(t.allocator);
        try t.expectEqual(ProjectStatus.applied, l.project.status);
        try t.expectEqual(@as(u8, 2), l.config.tab_width);
        try t.expectEqual(Dialect.vim, l.config.dialect);
    }
    // Without `project_config = true` the project config is not even looked up.
    try tmp.dir.writeFile(t.io, .{ .sub_path = "user.lua", .data = "return { editor = { tab_width = 8 } }" });
    {
        var l = try load(t.allocator, t.io, user, &env, root, &why);
        defer l.deinit(t.allocator);
        try t.expectEqual(ProjectStatus.disabled, l.project.status);
        try t.expectEqual(@as(u8, 8), l.config.tab_width);
    }
    // No project config at all.
    try tmp.dir.deleteFile(t.io, "ws/.pilobolus/init.lua");
    {
        var l = try load(t.allocator, t.io, user, &env, root, &why);
        defer l.deinit(t.allocator);
        try t.expectEqual(ProjectStatus.none, l.project.status);
        try t.expectEqual(null, l.project.path);
    }
}

test "the theme presets under docs/ are valid configs" {
    for ([_][]const u8{ "docs/themes/zed.lua", "docs/themes/quiet.lua", "docs/themes/bare.lua", "docs/themes/midnight.lua", "docs/themes/gruvbox.lua" }) |path| {
        const source = std.Io.Dir.cwd().readFileAlloc(t.io, path, t.allocator, .unlimited) catch continue;
        defer t.allocator.free(source);
        var why: []const u8 = "";
        var c = eval(t.allocator, source, &why) catch |e| {
            std.debug.print("{s}: {s}\n", .{ path, why });
            t.allocator.free(why);
            return e;
        };
        defer c.deinit();
        try t.expect(c.theme.syntax_colors);
        try t.expect(c.theme.styles.keyword != null or c.theme.styles.preset != null);
    }
}

test "docs/themes/quiet.lua spells out the quiet preset and bare.lua the bare preset" {
    const ClientTheme = @import("../tui/style.zig").Theme;
    const cases = [_]struct { path: []const u8, want: ClientTheme }{
        .{ .path = "docs/themes/quiet.lua", .want = .{} },
        .{ .path = "docs/themes/bare.lua", .want = ClientTheme.bare },
    };
    for (cases) |case| {
        const source = std.Io.Dir.cwd().readFileAlloc(t.io, case.path, t.allocator, .unlimited) catch continue;
        defer t.allocator.free(source);
        var why: []const u8 = "";
        var c = try eval(t.allocator, source, &why);
        defer c.deinit();
        try t.expectEqualDeep(case.want, ClientTheme.fromWire(c.theme.styles));
    }
}

test "icon_theme names a registered icon theme" {
    var c = try evalOk("return { icon_theme = 'Zed (Default)' }");
    defer c.deinit();
    try t.expectEqualStrings("Zed (Default)", c.icon_theme.?);
    var d = try evalOk("");
    defer d.deinit();
    try t.expectEqual(null, d.icon_theme);
    try expectRejected("return { icon_theme = '' }", "must name an icon theme");
    try expectRejected("return { icon_theme = 3 }", "must be a string");
}

test "ui.picker_rows sets how many picker items show" {
    var c = try evalOk("return { ui = { picker_rows = 30 } }");
    defer c.deinit();
    try t.expectEqual(@as(u16, 30), c.picker_rows);
    var d = try evalOk("return {}");
    defer d.deinit();
    try t.expectEqual(@as(u16, 20), d.picker_rows);
}

test "ui.picker_preview turns the picker preview off" {
    var c = try evalOk("return { ui = { picker_preview = false } }");
    defer c.deinit();
    try t.expect(!c.picker_preview);
    var d = try evalOk("return {}");
    defer d.deinit();
    try t.expect(d.picker_preview);
}

test "ui.key_hints turns the key hints off, in either dialect" {
    var c = try evalOk("return { dialect = 'vim', ui = { key_hints = false } }");
    defer c.deinit();
    try t.expect(!c.key_hints);
    var d = try evalOk("return { dialect = 'vim' }");
    defer d.deinit();
    try t.expect(d.key_hints);
}

test "a non-table result is an error" {
    try expectRejected("return 42", "config must return a table");
}

test "plugins section parses enabled, path, and settings" {
    var c = try evalOk(
        \\return {
        \\  plugins = {
        \\    enabled = true,
        \\    zig = { enabled = false, settings = { format_on_save = true } },
        \\    dev = { path = "/tmp/my-plugin" },
        \\  },
        \\}
    );
    defer c.deinit();
    try t.expect(c.plugins_enabled);
    const zig = c.plugins.get("zig").?;
    try t.expect(!zig.enabled);
    try t.expect(zig.settings != null);
    const dev = c.plugins.get("dev").?;
    try t.expect(dev.enabled);
    try t.expectEqualStrings("/tmp/my-plugin", dev.path.?);
}
