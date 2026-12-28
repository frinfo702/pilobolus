//! Keys and modes plugins add. A keymap binds keys in the files it names, in one of the
//! editor's modes or in a mode of the plugin's own, which sits on top of normal mode and
//! takes its plain keys. Keys with Ctrl or Alt still reach normal mode, including ones that
//! edit (Helix's `<A-d>`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const input = @import("../protocol/input.zig");
const Rope = @import("../rope/rope.zig").Rope;
const blocks = @import("blocks.zig");
const keysEql = @import("config.zig").keysEql;
const lineStartsWith = @import("../core/grapheme.zig").lineStartsWith;

/// A mode as a plugin registers it.
pub const ModeSpec = struct {
    name: []const u8,
    /// Shown in the statusline in place of `NOR`; the name when absent.
    label: ?[]const u8 = null,
    /// Lines starting with this head sections, and the cursor's section is highlighted.
    section: ?[]const u8 = null,
};

/// The files a keymap is for; every file when nothing is given.
pub const Files = struct {
    extensions: []const []const u8 = &.{},
    /// Only while the buffer has a line starting with this.
    line_prefix: ?[]const u8 = null,
};

/// What one binding does: enters `mode`, then runs `command` or else types `send`; at least
/// one of the three.
pub const BindingSpec = struct {
    keys: []const u8,
    /// A command line, as typed after `:`.
    command: ?[]const u8 = null,
    /// Enter this mode: `normal`, `insert` or one of the plugin's.
    mode: ?[]const u8 = null,
    /// Keys to hand to normal mode, past every keymap.
    send: ?[]const u8 = null,
    /// What the key hints say.
    label: ?[]const u8 = null,
};

pub const KeymapSpec = struct {
    mode: []const u8 = "normal",
    files: Files = .{},
    bindings: []const BindingSpec,
};

pub const Mode = struct { plugin_id: []const u8, name: []const u8, label: []const u8, section: ?[]const u8 };

pub const Binding = struct {
    keys: []const input.KeyEvent,
    command: ?[]const u8,
    mode: ?[]const u8,
    send: []const input.KeyEvent,
    label: []const u8,
};

const Keymap = struct { plugin_id: []const u8, mode: []const u8, files: Files, bindings: []const Binding };

pub const Match = union(enum) { binding: *const Binding, prefix, none };

const editor_modes = std.StaticStringMap(void).initComptime(.{ .{"normal"}, .{"select"}, .{"insert"} });

/// The buffer keys are looked up for.
pub const Buffer = struct {
    path: ?[]const u8,
    rope: *const Rope,

    pub fn matchesExtensions(b: Buffer, extensions: []const []const u8) bool {
        if (extensions.len == 0) return true;
        const ext = std.fs.path.extension(b.path orelse return false);
        if (ext.len == 0) return false;
        for (extensions) |want| {
            if (std.ascii.eqlIgnoreCase(ext[1..], want)) return true;
        }
        return false;
    }

    pub fn hasLinePrefix(b: Buffer, prefix: []const u8) bool {
        for (0..b.rope.maxPoint().row + 1) |row| if (lineStartsWith(b.rope, @intCast(row), prefix)) return true;
        return false;
    }

    // ponytail: scans the buffer for `line_prefix`, but only for a key that a keymap of its
    // extension binds; cache by buffer version if that ever shows up in a profile.
    pub fn matches(b: Buffer, files: Files) bool {
        if (!b.matchesExtensions(files.extensions)) return false;
        const prefix = files.line_prefix orelse return true;
        return b.hasLinePrefix(prefix);
    }
};

pub const PluginKeys = struct {
    /// Holds what plugins registered, which lives as long as the server: they register only
    /// while they load.
    arena: std.heap.ArenaAllocator,
    modes: std.ArrayList(*const Mode) = .empty,
    keymaps: std.ArrayList(Keymap) = .empty,

    pub fn init(gpa: Allocator) PluginKeys {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(p: *PluginKeys) void {
        p.arena.deinit();
    }

    /// Why the mode was refused, or null.
    pub fn addMode(p: *PluginKeys, plugin_id: []const u8, spec: ModeSpec) ?[]const u8 {
        if (spec.name.len == 0 or editor_modes.has(spec.name)) return "the name is empty or a mode of the editor";
        if (p.findMode(plugin_id, spec.name) != null) return "the mode is already registered";
        const a = p.arena.allocator();
        const label = blocks.sanitize(a, spec.label orelse spec.name);
        const mode = a.create(Mode) catch oom();
        mode.* = .{
            .plugin_id = a.dupe(u8, plugin_id) catch oom(),
            .name = a.dupe(u8, spec.name) catch oom(),
            .label = label,
            .section = if (spec.section) |x| a.dupe(u8, x) catch oom() else null,
        };
        p.modes.append(a, mode) catch oom();
        return null;
    }

    pub fn findMode(p: *const PluginKeys, plugin_id: []const u8, name: []const u8) ?*const Mode {
        for (p.modes.items) |m| if (std.mem.eql(u8, m.plugin_id, plugin_id) and std.mem.eql(u8, m.name, name)) return m;
        return null;
    }

    /// Why the keymap was refused, or null. A plugin's modes come before the keymaps that
    /// use them.
    pub fn addKeymap(p: *PluginKeys, plugin_id: []const u8, spec: KeymapSpec) ?[]const u8 {
        const a = p.arena.allocator();
        if (!editor_modes.has(spec.mode) and p.findMode(plugin_id, spec.mode) == null) return "unknown mode";
        const list = a.alloc(Binding, spec.bindings.len) catch oom();
        for (list, spec.bindings) |*dst, src| {
            const keys = input.parseKeyBinding(a, src.keys) catch return p.refuse(src, "not a key sequence");
            if (keys.len == 0) return p.refuse(src, "not a key sequence");
            for (keys) |k| if (k.code == .char and k.modifiers.shift) return p.refuse(src, "write the shifted character (`X`, not `<S-x>`)");
            if (std.mem.eql(u8, spec.mode, "insert") and (keys.len != 1 or keys[0].modifiers.isEmpty()))
                return p.refuse(src, "an insert-mode binding must be one key with a modifier");
            const command = std.mem.trim(u8, src.command orelse "", " \t\r\n");
            const send = input.parseKeyBinding(a, src.send orelse "") catch return p.refuse(src, "`send` is not a key sequence");
            if (command.len == 0 and send.len == 0 and src.mode == null) return p.refuse(src, "it does nothing");
            if (src.mode) |m| if (!std.mem.eql(u8, m, "normal") and !std.mem.eql(u8, m, "insert") and p.findMode(plugin_id, m) == null)
                return p.refuse(src, "unknown mode");
            dst.* = .{
                .keys = keys,
                .command = if (command.len > 0) a.dupe(u8, command) catch oom() else null,
                .mode = if (src.mode) |m| a.dupe(u8, m) catch oom() else null,
                .send = send,
                .label = blocks.sanitize(a, src.label orelse if (command.len > 0) command else src.mode orelse src.send.?),
            };
        }
        for (list, 0..) |x, i| for (list, spec.bindings, 0..) |y, src, j| {
            if (i != j and x.keys.len <= y.keys.len and keysEql(y.keys[0..x.keys.len], x.keys))
                return p.refuse(src, "another binding is the start of it");
        };
        const extensions = a.alloc([]const u8, spec.files.extensions.len) catch oom();
        for (extensions, spec.files.extensions) |*dst, src| dst.* = a.dupe(u8, std.mem.trimStart(u8, src, ".")) catch oom();
        p.keymaps.append(a, .{
            .plugin_id = a.dupe(u8, plugin_id) catch oom(),
            .mode = a.dupe(u8, spec.mode) catch oom(),
            .files = .{ .extensions = extensions, .line_prefix = if (spec.files.line_prefix) |x| a.dupe(u8, x) catch oom() else null },
            .bindings = list,
        }) catch oom();
        return null;
    }

    fn refuse(p: *PluginKeys, b: BindingSpec, why: []const u8) []const u8 {
        return std.fmt.allocPrint(p.arena.allocator(), "{s}: {s}", .{ b.keys, why }) catch oom();
    }

    pub fn unregister(p: *PluginKeys, plugin_id: []const u8) void {
        var i = p.modes.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, p.modes.items[i].plugin_id, plugin_id)) _ = p.modes.orderedRemove(i);
        }
        i = p.keymaps.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, p.keymaps.items[i].plugin_id, plugin_id)) _ = p.keymaps.orderedRemove(i);
        }
    }

    /// Whether `k` applies: `own` is the plugin mode the view is in, for its plugin's keymaps;
    /// null looks in those for the editor's `mode`.
    fn applies(k: *const Keymap, own: ?*const Mode, mode: []const u8) bool {
        if (own) |m| return std.mem.eql(u8, k.plugin_id, m.plugin_id) and std.mem.eql(u8, k.mode, m.name);
        return std.mem.eql(u8, k.mode, mode);
    }

    /// The plugin whose binding `keys` are, looking in the keymaps of `own` or of `mode`.
    pub fn lookup(p: *const PluginKeys, own: ?*const Mode, mode: []const u8, buffer: Buffer, keys: []const input.KeyEvent) struct { Match, []const u8 } {
        var prefix = false;
        for (p.keymaps.items) |*k| {
            if (!applies(k, own, mode)) continue;
            for (k.bindings) |*b| {
                if (b.keys.len < keys.len or !keysEql(b.keys[0..keys.len], keys)) continue;
                if (!buffer.matches(k.files)) break;
                if (b.keys.len == keys.len) return .{ .{ .binding = b }, k.plugin_id };
                prefix = true;
            }
        }
        return .{ if (prefix) .prefix else .none, "" };
    }

    /// The bindings `typed` starts, in the order they were registered.
    pub fn continuing(p: *const PluginKeys, arena: Allocator, own: ?*const Mode, mode: []const u8, buffer: Buffer, typed: []const input.KeyEvent) []const *const Binding {
        var out: std.ArrayList(*const Binding) = .empty;
        for (p.keymaps.items) |*k| {
            if (!applies(k, own, mode)) continue;
            for (k.bindings) |*b| {
                if (b.keys.len <= typed.len or !keysEql(b.keys[0..typed.len], typed)) continue;
                if (!buffer.matches(k.files)) break;
                out.append(arena, b) catch oom();
            }
        }
        return out.items;
    }
};

/// Whether a plugin's mode leaves `key` to normal mode when it does not bind it: a prompt,
/// the space menu, and the keys with Ctrl or Alt (scrolling, windows).
pub fn passes(key: input.KeyEvent) bool {
    if (key.modifiers.ctrl or key.modifiers.alt) return true;
    return switch (key.code) {
        .char => |c| c.cp == ' ' or c.cp == ':' or c.cp == '/',
        else => false,
    };
}

const t = std.testing;

test "a keymap is for the files it names, and says what is wrong with it" {
    var p: PluginKeys = .init(t.allocator);
    defer p.deinit();
    try t.expectEqual(null, p.addMode("nb", .{ .name = "cell" }));
    try t.expect(p.addMode("nb", .{ .name = "normal" }) != null);
    try t.expectEqual(null, p.addKeymap("nb", .{
        .files = .{ .extensions = &.{".py"}, .line_prefix = "# %%" },
        .bindings = &.{ .{ .keys = "<esc>", .mode = "cell" }, .{ .keys = "<space>r", .command = "run" } },
    }));
    for ([_]BindingSpec{
        .{ .keys = "<foo>", .command = "x" },
        .{ .keys = "a" },
        .{ .keys = "a", .mode = "other" },
        .{ .keys = "<S-x>", .command = "x" },
    }) |bad| try t.expect(p.addKeymap("nb", .{ .bindings = &.{bad} }) != null);
    try t.expect(p.addKeymap("nb", .{ .bindings = &.{ .{ .keys = "a", .command = "x" }, .{ .keys = "ab", .command = "y" } } }) != null);
    try t.expect(p.addKeymap("nb", .{ .mode = "insert", .bindings = &.{.{ .keys = "a", .command = "x" }} }) != null);
    // The mode is its plugin's alone.
    try t.expect(p.addKeymap("other", .{ .mode = "cell", .bindings = &.{} }) != null);

    var cells: Rope = .fromSlice(t.allocator, "x\n# %%\n");
    defer cells.deinit(t.allocator);
    var plain: Rope = .fromSlice(t.allocator, "x\n");
    defer plain.deinit(t.allocator);
    const esc = [_]input.KeyEvent{.key(.escape)};
    try t.expect(p.lookup(null, "normal", .{ .path = "a.py", .rope = &cells }, &esc)[0] == .binding);
    try t.expect(p.lookup(null, "normal", .{ .path = "a.py", .rope = &plain }, &esc)[0] == .none);
    try t.expect(p.lookup(null, "normal", .{ .path = "a.txt", .rope = &cells }, &esc)[0] == .none);
    try t.expect(p.lookup(null, "normal", .{ .path = "a.py", .rope = &cells }, &.{.char(' ')})[0] == .prefix);
    p.unregister("nb");
    try t.expect(p.lookup(null, "normal", .{ .path = "a.py", .rope = &cells }, &esc)[0] == .none);
}
