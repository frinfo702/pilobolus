//! Killing the process at any point of a build never leaves an index that fails to open, and
//! the index it ends up with matches a fresh build. Port of
//! `crates/editor_index/tests/sigkill.rs`.
//!
//! The indexing child is a fork of the test process (Rust re-runs its test binary instead):
//! it opens the index, reports through a pipe, and waits to be killed with SIGKILL after a
//! varying delay. Then some files change, and it starts again. The parent opens no index
//! until the kills are over, so it forks with no index thread running.

const std = @import("std");
const builtin = @import("builtin");
const t = std.testing;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const c = std.c;
const index = @import("index.zig");
const query = @import("query.zig");
const lang = @import("lang.zig");

fn opts(root: []const u8, cache: []const u8, registry: *const lang.LanguageRegistry) index.Options {
    return .{ .root = root, .dir = cache, .threads = 2, .registry = registry, .segment_flush_files = 150 };
}

fn writeFile(a: Allocator, root: []const u8, i: usize, round: usize) !void {
    const dir = try std.fmt.allocPrint(a, "{s}/m{d}", .{ root, i % 17 });
    try Io.Dir.cwd().createDirPath(t.io, dir);
    var s: std.ArrayList(u8) = .empty;
    for (0..20) |f| {
        try s.print(a, "pub fn item_{d}_{d}_r{d}(x: u32) -> u32 {{ helper_{d}(x) + {d} }}\nstruct Kind{d}_{d};\n", .{ i, f, round, f, round, f, i });
    }
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/f{d}.rs", .{ dir, i }), .data = s.items });
}

fn snapshot(a: Allocator, idx: *index.Index) ![]const []const u8 {
    const h = idx.handle();
    h.sync();
    var lines: std.ArrayList([]const u8) = .empty;
    try lines.appendSlice(a, try query.dump(h, a));
    const none: query.Overlay = .empty;
    for ([_][]const u8{ "helper_3", "Kind7_", "r0(x", "item_12_" }) |pat| {
        for (try query.grep(h, a, .{ .pattern = pat, .limit = 100_000 }, &none)) |hit| {
            try lines.append(a, try std.fmt.allocPrint(a, "grep {s} {s}:{d}", .{ pat, hit.path, hit.span.line }));
        }
    }
    return lines.items;
}

/// The child: opens the index, says so ('O'), syncs ('S'), and waits to be killed.
fn child(fd: c.fd_t, root: []const u8, cache: []const u8, registry: *const lang.LanguageRegistry) noreturn {
    // The parent reads the pipe, not the child's warnings; the build driver reads the
    // parent's stdout, which the child must not write into either.
    const null_fd = c.open("/dev/null", .{ .ACCMODE = .WRONLY });
    if (null_fd >= 0) {
        _ = c.dup2(null_fd, 2);
        _ = c.dup2(null_fd, 1);
    }
    const idx = index.Index.open(std.heap.c_allocator, t.io, opts(root, cache, registry)) catch c._exit(1);
    _ = c.write(fd, "O", 1);
    idx.handle().sync();
    _ = c.write(fd, "S", 1);
    _ = c.poll(&.{}, 0, 60_000);
    c._exit(2);
}

/// Waits up to `ms` for a byte from `fd`; null on timeout or end of file.
fn readByte(fd: c.fd_t, ms: i64) ?u8 {
    var fds = [_]c.pollfd{.{ .fd = fd, .events = c.POLL.IN, .revents = 0 }};
    if (c.poll(&fds, 1, @intCast(@max(ms, 0))) <= 0) return null;
    var b: [1]u8 = undefined;
    return if (c.read(fd, &b, 1) == 1) b[0] else null;
}

fn nowMs() i64 {
    return Io.Clock.awake.now(t.io).toMilliseconds();
}

test "a hundred kills during builds never break a restart" {
    if (builtin.os.tag != .linux and !builtin.os.tag.isDarwin()) return error.SkipZigTest;
    const kills: usize = if (std.c.getenv("PB_SIGKILL_ROUNDS")) |v| std.fmt.parseInt(usize, std.mem.span(v), 10) catch 100 else 100;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var registry: lang.LanguageRegistry = .builtin(t.allocator);
    defer registry.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const root = try std.fs.path.join(a, &.{ base, "ws" });
    const cache = try std.fs.path.join(a, &.{ base, "cache" });
    for (0..1500) |i| try writeFile(a, root, i, 0);

    var seed: u64 = 0x9E37_79B9_7F4A_7C15;
    const next = struct {
        fn f(s: *u64) u64 {
            s.* ^= s.* << 13;
            s.* ^= s.* >> 7;
            s.* ^= s.* << 17;
            return s.*;
        }
    }.f;
    var synced_before_kill: usize = 0;
    for (1..kills + 1) |round| {
        var fds: [2]c.fd_t = undefined;
        try t.expectEqual(0, c.pipe(&fds));
        const pid = c.fork();
        if (pid == 0) {
            _ = c.close(fds[0]);
            child(fds[1], root, cache, &registry);
        }
        try t.expect(pid > 0);
        _ = c.close(fds[1]);
        defer _ = c.close(fds[0]);
        // Every start must get as far as opening the index.
        if (readByte(fds[0], 30_000) != 'O') {
            _ = c.kill(pid, .KILL);
            _ = c.waitpid(pid, null, 0);
            std.debug.print("round {d}: the index failed to open\n", .{round});
            return error.TestUnexpectedResult;
        }
        // Kill somewhere in the build: early, mid-commit, mid-flush, or after it finished.
        const delay: i64 = @intCast(if (next(&seed) % 10 < 7) next(&seed) % 400 else 400 + next(&seed) % 2500);
        const deadline = nowMs() + delay;
        while (nowMs() < deadline) {
            if (readByte(fds[0], deadline - nowMs()) == 'S') synced_before_kill += 1;
        }
        _ = c.kill(pid, .KILL);
        var status: c_int = 0;
        _ = c.waitpid(pid, &status, 0);
        // Killed by a signal, not exited by itself (`WIFSIGNALED`).
        const sig = status & 0x7f;
        if (sig == 0 or sig == 0x7f) {
            std.debug.print("round {d}: the child exited by itself: {d}\n", .{ round, status });
            return error.TestUnexpectedResult;
        }
        // Change a few files so the next start has work of both kinds to do.
        for (0..next(&seed) % 40) |_| {
            const i = next(&seed) % 1600;
            if (next(&seed) % 5 == 0) {
                const p = try std.fmt.allocPrint(a, "{s}/m{d}/f{d}.rs", .{ root, i % 17, i });
                Io.Dir.cwd().deleteFile(t.io, p) catch {};
            } else try writeFile(a, root, i, round);
        }
    }
    std.debug.print("{d} kills, {d} after a finished build\n", .{ kills, synced_before_kill });
    const survived = blk: {
        const idx = try index.Index.open(t.allocator, t.io, opts(root, cache, &registry));
        defer idx.close();
        break :blk try snapshot(a, idx);
    };
    const fresh = try index.Index.open(t.allocator, t.io, opts(root, try std.fs.path.join(a, &.{ base, "fresh" }), &registry));
    defer fresh.close();
    const rebuilt = try snapshot(a, fresh);
    try t.expectEqual(rebuilt.len, survived.len);
    for (rebuilt, survived) |x, y| try t.expectEqualStrings(x, y);
}
