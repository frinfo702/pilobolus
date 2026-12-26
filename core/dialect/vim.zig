//! The Vim keybinding dialect: verb-then-object sequences (operators `d`/`c`/`y`/`>`/`<`/
//! `g~`/`gu`/`gU`, `[count1]["reg][op][count2][motion|textobj]`), visual `v`/`V`, insert
//! sessions and `.` repeat, compiled into `Command`s. Port of
//! `crates/editor_core/src/dialect/vim.rs`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const oom = @import("../../sum_tree/sum_tree.zig").oom;
const KeyEvent = @import("../../protocol/input.zig").KeyEvent;
const command = @import("../command.zig");
const CaseMode = command.CaseMode;
const Command = command.Command;
const Direction = command.Direction;
const EditCommand = command.EditCommand;
const Mode = command.Mode;
const MoveBehavior = command.MoveBehavior;
const SelectionTransform = command.SelectionTransform;
const TextObject = command.TextObject;
const TextObjectScope = command.TextObjectScope;
const VimMotionOp = command.VimMotionOp;
const common = @import("common.zig");
const Emitter = common.Emitter;
const plainChar = common.plainChar;

const VimOperator = union(enum) {
    delete,
    change,
    yank,
    indent,
    outdent,
    case: CaseMode,

    fn motionOp(op: VimOperator) ?VimMotionOp {
        return switch (op) {
            .delete => .delete,
            .change => .change,
            .yank => .yank,
            else => null,
        };
    }

    /// The motion scope of a motion under this operator: its own, else delete's.
    fn motionScope(op: VimOperator) VimMotionOp {
        return op.motionOp() orelse .delete;
    }

    /// Whether `ch` repeated makes the operator linewise (`dd`, `g~~`, `gUU`, ...).
    fn doublesWith(op: VimOperator, ch: u21) bool {
        return switch (op) {
            .delete => ch == 'd',
            .change => ch == 'c',
            .yank => ch == 'y',
            .indent => ch == '>',
            .outdent => ch == '<',
            .case => |m| ch == @as(u21, switch (m) {
                .toggle => '~',
                .lower => 'u',
                .upper => 'U',
            }),
        };
    }

    fn toEdit(op: VimOperator, register: u21, linewise: bool) EditCommand {
        return switch (op) {
            .delete => if (linewise) .{ .delete_selection_linewise = .{ .register = register } } else .{ .delete_selection = .{ .register = register } },
            .change => if (linewise) .{ .change_selection_linewise = .{ .register = register } } else .{ .delete_selection = .{ .register = register } },
            .yank => if (linewise) .{ .yank_linewise = .{ .register = register } } else .{ .yank = .{ .register = register } },
            .indent => .{ .indent = .{ .count = 1, .skip_empty = true } },
            .outdent => .{ .outdent = .{ .count = 1 } },
            .case => |mode| .{ .switch_case = .{ .mode = mode } },
        };
    }

    /// Operators that leave the cursor at the start of what they covered.
    fn placesPointAtStart(op: VimOperator) bool {
        return switch (op) {
            .yank, .indent, .outdent, .case => true,
            .delete, .change => false,
        };
    }
};

const FindPending = struct { dir: Direction, inclusive: bool };

const PendingState = union(enum) {
    none,
    register,
    operator: VimOperator,
    operator_g: VimOperator,
    operator_find_char: struct { op: VimOperator, dir: Direction, inclusive: bool },
    operator_text_object: struct { op: VimOperator, scope: TextObjectScope },
    g_prefix,
    /// `gr` (Neovim's LSP prefix): `grr`, `gri`, `grt`.
    gr_prefix,
    bracket: Direction,
    find_char: FindPending,
    replace_char,
    visual_text_object: TextObjectScope,
    visual_g_prefix,
    visual_find_char: FindPending,
    /// The space (leader) menu, in normal or visual mode.
    space,
};

/// Keystrokes to commands; it never sees the buffer. Owns the keys it records for `.`:
/// `deinit` it.
pub const VimDialect = struct {
    mode: Mode = .normal,
    visual_line: bool = false,
    count: ?u32 = null,
    op_count: ?u32 = null,
    register: ?u21 = null,
    pending: PendingState = .none,
    last_find: ?common.LastFindChar = null,
    /// Keys (without count digits) of the command being typed, and the count it took.
    change_keys: std.ArrayList(KeyEvent) = .empty,
    change_count: ?u32 = null,
    /// Set when the keys typed so far complete a change for `.` to repeat.
    change_done: bool = false,
    /// Set by a cursor key in insert mode: the session is then not recorded, and `.` keeps
    /// repeating the change before it.
    insert_change_broken: bool = false,
    /// The keys of the last change, without their count digits, and its count.
    last_change: ?struct { keys: []KeyEvent, count: ?u32 } = null,

    pub fn deinit(d: *VimDialect, gpa: Allocator) void {
        d.change_keys.deinit(gpa);
        if (d.last_change) |c| gpa.free(c.keys);
    }

    pub fn hasPendingInput(d: *const VimDialect) bool {
        return d.pending != .none or d.count != null or d.op_count != null or d.register != null;
    }

    /// The menu waiting for its key, if any.
    pub fn menu(d: *const VimDialect) ?common.Menu {
        return if (d.pending == .space) common.space_menu else null;
    }

    pub fn reset(d: *VimDialect) void {
        d.mode = .normal;
        d.visual_line = false;
        d.change_keys.clearRetainingCapacity();
        d.change_count = null;
        d.change_done = false;
        d.insert_change_broken = false;
        d.clearPrefixes();
    }

    /// Appends the commands `key` compiles to.
    pub fn onKey(d: *VimDialect, gpa: Allocator, key: KeyEvent, out: *std.ArrayList(Command)) void {
        var e: Emitter = .{ .gpa = gpa, .out = out };
        const idle = d.mode == .normal and d.pending == .none;
        if (idle and plainChar(key) == '.') return d.repeatLastChange(&e);
        if (idle and !d.hasPendingInput()) {
            d.change_keys.clearRetainingCapacity();
            d.change_count = null;
        }

        const count_before = d.count;
        const op_count_before = d.op_count;
        d.dispatchKey(key, &e);
        const is_digit = key.code == .char and key.code.char.cp >= '0' and key.code.char.cp <= '9';
        const typed_count_digit = is_digit and
            (d.count != count_before or d.op_count != op_count_before) and
            (d.count != null or d.op_count != null);
        if (!typed_count_digit) d.change_keys.append(gpa, key) catch oom();
        if (d.change_done) {
            d.change_done = false;
            if (d.last_change) |c| gpa.free(c.keys);
            d.last_change = .{
                .keys = d.change_keys.toOwnedSlice(gpa) catch oom(),
                .count = d.change_count,
            };
            d.change_count = null;
        }
    }

    fn takeCount(d: *VimDialect) u32 {
        return d.takeExplicitCount() orelse 1;
    }

    fn takeExplicitCount(d: *VimDialect) ?u32 {
        const c1 = d.count;
        const c2 = d.op_count;
        d.count = null;
        d.op_count = null;
        const count: ?u32 = if (c1 != null and c2 != null)
            @max(c1.? *| c2.?, 1)
        else if (c1 orelse c2) |a|
            @max(a, 1)
        else
            null;
        if (count != null) d.change_count = count;
        return count;
    }

    fn takeRegister(d: *VimDialect) u21 {
        defer d.register = null;
        return d.register orelse '"';
    }

    fn navigate(d: *VimDialect, e: *Emitter, nav: command.NavCommand) void {
        d.clearPrefixes();
        e.push(.{ .navigate = nav });
    }

    fn clearPrefixes(d: *VimDialect) void {
        d.count = null;
        d.op_count = null;
        d.register = null;
        d.pending = .none;
    }

    fn beginInsertSession(d: *VimDialect, e: *Emitter, cmds: []const Command) void {
        d.mode = .insert;
        d.visual_line = false;
        d.insert_change_broken = false;
        e.pushAll(cmds);
    }

    /// Marks the keys typed so far as a complete change for `.` to repeat.
    fn recordNormalChange(d: *VimDialect) void {
        d.change_done = true;
    }

    /// `[count].`: replays the last change's keys, `count` replacing its own count.
    fn repeatLastChange(d: *VimDialect, e: *Emitter) void {
        const count = d.takeExplicitCount();
        d.register = null;
        const change = d.last_change orelse return;
        // The replay records itself again, freeing these keys: replay a copy.
        const keys = e.gpa.dupe(KeyEvent, change.keys) catch oom();
        defer e.gpa.free(keys);
        d.count = count orelse change.count;
        d.change_keys.clearRetainingCapacity();
        d.change_count = null;
        for (keys) |key| d.onKey(e.gpa, key, e.out);
    }

    fn dispatchKey(d: *VimDialect, key: KeyEvent, e: *Emitter) void {
        if (d.mode == .insert) return d.onKeyInsert(key, e);
        if (d.mode == .select) return d.onKeyVisual(key, e);
        if (d.pending != .none) {
            const pending = d.pending;
            d.pending = .none;
            return d.onKeyPending(pending, key, e);
        }
        d.onKeyNormal(key, e);
    }

    fn onKeyInsert(d: *VimDialect, key: KeyEvent, e: *Emitter) void {
        switch (key.code) {
            .escape => {
                d.mode = .normal;
                d.clearPrefixes();
                if (!d.insert_change_broken) d.recordNormalChange();
                d.insert_change_broken = false;
                e.pushAll(&.{
                    .{ .set_mode = .normal },
                    .{ .select = .{ .move_grapheme_on_line = .{ .dir = .backward, .count = 1, .behavior = .move, .clamp_before_eol = true } } },
                    .{ .history = .commit_transaction },
                });
            },
            .enter => e.push(.{ .edit = .insert_newline }),
            .backspace => e.push(.{ .edit = .{ .delete_backward = .{ .count = 1 } } }),
            .delete => e.push(.{ .edit = .{ .delete_forward = .{ .count = 1 } } }),
            .tab => e.push(.{ .edit = .insert_tab }),
            .left, .right => {
                d.insert_change_broken = true;
                e.push(.{ .select = .{ .move_grapheme_on_line = .{ .dir = if (key.code == .left) .backward else .forward, .count = 1, .behavior = .move, .clamp_before_eol = false } } });
            },
            .up, .down => {
                d.insert_change_broken = true;
                e.push(.{ .select = .{ .move_line = .{ .dir = if (key.code == .up) .backward else .forward, .count = 1, .behavior = .move } } });
            },
            .home => {
                d.insert_change_broken = true;
                e.push(.{ .select = .{ .goto_line_start = .{ .behavior = .move } } });
            },
            .end => {
                d.insert_change_broken = true;
                e.push(.{ .select = .{ .goto_line_end = .{ .behavior = .move } } });
            },
            .char => |c| if (!key.modifiers.ctrl and !key.modifiers.alt) e.push(.{ .edit = .{ .insert_char = c.cp } }),
            else => {},
        }
    }

    /// Applies `op` to what `motion` selects. `mark_linewise_edit` makes the edit linewise;
    /// `ensure_linewise_transform` widens the selection to whole lines first.
    fn emitOperatorOnMotion(d: *VimDialect, e: *Emitter, op: VimOperator, reg: u21, mark_linewise_edit: bool, ensure_linewise_transform: bool, motion: SelectionTransform) void {
        const edit: Command = .{ .edit = op.toEdit(reg, mark_linewise_edit) };
        const ensure: Command = .{ .select = .ensure_linewise_selection };
        if (op == .change) {
            var setup: [6]Command = undefined;
            var n: usize = 0;
            for ([_]Command{ .{ .history = .begin_transaction }, .{ .set_mode = .insert }, .{ .select = .collapse_to_cursor }, .{ .select = motion } }) |c| {
                setup[n] = c;
                n += 1;
            }
            if (ensure_linewise_transform) {
                setup[n] = ensure;
                n += 1;
            }
            setup[n] = edit;
            n += 1;
            return d.beginInsertSession(e, setup[0..n]);
        }
        e.pushAll(&.{ .{ .set_mode = .insert }, .{ .select = .collapse_to_cursor }, .{ .select = motion } });
        if (ensure_linewise_transform) e.push(ensure);
        e.push(edit);
        if (op.placesPointAtStart()) e.push(.{ .select = .place_point_at_start });
        e.push(.{ .set_mode = .normal });
        if (op != .yank) d.recordNormalChange();
    }

    fn emitOperatorLinewise(d: *VimDialect, e: *Emitter, op: VimOperator, reg: u21, count: u32) void {
        const select: Command = .{ .select = .{ .select_lines = .{ .count = count } } };
        const edit: Command = .{ .edit = op.toEdit(reg, true) };
        if (op == .change) {
            return d.beginInsertSession(e, &.{ .{ .history = .begin_transaction }, .{ .set_mode = .insert }, .{ .select = .collapse_to_cursor }, select, edit });
        }
        e.pushAll(&.{ select, edit });
        if (op.placesPointAtStart()) e.push(.{ .select = .place_point_at_start });
        if (op != .yank) d.recordNormalChange();
    }

    /// Ends visual mode with `edit`, leaving the point at the start; recorded for `.`.
    fn visualEdit(d: *VimDialect, e: *Emitter, edit: EditCommand) void {
        d.clearPrefixes();
        d.mode = .normal;
        d.visual_line = false;
        e.pushAll(&.{ .{ .edit = edit }, .{ .select = .place_point_at_start }, .{ .set_mode = .normal } });
        d.recordNormalChange();
    }

    fn onKeyVisual(d: *VimDialect, key: KeyEvent, e: *Emitter) void {
        if (d.pending != .none) {
            const pending = d.pending;
            d.pending = .none;
            return d.onKeyVisualPending(pending, key, e);
        }
        if (common.countDigit(key, d.count != null)) |digit| {
            d.count = (d.count orelse 0) *| 10 +| digit;
            return;
        }

        const alt = key.modifiers.alt;
        const ctrl = key.modifiers.ctrl;
        const start = e.out.items.len;
        const ch: ?u21 = if (key.code == .char and !alt and !ctrl) key.code.char.cp else null;

        if (!alt and !ctrl and key.code == .escape) {
            d.clearPrefixes();
            d.mode = .normal;
            d.visual_line = false;
            return e.pushAll(&.{ .{ .set_mode = .normal }, .{ .select = .collapse_to_cursor } });
        }
        if (ch) |c| switch (c) {
            // A command line over the selected lines (`:'<,'>`). The server leaves visual
            // mode once the line is run or dismissed, so the range still sees the selection.
            ':' => {
                d.clearPrefixes();
                d.mode = .normal;
                d.visual_line = false;
                return e.push(.{ .prompt = .command_on_selection });
            },
            'v' => {
                d.clearPrefixes();
                if (d.visual_line) {
                    d.visual_line = false;
                } else {
                    d.mode = .normal;
                    e.pushAll(&.{ .{ .set_mode = .normal }, .{ .select = .collapse_to_cursor } });
                }
                return;
            },
            'V' => {
                d.clearPrefixes();
                if (!d.visual_line) {
                    d.visual_line = true;
                    e.push(.{ .select = .ensure_linewise_selection });
                } else {
                    d.mode = .normal;
                    d.visual_line = false;
                    e.pushAll(&.{ .{ .set_mode = .normal }, .{ .select = .collapse_to_cursor } });
                }
                return;
            },
            '"' => return d.setPending(.register),
            ' ' => return d.setPending(.space),
            'g' => return d.setPending(.visual_g_prefix),
            'f' => return d.setPending(.{ .visual_find_char = .{ .dir = .forward, .inclusive = true } }),
            'F' => return d.setPending(.{ .visual_find_char = .{ .dir = .backward, .inclusive = true } }),
            't' => return d.setPending(.{ .visual_find_char = .{ .dir = .forward, .inclusive = false } }),
            'T' => return d.setPending(.{ .visual_find_char = .{ .dir = .backward, .inclusive = false } }),
            'i' => return d.setPending(.{ .visual_text_object = .inside }),
            'a' => return d.setPending(.{ .visual_text_object = .around }),
            'o' => {
                d.clearPrefixes();
                e.push(.{ .select = .flip_direction });
            },
            // Visual operators.
            'd', 'x' => {
                const reg = d.takeRegister();
                const linewise = d.visual_line;
                d.clearPrefixes();
                d.mode = .normal;
                d.visual_line = false;
                e.pushAll(&.{
                    .{ .edit = if (linewise) .{ .delete_selection_linewise = .{ .register = reg } } else .{ .delete_selection = .{ .register = reg } } },
                    .{ .set_mode = .normal },
                });
                d.recordNormalChange();
                return;
            },
            'c', 's' => {
                const reg = d.takeRegister();
                const linewise = d.visual_line;
                d.clearPrefixes();
                return d.beginInsertSession(e, &.{ .{ .history = .begin_transaction }, .{ .set_mode = .insert }, .{ .edit = VimOperator.toEdit(.change, reg, linewise) } });
            },
            'y' => {
                const reg = d.takeRegister();
                const linewise = d.visual_line;
                d.clearPrefixes();
                d.mode = .normal;
                d.visual_line = false;
                return e.pushAll(&.{
                    .{ .edit = if (linewise) .{ .yank_linewise = .{ .register = reg } } else .{ .yank = .{ .register = reg } } },
                    .{ .select = .place_point_at_start },
                    .{ .set_mode = .normal },
                });
            },
            '>', '<' => {
                const count = d.takeCount();
                return d.visualEdit(e, if (c == '>') .{ .indent = .{ .count = count, .skip_empty = true } } else .{ .outdent = .{ .count = count } });
            },
            '~' => return d.visualEdit(e, .{ .switch_case = .{ .mode = .toggle } }),
            'u' => return d.visualEdit(e, .{ .switch_case = .{ .mode = .lower } }),
            'U' => return d.visualEdit(e, .{ .switch_case = .{ .mode = .upper } }),
            'J' => return d.visualEdit(e, .{ .join_lines = .{ .vim = true } }),
            else => d.visualMotion(key, e),
        } else if (alt and !ctrl and key.code == .char and key.code.char.cp == 'o') {
            d.clearPrefixes();
            e.push(.{ .select = .expand_syntax });
        } else if (alt and !ctrl and key.code == .char and key.code.char.cp == 'i') {
            d.clearPrefixes();
            e.push(.{ .select = .shrink_syntax });
        } else d.visualMotion(key, e);

        if (d.visual_line and e.out.items.len > start) e.push(.{ .select = .ensure_linewise_selection });
    }

    fn visualMotion(d: *VimDialect, key: KeyEvent, e: *Emitter) void {
        if (d.decodeMotion(key, .extend, null)) |t| e.push(.{ .select = t }) else d.clearPrefixes();
    }

    fn setPending(d: *VimDialect, pending: PendingState) void {
        d.pending = pending;
    }

    fn onKeyVisualPending(d: *VimDialect, pending: PendingState, key: KeyEvent, e: *Emitter) void {
        const start = e.out.items.len;
        switch (pending) {
            .register => if (plainChar(key)) |ch| {
                d.register = ch;
            } else d.clearPrefixes(),
            .visual_text_object => |scope| {
                d.clearPrefixes();
                if (plainChar(key)) |ch| {
                    if (parseVimTextObject(ch)) |object| e.push(.{ .select = .{ .text_object = .{ .object = object, .scope = scope } } });
                }
            },
            .visual_find_char => |f| if (plainChar(key)) |ch| {
                const count = d.takeCount();
                d.register = null;
                d.last_find = .{ .ch = ch, .dir = f.dir, .inclusive = f.inclusive };
                e.push(.{ .select = .{ .find_char = .{ .ch = ch, .dir = f.dir, .inclusive = f.inclusive, .count = count, .behavior = .extend } } });
            } else d.clearPrefixes(),
            .visual_g_prefix => {
                const explicit_count = d.takeExplicitCount();
                d.register = null;
                if (plainChar(key)) |ch| switch (ch) {
                    'g' => e.push(.{ .select = .{ .goto_line = .{ .line_1_based = explicit_count orelse 1, .behavior = .extend } } }),
                    'e', 'E' => e.push(.{ .select = .{ .vim_word_motion = .{ .motion = .prev_end, .kind = if (ch == 'E') .long_word else .word, .count = explicit_count orelse 1, .op_scope = null, .behavior = .extend } } }),
                    'j', 'k' => e.push(.{ .select = .{ .move_visual_line = .{ .dir = if (ch == 'j') .forward else .backward, .count = explicit_count orelse 1, .behavior = .extend } } }),
                    else => {},
                };
            },
            .space => return d.onKeySpace(key, e),
            else => d.clearPrefixes(),
        }
        if (d.visual_line and e.out.items.len > start) e.push(.{ .select = .ensure_linewise_selection });
    }

    fn onKeyPending(d: *VimDialect, pending: PendingState, key: KeyEvent, e: *Emitter) void {
        switch (pending) {
            .none => unreachable,
            .register => if (plainChar(key)) |ch| {
                d.register = ch;
            } else d.clearPrefixes(),
            .replace_char => {
                const count = d.takeCount();
                d.register = null;
                if (plainChar(key)) |ch| {
                    e.push(.{ .edit = .{ .replace_chars_at_cursor = .{ .ch = ch, .count = count } } });
                    d.recordNormalChange();
                }
            },
            .find_char => |f| if (plainChar(key)) |ch| {
                const count = d.takeCount();
                d.register = null;
                d.last_find = .{ .ch = ch, .dir = f.dir, .inclusive = f.inclusive };
                e.pushAll(&.{
                    .{ .select = .{ .find_char = .{ .ch = ch, .dir = f.dir, .inclusive = f.inclusive, .count = count, .behavior = .move } } },
                    .{ .select = .collapse_to_cursor },
                });
            } else d.clearPrefixes(),
            .g_prefix => {
                const ch = plainChar(key) orelse return d.clearPrefixes();
                switch (ch) {
                    'g' => {
                        const line = d.takeExplicitCount() orelse 1;
                        d.register = null;
                        e.push(.{ .select = .{ .goto_line = .{ .line_1_based = line, .behavior = .move } } });
                    },
                    'e', 'E' => {
                        const count = d.takeCount();
                        d.register = null;
                        e.push(.{ .select = .{ .vim_word_motion = .{ .motion = .prev_end, .kind = if (ch == 'E') .long_word else .word, .count = count, .op_scope = null, .behavior = .move } } });
                    },
                    'j', 'k' => {
                        const count = d.takeCount();
                        d.register = null;
                        e.push(.{ .select = .{ .move_visual_line = .{ .dir = if (ch == 'j') .forward else .backward, .count = count, .behavior = .move } } });
                    },
                    '~' => d.pending = .{ .operator = .{ .case = .toggle } },
                    'u' => d.pending = .{ .operator = .{ .case = .lower } },
                    'U' => d.pending = .{ .operator = .{ .case = .upper } },
                    'd' => d.navigate(e, .definition),
                    'f' => d.navigate(e, .file_at_cursor),
                    'O' => d.navigate(e, .document_symbols),
                    'W' => d.navigate(e, .workspace_symbols),
                    '/' => d.navigate(e, .grep),
                    'r' => d.pending = .gr_prefix,
                    else => d.clearPrefixes(),
                }
            },
            .gr_prefix => switch (plainChar(key) orelse 0) {
                'r' => d.navigate(e, .references),
                'i' => d.navigate(e, .implementation),
                't' => d.navigate(e, .type_definition),
                else => d.clearPrefixes(),
            },
            .bracket => |dir| if (plainChar(key) == 'p') {
                d.navigate(e, if (dir == .backward) .prev_prompt else .next_prompt);
            } else d.clearPrefixes(),
            .operator => |op| d.onKeyOperator(op, key, e),
            .operator_g => |op| switch (plainChar(key) orelse 0) {
                'g' => {
                    const line = d.takeExplicitCount() orelse 1;
                    const reg = d.takeRegister();
                    d.emitOperatorOnMotion(e, op, reg, true, true, .{ .goto_line = .{ .line_1_based = line, .behavior = .extend } });
                },
                'e', 'E' => {
                    const count = d.takeCount();
                    const reg = d.takeRegister();
                    d.emitOperatorOnMotion(e, op, reg, false, false, .{ .vim_word_motion = .{ .motion = .prev_end, .kind = if (plainChar(key) == 'E') .long_word else .word, .count = count, .op_scope = op.motionScope(), .behavior = .extend } });
                },
                else => d.clearPrefixes(),
            },
            .operator_find_char => |f| if (plainChar(key)) |ch| {
                const count = d.takeCount();
                const reg = d.takeRegister();
                d.last_find = .{ .ch = ch, .dir = f.dir, .inclusive = f.inclusive };
                d.emitOperatorOnMotion(e, f.op, reg, false, false, .{ .find_char = .{ .ch = ch, .dir = f.dir, .inclusive = f.inclusive, .count = count, .behavior = .extend } });
            } else d.clearPrefixes(),
            .operator_text_object => |o| {
                if (plainChar(key)) |ch| {
                    if (parseVimTextObject(ch)) |object| {
                        _ = d.takeExplicitCount();
                        const reg = d.takeRegister();
                        return d.emitOperatorOnMotion(e, o.op, reg, false, false, .{ .text_object = .{ .object = object, .scope = o.scope } });
                    }
                }
                d.clearPrefixes();
            },
            .space => d.onKeySpace(key, e),
            .visual_text_object, .visual_g_prefix, .visual_find_char => d.clearPrefixes(),
        }
    }

    /// The key after space, in normal or visual mode. In normal mode the clipboard entries
    /// are `"+y`, `"+p` and `"+P`, keeping the count (`space y` waits for a motion); in
    /// select mode `space p`/`space P` paste at the selection like Helix.
    fn onKeySpace(d: *VimDialect, key: KeyEvent, e: *Emitter) void {
        const action = common.space_menu.find(key) orelse return d.clearPrefixes();
        const paste: ?Direction = switch (action) {
            .navigate => |nav| return d.navigate(e, nav),
            .clipboard_yank => null,
            .clipboard_paste => |dir| dir,
        };
        if (paste) |dir| if (d.mode == .select) {
            const count = d.takeCount();
            d.clearPrefixes();
            d.recordNormalChange();
            return e.push(.{ .edit = .{ .paste = .{ .direction = dir, .register = '+', .count = count } } });
        };
        const as_key: u21 = if (paste) |dir| if (dir == .forward) 'p' else 'P' else 'y';
        d.register = '+';
        if (d.mode == .select) d.onKeyVisual(.char(as_key), e) else d.onKeyNormal(.char(as_key), e);
    }

    fn onKeyOperator(d: *VimDialect, op: VimOperator, key: KeyEvent, e: *Emitter) void {
        if (common.countDigit(key, d.op_count != null)) |digit| {
            d.op_count = (d.op_count orelse 0) *| 10 +| digit;
            d.pending = .{ .operator = op };
            return;
        }
        if (plainChar(key)) |ch| {
            if (op.doublesWith(ch)) {
                const count = d.takeCount();
                const reg = d.takeRegister();
                return d.emitOperatorLinewise(e, op, reg, count);
            }
            switch (ch) {
                'g' => return d.setPending(.{ .operator_g = op }),
                'i' => return d.setPending(.{ .operator_text_object = .{ .op = op, .scope = .inside } }),
                'a' => return d.setPending(.{ .operator_text_object = .{ .op = op, .scope = .around } }),
                'f' => return d.setPending(.{ .operator_find_char = .{ .op = op, .dir = .forward, .inclusive = true } }),
                'F' => return d.setPending(.{ .operator_find_char = .{ .op = op, .dir = .backward, .inclusive = true } }),
                't' => return d.setPending(.{ .operator_find_char = .{ .op = op, .dir = .forward, .inclusive = false } }),
                'T' => return d.setPending(.{ .operator_find_char = .{ .op = op, .dir = .backward, .inclusive = false } }),
                else => {},
            }
        }

        // Linewise motions under an operator: `j`/`k`/Up/Down without modifiers, `G` with any.
        const no_mods = key.modifiers.isEmpty();
        const line_dir: ?Direction = switch (key.code) {
            .down => if (no_mods) .forward else null,
            .up => if (no_mods) .backward else null,
            .char => |c| if (no_mods and c.cp == 'j') .forward else if (no_mods and c.cp == 'k') .backward else null,
            else => null,
        };
        if (line_dir) |dir| {
            const count = d.takeCount();
            const reg = d.takeRegister();
            return d.emitOperatorOnMotion(e, op, reg, true, false, .{ .select_line_range = .{ .dir = dir, .count = count } });
        }
        if (key.code == .char and key.code.char.cp == 'G') {
            const line = d.takeExplicitCount();
            const reg = d.takeRegister();
            return d.emitOperatorOnMotion(e, op, reg, true, true, .{ .goto_line = .{ .line_1_based = line, .behavior = .extend } });
        }

        if (d.decodeMotion(key, .extend, op.motionScope())) |t| {
            const reg = d.takeRegister();
            return d.emitOperatorOnMotion(e, op, reg, false, false, t);
        }
        d.clearPrefixes();
    }

    /// The selection transform of a motion key, or null if `key` is not one. Takes the count
    /// even when it then finds nothing to repeat (`;` and `,` before any `f`).
    fn decodeMotion(d: *VimDialect, key: KeyEvent, behavior: MoveBehavior, op_scope: ?VimMotionOp) ?SelectionTransform {
        const alt = key.modifiers.alt;
        const ctrl = key.modifiers.ctrl;
        if (alt) return null;
        const clamp_eol = d.mode == .normal and op_scope == null;

        if (ctrl) {
            const ch = if (key.code == .char) key.code.char.cp else return null;
            const page: struct { Direction, u32 } = switch (ch) {
                'b' => .{ .backward, 20 },
                'f' => .{ .forward, 20 },
                'u' => .{ .backward, 10 },
                'd' => .{ .forward, 10 },
                else => return null,
            };
            return .{ .move_line = .{ .dir = page[0], .count = d.takeCount() *| page[1], .behavior = behavior } };
        }

        const c: u21 = switch (key.code) {
            .char => |k| k.cp,
            .left => 'h',
            .right => 'l',
            .down => 'j',
            .up => 'k',
            .home => '0',
            .end => '$',
            .page_up, .page_down => return .{ .move_line = .{ .dir = if (key.code == .page_up) .backward else .forward, .count = d.takeCount() *| 20, .behavior = behavior } },
            else => return null,
        };
        return switch (c) {
            'h', 'l' => .{ .move_grapheme_on_line = .{ .dir = if (c == 'h') .backward else .forward, .count = d.takeCount(), .behavior = behavior, .clamp_before_eol = clamp_eol } },
            'j', 'k' => .{ .move_line = .{ .dir = if (c == 'j') .forward else .backward, .count = d.takeCount(), .behavior = behavior } },
            '0', '^', '$', '%' => {
                d.count = null;
                d.op_count = null;
                return switch (c) {
                    '0' => .{ .goto_line_start = .{ .behavior = behavior } },
                    '^' => .{ .goto_first_non_blank = .{ .behavior = behavior } },
                    '$' => .{ .goto_line_end = .{ .behavior = behavior } },
                    else => .{ .goto_matching_bracket = .{ .behavior = behavior } },
                };
            },
            'G' => .{ .goto_line = .{ .line_1_based = d.takeExplicitCount(), .behavior = behavior } },
            'w', 'W', 'e', 'E', 'b', 'B' => .{ .vim_word_motion = .{
                .motion = switch (c) {
                    'w', 'W' => .next_start,
                    'e', 'E' => .next_end,
                    else => .prev_start,
                },
                .kind = if (c == 'W' or c == 'E' or c == 'B') .long_word else .word,
                .count = d.takeCount(),
                .op_scope = op_scope,
                .behavior = behavior,
            } },
            ';', ',' => {
                const count = d.takeCount();
                const last = d.last_find orelse return null;
                const dir: Direction = if (c == ';') last.dir else if (last.dir == .forward) .backward else .forward;
                return .{ .find_char = .{ .ch = last.ch, .dir = dir, .inclusive = last.inclusive, .count = count, .behavior = behavior } };
            },
            '{', '}' => .{ .move_paragraph = .{ .dir = if (c == '{') .backward else .forward, .count = d.takeCount(), .behavior = behavior } },
            'n', 'N' => .{ .search_next = .{ .dir = if (c == 'n') .forward else .backward, .count = d.takeCount(), .behavior = behavior } },
            else => null,
        };
    }

    fn onKeyNormal(d: *VimDialect, key: KeyEvent, e: *Emitter) void {
        if (common.countDigit(key, d.count != null)) |digit| {
            d.count = (d.count orelse 0) *| 10 +| digit;
            return;
        }
        const alt = key.modifiers.alt;
        const ctrl = key.modifiers.ctrl;
        const ch: ?u21 = if (key.code == .char) key.code.char.cp else null;

        if (ctrl and !alt and ch == 'o') return d.navigate(e, .jump_back);
        if ((ctrl and !alt and ch == 'i') or (!ctrl and !alt and key.code == .tab)) return d.navigate(e, .jump_forward);
        if (ctrl and !alt and ch == 'r') {
            const count = d.takeCount();
            d.register = null;
            return e.push(.{ .history = .{ .redo = .{ .actor = .human, .count = count } } });
        }
        if (alt and !ctrl and ch == 'o') {
            d.clearPrefixes();
            return e.push(.{ .select = .expand_syntax });
        }
        if (alt and !ctrl and ch == 'i') {
            d.clearPrefixes();
            return e.push(.{ .select = .shrink_syntax });
        }
        if (!alt and !ctrl and key.code == .escape) {
            d.clearPrefixes();
            return e.push(.{ .select = .collapse_to_cursor });
        }

        if (!alt and !ctrl and ch != null) switch (ch.?) {
            // Prefixes and operators.
            '"' => return d.setPending(.register),
            ' ' => return d.setPending(.space),
            'g' => return d.setPending(.g_prefix),
            'r' => return d.setPending(.replace_char),
            '[' => return d.setPending(.{ .bracket = .backward }),
            ']' => return d.setPending(.{ .bracket = .forward }),
            'K' => return d.navigate(e, .hover),
            'd' => return d.setPending(.{ .operator = .delete }),
            'c' => return d.setPending(.{ .operator = .change }),
            'y' => return d.setPending(.{ .operator = .yank }),
            '>' => return d.setPending(.{ .operator = .indent }),
            '<' => return d.setPending(.{ .operator = .outdent }),
            'f' => return d.setPending(.{ .find_char = .{ .dir = .forward, .inclusive = true } }),
            'F' => return d.setPending(.{ .find_char = .{ .dir = .backward, .inclusive = true } }),
            't' => return d.setPending(.{ .find_char = .{ .dir = .forward, .inclusive = false } }),
            'T' => return d.setPending(.{ .find_char = .{ .dir = .backward, .inclusive = false } }),
            // Visual modes.
            'v', 'V' => {
                const count = d.takeCount();
                d.clearPrefixes();
                d.mode = .select;
                d.visual_line = ch == 'V';
                e.push(.{ .set_mode = .select });
                if (ch == 'V') e.push(.{ .select = .{ .select_lines = .{ .count = count } } });
                return;
            },
            // Insert mode.
            'i', 'a', 'I', 'A', 'o', 'O' => {
                d.clearPrefixes();
                const begin: Command = .{ .history = .begin_transaction };
                const insert: Command = .{ .set_mode = .insert };
                return d.beginInsertSession(e, switch (ch.?) {
                    'i' => &.{ begin, insert, .{ .select = .place_point_at_start } },
                    'a' => &.{ begin, insert, .{ .select = .place_point_at_end } },
                    'I' => &.{ begin, .{ .select = .{ .goto_first_non_blank = .{ .behavior = .move } } }, insert, .{ .select = .place_point_at_start } },
                    'A' => &.{ begin, insert, .{ .select = .{ .goto_line_end = .{ .behavior = .move } } }, .{ .select = .place_point_at_end } },
                    'o' => &.{ begin, insert, .{ .edit = .{ .open_line = .{ .direction = .forward } } } },
                    else => &.{ begin, insert, .{ .edit = .{ .open_line = .{ .direction = .backward } } } },
                });
            },
            // Single-key edits.
            'x', 'X', 's' => {
                const count = d.takeCount();
                const reg = d.takeRegister();
                return d.emitOperatorOnMotion(e, if (ch == 's') .change else .delete, reg, false, false, .{ .move_grapheme_on_line = .{ .dir = if (ch == 'X') .backward else .forward, .count = count, .behavior = .extend, .clamp_before_eol = false } });
            },
            'D', 'C' => {
                const count = d.takeCount();
                const reg = d.takeRegister();
                return d.emitOperatorOnMotion(e, if (ch == 'C') .change else .delete, reg, false, false, .{ .select_to_line_end = .{ .count = count } });
            },
            'S', 'Y' => {
                const count = d.takeCount();
                const reg = d.takeRegister();
                return d.emitOperatorLinewise(e, if (ch == 'S') .change else .yank, reg, count);
            },
            'J' => {
                // Vim joins `count` lines, default two (the current and the next).
                const count = @max(d.takeExplicitCount() orelse 2, 2);
                e.pushAll(&.{
                    .{ .select = .{ .select_lines = .{ .count = count } } },
                    .{ .edit = .{ .join_lines = .{ .vim = true } } },
                });
                return d.recordNormalChange();
            },
            '~' => {
                const count = d.takeCount();
                if (count > 1) e.push(.{ .select = .{ .move_grapheme_on_line = .{ .dir = .forward, .count = count - 1, .behavior = .extend, .clamp_before_eol = false } } });
                e.pushAll(&.{
                    .{ .edit = .{ .switch_case = .{ .mode = .toggle } } },
                    .{ .select = .{ .move_grapheme_on_line = .{ .dir = .forward, .count = 1, .behavior = .move, .clamp_before_eol = true } } },
                });
                return d.recordNormalChange();
            },
            'p', 'P' => {
                const count = d.takeCount();
                const reg = d.takeRegister();
                e.pushAll(&.{
                    .{ .edit = .{ .paste = .{ .direction = if (ch == 'p') .forward else .backward, .register = reg, .count = count } } },
                    .{ .select = .collapse_to_cursor },
                });
                return d.recordNormalChange();
            },
            'u' => {
                const count = d.takeCount();
                d.register = null;
                return e.push(.{ .history = .{ .undo = .{ .actor = .human, .count = count } } });
            },
            '?' => {
                d.clearPrefixes();
                return e.push(.{ .prompt = .search_backward });
            },
            // The word under the cursor, as a whole word: `*` forward, `#` backward.
            '*', '#' => {
                const count = d.takeCount();
                d.clearPrefixes();
                return e.pushAll(&.{
                    .{ .search_from_selection = .{ .word = true, .dir = if (ch == '*') .forward else .backward } },
                    // `n` now searches in the word's direction.
                    .{ .select = .{ .search_next = .{ .dir = .forward, .count = count, .behavior = .move } } },
                    .{ .select = .place_point_at_start },
                });
            },
            else => {},
        };

        // Motions.
        if (d.decodeMotion(key, .move, null)) |t| {
            d.register = null;
            e.push(.{ .select = t });
            if (ch == 'n' or ch == 'N') {
                e.push(.{ .select = .place_point_at_start });
            } else if (ch == ';' or ch == ',') {
                e.push(.{ .select = .collapse_to_cursor });
            }
        } else d.clearPrefixes();
    }
};

fn parseVimTextObject(ch: u21) ?TextObject {
    return switch (ch) {
        'w' => .{ .word = .word },
        'W' => .{ .word = .long_word },
        'p' => .paragraph,
        'f' => .{ .syntax = .function },
        'a' => .{ .syntax = .parameter },
        't' => .{ .syntax = .type },
        'c' => .{ .syntax = .comment },
        's' => .{ .syntax = .statement },
        '(', ')', 'b' => common.pair('(', ')'),
        '[', ']' => common.pair('[', ']'),
        '{', '}', 'B' => common.pair('{', '}'),
        '<', '>' => common.pair('<', '>'),
        '"' => common.pair('"', '"'),
        '\'' => common.pair('\'', '\''),
        '`' => common.pair('`', '`'),
        else => null,
    };
}
