//! The command algebra between keymap dialects and the editing engine. Port of
//! `crates/editor_core/src/command.rs`.
//!
//! Dialects compile key sequences into `Command`s: selection transformations, buffer edits,
//! history actions, mode changes and navigation the server carries out.
//!
//! Differences from Rust:
//! - `EditCommand.insert_text` borrows its text: a command is executed as soon as it is
//!   made, so nothing needs to own it. A typed character is `insert_char` instead, so a
//!   dialect's output never points into the dialect. Both format as Rust's `InsertText`.
//! - `SyntaxProvider` is an interface struct (a pointer and a vtable), not a trait.

const std = @import("std");
const Writer = std.Io.Writer;
const Rope = @import("../rope/rope.zig").Rope;

pub const Mode = @import("../protocol/input.zig").Mode;

/// Who edits the shared CRDT buffer.
pub const Actor = enum { human, external };

/// The keybinding dialects, by the names `init.lua` and `:dialect` take.
pub const DialectKind = enum {
    helix,
    vim,
    kakoune,
    emacs,

    pub const default: DialectKind = .helix;
};

/// Target of Vim word motions (`w`, `W`, `e`, `E`, `b`, `B`, `ge`, `gE`).
pub const VimWordTarget = enum { next_start, next_end, prev_start, prev_end };

/// The operator a Vim `w`/`W` motion serves, which changes where it stops (`dw` vs `cw`).
pub const VimMotionOp = enum { delete, change, yank };

pub const Direction = enum { forward, backward };

/// Whether a motion moves the selection or extends it.
pub const MoveBehavior = enum { move, extend };

/// Words for `w`/`e`/`b` (`word`) and `W`/`E`/`B` (`long_word`).
pub const WordKind = enum { word, long_word };

/// Where `move_point` goes. The edges are the start (`backward`) or the end (`forward`).
pub const PointTarget = enum {
    char,
    word,
    line,
    paragraph,
    line_edge,
    buffer_edge,
    /// The line's first non-blank, whatever the direction.
    indentation,
    /// The end of the line, or past its line break from there (Emacs `C-k`).
    line_rest,
};

/// Inner (`i`) or around (`a`) a text object.
pub const TextObjectScope = enum { inside, around };

pub const CaseMode = enum { toggle, lower, upper };

/// Syntax node categories syntax selection works on.
pub const SyntaxNodeKind = enum { function, parameter, block, type, statement, comment };

/// Text objects resolvable on a buffer.
pub const TextObject = union(enum) {
    word: WordKind,
    surrounding_pair: struct { open: u21, close: u21 },
    paragraph,
    syntax: SyntaxNodeKind,
};

/// A byte range.
pub const ByteRange = struct { start: usize, end: usize };

/// Supplies syntax node spans for syntax selection commands (Tree-sitter, or a test double).
pub const SyntaxProvider = struct {
    ptr: *const anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// The range of a syntax text object at `byte_offset`.
        syntaxObjectRange: *const fn (ptr: *const anyopaque, rope: *const Rope, byte_offset: usize, kind: SyntaxNodeKind, scope: TextObjectScope) ?ByteRange,
        /// The smallest enclosing syntax node strictly larger than `range`.
        expandSyntaxSelection: *const fn (ptr: *const anyopaque, rope: *const Rope, range: ByteRange) ?ByteRange,
        /// A child syntax node strictly smaller than `range`.
        shrinkSyntaxSelection: *const fn (ptr: *const anyopaque, rope: *const Rope, range: ByteRange) ?ByteRange,
    };

    pub fn syntaxObjectRange(p: SyntaxProvider, rope: *const Rope, byte_offset: usize, kind: SyntaxNodeKind, scope: TextObjectScope) ?ByteRange {
        return p.vtable.syntaxObjectRange(p.ptr, rope, byte_offset, kind, scope);
    }

    pub fn expandSyntaxSelection(p: SyntaxProvider, rope: *const Rope, range: ByteRange) ?ByteRange {
        return p.vtable.expandSyntaxSelection(p.ptr, rope, range);
    }

    pub fn shrinkSyntaxSelection(p: SyntaxProvider, rope: *const Rope, range: ByteRange) ?ByteRange {
        return p.vtable.shrinkSyntaxSelection(p.ptr, rope, range);
    }
};

/// Transformations of the active selection set.
pub const SelectionTransform = union(enum) {
    move_grapheme: struct { dir: Direction, count: u32, behavior: MoveBehavior },
    move_line: struct { dir: Direction, count: u32, behavior: MoveBehavior },
    /// Vim `gj`/`gk`: by rows as the view wraps lines (`Document.visual_wrap`), or by lines
    /// when nothing set how they wrap.
    move_visual_line: struct { dir: Direction, count: u32, behavior: MoveBehavior },
    move_word_start: struct { dir: Direction, kind: WordKind, count: u32, behavior: MoveBehavior },
    move_word_end: struct { dir: Direction, kind: WordKind, count: u32, behavior: MoveBehavior },
    goto_line_start: struct { behavior: MoveBehavior },
    goto_first_non_blank: struct { behavior: MoveBehavior },
    goto_line_end: struct { behavior: MoveBehavior },
    goto_line: struct { line_1_based: ?u32, behavior: MoveBehavior },
    goto_document_end: struct { behavior: MoveBehavior },
    find_char: struct { ch: u21, dir: Direction, inclusive: bool, count: u32, behavior: MoveBehavior },
    goto_matching_bracket: struct { behavior: MoveBehavior },
    /// Helix `x`: select whole lines, extending by `count` lines if already line-wise.
    select_line: struct { count: u32 },
    /// Vim's linewise operators: the cursor's line through `count` lines, clamped to the
    /// last line. Unlike `select_line`, an already line-wise selection does not extend it.
    select_lines: struct { count: u32 },
    /// Vim `D`/`C`: from the cursor through the end of the `count`th line down, clamped.
    select_to_line_end: struct { count: u32 },
    select_all,
    text_object: struct { object: TextObject, scope: TextObjectScope },
    expand_syntax,
    shrink_syntax,
    collapse_to_cursor,
    place_point_at_start,
    place_point_at_end,
    flip_direction,
    keep_primary_only,
    copy_selection_vertical: struct { dir: Direction, count: u32 },
    split_selection_on_newlines,
    move_grapheme_on_line: struct { dir: Direction, count: u32, behavior: MoveBehavior, clamp_before_eol: bool },
    vim_word_motion: struct { motion: VimWordTarget, kind: WordKind, count: u32, op_scope: ?VimMotionOp, behavior: MoveBehavior },
    select_line_range: struct { dir: Direction, count: u32 },
    ensure_linewise_selection,
    move_paragraph: struct { dir: Direction, count: u32, behavior: MoveBehavior },
    /// Emacs motions: the point is `head`, between characters, and extending keeps `anchor`,
    /// so the selection never takes in the character after the point. For insert mode.
    move_point: struct { to: PointTarget, dir: Direction, count: u32, behavior: MoveBehavior },
    search_next: struct { dir: Direction, count: u32, behavior: MoveBehavior },
    /// Kakoune `n` and `<a-n>`: `search_next` that always goes in `dir`, even when the last
    /// search went backward.
    search_toward: struct { dir: Direction, count: u32, behavior: MoveBehavior },
    /// Helix `s`: the matches of a regex inside the selections become the selections.
    /// Borrowed, as `EditCommand.insert_text`.
    select_regex: []const u8,
    /// Helix `S`: the selections split at the matches of a regex. Borrowed.
    split_regex: []const u8,
};

/// Edits applied at every range of the active selection set.
pub const EditCommand = union(enum) {
    /// Borrowed; see the file comment.
    insert_text: []const u8,
    /// A typed character; the same edit as `insert_text` with its UTF-8.
    insert_char: u21,
    insert_newline,
    /// Insert-mode Tab: a tab character, or spaces up to the next tab stop when the document
    /// indents with spaces.
    insert_tab,
    delete_backward: struct { count: u32 },
    delete_forward: struct { count: u32 },
    delete_selection: struct { register: ?u21 },
    /// Emacs kills: deletes the selection into `register`, or with `append` adds it to the
    /// view's kill before it, if that deleted anything and is still what the register holds;
    /// in front of it when killing `backward`.
    /// `region`: what it deletes is what the user selected (`C-w`).
    kill: struct { register: u21, dir: Direction, append: bool, region: bool = false },
    delete_selection_linewise: struct { register: ?u21 },
    /// Vim linewise change (`cc`, `cj`, `Vc`): yanks the selected lines linewise and deletes
    /// them except for the final line break, leaving one empty line to type into.
    change_selection_linewise: struct { register: ?u21 },
    replace_with_char: u21,
    /// Vim `[count]r{ch}`: replaces `count` graphemes from each cursor with `ch`, leaving the
    /// cursor on the last one. A cursor with fewer than `count` graphemes left on its line is
    /// left alone.
    replace_chars_at_cursor: struct { ch: u21, count: u32 },
    yank: struct { register: u21 },
    yank_linewise: struct { register: u21 },
    paste: struct { direction: Direction, register: u21, count: u32 },
    open_line: struct { direction: Direction },
    indent: struct { count: u32, skip_empty: bool = false },
    outdent: struct { count: u32 },
    join_lines: struct { vim: bool = false },
    switch_case: struct { mode: CaseMode },
};

/// Transaction grouping and actor-isolated undo and redo.
pub const HistoryCommand = union(enum) {
    begin_transaction,
    commit_transaction,
    undo: struct { actor: Actor, count: u32 },
    redo: struct { actor: Actor, count: u32 },
};

/// Navigation the server carries out with the index and language servers. Documents ignore
/// these; the server intercepts them.
pub const NavCommand = enum {
    definition,
    type_definition,
    implementation,
    references,
    /// Symbols of the current file, in a picker.
    document_symbols,
    /// Symbols of the workspace, in a picker that queries as you type.
    workspace_symbols,
    /// Text search over the workspace, in a picker that queries as you type.
    grep,
    /// The open buffers, in a picker.
    buffers,
    /// The workspace's files, in a picker.
    files,
    hover,
    jump_back,
    jump_forward,
    /// Open the `path:line:col` under the cursor.
    file_at_cursor,
    /// Previous / next command prompt in captured output.
    prev_prompt,
    next_prompt,
};

/// A line of input the server asks for; what it does with the line depends on the kind.
pub const PromptRequest = enum {
    /// `:`.
    command,
    /// Vim `:` in visual mode: a command line starting with the selection's line range.
    command_on_selection,
    /// `/`.
    search_forward,
    /// `?`.
    search_backward,
    /// Helix `s`.
    select_regex,
    /// Helix `S`.
    split_regex,
};

/// What dialects emit and documents execute.
pub const Command = union(enum) {
    select: SelectionTransform,
    edit: EditCommand,
    history: HistoryCommand,
    set_mode: Mode,
    navigate: NavCommand,
    /// Opens a prompt; the server handles it, as `navigate`.
    prompt: PromptRequest,
    /// Runs a command line, as typed after `:`; the server handles it. Static text.
    ex: []const u8,
    /// Helix `*`, Vim `*` / `#`: the search register becomes the primary selection's text
    /// (`word`: the word under the cursor, matched as a whole word), searched in `dir`.
    search_from_selection: struct { word: bool, dir: Direction },

    pub fn eql(a: Command, b: Command) bool {
        return deepEql(a, b);
    }

    /// As Rust's `Debug` (`Select(MoveGrapheme { dir: Forward, count: 1, behavior: Move })`),
    /// which the dialect fixtures record.
    pub fn format(c: Command, w: *Writer) Writer.Error!void {
        try debugValue(w, c);
    }
};

fn deepEql(a: anytype, b: @TypeOf(a)) bool {
    const T = @TypeOf(a);
    switch (@typeInfo(T)) {
        .@"union" => {
            if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
            switch (a) {
                inline else => |payload, tag| return deepEql(payload, @field(b, @tagName(tag))),
            }
        },
        .@"struct" => |s| {
            inline for (s.field_names) |name| if (!deepEql(@field(a, name), @field(b, name))) return false;
            return true;
        },
        .optional => {
            if (a == null or b == null) return a == null and b == null;
            return deepEql(a.?, b.?);
        },
        .pointer => return std.mem.eql(u8, a, b),
        else => return a == b,
    }
}

/// `snake_case` as `UpperCamelCase`.
fn writeCamel(w: *Writer, name: []const u8) Writer.Error!void {
    var upper = true;
    for (name) |ch| {
        if (ch == '_') {
            upper = true;
            continue;
        }
        try w.writeByte(if (upper) std.ascii.toUpper(ch) else ch);
        upper = false;
    }
}

/// A code point as Rust's `char` `Debug`: `'x'`, with Rust's escapes for quotes, backslash
/// and the common controls, `\u{..}` for other controls.
fn debugChar(w: *Writer, cp: u21) Writer.Error!void {
    try w.writeByte('\'');
    try escapeChar(w, cp, '\'');
    try w.writeByte('\'');
}

fn escapeChar(w: *Writer, cp: u21, quote: u8) Writer.Error!void {
    switch (cp) {
        '\t' => try w.writeAll("\\t"),
        '\r' => try w.writeAll("\\r"),
        '\n' => try w.writeAll("\\n"),
        '\\' => try w.writeAll("\\\\"),
        0 => try w.writeAll("\\0"),
        else => {
            if (cp == quote) {
                try w.writeByte('\\');
                try w.writeByte(quote);
            } else if (cp < 0x20 or cp == 0x7F) {
                try w.print("\\u{{{x}}}", .{cp});
            } else {
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
                try w.writeAll(buf[0..n]);
            }
        },
    }
}

/// Field names whose `u21` values are characters (Rust `char`), not numbers.
fn isCharField(name: []const u8) bool {
    const names = [_][]const u8{ "ch", "open", "close", "register" };
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn debugField(w: *Writer, name: []const u8, value: anytype) Writer.Error!void {
    const T = @TypeOf(value);
    if (T == u21 and isCharField(name)) return debugChar(w, value);
    if (T == ?u21 and isCharField(name)) {
        if (value) |c| {
            try w.writeAll("Some(");
            try debugChar(w, c);
            return w.writeByte(')');
        }
        return w.writeAll("None");
    }
    return debugValue(w, value);
}

fn debugValue(w: *Writer, value: anytype) Writer.Error!void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .@"enum" => try writeCamel(w, @tagName(value)),
        .bool => try w.writeAll(if (value) "true" else "false"),
        .int => try w.print("{d}", .{value}),
        .pointer => {
            try w.writeByte('"');
            var it = std.unicode.Utf8View.initUnchecked(value).iterator();
            while (it.nextCodepoint()) |cp| try escapeChar(w, cp, '"');
            try w.writeByte('"');
        },
        .optional => if (value) |v| {
            try w.writeAll("Some(");
            try debugValue(w, v);
            try w.writeByte(')');
        } else try w.writeAll("None"),
        .@"union" => switch (value) {
            inline else => |payload, tag| {
                const name = @tagName(tag);
                const P = @TypeOf(payload);
                if (T == EditCommand and (tag == .insert_text or tag == .insert_char)) {
                    try w.writeAll("InsertText(\"");
                    if (tag == .insert_char) {
                        try escapeChar(w, payload, '"');
                    } else {
                        var it = std.unicode.Utf8View.initUnchecked(payload).iterator();
                        while (it.nextCodepoint()) |cp| try escapeChar(w, cp, '"');
                    }
                    return w.writeAll("\")");
                }
                if (T == TextObject and tag == .surrounding_pair) {
                    try w.writeAll("SurroundingPair(");
                    try debugChar(w, payload.open);
                    try w.writeAll(", ");
                    try debugChar(w, payload.close);
                    return w.writeByte(')');
                }
                try writeCamel(w, name);
                if (P == void) return;
                if (@typeInfo(P) == .@"struct") {
                    try w.writeAll(" { ");
                    inline for (@typeInfo(P).@"struct".field_names, 0..) |fname, i| {
                        if (i > 0) try w.writeAll(", ");
                        try w.writeAll(fname ++ ": ");
                        try debugField(w, fname, @field(payload, fname));
                    }
                    try w.writeAll(" }");
                } else {
                    try w.writeByte('(');
                    try debugField(w, if (P == u21) "ch" else name, payload);
                    try w.writeByte(')');
                }
            },
        },
        .@"struct" => @compileError("unexpected struct " ++ @typeName(T)),
        else => @compileError("unexpected " ++ @typeName(T)),
    }
}

const testing = std.testing;

fn expectDebug(want: []const u8, c: Command) !void {
    var buf: [256]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try c.format(&w);
    try testing.expectEqualStrings(want, w.buffered());
}

test "formats as Rust's Debug" {
    try expectDebug("Select(MoveGrapheme { dir: Forward, count: 1, behavior: Move })", .{ .select = .{ .move_grapheme = .{ .dir = .forward, .count = 1, .behavior = .move } } });
    try expectDebug("Select(GotoLine { line_1_based: None, behavior: Extend })", .{ .select = .{ .goto_line = .{ .line_1_based = null, .behavior = .extend } } });
    try expectDebug("Select(TextObject { object: SurroundingPair('(', ')'), scope: Inside })", .{ .select = .{ .text_object = .{ .object = .{ .surrounding_pair = .{ .open = '(', .close = ')' } }, .scope = .inside } } });
    try expectDebug("Select(TextObject { object: Word(LongWord), scope: Around })", .{ .select = .{ .text_object = .{ .object = .{ .word = .long_word }, .scope = .around } } });
    try expectDebug("Select(VimWordMotion { motion: NextStart, kind: Word, count: 2, op_scope: Some(Delete), behavior: Move })", .{ .select = .{ .vim_word_motion = .{ .motion = .next_start, .kind = .word, .count = 2, .op_scope = .delete, .behavior = .move } } });
    try expectDebug("Select(FindChar { ch: '\\'', dir: Backward, inclusive: true, count: 1, behavior: Move })", .{ .select = .{ .find_char = .{ .ch = '\'', .dir = .backward, .inclusive = true, .count = 1, .behavior = .move } } });
    try expectDebug("Select(SelectAll)", .{ .select = .select_all });
    try expectDebug("Select(SelectRegex(\"a+\"))", .{ .select = .{ .select_regex = "a+" } });
    try expectDebug("Prompt(SearchBackward)", .{ .prompt = .search_backward });
    try expectDebug("SearchFromSelection { word: true, dir: Backward }", .{ .search_from_selection = .{ .word = true, .dir = .backward } });
    try expectDebug("Edit(InsertText(\"\\\"é\\n\"))", .{ .edit = .{ .insert_text = "\"é\n" } });
    try expectDebug("Edit(InsertText(\"x\"))", .{ .edit = .{ .insert_char = 'x' } });
    try expectDebug("Edit(DeleteSelection { register: Some('\"') })", .{ .edit = .{ .delete_selection = .{ .register = '"' } } });
    try expectDebug("Edit(DeleteSelection { register: None })", .{ .edit = .{ .delete_selection = .{ .register = null } } });
    try expectDebug("Edit(ReplaceWithChar('\\t'))", .{ .edit = .{ .replace_with_char = '\t' } });
    try expectDebug("Edit(Paste { direction: Forward, register: 'a', count: 3 })", .{ .edit = .{ .paste = .{ .direction = .forward, .register = 'a', .count = 3 } } });
    try expectDebug("Edit(JoinLines { vim: false })", .{ .edit = .{ .join_lines = .{} } });
    try expectDebug("History(Undo { actor: Human, count: 1 })", .{ .history = .{ .undo = .{ .actor = .human, .count = 1 } } });
    try expectDebug("SetMode(Insert)", .{ .set_mode = .insert });
    try expectDebug("Navigate(TypeDefinition)", .{ .navigate = .type_definition });
}

test "eql compares payloads, borrowed text by content" {
    const a: Command = .{ .edit = .{ .insert_text = "ab" } };
    var buf = "ab".*;
    try testing.expect(a.eql(.{ .edit = .{ .insert_text = &buf } }));
    try testing.expect(!a.eql(.{ .edit = .{ .insert_text = "ac" } }));
    try testing.expect(!a.eql(.{ .edit = .{ .insert_char = 'a' } }));
    const g: Command = .{ .select = .{ .goto_line = .{ .line_1_based = 3, .behavior = .move } } };
    try testing.expect(g.eql(g));
    try testing.expect(!g.eql(.{ .select = .{ .goto_line = .{ .line_1_based = null, .behavior = .move } } }));
}
