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
/// 0700) as needed. The file is replaced through a rename, so a reader never sees half of it,
/// and writers take turns on a lock file, so two pbs recording at once both keep theirs.
pub fn record(gpa: Allocator, io: Io, dir: []const u8, path: []const u8, hash: *const Digest, decision: Decision) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try index_paths.createPrivateDir(gpa, io, dir);
    const lock_path = try std.fs.path.join(arena, &.{ dir, file_name ++ ".lock" });
    const lock = try Io.Dir.cwd().createFile(io, lock_path, .{
        .truncate = false,
        .lock = .exclusive,
        .permissions = .fromMode(0o600),
    });
    defer lock.close(io);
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

/// `bytes` made safe to show on a terminal or in a log: control characters (C0, DEL and C1),
/// bytes that are not UTF-8 and the bidirectional formatting characters are written as
/// `\x1b` or `\u{202e}`, so text from a workspace can neither drive the terminal nor hide what
/// it says. With `multiline`, newlines and tabs stay as they are. Format it with `{f}`.
pub const Printable = struct {
    bytes: []const u8,
    multiline: bool = false,

    pub fn format(p: Printable, w: *Io.Writer) Io.Writer.Error!void {
        var i: usize = 0;
        while (i < p.bytes.len) {
            const b = p.bytes[i];
            if (b < 0x80) {
                const keep = (b >= 0x20 and b != 0x7f) or (p.multiline and (b == '\n' or b == '\t'));
                if (keep) try w.writeByte(b) else try w.print("\\x{x:0>2}", .{b});
                i += 1;
                continue;
            }
            const cp_len: usize = std.unicode.utf8ByteSequenceLength(b) catch 0;
            const cp: ?u21 = if (cp_len == 0 or i + cp_len > p.bytes.len)
                null
            else
                std.unicode.utf8Decode(p.bytes[i..][0..cp_len]) catch null;
            const c = cp orelse {
                try w.print("\\x{x:0>2}", .{b});
                i += 1;
                continue;
            };
            if ((c >= 0x80 and c <= 0x9f) or isBidiControl(c)) {
                try w.print("\\u{{{x:0>4}}}", .{c});
            } else {
                try w.writeAll(p.bytes[i..][0..cp_len]);
            }
            i += cp_len;
        }
    }
};

/// One line of text (a path, an error message) for a terminal or a log.
pub fn printable(bytes: []const u8) Printable {
    return .{ .bytes = bytes };
}

/// A file's text for a terminal, its lines kept.
pub fn printableText(bytes: []const u8) Printable {
    return .{ .bytes = bytes, .multiline = true };
}

fn isBidiControl(c: u21) bool {
    return switch (c) {
        0x061c, 0x200e, 0x200f, 0x202a...0x202e, 0x2066...0x2069 => true,
        else => false,
    };
}

const t = std.testing;

fn expectPrintable(want: []const u8, p: Printable) !void {
    var buf: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try p.format(&w);
    try t.expectEqualStrings(want, w.buffered());
}

test "text from a workspace cannot drive the terminal" {
    // Escape sequences: a screen clear, a title (OSC 0) and a clipboard write (OSC 52).
    try expectPrintable("\\x1b[2J\\x1b]0;evil\\x07\\x1b]52;c;aGk=\\x1b\\", printableText("\x1b[2J\x1b]0;evil\x07\x1b]52;c;aGk=\x1b\\"));
    // A carriage return could overwrite what was shown; DEL and C1 (UTF-8 and raw) too.
    try expectPrintable("ok\\x0dfake\\x7f\\u{009b}\\x9b", printableText("ok\rfake\x7f\u{9b}\x9b"));
    // Bidirectional overrides could reorder what is read.
    try expectPrintable("a\\u{202e}b\\u{2066}c", printable("a\u{202e}b\u{2066}c"));
    // Lines and tabs stay in a file's text, but not in one-line text.
    try expectPrintable("x = 1\n\ty = 'é漢'\n", printableText("x = 1\n\ty = 'é漢'\n"));
    try expectPrintable("a\\x0ab\\x09c", printable("a\nb\tc"));
    // Truncated or invalid UTF-8 is shown byte by byte.
    try expectPrintable("\\xe6\\xbc", printable("\xe6\xbc"));
    try expectPrintable("\\xc0\\xaf", printable("\xc0\xaf"));
}

test "decisions recorded at once all survive" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(base);
    const dir = try std.fs.path.join(t.allocator, &.{ base, "state" });
    defer t.allocator.free(dir);
    const hash = digest("return {}");

    const n = 8;
    var threads: [n]std.Thread = undefined;
    for (&threads, 0..) |*th, i| {
        th.* = try std.Thread.spawn(.{}, struct {
            fn run(d: []const u8, h: *const Digest, k: usize) void {
                var name: [32]u8 = undefined;
                const p = std.fmt.bufPrint(&name, "/w{d}/.pilobolus/init.lua", .{k}) catch unreachable;
                record(t.allocator, t.io, d, p, h, .trusted) catch |e| std.debug.panic("record: {t}", .{e});
            }
        }.run, .{ dir, &hash, i });
    }
    for (threads) |th| th.join();
    for (0..n) |i| {
        var name: [32]u8 = undefined;
        const p = try std.fmt.bufPrint(&name, "/w{d}/.pilobolus/init.lua", .{i});
        try t.expectEqual(Status.trusted, lookup(t.allocator, t.io, dir, p, &hash));
    }
}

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
