//! Icon themes registered by plugins, and the Zed-style lookup that turns a file path into
//! the glyph and color a picker row draws.
//!
//! A family groups one or more themes. Each theme maps `file_stems` and `file_suffixes` to
//! icon keys, and `file_icons` says which glyph and color each key uses. Resolution follows
//! Zed's default icon theme: the whole file name, then each suffix after a dot, then the
//! extension, then `default`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const protocol = @import("../protocol/root.zig");
const view = protocol.view;
const width = protocol.width;

/// A glyph is at most two terminal cells wide, so it fits the picker's icon column.
const max_glyph_bytes: usize = 16;
const max_name_bytes: usize = 128;
const max_icon_key_bytes: usize = 128;
const max_themes: usize = 64;
const max_icons: usize = 512;
const max_associations: usize = 2048;

pub const Appearance = enum { dark, light };

/// One icon theme. Its strings and maps live in the owner's arena in `Registry`.
pub const Theme = struct {
    name: []const u8,
    author: []const u8,
    appearance: ?Appearance = null,
    file_stems: std.StringHashMapUnmanaged([]const u8) = .empty,
    file_suffixes: std.StringHashMapUnmanaged([]const u8) = .empty,
    file_icons: std.StringHashMapUnmanaged(view.PickerIcon) = .empty,
};

/// The themes plugins registered, in registration order, grouped by the plugin that owns
/// them so a failed or unloaded plugin can be removed as one.
pub const Registry = struct {
    gpa: Allocator,
    owners: std.ArrayList(*Owner) = .empty,

    const Owner = struct {
        plugin_id: []const u8,
        arena: std.heap.ArenaAllocator,
        themes: std.ArrayList(*Theme) = .empty,
    };

    pub fn init(gpa: Allocator) Registry {
        return .{ .gpa = gpa };
    }

    pub fn deinit(r: *Registry) void {
        for (r.owners.items) |owner| {
            owner.themes.deinit(r.gpa);
            owner.arena.deinit();
            r.gpa.destroy(owner);
        }
        r.owners.deinit(r.gpa);
    }

    /// All registered themes, in registration order.
    pub fn all(r: *const Registry, arena: Allocator) []const *const Theme {
        var out: std.ArrayList(*const Theme) = .empty;
        for (r.owners.items) |owner| for (owner.themes.items) |theme| {
            out.append(arena, theme) catch oom();
        };
        return out.items;
    }

    pub fn find(r: *const Registry, name: []const u8) ?*const Theme {
        for (r.owners.items) |owner| for (owner.themes.items) |theme| {
            if (std.mem.eql(u8, theme.name, name)) return theme;
        };
        return null;
    }

    pub fn first(r: *const Registry) ?*const Theme {
        for (r.owners.items) |owner| if (owner.themes.items.len > 0) return owner.themes.items[0];
        return null;
    }

    /// Removes every theme `plugin_id` registered, and the memory they use.
    pub fn unregister(r: *Registry, plugin_id: []const u8) void {
        var i: usize = 0;
        while (i < r.owners.items.len) {
            const owner = r.owners.items[i];
            if (!std.mem.eql(u8, owner.plugin_id, plugin_id)) {
                i += 1;
                continue;
            }
            _ = r.owners.orderedRemove(i);
            owner.themes.deinit(r.gpa);
            owner.arena.deinit();
            r.gpa.destroy(owner);
        }
    }

    /// Registers one Zed-style icon theme family from a plugin's `ui.register_icon_theme`
    /// payload. Returns why it was refused, allocated in `err_arena`, or null on success.
    pub fn addFamily(
        r: *Registry,
        plugin_id: []const u8,
        value: std.json.Value,
        err_arena: Allocator,
    ) ?[]const u8 {
        const family = switch (value) {
            .object => |o| o,
            else => return fail(err_arena, "an icon theme family must be an object", .{}),
        };
        const family_name = strField(family, "name") orelse
            return fail(err_arena, "an icon theme family needs a name", .{});
        if (!validName(family_name)) return fail(err_arena, "icon theme family name must be 1 to {d} bytes without control characters", .{max_name_bytes});
        if (family.get("author")) |author| switch (author) {
            .string => |s| if (!validName(s) and s.len > 0)
                return fail(err_arena, "icon theme family \"{s}\": author must be at most {d} bytes without control characters", .{ family_name, max_name_bytes }),
            else => return fail(err_arena, "icon theme family \"{s}\": author must be a string", .{family_name}),
        };
        const themes_value = family.get("themes") orelse
            return fail(err_arena, "icon theme family \"{s}\" needs themes", .{family_name});
        const themes = switch (themes_value) {
            .array => |a| a.items,
            else => return fail(err_arena, "icon theme family \"{s}\": themes must be an array", .{family_name}),
        };
        if (themes.len == 0) return fail(err_arena, "icon theme family \"{s}\" has no themes", .{family_name});
        if (themes.len > max_themes) return fail(err_arena, "icon theme family \"{s}\" has more than {d} themes", .{ family_name, max_themes });

        // Validate everything before allocating, so a refused family leaves nothing behind.
        for (themes, 0..) |theme_value, i| {
            const theme = switch (theme_value) {
                .object => |o| o,
                else => return fail(err_arena, "icon theme {d} must be an object", .{i + 1}),
            };
            const name = strField(theme, "name") orelse
                return fail(err_arena, "icon theme {d} needs a name", .{i + 1});
            if (!validName(name)) return fail(err_arena, "icon theme name must be 1 to {d} bytes without control characters", .{max_name_bytes});
            if (r.find(name) != null) return fail(err_arena, "icon theme \"{s}\" is already registered", .{name});
            for (themes[0..i]) |earlier| switch (earlier) {
                .object => |o| if (strField(o, "name")) |other| if (std.mem.eql(u8, name, other))
                    return fail(err_arena, "icon theme \"{s}\" is named more than once", .{name}),
                else => {},
            };
            if (validateTheme(theme, name, err_arena)) |why| return why;
        }

        const owner = r.findOwner(plugin_id) orelse blk: {
            const created = r.gpa.create(Owner) catch oom();
            created.* = .{ .plugin_id = undefined, .arena = .init(r.gpa) };
            created.plugin_id = created.arena.allocator().dupe(u8, plugin_id) catch oom();
            r.owners.append(r.gpa, created) catch oom();
            break :blk created;
        };
        const a = owner.arena.allocator();
        for (themes) |theme_value| {
            const src = theme_value.object;
            const theme = a.create(Theme) catch oom();
            theme.* = .{
                .name = a.dupe(u8, strField(src, "name").?) catch oom(),
                .author = a.dupe(u8, strField(src, "author") orelse strField(family, "author") orelse "") catch oom(),
                .appearance = if (src.get("appearance")) |app| switch (app) {
                    .string => |s| std.meta.stringToEnum(Appearance, s),
                    else => null,
                } else null,
            };
            fillAssociations(a, &theme.file_stems, src.get("file_stems"));
            fillAssociations(a, &theme.file_suffixes, src.get("file_suffixes"));
            fillIcons(a, &theme.file_icons, src.get("file_icons"));
            owner.themes.append(r.gpa, theme) catch oom();
        }
        return null;
    }

    fn findOwner(r: *const Registry, plugin_id: []const u8) ?*Owner {
        for (r.owners.items) |owner| if (std.mem.eql(u8, owner.plugin_id, plugin_id)) return owner;
        return null;
    }
};

/// The icon a picker row shows for `path`, following Zed's matching order.
pub fn iconForPath(theme: *const Theme, path: []const u8) ?view.PickerIcon {
    const base = std.fs.path.basename(path);
    if (base.len == 0) return null;
    if (iconForAssociation(theme, base)) |icon| return icon;

    // `auth.module.js` may name `module.js` or `js`; `.gitignore` names `gitignore` and
    // `.eslintrc.js` names `eslintrc.js` and `js`.
    var suffix = base;
    while (std.mem.indexOfScalar(u8, suffix, '.')) |dot| {
        suffix = suffix[dot + 1 ..];
        if (suffix.len == 0) break;
        if (iconForAssociation(theme, suffix)) |icon| return icon;
    }

    // A hidden file with a normal extension, such as `.data.json`.
    const extension = std.fs.path.extension(base);
    if (extension.len > 1) if (iconForAssociation(theme, extension[1..])) |icon| return icon;
    return theme.file_icons.get("default");
}

fn iconForAssociation(theme: *const Theme, name: []const u8) ?view.PickerIcon {
    const key = theme.file_stems.get(name) orelse theme.file_suffixes.get(name) orelse return null;
    return theme.file_icons.get(key);
}

fn fillAssociations(
    a: Allocator,
    map: *std.StringHashMapUnmanaged([]const u8),
    value: ?std.json.Value,
) void {
    const src = switch (value orelse return) {
        .object => |o| o,
        else => return,
    };
    map.ensureTotalCapacity(a, @intCast(src.count())) catch oom();
    for (src.keys(), src.values()) |key, val| {
        map.put(a, a.dupe(u8, key) catch oom(), a.dupe(u8, val.string) catch oom()) catch oom();
    }
}

fn fillIcons(
    a: Allocator,
    map: *std.StringHashMapUnmanaged(view.PickerIcon),
    value: ?std.json.Value,
) void {
    const src = switch (value orelse return) {
        .object => |o| o,
        else => return,
    };
    map.ensureTotalCapacity(a, @intCast(src.count())) catch oom();
    for (src.keys(), src.values()) |key, val| {
        const obj = val.object;
        const icon: view.PickerIcon = .{
            .glyph = a.dupe(u8, strField(obj, "glyph").?) catch oom(),
            .color = if (strField(obj, "color")) |c| parseColor(c).? else null,
        };
        map.put(a, a.dupe(u8, key) catch oom(), icon) catch oom();
    }
}

fn validateTheme(theme: std.json.ObjectMap, name: []const u8, err_arena: Allocator) ?[]const u8 {
    if (theme.get("author")) |author| switch (author) {
        .null => {},
        .string => |s| if (s.len > max_name_bytes or hasControl(s))
            return fail(err_arena, "icon theme \"{s}\": author must be at most {d} bytes without control characters", .{ name, max_name_bytes }),
        else => return fail(err_arena, "icon theme \"{s}\": author must be a string", .{name}),
    };
    if (theme.get("appearance")) |value| switch (value) {
        .null => {},
        .string => |s| if (std.meta.stringToEnum(Appearance, s) == null)
            return fail(err_arena, "icon theme \"{s}\": appearance must be \"dark\" or \"light\"", .{name}),
        else => return fail(err_arena, "icon theme \"{s}\": appearance must be \"dark\" or \"light\"", .{name}),
    };
    inline for (.{ "file_stems", "file_suffixes" }) |field| {
        if (theme.get(field)) |value| {
            if (validateAssociations(value, name, field, err_arena)) |why| return why;
        }
    }
    if (theme.get("file_icons")) |value| {
        if (validateIcons(value, name, err_arena)) |why| return why;
    }
    if (theme.get("file_icons") == null) return fail(err_arena, "icon theme \"{s}\" needs file_icons", .{name});
    return null;
}

fn validateAssociations(value: std.json.Value, theme_name: []const u8, field: []const u8, err_arena: Allocator) ?[]const u8 {
    const map = switch (value) {
        .null => return null,
        .object => |o| o,
        else => return fail(err_arena, "icon theme \"{s}\": {s} must be an object", .{ theme_name, field }),
    };
    if (map.count() > max_associations)
        return fail(err_arena, "icon theme \"{s}\": {s} has more than {d} entries", .{ theme_name, field, max_associations });
    for (map.keys(), map.values()) |key, entry| {
        if (!validKey(key))
            return fail(err_arena, "icon theme \"{s}\": {s} keys must be 1 to {d} bytes without control characters", .{ theme_name, field, max_icon_key_bytes });
        switch (entry) {
            .string => |s| if (!validKey(s))
                return fail(err_arena, "icon theme \"{s}\": {s}.{s} must name an icon key of 1 to {d} bytes without control characters", .{ theme_name, field, key, max_icon_key_bytes }),
            else => return fail(err_arena, "icon theme \"{s}\": {s}.{s} must be an icon key string", .{ theme_name, field, key }),
        }
    }
    return null;
}

fn validateIcons(value: std.json.Value, theme_name: []const u8, err_arena: Allocator) ?[]const u8 {
    const map = switch (value) {
        .object => |o| o,
        else => return fail(err_arena, "icon theme \"{s}\": file_icons must be an object", .{theme_name}),
    };
    if (map.count() > max_icons)
        return fail(err_arena, "icon theme \"{s}\": file_icons has more than {d} entries", .{ theme_name, max_icons });
    for (map.keys(), map.values()) |key, entry| {
        if (!validKey(key))
            return fail(err_arena, "icon theme \"{s}\": file_icons keys must be 1 to {d} bytes without control characters", .{ theme_name, max_icon_key_bytes });
        const icon = switch (entry) {
            .object => |o| o,
            else => return fail(err_arena, "icon theme \"{s}\": file_icons.{s} must be an object", .{ theme_name, key }),
        };
        const glyph = strField(icon, "glyph") orelse
            return fail(err_arena, "icon theme \"{s}\": file_icons.{s} needs a glyph", .{ theme_name, key });
        if (glyphProblem(glyph)) |problem|
            return fail(err_arena, "icon theme \"{s}\": file_icons.{s}.glyph {s}", .{ theme_name, key, problem });
        if (icon.get("color")) |color| {
            if (color == .null) continue;
            const raw = switch (color) {
                .string => |s| s,
                else => return fail(err_arena, "icon theme \"{s}\": file_icons.{s}.color must be a color string", .{ theme_name, key }),
            };
            if (parseColor(raw) == null)
                return fail(err_arena, "icon theme \"{s}\": file_icons.{s}.color is not a color (use #rrggbb, an ANSI name, ansi:N or ansi256:N)", .{ theme_name, key });
        }
    }
    return null;
}

/// Why `glyph` cannot be an icon, or null when it is 1 or 2 cells of printable UTF-8.
fn glyphProblem(glyph: []const u8) ?[]const u8 {
    if (glyph.len == 0) return "is empty";
    if (glyph.len > max_glyph_bytes) return "is longer than 16 bytes";
    if (!std.unicode.utf8ValidateSlice(glyph)) return "is not valid UTF-8";
    for (glyph) |c| {
        if (c < 0x20 or c == 0x7f) return "holds control characters";
    }
    const cells = width.strWidth(glyph, 1);
    if (cells == 0) return "takes no terminal cell";
    if (cells > 2) return "is wider than 2 cells";
    return null;
}

fn validName(s: []const u8) bool {
    return s.len > 0 and s.len <= max_name_bytes and std.unicode.utf8ValidateSlice(s) and !hasControl(s);
}

fn validKey(s: []const u8) bool {
    return s.len > 0 and s.len <= max_icon_key_bytes and std.unicode.utf8ValidateSlice(s) and !hasControl(s);
}

fn hasControl(s: []const u8) bool {
    for (s) |c| if (c < 0x20 or c == 0x7f) return true;
    return false;
}

/// Parses the color forms a theme's palette uses: `#rrggbb`, a named ANSI color, `ansi:N`
/// (0..15) or `ansi256:N`. Null when `raw` is none of them. `"default"` means no color.
fn parseColor(raw: []const u8) ?view.WireColor {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(s, "default")) return .default;
    if (s.len > 0 and s[0] == '#') {
        if (s.len != 7) return null;
        return .{ .rgb = .{
            std.fmt.parseInt(u8, s[1..3], 16) catch return null,
            std.fmt.parseInt(u8, s[3..5], 16) catch return null,
            std.fmt.parseInt(u8, s[5..7], 16) catch return null,
        } };
    }
    if (std.mem.startsWith(u8, s, "ansi:")) {
        const n = std.fmt.parseInt(u8, s[5..], 10) catch return null;
        if (n > 15) return null;
        return .{ .ansi = n };
    }
    if (std.mem.startsWith(u8, s, "ansi256:")) {
        const n = std.fmt.parseInt(u8, s[8..], 10) catch return null;
        return .{ .ansi256 = n };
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
    for (named) |entry| if (std.ascii.eqlIgnoreCase(s, entry.name)) return .{ .ansi = entry.index };
    return null;
}

fn strField(obj: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = obj.get(name) orelse return null;
    return if (value == .string) value.string else null;
}

fn fail(arena: Allocator, comptime fmt: []const u8, args: anytype) ?[]const u8 {
    return std.fmt.allocPrint(arena, fmt, args) catch oom();
}

const t = std.testing;

fn parseValue(arena: Allocator, json: []const u8) std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch unreachable;
}

test "a theme family resolves paths in Zed's order" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var registry = Registry.init(t.allocator);
    defer registry.deinit();
    try t.expectEqual(null, registry.addFamily("demo", parseValue(a,
        \\{"name":"Demo Icons","author":"Demo","themes":[{
        \\  "name":"Demo Dark","appearance":"dark",
        \\  "file_stems":{"Makefile":"make","auth.module.js":"module"},
        \\  "file_suffixes":{"rs":"rust","js":"js","module.js":"module","json":"json"},
        \\  "file_icons":{
        \\    "rust":{"glyph":"R","color":"#dea584"},
        \\    "js":{"glyph":"J","color":"ansi:3"},
        \\    "module":{"glyph":"M","color":"bright_blue"},
        \\    "json":{"glyph":"{}","color":"ansi256:244"},
        \\    "make":{"glyph":"M"},
        \\    "default":{"glyph":"F","color":"#8a8f98"}
        \\  }
        \\}]}
    ), a));

    const theme = registry.find("Demo Dark").?;
    try t.expectEqualStrings("Demo", theme.author);
    try t.expectEqual(Appearance.dark, theme.appearance.?);

    const rust = iconForPath(theme, "crates/zed/src/zed.rs").?;
    try t.expectEqualStrings("R", rust.glyph);
    try t.expectEqual(view.WireColor{ .rgb = .{ 0xde, 0xa5, 0x84 } }, rust.color.?);
    // The full name wins over the extension, as in Zed.
    try t.expectEqualStrings("M", iconForPath(theme, "src/auth.module.js").?.glyph);
    try t.expectEqualStrings("M", iconForPath(theme, "src/module.js").?.glyph);
    try t.expectEqualStrings("J", iconForPath(theme, "src/page-toc.js").?.glyph);
    try t.expectEqualStrings("{}", iconForPath(theme, "package.json").?.glyph);
    try t.expectEqualStrings("M", iconForPath(theme, "Makefile").?.glyph);
    try t.expectEqual(null, iconForPath(theme, "Makefile").?.color);
    // An unknown file falls back to `default`.
    const fallback = iconForPath(theme, "notes.unknown").?;
    try t.expectEqualStrings("F", fallback.glyph);
    // Hidden filenames and their suffixes are checked too.
    try t.expectEqualStrings("J", iconForPath(theme, ".config.js").?.glyph);
    try t.expectEqualStrings("R", iconForPath(theme, ".rs").?.glyph);
}

test "invalid icon themes are refused and leave the registry untouched" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var registry = Registry.init(t.allocator);
    defer registry.deinit();

    const Bad = struct { json: []const u8, want: []const u8 };
    for ([_]Bad{
        .{ .json = "[]", .want = "must be an object" },
        .{ .json = "{}", .want = "needs a name" },
        .{ .json = "{\"name\":\"T\",\"themes\":[]}", .want = "has no themes" },
        .{ .json = "{\"name\":\"T\",\"themes\":[{}]}", .want = "needs a name" },
        .{ .json = "{\"name\":\"T\",\"themes\":[{\"name\":\"A\"}]}", .want = "needs file_icons" },
        .{ .json = "{\"name\":\"T\",\"themes\":[{\"name\":\"A\",\"appearance\":\"blue\",\"file_icons\":{}}]}", .want = "appearance" },
        .{ .json = "{\"name\":\"T\",\"themes\":[{\"name\":\"A\",\"file_icons\":{\"x\":{\"glyph\":\"\"}}}]}", .want = "is empty" },
        .{ .json = "{\"name\":\"T\",\"themes\":[{\"name\":\"A\",\"file_icons\":{\"x\":{\"glyph\":\"abc\"}}}]}", .want = "wider than 2" },
        .{ .json = "{\"name\":\"T\",\"themes\":[{\"name\":\"A\",\"file_icons\":{\"x\":{\"glyph\":\"a\\nb\"}}}]}", .want = "control" },
        .{ .json = "{\"name\":\"T\",\"themes\":[{\"name\":\"A\",\"file_icons\":{\"x\":{\"glyph\":\"x\",\"color\":\"nope\"}}}]}", .want = "is not a color" },
        .{ .json = "{\"name\":\"T\",\"themes\":[{\"name\":\"A\",\"file_suffixes\":{\"rs\":3},\"file_icons\":{}}]}", .want = "must be an icon key string" },
        .{ .json = "{\"name\":\"T\",\"themes\":[{\"name\":\"A\",\"file_icons\":{}},{\"name\":\"A\",\"file_icons\":{}}]}", .want = "named more than once" },
    }) |case| {
        const why = registry.addFamily("demo", parseValue(a, case.json), a).?;
        try t.expect(std.mem.indexOf(u8, why, case.want) != null);
    }
    try t.expect(registry.first() == null);

    const ok = parseValue(a, "{\"name\":\"T\",\"themes\":[{\"name\":\"A\",\"file_icons\":{}}]}");
    try t.expectEqual(null, registry.addFamily("one", ok, a));
    const duplicate = registry.addFamily("two", ok, a).?;
    try t.expect(std.mem.indexOf(u8, duplicate, "already registered") != null);
    try t.expectEqualStrings("A", registry.first().?.name);
}

test "unregistering a plugin removes only its themes" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var registry = Registry.init(t.allocator);
    defer registry.deinit();
    try t.expectEqual(null, registry.addFamily("one", parseValue(a, "{\"name\":\"One\",\"themes\":[{\"name\":\"A\",\"file_icons\":{}}]}"), a));
    try t.expectEqual(null, registry.addFamily("two", parseValue(a, "{\"name\":\"Two\",\"themes\":[{\"name\":\"B\",\"file_icons\":{}}]}"), a));
    try t.expectEqual(@as(usize, 2), registry.all(a).len);
    registry.unregister("one");
    try t.expectEqual(null, registry.find("A"));
    try t.expectEqualStrings("B", registry.first().?.name);
    try t.expectEqual(@as(usize, 1), registry.all(a).len);
    registry.unregister("two");
    try t.expect(registry.first() == null);
}

test "icon colors accept the theme color forms" {
    try t.expectEqual(view.WireColor{ .rgb = .{ 0xde, 0xa5, 0x84 } }, parseColor("#dea584").?);
    try t.expectEqual(view.WireColor{ .ansi = 3 }, parseColor("yellow").?);
    try t.expectEqual(view.WireColor{ .ansi = 12 }, parseColor("bright_blue").?);
    try t.expectEqual(view.WireColor{ .ansi = 4 }, parseColor("ansi:4").?);
    try t.expectEqual(view.WireColor{ .ansi256 = 244 }, parseColor("ansi256:244").?);
    try t.expectEqual(view.WireColor.default, parseColor("default").?);
    try t.expectEqual(@as(?view.WireColor, null), parseColor("#fff"));
    try t.expectEqual(@as(?view.WireColor, null), parseColor("ansi:16"));
    try t.expectEqual(@as(?view.WireColor, null), parseColor("nope"));
}

test "the official theme loads and resolves the reference files" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var registry = Registry.init(t.allocator);
    defer registry.deinit();
    try t.expectEqual(null, registry.addFamily("icons", parseValue(a, @embedFile("../official-plugins/icons/theme.json")), a));
    const theme = registry.find("Zed (Default)").?;
    for ([_][]const u8{
        "crates/zed/src/zed.rs",
        "docs/theme/page-toc.js",
        "docs/theme/css/general.css",
        "workflows/docs.yml",
        "crates/gpui/src/gpui.rs",
        "crates/inline_completion_button.rs",
        "crates/rpc/src/extension.rs",
    }) |path| {
        const icon = iconForPath(theme, path) orelse return error.TestUnexpectedResult;
        try t.expect(icon.glyph.len > 0);
        try t.expect(icon.color != null);
    }
    try t.expectEqual(view.WireColor{ .rgb = .{ 0xc4, 0x63, 0x2a } }, iconForPath(theme, "src/zed.rs").?.color.?);
    // The theme has a generic icon for files it does not know.
    try t.expect(iconForPath(theme, "notes.unknown") != null);
}
