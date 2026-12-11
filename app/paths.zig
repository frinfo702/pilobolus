//! Where a workspace's server listens: the workspace root, and a socket named after it in a
//! private per-user directory. Keeps the naming of Rust's `detect_workspace_root` and
//! `default_socket_path`, so a client can still reach a server the old binary left running.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// The nearest ancestor of `start` (canonicalized when it exists) holding `.git` or `.jj`;
/// `start` itself when there is none.
pub fn detectWorkspaceRoot(gpa: Allocator, io: Io, start: []const u8) ![]u8 {
    const base = try canonicalOrCopy(gpa, io, start);
    errdefer gpa.free(base);
    var dir: ?[]const u8 = base;
    while (dir) |d| : (dir = std.fs.path.dirname(d)) {
        inline for (.{ ".git", ".jj" }) |marker| {
            const p = try std.fs.path.join(gpa, &.{ d, marker });
            defer gpa.free(p);
            if (Io.Dir.accessAbsolute(io, p, .{})) |_| {
                const root = try gpa.dupe(u8, d);
                gpa.free(base);
                return root;
            } else |_| {}
        }
    }
    return base;
}

fn canonicalOrCopy(gpa: Allocator, io: Io, path: []const u8) Allocator.Error![]u8 {
    const real = Io.Dir.cwd().realPathFileAlloc(io, path, gpa) catch return gpa.dupe(u8, path);
    defer gpa.free(real);
    return gpa.dupe(u8, real);
}

/// 64-bit FNV-1a, the hash naming a workspace's socket.
pub fn fnv1a64(bytes: []const u8) u64 {
    var hash: u64 = 0xcbf2_9ce4_8422_2325;
    for (bytes) |b| {
        hash ^= b;
        hash *%= 0x0100_0000_01b3;
    }
    return hash;
}

/// The workspace's socket: `<runtime>/<fnv1a64 of its canonical path>.sock`, where the
/// runtime directory is `$XDG_RUNTIME_DIR/pilobolus` when that is absolute, else
/// `/tmp/pilobolus-<uid>`. `$TMPDIR` is ignored, as in Rust, so every shell finds the same
/// server. Creates the runtime directory, private to the user.
pub fn defaultSocketPath(gpa: Allocator, io: Io, workspace: []const u8, xdg_runtime_dir: ?[]const u8) ![]u8 {
    const canonical = try canonicalOrCopy(gpa, io, workspace);
    defer gpa.free(canonical);
    const uid = std.c.getuid();
    const xdg = xdg_runtime_dir orelse "";
    const runtime = if (std.fs.path.isAbsolute(xdg))
        try std.fs.path.join(gpa, &.{ xdg, "pilobolus" })
    else
        try std.fmt.allocPrint(gpa, "/tmp/pilobolus-{d}", .{uid});
    defer gpa.free(runtime);
    try ensurePrivateDir(gpa, io, runtime, uid);
    return std.fmt.allocPrint(gpa, "{s}/{x:0>16}.sock", .{ runtime, fnv1a64(canonical) });
}

pub const PrivateDirError = error{ NotADirectory, WrongOwner, NotPrivate, StatFailed };

/// Creates `dir` with mode 0700 if missing, then insists it is a real directory owned by
/// `uid` that no one else can open, tightening its mode if needed.
fn ensurePrivateDir(gpa: Allocator, io: Io, dir: []const u8, uid: std.c.uid_t) !void {
    const parent = std.fs.path.dirname(dir) orelse "/";
    Io.Dir.cwd().createDirPath(io, parent) catch {};
    Io.Dir.createDirAbsolute(io, dir, .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => |e| return e,
    };
    try checkPrivateDir(gpa, dir, uid);
}

/// Insists `dir` is a real directory (not a symlink) owned by `uid` that no one else can
/// open, tightening its mode if needed.
pub fn checkPrivateDir(gpa: Allocator, dir: []const u8, uid: std.c.uid_t) !void {
    const z = try gpa.dupeSentinel(u8, dir, 0);
    defer gpa.free(z);
    var st = try lstat(z);
    if (st.mode & std.posix.S.IFMT != std.posix.S.IFDIR) return error.NotADirectory;
    if (st.uid != uid) return error.WrongOwner;
    if (st.mode & 0o077 != 0) {
        if (std.c.chmod(z, 0o700) != 0) return error.NotPrivate;
        st = try lstat(z);
        if (st.mode & 0o077 != 0) return error.NotPrivate;
    }
}

const StatInfo = struct { mode: u32, uid: std.c.uid_t };

/// `lstat` without following a symlink. Linux keeps no `stat` struct in `std.c`
/// (the layouts vary by libc and target), so it uses `statx` there.
fn lstat(path: [*:0]const u8) PrivateDirError!StatInfo {
    if (builtin.os.tag == .linux) {
        var stx = std.mem.zeroes(std.os.linux.Statx);
        const rc = std.os.linux.statx(std.os.linux.AT.FDCWD, path, std.os.linux.AT.SYMLINK_NOFOLLOW, .{
            .TYPE = true,
            .MODE = true,
            .UID = true,
        }, &stx);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => {},
            else => return error.StatFailed,
        }
        if (!stx.mask.TYPE or !stx.mask.MODE or !stx.mask.UID) return error.StatFailed;
        return .{ .mode = stx.mode, .uid = stx.uid };
    }
    var st: std.c.Stat = undefined;
    if (std.c.fstatat(std.c.AT.FDCWD, path, &st, std.c.AT.SYMLINK_NOFOLLOW) != 0) return error.StatFailed;
    return .{ .mode = @intCast(st.mode), .uid = st.uid };
}

/// Where a server spawned for `socket` writes its log: the socket path with a `.log`
/// extension in place of `.sock`.
pub fn serverLogPath(gpa: Allocator, socket: []const u8) ![]u8 {
    const ext = std.fs.path.extension(socket);
    return std.mem.concat(gpa, u8, &.{ socket[0 .. socket.len - ext.len], ".log" });
}

const testing = std.testing;

test "FNV-1a matches the reference vectors" {
    try testing.expectEqual(0xcbf29ce484222325, fnv1a64(""));
    try testing.expectEqual(0xaf63dc4c8601ec8c, fnv1a64("a"));
    try testing.expectEqual(0x85944171f73967e8, fnv1a64("foobar"));
}

test "the log sits next to the socket" {
    const p = try serverLogPath(testing.allocator, "/run/pilobolus/00ff.sock");
    defer testing.allocator.free(p);
    try testing.expectEqualStrings("/run/pilobolus/00ff.log", p);
}

test "a workspace root is the nearest ancestor with .git" {
    const root = try detectWorkspaceRoot(testing.allocator, testing.io, "app");
    defer testing.allocator.free(root);
    const here = try Io.Dir.cwd().realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(here);
    try testing.expectEqualStrings(here, root);
}
