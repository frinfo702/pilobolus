//! The startup scripts that add OSC 133 marks for `pb-zig shell`, and the private directory
//! they live in. Port of the same pieces of `crates/pilobolus/src/shell.rs`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const note = @import("note.zig").note;

const zsh_env =
    \\# pilobolus: OSC 133 marks for `pb shell`, then the user's own startup files.
    \\if [[ -n "${PB_ORIG_ZDOTDIR+x}" ]]; then ZDOTDIR="$PB_ORIG_ZDOTDIR"; unset PB_ORIG_ZDOTDIR; else unset ZDOTDIR; fi
    \\[[ -f "${ZDOTDIR:-$HOME}/.zshenv" ]] && builtin source "${ZDOTDIR:-$HOME}/.zshenv"
    \\_pb_precmd() {
    \\  local s=$?
    \\  builtin printf '\e]133;D;%s\a\e]7;file://%s%s\a\e]133;A\a' "$s" "$HOST" "${PWD// /%20}"
    \\  [[ $PS1 == *'133;B'* ]] || PS1="$PS1%{"$'\e]133;B\a'"%}"
    \\}
    \\_pb_preexec() { builtin printf '\e]133;C;cmdline=%s\a' "${1//[[:cntrl:]]/ }"; }
    \\autoload -Uz add-zsh-hook
    \\add-zsh-hook precmd _pb_precmd
    \\add-zsh-hook preexec _pb_preexec
    \\
;

const bash_rc =
    \\# pilobolus: the user's ~/.bashrc, then OSC 133 marks for `pb shell`.
    \\[ -f ~/.bashrc ] && . ~/.bashrc
    \\_pb_prompt() {
    \\  local s=$?
    \\  builtin printf '\e]133;D;%s\a\e]7;file://%s%s\a\e]133;A\a' "$s" "$HOSTNAME" "${PWD// /%20}"
    \\}
    \\PROMPT_COMMAND="_pb_prompt${PROMPT_COMMAND:+;$PROMPT_COMMAND}"
    \\case "$PS1" in *'133;B'*) ;; *) PS1="$PS1"'\[\e]133;B\a\]' ;; esac
    \\PS0='$(builtin printf "\e]133;C;cmdline=%s\a" "$(HISTTIMEFORMAT= builtin history 1 | sed "s/^ *[0-9]* *//")")'
    \\
;

/// A private directory for the integration scripts, removed when the shell exits.
pub const Scripts = struct {
    io: Io,
    dir: []const u8,
    file: []const u8,

    fn create(arena: Allocator, io: Io, runtime_dir: []const u8, name: []const u8, text: []const u8) !Scripts {
        const dir = try std.fmt.allocPrint(arena, "{s}/shell-{d}", .{ runtime_dir, std.c.getpid() });
        Io.Dir.createDirAbsolute(io, dir, .fromMode(0o700)) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        const file = try std.fs.path.join(arena, &.{ dir, name });
        const f = try Io.Dir.createFileAbsolute(io, file, .{ .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, text);
        return .{ .io = io, .dir = dir, .file = file };
    }

    pub fn remove(s: Scripts) void {
        // The shell may have written its own files here (zsh's compdump), so remove the
        // whole directory.
        Io.Dir.cwd().deleteTree(s.io, s.dir) catch {};
    }
};

pub const Command = struct {
    argv: []const [:0]const u8,
    scripts: ?Scripts = null,
};

/// The user's shell, with marks added when it is zsh or bash, and the scripts it reads.
pub fn command(arena: Allocator, io: Io, runtime_dir: []const u8, env: *const std.process.Environ.Map) !Command {
    const shell = env.get("SHELL") orelse "/bin/sh";
    const name = std.fs.path.basename(shell);
    const shell_z = try arena.dupeSentinel(u8, shell, 0);

    var argv: std.ArrayList([:0]const u8) = .empty;
    try argv.appendSlice(arena, &.{ "env", try assign(arena, "PB_SHELL", "1") });
    if (std.mem.eql(u8, name, "zsh")) {
        const scripts = try Scripts.create(arena, io, runtime_dir, ".zshenv", zsh_env);
        errdefer scripts.remove();
        try argv.append(arena, try assign(arena, "ZDOTDIR", scripts.dir));
        if (env.get("ZDOTDIR")) |orig| try argv.append(arena, try assign(arena, "PB_ORIG_ZDOTDIR", orig));
        try argv.append(arena, shell_z);
        return .{ .argv = try argv.toOwnedSlice(arena), .scripts = scripts };
    }
    if (std.mem.eql(u8, name, "bash")) {
        const scripts = try Scripts.create(arena, io, runtime_dir, "bashrc", bash_rc);
        errdefer scripts.remove();
        try argv.appendSlice(arena, &.{ shell_z, "--rcfile", try arena.dupeSentinel(u8, scripts.file, 0) });
        return .{ .argv = try argv.toOwnedSlice(arena), .scripts = scripts };
    }
    note("pb-zig: no shell integration for {s}; commands are recorded only if the shell emits OSC 133 marks\n", .{name});
    try argv.append(arena, shell_z);
    return .{ .argv = try argv.toOwnedSlice(arena) };
}

fn assign(arena: Allocator, key: []const u8, value: []const u8) ![:0]const u8 {
    return std.fmt.allocPrintSentinel(arena, "{s}={s}", .{ key, value }, 0);
}

test "zsh and bash get their scripts" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const cwd = try Io.Dir.cwd().realPathFileAlloc(io, ".", gpa);
    defer gpa.free(cwd);
    const rel = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/pb-shell-int-{d}", .{std.c.getpid()});
    defer gpa.free(rel);
    const dir = try std.fs.path.resolve(gpa, &.{ cwd, rel });
    defer gpa.free(dir);
    try Io.Dir.cwd().createDirPath(io, dir);
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    try env.put("SHELL", "/bin/zsh");
    const cmd = try command(arena_state.allocator(), io, dir, &env);
    defer if (cmd.scripts) |s| s.remove();
    try std.testing.expectEqualStrings("env", cmd.argv[0]);
    try std.testing.expect(std.mem.startsWith(u8, cmd.argv[2], "ZDOTDIR="));
    try std.testing.expectEqualStrings("/bin/zsh", cmd.argv[3]);

    try env.put("SHELL", "/bin/bash");
    const bash = try command(arena_state.allocator(), io, dir, &env);
    defer if (bash.scripts) |s| s.remove();
    try std.testing.expectEqualStrings("/bin/bash", bash.argv[2]);
    try std.testing.expectEqualStrings("--rcfile", bash.argv[3]);
}
