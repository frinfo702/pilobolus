//! The headless multi-actor document engine on the CRDT `text.Buffer`. Port of
//! `crates/editor_core/src/document.rs`.
//!
//! Two actors edit one shared buffer:
//! - `Actor.human` (`ReplicaId.local`), driving modal commands and selections.
//! - `Actor.external`, merging disk writes (`ReplicaId.agent`) and other outside edits
//!   (`ReplicaId.external_edits`) concurrently.
//!
//! Each has its own undo and redo, which never touch the other's edits.
//!
//! Differences from Rust:
//! - A `Document` keeps its allocator; text it returns is the caller's to free.
//! - An external transaction holds its one edit id rather than a list of them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const rope_ = @import("../rope/rope.zig");
const Rope = rope_.Rope;
const Point = rope_.Point;
const crdt = @import("../text/text.zig");
const Buffer = crdt.Buffer;
const BufferSnapshot = crdt.BufferSnapshot;
const EditSpec = crdt.EditSpec;
const Lamport = crdt.Lamport;
const TransactionId = crdt.TransactionId;
const Operation = crdt.Operation;
const UndoCount = crdt.UndoCount;
const Subscription = crdt.Subscription;
const LineEnding = crdt.LineEnding;
const chars = @import("../unicode/chars.zig");
const diff = @import("../diff/diff.zig");
const display_width = @import("../protocol/width.zig");
const tab_width_default = display_width.tab_width;
const command = @import("command.zig");
const Actor = command.Actor;
const Command = command.Command;
const Direction = command.Direction;
const EditCommand = command.EditCommand;
const HistoryCommand = command.HistoryCommand;
const Mode = command.Mode;
const SelectionTransform = command.SelectionTransform;
const SyntaxProvider = command.SyntaxProvider;
const ByteRange = command.ByteRange;
const g = @import("grapheme.zig");
const selection = @import("selection.zig");
const SelectionRange = selection.SelectionRange;
const SelectionSet = selection.SelectionSet;
const search = @import("search.zig");
const regex_mod = @import("../regex/regex.zig");
const AnchoredSelection = selection.AnchoredSelection;
const syntax = @import("syntax/syntax.zig");
const DocumentSyntax = syntax.DocumentSyntax;
const LanguageId = syntax.LanguageId;
const SyntaxOptions = syntax.SyntaxOptions;
const ParseJob = syntax.ParseJob;
const ParsedTree = syntax.ParsedTree;
const SemanticSpan = @import("../protocol/view.zig").SemanticSpan;
const layout = @import("../protocol/layout.zig");

/// Stored contents and shape of a register.
pub const RegisterValue = struct {
    values: [][]u8,
    linewise: bool,

    fn deinit(v: *RegisterValue, gpa: Allocator) void {
        for (v.values) |s| gpa.free(s);
        gpa.free(v.values);
    }
};

/// Workspace-wide register bank shared across views (including the `'/'` search register).
pub const RegisterBank = struct {
    registers: std.AutoHashMapUnmanaged(u21, RegisterValue) = .empty,
    /// The last search went backward (`?`, Vim `#`): `n` and `N` swap directions.
    search_backward: bool = false,
    /// Bumped whenever `+` or `*` (the system clipboard's registers) is written, which
    /// `clipboard_register` names.
    clipboard_seq: u64 = 0,
    clipboard_register: u21 = '+',

    pub fn deinit(b: *RegisterBank, gpa: Allocator) void {
        var it = b.registers.valueIterator();
        while (it.next()) |v| v.deinit(gpa);
        b.registers.deinit(gpa);
    }

    pub fn get(b: *const RegisterBank, register: u21) ?*const RegisterValue {
        if (register == '_') return null;
        return b.registers.getPtr(register);
    }

    pub fn values(b: *const RegisterBank, register: u21) ?[]const []const u8 {
        const v = b.get(register) orelse return null;
        return v.values;
    }

    /// Stores `vals` (moved in: the slice and each string, from `gpa`).
    pub fn set(b: *RegisterBank, gpa: Allocator, register: u21, vals: [][]u8, linewise: bool) void {
        var value: RegisterValue = .{ .values = vals, .linewise = linewise };
        if (register == '_') return value.deinit(gpa);
        b.put(gpa, register, value);
    }

    fn put(b: *RegisterBank, gpa: Allocator, register: u21, value: RegisterValue) void {
        if (isClipboard(register)) {
            b.clipboard_seq += 1;
            b.clipboard_register = register;
        }
        const entry = b.registers.getOrPut(gpa, register) catch oom();
        if (entry.found_existing) entry.value_ptr.deinit(gpa);
        entry.value_ptr.* = value;
    }

    pub fn isClipboard(register: u21) bool {
        return register == '+' or register == '*';
    }

    /// A register's values as one text, one value per line (from `gpa`), or null if empty.
    pub fn joined(b: *const RegisterBank, gpa: Allocator, register: u21) ?[]u8 {
        const vals = b.values(register) orelse return null;
        if (vals.len == 0) return null;
        return std.mem.join(gpa, "\n", vals) catch oom();
    }

    pub fn searchPattern(b: *const RegisterBank) ?[]const u8 {
        const v = b.registers.getPtr('/') orelse return null;
        if (v.values.len == 0 or v.values[0].len == 0) return null;
        return v.values[0];
    }

    pub fn setSearchPattern(b: *RegisterBank, gpa: Allocator, query: []const u8) void {
        const vals = gpa.alloc([]u8, 1) catch oom();
        vals[0] = gpa.dupe(u8, query) catch oom();
        b.put(gpa, '/', .{ .values = vals, .linewise = false });
    }
};

/// Selections to restore around a transaction.
const Checkpoint = struct {
    selections: []AnchoredSelection,
    primary_index: usize,

    fn clone(c: *const Checkpoint, gpa: Allocator) Checkpoint {
        return .{ .selections = gpa.dupe(AnchoredSelection, c.selections) catch oom(), .primary_index = c.primary_index };
    }

    fn deinit(c: *Checkpoint, gpa: Allocator) void {
        gpa.free(c.selections);
    }
};

const UndoCheckpoints = struct { pre: Checkpoint, post: Checkpoint };

/// Per-view cursor, mode, and transaction grouping, apart from the shared `Document` text.
pub const ViewContext = struct {
    anchored_selections: []AnchoredSelection,
    primary_index: usize,
    mode: Mode,
    open_tx_depth: u32 = 0,
    active_tx_id: ?TransactionId = null,
    pending_tx_pre_selections: ?Checkpoint = null,
    syntax_expansion_stack: std.ArrayList(SelectionSet) = .empty,
    /// `RegisterBank.clipboard_seq` after the view's last `kill`, which the next may add to;
    /// null when that deleted nothing.
    kill_seq: ?u64 = null,

    fn fromSnapshot(gpa: Allocator, snapshot: *const BufferSnapshot) ViewContext {
        var initial: SelectionSet = .point(gpa, 0);
        defer initial.deinit(gpa);
        initial.ensureInvariants(snapshot.asRope(), .normal);
        const anchored = initial.intoAnchored(gpa, snapshot);
        return .{ .anchored_selections = anchored.selections, .primary_index = anchored.primary_index, .mode = .normal };
    }

    pub fn deinit(ctx: *ViewContext, gpa: Allocator) void {
        gpa.free(ctx.anchored_selections);
        if (ctx.pending_tx_pre_selections) |*p| p.deinit(gpa);
        ctx.clearExpansionStack(gpa);
        ctx.syntax_expansion_stack.deinit(gpa);
    }

    fn clearExpansionStack(ctx: *ViewContext, gpa: Allocator) void {
        for (ctx.syntax_expansion_stack.items) |*s| s.deinit(gpa);
        ctx.syntax_expansion_stack.clearRetainingCapacity();
    }

    fn setAnchored(ctx: *ViewContext, gpa: Allocator, anchored: SelectionSet.Anchored) void {
        gpa.free(ctx.anchored_selections);
        ctx.anchored_selections = anchored.selections;
        ctx.primary_index = anchored.primary_index;
    }

    fn checkpoint(ctx: *const ViewContext, gpa: Allocator) Checkpoint {
        return .{ .selections = gpa.dupe(AnchoredSelection, ctx.anchored_selections) catch oom(), .primary_index = ctx.primary_index };
    }

    fn restore(ctx: *ViewContext, gpa: Allocator, c: *const Checkpoint) void {
        ctx.setAnchored(gpa, .{ .selections = gpa.dupe(AnchoredSelection, c.selections) catch oom(), .primary_index = c.primary_index });
    }
};

const ExternalTransaction = struct {
    id: u64,
    edit_id: Lamport,
};

pub const ExternalEdit = struct { start: usize, end: usize, text: []const u8 };

pub const ExternalEditError = error{ ReversedRange, PastEnd, SplitsChar, Overlap };

/// A headless CRDT document with multi-cursor selections and actor-isolated undo/redo.
pub const Document = struct {
    gpa: Allocator,
    buffer: Buffer,
    default_view: ViewContext,
    default_registers: RegisterBank = .{},
    syntax: ?SyntaxProvider = null,
    doc_syntax: DocumentSyntax,
    syntax_sub: Subscription(usize),
    tab_width: u8 = tab_width_default,
    insert_spaces: bool = true,
    /// Enter and `o`/`O` keep the line's indentation (one unit more after an opening
    /// bracket), and a closing bracket typed on a blank line takes one unit back. Off by
    /// default so that the editing engine on its own inserts exactly what it is told.
    auto_indent: bool = false,
    /// Typing an opening bracket or quote inserts its closing partner, typing a closing
    /// bracket or quote before the same character steps over it, and Backspace between an
    /// empty pair deletes both. Off by default; the server turns it on from config.
    auto_pairs: bool = false,
    /// A line starting with this ends a paragraph and is never part of one: the cell
    /// markers of a buffer shown as cells. The server sets it.
    paragraph_stop: []const u8 = "",
    /// How the view running a command wraps lines, for `move_visual_line`; null moves by
    /// lines. The server sets it.
    visual_wrap: ?layout.Wrap = null,

    // Human modal transaction tracking.
    human_undo_selections: std.AutoHashMapUnmanaged(TransactionId, UndoCheckpoints) = .empty,
    /// Set by a human undo; the next committed transaction clears the buffer's redo stack.
    human_redo_pending: bool = false,

    // External actor tracking.
    disk_buffer: Buffer,
    /// Stamps disk writes, which reach `buffer` and `disk_buffer` alike.
    external_clock: Lamport,
    /// Stamps the other outside edits, which reach `buffer` alone. Under `agent` they would
    /// leave gaps in the `agent` operations `disk_buffer` holds, while its version, counting
    /// per replica, would claim them: a disk write made after them would then be placed as
    /// if its author had seen them, and land on the wrong text.
    external_edit_clock: Lamport,
    next_external_tx_id: u64 = 1,
    external_undo_stack: std.ArrayList(ExternalTransaction) = .empty,
    external_redo_stack: std.ArrayList(ExternalTransaction) = .empty,

    /// A document of `initial_text`.
    pub fn init(gpa: Allocator, initial_text: []const u8) Document {
        var buffer: Buffer = .init(gpa, .local, crdt.BufferId.init(1) catch unreachable, initial_text);
        // No wall-clock grouping: modal command and insert sessions alone decide what one
        // undo takes back.
        buffer.setGroupInterval(0);
        const syntax_sub = buffer.subscribe(gpa);
        const disk_buffer = buffer.branch(gpa);
        const default_view: ViewContext = .fromSnapshot(gpa, &buffer.snapshot);
        var external_clock: Lamport = .init(.agent);
        external_clock.observe(buffer.lamport_clock);
        var external_edit_clock: Lamport = .init(.external_edits);
        external_edit_clock.observe(buffer.lamport_clock);
        return .{
            .gpa = gpa,
            .buffer = buffer,
            .default_view = default_view,
            .doc_syntax = .init(.{}),
            .syntax_sub = syntax_sub,
            .disk_buffer = disk_buffer,
            .external_clock = external_clock,
            .external_edit_clock = external_edit_clock,
        };
    }

    pub fn deinit(d: *Document) void {
        const gpa = d.gpa;
        d.default_view.deinit(gpa);
        d.default_registers.deinit(gpa);
        d.doc_syntax.deinit(gpa);
        d.syntax_sub.deinit(gpa);
        var it = d.human_undo_selections.valueIterator();
        while (it.next()) |e| {
            e.pre.deinit(gpa);
            e.post.deinit(gpa);
        }
        d.human_undo_selections.deinit(gpa);
        d.external_undo_stack.deinit(gpa);
        d.external_redo_stack.deinit(gpa);
        d.disk_buffer.deinit(gpa);
        d.buffer.deinit(gpa);
    }

    pub fn setSyntaxProvider(d: *Document, provider: ?SyntaxProvider) void {
        d.syntax = provider;
    }

    /// Sets the tree-sitter language for highlighting and syntax selections. The tree is
    /// built by the next `takeParseJob` (or `parseSyntaxNow`).
    pub fn setLanguage(d: *Document, lang: ?LanguageId) void {
        d.doc_syntax.setLanguage(lang);
    }

    pub fn language(d: *const Document) ?LanguageId {
        return d.doc_syntax.language;
    }

    pub fn setSyntaxOptions(d: *Document, options: SyntaxOptions) void {
        d.doc_syntax.setOptions(options);
    }

    /// Hands out a reparse of the current text when the syntax tree is stale. Edits never
    /// parse inline; run the job anywhere and pass the result to `finishParse`.
    pub fn takeParseJob(d: *Document) ?ParseJob {
        return d.doc_syntax.takeParseJob(d.gpa, d.rope());
    }

    /// Installs a finished parse. False when the result is obsolete.
    pub fn finishParse(d: *Document, parsed: ParsedTree) bool {
        return d.doc_syntax.finishParse(parsed);
    }

    /// Takes back a parse job that will never run.
    pub fn cancelParse(d: *Document, job: ParseJob) void {
        d.doc_syntax.cancelParse(d.gpa, job);
    }

    /// Brings the syntax tree up to date on the calling thread (tests and tools).
    pub fn parseSyntaxNow(d: *Document) void {
        while (d.takeParseJob()) |job| _ = d.finishParse(job.run(d.gpa));
    }

    pub fn syntaxOptions(d: *const Document) SyntaxOptions {
        return d.doc_syntax.options;
    }

    /// Highlight spans for logical lines `start_line..end_line`; free with
    /// `syntax.freeLines`.
    pub fn highlightLines(d: *const Document, start_line: u32, end_line: u32) [][]SemanticSpan {
        return d.doc_syntax.highlightLines(d.gpa, d.rope(), start_line, end_line);
    }

    fn needsSyntaxSync(d: *const Document) bool {
        return d.doc_syntax.options.enabled and d.doc_syntax.language != null;
    }

    /// The text before a mutation, when the syntax tree will need its edits.
    fn ropeBeforeMutation(d: *const Document) ?Rope {
        return if (d.needsSyntaxSync()) d.rope().clone(d.gpa) else null;
    }

    fn syncSyntaxAfterMutation(d: *Document, old_rope: ?Rope) void {
        var patch = d.syntax_sub.consume();
        defer patch.deinit(d.gpa);
        if (old_rope) |old| {
            var o = old;
            defer o.deinit(d.gpa);
            d.doc_syntax.applyPatch(d.gpa, &o, d.rope(), patch.items());
        }
    }

    pub fn setTabConfig(d: *Document, tab_width: u8, insert_spaces: bool) void {
        d.tab_width = std.math.clamp(tab_width, 1, 16);
        d.insert_spaces = insert_spaces;
    }

    pub fn setAutoIndent(d: *Document, on: bool) void {
        d.auto_indent = on;
    }

    /// Turns automatic bracket and quote pairing on or off.
    pub fn setAutoPairs(d: *Document, on: bool) void {
        d.auto_pairs = on;
    }

    /// One level of indentation.
    fn indentUnit(d: *const Document, arena: Allocator) []const u8 {
        return if (d.insert_spaces) repeat(arena, " ", @max(d.tab_width, 1)) else "\t";
    }

    /// The text; the caller frees it.
    pub fn text(d: *const Document, gpa: Allocator) []u8 {
        return d.buffer.snapshot.text(gpa);
    }

    pub fn len(d: *const Document) usize {
        return d.buffer.snapshot.len();
    }

    pub fn isEmpty(d: *const Document) bool {
        return d.buffer.snapshot.isEmpty();
    }

    pub fn mode(d: *const Document) Mode {
        return d.default_view.mode;
    }

    pub fn rope(d: *const Document) *const Rope {
        return d.buffer.snapshot.asRope();
    }

    pub fn snapshot(d: *const Document) *const BufferSnapshot {
        return &d.buffer.snapshot;
    }

    /// The last known disk text, tracked by the disk branch; the caller frees it.
    pub fn diskText(d: *const Document, gpa: Allocator) []u8 {
        return d.disk_buffer.snapshot.text(gpa);
    }

    /// Whether the buffer differs from the last known disk branch.
    pub fn isDirty(d: *const Document) bool {
        return d.buffer.snapshot.hasEditsSince(&d.disk_buffer.snapshot.version);
    }

    /// Resets the disk branch to the buffer (after saving).
    pub fn resetDiskSnapshotToBuffer(d: *Document) void {
        d.disk_buffer.deinit(d.gpa);
        d.disk_buffer = d.buffer.branch(d.gpa);
    }

    /// `:e!`: makes the buffer `disk_text` again (the file's content) as one human edit, so
    /// that `u` brings the changes back, and marks it clean. Only the changed lines are
    /// replaced, so cursors elsewhere stay put.
    pub fn revertFor(d: *Document, ctx: *ViewContext, disk_text: []const u8) void {
        var arena_state: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena_state.deinit();
        const hunks = computeLineDiffHunks(arena_state.allocator(), &d.buffer.snapshot, disk_text);
        d.commitHumanEditsPreserveAnchorsFor(ctx, hunks);
        d.resetDiskSnapshotToBuffer();
    }

    /// A fresh view starting at the document's last active cursor, in normal mode.
    pub fn newViewContext(d: *const Document) ViewContext {
        var ctx: ViewContext = .{
            .anchored_selections = d.gpa.dupe(AnchoredSelection, d.default_view.anchored_selections) catch oom(),
            .primary_index = d.default_view.primary_index,
            .mode = .normal,
        };
        d.reconcileSelectionsFor(&ctx);
        return ctx;
    }

    /// Closes a view: commits its open transactions and remembers its cursor as where the
    /// next view starts.
    pub fn closeViewContext(d: *Document, ctx: *ViewContext) void {
        while (ctx.open_tx_depth > 0) d.applyHistoryCommandFor(ctx, .commit_transaction);
        ctx.mode = .normal;
        ctx.clearExpansionStack(d.gpa);
        d.reconcileSelectionsFor(ctx);
        d.default_view.setAnchored(d.gpa, .{
            .selections = d.gpa.dupe(AnchoredSelection, ctx.anchored_selections) catch oom(),
            .primary_index = ctx.primary_index,
        });
        d.default_view.mode = .normal;
    }

    /// Collapses the view's selections to one cursor at byte `offset` (clamped to the text),
    /// as a jump to a location does.
    pub fn setCursorFor(d: *Document, ctx: *ViewContext, offset: usize) void {
        const r = d.rope();
        var set: SelectionSet = .point(d.gpa, @min(offset, r.len()));
        defer set.deinit(d.gpa);
        set.ensureInvariants(r, ctx.mode);
        ctx.setAnchored(d.gpa, set.intoAnchored(d.gpa, &d.buffer.snapshot));
        ctx.clearExpansionStack(d.gpa);
    }

    /// The view's selections resolved in the current text; the caller owns them.
    pub fn selectionsFor(d: *const Document, ctx: *const ViewContext) SelectionSet {
        return .fromAnchored(d.gpa, ctx.anchored_selections, ctx.primary_index, &d.buffer.snapshot, ctx.mode);
    }

    /// The human selections resolved in the current text; the caller owns them.
    pub fn selections(d: *const Document) SelectionSet {
        return d.selectionsFor(&d.default_view);
    }

    pub fn registerValues(d: *const Document, register: u21) ?[]const []const u8 {
        return d.default_registers.values(register);
    }

    /// Executes one command on `ctx` with `registers`.
    pub fn executeFor(d: *Document, ctx: *ViewContext, registers: *RegisterBank, cmd: Command) void {
        switch (cmd) {
            .set_mode => |m| {
                ctx.mode = m;
                d.reconcileSelectionsFor(ctx);
            },
            .select => |t| d.applySelectionTransformFor(ctx, registers, t),
            .edit => |e| d.applyEditCommandFor(ctx, registers, e),
            .history => |h| d.applyHistoryCommandFor(ctx, h),
            // The server handles navigation, prompts and command lines before commands reach the document.
            .navigate, .prompt, .ex => {},
            .search_from_selection => |m| d.searchFromSelectionFor(ctx, registers, m.word, m.dir),
        }
    }

    pub fn executeAllFor(d: *Document, ctx: *ViewContext, registers: *RegisterBank, cmds: []const Command) void {
        for (cmds) |cmd| d.executeFor(ctx, registers, cmd);
    }

    /// Executes one command on the default view.
    pub fn execute(d: *Document, cmd: Command) void {
        d.executeAll(&.{cmd});
    }

    /// Executes commands in order on the default view.
    pub fn executeAll(d: *Document, cmds: []const Command) void {
        // As Rust, which must move the view out: a fresh one stands in meanwhile.
        var ctx = d.default_view;
        d.default_view = .fromSnapshot(d.gpa, &d.buffer.snapshot);
        var regs = d.default_registers;
        d.default_registers = .{};
        d.executeAllFor(&ctx, &regs, cmds);
        d.default_view.deinit(d.gpa);
        d.default_view = ctx;
        d.default_registers.deinit(d.gpa);
        d.default_registers = regs;
    }

    /// Replaces the view's selections with `set` (moved in), fixed up for its mode.
    pub fn setSelectionsFor(d: *const Document, ctx: *ViewContext, set: SelectionSet) void {
        var checked = set;
        defer checked.deinit(d.gpa);
        checked.ensureInvariants(d.rope(), ctx.mode);
        ctx.setAnchored(d.gpa, checked.intoAnchored(d.gpa, &d.buffer.snapshot));
    }

    fn reconcileSelectionsFor(d: *const Document, ctx: *ViewContext) void {
        var resolved = d.selectionsFor(ctx);
        defer resolved.deinit(d.gpa);
        ctx.setAnchored(d.gpa, resolved.intoAnchored(d.gpa, &d.buffer.snapshot));
    }

    fn reconcileDefaultView(d: *Document) void {
        d.reconcileSelectionsFor(&d.default_view);
    }

    fn applySelectionTransformFor(d: *Document, ctx: *ViewContext, registers: *const RegisterBank, requested: SelectionTransform) void {
        const gpa = d.gpa;
        // Without a view's wrapping, rows are lines.
        const transform: SelectionTransform = switch (requested) {
            .move_visual_line => |m| if (d.visual_wrap == null) .{ .move_line = .{ .dir = m.dir, .count = m.count, .behavior = m.behavior } } else requested,
            else => requested,
        };
        const is_expand = transform == .expand_syntax;
        const is_shrink = transform == .shrink_syntax;
        if (!is_expand and !is_shrink) ctx.clearExpansionStack(gpa);
        const r_ = d.rope();
        var current = d.selectionsFor(ctx);
        defer current.deinit(gpa);
        var prev = current.clone(gpa);
        var prev_kept = false;
        defer if (!prev_kept) prev.deinit(gpa);
        const tab_size: u32 = @max(d.tab_width, 1);
        const insert_mode = ctx.mode == .insert;

        var next = current.clone(gpa);
        const rs = next.ranges.items;
        switch (transform) {
            .move_grapheme => |m| {
                const extend = m.behavior == .extend;
                for (rs) |*r| {
                    const cur = r.cursor(r_);
                    const target = switch (m.dir) {
                        .forward => blk: {
                            const n = g.nthNextGraphemeBoundary(r_, cur, m.count);
                            break :blk if (!extend and n == r_.len() and !r_.isEmpty()) g.prevGraphemeBoundary(r_, r_.len()) else n;
                        },
                        .backward => g.nthPrevGraphemeBoundary(r_, cur, m.count),
                    };
                    r.* = r.putCursor(r_, target, extend);
                }
                next.normalize();
            },
            .move_line => |m| {
                const extend = m.behavior == .extend;
                const max_row = r_.maxPoint().row;
                for (rs) |*r| {
                    const cur = r.cursor(r_);
                    const row = r_.offsetToPoint(cur).row;
                    const goal_col = r.goal_column orelse g.displayColumnWithTab(r_, cur, tab_size);
                    const target_row = switch (m.dir) {
                        .forward => @min(row +| m.count, max_row),
                        .backward => row -| m.count,
                    };
                    const line = g.lineContentRange(r_, target_row);
                    const raw_target = g.offsetAtDisplayColumnCoveringWithTab(r_, target_row, goal_col, tab_size) orelse line.end;
                    const target = if (!insert_mode and raw_target == line.end and line.end > line.start)
                        g.prevGraphemeBoundary(r_, line.end)
                    else
                        raw_target;
                    var moved = r.putCursor(r_, target, extend);
                    moved.goal_column = goal_col;
                    r.* = moved;
                }
                next.normalize();
            },
            .move_visual_line => |m| {
                for (rs) |*r| r.* = movedVisualRow(gpa, r_, r.*, m, d.visual_wrap.?, insert_mode);
                next.normalize();
            },
            .move_word_start => |m| d.applyWordMotion(&next, switch (m.dir) {
                .forward => .{ .next_start = m.kind },
                .backward => .{ .prev_start = m.kind },
            }, m.count, m.behavior),
            .move_word_end => |m| d.applyWordMotion(&next, switch (m.dir) {
                .forward => .{ .next_end = m.kind },
                .backward => .{ .prev_end = m.kind },
            }, m.count, m.behavior),
            .goto_line_start => |m| {
                const extend = m.behavior == .extend;
                for (rs) |*r| {
                    const cur = r.cursor(r_);
                    const start = g.lineContentRange(r_, r_.offsetToPoint(cur).row).start;
                    r.* = if (extend and insert_mode and r.isEmpty()) .init(cur, start) else r.putCursor(r_, start, extend);
                }
                next.normalize();
            },
            .goto_first_non_blank => |m| {
                const extend = m.behavior == .extend;
                for (rs) |*r| {
                    const cur = r.cursor(r_);
                    const line = g.lineContentRange(r_, r_.offsetToPoint(cur).row);
                    const pos = skipBlanks(r_, line.start, line.end);
                    const target = if (pos == line.end and line.end > line.start) g.prevGraphemeBoundary(r_, line.end) else pos;
                    r.* = if (extend and insert_mode and r.isEmpty()) .init(cur, target) else r.putCursor(r_, target, extend);
                }
                next.normalize();
            },
            .goto_line_end => |m| {
                const extend = m.behavior == .extend;
                for (rs) |*r| {
                    const line = g.lineContentRange(r_, r_.offsetToPoint(r.cursor(r_)).row);
                    // An insert-mode motion puts the point after the last character; a
                    // normal-mode one puts it on it. An operator's Extend must still stop
                    // before the newline (putCursor makes the end inclusive).
                    const target = if (insert_mode and !extend) line.end else if (line.end > line.start) g.prevGraphemeBoundary(r_, line.end) else line.end;
                    r.* = if (line.end == line.start and extend and insert_mode and r.isEmpty())
                        .point(line.start)
                    else
                        r.putCursor(r_, target, extend);
                }
                next.normalize();
            },
            .goto_line => |m| {
                const extend = m.behavior == .extend;
                const max_row = r_.maxPoint().row;
                const target_row = if (m.line_1_based) |l| @min(l -| 1, max_row) else max_row;
                const start = g.lineContentRange(r_, target_row).start;
                for (rs) |*r| r.* = r.putCursor(r_, start, extend);
                next.normalize();
            },
            .goto_document_end => |m| {
                const extend = m.behavior == .extend;
                const line = g.lineContentRange(r_, r_.maxPoint().row);
                const target = if (line.end > line.start) g.prevGraphemeBoundary(r_, line.end) else line.end;
                for (rs) |*r| r.* = r.putCursor(r_, target, extend);
                next.normalize();
            },
            .find_char => |m| {
                const extend = m.behavior == .extend;
                for (rs) |*r| {
                    const cur = r.cursor(r_);
                    if (g.findCharOffset(r_, cur, m.ch, m.dir, m.inclusive, m.count)) |target| {
                        r.* = if (extend and insert_mode and r.isEmpty() and m.dir == .backward)
                            .init(cur, target)
                        else
                            r.putCursor(r_, target, extend);
                    }
                }
                next.normalize();
            },
            .goto_matching_bracket => |m| {
                const extend = m.behavior == .extend;
                for (rs) |*r| {
                    if (g.findMatchingBracket(r_, r.cursor(r_))) |target| r.* = r.putCursor(r_, target, extend);
                }
                next.normalize();
            },
            .select_line => |m| {
                // Helix `extend_line_below`: select the lines the range touches, or extend
                // by `count` more lines when they are already fully selected.
                const count = @max(m.count, 1);
                const max_row = r_.maxPoint().row;
                for (rs) |*r| {
                    const start_row = r_.offsetToPoint(r.from()).row;
                    const last = if (r.isEmpty()) r.to() else g.prevGraphemeBoundary(r_, r.to());
                    const end_row = r_.offsetToPoint(last).row;
                    const start = lineOffset(r_, max_row, start_row);
                    const end = lineOffset(r_, max_row, end_row + 1);
                    const extra = if (r.from() == start and r.to() == end) count else count - 1;
                    const new_end_row = @min(end_row +| extra, max_row);
                    r.* = .init(start, lineOffset(r_, max_row, new_end_row + 1));
                }
                next.normalize();
            },
            .select_lines => |m| {
                // Vim linewise operators: the cursor's line, then `count - 1` below it.
                // No "already selected" extension; an empty line must stay one line.
                const count = @max(m.count, 1);
                const max_row = r_.maxPoint().row;
                for (rs) |*r| {
                    const row = r_.offsetToPoint(r.cursor(r_)).row;
                    const last = @min(row +| (count - 1), max_row);
                    r.* = .init(lineOffset(r_, max_row, row), lineOffset(r_, max_row, last + 1));
                }
                next.normalize();
            },
            .select_to_line_end => |m| {
                const count = @max(m.count, 1);
                const max_row = r_.maxPoint().row;
                for (rs) |*r| {
                    const cur = r.cursor(r_);
                    const row = r_.offsetToPoint(cur).row;
                    const target = @min(row +| (count - 1), max_row);
                    const end = g.lineContentRange(r_, target).end;
                    r.* = .init(@min(cur, end), end);
                }
                next.normalize();
            },
            .select_all => {
                next.deinit(gpa);
                next = .single(gpa, .init(0, r_.len()));
            },
            .text_object => |t| {
                for (rs) |*r| {
                    const cur = r.cursor(r_);
                    const found: ?ByteRange = switch (t.object) {
                        .word => |kind| g.wordTextObject(r_, cur, kind, t.scope),
                        .surrounding_pair => |p| g.surroundingPairTextObject(r_, cur, p.open, p.close, t.scope),
                        .paragraph => g.paragraphTextObject(r_, cur, t.scope, d.paragraph_stop),
                        .syntax => |kind| (if (d.syntax) |s| s.syntaxObjectRange(r_, cur, kind, t.scope) else null) orelse
                            d.doc_syntax.syntaxObjectRange(r_, cur, kind, t.scope),
                    };
                    if (found) |f| r.* = .init(f.start, f.end);
                }
                next.normalize();
            },
            .expand_syntax => {
                for (rs) |*r| {
                    const range: ByteRange = .{ .start = r.from(), .end = r.to() };
                    if ((if (d.syntax) |s| s.expandSyntaxSelection(r_, range) else null) orelse
                        d.doc_syntax.expandSyntaxSelection(range)) |f| r.* = .init(f.start, f.end);
                }
                next.normalize();
            },
            .shrink_syntax => {
                for (rs) |*r| {
                    const range: ByteRange = .{ .start = r.from(), .end = r.to() };
                    if ((if (d.syntax) |s| s.shrinkSyntaxSelection(r_, range) else null) orelse
                        d.doc_syntax.shrinkSyntaxSelection(range)) |f| r.* = .init(f.start, f.end);
                }
                next.normalize();
            },
            .collapse_to_cursor => {
                for (rs) |*r| r.* = .point(r.cursor(r_));
                next.normalize();
            },
            .place_point_at_start => {
                for (rs) |*r| r.* = .point(r.from());
                next.normalize();
            },
            .place_point_at_end => {
                for (rs) |*r| {
                    // The block cursor on an empty line covers its line break: stay before it.
                    const line = g.lineContentRange(r_, r_.offsetToPoint(r.from()).row);
                    const on_empty = line.start == line.end and r.from() == line.start and r.to() == g.nextGraphemeBoundary(r_, line.end);
                    r.* = .point(if (on_empty) line.end else r.to());
                }
                next.normalize();
            },
            .flip_direction => {
                for (rs) |*r| r.* = r.flip();
                next.normalize();
            },
            .keep_primary_only => next.intoSingle(),
            .copy_selection_vertical => |m| {
                next.deinit(gpa);
                next = copySelectionVertical(gpa, r_, &current, m.dir, m.count, tab_size);
            },
            .split_selection_on_newlines => next.transformMany(gpa, r_, splitOnNewlines),
            .select_regex, .split_regex => |pattern| {
                var re = search.compile(gpa, pattern) catch {
                    next.deinit(gpa);
                    return;
                };
                defer re.deinit();
                var scratch: search.Scratch = .init(gpa);
                defer scratch.deinit();
                const bytes = r_.toOwnedSlice(gpa);
                defer gpa.free(bytes);
                const c: RegexRanges = .{ .re = &re, .scratch = &scratch, .text = bytes, .split = transform == .split_regex };
                next.transformMany(gpa, &c, RegexRanges.apply);
            },
            .move_grapheme_on_line => |m| {
                const extend = m.behavior == .extend;
                for (rs) |*r| {
                    const cur = r.cursor(r_);
                    const line = g.lineContentRange(r_, r_.offsetToPoint(cur).row);
                    const max_offset = if (m.clamp_before_eol and line.end > line.start) g.prevGraphemeBoundary(r_, line.end) else line.end;
                    var target = cur;
                    var i: u32 = 0;
                    while (i < m.count) : (i += 1) {
                        switch (m.dir) {
                            .forward => if (target < max_offset) {
                                target = @min(g.nextGraphemeBoundary(r_, target), max_offset);
                            } else break,
                            .backward => if (target > line.start) {
                                target = @max(g.prevGraphemeBoundary(r_, target), line.start);
                            } else break,
                        }
                    }
                    r.* = if (extend and insert_mode and r.isEmpty()) .init(cur, target) else r.putCursor(r_, target, extend);
                }
                next.normalize();
            },
            .vim_word_motion => |m| {
                const extend = m.behavior == .extend;
                for (rs) |*r| {
                    const cur = r.cursor(r_);
                    const target = g.vimWordMotionOffset(r_, cur, m.motion, m.kind, m.count, m.op_scope);
                    r.* = if (m.op_scope != null) switch (m.motion) {
                        .next_start, .next_end => .init(cur, @max(target, cur)),
                        .prev_start => .init(@min(target, cur), cur),
                        .prev_end => .init(@min(target, cur), if (target < cur and cur < r_.len()) g.nextGraphemeBoundary(r_, cur) else cur),
                    } else r.putCursor(r_, target, extend);
                }
                next.normalize();
            },
            .select_line_range => |m| {
                const max_row = r_.maxPoint().row;
                for (rs) |*r| {
                    const cur = r.cursor(r_);
                    const row = r_.offsetToPoint(cur).row;
                    const rows: ?[2]u32 = switch (m.dir) {
                        .forward => if (std.math.add(u32, row, m.count) catch null) |target|
                            (if (target > max_row) null else .{ row, target })
                        else
                            null,
                        .backward => if (std.math.sub(u32, row, m.count) catch null) |target| .{ target, row } else null,
                    };
                    r.* = if (rows) |rw| .init(lineOffset(r_, max_row, rw[0]), lineOffset(r_, max_row, rw[1] + 1)) else .point(cur);
                }
                next.normalize();
            },
            .ensure_linewise_selection => {
                const max_row = r_.maxPoint().row;
                for (rs) |*r| {
                    if (r.anchor <= r.head) {
                        const a_row = r_.offsetToPoint(r.anchor).row;
                        const h_end = if (r.isEmpty()) r.head else g.prevGraphemeBoundary(r_, r.head);
                        const h_row = r_.offsetToPoint(h_end).row;
                        r.* = .init(lineOffset(r_, max_row, a_row), lineOffset(r_, max_row, h_row + 1));
                    } else {
                        const a_row = r_.offsetToPoint(g.prevGraphemeBoundary(r_, r.anchor)).row;
                        const h_row = r_.offsetToPoint(r.head).row;
                        r.* = .init(lineOffset(r_, max_row, a_row + 1), lineOffset(r_, max_row, h_row));
                    }
                }
                next.normalize();
            },
            .move_paragraph => |m| {
                const extend = m.behavior == .extend;
                for (rs) |*r| {
                    const cur = r.cursor(r_);
                    const target = g.moveParagraphOffset(r_, cur, m.dir, m.count);
                    r.* = if (extend and insert_mode and r.isEmpty()) .init(cur, target) else r.putCursor(r_, target, extend);
                }
                next.normalize();
            },
            .move_point => |m| {
                for (rs) |*r| r.* = movedPoint(r_, r.*, m, tab_size);
                next.normalize();
            },
            inline .search_next, .search_toward => |m, tag| {
                const query = registers.searchPattern() orelse {
                    next.deinit(gpa);
                    return;
                };
                const extend = m.behavior == .extend;
                const dir: Direction = if (tag == .search_toward or !registers.search_backward) m.dir else if (m.dir == .forward) .backward else .forward;
                var searcher = search.Searcher.init(gpa, r_, query) orelse {
                    next.deinit(gpa);
                    return;
                };
                defer searcher.deinit();
                for (rs) |*r| {
                    const cur = r.cursor(r_);
                    // Backward, a match must start before the selection, not the cursor.
                    const from = if (dir == .backward) r.from() else cur;
                    const found = searcher.next(from, dir, m.count) orelse continue;
                    r.* = if (extend and insert_mode and r.isEmpty())
                        .init(cur, found.start)
                    else if (extend)
                        r.putCursor(r_, found.start, true)
                    else
                        .init(found.start, found.end);
                }
                next.normalize();
            },
        }

        if (is_expand and !next.eql(&prev)) {
            ctx.syntax_expansion_stack.append(gpa, prev) catch oom();
            prev_kept = true;
        } else if (is_shrink) {
            if (ctx.syntax_expansion_stack.pop()) |popped| {
                var p = popped;
                const fits = for (p.items()) |r| {
                    if (r.to() > r_.len()) break false;
                } else true;
                if (fits) {
                    next.deinit(gpa);
                    d.setSelectionsFor(ctx, p);
                    return;
                }
                p.deinit(gpa);
            }
        }
        d.setSelectionsFor(ctx, next);
    }

    fn applyWordMotion(d: *const Document, set: *SelectionSet, motion: g.WordMotion, count: u32, behavior: command.MoveBehavior) void {
        const r_ = d.rope();
        const extend = behavior == .extend;
        for (set.ranges.items) |*r| {
            const step = g.wordMoveStep(r_, r.anchor, r.head, count, motion);
            if (extend) {
                const target_range: SelectionRange = .init(step.anchor, step.head);
                const target_cursor = if (step.head == r_.len() and step.anchor == step.head) step.head else target_range.cursor(r_);
                r.* = if (target_cursor == r_.len()) .init(r.anchor, r_.len()) else r.putCursor(r_, target_cursor, true);
            } else {
                r.* = .init(step.anchor, step.head);
            }
        }
        set.normalize();
    }

    fn applyEditCommandFor(d: *Document, ctx: *ViewContext, registers: *RegisterBank, edit: EditCommand) void {
        const gpa = d.gpa;
        ctx.clearExpansionStack(gpa);
        var current = d.selectionsFor(ctx);
        defer current.deinit(gpa);
        const r_ = d.rope();
        const ranges = current.items();
        // Strings the edits point into, until they are applied.
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        switch (edit) {
            .insert_text, .insert_char => {
                var utf8: [4]u8 = undefined;
                const t = switch (edit) {
                    .insert_text => |s| s,
                    .insert_char => |ch| utf8[0 .. std.unicode.utf8Encode(ch, &utf8) catch unreachable],
                    else => unreachable,
                };
                const typed: ?u21 = switch (edit) {
                    .insert_char => |ch| ch,
                    else => null,
                };
                const closer = typed != null and d.auto_indent and isCloseBracket(typed.?);
                const pairing = typed != null and d.auto_pairs and ctx.mode == .insert;
                var edits: std.ArrayList(EditSpec) = .empty;
                const post = arena.alloc(SelectionRange, ranges.len) catch oom();
                var delta: isize = 0;
                var prev_end: usize = 0;
                for (ranges, post) |r, *p| {
                    if (pairing and r.isEmpty()) {
                        const c = typed.?;
                        const next = charAt(r_, r.from());
                        if ((isQuote(c) or isCloseBracket(c)) and next != null and next.? == c) {
                            // Step over a partner already there.
                            prev_end = r.to();
                            p.* = .point(shift(r.from(), delta + 1));
                            continue;
                        }
                        if ((isOpenBracket(c) or (isQuote(c) and !prevIsWord(r_, r.from()))) and canPairBefore(next)) {
                            const close_bytes = [_]u8{@intCast(pairCloser(c).?)};
                            const pair_text = std.mem.concat(arena, u8, &.{ t, &close_bytes }) catch oom();
                            edits.append(arena, .{ .start = r.from(), .end = r.from(), .text = pair_text }) catch oom();
                            p.* = .point(shift(r.from(), delta + signed(t.len)));
                            delta += signed(pair_text.len);
                            prev_end = r.to();
                            continue;
                        }
                    }
                    // A closing bracket typed on a blank line takes one indentation unit back,
                    // never reaching into the previous cursor's edit.
                    const start = if (closer and r.isEmpty()) @max(r.from() - d.dedentBefore(r_, r.from()), prev_end) else r.from();
                    prev_end = r.to();
                    edits.append(arena, .{ .start = start, .end = r.to(), .text = t }) catch oom();
                    p.* = .point(shift(start, delta + signed(t.len)));
                    delta += signed(t.len) - signed(r.to() - start);
                }
                d.commitHumanEditsFor(ctx, edits.items, .init(gpa, post, current.primary_index));
            },
            .insert_newline => {
                if (!d.auto_indent) return d.applyEditCommandFor(ctx, registers, .{ .insert_text = "\n" });
                const unit = d.indentUnit(arena);
                const edits = arena.alloc(EditSpec, ranges.len) catch oom();
                const post = arena.alloc(SelectionRange, ranges.len) catch oom();
                var delta: isize = 0;
                for (ranges, edits, post) |r, *e, *p| {
                    const nl = newlineWithIndent(arena, r_, r.from(), r.to(), unit);
                    e.* = .{ .start = r.from(), .end = r.to(), .text = nl.text };
                    p.* = .point(shift(r.from(), delta + signed(nl.cursor)));
                    delta += signed(nl.text.len) - signed(r.len());
                }
                d.commitHumanEditsFor(ctx, edits, .init(gpa, post, current.primary_index));
            },
            .insert_tab => {
                const tab_size: u32 = @max(d.tab_width, 1);
                const edits = arena.alloc(EditSpec, ranges.len) catch oom();
                const post = arena.alloc(SelectionRange, ranges.len) catch oom();
                var delta: isize = 0;
                for (ranges, edits, post) |r, *e, *p| {
                    const t: []const u8 = if (d.insert_spaces) blk: {
                        const col = g.displayColumnWithTab(r_, r.from(), tab_size);
                        break :blk repeat(arena, " ", tab_size - col % tab_size);
                    } else "\t";
                    p.* = .point(shift(r.from(), delta + signed(t.len)));
                    delta += signed(t.len) - signed(r.len());
                    e.* = .{ .start = r.from(), .end = r.to(), .text = t };
                }
                d.commitHumanEditsFor(ctx, edits, .init(gpa, post, current.primary_index));
            },
            .delete_backward => |m| {
                const deletions = arena.alloc(ByteRange, ranges.len) catch oom();
                const delete_pair = d.auto_pairs and ctx.mode == .insert and m.count == 1;
                for (ranges, deletions) |r, *del| del.* = if (r.isEmpty()) blk: {
                    if (delete_pair and betweenEmptyPair(r_, r.from())) {
                        break :blk .{
                            .start = g.nthPrevGraphemeBoundary(r_, r.from(), 1),
                            .end = g.nthNextGraphemeBoundary(r_, r.from(), 1),
                        };
                    }
                    break :blk .{ .start = g.nthPrevGraphemeBoundary(r_, r.from(), m.count), .end = r.from() };
                } else .{ .start = r.from(), .end = r.to() };
                d.commitDeletionsFor(ctx, deletions, current.primary_index);
            },
            .delete_forward => |m| {
                const deletions = arena.alloc(ByteRange, ranges.len) catch oom();
                for (ranges, deletions) |r, *del| del.* = if (r.isEmpty())
                    .{ .start = r.from(), .end = g.nthNextGraphemeBoundary(r_, r.from(), m.count) }
                else
                    .{ .start = r.from(), .end = r.to() };
                d.commitDeletionsFor(ctx, deletions, current.primary_index);
            },
            .delete_selection => |m| {
                if (m.register) |reg| if (anyNonEmpty(ranges)) registers.set(gpa, reg, yank(gpa, r_, ranges), false);
                const deletions = arena.alloc(ByteRange, ranges.len) catch oom();
                for (ranges, deletions) |r, *del| del.* = .{ .start = r.from(), .end = r.to() };
                d.commitDeletionsFor(ctx, deletions, current.primary_index);
            },
            .kill => |m| {
                const last_kill = ctx.kill_seq;
                ctx.kill_seq = null;
                if (!anyNonEmpty(ranges)) return;
                const killed = yank(gpa, r_, ranges);
                if (m.append and last_kill == registers.clipboard_seq) if (registers.values(m.register)) |old| if (old.len == killed.len) {
                    for (killed, old) |*k, o| {
                        const both = std.mem.concat(gpa, u8, if (m.dir == .forward) &.{ o, k.* } else &.{ k.*, o }) catch oom();
                        gpa.free(k.*);
                        k.* = both;
                    }
                };
                registers.set(gpa, m.register, killed, false);
                ctx.kill_seq = registers.clipboard_seq;
                const deletions = arena.alloc(ByteRange, ranges.len) catch oom();
                for (ranges, deletions) |r, *del| del.* = .{ .start = r.from(), .end = r.to() };
                d.commitDeletionsFor(ctx, deletions, current.primary_index);
            },
            .delete_selection_linewise => |m| d.deleteLinesFor(ctx, registers, &current, m.register, false),
            .change_selection_linewise => |m| d.deleteLinesFor(ctx, registers, &current, m.register, true),
            .replace_with_char => |ch| {
                // Each grapheme cluster becomes `ch`; line endings stay, so a multi-line
                // selection keeps its lines.
                var utf8: [4]u8 = undefined;
                const ch_bytes = utf8[0 .. std.unicode.utf8Encode(ch, &utf8) catch unreachable];
                var edits: std.ArrayList(EditSpec) = .empty;
                const post = arena.alloc(SelectionRange, ranges.len) catch oom();
                var delta: isize = 0;
                for (ranges, post) |r, *p| {
                    var replacement: std.ArrayList(u8) = .empty;
                    var pos = r.from();
                    while (pos < r.to()) {
                        const next = @min(g.nextGraphemeBoundary(r_, pos), r.to());
                        var it = r_.charsAt(pos);
                        if (it.next()) |c| if (g.charIsLineEnding(c)) {
                            appendRange(arena, &replacement, r_, pos, next);
                            pos = next;
                            continue;
                        };
                        replacement.appendSlice(arena, ch_bytes) catch oom();
                        pos = next;
                    }
                    const new_from = shift(r.from(), delta);
                    p.* = SelectionRange.init(new_from, new_from + replacement.items.len).withDirection(r.direction());
                    delta += signed(replacement.items.len) - signed(r.len());
                    if (!r.isEmpty()) edits.append(arena, .{ .start = r.from(), .end = r.to(), .text = replacement.items }) catch oom();
                }
                d.commitHumanEditsFor(ctx, edits.items, .init(gpa, post, current.primary_index));
            },
            .replace_chars_at_cursor => |m| {
                const count: usize = @max(m.count, 1);
                var utf8: [4]u8 = undefined;
                const ch_bytes = utf8[0 .. std.unicode.utf8Encode(m.ch, &utf8) catch unreachable];
                var edits: std.ArrayList(EditSpec) = .empty;
                const post = arena.alloc(SelectionRange, ranges.len) catch oom();
                var delta: isize = 0;
                for (ranges, post) |r, *p| {
                    const cur = r.cursor(r_);
                    const line_end = g.lineContentRange(r_, r_.offsetToPoint(cur).row).end;
                    var end = cur;
                    var taken: usize = 0;
                    while (taken < count and end < line_end) {
                        end = @min(g.nextGraphemeBoundary(r_, end), line_end);
                        taken += 1;
                    }
                    if (taken < count) {
                        p.* = .init(shift(r.anchor, delta), shift(r.head, delta));
                        continue;
                    }
                    const t = repeat(arena, ch_bytes, count);
                    p.* = .point(shift(cur, delta) + t.len - ch_bytes.len);
                    delta += signed(t.len) - signed(end - cur);
                    edits.append(arena, .{ .start = cur, .end = end, .text = t }) catch oom();
                }
                d.commitHumanEditsFor(ctx, edits.items, .init(gpa, post, current.primary_index));
            },
            .yank => |m| if (anyNonEmpty(ranges)) registers.set(gpa, m.register, yank(gpa, r_, ranges), false),
            .yank_linewise => |m| if (anyNonEmpty(ranges)) registers.set(gpa, m.register, yank(gpa, r_, ranges), true),
            .paste => |m| {
                const entry = registers.get(m.register) orelse return;
                if (entry.values.len == 0) return;
                // Registers are not the document's: they stay put while it changes.
                const count: usize = @max(m.count, 1);
                const edits = arena.alloc(EditSpec, ranges.len) catch oom();
                const post = arena.alloc(SelectionRange, ranges.len) catch oom();
                var delta: isize = 0;
                if (entry.linewise) {
                    const max_row = r_.maxPoint().row;
                    for (ranges, edits, post, 0..) |r, *e, *p, ix| {
                        const val = entry.values[ix % entry.values.len];
                        const content = if (std.mem.endsWith(u8, val, "\n")) val[0 .. val.len - 1] else val;
                        const unit_nl = std.mem.concat(arena, u8, &.{ content, "\n" }) catch oom();
                        const row = r_.offsetToPoint(r.cursor(r_)).row;
                        var insert_at: usize = undefined;
                        var payload: []const u8 = undefined;
                        var lead: usize = undefined;
                        switch (m.direction) {
                            .forward => if (row < max_row) {
                                insert_at = r_.pointToOffset(.{ .row = row + 1, .column = 0 });
                                payload = repeat(arena, unit_nl, count);
                                lead = firstNonBlank(content);
                            } else {
                                insert_at = r_.len();
                                const need_prefix_nl = insert_at > 0 and !prevCharIs(r_, insert_at, '\n');
                                var rep: std.ArrayList(u8) = .empty;
                                if (need_prefix_nl) rep.append(arena, '\n') catch oom();
                                for (0..count) |i| {
                                    if (i > 0) rep.append(arena, '\n') catch oom();
                                    rep.appendSlice(arena, content) catch oom();
                                }
                                if (!need_prefix_nl) rep.append(arena, '\n') catch oom();
                                payload = rep.items;
                                lead = @intFromBool(need_prefix_nl) + firstNonBlank(content);
                            },
                            .backward => {
                                insert_at = r_.pointToOffset(.{ .row = row, .column = 0 });
                                payload = repeat(arena, unit_nl, count);
                                lead = firstNonBlank(content);
                            },
                        }
                        e.* = .{ .start = insert_at, .end = insert_at, .text = payload };
                        p.* = .point(shift(insert_at, delta) + lead);
                        delta += signed(payload.len);
                    }
                } else {
                    for (ranges, edits, post, 0..) |r, *e, *p, ix| {
                        const repeated = repeat(arena, entry.values[ix % entry.values.len], count);
                        const insert_at = switch (m.direction) {
                            .forward => r.to(),
                            .backward => r.from(),
                        };
                        const new_start = shift(insert_at, delta);
                        e.* = .{ .start = insert_at, .end = insert_at, .text = repeated };
                        p.* = .init(new_start, new_start + repeated.len);
                        delta += signed(repeated.len);
                    }
                }
                d.commitHumanEditsFor(ctx, edits, .init(gpa, post, current.primary_index));
            },
            .open_line => |m| {
                if (d.auto_indent) return d.openLineIndented(ctx, &current, m.direction, arena);
                const max_row = r_.maxPoint().row;
                const per_cursor = arena.alloc([2]usize, ranges.len) catch oom();
                for (ranges, per_cursor) |r, *pc| {
                    const row = r_.offsetToPoint(r.cursor(r_)).row;
                    pc.* = switch (m.direction) {
                        .forward => if (row < max_row) .{ r_.pointToOffset(.{ .row = row + 1, .column = 0 }), 0 } else .{ r_.len(), 1 },
                        .backward => .{ r_.pointToOffset(.{ .row = row, .column = 0 }), 0 },
                    };
                }
                var unique: std.ArrayList(usize) = .empty;
                for (per_cursor) |pc| unique.append(arena, pc[0]) catch oom();
                const inserts = sortDedup(usize, unique.items);
                const edits = arena.alloc(EditSpec, inserts.len) catch oom();
                for (inserts, edits) |pos, *e| e.* = .{ .start = pos, .end = pos, .text = "\n" };
                const post = arena.alloc(SelectionRange, per_cursor.len) catch oom();
                for (per_cursor, post) |pc, *p| {
                    const prior = std.sort.partitionPoint(usize, inserts, pc[0], struct {
                        fn f(at: usize, x: usize) bool {
                            return x < at;
                        }
                    }.f);
                    p.* = .point(pc[0] + prior + pc[1]);
                }
                d.commitHumanEditsFor(ctx, edits, .init(gpa, post, current.primary_index));
            },
            .indent => |m| {
                const unit: []const u8 = if (d.insert_spaces) repeat(arena, " ", @max(d.tab_width, 1)) else "\t";
                const indent_str = repeat(arena, unit, @max(m.count, 1));
                const rows = touchedRows(arena, r_, ranges);
                var edits: std.ArrayList(EditSpec) = .empty;
                for (rows) |row| {
                    // An empty line stays empty; a whitespace-only line is indented.
                    const line = g.lineContentRange(r_, row);
                    if (m.skip_empty and line.start == line.end) continue;
                    const off = r_.pointToOffset(.{ .row = row, .column = 0 });
                    edits.append(arena, .{ .start = off, .end = off, .text = indent_str }) catch oom();
                }
                d.commitHumanEditsPreserveAnchorsFor(ctx, edits.items);
            },
            .outdent => |m| {
                const max_remove: usize = @max(m.count, 1) * @as(usize, @max(d.tab_width, 1));
                const rows = touchedRows(arena, r_, ranges);
                var edits: std.ArrayList(EditSpec) = .empty;
                for (rows) |row| {
                    const line = g.lineContentRange(r_, row);
                    var remove: usize = 0;
                    var it = r_.charsAt(line.start);
                    var pos = line.start;
                    while (pos < line.end) {
                        const c = it.next() orelse break;
                        pos += cpLen(c);
                        if (c == '\t' and remove == 0) {
                            remove = 1;
                            break;
                        } else if (c == ' ' and remove < max_remove) {
                            remove += 1;
                        } else break;
                    }
                    if (remove > 0) edits.append(arena, .{ .start = line.start, .end = line.start + remove, .text = "" }) catch oom();
                }
                d.commitHumanEditsPreserveAnchorsFor(ctx, edits.items);
            },
            .join_lines => |m| {
                const max_row = r_.maxPoint().row;
                var rows: std.ArrayList(u32) = .empty;
                for (ranges) |r| {
                    const start_row = r_.offsetToPoint(r.from()).row;
                    const end_anchor = if (!r.isEmpty()) g.prevGraphemeBoundary(r_, r.to()) else r.to();
                    const end_row = r_.offsetToPoint(end_anchor).row;
                    if (start_row == end_row) {
                        if (start_row < max_row) rows.append(arena, start_row) catch oom();
                    } else {
                        var row = start_row;
                        while (row < end_row) : (row += 1) rows.append(arena, row) catch oom();
                    }
                }
                var edits: std.ArrayList(EditSpec) = .empty;
                for (sortDedup(u32, rows.items)) |row| {
                    const line = g.lineContentRange(r_, row);
                    const nxt = g.lineContentRange(r_, row + 1);
                    const ws = skipBlanks(r_, nxt.start, nxt.end);
                    if (!m.vim) {
                        if (line.end < ws) edits.append(arena, .{ .start = line.end, .end = ws, .text = " " }) catch oom();
                        continue;
                    }
                    if (nxt.start == nxt.end) {
                        // Joining an empty line removes the newline before it; the empty
                        // line's own newline then separates the two non-empty lines.
                        if (line.end < r_.len()) edits.append(arena, .{ .start = line.end, .end = line.end + 1, .text = "" }) catch oom();
                        continue;
                    }
                    const last = blk: {
                        var it = r_.reversedCharsAt(line.end);
                        break :blk it.next();
                    };
                    const ends_blank = if (last) |c| chars.isWhitespace(c) else true;
                    const sep: []const u8 = if (ends_blank) "" else " ";
                    if (line.end < ws) edits.append(arena, .{ .start = line.end, .end = ws, .text = sep }) catch oom();
                }
                d.commitHumanEditsPreserveAnchorsFor(ctx, edits.items);
            },
            .switch_case => |m| {
                var edits: std.ArrayList(EditSpec) = .empty;
                for (ranges) |r| {
                    if (r.isEmpty()) continue;
                    var converted: std.ArrayList(u8) = .empty;
                    var it = r_.charsAt(r.from());
                    var pos = r.from();
                    while (pos < r.to()) {
                        const c = it.next() orelse break;
                        pos += cpLen(c);
                        const mapped = switch (m.mode) {
                            .lower => chars.toLowercase(c),
                            .upper => chars.toUppercase(c),
                            .toggle => if (chars.isLowercase(c)) chars.toUppercase(c) else chars.toLowercase(c),
                        };
                        mapped.encode(arena, &converted) catch oom();
                    }
                    edits.append(arena, .{ .start = r.from(), .end = r.to(), .text = converted.items }) catch oom();
                }
                d.commitHumanEditsPreserveAnchorsFor(ctx, edits.items);
            },
        }
    }

    /// `*` / `#`: puts the primary selection's text (`word`: the word at or after the
    /// cursor on its line, as a whole word) in the search register, escaped, searching in
    /// `dir` from now on.
    fn searchFromSelectionFor(d: *Document, ctx: *ViewContext, registers: *RegisterBank, word: bool, dir: Direction) void {
        const gpa = d.gpa;
        const r_ = d.rope();
        var set = d.selectionsFor(ctx);
        defer set.deinit(gpa);
        const p = set.primary();
        const span: ByteRange = if (word) wordAt(r_, p.cursor(r_)) orelse return else .{ .start = p.from(), .end = p.to() };
        if (span.start == span.end) return;
        const raw = ropeText(gpa, r_, span.start, span.end);
        defer gpa.free(raw);
        const escaped = regex_mod.escape(gpa, raw);
        defer gpa.free(escaped);
        const pattern = if (word) std.mem.concat(gpa, u8, &.{ "\\b", escaped, "\\b" }) catch oom() else gpa.dupe(u8, escaped) catch oom();
        defer gpa.free(pattern);
        registers.setSearchPattern(gpa, pattern);
        registers.search_backward = dir == .backward;
    }

    /// `:s`: replaces the matches of `re` on rows `first_row..=last_row` (all of them with
    /// `global`, else the first on each line) with `pieces`, as one human edit. The
    /// selections move with the text. A match on a row of `keep`, or on a line break around
    /// one, is left. Returns how many matches it replaced.
    pub fn substituteFor(d: *Document, ctx: *ViewContext, re: *const search.Regex, first_row: u32, last_row: u32, global: bool, pieces: []const search.Piece, keep: []const u32) usize {
        const gpa = d.gpa;
        const r_ = d.rope();
        const max_row = r_.maxPoint().row;
        const lo = @min(first_row, max_row);
        const hi = @min(@max(last_row, lo), max_row);
        const from = r_.pointToOffset(.{ .row = lo, .column = 0 });
        const to = g.lineContentRange(r_, hi).end;
        const bytes = r_.toOwnedSlice(gpa);
        defer gpa.free(bytes);
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var scratch: search.Scratch = .init(gpa);
        defer scratch.deinit();
        var found: std.ArrayList(ByteRange) = .empty;
        search.matchesIn(arena, re, &scratch, bytes, from, to, true, &found);
        var edits: std.ArrayList(EditSpec) = .empty;
        var row_done: ?u32 = null;
        for (found.items) |m| {
            const rows = .{ r_.offsetToPoint(m.start).row, r_.offsetToPoint(m.end).row };
            if (for (keep) |k| {
                if (k >= rows[0] and k <= rows[1]) break true;
            } else false) continue;
            if (!global) {
                const row = r_.offsetToPoint(m.start).row;
                if (row_done == row) continue;
                row_done = row;
            }
            var replacement: std.ArrayList(u8) = .empty;
            search.expand(arena, pieces, bytes, m, &replacement);
            edits.append(arena, .{ .start = m.start, .end = m.end, .text = replacement.items }) catch oom();
        }
        d.commitHumanEditsPreserveAnchorsFor(ctx, edits.items);
        return edits.items.len;
    }

    /// A text replacement expressed in byte `Point`s (e.g. from LSP `textDocument/formatting`
    /// or a plugin's `editor.apply_edits`).
    pub const PointEdit = struct {
        start: Point,
        end: Point,
        new_text: []const u8,
    };

    pub const PointEditError = error{ ReversedRange, PastEnd, SplitsChar, Overlap };

    /// Validates and applies `point_edits` as a single undoable edit, preserving anchors and
    /// view selections. Edits may be supplied in any order, but must be in-bounds, land on
    /// UTF-8 character boundaries, and be pairwise disjoint; invalid batches are rejected
    /// without mutating the buffer.
    pub fn applyPointEditsFor(d: *Document, ctx: *ViewContext, point_edits: []const PointEdit) PointEditError!usize {
        if (point_edits.len == 0) return 0;
        const r_ = d.rope();
        var arena_state: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const specs = arena.alloc(EditSpec, point_edits.len) catch oom();
        const max_row = r_.maxPoint().row;
        for (point_edits, specs) |pe, *sp| {
            if (pe.start.row > max_row or pe.end.row > max_row) return error.PastEnd;
            if (pe.start.column > r_.lineLen(pe.start.row) or pe.end.column > r_.lineLen(pe.end.row)) return error.PastEnd;
            const s = r_.pointToOffset(pe.start);
            const e = r_.pointToOffset(pe.end);
            if (s > e) return error.ReversedRange;
            if (r_.clipOffset(s, .left) != s or r_.clipOffset(e, .left) != e) return error.SplitsChar;
            sp.* = .{ .start = s, .end = e, .text = pe.new_text };
        }
        std.mem.sort(EditSpec, specs, {}, struct {
            fn lessThan(_: void, a: EditSpec, b: EditSpec) bool {
                if (a.start != b.start) return a.start < b.start;
                return a.end < b.end;
            }
        }.lessThan);
        var prev_end: usize = 0;
        for (specs) |sp| {
            if (sp.start < prev_end) return error.Overlap;
            prev_end = sp.end;
        }
        d.commitHumanEditsPreserveAnchorsFor(ctx, specs);
        return specs.len;
    }

    /// `o` / `O` with `auto_indent`: the new line takes the cursor line's indentation, one
    /// unit more below a line ending in an opening bracket. Several cursors on one line open
    /// one line.
    fn openLineIndented(d: *Document, ctx: *ViewContext, current: *const SelectionSet, dir: Direction, arena: Allocator) void {
        const r_ = d.rope();
        const ranges = current.items();
        const max_row = r_.maxPoint().row;
        const unit = d.indentUnit(arena);
        const Open = struct { at: usize, text: []const u8, cursor: usize };
        const opens = arena.alloc(Open, ranges.len) catch oom();
        for (ranges, opens) |r, *op| {
            const row = r_.offsetToPoint(r.cursor(r_)).row;
            const line = g.lineContentRange(r_, row);
            const ws = ropeText(arena, r_, line.start, skipBlanks(r_, line.start, line.end));
            switch (dir) {
                .forward => {
                    const ws_below = if (lastNonBlankChar(r_, line.start, line.end)) |c|
                        (if (isOpenBracket(c)) std.mem.concat(arena, u8, &.{ ws, unit }) catch oom() else ws)
                    else
                        ws;
                    op.* = if (row < max_row) .{
                        .at = r_.pointToOffset(.{ .row = row + 1, .column = 0 }),
                        .text = std.mem.concat(arena, u8, &.{ ws_below, "\n" }) catch oom(),
                        .cursor = ws_below.len,
                    } else .{
                        .at = r_.len(),
                        .text = std.mem.concat(arena, u8, &.{ "\n", ws_below }) catch oom(),
                        .cursor = 1 + ws_below.len,
                    };
                },
                .backward => op.* = .{
                    .at = line.start,
                    .text = std.mem.concat(arena, u8, &.{ ws, "\n" }) catch oom(),
                    .cursor = ws.len,
                },
            }
        }
        // Ranges are sorted, so the insertion points are too; one edit per point.
        var edits: std.ArrayList(EditSpec) = .empty;
        for (opens) |op| {
            if (edits.items.len > 0 and edits.items[edits.items.len - 1].start == op.at) continue;
            edits.append(arena, .{ .start = op.at, .end = op.at, .text = op.text }) catch oom();
        }
        const post = arena.alloc(SelectionRange, opens.len) catch oom();
        var before: usize = 0; // bytes inserted before the current insertion point
        var next: usize = 0;
        for (opens, post) |op, *p| {
            while (next < edits.items.len and edits.items[next].start < op.at) : (next += 1) before += edits.items[next].text.len;
            p.* = .point(op.at + before + op.cursor);
        }
        d.commitHumanEditsFor(ctx, edits.items, .init(d.gpa, post, current.primary_index));
    }

    /// How many bytes of indentation a closing bracket typed at `pos` takes back: one unit
    /// (a tab, or up to `tab_width` spaces to the previous stop) when everything before `pos`
    /// on its line is blank, otherwise none.
    fn dedentBefore(d: *const Document, r_: *const Rope, pos: usize) usize {
        const row = r_.offsetToPoint(pos).row;
        const line_start = r_.pointToOffset(.{ .row = row, .column = 0 });
        if (pos == line_start or skipBlanks(r_, line_start, pos) != pos) return 0;
        if (prevCharIs(r_, pos, '\t')) return 1;
        const width: usize = @max(d.tab_width, 1);
        var spaces: usize = 0;
        var it = r_.reversedCharsAt(pos);
        while (spaces < pos - line_start) : (spaces += 1) {
            if ((it.next() orelse break) != ' ') break;
        }
        if (spaces == 0) return 0;
        const to_stop = spaces % width;
        return if (to_stop == 0) width else to_stop;
    }

    /// Deletes the selected whole lines, yanking them linewise into `register`.
    ///
    /// `keep_last_line_break` leaves one empty line behind, as Vim's linewise change does;
    /// otherwise deleting the final line (which has no line break) also removes the line
    /// break before it so no empty line is left over.
    fn deleteLinesFor(d: *Document, ctx: *ViewContext, registers: *RegisterBank, current: *const SelectionSet, register: ?u21, keep_last_line_break: bool) void {
        const r_ = d.rope();
        const ranges = current.items();
        if (register) |reg| if (anyNonEmpty(ranges)) registers.set(d.gpa, reg, yank(d.gpa, r_, ranges), true);
        const deletions = d.gpa.alloc(ByteRange, ranges.len) catch oom();
        defer d.gpa.free(deletions);
        for (ranges, deletions) |r, *del| {
            const from = r.from();
            const to = r.to();
            const ends_with_line_break = to > from and prevCharIs(r_, to, '\n');
            del.* = if (keep_last_line_break and ends_with_line_break)
                .{ .start = from, .end = to - 1 }
            else if (!keep_last_line_break and from < to and to == r_.len() and from > 0 and
                !ends_with_line_break and prevCharIs(r_, from, '\n'))
                .{ .start = from - 1, .end = to }
            else
                .{ .start = from, .end = to };
        }
        d.commitDeletionsFor(ctx, deletions, current.primary_index);
    }

    /// Deletes one range per selection (sorted by start) and leaves a cursor at the
    /// post-edit position of each range's start. Ranges overlap when a delete count exceeds
    /// the gap between neighbouring cursors; they are merged into the disjoint edits
    /// `Buffer.edit` requires.
    fn commitDeletionsFor(d: *Document, ctx: *ViewContext, deletions: []const ByteRange, primary_index: usize) void {
        const gpa = d.gpa;
        var merged: std.ArrayList(ByteRange) = .empty;
        defer merged.deinit(gpa);
        for (deletions) |del| {
            if (merged.items.len > 0 and del.start <= merged.items[merged.items.len - 1].end) {
                const last = &merged.items[merged.items.len - 1];
                last.end = @max(last.end, del.end);
            } else merged.append(gpa, del) catch oom();
        }

        const post = gpa.alloc(SelectionRange, deletions.len) catch oom();
        defer gpa.free(post);
        var removed: usize = 0;
        var next: usize = 0;
        for (deletions, post) |del, *p| {
            while (next < merged.items.len and merged.items[next].end <= del.start) : (next += 1) {
                removed += merged.items[next].end - merged.items[next].start;
            }
            // Inside a merged range, the cursor collapses to that range's start.
            const inside = if (next < merged.items.len) del.start -| merged.items[next].start else 0;
            p.* = .point(del.start - removed - inside);
        }

        var edits: std.ArrayList(EditSpec) = .empty;
        defer edits.deinit(gpa);
        for (merged.items) |m| if (m.start != m.end) edits.append(gpa, .{ .start = m.start, .end = m.end, .text = "" }) catch oom();
        d.commitHumanEditsFor(ctx, edits.items, .init(gpa, post, primary_index));
    }

    /// Applies `edits` as one human transaction and moves the view to `post` (moved in).
    fn commitHumanEditsFor(d: *Document, ctx: *ViewContext, edits: []const EditSpec, post: SelectionSet) void {
        if (edits.len == 0) return d.setSelectionsFor(ctx, post);
        d.commitHumanTransaction(ctx, edits, post);
    }

    /// Applies `edits` as one human transaction, keeping the view's anchors where they are.
    fn commitHumanEditsPreserveAnchorsFor(d: *Document, ctx: *ViewContext, edits: []const EditSpec) void {
        if (edits.len == 0) return;
        d.commitHumanTransaction(ctx, edits, null);
    }

    fn commitHumanTransaction(d: *Document, ctx: *ViewContext, edits: []const EditSpec, post: ?SelectionSet) void {
        const gpa = d.gpa;
        const pre = ctx.checkpoint(gpa);
        const old_rope = d.ropeBeforeMutation();
        _ = d.buffer.startTransaction(gpa);
        var op = d.buffer.edit(gpa, edits);
        op.deinit(gpa);
        if (post) |p| d.setSelectionsFor(ctx, p) else d.reconcileSelectionsFor(ctx);
        if (d.buffer.endTransaction(gpa)) |ended| {
            var since = ended.since;
            since.deinit(gpa);
            d.finishHumanTransactionFor(ctx, ended.id, pre);
        } else {
            var p = pre;
            p.deinit(gpa);
        }
        d.syncSyntaxAfterMutation(old_rope);
    }

    /// Files a finished human transaction (taking `pre`): into the open one when the view has
    /// one, else as its own undo step with the selections before and after it.
    fn finishHumanTransactionFor(d: *Document, ctx: *ViewContext, tx_id: TransactionId, pre_in: Checkpoint) void {
        const gpa = d.gpa;
        var pre = pre_in;
        _ = d.buffer.finalizeLastTransaction(gpa);
        if (ctx.open_tx_depth > 0) {
            if (ctx.active_tx_id) |parent_tx| if (d.buffer.getTransaction(parent_tx) != null) {
                d.buffer.mergeTransactions(gpa, tx_id, parent_tx);
                if (d.human_undo_selections.getPtr(parent_tx)) |entry| {
                    entry.post.deinit(gpa);
                    entry.post = ctx.checkpoint(gpa);
                }
                pre.deinit(gpa);
                return;
            };
            const tx_pre = if (ctx.pending_tx_pre_selections) |p| blk: {
                ctx.pending_tx_pre_selections = null;
                pre.deinit(gpa);
                break :blk p;
            } else pre;
            ctx.active_tx_id = tx_id;
            d.recordHumanTransactionCheckpoint(tx_id, tx_pre, ctx.checkpoint(gpa));
        } else {
            d.recordHumanTransactionCheckpoint(tx_id, pre, ctx.checkpoint(gpa));
        }
    }

    /// Stores the selections before and after a finalized human transaction (moved in).
    fn recordHumanTransactionCheckpoint(d: *Document, tx_id: TransactionId, pre: Checkpoint, post: Checkpoint) void {
        const gpa = d.gpa;
        if (d.human_redo_pending) {
            // A new transaction after an undo discards the buffer's redo stack; drop the
            // checkpoints of those transactions so the map tracks only live history.
            d.human_redo_pending = false;
            var dead: std.ArrayList(TransactionId) = .empty;
            defer dead.deinit(gpa);
            var it = d.human_undo_selections.keyIterator();
            while (it.next()) |id| if (d.buffer.getTransaction(id.*) == null) dead.append(gpa, id.*) catch oom();
            for (dead.items) |id| {
                var e = d.human_undo_selections.fetchRemove(id).?.value;
                e.pre.deinit(gpa);
                e.post.deinit(gpa);
            }
        }
        const entry = d.human_undo_selections.getOrPut(gpa, tx_id) catch oom();
        if (entry.found_existing) {
            entry.value_ptr.pre.deinit(gpa);
            entry.value_ptr.post.deinit(gpa);
        }
        entry.value_ptr.* = .{ .pre = pre, .post = post };
    }

    fn applyHistoryCommandFor(d: *Document, ctx: *ViewContext, cmd: HistoryCommand) void {
        const gpa = d.gpa;
        switch (cmd) {
            .begin_transaction => {
                if (ctx.open_tx_depth == 0) {
                    if (ctx.pending_tx_pre_selections) |*p| p.deinit(gpa);
                    ctx.pending_tx_pre_selections = ctx.checkpoint(gpa);
                    ctx.active_tx_id = null;
                }
                ctx.open_tx_depth += 1;
            },
            .commit_transaction => {
                if (ctx.open_tx_depth == 0) return;
                ctx.open_tx_depth -= 1;
                if (ctx.open_tx_depth == 0) {
                    ctx.active_tx_id = null;
                    if (ctx.pending_tx_pre_selections) |*p| p.deinit(gpa);
                    ctx.pending_tx_pre_selections = null;
                }
            },
            .undo => |u| for (0..u.count) |_| if (!d.undoActorFor(ctx, u.actor)) break,
            .redo => |u| for (0..u.count) |_| if (!d.redoActorFor(ctx, u.actor)) break,
        }
    }

    /// Undoes the most recent transaction belonging to `actor` alone.
    pub fn undoActorFor(d: *Document, ctx: *ViewContext, actor: Actor) bool {
        const gpa = d.gpa;
        ctx.clearExpansionStack(gpa);
        switch (actor) {
            .human => {
                while (ctx.open_tx_depth > 0) d.applyHistoryCommandFor(ctx, .commit_transaction);
                var old_rope = d.ropeBeforeMutation();
                const undone = d.buffer.undo(gpa) orelse {
                    if (old_rope) |*o| o.deinit(gpa);
                    return false;
                };
                var op = undone.op;
                op.deinit(gpa);
                d.human_redo_pending = true;
                if (d.human_undo_selections.getPtr(undone.id)) |e| ctx.restore(gpa, &e.pre);
                d.reconcileSelectionsFor(ctx);
                d.syncSyntaxAfterMutation(old_rope);
                return true;
            },
            .external => {
                const tx = d.external_undo_stack.pop() orelse return false;
                d.toggleExternal(ctx, tx);
                d.external_redo_stack.append(gpa, tx) catch oom();
                return true;
            },
        }
    }

    /// Takes back the view's last human transaction for good: undone, and not left to redo.
    pub fn retractFor(d: *Document, ctx: *ViewContext) void {
        ctx.kill_seq = null;
        if (!d.undoActorFor(ctx, .human)) return;
        if (d.buffer.peekRedoStack()) |top| d.forgetHuman(top.transactionId());
    }

    /// Applies `point_edits` as `applyPointEditsFor` does, but leaves them out of the undo
    /// history: for a change in how the text is stored rather than an edit to it.
    pub fn applyPointEditsUnrecordedFor(d: *Document, ctx: *ViewContext, point_edits: []const PointEdit) PointEditError!usize {
        const n = try d.applyPointEditsFor(ctx, point_edits);
        if (n > 0) if (d.buffer.peekUndoStack()) |top| d.forgetHuman(top.transactionId());
        return n;
    }

    fn forgetHuman(d: *Document, id: TransactionId) void {
        var t = d.buffer.forgetTransaction(id) orelse return;
        t.deinit(d.gpa);
        var e = (d.human_undo_selections.fetchRemove(id) orelse return).value;
        e.pre.deinit(d.gpa);
        e.post.deinit(d.gpa);
    }

    /// Redoes the most recently undone transaction belonging to `actor` alone.
    pub fn redoActorFor(d: *Document, ctx: *ViewContext, actor: Actor) bool {
        const gpa = d.gpa;
        ctx.clearExpansionStack(gpa);
        switch (actor) {
            .human => {
                var old_rope = d.ropeBeforeMutation();
                const redone = d.buffer.redo(gpa) orelse {
                    if (old_rope) |*o| o.deinit(gpa);
                    return false;
                };
                var op = redone.op;
                op.deinit(gpa);
                if (d.human_undo_selections.getPtr(redone.id)) |e| ctx.restore(gpa, &e.post);
                d.reconcileSelectionsFor(ctx);
                d.syncSyntaxAfterMutation(old_rope);
                return true;
            },
            .external => {
                const tx = d.external_redo_stack.pop() orelse return false;
                d.toggleExternal(ctx, tx);
                d.external_undo_stack.append(gpa, tx) catch oom();
                return true;
            },
        }
    }

    /// Undoes an external transaction, or redoes it: bumps its edit's undo count.
    fn toggleExternal(d: *Document, ctx: *ViewContext, tx: ExternalTransaction) void {
        const gpa = d.gpa;
        const old_rope = d.ropeBeforeMutation();
        const counts = gpa.alloc(UndoCount, 1) catch oom();
        counts[0] = .{ .edit_id = tx.edit_id, .count = d.buffer.snapshot.undoCount(tx.edit_id) +| 1 };
        var op = d.buffer.undoOperations(gpa, counts);
        op.deinit(gpa);
        d.reconcileSelectionsFor(ctx);
        d.syncSyntaxAfterMutation(old_rope);
    }

    /// Undoes the most recent transaction belonging to `actor` alone, on the default view.
    ///
    /// Undoing `.external` never reverts human edits or touches the human undo stack, and
    /// undoing `.human` never reverts external edits.
    pub fn undoActor(d: *Document, actor: Actor) bool {
        var ctx = d.default_view;
        d.default_view = .fromSnapshot(d.gpa, &d.buffer.snapshot);
        const res = d.undoActorFor(&ctx, actor);
        d.default_view.deinit(d.gpa);
        d.default_view = ctx;
        return res;
    }

    /// Redoes the most recently undone transaction belonging to `actor` alone.
    pub fn redoActor(d: *Document, actor: Actor) bool {
        var ctx = d.default_view;
        d.default_view = .fromSnapshot(d.gpa, &d.buffer.snapshot);
        const res = d.redoActorFor(&ctx, actor);
        d.default_view.deinit(d.gpa);
        d.default_view = ctx;
        return res;
    }

    /// Applies concurrent edits by `Actor.external` (`ReplicaId.external_edits`), made against an
    /// earlier `base` (e.g. the last disk snapshot an outside agent saw), in any order.
    /// Returns the external transaction's id, or null if every edit was empty.
    ///
    /// Fails, changing nothing, if a range is reversed, ends past `base`, splits a UTF-8
    /// character, or overlaps another.
    pub fn applyExternalEdits(d: *Document, base: *const BufferSnapshot, edits: []const ExternalEdit) ExternalEditError!?u64 {
        const gpa = d.gpa;
        var collected: std.ArrayList(EditSpec) = .empty;
        defer collected.deinit(gpa);
        for (edits) |e| if (!(e.start >= e.end and e.text.len == 0)) {
            collected.append(gpa, .{ .start = e.start, .end = e.end, .text = e.text }) catch oom();
        };
        // Stable, as Rust's `sort_by_key`.
        std.mem.sort(EditSpec, collected.items, {}, struct {
            fn lessThan(_: void, a: EditSpec, b: EditSpec) bool {
                return a.start < b.start or (a.start == b.start and a.end < b.end);
            }
        }.lessThan);

        const r_ = base.asRope();
        var prev_end: usize = 0;
        for (collected.items) |e| {
            if (e.start > e.end) return error.ReversedRange;
            if (e.end > r_.len()) return error.PastEnd;
            if (r_.clipOffset(e.start, .left) != e.start or r_.clipOffset(e.end, .left) != e.end) return error.SplitsChar;
            if (e.start < prev_end) return error.Overlap;
            prev_end = e.end;
        }
        return d.applySortedExternalEdits(base, collected.items);
    }

    /// Applies external edits already sorted, disjoint, and valid in `base`.
    fn applySortedExternalEdits(d: *Document, base: *const BufferSnapshot, edits: []const EditSpec) ?u64 {
        if (edits.len == 0) return null;
        const gpa = d.gpa;
        const old_rope = d.ropeBeforeMutation();
        d.external_edit_clock.observe(d.buffer.lamport_clock);
        const timestamp = d.external_edit_clock.tick();
        var ops = [_]Operation{.{ .edit = base.createEditOperation(gpa, edits, timestamp) }};
        d.buffer.applyOps(gpa, &ops);
        return d.finishExternalTransaction(timestamp, old_rope);
    }

    fn finishExternalTransaction(d: *Document, timestamp: Lamport, old_rope: ?Rope) u64 {
        const tx_id = d.next_external_tx_id;
        d.next_external_tx_id += 1;
        d.external_undo_stack.append(d.gpa, .{ .id = tx_id, .edit_id = timestamp }) catch oom();
        d.external_redo_stack.clearRetainingCapacity();
        d.reconcileDefaultView();
        d.syncSyntaxAfterMutation(old_rope);
        return tx_id;
    }

    /// Diffs an outside rewrite (`new_text`) of `base` by lines and merges the changes into
    /// the buffer concurrently, as `ReplicaId.external_edits`.
    pub fn applyExternalTextDiff(d: *Document, base: *const BufferSnapshot, new_text: []const u8) ?u64 {
        var arena_state: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena_state.deinit();
        const hunks = computeLineDiffHunks(arena_state.allocator(), base, new_text);
        // Line-diff hunks are sorted, disjoint, and char-aligned by construction.
        return d.applySortedExternalEdits(base, hunks);
    }

    /// Merges a new disk write relative to the tracked disk branch, advancing the branch and
    /// the buffer together, so consecutive outside rewrites never clobber unsaved human
    /// edits.
    pub fn applyExternalDiskWrite(d: *Document, new_disk_text: []const u8) ?u64 {
        const gpa = d.gpa;
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const hunks = computeLineDiffHunks(arena_state.allocator(), &d.disk_buffer.snapshot, new_disk_text);
        if (hunks.len == 0) return null;
        const old_rope = d.ropeBeforeMutation();
        d.external_clock.observe(d.buffer.lamport_clock);
        const timestamp = d.external_clock.tick();
        var disk_ops = [_]Operation{.{ .edit = d.disk_buffer.snapshot.createEditOperation(gpa, hunks, timestamp) }};
        var ops = [_]Operation{disk_ops[0].clone(gpa)};
        d.disk_buffer.applyOps(gpa, &disk_ops);
        d.buffer.applyOps(gpa, &ops);
        return d.finishExternalTransaction(timestamp, old_rope);
    }

    /// Whether the buffer holds operations it cannot apply yet. External writes are built
    /// so this never happens; tests use it to check that.
    pub fn hasDeferredOps(d: *const Document) bool {
        return d.buffer.deferredOpsLen() > 0;
    }

    pub fn externalUndoDepth(d: *const Document) usize {
        return d.external_undo_stack.items.len;
    }

    pub fn lastExternalTxId(d: *const Document) ?u64 {
        const last = d.external_undo_stack.getLastOrNull() orelse return null;
        return last.id;
    }

    pub fn externalRedoDepth(d: *const Document) usize {
        return d.external_redo_stack.items.len;
    }
};

/// The edits turning `base` into `new_text` (line endings normalized): one per line hunk
/// of the diff, trimmed to the part of the lines that changed. In `arena`.
fn computeLineDiffHunks(arena: Allocator, base: *const BufferSnapshot, new_text: []const u8) []EditSpec {
    const old_text = base.text(arena);
    const new = LineEnding.normalize(arena, new_text);
    if (std.mem.eql(u8, old_text, new)) return &.{};

    const old_starts = lineByteStarts(arena, old_text);
    const new_starts = lineByteStarts(arena, new);
    const ops = diff.diffLines(arena, old_text, new);

    var hunks: std.ArrayList(EditSpec) = .empty;
    // Where each op starts comes from the lengths of the ops before it: the diff's `Compact`
    // pass slides deletions and insertions without updating the index of the other side (a
    // delete's `new_index`, an insert's `old_index`).
    var old_line: usize = 0;
    var new_line: usize = 0;
    for (ops) |op| {
        // A delete covers no new lines and an insert no old ones: their lengths are 0.
        const old_start = old_starts[old_line];
        const old_end = old_starts[old_line + op.old_len];
        const new_start = new_starts[new_line];
        const new_end = new_starts[new_line + op.new_len];
        old_line += op.old_len;
        new_line += op.new_len;
        if (op.tag == .equal) continue;

        const trimmed = trimCommonAffixes(old_text[old_start..old_end], new[new_start..new_end]);
        const adj_old_start = old_start + trimmed.old.start;
        const adj_old_end = old_start + trimmed.old.end;
        const adj_new = new[new_start + trimmed.new.start .. new_start + trimmed.new.end];

        if (adj_old_start == adj_old_end and adj_new.len == 0) continue;
        if (hunks.items.len > 0 and hunks.items[hunks.items.len - 1].end == adj_old_start) {
            const prev = &hunks.items[hunks.items.len - 1];
            prev.text = std.mem.concat(arena, u8, &.{ prev.text, adj_new }) catch oom();
            prev.end = adj_old_end;
            continue;
        }
        hunks.append(arena, .{ .start = adj_old_start, .end = adj_old_end, .text = adj_new }) catch oom();
    }
    return hunks.items;
}

/// Where each line starts, and the end of the text when the last line has no `\n`.
fn lineByteStarts(arena: Allocator, t: []const u8) []usize {
    var starts: std.ArrayList(usize) = .empty;
    starts.append(arena, 0) catch oom();
    for (t, 0..) |byte, idx| if (byte == '\n') starts.append(arena, idx + 1) catch oom();
    if (starts.items[starts.items.len - 1] != t.len) starts.append(arena, t.len) catch oom();
    return starts.items;
}

/// The parts of `old` and `new` left between their common prefix and suffix, both made of
/// whole UTF-8 characters, so a replacement keeps to what changed in a line.
fn trimCommonAffixes(old: []const u8, new: []const u8) struct { old: ByteRange, new: ByteRange } {
    // Bytewise, then back to a character boundary: the characters agree exactly as far
    // as their bytes do.
    var prefix: usize = 0;
    while (prefix < old.len and prefix < new.len and old[prefix] == new[prefix]) prefix += 1;
    // Where both still have bytes, the first differing byte may be inside a character;
    // where one ran out, the prefix is all of its (whole) characters.
    while (prefix > 0 and prefix < old.len and isContinuation(old[prefix])) prefix -= 1;

    const old_rem = old[prefix..];
    const new_rem = new[prefix..];
    var suffix: usize = 0;
    while (suffix < old_rem.len and suffix < new_rem.len and
        old_rem[old_rem.len - 1 - suffix] == new_rem[new_rem.len - 1 - suffix]) suffix += 1;
    // The common suffix must start a character in both.
    while (suffix > 0 and isContinuation(old_rem[old_rem.len - suffix])) suffix -= 1;
    return .{
        .old = .{ .start = prefix, .end = old.len - suffix },
        .new = .{ .start = prefix, .end = new.len - suffix },
    };
}

fn isContinuation(byte: u8) bool {
    return byte & 0xC0 == 0x80;
}

fn firstNonBlank(line: []const u8) usize {
    var off: usize = 0;
    var it = (std.unicode.Utf8View.init(line) catch unreachable).iterator();
    while (it.nextCodepoint()) |c| {
        if (chars.isWhitespace(c) and !g.charIsLineEnding(c)) off += cpLen(c) else break;
    }
    return off;
}

/// Where the run of blanks (whitespace other than line endings) from `start` ends, at most
/// `end`.
fn skipBlanks(r_: *const Rope, start: usize, end: usize) usize {
    var pos = start;
    var it = r_.charsAt(start);
    while (pos < end) {
        const c = it.next() orelse break;
        if (chars.isWhitespace(c) and !g.charIsLineEnding(c)) pos += cpLen(c) else break;
    }
    return pos;
}

/// The word at `pos`, or the first one after it on its line (Vim's `*`).
fn wordAt(r_: *const Rope, pos: usize) ?ByteRange {
    const line = g.lineContentRange(r_, r_.offsetToPoint(pos).row);
    var start = pos;
    var it = r_.charsAt(pos);
    while (start < line.end) {
        const c = it.next() orelse return null;
        if (g.categorizeChar(c) == .word) break;
        start += cpLen(c);
    } else return null;
    var back = r_.reversedCharsAt(start);
    while (start > line.start) {
        const c = back.next() orelse break;
        if (g.categorizeChar(c) != .word) break;
        start -= cpLen(c);
    }
    var end = start;
    var fwd = r_.charsAt(start);
    while (end < line.end) {
        const c = fwd.next() orelse break;
        if (g.categorizeChar(c) != .word) break;
        end += cpLen(c);
    }
    return .{ .start = start, .end = end };
}

/// Helix `s` and `S` on one selection: its regex matches, or the text between them.
const RegexRanges = struct {
    re: *const search.Regex,
    scratch: *search.Scratch,
    text: []const u8,
    split: bool,

    fn apply(c: *const RegexRanges, gpa: Allocator, r: SelectionRange, out: *std.ArrayList(SelectionRange)) void {
        var found: std.ArrayList(ByteRange) = .empty;
        defer found.deinit(gpa);
        search.matchesIn(gpa, c.re, c.scratch, c.text, r.from(), r.to(), false, &found);
        if (!c.split) {
            for (found.items) |m| out.append(gpa, .init(m.start, m.end)) catch oom();
            return;
        }
        var pos = r.from();
        for (found.items) |m| {
            if (m.start > pos) out.append(gpa, .init(pos, m.start)) catch oom();
            pos = m.end;
        }
        if (r.to() > pos) out.append(gpa, .init(pos, r.to())) catch oom();
    }
};

fn isOpenBracket(c: u21) bool {
    return c == '{' or c == '[' or c == '(';
}

fn isCloseBracket(c: u21) bool {
    return c == '}' or c == ']' or c == ')';
}

fn isQuote(c: u21) bool {
    return c == '"' or c == '\'' or c == '`';
}

fn closerOf(c: u21) u21 {
    return switch (c) {
        '{' => '}',
        '[' => ']',
        else => ')',
    };
}

/// The closing character that auto pairs inserts for `c`, or null when `c` opens no pair.
fn pairCloser(c: u21) ?u21 {
    if (isOpenBracket(c)) return closerOf(c);
    if (isQuote(c)) return c;
    return null;
}

fn charAt(r_: *const Rope, offset: usize) ?u21 {
    var it = r_.charsAt(offset);
    return it.next();
}

fn prevIsWord(r_: *const Rope, offset: usize) bool {
    var it = r_.reversedCharsAt(offset);
    const prev = it.next() orelse return false;
    return g.categorizeChar(prev) == .word;
}

/// Whether auto pairs may insert its closing character before `next`: the end of the
/// text, whitespace, or a closing bracket.
fn canPairBefore(next: ?u21) bool {
    const c = next orelse return true;
    return chars.isWhitespace(c) or isCloseBracket(c);
}

/// Whether the cursor at `offset` sits between a matching empty pair of brackets or quotes.
fn betweenEmptyPair(r_: *const Rope, offset: usize) bool {
    var before = r_.reversedCharsAt(offset);
    const open = before.next() orelse return false;
    const want = pairCloser(open) orelse return false;
    var after = r_.charsAt(offset);
    const close = after.next() orelse return false;
    return close == want;
}

fn isBlank(c: u21) bool {
    return chars.isWhitespace(c) and !g.charIsLineEnding(c);
}

/// The last character in `start..end` (one line) that is not blank.
fn lastNonBlankChar(r_: *const Rope, start: usize, end: usize) ?u21 {
    var it = r_.reversedCharsAt(end);
    var pos = end;
    while (pos > start) {
        const c = it.next() orelse return null;
        if (!isBlank(c)) return c;
        pos -= cpLen(c);
    }
    return null;
}

/// What Enter inserts in place of `from..to` with auto-indent, and where the cursor lands
/// in it: a line break and the line's indentation, one unit more after an opening bracket;
/// between a bracket pair, the closing bracket goes to a line of its own.
fn newlineWithIndent(arena: Allocator, r_: *const Rope, from: usize, to: usize, unit: []const u8) struct { text: []const u8, cursor: usize } {
    const row = r_.offsetToPoint(from).row;
    const line = g.lineContentRange(r_, row);
    const ws = ropeText(arena, r_, line.start, skipBlanks(r_, line.start, from));
    const opener = lastNonBlankChar(r_, line.start, from) orelse 0;
    if (!isOpenBracket(opener)) {
        const text = std.mem.concat(arena, u8, &.{ "\n", ws }) catch oom();
        return .{ .text = text, .cursor = text.len };
    }
    const inner = std.mem.concat(arena, u8, &.{ "\n", ws, unit }) catch oom();
    const after_end = g.lineContentRange(r_, r_.offsetToPoint(to).row).end;
    var it = r_.charsAt(skipBlanks(r_, to, after_end));
    if (it.next()) |next| if (next == closerOf(opener)) {
        const text = std.mem.concat(arena, u8, &.{ inner, "\n", ws }) catch oom();
        return .{ .text = text, .cursor = inner.len };
    };
    return .{ .text = inner, .cursor = inner.len };
}

/// Whether the character before `offset` is `c`.
fn prevCharIs(r_: *const Rope, offset: usize, c: u21) bool {
    var it = r_.reversedCharsAt(offset);
    const prev = it.next() orelse return false;
    return prev == c;
}

fn cpLen(c: u21) usize {
    return std.unicode.utf8CodepointSequenceLength(c) catch unreachable;
}

/// The offset of row `row`, or the end of the text past the last row.
fn lineOffset(r_: *const Rope, max_row: u32, row: u32) usize {
    return if (row > max_row) r_.len() else r_.pointToOffset(.{ .row = row, .column = 0 });
}

fn signed(n: usize) isize {
    return @intCast(n);
}

/// `offset + delta`, which selections being sorted and disjoint keep in range.
fn shift(offset: usize, delta: isize) usize {
    return @intCast(signed(offset) + delta);
}

fn repeat(arena: Allocator, s: []const u8, n: usize) []u8 {
    const out = arena.alloc(u8, s.len * n) catch oom();
    for (0..n) |i| @memcpy(out[i * s.len ..][0..s.len], s);
    return out;
}

fn appendRange(gpa: Allocator, out: *std.ArrayList(u8), r_: *const Rope, start: usize, end: usize) void {
    var it = r_.chunksInRange(start, end);
    while (it.next()) |chunk| out.appendSlice(gpa, chunk) catch oom();
}

fn ropeText(gpa: Allocator, r_: *const Rope, start: usize, end: usize) []u8 {
    var out: std.ArrayList(u8) = .empty;
    appendRange(gpa, &out, r_, start, end);
    return out.toOwnedSlice(gpa) catch oom();
}

/// The rows of line `row` as `wrap` lays it out, with the line's text they point into.
const WrappedLine = struct {
    /// Where the line starts in the rope.
    start: usize,
    text: []u8,
    wrapped: layout.Wrapped,
    /// Rows a cursor can be on: outside insert mode, not the empty row a line that fills
    /// its last row exactly gets for its end.
    rows: usize,
    /// The line column (`goal_column`'s unit, counted from the line's start as `move_line`
    /// counts it) of each cell of `wrapped`, then of the line's end. A tab after a wrap
    /// indicator takes other columns on screen than in the line, so the two can drift
    /// apart within a row.
    line_cols: []u32,

    fn init(gpa: Allocator, r_: *const Rope, row: u32, wrap: layout.Wrap, insert_mode: bool) WrappedLine {
        const range = g.lineContentRange(r_, row);
        const text = ropeText(gpa, r_, range.start, range.end);
        const wrapped = layout.wrapLineWith(gpa, text, wrap) catch oom();
        const all = wrapped.rows;
        const rows = if (!insert_mode and all.len > 1 and all[all.len - 1].cells.len == 0) all.len - 1 else all.len;
        const line_cols = gpa.alloc(u32, wrapped.cells.len + 1) catch oom();
        var col: u32 = 0;
        for (wrapped.cells, line_cols[0..wrapped.cells.len]) |c, *lc| {
            lc.* = col;
            col +|= display_width.clusterWidth(text[c.byte_start..c.byte_end], col, wrap.tab_size);
        }
        line_cols[wrapped.cells.len] = col;
        return .{ .start = range.start, .text = text, .wrapped = wrapped, .rows = rows, .line_cols = line_cols };
    }

    fn deinit(w: WrappedLine, gpa: Allocator) void {
        gpa.free(w.line_cols);
        w.wrapped.deinit(gpa);
        gpa.free(w.text);
    }

    /// The line columns of row `vrow`'s cells, then of where the row's text ends.
    fn rowLineCols(w: *const WrappedLine, vrow: usize) []const u32 {
        var first: usize = 0;
        for (w.wrapped.rows[0..vrow]) |r| first += r.cells.len;
        return w.line_cols[first..][0 .. w.wrapped.rows[vrow].cells.len + 1];
    }

    /// The column after row `vrow`'s text.
    fn rowEndCol(w: *const WrappedLine, vrow: usize) u32 {
        const row = w.wrapped.rows[vrow];
        if (row.cells.len == 0) return row.eol_col;
        const last = row.cells[row.cells.len - 1];
        return @as(u32, last.col) + last.width;
    }

    /// The byte of the line under column `goal` of row `vrow`, or the row's last character
    /// (its end in insert mode, on the line's last row) when the row is shorter.
    fn byteAt(w: *const WrappedLine, vrow: usize, goal: u32, insert_mode: bool) u32 {
        const row = w.wrapped.rows[vrow];
        for (row.cells) |c| if (goal < @as(u32, c.col) + c.width) return c.byte_start;
        if (row.has_eol_slot and (insert_mode or row.cells.len == 0)) return row.byte_end;
        if (row.cells.len > 0) return row.cells[row.cells.len - 1].byte_start;
        return row.byte_start;
    }

    /// The column of row `vrow` that line column `line_col` falls on, or null when it is
    /// before the row's text. Past the row's text, as many columns past its end.
    fn screenCol(w: *const WrappedLine, vrow: usize, line_col: u32) ?u32 {
        const row = w.wrapped.rows[vrow];
        const lcs = w.rowLineCols(vrow);
        if (line_col < lcs[0]) return null;
        for (row.cells, 0..) |c, i| if (line_col < lcs[i + 1]) {
            return @as(u32, c.col) + @min(line_col - lcs[i], c.width - 1);
        };
        return w.rowEndCol(vrow) + (line_col - lcs[row.cells.len]);
    }

    /// The line column that column `col` of row `vrow` stands for: within the wrap
    /// indicator, that many columns before the row's first character; past the row's text,
    /// that many past its end.
    fn lineCol(w: *const WrappedLine, vrow: usize, col: u32) u32 {
        const row = w.wrapped.rows[vrow];
        const lcs = w.rowLineCols(vrow);
        for (row.cells, 0..) |c, i| if (col < @as(u32, c.col) + c.width) {
            if (col < c.col) return lcs[i] -| (c.col - col);
            return lcs[i] + @min(col - c.col, lcs[i + 1] - lcs[i] - 1);
        };
        const end = w.rowEndCol(vrow);
        return if (col >= end) lcs[row.cells.len] + (col - end) else lcs[row.cells.len] -| (end - col);
    }
};

/// `r` moved `m.count` rows of the view up or down, keeping the column it is on within its
/// row. `goal_column` stays in `move_line`'s unit (columns from the line's start), so `j`/`k`
/// and `gj`/`gk` can be mixed as in Vim.
fn movedVisualRow(gpa: Allocator, r_: *const Rope, r: SelectionRange, m: anytype, wrap: layout.Wrap, insert_mode: bool) SelectionRange {
    const max_row = r_.maxPoint().row;
    const p = r_.offsetToPoint(r.cursor(r_));
    var row = p.row;
    var line = WrappedLine.init(gpa, r_, row, wrap, insert_mode);
    defer line.deinit(gpa);
    const pos = layout.byteColToVisualPosWith(line.text, p.column, wrap);
    var vrow: usize = @min(pos.row, line.rows - 1);
    // `goal_column` counts from the line's start, as `j`/`k` keep it; within a row it is
    // the column of the row it falls on, and like Vim no further right than the row's last.
    const goal: u32 = if (r.goal_column) |col|
        (if (line.screenCol(vrow, col)) |c| @min(c, wrap.width -| 1) else pos.col)
    else
        pos.col;
    var left = m.count;
    while (left > 0) : (left -= 1) {
        switch (m.dir) {
            .forward => if (vrow + 1 < line.rows) {
                vrow += 1;
            } else if (row < max_row) {
                row += 1;
                line.deinit(gpa);
                line = WrappedLine.init(gpa, r_, row, wrap, insert_mode);
                vrow = 0;
            } else break,
            .backward => if (vrow > 0) {
                vrow -= 1;
            } else if (row > 0) {
                row -= 1;
                line.deinit(gpa);
                line = WrappedLine.init(gpa, r_, row, wrap, insert_mode);
                vrow = line.rows - 1;
            } else break,
        }
    }
    const target = line.start + line.byteAt(vrow, goal, insert_mode);
    var moved = r.putCursor(r_, target, m.behavior == .extend);
    moved.goal_column = line.lineCol(vrow, goal);
    return moved;
}

/// `r` with its head (the point) moved as `move_point` says.
fn movedPoint(r_: *const Rope, r: SelectionRange, m: anytype, tab_size: u32) SelectionRange {
    var to = r.head;
    var goal_column: ?u32 = null;
    const row = r_.offsetToPoint(to).row;
    const line = g.lineContentRange(r_, row);
    const forward = m.dir == .forward;
    switch (m.to) {
        .char => to = if (forward) g.nthNextGraphemeBoundary(r_, to, m.count) else g.nthPrevGraphemeBoundary(r_, to, m.count),
        .word => for (0..m.count) |_| {
            to = wordEdge(r_, to, m.dir);
        },
        .line => {
            const goal = r.goal_column orelse g.displayColumnWithTab(r_, to, tab_size);
            const target = if (forward) @min(row +| m.count, r_.maxPoint().row) else row -| m.count;
            to = g.offsetAtDisplayColumnCoveringWithTab(r_, target, goal, tab_size) orelse g.lineContentRange(r_, target).end;
            goal_column = goal;
        },
        .paragraph => to = g.moveParagraphOffset(r_, to, m.dir, m.count),
        .line_edge => to = if (forward) line.end else line.start,
        .buffer_edge => to = if (forward) r_.len() else 0,
        .indentation => to = skipBlanks(r_, line.start, line.end),
        .line_rest => to = if (to < line.end) line.end else g.nextGraphemeBoundary(r_, to),
    }
    return .{ .anchor = if (m.behavior == .extend) r.anchor else to, .head = to, .goal_column = goal_column };
}

/// Past the next word from `from`, or at the start of the one before it, over anything that
/// is not a word on the way.
fn wordEdge(r_: *const Rope, from: usize, dir: Direction) usize {
    var pos = from;
    var in_word = false;
    switch (dir) {
        .forward => {
            var it = r_.charsAt(from);
            while (it.next()) |c| {
                const word = g.categorizeChar(c) == .word;
                if (in_word and !word) break;
                in_word = word;
                pos += cpLen(c);
            }
        },
        .backward => {
            var it = r_.reversedCharsAt(from);
            while (it.next()) |c| {
                const word = g.categorizeChar(c) == .word;
                if (in_word and !word) break;
                in_word = word;
                pos -= cpLen(c);
            }
        },
    }
    return pos;
}

fn anyNonEmpty(ranges: []const SelectionRange) bool {
    for (ranges) |r| if (!r.isEmpty()) return true;
    return false;
}

/// The text of each range, for a register (the caller's, from `gpa`).
fn yank(gpa: Allocator, r_: *const Rope, ranges: []const SelectionRange) [][]u8 {
    const out = gpa.alloc([]u8, ranges.len) catch oom();
    for (ranges, out) |r, *s| s.* = ropeText(gpa, r_, r.from(), r.to());
    return out;
}

/// Every row a range touches (a non-empty range does not touch the row it ends at the
/// start of), sorted and deduplicated, in `arena`.
fn touchedRows(arena: Allocator, r_: *const Rope, ranges: []const SelectionRange) []u32 {
    var rows: std.ArrayList(u32) = .empty;
    for (ranges) |r| {
        const start_row = r_.offsetToPoint(r.from()).row;
        const end_anchor = if (!r.isEmpty()) g.prevGraphemeBoundary(r_, r.to()) else r.to();
        const end_row = r_.offsetToPoint(end_anchor).row;
        var row = start_row;
        while (row <= end_row) : (row += 1) rows.append(arena, row) catch oom();
    }
    return sortDedup(u32, rows.items);
}

fn sortDedup(comptime T: type, items: []T) []T {
    std.mem.sortUnstable(T, items, {}, std.sort.asc(T));
    if (items.len == 0) return items;
    var kept: usize = 1;
    for (items[1..]) |x| if (x != items[kept - 1]) {
        items[kept] = x;
        kept += 1;
    };
    return items[0..kept];
}

fn splitOnNewlines(r_: *const Rope, gpa: Allocator, r: SelectionRange, out: *std.ArrayList(SelectionRange)) void {
    const from = r.from();
    const to = r.to();
    const before = out.items.len;
    var seg_start = from;
    var pos = from;
    var it = r_.charsAt(from);
    while (pos < to) {
        const c = it.next() orelse break;
        const l = cpLen(c);
        if (c == '\n') {
            if (pos > seg_start) out.append(gpa, .init(seg_start, pos)) catch oom();
            seg_start = pos + l;
        }
        pos += l;
    }
    if (to > seg_start or out.items.len == before) out.append(gpa, .init(seg_start, to)) catch oom();
}

/// Helix `copy_selection_on_{next,prev}_line`: copies every range `count` times, one
/// selection-height apart, skipping lines too short to hold the columns. The last copy of
/// the primary range becomes primary so repeats keep going.
fn copySelectionVertical(gpa: Allocator, r_: *const Rope, current: *const SelectionSet, dir: Direction, count: u32, tab_size: u32) SelectionSet {
    const max_row = r_.maxPoint().row;
    var ranges: std.ArrayList(SelectionRange) = .empty;
    defer ranges.deinit(gpa);
    ranges.appendSlice(gpa, current.items()) catch oom();
    var primary_index = current.primary_index;
    for (current.items(), 0..) |r, ix| {
        const anchor_end, const head_end = switch (std.math.order(r.anchor, r.head)) {
            .lt => .{ r.anchor, g.prevGraphemeBoundary(r_, r.head) },
            .gt => .{ g.prevGraphemeBoundary(r_, r.anchor), r.head },
            .eq => .{ r.anchor, r.head },
        };
        const a_row = r_.offsetToPoint(anchor_end).row;
        const h_row = r_.offsetToPoint(head_end).row;
        const a_col = g.displayColumnWithTab(r_, anchor_end, tab_size);
        const h_col = g.displayColumnWithTab(r_, head_end, tab_size);
        const height = (if (a_row > h_row) a_row - h_row else h_row - a_row) + 1;
        var added: u32 = 0;
        var shift_by = height;
        while (added < count) {
            const rows: ?[2]u32 = switch (dir) {
                .forward => if (std.math.add(u32, a_row, shift_by) catch null) |ar|
                    (if (std.math.add(u32, h_row, shift_by) catch null) |hr| .{ ar, hr } else null)
                else
                    null,
                .backward => if (std.math.sub(u32, a_row, shift_by) catch null) |ar|
                    (if (std.math.sub(u32, h_row, shift_by) catch null) |hr| .{ ar, hr } else null)
                else
                    null,
            };
            const rw = rows orelse break;
            if (@max(rw[0], rw[1]) > max_row) break;
            shift_by +|= height;
            const new_a = g.offsetAtDisplayColumnCoveringWithTab(r_, rw[0], a_col, tab_size) orelse continue;
            const new_h = g.offsetAtDisplayColumnCoveringWithTab(r_, rw[1], h_col, tab_size) orelse continue;
            if (ix == current.primary_index) primary_index = ranges.items.len;
            ranges.append(gpa, SelectionRange.point(new_a).putCursor(r_, new_h, true)) catch oom();
            added += 1;
        }
    }
    return .init(gpa, ranges.items, primary_index);
}

test "common affixes are trimmed to whole characters" {
    const expectRange = struct {
        fn f(want: [2]usize, got: ByteRange) !void {
            try std.testing.expectEqual(want[0], got.start);
            try std.testing.expectEqual(want[1], got.end);
        }
    }.f;
    // "é" (C3 A9) and "è" (C3 A8) share their first byte; "é" and "©" (C2 A9) their last.
    var r = trimCommonAffixes("aé\n", "aè\n");
    try expectRange(.{ 1, 3 }, r.old);
    try expectRange(.{ 1, 3 }, r.new);
    r = trimCommonAffixes("xé", "x©");
    try expectRange(.{ 1, 3 }, r.old);
    try expectRange(.{ 1, 3 }, r.new);
    r = trimCommonAffixes("ab", "ab");
    try expectRange(.{ 2, 2 }, r.old);
    try expectRange(.{ 2, 2 }, r.new);
}

test "Document.applyPointEditsFor: rejects invalid ranges without mutating the buffer" {
    const gpa = std.testing.allocator;
    var doc = Document.init(gpa, "aéb\ncd\n");
    defer doc.deinit();
    var ctx = doc.newViewContext();
    defer ctx.deinit(gpa);
    defer doc.closeViewContext(&ctx);

    // Reversed range
    try std.testing.expectError(error.ReversedRange, doc.applyPointEditsFor(&ctx, &.{
        .{ .start = Point.init(0, 3), .end = Point.init(0, 1), .new_text = "x" },
    }));
    // Past-end row and column
    try std.testing.expectError(error.PastEnd, doc.applyPointEditsFor(&ctx, &.{
        .{ .start = Point.init(9, 0), .end = Point.init(9, 0), .new_text = "x" },
    }));
    try std.testing.expectError(error.PastEnd, doc.applyPointEditsFor(&ctx, &.{
        .{ .start = Point.init(0, 99), .end = Point.init(0, 99), .new_text = "x" },
    }));
    // Splits multibyte UTF-8 char "é" (bytes 1..3)
    try std.testing.expectError(error.SplitsChar, doc.applyPointEditsFor(&ctx, &.{
        .{ .start = Point.init(0, 2), .end = Point.init(0, 3), .new_text = "x" },
    }));
    // Overlapping ranges (supplied out of order)
    try std.testing.expectError(error.Overlap, doc.applyPointEditsFor(&ctx, &.{
        .{ .start = Point.init(0, 1), .end = Point.init(0, 4), .new_text = "x" },
        .{ .start = Point.init(0, 0), .end = Point.init(0, 3), .new_text = "y" },
    }));

    // Buffer must remain untouched after all rejected batches.
    const untouched = doc.text(gpa);
    defer gpa.free(untouched);
    try std.testing.expectEqualStrings("aéb\ncd\n", untouched);

    // Valid disjoint out-of-order batch succeeds.
    const n = try doc.applyPointEditsFor(&ctx, &.{
        .{ .start = Point.init(1, 0), .end = Point.init(1, 2), .new_text = "CD" },
        .{ .start = Point.init(0, 1), .end = Point.init(0, 3), .new_text = "E" },
    });
    try std.testing.expectEqual(@as(usize, 2), n);
    const after = doc.text(gpa);
    defer gpa.free(after);
    try std.testing.expectEqualStrings("aEb\nCD\n", after);
}
