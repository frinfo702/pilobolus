//! The Helix keybinding dialect: object-then-verb, count prefixes, `g`/`m`/`f`/`t`
//! sub-states and modal insert sessions, compiled into `Command`s. Port of
//! `crates/editor_core/src/dialect/helix.rs`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const input = @import("../../protocol/input.zig");
const KeyEvent = input.KeyEvent;
const command = @import("../command.zig");
const Command = command.Command;
const Direction = command.Direction;
const Mode = command.Mode;
const MoveBehavior = command.MoveBehavior;
const TextObject = command.TextObject;
const TextObjectScope = command.TextObjectScope;
const common = @import("common.zig");
const plainChar = common.plainChar;

const PendingState = union(enum) {
    none,
    register,
    goto,
    match,
    text_object: TextObjectScope,
    find_char: struct { dir: Direction, inclusive: bool },
    replace_char,
    space,
    bracket: Direction,
};

/// Keystrokes to commands; it never sees the buffer.
pub const HelixDialect = struct {
    mode: Mode = .normal,
    count: ?u32 = null,
    register: ?u21 = null,
    pending: PendingState = .none,
    last_find: ?common.LastFindChar = null,

    fn takeCount(d: *HelixDialect) u32 {
        defer d.count = null;
        return @max(d.count orelse 1, 1);
    }

    fn takeRegister(d: *HelixDialect) u21 {
        defer d.register = null;
        return d.register orelse '"';
    }

    fn clearPrefixes(d: *HelixDialect) void {
        d.count = null;
        d.register = null;
        d.pending = .none;
    }

    fn moveBehavior(d: *const HelixDialect) MoveBehavior {
        return if (d.mode == .select) .extend else .move;
    }

    pub fn hasPendingInput(d: *const HelixDialect) bool {
        return d.pending != .none or d.count != null or d.register != null;
    }

    pub fn reset(d: *HelixDialect) void {
        d.mode = .normal;
        d.clearPrefixes();
    }

    /// Appends the commands `key` compiles to.
    pub fn onKey(d: *HelixDialect, gpa: Allocator, key: KeyEvent, out: *std.ArrayList(Command)) void {
        var e: common.Emitter = .{ .gpa = gpa, .out = out };
        if (d.mode == .insert) return d.onKeyInsert(key, &e);
        if (d.pending != .none) {
            const pending = d.pending;
            d.pending = .none;
            return d.onKeyPending(pending, key, &e);
        }

        // A count in normal and select modes ('0' only continues one).
        if (common.countDigit(key, d.count != null)) |digit| {
            d.count = (d.count orelse 0) *| 10 +| digit;
            return;
        }

        const behavior = d.moveBehavior();
        const alt = key.modifiers.alt;
        const ctrl = key.modifiers.ctrl;
        const ch: ?u21 = if (key.code == .char) key.code.char.cp else null;
        const plain = !alt and !ctrl;

        if (plain and ch != null) switch (ch.?) {
            // Prefixes and sub-states.
            '"' => return d.setPending(.register),
            'g' => return d.setPending(.goto),
            ' ' => return d.setPending(.space),
            '[' => return d.setPending(.{ .bracket = .backward }),
            ']' => return d.setPending(.{ .bracket = .forward }),
            'm' => return d.setPending(.match),
            'r' => return d.setPending(.replace_char),
            'f' => return d.setPending(.{ .find_char = .{ .dir = .forward, .inclusive = true } }),
            'F' => return d.setPending(.{ .find_char = .{ .dir = .backward, .inclusive = true } }),
            't' => return d.setPending(.{ .find_char = .{ .dir = .forward, .inclusive = false } }),
            'T' => return d.setPending(.{ .find_char = .{ .dir = .backward, .inclusive = false } }),
            else => {},
        };
        if (ctrl and !alt and ch == 'o') {
            d.clearPrefixes();
            return e.push(.{ .navigate = .jump_back });
        }
        if ((ctrl and !alt and ch == 'i') or (plain and key.code == .tab)) {
            d.clearPrefixes();
            return e.push(.{ .navigate = .jump_forward });
        }
        if (alt and !ctrl and ch == '.') {
            const count = d.takeCount();
            if (d.last_find) |last| e.push(.{ .select = .{ .find_char = .{ .ch = last.ch, .dir = last.dir, .inclusive = last.inclusive, .count = count, .behavior = behavior } } });
            return;
        }

        // Cursor motions.
        if (plain) {
            const motion: ?struct { Direction, bool } = switch (key.code) {
                .left => .{ .backward, false },
                .right => .{ .forward, false },
                .down => .{ .forward, true },
                .up => .{ .backward, true },
                .char => |c| switch (c.cp) {
                    'h' => .{ .backward, false },
                    'l' => .{ .forward, false },
                    'j' => .{ .forward, true },
                    'k' => .{ .backward, true },
                    else => null,
                },
                else => null,
            };
            if (motion) |m| {
                const count = d.takeCount();
                return e.push(.{ .select = if (m[1])
                    .{ .move_line = .{ .dir = m[0], .count = count, .behavior = behavior } }
                else
                    .{ .move_grapheme = .{ .dir = m[0], .count = count, .behavior = behavior } } });
            }
            switch (key.code) {
                .home => {
                    d.clearPrefixes();
                    return e.push(.{ .select = .{ .goto_line_start = .{ .behavior = behavior } } });
                },
                .end => {
                    d.clearPrefixes();
                    return e.push(.{ .select = .{ .goto_line_end = .{ .behavior = behavior } } });
                },
                else => {},
            }
        }
        // Pages: 20 lines; Ctrl-u/d: 10.
        const page: ?struct { Direction, u32 } = if (plain and key.code == .page_up)
            .{ .backward, 20 }
        else if (plain and key.code == .page_down)
            .{ .forward, 20 }
        else if (ctrl and !alt and ch == 'b')
            .{ .backward, 20 }
        else if (ctrl and !alt and ch == 'f')
            .{ .forward, 20 }
        else if (ctrl and !alt and ch == 'u')
            .{ .backward, 10 }
        else if (ctrl and !alt and ch == 'd')
            .{ .forward, 10 }
        else
            null;
        if (page) |p| {
            const count = d.takeCount() *| p[1];
            d.register = null;
            return e.push(.{ .select = .{ .move_line = .{ .dir = p[0], .count = count, .behavior = behavior } } });
        }

        if (alt and !ctrl and ch != null) switch (ch.?) {
            ';' => {
                d.clearPrefixes();
                return e.push(.{ .select = .flip_direction });
            },
            'C' => {
                const count = d.takeCount();
                return e.push(.{ .select = .{ .copy_selection_vertical = .{ .dir = .backward, .count = count } } });
            },
            's' => {
                d.clearPrefixes();
                return e.push(.{ .select = .split_selection_on_newlines });
            },
            'o' => {
                d.clearPrefixes();
                return e.push(.{ .select = .expand_syntax });
            },
            'i' => {
                d.clearPrefixes();
                return e.push(.{ .select = .shrink_syntax });
            },
            'c' => {
                d.clearPrefixes();
                d.mode = .insert;
                return e.pushAll(&.{ .{ .history = .begin_transaction }, .{ .set_mode = .insert }, .{ .edit = .{ .delete_selection = .{ .register = null } } } });
            },
            'd' => {
                d.clearPrefixes();
                e.push(.{ .edit = .{ .delete_selection = .{ .register = null } } });
                return d.leaveSelect(&e);
            },
            '`' => {
                d.clearPrefixes();
                return e.push(.{ .edit = .{ .switch_case = .{ .mode = .upper } } });
            },
            else => {},
        };

        if (plain and key.code == .escape) {
            d.clearPrefixes();
            if (d.mode == .select) {
                d.mode = .normal;
                return e.push(.{ .set_mode = .normal });
            }
            return e.push(.{ .select = .collapse_to_cursor });
        }

        if (plain and ch != null) switch (ch.?) {
            'n', 'N' => {
                const count = d.takeCount();
                d.register = null;
                return e.push(.{ .select = .{ .search_next = .{ .dir = if (ch == 'n') .forward else .backward, .count = count, .behavior = behavior } } });
            },
            // Searching and regex selections.
            '?', 's', 'S' => {
                d.clearPrefixes();
                return e.push(.{ .prompt = switch (ch.?) {
                    '?' => .search_backward,
                    's' => .select_regex,
                    else => .split_regex,
                } });
            },
            '*' => {
                d.clearPrefixes();
                return e.push(.{ .search_from_selection = .{ .word = false, .dir = .forward } });
            },
            // Word motions.
            'w', 'W', 'b', 'B' => {
                const count = d.takeCount();
                return e.push(.{ .select = .{ .move_word_start = .{
                    .dir = if (ch == 'w' or ch == 'W') .forward else .backward,
                    .kind = if (ch == 'W' or ch == 'B') .long_word else .word,
                    .count = count,
                    .behavior = behavior,
                } } });
            },
            'e', 'E' => {
                const count = d.takeCount();
                return e.push(.{ .select = .{ .move_word_end = .{ .dir = .forward, .kind = if (ch == 'E') .long_word else .word, .count = count, .behavior = behavior } } });
            },
            // Line and document selections.
            'x' => return e.push(.{ .select = .{ .select_line = .{ .count = d.takeCount() } } }),
            '%' => {
                d.clearPrefixes();
                return e.push(.{ .select = .select_all });
            },
            'G' => {
                const line_1_based = d.count;
                d.count = null;
                return e.push(.{ .select = .{ .goto_line = .{ .line_1_based = line_1_based, .behavior = behavior } } });
            },
            // Selections and multiple cursors.
            ';' => {
                d.clearPrefixes();
                return e.push(.{ .select = .collapse_to_cursor });
            },
            ',' => {
                d.clearPrefixes();
                return e.push(.{ .select = .keep_primary_only });
            },
            'C' => return e.push(.{ .select = .{ .copy_selection_vertical = .{ .dir = .forward, .count = d.takeCount() } } }),
            // Modes.
            'v' => {
                d.clearPrefixes();
                d.mode = if (d.mode == .normal) .select else .normal;
                return e.push(.{ .set_mode = d.mode });
            },
            // Insert mode: open the transaction, switch to insert, then place the point.
            'i', 'a', 'I', 'A', 'o', 'O' => {
                d.clearPrefixes();
                d.mode = .insert;
                const begin: Command = .{ .history = .begin_transaction };
                const insert: Command = .{ .set_mode = .insert };
                return switch (ch.?) {
                    'i' => e.pushAll(&.{ begin, insert, .{ .select = .place_point_at_start } }),
                    'a' => e.pushAll(&.{ begin, insert, .{ .select = .place_point_at_end } }),
                    'I' => e.pushAll(&.{ begin, .{ .select = .{ .goto_first_non_blank = .{ .behavior = .move } } }, insert, .{ .select = .place_point_at_start } }),
                    'A' => e.pushAll(&.{ begin, .{ .select = .{ .goto_line_end = .{ .behavior = .move } } }, insert, .{ .select = .place_point_at_end } }),
                    'o' => e.pushAll(&.{ begin, insert, .{ .edit = .{ .open_line = .{ .direction = .forward } } } }),
                    else => e.pushAll(&.{ begin, insert, .{ .edit = .{ .open_line = .{ .direction = .backward } } } }),
                };
            },
            'c' => {
                const reg = d.takeRegister();
                d.count = null;
                d.mode = .insert;
                return e.pushAll(&.{ .{ .history = .begin_transaction }, .{ .set_mode = .insert }, .{ .edit = .{ .delete_selection = .{ .register = reg } } } });
            },
            // Edits.
            'd' => {
                const reg = d.takeRegister();
                d.count = null;
                e.push(.{ .edit = .{ .delete_selection = .{ .register = reg } } });
                return d.leaveSelect(&e);
            },
            'y' => {
                const reg = d.takeRegister();
                d.count = null;
                e.push(.{ .edit = .{ .yank = .{ .register = reg } } });
                return d.leaveSelect(&e);
            },
            'p', 'P' => {
                const count = d.takeCount();
                const reg = d.takeRegister();
                return e.push(.{ .edit = .{ .paste = .{ .direction = if (ch == 'p') .forward else .backward, .register = reg, .count = count } } });
            },
            '>' => return e.push(.{ .edit = .{ .indent = .{ .count = d.takeCount(), .skip_empty = true } } }),
            '<' => return e.push(.{ .edit = .{ .outdent = .{ .count = d.takeCount() } } }),
            'J' => {
                d.clearPrefixes();
                return e.push(.{ .edit = .{ .join_lines = .{} } });
            },
            '~', '`' => {
                d.clearPrefixes();
                return e.push(.{ .edit = .{ .switch_case = .{ .mode = if (ch == '~') .toggle else .lower } } });
            },
            // History.
            'u', 'U' => {
                const count = d.takeCount();
                d.register = null;
                return e.push(.{ .history = if (ch == 'u') .{ .undo = .{ .actor = .human, .count = count } } else .{ .redo = .{ .actor = .human, .count = count } } });
            },
            else => {},
        };
        d.clearPrefixes();
    }

    fn setPending(d: *HelixDialect, pending: PendingState) void {
        d.pending = pending;
    }

    /// After an edit in select mode, back to normal mode.
    fn leaveSelect(d: *HelixDialect, e: *common.Emitter) void {
        if (d.mode == .select) {
            d.mode = .normal;
            e.push(.{ .set_mode = .normal });
        }
    }

    fn onKeyInsert(d: *HelixDialect, key: KeyEvent, e: *common.Emitter) void {
        switch (key.code) {
            .escape => {
                d.mode = .normal;
                d.clearPrefixes();
                e.pushAll(&.{ .{ .set_mode = .normal }, .{ .history = .commit_transaction } });
            },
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

    fn onKeyPending(d: *HelixDialect, pending: PendingState, key: KeyEvent, e: *common.Emitter) void {
        const behavior = d.moveBehavior();
        switch (pending) {
            .none => unreachable,
            .register => if (plainChar(key)) |ch| {
                d.register = ch;
            } else d.clearPrefixes(),
            .replace_char => {
                d.clearPrefixes();
                if (plainChar(key)) |ch| e.push(.{ .edit = .{ .replace_with_char = ch } });
            },
            .find_char => |f| if (plainChar(key)) |ch| {
                const count = d.takeCount();
                d.register = null;
                d.last_find = .{ .ch = ch, .dir = f.dir, .inclusive = f.inclusive };
                e.push(.{ .select = .{ .find_char = .{ .ch = ch, .dir = f.dir, .inclusive = f.inclusive, .count = count, .behavior = behavior } } });
            } else d.clearPrefixes(),
            .goto => {
                const explicit_count = d.count;
                d.count = null;
                d.register = null;
                const ch = plainChar(key) orelse return;
                switch (ch) {
                    'g' => e.push(.{ .select = .{ .goto_line = .{ .line_1_based = explicit_count orelse 1, .behavior = behavior } } }),
                    'e' => e.push(.{ .select = .{ .goto_document_end = .{ .behavior = behavior } } }),
                    'h' => e.push(.{ .select = .{ .goto_line_start = .{ .behavior = behavior } } }),
                    'l' => e.push(.{ .select = .{ .goto_line_end = .{ .behavior = behavior } } }),
                    's' => e.push(.{ .select = .{ .goto_first_non_blank = .{ .behavior = behavior } } }),
                    'd' => e.push(.{ .navigate = .definition }),
                    'y' => e.push(.{ .navigate = .type_definition }),
                    'i' => e.push(.{ .navigate = .implementation }),
                    'r' => e.push(.{ .navigate = .references }),
                    'f' => e.push(.{ .navigate = .file_at_cursor }),
                    else => {},
                }
            },
            .space => {
                d.clearPrefixes();
                switch (plainChar(key) orelse return) {
                    'b' => e.push(.{ .navigate = .buffers }),
                    // The system clipboard.
                    'y' => {
                        e.push(.{ .edit = .{ .yank = .{ .register = '+' } } });
                        d.leaveSelect(e);
                    },
                    'p', 'P' => e.push(.{ .edit = .{ .paste = .{ .direction = if (plainChar(key) == 'p') .forward else .backward, .register = '+', .count = 1 } } }),
                    'f' => e.push(.{ .navigate = .files }),
                    's' => e.push(.{ .navigate = .document_symbols }),
                    'S' => e.push(.{ .navigate = .workspace_symbols }),
                    '/' => e.push(.{ .navigate = .grep }),
                    'k' => e.push(.{ .navigate = .hover }),
                    else => {},
                }
            },
            .bracket => |dir| {
                d.clearPrefixes();
                if (plainChar(key) == 'p') e.push(.{ .navigate = if (dir == .backward) .prev_prompt else .next_prompt });
            },
            .match => switch (plainChar(key) orelse 0) {
                'm' => {
                    d.clearPrefixes();
                    e.push(.{ .select = .{ .goto_matching_bracket = .{ .behavior = behavior } } });
                },
                'i' => d.pending = .{ .text_object = .inside },
                'a' => d.pending = .{ .text_object = .around },
                else => d.clearPrefixes(),
            },
            .text_object => |scope| {
                d.clearPrefixes();
                if (plainChar(key)) |ch| {
                    if (parseTextObject(ch)) |object| e.push(.{ .select = .{ .text_object = .{ .object = object, .scope = scope } } });
                }
            },
        }
    }
};

fn parseTextObject(ch: u21) ?TextObject {
    return switch (ch) {
        'w' => .{ .word = .word },
        'W' => .{ .word = .long_word },
        'p' => .paragraph,
        'f' => .{ .syntax = .function },
        'a' => .{ .syntax = .parameter },
        'b' => .{ .syntax = .block },
        't' => .{ .syntax = .type },
        'c' => .{ .syntax = .comment },
        's' => .{ .syntax = .statement },
        '(', ')' => common.pair('(', ')'),
        '[', ']' => common.pair('[', ']'),
        '{', '}' => common.pair('{', '}'),
        '<', '>' => common.pair('<', '>'),
        '"' => common.pair('"', '"'),
        '\'' => common.pair('\'', '\''),
        '`' => common.pair('`', '`'),
        else => null,
    };
}
