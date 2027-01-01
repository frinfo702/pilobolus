//! What the `:` prompt can complete to: the command names `executeCommandPrompt` runs, each
//! with a line saying what it does.

const std = @import("std");
const Allocator = std.mem.Allocator;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const view = @import("../protocol/view.zig");

pub const Command = struct {
    name: []const u8,
    detail: []const u8,
};

/// The commands, most used first: completion keeps this order. Aliases (`x`, `bprev`, …) run
/// too but are not offered.
pub const commands = [_]Command{
    .{ .name = "write", .detail = "save the buffer, or save it as a path" },
    .{ .name = "quit", .detail = "close the view (! drops changes)" },
    .{ .name = "wq", .detail = "save and close the view" },
    .{ .name = "edit", .detail = "open a file (:e! reverts the buffer)" },
    .{ .name = "files", .detail = "pick a file in the workspace" },
    .{ .name = "buffer", .detail = "switch to a buffer, or pick one" },
    .{ .name = "buffers", .detail = "pick an open buffer" },
    .{ .name = "bnext", .detail = "next buffer" },
    .{ .name = "bprevious", .detail = "previous buffer" },
    .{ .name = "bdelete", .detail = "close the buffer (! drops changes)" },
    .{ .name = "wall", .detail = "save every buffer" },
    .{ .name = "wqall", .detail = "save every buffer and quit" },
    .{ .name = "qall", .detail = "quit (! drops changes)" },
    .{ .name = "output", .detail = "show *capture*" },
    .{ .name = "ext", .detail = "undo or redo an outside write" },
    .{ .name = "dialect", .detail = "switch keys: helix, vim, kakoune or emacs" },
    .{ .name = "theme", .detail = "switch theme: light, dark, system or a preset" },
    .{ .name = "icons", .detail = "switch the icon theme" },
    .{ .name = "format", .detail = "format the buffer with its language server" },
    .{ .name = "reload", .detail = "reload init.lua" },
    .{ .name = "row-down", .detail = "move down a row as long lines wrap (gj)" },
    .{ .name = "row-up", .detail = "move up a row as long lines wrap (gk)" },
};

pub const Builtin = enum {
    write,
    wq,
    quit,
    qall,
    wall,
    wqall,
    edit,
    buffer,
    buffers,
    files,
    bnext,
    bprev,
    bdelete,
    dialect,
    theme,
    icons,
    format,
    reload,
    output,
    ext,
    row_down,
    row_up,
};

pub const ResolvedBuiltin = struct {
    kind: Builtin,
    bang: bool,
};

const BuiltinEntry = struct {
    name: []const u8,
    kind: Builtin,
    allows_bang: bool = false,
};

/// Single source of truth for built-in command names and aliases, shared by
/// `Server.executeCommandPrompt` and `isBuiltin`.
const builtin_table = [_]BuiltinEntry{
    .{ .name = "w", .kind = .write },
    .{ .name = "write", .kind = .write },
    .{ .name = "wq", .kind = .wq },
    .{ .name = "x", .kind = .wq },
    .{ .name = "q", .kind = .quit, .allows_bang = true },
    .{ .name = "quit", .kind = .quit, .allows_bang = true },
    .{ .name = "qa", .kind = .qall, .allows_bang = true },
    .{ .name = "qall", .kind = .qall, .allows_bang = true },
    .{ .name = "quitall", .kind = .qall, .allows_bang = true },
    .{ .name = "wa", .kind = .wall },
    .{ .name = "wall", .kind = .wall },
    .{ .name = "wqa", .kind = .wqall },
    .{ .name = "wqall", .kind = .wqall },
    .{ .name = "xa", .kind = .wqall },
    .{ .name = "xall", .kind = .wqall },
    .{ .name = "e", .kind = .edit, .allows_bang = true },
    .{ .name = "edit", .kind = .edit, .allows_bang = true },
    .{ .name = "b", .kind = .buffer },
    .{ .name = "buffer", .kind = .buffer },
    .{ .name = "ls", .kind = .buffers },
    .{ .name = "buffers", .kind = .buffers },
    .{ .name = "files", .kind = .files },
    .{ .name = "bn", .kind = .bnext },
    .{ .name = "bnext", .kind = .bnext },
    .{ .name = "bp", .kind = .bprev },
    .{ .name = "bprev", .kind = .bprev },
    .{ .name = "bprevious", .kind = .bprev },
    .{ .name = "bN", .kind = .bprev },
    .{ .name = "bNext", .kind = .bprev },
    .{ .name = "bd", .kind = .bdelete, .allows_bang = true },
    .{ .name = "bdelete", .kind = .bdelete, .allows_bang = true },
    .{ .name = "dialect", .kind = .dialect },
    .{ .name = "theme", .kind = .theme },
    .{ .name = "icons", .kind = .icons },
    .{ .name = "icon-theme", .kind = .icons },
    .{ .name = "format", .kind = .format },
    .{ .name = "reload", .kind = .reload },
    .{ .name = "output", .kind = .output },
    .{ .name = "capture", .kind = .output },
    .{ .name = "ext", .kind = .ext },
    .{ .name = "row-down", .kind = .row_down },
    .{ .name = "row-up", .kind = .row_up },
};

/// Resolves a `:` command word (with optional trailing `!` where supported) to its
/// built-in dispatch entry, or `null` if it is not a built-in.
pub fn resolveBuiltin(cmd: []const u8) ?ResolvedBuiltin {
    const bang = std.mem.endsWith(u8, cmd, "!");
    const base = if (bang) cmd[0 .. cmd.len - 1] else cmd;
    for (builtin_table) |entry| {
        if (std.mem.eql(u8, entry.name, base)) {
            if (bang and !entry.allows_bang) return null;
            return .{ .kind = entry.kind, .bang = bang };
        }
    }
    return null;
}

/// Whether `name` is a built-in command or alias that plugins must not shadow.
pub fn isBuiltin(name: []const u8) bool {
    const base = if (std.mem.endsWith(u8, name, "!")) name[0 .. name.len - 1] else name;
    for (builtin_table) |entry| {
        if (std.mem.eql(u8, entry.name, base)) return true;
    }
    return false;
}

/// The command `word` is likely a typo of, for "unknown command": the closest name or alias
/// one or two edits away (one for short words), or null. Words under 3 letters guess nothing.
/// A trailing `!` is not counted and only names that take one are offered; the caller puts
/// it back on the suggestion.
pub fn suggest(word: []const u8, extra: []const Command) ?[]const u8 {
    const bang = std.mem.endsWith(u8, word, "!");
    const base = if (bang) word[0 .. word.len - 1] else word;
    if (base.len < 3 or base.len > 32) return null;
    const max: usize = if (base.len < 5) 1 else 2;
    var best: ?[]const u8 = null;
    var best_d: usize = max + 1;
    if (!bang) for (commands) |c| consider(base, c.name, &best, &best_d);
    for (builtin_table) |e| {
        if (!bang or e.allows_bang) consider(base, e.name, &best, &best_d);
    }
    if (!bang) for (extra) |c| consider(base, c.name, &best, &best_d);
    return best;
}

/// Whether `cmd` is a built-in that does not take the `!` it ends with (`:write!`).
pub fn refusesBang(cmd: []const u8) bool {
    if (!std.mem.endsWith(u8, cmd, "!")) return false;
    const base = cmd[0 .. cmd.len - 1];
    for (builtin_table) |entry| {
        if (std.mem.eql(u8, entry.name, base)) return !entry.allows_bang;
    }
    return false;
}

fn consider(word: []const u8, name: []const u8, best: *?[]const u8, best_d: *usize) void {
    if (name.len > 32) return;
    const d = editDistance(word, name);
    if (d < best_d.*) {
        best.* = name;
        best_d.* = d;
    }
}

/// Levenshtein distance of two strings of at most 32 bytes.
fn editDistance(a: []const u8, b: []const u8) usize {
    var prev: [33]usize = undefined;
    var cur: [33]usize = undefined;
    for (0..b.len + 1) |j| prev[j] = j;
    for (a, 1..) |ca, i| {
        cur[0] = i;
        for (b, 1..) |cb, j| {
            const sub = prev[j - 1] + @intFromBool(ca != cb);
            cur[j] = @min(sub, @min(prev[j] + 1, cur[j - 1] + 1));
        }
        @memcpy(prev[0 .. b.len + 1], cur[0 .. b.len + 1]);
    }
    return prev[b.len];
}

/// The word `input` completes, or null when it is not a bare command name being typed: empty,
/// past the first word, or after a range.
pub fn stem(input: []const u8) ?[]const u8 {
    if (input.len == 0 or !std.ascii.isAlphabetic(input[0])) return null;
    for (input[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return null;
    }
    return input;
}

/// The commands whose names start with `word`, allocated in `arena`. One that is exactly
/// `word` and the only match offers nothing: there is nothing left to complete.
pub fn complete(arena: Allocator, word: []const u8) []const view.PickerItem {
    return completeWithExtra(arena, word, &.{});
}

/// Like `complete`, also offering dynamically registered commands (e.g. from plugins).
pub fn completeWithExtra(arena: Allocator, word: []const u8, extra: []const Command) []const view.PickerItem {
    var out: std.ArrayList(view.PickerItem) = .empty;
    for (commands) |c| {
        if (!std.mem.startsWith(u8, c.name, word)) continue;
        out.append(arena, .{ .label = c.name, .detail = c.detail }) catch oom();
    }
    for (extra) |c| {
        if (!std.mem.startsWith(u8, c.name, word)) continue;
        out.append(arena, .{ .label = c.name, .detail = c.detail }) catch oom();
    }
    if (out.items.len == 1 and std.mem.eql(u8, out.items[0].label, word)) return &.{};
    return out.items;
}

const testing = std.testing;

test "a prefix completes to the commands it starts, in table order" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const items = complete(arena.allocator(), "b");
    try testing.expectEqual(5, items.len);
    try testing.expectEqualStrings("buffer", items[0].label);
    try testing.expectEqualStrings("bdelete", items[4].label);
    try testing.expectEqual(0, complete(arena.allocator(), "files").len);
    try testing.expectEqual(0, complete(arena.allocator(), "zz").len);
}

test "only a bare first word is completed" {
    try testing.expectEqualStrings("bn", stem("bn").?);
    try testing.expectEqualStrings("zig-", stem("zig-").?);
    try testing.expectEqualStrings("zig-check", stem("zig-check").?);
    try testing.expectEqual(null, stem(""));
    try testing.expectEqual(null, stem("-flag"));
    try testing.expectEqual(null, stem("e src/"));
    try testing.expectEqual(null, stem("'<,'>s"));
    try testing.expectEqual(null, stem("q!"));
}

test "a typo suggests the closest command" {
    try testing.expectEqualStrings("write", suggest("wrte", &.{}).?);
    try testing.expectEqualStrings("bnext", suggest("bnxet", &.{}).?);
    try testing.expectEqualStrings("zig-check", suggest("zig-chek", &.{.{ .name = "zig-check", .detail = "" }}).?);
    try testing.expectEqual(null, suggest("ex", &.{}));
    try testing.expectEqual(null, suggest("nosuch", &.{}));
}

test "a trailing ! is not counted and only commands taking ! are suggested" {
    try testing.expectEqualStrings("quit", suggest("qut!", &.{}).?);
    try testing.expectEqualStrings("edit", suggest("edt!", &.{}).?);
    try testing.expectEqual(null, suggest("wrte!", &.{}));
    try testing.expect(refusesBang("write!"));
    try testing.expect(!refusesBang("quit!"));
    try testing.expect(!refusesBang("write"));
    try testing.expect(!refusesBang("nosuch!"));
}

test "every completion command resolves in builtin_table" {
    for (commands) |c| {
        try testing.expect(isBuiltin(c.name));
        try testing.expect(resolveBuiltin(c.name) != null);
    }
    try testing.expectEqual(Builtin.quit, resolveBuiltin("q!").?.kind);
    try testing.expect(resolveBuiltin("q!").?.bang);
    try testing.expectEqual(@as(?ResolvedBuiltin, null), resolveBuiltin("w!"));
    try testing.expect(isBuiltin("w!"));
    try testing.expect(isBuiltin("theme"));
    try testing.expectEqual(Builtin.theme, resolveBuiltin("theme").?.kind);
    try testing.expect(!isBuiltin("zig-check"));
}
