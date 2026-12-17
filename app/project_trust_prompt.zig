//! Asking on the terminal whether to trust the workspace's project config
//! (`.pilobolus/init.lua`). The server never asks, having no terminal: it applies only what
//! the user trusted here (`server/project_trust.zig`). `pb` reviews before it reaches the
//! server, while the terminal is still in cooked mode.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const config = @import("../server/config.zig");
const trust = @import("../server/project_trust.zig");

pub const Outcome = enum {
    /// Nothing to ask: no project config, `project_config` off, or already decided on.
    nothing,
    trusted,
    denied,
    /// Input ended before an answer; nothing was recorded.
    skipped,
};

/// Loads the config as the server will (`config.load`) and, when the workspace's project
/// config is on but unreviewed or changed, shows the question on `out`, reads the answer
/// from `in`, and records it under the state directory. A trusted project config that cannot
/// be applied is reported on `out` too, since the server only logs it. A broken user config
/// is left for the server to report.
pub fn review(
    gpa: Allocator,
    io: Io,
    config_arg: ?[]const u8,
    env: *const std.process.Environ.Map,
    root: []const u8,
    in: *Io.Reader,
    out: *Io.Writer,
) !Outcome {
    var why: []const u8 = "";
    var loaded = config.load(gpa, io, config_arg, env, root, &why) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Config => {
            gpa.free(why);
            return .nothing;
        },
    };
    defer loaded.deinit(gpa);
    const project = &loaded.project;
    const path = project.path orelse return .nothing;
    switch (project.status) {
        .none, .disabled, .applied, .denied => return .nothing,
        .failed => {
            try out.print("pb: ignoring {f}: {f}\n", .{ trust.printable(path), trust.printable(project.err orelse "failed") });
            try out.flush();
            return .nothing;
        },
        .no_state_dir => {
            try out.print("pb: ignoring {f}: set HOME or XDG_STATE_HOME so pb can record whether you trust it\n", .{trust.printable(path)});
            try out.flush();
            return .nothing;
        },
        .untrusted, .changed => {},
    }

    // What is shown, and so trusted, is what is read here; if the file changes before the
    // server reads it, its digest no longer matches and it is asked about again.
    const source = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(16 << 20)) catch |e| {
        try out.print("pb: cannot read {f}: {t}\n", .{ trust.printable(path), e });
        try out.flush();
        return .nothing;
    };
    defer gpa.free(source);
    const digest = trust.digest(source);
    const state_dir = (try trust.stateDir(gpa, env)).?;
    defer gpa.free(state_dir);

    try out.print(
        \\pb: this workspace has a project config: {f}
        \\    {s}
        \\    Once trusted, it is merged over your config whenever pb runs here. It can change any
        \\    setting, including the commands pb starts as language servers.
        \\
    , .{ trust.printable(path), if (project.status == .changed)
        "It changed since you last reviewed it."
    else
        "You have not reviewed it yet." });
    const decision: trust.Decision = while (true) {
        try out.writeAll("Trust it? [y]es, [n]o, [v]iew: ");
        try out.flush();
        const line = in.takeDelimiter('\n') catch |e| switch (e) {
            error.StreamTooLong => {
                // Drop the rest of an overlong line and ask again.
                _ = in.discardDelimiterInclusive('\n') catch return .skipped;
                continue;
            },
            error.ReadFailed => return .skipped,
        } orelse {
            try out.writeAll("\n");
            try out.flush();
            return .skipped;
        };
        const answer = std.mem.trim(u8, line, " \t\r");
        if (eqlAny(answer, &.{ "y", "Y", "yes", "Yes", "YES" })) break .trusted;
        if (eqlAny(answer, &.{ "n", "N", "no", "No", "NO", "" })) break .denied;
        if (eqlAny(answer, &.{ "v", "V", "view", "View" })) {
            // The file is not trusted yet: control characters are shown, not sent.
            try out.print("----- {f} -----\n", .{trust.printable(path)});
            try out.print("{f}", .{trust.printableText(source)});
            if (source.len > 0 and source[source.len - 1] != '\n') try out.writeAll("\n");
            try out.writeAll("-----\n");
        }
    };

    trust.record(gpa, io, state_dir, path, &digest, decision) catch |e| {
        try out.print("pb: cannot record the decision under {f}: {t}\n", .{ trust.printable(state_dir), e });
        try out.flush();
        return if (decision == .trusted) .skipped else .denied;
    };
    if (decision == .denied) {
        try out.print("pb: not using {f}; you will be asked again if it changes\n", .{trust.printable(path)});
        try out.flush();
        return .denied;
    }

    // Report now what would otherwise only reach the server log.
    var check = config.load(gpa, io, config_arg, env, root, &why) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Config => {
            gpa.free(why);
            return .trusted;
        },
    };
    defer check.deinit(gpa);
    if (check.project.status == .failed) {
        try out.print("pb: trusted, but it cannot be applied: {f}\n", .{trust.printable(check.project.err orelse "failed")});
    }
    try out.flush();
    return .trusted;
}

fn eqlAny(s: []const u8, options: []const []const u8) bool {
    for (options) |o| {
        if (std.mem.eql(u8, s, o)) return true;
    }
    return false;
}

const t = std.testing;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    base: [:0]u8,
    root: []u8,
    user_config: []u8,
    env: std.process.Environ.Map,

    fn init(user_config: []const u8, project_config: ?[]const u8) !Fixture {
        var tmp = t.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(t.io, "ws/.pilobolus");
        try tmp.dir.createDirPath(t.io, "home");
        try tmp.dir.writeFile(t.io, .{ .sub_path = "user.lua", .data = user_config });
        if (project_config) |p| try tmp.dir.writeFile(t.io, .{ .sub_path = "ws/.pilobolus/init.lua", .data = p });
        const base = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
        errdefer t.allocator.free(base);
        var env: std.process.Environ.Map = .init(t.allocator);
        errdefer env.deinit();
        const home = try std.fs.path.join(t.allocator, &.{ base, "home" });
        defer t.allocator.free(home);
        try env.put("HOME", home);
        return .{
            .tmp = tmp,
            .base = base,
            .root = try std.fs.path.join(t.allocator, &.{ base, "ws" }),
            .user_config = try std.fs.path.join(t.allocator, &.{ base, "user.lua" }),
            .env = env,
        };
    }

    fn deinit(f: *Fixture) void {
        f.env.deinit();
        t.allocator.free(f.user_config);
        t.allocator.free(f.root);
        t.allocator.free(f.base);
        f.tmp.cleanup();
    }

    /// Runs `review` with `input` typed; the output is in `out`.
    fn run(f: *Fixture, input: []const u8, out: *Io.Writer.Allocating) !Outcome {
        var in: Io.Reader = .fixed(input);
        return review(t.allocator, t.io, f.user_config, &f.env, f.root, &in, &out.writer);
    }

    fn load(f: *Fixture) !config.Loaded {
        var why: []const u8 = "";
        return config.load(t.allocator, t.io, f.user_config, &f.env, f.root, &why);
    }
};

test "a new project config is asked about once, and again after it changes" {
    var f = try Fixture.init("return { project_config = true, editor = { tab_width = 4 } }", "return { editor = { tab_width = 2 } }");
    defer f.deinit();

    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try t.expectEqual(Outcome.trusted, try f.run("v\ny\n", &out));
    try t.expect(std.mem.indexOf(u8, out.written(), "not reviewed it yet") != null);
    // `v` shows the file before asking again.
    try t.expect(std.mem.indexOf(u8, out.written(), "return { editor = { tab_width = 2 } }") != null);
    {
        var l = try f.load();
        defer l.deinit(t.allocator);
        try t.expectEqual(config.ProjectStatus.applied, l.project.status);
        try t.expectEqual(@as(u8, 2), l.config.tab_width);
    }
    // Decided: no question this time.
    out.clearRetainingCapacity();
    try t.expectEqual(Outcome.nothing, try f.run("", &out));
    try t.expectEqualStrings("", out.written());

    // Changed content is not applied until it is trusted again.
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "ws/.pilobolus/init.lua", .data = "return { editor = { tab_width = 8 } }" });
    {
        var l = try f.load();
        defer l.deinit(t.allocator);
        try t.expectEqual(config.ProjectStatus.changed, l.project.status);
        try t.expectEqual(@as(u8, 4), l.config.tab_width);
    }
    out.clearRetainingCapacity();
    try t.expectEqual(Outcome.denied, try f.run("maybe\nn\n", &out));
    try t.expect(std.mem.indexOf(u8, out.written(), "changed since you last reviewed it") != null);
    {
        var l = try f.load();
        defer l.deinit(t.allocator);
        try t.expectEqual(config.ProjectStatus.denied, l.project.status);
        try t.expectEqual(@as(u8, 4), l.config.tab_width);
    }
    // A declined config is not asked about again either.
    out.clearRetainingCapacity();
    try t.expectEqual(Outcome.nothing, try f.run("", &out));

    // The record lives in the state directory, under the config's path.
    const store_path = try std.fs.path.join(t.allocator, &.{ f.base, "home/.local/state/pilobolus", trust.file_name });
    defer t.allocator.free(store_path);
    const store = try Io.Dir.cwd().readFileAlloc(t.io, store_path, t.allocator, .unlimited);
    defer t.allocator.free(store);
    try t.expect(std.mem.indexOf(u8, store, "ws/.pilobolus/init.lua") != null);
}

test "viewing a project config shows its control characters instead of sending them" {
    var f = try Fixture.init("return { project_config = true }", "-- \x1b[2J\x1b]52;c;aGk=\x07\x1b]0;title\x07\r\nreturn {}\n");
    defer f.deinit();
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try t.expectEqual(Outcome.denied, try f.run("v\nn\n", &out));
    try t.expect(std.mem.indexOf(u8, out.written(), "-- \\x1b[2J\\x1b]52;c;aGk=\\x07\\x1b]0;title\\x07\\x0d\nreturn {}\n") != null);
    // Nothing that reached the terminal can start a sequence or rewrite a line.
    for (out.written()) |b| {
        try t.expect(b != 0x1b and b != 0x07 and b != '\r');
    }
}

test "nothing is asked unless the user config turns project configs on" {
    var f = try Fixture.init("return { editor = { tab_width = 4 } }", "return { editor = { tab_width = 2 } }");
    defer f.deinit();
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try t.expectEqual(Outcome.nothing, try f.run("y\n", &out));
    try t.expectEqualStrings("", out.written());
    var l = try f.load();
    defer l.deinit(t.allocator);
    try t.expectEqual(config.ProjectStatus.disabled, l.project.status);
    try t.expectEqual(@as(u8, 4), l.config.tab_width);
}

test "an unanswered question records nothing, and a broken trusted config is reported" {
    var f = try Fixture.init("return { project_config = true }", "return { editor = { tab_width = 'wide' } }");
    defer f.deinit();
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try t.expectEqual(Outcome.skipped, try f.run("", &out));
    {
        var l = try f.load();
        defer l.deinit(t.allocator);
        try t.expectEqual(config.ProjectStatus.untrusted, l.project.status);
    }
    out.clearRetainingCapacity();
    try t.expectEqual(Outcome.trusted, try f.run("yes\n", &out));
    try t.expect(std.mem.indexOf(u8, out.written(), "cannot be applied") != null);
    try t.expect(std.mem.indexOf(u8, out.written(), "tab_width") != null);
    // The user config still loads on its own.
    var l = try f.load();
    defer l.deinit(t.allocator);
    try t.expectEqual(config.ProjectStatus.failed, l.project.status);
    try t.expectEqual(@as(u8, 4), l.config.tab_width);
}
