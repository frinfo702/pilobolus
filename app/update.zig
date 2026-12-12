//! `pb update`: replaces this binary with a release from GitHub, the one install.sh would
//! install. Running servers are left alone: a server keeps the binary it started from until
//! it restarts (`pb server stop`, then `pb`), and the restart starts the new one.
//!
//! The download goes through `curl` and `tar`, as install.sh does. The new binary is
//! unpacked next to the old one and renamed over it, so a failed update leaves the old
//! binary in place and a running process never sees a half-written file.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Writer = Io.Writer;

/// This binary's version (`build.zig.zon`).
pub const current_version: []const u8 = @import("build_options").version;

pub const usage =
    \\usage: pb update [--check] [<tag>]
    \\
    \\Replaces this pb with the latest release (or release <tag>, such as v0.2.0), from
    \\github.com/$PB_REPO (default frinfo702/pilobolus). --check only says whether there is
    \\a newer release.
    \\
    \\Running servers keep the version they started with until they restart:
    \\run `pb server stop`, then `pb`.
    \\
;

pub const Options = struct {
    /// A release to install, older ones included; null: the latest, if newer.
    tag: ?[]const u8 = null,
    check: bool = false,
    repo: []const u8 = "frinfo702/pilobolus",
    /// Where releases are downloaded from; a `file://` tree in tests.
    base_url: []const u8 = "https://github.com",
};

/// Parses `pb update`'s arguments. Null for `--help`.
pub fn parseArgs(args: []const []const u8, why: *[]const u8) error{InvalidArgs}!?Options {
    var o: Options = .{};
    for (args) |a| {
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) return null;
        if (std.mem.eql(u8, a, "--check")) {
            o.check = true;
        } else if (std.mem.startsWith(u8, a, "-") or o.tag != null) {
            why.* = a;
            return error.InvalidArgs;
        } else o.tag = a;
    }
    return o;
}

/// The release asset's platform for this build, or null when releases have none.
pub fn targetName(os: std.Target.Os.Tag, arch: std.Target.Cpu.Arch) ?[]const u8 {
    return switch (os) {
        .macos => if (arch == .aarch64) "aarch64-macos" else null,
        .linux => switch (arch) {
            .x86_64 => "x86_64-linux",
            .aarch64 => "aarch64-linux",
            else => null,
        },
        else => null,
    };
}

pub const Version = struct {
    major: u32,
    minor: u32,
    patch: u32,

    /// `1.2.3` or `v1.2.3`; anything after a `-` or `+` (a pre-release) is ignored.
    pub fn parse(text: []const u8) ?Version {
        var s = if (std.mem.startsWith(u8, text, "v")) text[1..] else text;
        if (std.mem.indexOfAny(u8, s, "-+")) |i| s = s[0..i];
        var it = std.mem.splitScalar(u8, s, '.');
        var parts: [3]u32 = undefined;
        for (&parts) |*p| p.* = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
        if (it.next() != null) return null;
        return .{ .major = parts[0], .minor = parts[1], .patch = parts[2] };
    }

    pub fn order(a: Version, b: Version) std.math.Order {
        if (a.major != b.major) return std.math.order(a.major, b.major);
        if (a.minor != b.minor) return std.math.order(a.minor, b.minor);
        return std.math.order(a.patch, b.patch);
    }
};

/// The tag at the end of the URL that `/releases/latest` redirects to
/// (`…/releases/tag/v0.2.0`); null when it leads elsewhere, as with no release at all.
pub fn tagFromUrl(url: []const u8) ?[]const u8 {
    const trimmed = std.mem.trimEnd(u8, url, "/\r\n ");
    const marker = "/releases/tag/";
    const i = std.mem.lastIndexOf(u8, trimmed, marker) orelse return null;
    const tag = trimmed[i + marker.len ..];
    if (tag.len == 0 or std.mem.indexOfScalar(u8, tag, '/') != null) return null;
    return tag;
}

/// Runs `pb update` for the binary at `exe`. Exits 0 when updated or up to date, 1 when
/// it cannot update.
pub fn exec(arena: Allocator, io: Io, exe: []const u8, o: Options, out: *Writer, err: *Writer) !u8 {
    const target = targetName(builtin.os.tag, builtin.cpu.arch) orelse {
        try err.print("pb update: no release is built for {t}-{t}; build pb from source\n", .{ builtin.cpu.arch, builtin.os.tag });
        return 1;
    };
    if (std.mem.startsWith(u8, exe, "/nix/store/")) {
        try err.print("pb update: {s} comes from Nix; update it with Nix\n", .{exe});
        return 1;
    }

    var why: []const u8 = "";
    const tag = if (o.tag) |given|
        (if (std.mem.startsWith(u8, given, "v")) given else try std.fmt.allocPrint(arena, "v{s}", .{given}))
    else
        latestTag(arena, io, o, &why) orelse {
            try err.print("pb update: cannot find the latest release of {s}: {s}\n", .{ o.repo, why });
            return 1;
        };

    if (o.tag == null) {
        const latest = Version.parse(tag);
        const current = Version.parse(current_version);
        if (latest != null and current != null) switch (current.?.order(latest.?)) {
            .eq => {
                try out.print("pb {s} is up to date\n", .{current_version});
                return 0;
            },
            .gt => {
                try out.print("this pb ({s}) is newer than the latest release ({s})\n", .{ current_version, tag });
                return 0;
            },
            .lt => {},
        };
    }
    if (o.check) {
        try out.print("{s} is available (this pb is {s}); run `pb update`\n", .{ tag, current_version });
        return 0;
    }

    const dir = std.fs.path.dirname(exe) orelse ".";
    const work = try std.fs.path.join(arena, &.{ dir, ".pb-update" });
    Io.Dir.cwd().deleteTree(io, work) catch {};
    Io.Dir.cwd().createDirPath(io, work) catch |e| {
        try err.print("pb update: cannot write to {s} ({t}); reinstall pb where you can write, or with install.sh\n", .{ dir, e });
        return 1;
    };
    defer Io.Dir.cwd().deleteTree(io, work) catch {};

    const url = try std.fmt.allocPrint(arena, "{s}/{s}/releases/download/{s}/pb-{s}.tar.gz", .{ o.base_url, o.repo, tag, target });
    const archive = try std.fs.path.join(arena, &.{ work, "pb.tar.gz" });
    try out.print("downloading {s}\n", .{url});
    try out.flush();
    if (run(arena, io, &.{ "curl", "-fsSL", "--connect-timeout", "15", "-o", archive, url })) |msg| {
        try err.print("pb update: cannot download {s}: {s}\n", .{ url, msg });
        return 1;
    }
    if (run(arena, io, &.{ "tar", "-xzf", archive, "-C", work })) |msg| {
        try err.print("pb update: cannot unpack {s}: {s}\n", .{ url, msg });
        return 1;
    }
    const fresh = try std.fs.path.join(arena, &.{ work, "pb" });
    // Every release answers `--help`: proof that it runs on this machine before it
    // replaces the binary that does.
    if (run(arena, io, &.{ fresh, "--help" })) |msg| {
        try err.print("pb update: the downloaded pb does not run here: {s}\n", .{msg});
        return 1;
    }
    Io.Dir.renameAbsolute(fresh, exe, io) catch |e| {
        try err.print("pb update: cannot replace {s}: {t}\n", .{ exe, e });
        return 1;
    };

    try out.print(
        \\updated {s}: {s} -> {s}
        \\Running servers keep {s} until they restart: run `pb server stop`, then `pb`.
        \\
    , .{ exe, current_version, tag, current_version });
    return 0;
}

/// Runs `argv`. Null when it exits 0; otherwise why not (its stderr, when it printed one),
/// in `arena`.
fn run(arena: Allocator, io: Io, argv: []const []const u8) ?[]const u8 {
    return runOutput(arena, io, argv, null);
}

/// `run`, keeping its standard output in `stdout`.
fn runOutput(arena: Allocator, io: Io, argv: []const []const u8, stdout: ?*[]const u8) ?[]const u8 {
    const res = std.process.run(arena, io, .{
        .argv = argv,
        .stdout_limit = .limited(1 << 20),
        .stderr_limit = .limited(64 << 10),
    }) catch |e| return std.fmt.allocPrint(arena, "cannot run {s}: {t}", .{ argv[0], e }) catch "out of memory";
    if (stdout) |o| o.* = res.stdout;
    if (res.term == .exited and res.term.exited == 0) return null;
    const msg = std.mem.trim(u8, res.stderr, " \r\n");
    return if (msg.len > 0) msg else std.fmt.allocPrint(arena, "{s} failed", .{argv[0]}) catch "out of memory";
}

/// The latest release's tag, from where `/releases/latest` redirects (no API request), or
/// why there is none.
fn latestTag(arena: Allocator, io: Io, o: Options, why: *[]const u8) ?[]const u8 {
    const url = std.fmt.allocPrint(arena, "{s}/{s}/releases/latest", .{ o.base_url, o.repo }) catch return null;
    var effective: []const u8 = "";
    if (runOutput(arena, io, &.{ "curl", "-fsSL", "--connect-timeout", "15", "-o", "/dev/null", "-w", "%{url_effective}", url }, &effective)) |msg| {
        why.* = msg;
        return null;
    }
    return tagFromUrl(effective) orelse {
        why.* = "it has no release";
        return null;
    };
}

const t = std.testing;

test "arguments" {
    var why: []const u8 = "";
    try t.expectEqual(null, try parseArgs(&.{"--help"}, &why));
    const latest = (try parseArgs(&.{}, &why)).?;
    try t.expectEqual(null, latest.tag);
    try t.expect(!latest.check);
    const pinned = (try parseArgs(&.{ "--check", "v0.1.0" }, &why)).?;
    try t.expectEqualStrings("v0.1.0", pinned.tag.?);
    try t.expect(pinned.check);
    try t.expectError(error.InvalidArgs, parseArgs(&.{"--force"}, &why));
    try t.expectEqualStrings("--force", why);
    try t.expectError(error.InvalidArgs, parseArgs(&.{ "v1", "v2" }, &why));
}

test "release targets, tags and versions" {
    try t.expectEqualStrings("aarch64-macos", targetName(.macos, .aarch64).?);
    try t.expectEqualStrings("x86_64-linux", targetName(.linux, .x86_64).?);
    try t.expectEqualStrings("aarch64-linux", targetName(.linux, .aarch64).?);
    try t.expectEqual(null, targetName(.macos, .x86_64));
    try t.expectEqual(null, targetName(.windows, .x86_64));

    try t.expectEqualStrings("v0.2.0", tagFromUrl("https://github.com/o/r/releases/tag/v0.2.0\n").?);
    try t.expectEqual(null, tagFromUrl("https://github.com/o/r/releases"));

    const v = Version.parse("v0.2.10-dev").?;
    try t.expectEqual(Version{ .major = 0, .minor = 2, .patch = 10 }, v);
    try t.expectEqual(std.math.Order.lt, Version.parse("0.2.9").?.order(v));
    try t.expectEqual(std.math.Order.gt, Version.parse("1.0.0").?.order(v));
    try t.expectEqual(null, Version.parse("0.2"));
    try t.expectEqual(null, Version.parse("latest"));
}

test "update replaces the binary with a release's, and leaves it when the download fails" {
    if (targetName(builtin.os.tag, builtin.cpu.arch) == null) return error.SkipZigTest;
    const io = t.io;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    // A release tree as GitHub serves it, holding a `pb` script that answers `--help`.
    const target = targetName(builtin.os.tag, builtin.cpu.arch).?;
    const rel_dir = try std.fmt.allocPrint(arena, "{s}/releases/o/r/releases/download/v9.9.9", .{root});
    try Io.Dir.cwd().createDirPath(io, rel_dir);
    const stage = try std.fs.path.join(arena, &.{ root, "stage" });
    try Io.Dir.cwd().createDirPath(io, stage);
    try writeFile(io, try std.fs.path.join(arena, &.{ stage, "pb" }), "#!/bin/sh\necho new pb\n");
    try t.expectEqual(null, run(arena, io, &.{ "chmod", "755", try std.fs.path.join(arena, &.{ stage, "pb" }) }));
    try t.expectEqual(null, run(arena, io, &.{ "tar", "-czf", try std.fmt.allocPrint(arena, "{s}/pb-{s}.tar.gz", .{ rel_dir, target }), "-C", stage, "pb" }));

    const bin = try std.fs.path.join(arena, &.{ root, "bin" });
    try Io.Dir.cwd().createDirPath(io, bin);
    const exe = try std.fs.path.join(arena, &.{ bin, "pb" });
    try writeFile(io, exe, "old");

    var out: Writer.Allocating = .init(arena);
    var err: Writer.Allocating = .init(arena);
    const base_url = try std.fmt.allocPrint(arena, "file://{s}/releases", .{root});

    // A tag without a release fails and keeps the old binary.
    try t.expectEqual(@as(u8, 1), try exec(arena, io, exe, .{ .tag = "v0.0.1", .repo = "o/r", .base_url = base_url }, &out.writer, &err.writer));
    try t.expect(std.mem.indexOf(u8, err.written(), "cannot download") != null);
    try t.expectEqualStrings("old", try Io.Dir.cwd().readFileAlloc(io, exe, arena, .limited(1 << 10)));

    try t.expectEqual(@as(u8, 0), try exec(arena, io, exe, .{ .tag = "9.9.9", .repo = "o/r", .base_url = base_url }, &out.writer, &err.writer));
    try t.expectEqualStrings("#!/bin/sh\necho new pb\n", try Io.Dir.cwd().readFileAlloc(io, exe, arena, .limited(1 << 10)));
    try t.expect(std.mem.indexOf(u8, out.written(), "-> v9.9.9") != null);
    try t.expect(std.mem.indexOf(u8, out.written(), "pb server stop") != null);
    // The work directory is gone.
    try t.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, try std.fs.path.join(arena, &.{ bin, ".pb-update" }), .{}));
}

fn writeFile(io: Io, path: []const u8, data: []const u8) !void {
    const f = try Io.Dir.cwd().createFile(io, path, .{});
    defer f.close(io);
    try f.writeStreamingAll(io, data);
}
