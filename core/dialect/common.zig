//! What the dialects share: reading keys and emitting commands.

const std = @import("std");
const Allocator = std.mem.Allocator;
const oom = @import("../../sum_tree/sum_tree.zig").oom;
const KeyEvent = @import("../../protocol/input.zig").KeyEvent;
const command = @import("../command.zig");
const Command = command.Command;

/// Appends commands to the caller's list.
pub const Emitter = struct {
    gpa: Allocator,
    out: *std.ArrayList(Command),

    pub fn push(e: *Emitter, c: Command) void {
        e.out.append(e.gpa, c) catch oom();
    }

    pub fn pushAll(e: *Emitter, cs: []const Command) void {
        e.out.appendSlice(e.gpa, cs) catch oom();
    }
};

/// The character of a key without Ctrl or Alt (Shift is part of the character); chords
/// abort pending states.
pub fn plainChar(key: KeyEvent) ?u21 {
    return switch (key.code) {
        .char => |c| if (!key.modifiers.ctrl and !key.modifiers.alt) c.cp else null,
        else => null,
    };
}

/// The digit a key adds to a count: '1' to '9', or '0' when a count is already being typed.
pub fn countDigit(key: KeyEvent, has_count: bool) ?u32 {
    const ch = plainChar(key) orelse return null;
    if (ch < '0' or ch > '9' or (ch == '0' and !has_count)) return null;
    return @intCast(ch - '0');
}

/// What Helix and Kakoune do with a key in insert mode, other than Escape.
pub fn insertKey(key: KeyEvent, e: *Emitter) void {
    switch (key.code) {
        .enter => e.push(.{ .edit = .insert_newline }),
        .backspace => e.push(.{ .edit = .{ .delete_backward = .{ .count = 1 } } }),
        .delete => e.push(.{ .edit = .{ .delete_forward = .{ .count = 1 } } }),
        .tab => e.push(.{ .edit = .insert_tab }),
        .left => e.push(.{ .select = .{ .move_grapheme = .{ .dir = .backward, .count = 1, .behavior = .move } } }),
        .right => e.push(.{ .select = .{ .move_grapheme = .{ .dir = .forward, .count = 1, .behavior = .move } } }),
        .up => e.push(.{ .select = .{ .move_line = .{ .dir = .backward, .count = 1, .behavior = .move } } }),
        .down => e.push(.{ .select = .{ .move_line = .{ .dir = .forward, .count = 1, .behavior = .move } } }),
        .home => e.push(.{ .select = .{ .goto_line_start = .{ .behavior = .move } } }),
        .end => e.push(.{ .select = .{ .goto_line_end = .{ .behavior = .move } } }),
        .char => |c| if (!key.modifiers.ctrl and !key.modifiers.alt) e.push(.{ .edit = .{ .insert_char = c.cp } }),
        else => {},
    }
}

pub const LastFindChar = struct { ch: u21, dir: command.Direction, inclusive: bool };

pub fn pair(open: u21, close: u21) command.TextObject {
    return .{ .surrounding_pair = .{ .open = open, .close = close } };
}

/// What a menu entry does. Each dialect carries it out its own way: Helix acts on the
/// selection, Vim treats the clipboard entries as `"+` before `y`, `p` and `P`.
pub const MenuAction = union(enum) {
    navigate: command.NavCommand,
    /// Yank into the system clipboard (`+`).
    clipboard_yank,
    /// Paste the system clipboard after (`forward`) or before the cursor.
    clipboard_paste: command.Direction,
};

pub const MenuEntry = struct {
    key: u21,
    /// What the key does, as the key hints show it.
    label: []const u8,
    action: MenuAction,
};

/// A sub-state that waits for one key from a fixed list, which the key hints can show.
pub const Menu = struct {
    entries: []const MenuEntry,

    pub fn find(m: Menu, key: KeyEvent) ?MenuAction {
        const ch = plainChar(key) orelse return null;
        for (m.entries) |entry| if (entry.key == ch) return entry.action;
        return null;
    }
};

/// The `space` (leader) menu, the same in every dialect.
pub const space_menu: Menu = .{ .entries = &.{
    .{ .key = 'f', .label = "file picker", .action = .{ .navigate = .files } },
    .{ .key = 'b', .label = "buffer picker", .action = .{ .navigate = .buffers } },
    .{ .key = 's', .label = "document symbols", .action = .{ .navigate = .document_symbols } },
    .{ .key = 'S', .label = "workspace symbols", .action = .{ .navigate = .workspace_symbols } },
    .{ .key = '/', .label = "global search", .action = .{ .navigate = .grep } },
    .{ .key = 'k', .label = "hover", .action = .{ .navigate = .hover } },
    .{ .key = 'y', .label = "yank to clipboard", .action = .clipboard_yank },
    .{ .key = 'p', .label = "paste clipboard after", .action = .{ .clipboard_paste = .forward } },
    .{ .key = 'P', .label = "paste clipboard before", .action = .{ .clipboard_paste = .backward } },
} };
