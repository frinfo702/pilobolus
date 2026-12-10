//! An index kept up to date through file events and restarts holds exactly what a fresh build
//! of the same files holds. Port of `crates/editor_index/tests/incremental.rs` (a seeded
//! random walk in place of proptest).

const std = @import("std");
const t = std.testing;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const index = @import("index.zig");
const query = @import("query.zig");
const lang = @import("lang.zig");

const paths = [_][]const u8{ "a.rs", "src/b.rs", "src/deep/c.py", "d.lua", "src/deep/e.rs", "notes.txt" };
const words = [_][]const u8{ "alpha", "beta_fn", "Gamma", "delta", "parse", "render", "Shape", "load" };

const Op = union(enum) {
    write: struct { file: usize, words: []const usize },
    delete: usize,
    delete_dir,
    /// Restart without having told the index about the pending changes.
    restart,
    /// Report the pending changes.
    notify,
};

fn randomOp(a: Allocator, r: std.Random) Op {
    // Weights 5, 2, 1, 1, 3, as in the Rust test.
    const x = r.uintLessThan(u32, 12);
    if (x < 5) {
        const ws = a.alloc(usize, r.uintLessThan(usize, 6)) catch unreachable;
        for (ws) |*w| w.* = r.uintLessThan(usize, words.len);
        return .{ .write = .{ .file = r.uintLessThan(usize, paths.len), .words = ws } };
    }
    if (x < 7) return .{ .delete = r.uintLessThan(usize, paths.len) };
    if (x < 8) return .delete_dir;
    if (x < 9) return .restart;
    return .notify;
}

fn content(a: Allocator, file: []const u8, ws: []const usize) []const u8 {
    var s: std.ArrayList(u8) = .empty;
    for (ws, 0..) |wi, i| {
        const w = words[wi];
        const line = if (std.mem.endsWith(u8, file, ".rs")) switch (i % 3) {
            0 => std.fmt.allocPrint(a, "pub fn {s}() {{ {s}(); }}\n", .{ w, words[(i + 1) % words.len] }),
            1 => std.fmt.allocPrint(a, "struct {s};\nuse crate::deep::{s};\n", .{ w, w }),
            else => std.fmt.allocPrint(a, "mod {s};\n", .{w}),
        } else if (std.mem.endsWith(u8, file, ".py"))
            std.fmt.allocPrint(a, "class {s}:\n    def m_{s}(self):\n        return {s}()\nimport {s}\nfrom .{s} import x\n", .{ w, w, w, w, w })
        else if (std.mem.endsWith(u8, file, ".lua"))
            std.fmt.allocPrint(a, "local x = require('{s}')\nfunction {s}() return x end\n", .{ w, w })
        else
            std.fmt.allocPrint(a, "{s} words {s}\n", .{ w, w });
        s.appendSlice(a, line catch unreachable) catch unreachable;
    }
    return s.items;
}

fn snapshot(a: Allocator, idx: *index.Index) ![]const []const u8 {
    const h = idx.handle();
    h.sync();
    var lines: std.ArrayList([]const u8) = .empty;
    try lines.appendSlice(a, try query.dump(h, a));
    const none: query.Overlay = .empty;
    for (paths) |p| {
        for ([_]query.DepDirection{ .imports, .importers }) |dir| {
            for (try query.deps(h, a, p, dir, &none)) |d| {
                try lines.append(a, try std.fmt.allocPrint(a, "dep {s} {t} {s}:{d} {s} {any}", .{ p, dir, d.from, d.line, d.module, d.to }));
            }
        }
    }
    for (words) |w| {
        for ([_]bool{ false, true }) |ci| {
            for (try query.grep(h, a, .{ .pattern = w, .case_insensitive = ci, .limit = 1000 }, &none)) |hit| {
                try lines.append(a, try std.fmt.allocPrint(a, "grep {s} {} {s}:{d}:{d}", .{ w, ci, hit.path, hit.span.line, hit.span.col }));
            }
        }
        const re = try std.fmt.allocPrint(a, "{s}\\(\\)", .{w});
        for (try query.grep(h, a, .{ .pattern = re, .regex = true, .limit = 1000 }, &none)) |hit| {
            try lines.append(a, try std.fmt.allocPrint(a, "regex {s} {s}:{d}", .{ w, hit.path, hit.span.line }));
        }
    }
    return lines.items;
}

fn openIndex(root: []const u8, cache: []const u8, registry: *const lang.LanguageRegistry) !*index.Index {
    return index.Index.open(t.allocator, t.io, .{ .root = root, .dir = cache, .threads = 2, .registry = registry });
}

fn run(a: Allocator, registry: *const lang.LanguageRegistry, ops: []const Op) !void {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const root = try std.fs.path.join(a, &.{ base, "ws" });
    const cache = try std.fs.path.join(a, &.{ base, "cache" });
    try Io.Dir.cwd().createDirPath(t.io, root);
    var idx = try openIndex(root, cache, registry);
    var pending: std.ArrayList([]const u8) = .empty;
    for (ops) |op| switch (op) {
        .write => |wr| {
            const p = try std.fs.path.join(a, &.{ root, paths[wr.file] });
            try Io.Dir.cwd().createDirPath(t.io, std.fs.path.dirname(p).?);
            try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = p, .data = content(a, paths[wr.file], wr.words) });
            try pending.append(a, p);
        },
        .delete => |f| {
            const p = try std.fs.path.join(a, &.{ root, paths[f] });
            Io.Dir.cwd().deleteFile(t.io, p) catch {};
            try pending.append(a, p);
        },
        .delete_dir => {
            const p = try std.fs.path.join(a, &.{ root, "src/deep" });
            Io.Dir.cwd().deleteTree(t.io, p) catch {};
            try pending.append(a, p);
        },
        .restart => {
            idx.close();
            pending.clearRetainingCapacity();
            idx = try openIndex(root, cache, registry);
        },
        .notify => {
            idx.handle().notifyPaths(pending.items);
            pending.clearRetainingCapacity();
        },
    };
    idx.handle().notifyPaths(pending.items);
    const incremental = blk: {
        defer idx.close();
        break :blk try snapshot(a, idx);
    };
    const fresh = try openIndex(root, try std.fs.path.join(a, &.{ base, "fresh" }), registry);
    defer fresh.close();
    const rebuilt = try snapshot(a, fresh);
    var same = incremental.len == rebuilt.len;
    if (same) for (incremental, rebuilt) |x, y| {
        if (!std.mem.eql(u8, x, y)) same = false;
    };
    if (!same) {
        std.debug.print("ops: {any}\n--- incremental\n", .{ops});
        for (incremental) |l| std.debug.print("{s}\n", .{l});
        std.debug.print("--- rebuilt\n", .{});
        for (rebuilt) |l| std.debug.print("{s}\n", .{l});
        return error.TestExpectedEqual;
    }
}

test "incremental updates equal a rebuild" {
    var registry: lang.LanguageRegistry = .builtin(t.allocator);
    defer registry.deinit();
    var prng: std.Random.DefaultPrng = .init(0x1_C0FFEE);
    const r = prng.random();
    for (0..64) |_| {
        var arena: std.heap.ArenaAllocator = .init(t.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const ops = try a.alloc(Op, 1 + r.uintLessThan(usize, 23));
        for (ops) |*op| op.* = randomOp(a, r);
        try run(a, &registry, ops);
    }
}
