//! Killing the process at any point of a build never leaves an index that fails to open, and
//! the index it ends up with matches a fresh build. Port of
//! `crates/editor_index/tests/sigkill.rs`.
//!
//! The indexing child is its own executable (`sigkill_child.zig`, `pb-index-child`): it
//! opens the index, reports through its stdout, and waits to be killed with SIGKILL after a
//! varying delay. Then some files change, and it starts again. The parent opens no index
//! until the kills are over.

const std = @import("std");
const builtin = @import("builtin");
const t = std.testing;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const posix = std.posix;
const index = @import("index.zig");
const query = @import("query.zig");
const lang = @import("lang.zig");
const child_exe = @import("build_options").index_child;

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

/// Waits up to `ms` for a byte on `file`; null on timeout or end of file.
fn readByte(file: Io.File, ms: i64) ?u8 {
    var fds = [_]posix.pollfd{.{ .fd = file.handle, .events = posix.POLL.IN, .revents = 0 }};
    if ((posix.poll(&fds, @intCast(@max(ms, 0))) catch return null) == 0) return null;
    var b: [1]u8 = undefined;
    const n = posix.read(file.handle, &b) catch return null;
    return if (n == 1) b[0] else null;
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
        var child = try std.process.spawn(t.io, .{
            .argv = &.{ child_exe, root, cache },
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        const out = child.stdout.?;
        // Every start must get as far as opening the index.
        if (readByte(out, 30_000) != 'O') {
            child.kill(t.io);
            std.debug.print("round {d}: the index failed to open\n", .{round});
            return error.TestUnexpectedResult;
        }
        // Kill somewhere in the build: early, mid-commit, mid-flush, or after it finished.
        const delay: i64 = @intCast(if (next(&seed) % 10 < 7) next(&seed) % 400 else 400 + next(&seed) % 2500);
        const deadline = nowMs() + delay;
        while (nowMs() < deadline) {
            if (readByte(out, deadline - nowMs()) == 'S') synced_before_kill += 1;
        }
        posix.kill(child.id.?, posix.SIG.KILL) catch {};
        const term = child.wait(t.io) catch |e| {
            std.debug.print("round {d}: wait failed: {t}\n", .{ round, e });
            return error.TestUnexpectedResult;
        };
        // Killed by a signal, not exited by itself.
        switch (term) {
            .signal => {},
            else => {
                std.debug.print("round {d}: the child ended by itself: {f}\n", .{ round, term });
                return error.TestUnexpectedResult;
            },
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
