//! Dynamic language registry mapping file paths to language IDs for LSP servers and
//! plugins.
//!
//! Built-in languages (`syntax.LanguageId`: rust, lua, toml, json, python) remain the
//! fallback so existing behavior is unchanged, while plugins can register additional
//! languages by extension or exact filename (e.g. `zig` -> `[".zig", ".zon"]`) without
//! requiring a compiled-in Tree-sitter grammar.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const syntax = @import("../core/syntax/syntax.zig");
const lsp_manager = @import("../lsp/manager.zig");

pub const Entry = struct {
    /// Owning plugin ID when registered by a Wasm plugin, or null for host registrations.
    plugin_id: ?[]u8 = null,
    /// Owned lowercase language id (e.g. "zig", "typescript").
    id: []u8,
    /// Owned lowercase extensions without leading dot (e.g. "zig", "zon").
    extensions: [][]u8,
    /// Owned exact basenames (e.g. "Makefile", "BUILD").
    filenames: [][]u8,

    fn deinit(e: *Entry, gpa: Allocator) void {
        if (e.plugin_id) |pid| gpa.free(pid);
        gpa.free(e.id);
        for (e.extensions) |ext| gpa.free(ext);
        gpa.free(e.extensions);
        for (e.filenames) |name| gpa.free(name);
        gpa.free(e.filenames);
    }
};

pub const LanguageRegistry = struct {
    gpa: Allocator,
    io: Io,
    lock: Io.RwLock = .init,
    entries: std.ArrayList(Entry) = .empty,

    pub fn init(gpa: Allocator, io: Io) LanguageRegistry {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(r: *LanguageRegistry) void {
        for (r.entries.items) |*e| e.deinit(r.gpa);
        r.entries.deinit(r.gpa);
    }

    pub fn clear(r: *LanguageRegistry) void {
        r.lock.lockUncancelable(r.io);
        defer r.lock.unlock(r.io);
        for (r.entries.items) |*e| e.deinit(r.gpa);
        r.entries.clearRetainingCapacity();
    }

    /// Registers (or replaces) a language mapping. Extensions may be passed with or without
    /// a leading dot; they are matched case-insensitively.
    pub fn register(
        r: *LanguageRegistry,
        id: []const u8,
        extensions: []const []const u8,
        filenames: []const []const u8,
    ) void {
        r.registerForPlugin(null, id, extensions, filenames);
    }

    pub fn registerForPlugin(
        r: *LanguageRegistry,
        plugin_id: ?[]const u8,
        id: []const u8,
        extensions: []const []const u8,
        filenames: []const []const u8,
    ) void {
        r.lock.lockUncancelable(r.io);
        defer r.lock.unlock(r.io);
        const gpa = r.gpa;
        const pid_copy = if (plugin_id) |pid| gpa.dupe(u8, pid) catch oom() else null;
        const id_copy = gpa.dupe(u8, id) catch oom();
        const exts = gpa.alloc([]u8, extensions.len) catch oom();
        for (exts, extensions) |*dst, src| {
            const trimmed = if (src.len > 0 and src[0] == '.') src[1..] else src;
            dst.* = gpa.dupe(u8, trimmed) catch oom();
        }
        const names = gpa.alloc([]u8, filenames.len) catch oom();
        for (names, filenames) |*dst, src| {
            dst.* = gpa.dupe(u8, src) catch oom();
        }
        for (r.entries.items) |*existing| {
            if (std.mem.eql(u8, existing.id, id)) {
                existing.deinit(gpa);
                existing.* = .{ .plugin_id = pid_copy, .id = id_copy, .extensions = exts, .filenames = names };
                return;
            }
        }
        r.entries.append(gpa, .{ .plugin_id = pid_copy, .id = id_copy, .extensions = exts, .filenames = names }) catch oom();
    }

    /// Removes every language entry registered by `plugin_id`.
    pub fn unregisterPlugin(r: *LanguageRegistry, plugin_id: []const u8) void {
        r.lock.lockUncancelable(r.io);
        defer r.lock.unlock(r.io);
        var i = r.entries.items.len;
        while (i > 0) {
            i -= 1;
            const pid = r.entries.items[i].plugin_id orelse continue;
            if (std.mem.eql(u8, pid, plugin_id)) {
                var removed = r.entries.orderedRemove(i);
                removed.deinit(r.gpa);
            }
        }
    }

    /// Resolves `path` to a language ID: checks plugin-registered entries first (last
    /// registered wins on overlap), then falls back to built-in `syntax.LanguageId`.
    /// Returned slice lives as long as `r` (or static for built-ins).
    pub fn languageForPath(r: *LanguageRegistry, path: []const u8) ?[]const u8 {
        const base = std.fs.path.basename(path);
        const ext: ?[]const u8 = blk: {
            const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse break :blk null;
            if (dot == 0 or dot + 1 >= base.len) break :blk null;
            break :blk base[dot + 1 ..];
        };

        r.lock.lockSharedUncancelable(r.io);
        defer r.lock.unlockShared(r.io);

        var i = r.entries.items.len;
        while (i > 0) {
            i -= 1;
            const e = &r.entries.items[i];
            for (e.filenames) |name| {
                if (std.mem.eql(u8, base, name)) return e.id;
            }
            if (ext) |x| {
                for (e.extensions) |e_ext| {
                    if (std.ascii.eqlIgnoreCase(x, e_ext)) return e.id;
                }
            }
        }

        if (syntax.LanguageId.fromPath(path)) |builtin| return builtin.name();
        return null;
    }

    pub fn asLanguageOf(r: *LanguageRegistry) lsp_manager.LanguageOf {
        return .{
            .ctx = r,
            .func = lookupCallback,
        };
    }

    fn lookupCallback(ctx: ?*anyopaque, path: []const u8) ?[]const u8 {
        const r: *LanguageRegistry = @ptrCast(@alignCast(ctx.?));
        return r.languageForPath(path);
    }
};

const testing = std.testing;

test "LanguageRegistry: resolves built-ins and plugin-registered languages" {
    var reg: LanguageRegistry = .init(testing.allocator, testing.io);
    defer reg.deinit();

    try testing.expectEqualStrings("rust", reg.languageForPath("src/main.rs").?);
    try testing.expectEqual(@as(?[]const u8, null), reg.languageForPath("build.zig"));

    reg.register("zig", &.{ ".zig", "zon" }, &.{"build.zig.zon"});
    try testing.expectEqualStrings("zig", reg.languageForPath("src/main.zig").?);
    try testing.expectEqualStrings("zig", reg.languageForPath("build.zig.zon").?);

    const lo = reg.asLanguageOf();
    try testing.expectEqualStrings("zig", lo.func(lo.ctx, "foo.ZIG").?);
}
