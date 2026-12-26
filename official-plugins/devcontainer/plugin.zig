//! Dev containers: `:devcontainer` starts the workspace's dev container with the
//! `devcontainer` CLI, puts a Linux `pb` of the server's version in it, and moves the editor
//! there: the client stays in its terminal and reconnects (`editor.reconnect`) through
//! `docker exec -i … pb proxy` to a server running in the container.

const std = @import("std");
const Value = std.json.Value;
const container = @import("container.zig");
const Container = container.Container;
const parseUp = container.parseUp;
const containerPath = container.containerPath;

extern "pb" fn pb_host_call(op_ptr: u32, op_len: u32, req_ptr: u32, req_len: u32, out_ptr: u32, out_cap: u32) i32;
extern "pb" fn pb_host_take(out_ptr: u32, out_cap: u32) i32;

const gpa = std.heap.wasm_allocator;

/// Freed after every call; what outlives one is in `gpa`.
var call_arena: std.heap.ArenaAllocator = .init(gpa);

/// `plugins.devcontainer.settings`.
const Settings = struct {
    /// A Linux `pb` on this machine to copy in, every time, instead of the release.
    exe: []const u8 = "",
};
var settings: Settings = .{};

/// The first release with `pb proxy`; older ones cannot take the client.
const first_proxy_release: std.SemanticVersion = .{ .major = 0, .minor = 2, .patch = 11 };

/// Why the host refused the last call, for the status line.
var host_error: []const u8 = "";

/// The `:devcontainer` under way; its strings are in `gpa`.
const Job = struct {
    view_id: u64,
    /// The view's file on this machine, or "".
    path: []const u8,
    root: []const u8,
    version: []const u8,
    stage: enum { up, install },
    process_id: u64,
    /// The process's last line of output: `devcontainer up`'s result, or why a copy failed.
    last: []const u8 = "",
    container: ?Container = null,
    exe: []const u8 = "",
};
var job: ?Job = null;

export fn pb_abi_version() u32 {
    return 1;
}

export fn pb_alloc(len: u32) u32 {
    const b = gpa.alloc(u8, len) catch return 0;
    return @intFromPtr(b.ptr);
}

export fn pb_dealloc(ptr: u32, len: u32) void {
    gpa.free(@as([*]u8, @ptrFromInt(ptr))[0..len]);
}

export fn pb_init(ptr: u32, len: u32) u64 {
    defer {
        host_error = ""; // in the arena
        _ = call_arena.reset(.retain_capacity);
    }
    if (len > 0) {
        const json = @as([*]const u8, @ptrFromInt(ptr))[0..len];
        if (std.json.parseFromSliceLeaky(Settings, gpa, json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always })) |s| {
            settings = s;
        } else |_| {
            _ = host("ui.post_message", .{ .level = "warning", .text = "devcontainer: invalid settings; using the defaults" });
        }
    }
    _ = host("ui.register_command", .{ .name = "devcontainer", .detail = "reopen the editor in the workspace's dev container" });
    return 0;
}

export fn pb_handle(ptr: u32, len: u32) u64 {
    defer {
        host_error = ""; // in the arena
        _ = call_arena.reset(.retain_capacity);
    }
    const json = @as([*]const u8, @ptrFromInt(ptr))[0..len];
    const event = std.json.parseFromSliceLeaky(Value, call_arena.allocator(), json, .{}) catch return 0;
    const kind = text(event, "kind");
    if (std.mem.eql(u8, kind, "command") and std.mem.eql(u8, text(event, "name"), "devcontainer")) {
        start(number(event, "view_id")) catch |err| status(number(event, "view_id"), why(err));
    } else if (std.mem.eql(u8, kind, "process_output")) {
        const j = if (job) |*j| j else return 0;
        if (j.process_id != number(event, "process_id")) return 0;
        const line = std.mem.trim(u8, text(event, "data"), " \t\r\n");
        if (line.len == 0) return 0;
        const copy = gpa.dupe(u8, line) catch return 0;
        gpa.free(j.last);
        j.last = copy;
    } else if (std.mem.eql(u8, kind, "process_exit")) {
        const j = if (job) |*j| j else return 0;
        if (j.process_id != number(event, "process_id")) return 0;
        const view_id = j.view_id;
        advance(j) catch |err| {
            // The last line of output says why, if anything does.
            status(view_id, if ((err == error.CopyFailed or err == error.UpFailed) and j.last.len > 0)
                std.fmt.allocPrint(call_arena.allocator(), "{s}: {s}", .{ why(err), j.last }) catch why(err)
            else
                why(err));
            finish();
        };
    }
    return 0;
}

fn why(err: anyerror) []const u8 {
    return switch (err) {
        error.Busy => "devcontainer: already starting the dev container",
        error.NoDevcontainerCli => "devcontainer: cannot run `devcontainer`; install it with `npm install -g @devcontainers/cli`",
        error.UpFailed => "devcontainer: `devcontainer up` failed",
        error.NoHome => "devcontainer: cannot find the home directory of the container's user",
        error.NoRelease => "devcontainer: no pb release is built for this container's architecture; build one and set settings.exe",
        error.OldRelease => "devcontainer: this pb's release has no `pb proxy`; build a Linux pb and set settings.exe",
        error.NoView => "devcontainer: no active view",
        error.CopyFailed => "devcontainer: cannot put pb in the container",
        error.Docker => "devcontainer: a `docker exec` into the container failed",
        error.Reconnect => std.fmt.allocPrint(call_arena.allocator(), "devcontainer: the client cannot be moved to the container: {s}", .{host_error}) catch "devcontainer: the client cannot be moved to the container",
        error.Unsaved => "devcontainer: save the buffer first; its changes would stay behind on this machine",
        else => "devcontainer: out of memory",
    };
}

fn start(view_id: u64) !void {
    if (job != null) return error.Busy;
    const info = host("editor.get_server_info", .{}) orelse return error.Reconnect;
    const root = text(info, "workspace_root");
    const view = host("editor.get_active_view", .{ .view_id = view_id }) orelse return error.NoView;
    if (field(view, "dirty")) |d| if (d == .bool and d.bool) return error.Unsaved;
    const version = text(info, "version");
    if (settings.exe.len == 0) {
        const v = std.SemanticVersion.parse(version) catch return error.OldRelease;
        if (v.order(first_proxy_release) == .lt) return error.OldRelease;
    }
    const path = text(view, "path");
    const spawned = host("backend.spawn", .{
        .command = "devcontainer",
        .args = &[_][]const u8{ "up", "--workspace-folder", root },
    }) orelse return error.NoDevcontainerCli;
    job = .{
        .view_id = view_id,
        .path = try gpa.dupe(u8, path),
        .root = try gpa.dupe(u8, root),
        .version = try gpa.dupe(u8, version),
        .stage = .up,
        .process_id = number(spawned, "process_id"),
    };
    status(view_id, "devcontainer: starting the dev container…");
}

/// The next step once the job's process has exited.
fn advance(j: *Job) !void {
    const a = call_arena.allocator();
    switch (j.stage) {
        .up => {
            var c = try parseUp(a, j.last);
            c.home = try findHome(a, c);
            const local = settings.exe.len > 0;
            const exe = try std.fmt.allocPrint(a, "{s}/.cache/pilobolus/pb-{s}", .{ c.home, if (local) "dev" else j.version });
            j.container = .{
                .id = try gpa.dupe(u8, c.id),
                .user = try gpa.dupe(u8, c.user),
                .folder = try gpa.dupe(u8, c.folder),
                .home = try gpa.dupe(u8, c.home),
            };
            j.exe = try gpa.dupe(u8, exe);
            if (!local and try runs(a, c, exe, j.version)) return reconnect(j);
            try install(a, j);
        },
        .install => {
            // The copy's exit status does not reach us: the binary answering is the check.
            if (!try runs(a, j.container.?, j.exe, if (settings.exe.len > 0) null else j.version)) return error.CopyFailed;
            try reconnect(j);
        },
    }
}

/// `docker exec -i` as the container's user in the workspace folder, with its home once
/// known, running `cmd`.
fn dockerArgs(a: std.mem.Allocator, c: Container, cmd: []const []const u8) ![]const []const u8 {
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(a, &.{ "exec", "-i", "-u", c.user, "-w", c.folder });
    if (c.home.len > 0) try args.appendSlice(a, &.{ "-e", try std.fmt.allocPrint(a, "HOME={s}", .{c.home}) });
    try args.append(a, c.id);
    try args.appendSlice(a, cmd);
    return args.items;
}

/// Runs `cmd` in the container; its trimmed output, or null when it fails.
fn dockerExec(a: std.mem.Allocator, c: Container, cmd: []const []const u8) !?[]const u8 {
    const res = host("backend.exec", .{ .command = "docker", .args = try dockerArgs(a, c, cmd) }) orelse return error.Docker;
    const code = field(res, "exit_code") orelse return error.Docker;
    if (code != .integer or code.integer != 0) return null;
    return std.mem.trim(u8, text(res, "stdout"), " \t\r\n");
}

fn findHome(a: std.mem.Allocator, c: Container) ![]const u8 {
    const script =
        \\h=$(awk -F: -v u="$(id -u)" '$3 == u { print $6; exit }' /etc/passwd 2>/dev/null); echo "${h:-$HOME}"
    ;
    const home = (try dockerExec(a, c, &.{ "sh", "-c", script })) orelse return error.NoHome;
    if (!std.fs.path.isAbsolute(home)) return error.NoHome;
    return home;
}

/// Whether `exe` in the container runs and is a pb, of `version` when given. A truncated
/// or failed copy does not run.
fn runs(a: std.mem.Allocator, c: Container, exe: []const u8, version: ?[]const u8) !bool {
    const out = (try dockerExec(a, c, &.{ exe, "--version" })) orelse return false;
    const v = version orelse return std.mem.startsWith(u8, out, "pb ");
    return std.mem.eql(u8, out, try std.fmt.allocPrint(a, "pb {s}", .{v}));
}

/// Writes its stdin to `$1` in the container. The temporary file and `test -s` keep an
/// empty or failed `cat` from replacing what is there: keep them.
const receive_script =
    \\set -e; p="$1"; mkdir -p "${p%/*}"; cat > "$p.tmp"; test -s "$p.tmp"; chmod 755 "$p.tmp"; mv "$p.tmp" "$p"
;

/// Copies `settings.exe`, or this version's release for the container's architecture, to
/// `j.exe` in the container. Nothing is written on this machine: the download streams in.
fn install(a: std.mem.Allocator, j: *Job) !void {
    const c = j.container.?;
    // Or a failure here would show `devcontainer up`'s last line as its reason.
    gpa.free(j.last);
    j.last = "";
    // Or an old binary left there would pass for the copy when it fails.
    _ = (try dockerExec(a, c, &.{ "rm", "-f", j.exe })) orelse return error.CopyFailed;
    // `$1` is the source; the rest is `docker exec`'s.
    const source = if (settings.exe.len > 0) settings.exe else try releaseUrl(a, c, j.version);
    const feed = if (settings.exe.len > 0) "< \"$1\"" else "";
    const fetch = if (settings.exe.len > 0) "" else "curl -fsSL --connect-timeout 15 \"$1\" | tar -xzOf - pb | ";
    const script = try std.fmt.allocPrint(a,
        \\{{ {s}docker exec -i -u "$2" -w "$3" -e HOME="$4" "$5" sh -c '{s}' sh "$6" {s}; }} 2>&1
    , .{ fetch, receive_script, feed });
    const spawned = host("backend.spawn", .{
        .command = "sh",
        .args = &[_][]const u8{ "-c", script, "sh", source, c.user, c.folder, c.home, c.id, j.exe },
    }) orelse return error.CopyFailed;
    j.stage = .install;
    j.process_id = number(spawned, "process_id");
    status(j.view_id, "devcontainer: copying pb into the container…");
}

fn releaseUrl(a: std.mem.Allocator, c: Container, version: []const u8) ![]const u8 {
    const arch = (try dockerExec(a, c, &.{ "uname", "-m" })) orelse return error.Docker;
    const target = if (std.mem.eql(u8, arch, "x86_64"))
        "x86_64-linux"
    else if (std.mem.eql(u8, arch, "aarch64") or std.mem.eql(u8, arch, "arm64"))
        "aarch64-linux"
    else
        return error.NoRelease;
    return std.fmt.allocPrint(a, "https://github.com/frinfo702/pilobolus/releases/download/v{s}/pb-{s}.tar.gz", .{ version, target });
}

/// Moves the view's client to a server in the container, on the same file.
fn reconnect(j: *Job) !void {
    const a = call_arena.allocator();
    const c = j.container.?;
    const inside = containerPath(a, j.root, c.folder, j.path);
    const args = try dockerArgs(a, c, &.{ j.exe, "proxy" });
    _ = host("editor.reconnect", .{ .view_id = j.view_id, .command = "docker", .args = args, .path = inside }) orelse
        return error.Reconnect;
    finish();
}

fn finish() void {
    const j = job orelse return;
    gpa.free(j.path);
    gpa.free(j.root);
    gpa.free(j.version);
    gpa.free(j.last);
    gpa.free(j.exe);
    if (j.container) |c| for ([_][]const u8{ c.id, c.user, c.folder, c.home }) |s| gpa.free(s);
    job = null;
}

/// Calls the host; null when it refused.
fn host(op: []const u8, request: anytype) ?Value {
    host_error = ""; // only the last call's
    const a = call_arena.allocator();
    const json = std.json.Stringify.valueAlloc(a, request, .{}) catch return null;
    var out = a.alloc(u8, 16 * 1024) catch return null;
    var n = pb_host_call(@intFromPtr(op.ptr), @intCast(op.len), @intFromPtr(json.ptr), @intCast(json.len), @intFromPtr(out.ptr), @intCast(out.len));
    if (n <= -2) {
        out = a.alloc(u8, @intCast(-n)) catch return null;
        n = pb_host_take(@intFromPtr(out.ptr), @intCast(out.len));
    }
    if (n <= 0) return null;
    const answer = std.json.parseFromSliceLeaky(Value, a, out[0..@intCast(n)], .{}) catch return null;
    const ok = field(answer, "ok") orelse return null;
    if (ok == .bool and ok.bool) return answer;
    host_error = text(answer, "error");
    return null;
}

fn status(view_id: u64, message: []const u8) void {
    _ = host("ui.set_status", .{ .view_id = view_id, .text = message });
}

fn field(v: Value, name: []const u8) ?Value {
    return if (v == .object) v.object.get(name) else null;
}

fn text(v: Value, name: []const u8) []const u8 {
    const f = field(v, name) orelse return "";
    return if (f == .string) f.string else "";
}

fn number(v: Value, name: []const u8) u64 {
    const f = field(v, name) orelse return 0;
    return if (f == .integer) std.math.cast(u64, f.integer) orelse 0 else 0;
}
