//! What the devcontainer plugin works out without the host: the container `devcontainer up`
//! started, and where a file of the workspace is inside it.

const std = @import("std");

/// The container from `devcontainer up`, and its user's home.
pub const Container = struct {
    id: []const u8,
    user: []const u8,
    /// The workspace's path inside the container.
    folder: []const u8,
    /// From the user's passwd entry: `docker exec -u` keeps the container's own `HOME`.
    home: []const u8 = "",
};

/// The container from `devcontainer up`'s result, its last line of output.
pub fn parseUp(a: std.mem.Allocator, line: []const u8) !Container {
    const Result = struct {
        outcome: []const u8,
        containerId: []const u8 = "",
        remoteUser: []const u8 = "root",
        remoteWorkspaceFolder: []const u8 = "",
    };
    const r = std.json.parseFromSliceLeaky(Result, a, line, .{ .ignore_unknown_fields = true }) catch return error.UpFailed;
    if (!std.mem.eql(u8, r.outcome, "success") or r.containerId.len == 0 or r.remoteWorkspaceFolder.len == 0)
        return error.UpFailed;
    return .{ .id = r.containerId, .user = r.remoteUser, .folder = r.remoteWorkspaceFolder };
}

/// `host_path` inside the container, or null when it is not in the workspace.
pub fn containerPath(a: std.mem.Allocator, root: []const u8, folder: []const u8, host_path: []const u8) ?[]const u8 {
    const rel = std.fs.path.relativeAllocPosix(a, "/", root, host_path) catch return null;
    if (std.mem.eql(u8, rel, "..") or std.mem.startsWith(u8, rel, "../")) return null;
    return std.fs.path.join(a, &.{ folder, rel }) catch null;
}

const t = std.testing;

test "devcontainer up's result names the container" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const c = try parseUp(arena.allocator(),
        \\{"outcome":"success","containerId":"abc123","remoteUser":"vscode","remoteWorkspaceFolder":"/workspaces/x"}
    );
    try t.expectEqualStrings("abc123", c.id);
    try t.expectEqualStrings("vscode", c.user);
    try t.expectEqualStrings("/workspaces/x", c.folder);
    try t.expectError(error.UpFailed, parseUp(arena.allocator(),
        \\{"outcome":"error","message":"boom"}
    ));
    try t.expectError(error.UpFailed, parseUp(arena.allocator(), "[1 ms] not json"));
}

test "host paths map into the container's workspace" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("/workspaces/x/src/a.zig", containerPath(a, "/home/me/x", "/workspaces/x", "/home/me/x/src/a.zig").?);
    try t.expectEqualStrings("/workspaces/x", containerPath(a, "/home/me/x", "/workspaces/x", "/home/me/x").?);
    try t.expectEqualStrings("/workspaces/x/..foo", containerPath(a, "/home/me/x", "/workspaces/x", "/home/me/x/..foo").?);
    try t.expectEqual(null, containerPath(a, "/home/me/x", "/workspaces/x", "/home/me/xy/a.zig"));
    try t.expectEqual(null, containerPath(a, "/home/me/x", "/workspaces/x", ""));
    try t.expectEqualStrings("/workspaces/x/etc/a", containerPath(a, "/", "/workspaces/x", "/etc/a").?);
}
