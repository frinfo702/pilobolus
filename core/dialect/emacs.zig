//! The Emacs keybinding dialect. It has no modes: the document stays in insert mode, whose
//! point is between characters, and Ctrl and Alt chords are the commands. The region is the
//! selection from the mark to the point, which motions extend while the mark is active.

const std = @import("std");
const Allocator = std.mem.Allocator;
const input = @import("../../protocol/input.zig");
const KeyEvent = input.KeyEvent;
const command = @import("../command.zig");
const Command = command.Command;
const Direction = command.Direction;
const Mode = command.Mode;
const common = @import("common.zig");
const Emitter = common.Emitter;

/// Kills go to the system clipboard, as Emacs' `select-enable-clipboard` has them.
const kill_register = '+';

/// Leaves the point where it is and drops the region.
const collapse: Command = .{ .select = .{ .move_point = .{ .to = .char, .dir = .forward, .count = 0, .behavior = .move } } };

/// Keystrokes to commands; it never sees the buffer.
pub const EmacsDialect = struct {
    mode: Mode = .insert,
    /// The prefix key typed before this one.
    prefix: enum { none, ctrl_x, project, goto, help } = .none,
    /// The mark is active: motions extend the region.
    mark: bool = false,
    /// A run of typed characters is open as one undo step.
    typing: bool = false,
    /// The last command was a kill, which the next one adds to.
    killing: bool = false,

    pub fn hasPendingInput(d: *const EmacsDialect) bool {
        return d.prefix != .none;
    }

    pub fn menu(_: *const EmacsDialect) ?common.Menu {
        return null;
    }

    pub fn reset(d: *EmacsDialect) void {
        d.* = .{};
    }

    /// A paste, a mouse event or a command of the server's own (null) ends the run of typing
    /// and of kills. A paste and a click end the region too, a paste without replacing its
    /// text; a drag makes one.
    pub fn interrupt(d: *EmacsDialect, gpa: Allocator, event: ?input.InputEvent, out: *std.ArrayList(Command)) void {
        var e: Emitter = .{ .gpa = gpa, .out = out };
        if (d.typing) e.push(.{ .history = .commit_transaction });
        d.typing = false;
        d.killing = false;
        d.prefix = .none;
        switch (event orelse return) {
            .key => {},
            .paste => d.dropRegion(&e),
            .mouse => |m| if (m.point != null and (m.kind == .press or m.kind == .drag)) {
                d.mark = m.kind == .drag;
            },
        }
    }

    /// Appends the commands `key` compiles to.
    pub fn onKey(d: *EmacsDialect, gpa: Allocator, key: KeyEvent, out: *std.ArrayList(Command)) void {
        var e: Emitter = .{ .gpa = gpa, .out = out };
        const prefix = d.prefix;
        const killing = d.killing;
        d.prefix = .none;
        d.killing = false;
        if (prefix == .none) if (common.plainChar(key)) |ch| {
            if (!d.typing) e.push(.{ .history = .begin_transaction });
            d.typing = true;
            d.mark = false;
            return e.pushAll(&.{ collapse, .{ .edit = .{ .insert_char = ch } } });
        };
        if (d.typing) e.push(.{ .history = .commit_transaction });
        d.typing = false;

        const ctrl = key.modifiers.ctrl;
        const alt = key.modifiers.alt;
        const ch: u21 = if (key.code == .char) key.code.char.cp else 0;
        if (key.code == .escape or (ctrl and !alt and ch == 'g')) {
            // Cancels a prefix first, then the region.
            if (prefix == .none) d.dropRegion(&e);
            return;
        }
        // After a prefix only `C-x` takes chords, and those with Ctrl alone.
        if (prefix != .none and (alt or (ctrl and prefix != .ctrl_x))) return;
        switch (prefix) {
            .none => {},
            .ctrl_x => return d.onCtrlX(key, ctrl, ch, &e),
            .project => return switch (ch) {
                'f' => d.navigate(&e, .files),
                'g' => d.navigate(&e, .grep),
                'b' => d.navigate(&e, .buffers),
                else => {},
            },
            .goto => return switch (ch) {
                'g' => d.prompt(&e, .command),
                'i' => d.navigate(&e, .document_symbols),
                else => {},
            },
            .help => return if (ch == '.') d.navigate(&e, .hover),
        }
        if (key.code != .char) return d.onNamed(key, ctrl or alt, killing, &e);
        if (ctrl and alt) return switch (ch) {
            '/', '_' => d.history(&e, .{ .redo = .{ .actor = .human, .count = 1 } }),
            else => {},
        };
        if (ctrl) d.onCtrl(ch, killing, &e) else d.onAlt(ch, killing, &e);
    }

    fn onNamed(d: *EmacsDialect, key: KeyEvent, chord: bool, killing: bool, e: *Emitter) void {
        switch (key.code) {
            .left => d.move(e, if (chord) .word else .char, .backward, 1),
            .right => d.move(e, if (chord) .word else .char, .forward, 1),
            .up => d.move(e, if (chord) .paragraph else .line, .backward, 1),
            .down => d.move(e, if (chord) .paragraph else .line, .forward, 1),
            .home => d.move(e, if (chord) .buffer_edge else .line_edge, .backward, 1),
            .end => d.move(e, if (chord) .buffer_edge else .line_edge, .forward, 1),
            .page_up => d.move(e, .line, .backward, 20),
            .page_down => d.move(e, .line, .forward, 20),
            .enter => d.edit(e, .insert_newline),
            .tab => d.edit(e, .insert_tab),
            .backspace => if (chord) d.kill(e, .word, .backward, killing) else d.edit(e, .{ .delete_backward = .{ .count = 1 } }),
            .delete => if (chord) d.kill(e, .word, .forward, killing) else d.edit(e, .{ .delete_forward = .{ .count = 1 } }),
            .escape, .char => {},
        }
    }

    fn onCtrl(d: *EmacsDialect, ch: u21, killing: bool, e: *Emitter) void {
        switch (ch) {
            'x' => d.prefix = .ctrl_x,
            'h' => d.prefix = .help,
            ' ', '@' => {
                e.push(collapse);
                d.mark = true;
            },
            'f' => d.move(e, .char, .forward, 1),
            'b' => d.move(e, .char, .backward, 1),
            'n' => d.move(e, .line, .forward, 1),
            'p' => d.move(e, .line, .backward, 1),
            'a' => d.move(e, .line_edge, .backward, 1),
            'e' => d.move(e, .line_edge, .forward, 1),
            'v' => d.move(e, .line, .forward, 20),
            'd' => d.edit(e, .{ .delete_forward = .{ .count = 1 } }),
            'j', 'm' => d.edit(e, .insert_newline),
            'i' => d.edit(e, .insert_tab),
            'o' => {
                d.edit(e, .{ .insert_text = "\n" });
                d.move(e, .char, .backward, 1);
            },
            'k' => d.kill(e, .line_rest, .forward, killing),
            'w' => {
                e.push(.{ .edit = .{ .kill = .{ .register = kill_register, .dir = .forward, .append = killing, .region = true } } });
                d.mark = false;
                d.killing = true;
            },
            'y' => {
                d.edit(e, .{ .paste = .{ .direction = .backward, .register = kill_register, .count = 1 } });
                e.push(collapse);
            },
            's' => d.prompt(e, .search_forward),
            'r' => d.prompt(e, .search_backward),
            '/', '_' => d.history(e, .{ .undo = .{ .actor = .human, .count = 1 } }),
            else => {},
        }
    }

    fn onAlt(d: *EmacsDialect, ch: u21, killing: bool, e: *Emitter) void {
        switch (ch) {
            'x' => d.prompt(e, .command),
            'g' => d.prefix = .goto,
            'f' => d.move(e, .word, .forward, 1),
            'b' => d.move(e, .word, .backward, 1),
            'm' => d.move(e, .indentation, .backward, 1),
            'v' => d.move(e, .line, .backward, 20),
            '<' => d.move(e, .buffer_edge, .backward, 1),
            '>' => d.move(e, .buffer_edge, .forward, 1),
            '{' => d.move(e, .paragraph, .backward, 1),
            '}' => d.move(e, .paragraph, .forward, 1),
            'd' => d.kill(e, .word, .forward, killing),
            'w' => {
                e.push(.{ .edit = .{ .yank = .{ .register = kill_register } } });
                d.dropRegion(e);
            },
            'u', 'l' => {
                d.dropRegion(e);
                e.pushAll(&.{
                    .{ .select = .{ .move_point = .{ .to = .word, .dir = .forward, .count = 1, .behavior = .extend } } },
                    .{ .edit = .{ .switch_case = .{ .mode = if (ch == 'u') .upper else .lower } } },
                    collapse,
                });
            },
            '.' => d.navigate(e, .definition),
            ',' => d.navigate(e, .jump_back),
            '?' => d.navigate(e, .references),
            '_' => d.history(e, .{ .redo = .{ .actor = .human, .count = 1 } }),
            else => {},
        }
    }

    fn onCtrlX(d: *EmacsDialect, key: KeyEvent, ctrl: bool, ch: u21, e: *Emitter) void {
        if (ctrl) return switch (ch) {
            's' => e.push(.{ .ex = "write" }),
            'c' => e.push(.{ .ex = "qall" }),
            'f' => d.navigate(e, .files),
            'b' => d.navigate(e, .buffers),
            'x' => if (d.mark) e.push(.{ .select = .flip_direction }),
            else => {},
        };
        switch (key.code) {
            .left => e.push(.{ .ex = "bprevious" }),
            .right => e.push(.{ .ex = "bnext" }),
            else => {},
        }
        switch (ch) {
            's' => e.push(.{ .ex = "wall" }),
            'b' => d.navigate(e, .buffers),
            'k' => e.push(.{ .ex = "bdelete" }),
            'p' => d.prefix = .project,
            'u' => d.history(e, .{ .undo = .{ .actor = .human, .count = 1 } }),
            'h' => {
                // The point goes to the start and the mark to the end.
                e.pushAll(&.{
                    .{ .select = .{ .move_point = .{ .to = .buffer_edge, .dir = .forward, .count = 1, .behavior = .move } } },
                    .{ .select = .{ .move_point = .{ .to = .buffer_edge, .dir = .backward, .count = 1, .behavior = .extend } } },
                });
                d.mark = true;
            },
            else => {},
        }
    }

    fn move(d: *EmacsDialect, e: *Emitter, to: command.PointTarget, dir: Direction, count: u32) void {
        e.push(.{ .select = .{ .move_point = .{ .to = to, .dir = dir, .count = count, .behavior = if (d.mark) .extend else .move } } });
    }

    fn dropRegion(d: *EmacsDialect, e: *Emitter) void {
        d.mark = false;
        e.push(collapse);
    }

    /// An edit at the point, which leaves the text of the region alone.
    fn edit(d: *EmacsDialect, e: *Emitter, cmd: command.EditCommand) void {
        d.dropRegion(e);
        e.push(.{ .edit = cmd });
    }

    /// Kills from the point to `to`, added to the kill before it when `append` is set.
    fn kill(d: *EmacsDialect, e: *Emitter, to: command.PointTarget, dir: Direction, append: bool) void {
        d.dropRegion(e);
        e.pushAll(&.{
            .{ .select = .{ .move_point = .{ .to = to, .dir = dir, .count = 1, .behavior = .extend } } },
            // Undo restores this selection: its head is where the point was.
            .{ .select = .flip_direction },
            .{ .edit = .{ .kill = .{ .register = kill_register, .dir = dir, .append = append } } },
        });
        d.killing = true;
    }

    fn history(d: *EmacsDialect, e: *Emitter, cmd: command.HistoryCommand) void {
        d.mark = false;
        // Undo brings back the selection from before the edit, which may be what it killed.
        e.pushAll(&.{ .{ .history = cmd }, collapse });
    }

    fn navigate(d: *EmacsDialect, e: *Emitter, nav: command.NavCommand) void {
        d.dropRegion(e);
        e.push(.{ .navigate = nav });
    }

    fn prompt(d: *EmacsDialect, e: *Emitter, request: command.PromptRequest) void {
        // A search extends the region of an active mark.
        if (request == .command or !d.mark) d.dropRegion(e);
        e.push(.{ .prompt = request });
    }
};
