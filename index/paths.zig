//! Where a workspace's index lives: `$XDG_CACHE_HOME/pilobolus/<workspace-hash>/`, readable
//! by the user alone. Nothing is ever written inside the workspace. Port of
//! `crates/editor_index/src/paths.rs`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const app_paths = @import("../app/paths.zig");

/// FNV-1a of the canonical workspace path (the path itself when it does not resolve), as the
/// socket's name uses, in 16 hex digits.
pub fn workspaceHash(gpa: Allocator, io: Io, root: []const u8) Allocator.Error![16]u8 {
    const canonical = Io.Dir.cwd().realPathFileAlloc(io, root, gpa) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    defer if (canonical) |c| gpa.free(c);
    var out: [16]u8 = undefined;
    _ = std.fmt.bufPrint(&out, "{x:0>16}", .{app_paths.fnv1a64(canonical orelse root)}) catch unreachable;
    return out;
}

/// The directory of indexes under the cache home. Rust's is `pilobolus`; the two formats
/// differ (trigram segments, manifest), so until the cutover the Zig index keeps apart
/// rather than make each implementation rebuild the other's.
pub const dir_name = "pilobolus-zig";

/// `$XDG_CACHE_HOME/<dir_name>` when that is absolute, else `$HOME/.cache/<dir_name>`, else
/// `/tmp/<dir_name>`. Empty variables count as unset.
pub fn cacheBase(gpa: Allocator, env: *const std.process.Environ.Map) Allocator.Error![]u8 {
    if (env.get("XDG_CACHE_HOME")) |x| {
        if (x.len > 0 and std.fs.path.isAbsolute(x)) return std.fs.path.join(gpa, &.{ x, dir_name });
    }
    if (env.get("HOME")) |h| {
        if (h.len > 0) return std.fs.path.join(gpa, &.{ h, ".cache", dir_name });
    }
    return std.fs.path.join(gpa, &.{ "/tmp", dir_name });
}

/// The index directory of the workspace at `root` under `base` (see `cacheBase`).
pub fn indexDir(gpa: Allocator, io: Io, base: []const u8, root: []const u8) Allocator.Error![]u8 {
    const hash = try workspaceHash(gpa, io, root);
    return std.fs.path.join(gpa, &.{ base, &hash });
}

/// Creates `dir` (an absolute path) and its missing parents with mode 0700, and makes sure
/// `dir` is a real directory owned by this user and closed to everyone else.
pub fn createPrivateDir(gpa: Allocator, io: Io, dir: []const u8) !void {
    var end: usize = 1;
    while (end <= dir.len) : (end += 1) {
        if (end < dir.len and dir[end] != '/') continue;
        if (dir[end - 1] == '/') continue;
        Io.Dir.createDirAbsolute(io, dir[0..end], .fromMode(0o700)) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => |e| return e,
        };
    }
    try app_paths.checkPrivateDir(gpa, dir, std.c.getuid());
}

const t = std.testing;

test "the cache base follows XDG, then HOME" {
    const gpa = t.allocator;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const cases = [_]struct { xdg: ?[]const u8, home: ?[]const u8, want: []const u8 }{
        .{ .xdg = "/x/cache", .home = "/h", .want = "/x/cache/pilobolus-zig" },
        .{ .xdg = "relative", .home = "/h", .want = "/h/.cache/pilobolus-zig" },
        .{ .xdg = "", .home = "/h", .want = "/h/.cache/pilobolus-zig" },
        .{ .xdg = null, .home = "/h", .want = "/h/.cache/pilobolus-zig" },
        .{ .xdg = null, .home = "", .want = "/tmp/pilobolus-zig" },
        .{ .xdg = "rel", .home = null, .want = "/tmp/pilobolus-zig" },
    };
    for (cases) |c| {
        _ = env.swapRemove("XDG_CACHE_HOME");
        _ = env.swapRemove("HOME");
        if (c.xdg) |x| try env.put("XDG_CACHE_HOME", x);
        if (c.home) |h| try env.put("HOME", h);
        const got = try cacheBase(gpa, &env);
        defer gpa.free(got);
        try t.expectEqualStrings(c.want, got);
    }
}

test "the workspace hash is FNV-1a of the canonical path" {
    const gpa = t.allocator;
    // A path that does not exist hashes as written.
    try t.expectEqualStrings("af63dc4c8601ec8c", &try workspaceHash(gpa, t.io, "a"));
    const here = try Io.Dir.cwd().realPathFileAlloc(t.io, ".", gpa);
    defer gpa.free(here);
    var want: [16]u8 = undefined;
    _ = try std.fmt.bufPrint(&want, "{x:0>16}", .{app_paths.fnv1a64(here)});
    try t.expectEqualStrings(&want, &try workspaceHash(gpa, t.io, "."));
    const dir = try indexDir(gpa, t.io, "/base", ".");
    defer gpa.free(dir);
    try t.expectEqualStrings(&want, std.fs.path.basename(dir));
}

test "an index directory is created private, and kept so" {
    const gpa = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", gpa);
    defer gpa.free(root);
    const dir = try std.fs.path.join(gpa, &.{ root, "cache", "pilobolus", "0123" });
    defer gpa.free(dir);
    try createPrivateDir(gpa, t.io, dir);
    for ([_][]const u8{ "cache", "cache/pilobolus", "cache/pilobolus/0123" }) |p| {
        const st = try tmp.dir.statFile(t.io, p, .{});
        try t.expectEqual(0o700, st.permissions.toMode() & 0o777);
    }
    // An existing directory open to others is closed.
    try tmp.dir.setFilePermissions(t.io, "cache/pilobolus/0123", .fromMode(0o755), .{});
    try createPrivateDir(gpa, t.io, dir);
    try t.expectEqual(0o700, (try tmp.dir.statFile(t.io, "cache/pilobolus/0123", .{})).permissions.toMode() & 0o777);
    // A symlink, or a file, is refused.
    try tmp.dir.symLink(t.io, "cache/pilobolus/0123", "link", .{});
    const link = try std.fs.path.join(gpa, &.{ root, "link" });
    defer gpa.free(link);
    try t.expectError(error.NotADirectory, createPrivateDir(gpa, t.io, link));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "" });
    const file = try std.fs.path.join(gpa, &.{ root, "file" });
    defer gpa.free(file);
    try t.expectError(error.NotADirectory, createPrivateDir(gpa, t.io, file));
}
