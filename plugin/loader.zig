//! Plugin discovery and loading from `$XDG_DATA_HOME/pilobolus/plugins` or explicit paths.
//!
//! Shared between the workspace server (`main.zig`) and the `pb plugin` CLI
//! (`app/plugin_cli.zig`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const manifest_mod = @import("manifest.zig");
const Manifest = manifest_mod.Manifest;

/// Maximum `.wasm` binary size accepted when loading a plugin (32 MiB).
pub const max_wasm_bytes: usize = 32 * 1024 * 1024;
/// Maximum `plugin.toml` size (256 KiB).
pub const max_manifest_bytes: usize = 256 * 1024;

pub const LoadedArtifact = struct {
    manifest: Manifest,
    wasm_bytes: []u8,

    pub fn deinit(a: *LoadedArtifact, gpa: Allocator) void {
        a.manifest.deinit(gpa);
        gpa.free(a.wasm_bytes);
    }
};

pub const InstalledPlugin = struct {
    manifest: Manifest,
    dir_path: []u8,

    pub fn deinit(p: *InstalledPlugin, gpa: Allocator) void {
        p.manifest.deinit(gpa);
        gpa.free(p.dir_path);
    }
};

/// Returns the default plugins directory: `$XDG_DATA_HOME/pilobolus/plugins`, falling back
/// to `$HOME/.local/share/pilobolus/plugins`. Returns null if neither env var is set.
pub fn defaultPluginDir(gpa: Allocator, env: *const std.process.Environ.Map) Allocator.Error!?[]u8 {
    if (env.get("XDG_DATA_HOME")) |xdg| {
        if (std.fs.path.isAbsolute(xdg)) {
            return try std.fs.path.join(gpa, &.{ xdg, "pilobolus", "plugins" });
        }
    }
    if (env.get("HOME")) |home| {
        if (home.len > 0) {
            return try std.fs.path.join(gpa, &.{ home, ".local", "share", "pilobolus", "plugins" });
        }
    }
    return null;
}

/// Loads a plugin from either:
/// - a directory containing `plugin.toml` (optional) and its entry `.wasm` (`plugin.wasm` by default)
/// - a bare `.wasm` file path (uses a deny-all default manifest with `fallback_id`)
pub fn loadFromPath(gpa: Allocator, io: Io, path: []const u8, fallback_id: []const u8) !LoadedArtifact {
    const st = try Io.Dir.cwd().statFile(io, path, .{});
    if (st.kind == .directory) {
        const toml_path = try std.fs.path.join(gpa, &.{ path, "plugin.toml" });
        defer gpa.free(toml_path);
        var m = if (Io.Dir.cwd().readFileAlloc(io, toml_path, gpa, .limited(max_manifest_bytes))) |toml_bytes| blk: {
            defer gpa.free(toml_bytes);
            break :blk try manifest_mod.parse(gpa, toml_bytes);
        } else |_| try Manifest.defaultForId(gpa, fallback_id, "plugin.wasm");
        errdefer m.deinit(gpa);

        const wasm_path = try std.fs.path.join(gpa, &.{ path, m.entry });
        defer gpa.free(wasm_path);
        const wasm_bytes = try Io.Dir.cwd().readFileAlloc(io, wasm_path, gpa, .limited(max_wasm_bytes));
        return .{ .manifest = m, .wasm_bytes = wasm_bytes };
    }

    const base = std.fs.path.basename(path);
    var m = try Manifest.defaultForId(gpa, fallback_id, base);
    errdefer m.deinit(gpa);
    const wasm_bytes = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_wasm_bytes));
    return .{ .manifest = m, .wasm_bytes = wasm_bytes };
}

/// Lists all valid plugin directories inside `plugin_dir`. Missing directory returns empty.
pub fn discoverInstalled(gpa: Allocator, io: Io, plugin_dir: []const u8) ![]InstalledPlugin {
    var dir = Io.Dir.cwd().openDir(io, plugin_dir, .{ .iterate = true }) catch |e| switch (e) {
        error.FileNotFound, error.NotDir => return gpa.alloc(InstalledPlugin, 0),
        else => return e,
    };
    defer dir.close(io);

    var out: std.ArrayList(InstalledPlugin) = .empty;
    errdefer {
        for (out.items) |*item| item.deinit(gpa);
        out.deinit(gpa);
    }

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        if (!manifest_mod.isValidId(entry.name)) continue;
        const full_dir = try std.fs.path.join(gpa, &.{ plugin_dir, entry.name });
        errdefer gpa.free(full_dir);

        const toml_path = try std.fs.path.join(gpa, &.{ full_dir, "plugin.toml" });
        defer gpa.free(toml_path);
        var m = if (Io.Dir.cwd().readFileAlloc(io, toml_path, gpa, .limited(max_manifest_bytes))) |bytes| blk: {
            defer gpa.free(bytes);
            break :blk manifest_mod.parse(gpa, bytes) catch {
                gpa.free(full_dir);
                continue;
            };
        } else |_| try Manifest.defaultForId(gpa, entry.name, "plugin.wasm");
        errdefer m.deinit(gpa);

        // Verify entry `.wasm` exists before listing.
        const wasm_path = try std.fs.path.join(gpa, &.{ full_dir, m.entry });
        defer gpa.free(wasm_path);
        if (Io.Dir.cwd().statFile(io, wasm_path, .{})) |_| {
            try out.append(gpa, .{ .manifest = m, .dir_path = full_dir });
        } else |_| {
            m.deinit(gpa);
            gpa.free(full_dir);
        }
    }
    return out.toOwnedSlice(gpa);
}
