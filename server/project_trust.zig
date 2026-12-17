//! The user's decisions about project configs (`<workspace>/.pilobolus/init.lua`): each
//! one's real path with the SHA-256 of the content that was trusted or declined, kept in
//! `$XDG_STATE_HOME/pilobolus/trusted-configs.json` (`~/.local/state/pilobolus/` by
//! default). A config whose content no longer matches its record counts as changed, so it
//! is asked about again.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const index_paths = @import("../index/paths.zig");

pub const file_name = "trusted-configs.json";

/// The SHA-256 of a config's content, in lowercase hex.
pub const Digest = [64]u8;

pub fn digest(source: []const u8) Digest {
    var h: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(source, &h, .{});
    return std.fmt.bytesToHex(h, .lower);
}

/// `$XDG_STATE_HOME/pilobolus` when that is absolute, else `$HOME/.local/state/pilobolus`;
/// null without either. Empty variables count as unset.
pub fn stateDir(gpa: Allocator, env: *const std.process.Environ.Map) Allocator.Error!?[]u8 {
    if (env.get("XDG_STATE_HOME")) |x| {
        if (x.len > 0 and std.fs.path.isAbsolute(x)) return try std.fs.path.join(gpa, &.{ x, "pilobolus" });
    }
    if (env.get("HOME")) |h| {
        if (h.len > 0) return try std.fs.path.join(gpa, &.{ h, ".local", "state", "pilobolus" });
    }
    return null;
}

pub const Decision = enum { trusted, denied };

/// What the store says about a config with a given content.
pub const Status = enum {
    /// Never decided on.
    new,
    /// Decided on, but with other content.
    changed,
    trusted,
    denied,
};

const Entry = struct {
    sha256: []const u8,
    decision: Decision,
};

const Store = struct {
    version: u32 = 1,
    configs: std.json.ArrayHashMap(Entry) = .{},
};

/// The store under `dir`, in `arena`. A missing or unreadable file is an empty store: the
/// configs it named are asked about again.
fn read(arena: Allocator, io: Io, dir: []const u8) Store {
    const path = std.fs.path.join(arena, &.{ dir, file_name }) catch return .{};
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 << 20)) catch return .{};
    return std.json.parseFromSliceLeaky(Store, arena, bytes, .{ .ignore_unknown_fields = true }) catch .{};
}

/// The decision recorded under `dir` for the config at `path` (a real path) with content
/// `hash`.
pub fn lookup(gpa: Allocator, io: Io, dir: []const u8, path: []const u8, hash: *const Digest) Status {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const store = read(arena_state.allocator(), io, dir);
    const entry = store.configs.map.get(path) orelse return .new;
    if (!std.mem.eql(u8, entry.sha256, hash)) return .changed;
    return switch (entry.decision) {
        .trusted => .trusted,
        .denied => .denied,
    };
}

/// Records `decision` for the config at `path` with content `hash`, creating `dir` (mode
/// 0700) as needed. The file is replaced through a rename, so a reader never sees half of it.
pub fn record(gpa: Allocator, io: Io, dir: []const u8, path: []const u8, hash: *const Digest, decision: Decision) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try index_paths.createPrivateDir(gpa, io, dir);
    var store = read(arena, io, dir);
    try store.configs.map.put(arena, path, .{ .sha256 = hash, .decision = decision });
    const json = try std.json.Stringify.valueAlloc(arena, store, .{ .whitespace = .indent_2 });

    const target = try std.fs.path.join(arena, &.{ dir, file_name });
    const tmp = try std.fmt.allocPrint(arena, "{s}.{d}.tmp", .{ target, std.c.getpid() });
    Io.Dir.cwd().deleteFile(io, tmp) catch {};
    const file = try Io.Dir.cwd().createFile(io, tmp, .{ .exclusive = true, .permissions = .fromMode(0o600) });
    var open = true;
    defer if (open) file.close(io);
    errdefer Io.Dir.cwd().deleteFile(io, tmp) catch {};
    try file.writeStreamingAll(io, json);
    try file.writeStreamingAll(io, "\n");
    try file.sync(io);
    file.close(io);
    open = false;
    try Io.Dir.renameAbsolute(tmp, target, io);
}

const t = std.testing;

test "the state directory follows XDG_STATE_HOME, then HOME" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    try t.expectEqual(null, try stateDir(t.allocator, &env));
    try env.put("HOME", "/home/u");
    const home = (try stateDir(t.allocator, &env)).?;
    defer t.allocator.free(home);
    try t.expectEqualStrings("/home/u/.local/state/pilobolus", home);
    // A relative XDG_STATE_HOME is ignored, as the spec asks.
    try env.put("XDG_STATE_HOME", "state");
    const relative = (try stateDir(t.allocator, &env)).?;
    defer t.allocator.free(relative);
    try t.expectEqualStrings("/home/u/.local/state/pilobolus", relative);
    try env.put("XDG_STATE_HOME", "/x/state");
    const xdg = (try stateDir(t.allocator, &env)).?;
    defer t.allocator.free(xdg);
    try t.expectEqualStrings("/x/state/pilobolus", xdg);
}

test "decisions are recorded per path and content" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(base);
    const dir = try std.fs.path.join(t.allocator, &.{ base, "state", "pilobolus" });
    defer t.allocator.free(dir);

    const a = digest("return { dialect = 'vim' }");
    const b = digest("return { dialect = 'helix' }");
    try t.expectEqual(Status.new, lookup(t.allocator, t.io, dir, "/p/.pilobolus/init.lua", &a));
    try record(t.allocator, t.io, dir, "/p/.pilobolus/init.lua", &a, .trusted);
    try record(t.allocator, t.io, dir, "/q/.pilobolus/init.lua", &a, .denied);
    try t.expectEqual(Status.trusted, lookup(t.allocator, t.io, dir, "/p/.pilobolus/init.lua", &a));
    try t.expectEqual(Status.denied, lookup(t.allocator, t.io, dir, "/q/.pilobolus/init.lua", &a));
    try t.expectEqual(Status.changed, lookup(t.allocator, t.io, dir, "/p/.pilobolus/init.lua", &b));
    try t.expectEqual(Status.new, lookup(t.allocator, t.io, dir, "/r/.pilobolus/init.lua", &a));
    // A new decision replaces the old one.
    try record(t.allocator, t.io, dir, "/p/.pilobolus/init.lua", &b, .denied);
    try t.expectEqual(Status.denied, lookup(t.allocator, t.io, dir, "/p/.pilobolus/init.lua", &b));
    try t.expectEqual(Status.denied, lookup(t.allocator, t.io, dir, "/q/.pilobolus/init.lua", &a));

    // A corrupt store forgets its decisions rather than failing.
    const store_path = try std.fs.path.join(t.allocator, &.{ dir, file_name });
    defer t.allocator.free(store_path);
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = store_path, .data = "{ not json" });
    try t.expectEqual(Status.new, lookup(t.allocator, t.io, dir, "/q/.pilobolus/init.lua", &a));
    try record(t.allocator, t.io, dir, "/q/.pilobolus/init.lua", &a, .trusted);
    try t.expectEqual(Status.trusted, lookup(t.allocator, t.io, dir, "/q/.pilobolus/init.lua", &a));
}
