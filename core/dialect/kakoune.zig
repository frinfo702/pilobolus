//! The Kakoune keybinding dialect: selection-then-verb like Helix, but without a select
//! mode. Shifted motions extend, `alt` gives a key its WORD, reverse or keep variant.

const std = @import("std");
const Allocator = std.mem.Allocator;
const KeyEvent = @import("../../protocol/input.zig").KeyEvent;
const command = @import("../command.zig");
const Command = command.Command;
const Direction = command.Direction;
const Mode = command.Mode;
const MoveBehavior = command.MoveBehavior;
const TextObject = command.TextObject;
const TextObjectScope = command.TextObjectScope;
const common = @import("common.zig");
const Emitter = common.Emitter;
const plainChar = common.plainChar;

const PendingState = union(enum) {
    none,
    register,
    goto: MoveBehavior,
    text_object: TextObjectScope,
    find_char: struct { dir: Direction, inclusive: bool, behavior: MoveBehavior },
    replace_char,
    space,
};

/// Keystrokes to commands; it never sees the buffer.
pub const KakouneDialect = struct {
    /// Normal or insert; Kakoune has no select mode.
    mode: Mode = .normal,
    count: ?u32 = null,
    register: ?u21 = null,
    pending: PendingState = .none,
    /// The last `f`/`t`, for `<a-.>`.
    last_find: ?Command = null,

    pub fn hasPendingInput(d: *const KakouneDialect) bool {
        return d.pending != .none or d.count != null or d.register != null;
    }

    pub fn menu(d: *const KakouneDialect) ?common.Menu {
        return if (d.pending == .space) common.space_menu else null;
    }

    pub fn reset(d: *KakouneDialect) void {
        d.mode = .normal;
        d.clearPrefixes();
    }

    fn clearPrefixes(d: *KakouneDialect) void {
        d.count = null;
        d.register = null;
        d.pending = .none;
    }

    /// Appends the commands `key` compiles to.
    pub fn onKey(d: *KakouneDialect, gpa: Allocator, key: KeyEvent, out: *std.ArrayList(Command)) void {
        var e: Emitter = .{ .gpa = gpa, .out = out };
        if (d.mode == .insert) {
            if (key.code != .escape) return common.insertKey(key, &e);
            d.reset();
            return e.pushAll(&.{ .{ .set_mode = .normal }, .{ .history = .commit_transaction } });
        }
        if (d.pending != .none) {
            const pending = d.pending;
            d.pending = .none;
            return d.onKeyPending(pending, key, &e);
        }
        if (common.countDigit(key, d.count != null)) |digit| {
            d.count = (d.count orelse 0) *| 10 +| digit;
            return;
        }
        // These wait for another key, keeping the count and the register.
        if (plainChar(key)) |ch| if (pendingFor(ch)) |pending| {
            if (pending == .goto) if (d.count) |line| {
                d.clearPrefixes();
                return e.push(.{ .select = .{ .goto_line = .{ .line_1_based = line, .behavior = pending.goto } } });
            };
            d.pending = pending;
            return;
        };
        if (altChar(key)) |ch| if (altPendingFor(ch)) |pending| {
            d.pending = pending;
            return;
        };

        const count = @max(d.count orelse 1, 1);
        const register = d.register orelse '"';
        d.clearPrefixes();
        if (key.modifiers.ctrl) {
            if (!key.modifiers.alt and key.code == .char) onCtrl(key.code.char.cp, count, &e);
        } else if (key.modifiers.alt) {
            if (key.code == .char) d.onAlt(key.code.char.cp, count, &e);
        } else d.onPlain(key, count, register, &e);
    }

    fn pendingFor(ch: u21) ?PendingState {
        return switch (ch) {
            '"' => .register,
            'g' => .{ .goto = .move },
            'G' => .{ .goto = .extend },
            ' ' => .space,
            'r' => .replace_char,
            'f' => .{ .find_char = .{ .dir = .forward, .inclusive = true, .behavior = .move } },
            't' => .{ .find_char = .{ .dir = .forward, .inclusive = false, .behavior = .move } },
            'F' => .{ .find_char = .{ .dir = .forward, .inclusive = true, .behavior = .extend } },
            'T' => .{ .find_char = .{ .dir = .forward, .inclusive = false, .behavior = .extend } },
            else => null,
        };
    }

    fn altPendingFor(ch: u21) ?PendingState {
        return switch (ch) {
            'i' => .{ .text_object = .inside },
            'a' => .{ .text_object = .around },
            'f' => .{ .find_char = .{ .dir = .backward, .inclusive = true, .behavior = .move } },
            't' => .{ .find_char = .{ .dir = .backward, .inclusive = false, .behavior = .move } },
            'F' => .{ .find_char = .{ .dir = .backward, .inclusive = true, .behavior = .extend } },
            'T' => .{ .find_char = .{ .dir = .backward, .inclusive = false, .behavior = .extend } },
            else => null,
        };
    }

    fn onPlain(d: *KakouneDialect, key: KeyEvent, count: u32, register: u21, e: *Emitter) void {
        const ch = switch (key.code) {
            .left => return moveChar(e, .backward, count, .move),
            .right => return moveChar(e, .forward, count, .move),
            .up => return moveLine(e, .backward, count, .move),
            .down => return moveLine(e, .forward, count, .move),
            .page_up => return moveLine(e, .backward, count *| 20, .move),
            .page_down => return moveLine(e, .forward, count *| 20, .move),
            .home => return e.push(.{ .select = .{ .goto_line_start = .{ .behavior = .move } } }),
            .end => return e.push(.{ .select = .{ .goto_line_end = .{ .behavior = .move } } }),
            .tab => return e.push(.{ .navigate = .jump_forward }),
            .char => |c| c.cp,
            else => return,
        };
        switch (ch) {
            // Motions, extending when shifted.
            'h', 'H' => moveChar(e, .backward, count, extendIf(ch == 'H')),
            'l', 'L' => moveChar(e, .forward, count, extendIf(ch == 'L')),
            'j', 'J' => moveLine(e, .forward, count, extendIf(ch == 'J')),
            'k', 'K' => moveLine(e, .backward, count, extendIf(ch == 'K')),
            'w', 'W', 'b', 'B', 'e', 'E' => moveWord(e, ch, .word, count),
            'm' => selectTo(e, .{ .goto_matching_bracket = .{ .behavior = .extend } }),
            'M' => e.push(.{ .select = .{ .goto_matching_bracket = .{ .behavior = .extend } } }),
            // Selections.
            'x' => e.push(.{ .select = .ensure_linewise_selection }),
            '%' => e.push(.{ .select = .select_all }),
            ';' => e.push(.{ .select = .collapse_to_cursor }),
            ',' => e.push(.{ .select = .keep_primary_only }),
            'C' => e.push(.{ .select = .{ .copy_selection_vertical = .{ .dir = .forward, .count = count } } }),
            's' => e.push(.{ .prompt = .select_regex }),
            'S' => e.push(.{ .prompt = .split_regex }),
            'n' => e.push(.{ .select = .{ .search_toward = .{ .dir = .forward, .count = count, .behavior = .move } } }),
            '*' => e.push(.{ .search_from_selection = .{ .word = false, .dir = .forward } }),
            // Insert mode.
            'i' => d.insert(e, &.{ .{ .set_mode = .insert }, .{ .select = .place_point_at_start } }),
            'a' => d.insert(e, &.{ .{ .set_mode = .insert }, .{ .select = .place_point_at_end } }),
            'I' => d.insert(e, &.{ .{ .select = .{ .goto_first_non_blank = .{ .behavior = .move } } }, .{ .set_mode = .insert }, .{ .select = .place_point_at_start } }),
            'A' => d.insert(e, &.{ .{ .select = .{ .goto_line_end = .{ .behavior = .move } } }, .{ .set_mode = .insert }, .{ .select = .place_point_at_end } }),
            'o', 'O' => d.insert(e, &.{ .{ .set_mode = .insert }, .{ .edit = .{ .open_line = .{ .direction = if (ch == 'o') .forward else .backward } } } }),
            'c' => d.insert(e, &.{ .{ .set_mode = .insert }, .{ .edit = .{ .delete_selection = .{ .register = register } } } }),
            // Edits.
            'd' => e.push(.{ .edit = .{ .delete_selection = .{ .register = register } } }),
            'y' => e.push(.{ .edit = .{ .yank = .{ .register = register } } }),
            'p', 'P' => e.push(.{ .edit = .{ .paste = .{ .direction = if (ch == 'p') .forward else .backward, .register = register, .count = count } } }),
            'R' => e.pushAll(&.{
                .{ .history = .begin_transaction },
                .{ .edit = .{ .delete_selection = .{ .register = null } } },
                .{ .edit = .{ .paste = .{ .direction = .backward, .register = register, .count = 1 } } },
                .{ .history = .commit_transaction },
            }),
            '>' => e.push(.{ .edit = .{ .indent = .{ .count = count, .skip_empty = true } } }),
            '<' => e.push(.{ .edit = .{ .outdent = .{ .count = count } } }),
            '`', '~' => e.push(.{ .edit = .{ .switch_case = .{ .mode = if (ch == '`') .lower else .upper } } }),
            'u' => e.push(.{ .history = .{ .undo = .{ .actor = .human, .count = count } } }),
            'U' => e.push(.{ .history = .{ .redo = .{ .actor = .human, .count = count } } }),
            else => {},
        }
    }

    fn onAlt(d: *KakouneDialect, ch: u21, count: u32, e: *Emitter) void {
        switch (ch) {
            'w', 'W', 'b', 'B', 'e', 'E' => moveWord(e, ch, .long_word, count),
            'h' => selectTo(e, .{ .goto_line_start = .{ .behavior = .extend } }),
            'l' => selectTo(e, .{ .goto_line_end = .{ .behavior = .extend } }),
            'H' => e.push(.{ .select = .{ .goto_line_start = .{ .behavior = .extend } } }),
            'L' => e.push(.{ .select = .{ .goto_line_end = .{ .behavior = .extend } } }),
            '.' => if (d.last_find) |find| {
                if (find.select.find_char.behavior == .extend) e.push(find) else e.pushAll(&.{ .{ .select = .collapse_to_cursor }, asExtend(find) });
            },
            ';' => e.push(.{ .select = .flip_direction }),
            's' => e.push(.{ .select = .split_selection_on_newlines }),
            'C' => e.push(.{ .select = .{ .copy_selection_vertical = .{ .dir = .backward, .count = count } } }),
            '/' => e.push(.{ .prompt = .search_backward }),
            'n' => e.push(.{ .select = .{ .search_toward = .{ .dir = .backward, .count = count, .behavior = .move } } }),
            'd' => e.push(.{ .edit = .{ .delete_selection = .{ .register = null } } }),
            'c' => d.insert(e, &.{ .{ .set_mode = .insert }, .{ .edit = .{ .delete_selection = .{ .register = null } } } }),
            'j' => e.push(.{ .edit = .{ .join_lines = .{} } }),
            '`' => e.push(.{ .edit = .{ .switch_case = .{ .mode = .toggle } } }),
            else => {},
        }
    }

    fn onKeyPending(d: *KakouneDialect, pending: PendingState, key: KeyEvent, e: *Emitter) void {
        if (pending == .register) {
            if (plainChar(key)) |ch| d.register = ch else d.clearPrefixes();
            return;
        }
        const count = @max(d.count orelse 1, 1);
        d.clearPrefixes();
        switch (pending) {
            .none, .register => unreachable,
            .replace_char => if (plainChar(key)) |ch| e.push(.{ .edit = .{ .replace_with_char = ch } }),
            .find_char => |f| if (plainChar(key)) |ch| {
                const find: Command = .{ .select = .{ .find_char = .{ .ch = ch, .dir = f.dir, .inclusive = f.inclusive, .count = count, .behavior = f.behavior } } };
                d.last_find = find;
                if (f.behavior == .move) e.push(.{ .select = .collapse_to_cursor });
                e.push(asExtend(find));
            },
            .goto => |behavior| switch (plainChar(key) orelse return) {
                'g', 'k' => e.push(.{ .select = .{ .goto_line = .{ .line_1_based = 1, .behavior = behavior } } }),
                'j' => e.push(.{ .select = .{ .goto_line = .{ .line_1_based = null, .behavior = behavior } } }),
                'e' => e.push(.{ .select = .{ .goto_document_end = .{ .behavior = behavior } } }),
                'h' => e.push(.{ .select = .{ .goto_line_start = .{ .behavior = behavior } } }),
                'l' => e.push(.{ .select = .{ .goto_line_end = .{ .behavior = behavior } } }),
                'i' => e.push(.{ .select = .{ .goto_first_non_blank = .{ .behavior = behavior } } }),
                'f' => e.push(.{ .navigate = .file_at_cursor }),
                // As kakoune-lsp maps them.
                'd' => e.push(.{ .navigate = .definition }),
                'y' => e.push(.{ .navigate = .type_definition }),
                'r' => e.push(.{ .navigate = .references }),
                'I' => e.push(.{ .navigate = .implementation }),
                else => {},
            },
            .text_object => |scope| if (textObject(key)) |object| {
                e.push(.{ .select = .{ .text_object = .{ .object = object, .scope = scope } } });
            },
            .space => switch (common.space_menu.find(key) orelse return) {
                .navigate => |nav| e.push(.{ .navigate = nav }),
                .clipboard_yank => e.push(.{ .edit = .{ .yank = .{ .register = '+' } } }),
                .clipboard_paste => |dir| e.push(.{ .edit = .{ .paste = .{ .direction = dir, .register = '+', .count = 1 } } }),
            },
        }
    }

    /// Starts an insert session, one undo step until Escape.
    fn insert(d: *KakouneDialect, e: *Emitter, cmds: []const Command) void {
        d.mode = .insert;
        e.push(.{ .history = .begin_transaction });
        e.pushAll(cmds);
    }
};

fn onCtrl(ch: u21, count: u32, e: *Emitter) void {
    switch (ch) {
        'o' => e.push(.{ .navigate = .jump_back }),
        'i' => e.push(.{ .navigate = .jump_forward }),
        'b' => moveLine(e, .backward, count *| 20, .move),
        'f' => moveLine(e, .forward, count *| 20, .move),
        'u' => moveLine(e, .backward, count *| 10, .move),
        'd' => moveLine(e, .forward, count *| 10, .move),
        else => {},
    }
}

fn altChar(key: KeyEvent) ?u21 {
    return if (key.code == .char and key.modifiers.alt and !key.modifiers.ctrl) key.code.char.cp else null;
}

fn extendIf(extend: bool) MoveBehavior {
    return if (extend) .extend else .move;
}

fn moveChar(e: *Emitter, dir: Direction, count: u32, behavior: MoveBehavior) void {
    e.push(.{ .select = .{ .move_grapheme = .{ .dir = dir, .count = count, .behavior = behavior } } });
}

fn moveLine(e: *Emitter, dir: Direction, count: u32, behavior: MoveBehavior) void {
    e.push(.{ .select = .{ .move_line = .{ .dir = dir, .count = count, .behavior = behavior } } });
}

fn moveWord(e: *Emitter, ch: u21, kind: command.WordKind, count: u32) void {
    const behavior = extendIf(ch == 'W' or ch == 'B' or ch == 'E');
    e.push(.{ .select = switch (ch) {
        'e', 'E' => .{ .move_word_end = .{ .dir = .forward, .kind = kind, .count = count, .behavior = behavior } },
        else => .{ .move_word_start = .{ .dir = if (ch == 'b' or ch == 'B') .backward else .forward, .kind = kind, .count = count, .behavior = behavior } },
    } });
}

/// Selects from the cursor to where the extending `motion` goes.
fn selectTo(e: *Emitter, motion: command.SelectionTransform) void {
    e.pushAll(&.{ .{ .select = .collapse_to_cursor }, .{ .select = motion } });
}

fn asExtend(find: Command) Command {
    var c = find;
    c.select.find_char.behavior = .extend;
    return c;
}

fn textObject(key: KeyEvent) ?TextObject {
    if (altChar(key) == 'w') return .{ .word = .long_word };
    return switch (plainChar(key) orelse return null) {
        'w' => .{ .word = .word },
        'p' => .paragraph,
        'u' => .{ .syntax = .parameter },
        'f' => .{ .syntax = .function },
        't' => .{ .syntax = .type },
        'b', '(', ')' => common.pair('(', ')'),
        'B', '{', '}' => common.pair('{', '}'),
        'r', '[', ']' => common.pair('[', ']'),
        'a', '<', '>' => common.pair('<', '>'),
        'Q', '"' => common.pair('"', '"'),
        'q', '\'' => common.pair('\'', '\''),
        'g', '`' => common.pair('`', '`'),
        else => null,
    };
}
