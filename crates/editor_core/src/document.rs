//! Headless multi-actor document engine backed by Zed's CRDT `text::Buffer`.
//!
//! Models two editing actors on the shared CRDT buffer:
//! - [`Actor::Human`] (`ReplicaId::LOCAL`), driving modal commands and selections.
//! - [`Actor::External`], merging disk writes (`ReplicaId::AGENT`) and other outside edits
//!   (`ReplicaId::EXTERNAL_EDITS`) concurrently.
//!
//! Both actors have independent CRDT-isolated Undo/Redo stacks.

use crate::command::{
    Actor, CaseMode, Command, Direction, EditCommand, HistoryCommand, Mode, MoveBehavior,
    SelectionTransform, SyntaxProvider, TextObject, VimWordTarget,
};
use crate::grapheme::{
    WordMotion, char_is_line_ending, display_column_with_tab, find_char_offset,
    find_matching_bracket, line_content_range, move_paragraph_offset, next_grapheme_boundary,
    nth_next_grapheme_boundary, nth_prev_grapheme_boundary,
    offset_at_display_column_covering_with_tab, paragraph_text_object, prev_grapheme_boundary,
    search_literal_next, surrounding_pair_text_object, vim_word_motion_offset, word_move_step,
    word_text_object,
};
use crate::selection::{AnchoredSelection, SelectionRange, SelectionSet};
use crate::syntax::{DocumentSyntax, LanguageId, ParseJob, ParsedTree, SyntaxOptions};
use editor_protocol::{SemanticSpan, TAB_WIDTH};
use rope::{Point, Rope};
use rustc_hash::FxHashMap;
use similar::{DiffOp, TextDiff};
use smallvec::SmallVec;
use std::ops::Range;
use std::sync::Arc;
use std::time::Duration;
use sum_tree::Bias;
use text::{
    Buffer, BufferId, BufferSnapshot, LineEnding, Operation, ReplicaId, Subscription, TransactionId,
};

type SelectionCheckpoint = (SmallVec<[AnchoredSelection; 1]>, usize);

/// Stored contents and shape of a register.
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct RegisterValue {
    pub values: Vec<String>,
    pub linewise: bool,
}

/// Workspace-wide register bank shared across views (including the `'/'` search register).
#[derive(Clone, Debug, Default)]
pub struct RegisterBank {
    registers: FxHashMap<char, RegisterValue>,
}

impl RegisterBank {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn get(&self, register: char) -> Option<&RegisterValue> {
        if register == '_' {
            return None;
        }
        self.registers.get(&register)
    }

    pub fn values(&self, register: char) -> Option<&[String]> {
        self.get(register).map(|v| v.values.as_slice())
    }

    pub fn set(&mut self, register: char, values: Vec<String>, linewise: bool) {
        if register == '_' {
            return;
        }
        self.registers
            .insert(register, RegisterValue { values, linewise });
    }

    pub fn search_pattern(&self) -> Option<&str> {
        self.registers
            .get(&'/')
            .and_then(|v| v.values.first())
            .map(String::as_str)
            .filter(|s| !s.is_empty())
    }

    pub fn set_search_pattern(&mut self, query: impl Into<String>) {
        self.registers.insert(
            '/',
            RegisterValue {
                values: vec![query.into()],
                linewise: false,
            },
        );
    }
}

/// Per-view cursor, mode, and transaction-grouping context isolated from shared [`Document`] text.
#[derive(Clone, Debug)]
pub struct ViewContext {
    anchored_selections: SmallVec<[AnchoredSelection; 1]>,
    primary_index: usize,
    mode: Mode,
    open_tx_depth: u32,
    active_tx_id: Option<TransactionId>,
    pending_tx_pre_selections: Option<SelectionCheckpoint>,
    syntax_expansion_stack: Vec<SelectionSet>,
}

impl ViewContext {
    fn from_snapshot(snapshot: &BufferSnapshot) -> Self {
        let initial_sel =
            SelectionSet::point(0).ensure_invariants(snapshot.as_rope(), Mode::Normal);
        let (anchored_selections, primary_index) = initial_sel.into_anchored(snapshot);
        Self {
            anchored_selections,
            primary_index,
            mode: Mode::Normal,
            open_tx_depth: 0,
            active_tx_id: None,
            pending_tx_pre_selections: None,
            syntax_expansion_stack: Vec::new(),
        }
    }

    #[inline]
    pub fn mode(&self) -> Mode {
        self.mode
    }
}

#[derive(Clone, Debug)]
struct ExternalTransaction {
    id: u64,
    edit_ids: Vec<clock::Lamport>,
}

/// A headless CRDT document with multi-cursor selections and actor-isolated undo/redo.
pub struct Document {
    buffer: Buffer,
    default_view: ViewContext,
    default_registers: RegisterBank,
    syntax: Option<Arc<dyn SyntaxProvider>>,
    doc_syntax: DocumentSyntax,
    syntax_sub: Subscription<usize>,
    tab_width: u8,
    insert_spaces: bool,

    // Human modal transaction tracking
    human_undo_selections: FxHashMap<TransactionId, (SelectionCheckpoint, SelectionCheckpoint)>,
    /// Set by a human undo; the next committed transaction clears the buffer's redo stack.
    human_redo_pending: bool,

    // External actor CRDT tracking
    disk_buffer: Buffer,
    /// Stamps disk writes, which reach `buffer` and `disk_buffer` alike.
    external_clock: clock::Lamport,
    /// Stamps the other outside edits, which reach `buffer` alone. Under `AGENT` they would
    /// leave gaps in the `AGENT` operations `disk_buffer` holds, while its version, counting
    /// per replica, would claim them: a disk write made after them would then be placed as
    /// if its author had seen them, and land on the wrong text.
    external_edit_clock: clock::Lamport,
    next_external_tx_id: u64,
    external_undo_stack: Vec<ExternalTransaction>,
    external_redo_stack: Vec<ExternalTransaction>,
}

impl Document {
    /// Creates a new document initialized with `initial_text`.
    pub fn new(initial_text: impl Into<String>) -> Self {
        let mut buffer = Buffer::new(ReplicaId::LOCAL, BufferId::new(1).unwrap(), initial_text);
        // Disable wall-clock transaction auto-grouping so modal command/insert
        // session boundaries control Undo granularity deterministically.
        buffer.set_group_interval(Duration::ZERO);
        let syntax_sub = buffer.subscribe();
        let disk_buffer = buffer.branch();

        let default_view = ViewContext::from_snapshot(buffer.snapshot());

        let mut external_clock = clock::Lamport::new(ReplicaId::AGENT);
        external_clock.observe(buffer.lamport_clock);
        let mut external_edit_clock = clock::Lamport::new(ReplicaId::EXTERNAL_EDITS);
        external_edit_clock.observe(buffer.lamport_clock);

        Self {
            buffer,
            default_view,
            default_registers: RegisterBank::new(),
            syntax: None,
            doc_syntax: DocumentSyntax::new(SyntaxOptions::default()),
            syntax_sub,
            tab_width: TAB_WIDTH as u8,
            insert_spaces: true,
            human_undo_selections: FxHashMap::default(),
            human_redo_pending: false,
            disk_buffer,
            external_clock,
            external_edit_clock,
            next_external_tx_id: 1,
            external_undo_stack: Vec::new(),
            external_redo_stack: Vec::new(),
        }
    }

    pub fn set_syntax_provider(&mut self, provider: Option<Arc<dyn SyntaxProvider>>) {
        self.syntax = provider;
    }

    /// Sets the Tree-sitter language for syntax highlighting and AST selection.
    ///
    /// The tree is built by the next [`Self::take_parse_job`] (or [`Self::parse_syntax_now`]).
    pub fn set_language(&mut self, language: Option<LanguageId>) {
        self.doc_syntax.set_language(language);
    }

    #[inline]
    pub fn language(&self) -> Option<LanguageId> {
        self.doc_syntax.language()
    }

    /// Updates Tree-sitter syntax enable/disable toggles.
    pub fn set_syntax_options(&mut self, options: SyntaxOptions) {
        self.doc_syntax.set_options(options);
    }

    /// Hands out a reparse of the current text when the syntax tree is stale.
    ///
    /// Edits never parse inline; run the job anywhere (typically a background thread) and pass
    /// the result to [`Self::finish_parse`].
    pub fn take_parse_job(&mut self) -> Option<ParseJob> {
        self.doc_syntax.take_parse_job(self.buffer.as_rope())
    }

    /// Installs a finished parse. Returns `false` when the result is obsolete.
    pub fn finish_parse(&mut self, parsed: ParsedTree) -> bool {
        self.doc_syntax.finish_parse(parsed)
    }

    /// Takes back a parse job that will never run; see [`DocumentSyntax::cancel_parse`].
    pub fn cancel_parse(&mut self, job: ParseJob) {
        self.doc_syntax.cancel_parse(job);
    }

    /// Brings the syntax tree up to date on the calling thread (tests and tools).
    pub fn parse_syntax_now(&mut self) {
        while let Some(job) = self.take_parse_job() {
            self.finish_parse(job.run());
        }
    }

    #[inline]
    pub fn syntax_options(&self) -> SyntaxOptions {
        self.doc_syntax.options()
    }

    #[inline]
    pub fn syntax_tree(&self) -> Option<&tree_sitter::Tree> {
        self.doc_syntax.tree()
    }

    /// Computes viewport-scoped syntax highlight spans for logical lines `start_line..end_line`.
    pub fn highlight_lines(&self, start_line: u32, end_line: u32) -> Vec<Vec<SemanticSpan>> {
        self.doc_syntax
            .highlight_lines(self.buffer.as_rope(), start_line, end_line)
    }

    fn needs_syntax_sync(&self) -> bool {
        self.doc_syntax.options().enabled && self.doc_syntax.language().is_some()
    }

    fn sync_syntax_after_mutation(&mut self, old_rope: Option<Rope>) {
        let patch = self.syntax_sub.consume();
        if let Some(old_rope) = old_rope {
            self.doc_syntax
                .apply_patch(&old_rope, self.buffer.as_rope(), patch.edits());
        }
    }

    pub fn set_tab_config(&mut self, tab_width: u8, insert_spaces: bool) {
        self.tab_width = tab_width.clamp(1, 16);
        self.insert_spaces = insert_spaces;
    }

    #[inline]
    pub fn tab_width(&self) -> u8 {
        self.tab_width
    }

    #[inline]
    pub fn insert_spaces(&self) -> bool {
        self.insert_spaces
    }

    #[inline]
    pub fn text(&self) -> String {
        self.buffer.text()
    }

    #[inline]
    pub fn len(&self) -> usize {
        self.buffer.len()
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.buffer.is_empty()
    }

    #[inline]
    pub fn mode(&self) -> Mode {
        self.default_view.mode
    }

    #[inline]
    pub fn rope(&self) -> &Rope {
        self.buffer.as_rope()
    }

    #[inline]
    pub fn snapshot(&self) -> &BufferSnapshot {
        self.buffer.snapshot()
    }

    /// Returns the last known disk text tracked by the CRDT disk branch.
    #[inline]
    pub fn disk_text(&self) -> String {
        self.disk_buffer.text()
    }

    /// Returns `true` if the live buffer differs from the last known disk branch.
    #[inline]
    pub fn is_dirty(&self) -> bool {
        self.buffer
            .snapshot()
            .has_edits_since(&self.disk_buffer.version())
    }

    /// Resets the disk CRDT branch to match the current buffer (called after saving to disk).
    pub fn reset_disk_snapshot_to_buffer(&mut self) {
        self.disk_buffer = self.buffer.branch();
    }

    /// Creates a fresh [`ViewContext`] starting at the document's last active cursor in Normal mode.
    pub fn new_view_context(&self) -> ViewContext {
        let mut ctx = ViewContext {
            anchored_selections: self.default_view.anchored_selections.clone(),
            primary_index: self.default_view.primary_index,
            mode: Mode::Normal,
            open_tx_depth: 0,
            active_tx_id: None,
            pending_tx_pre_selections: None,
            syntax_expansion_stack: Vec::new(),
        };
        let resolved = self.selections_for(&ctx);
        let (anchored, primary) = resolved.into_anchored(self.buffer.snapshot());
        ctx.anchored_selections = anchored;
        ctx.primary_index = primary;
        ctx
    }

    /// Closes an external [`ViewContext`], committing any open transaction and remembering its
    /// final cursor position as the document's default checkpoint for subsequent attaches.
    pub fn close_view_context(&mut self, ctx: &mut ViewContext) {
        while ctx.open_tx_depth > 0 {
            self.apply_history_command_for(ctx, HistoryCommand::CommitTransaction);
        }
        ctx.mode = Mode::Normal;
        ctx.syntax_expansion_stack.clear();
        self.reconcile_selections_for(ctx);
        self.default_view.anchored_selections = ctx.anchored_selections.clone();
        self.default_view.primary_index = ctx.primary_index;
        self.default_view.mode = Mode::Normal;
    }

    /// Collapses `ctx`'s selections to one cursor at byte `offset` (clamped to the text), as a
    /// jump to a location does.
    pub fn set_cursor_for(&mut self, ctx: &mut ViewContext, offset: usize) {
        let snapshot = self.buffer.snapshot();
        let offset = offset.min(snapshot.as_rope().len());
        let set = SelectionSet::point(offset).ensure_invariants(snapshot.as_rope(), ctx.mode);
        let (anchored, primary) = set.into_anchored(snapshot);
        ctx.anchored_selections = anchored;
        ctx.primary_index = primary;
        ctx.syntax_expansion_stack.clear();
    }

    /// Returns the resolved, invariant-checked selections for `ctx` against the current snapshot.
    pub fn selections_for(&self, ctx: &ViewContext) -> SelectionSet {
        SelectionSet::from_anchored(
            &ctx.anchored_selections,
            ctx.primary_index,
            self.buffer.snapshot(),
            ctx.mode,
        )
    }

    /// Returns the resolved, invariant-checked human selections against the current snapshot.
    pub fn selections(&self) -> SelectionSet {
        self.selections_for(&self.default_view)
    }

    pub fn register_values(&self, register: char) -> Option<&[String]> {
        self.default_registers.values(register)
    }

    /// Executes a single command on `ctx` using `registers`.
    pub fn execute_for(
        &mut self,
        ctx: &mut ViewContext,
        registers: &mut RegisterBank,
        cmd: Command,
    ) {
        match cmd {
            Command::SetMode(mode) => {
                ctx.mode = mode;
                self.reconcile_selections_for(ctx);
            }
            Command::Select(transform) => {
                self.apply_selection_transform_for(ctx, registers, transform)
            }
            Command::Edit(edit) => self.apply_edit_command_for(ctx, registers, edit),
            Command::History(hist) => self.apply_history_command_for(ctx, hist),
            // The server handles navigation before commands reach the document.
            Command::Navigate(_) => {}
        }
    }

    /// Executes a sequence of commands on `ctx` using `registers`.
    pub fn execute_all_for(
        &mut self,
        ctx: &mut ViewContext,
        registers: &mut RegisterBank,
        cmds: impl IntoIterator<Item = Command>,
    ) {
        for cmd in cmds {
            self.execute_for(ctx, registers, cmd);
        }
    }

    /// Executes a single command from the common command algebra.
    pub fn execute(&mut self, cmd: Command) {
        let mut ctx = std::mem::replace(
            &mut self.default_view,
            ViewContext::from_snapshot(self.buffer.snapshot()),
        );
        let mut regs = std::mem::take(&mut self.default_registers);
        self.execute_for(&mut ctx, &mut regs, cmd);
        self.default_view = ctx;
        self.default_registers = regs;
    }

    /// Executes a sequence of commands in order.
    pub fn execute_all(&mut self, cmds: impl IntoIterator<Item = Command>) {
        let mut ctx = std::mem::replace(
            &mut self.default_view,
            ViewContext::from_snapshot(self.buffer.snapshot()),
        );
        let mut regs = std::mem::take(&mut self.default_registers);
        self.execute_all_for(&mut ctx, &mut regs, cmds);
        self.default_view = ctx;
        self.default_registers = regs;
    }

    /// Replaces the view's selections, fixed up for its mode (aligned to graphemes, at least
    /// one wide outside Insert, sorted and merged).
    pub fn set_selections_for(&self, ctx: &mut ViewContext, set: SelectionSet) {
        let checked = set.ensure_invariants(self.buffer.as_rope(), ctx.mode);
        let (anchored, primary) = checked.into_anchored(self.buffer.snapshot());
        ctx.anchored_selections = anchored;
        ctx.primary_index = primary;
    }

    fn reconcile_selections_for(&self, ctx: &mut ViewContext) {
        let resolved = self.selections_for(ctx);
        let (anchored, primary) = resolved.into_anchored(self.buffer.snapshot());
        ctx.anchored_selections = anchored;
        ctx.primary_index = primary;
    }

    fn reconcile_default_view(&mut self) {
        let resolved = self.selections_for(&self.default_view);
        let (anchored, primary) = resolved.into_anchored(self.buffer.snapshot());
        self.default_view.anchored_selections = anchored;
        self.default_view.primary_index = primary;
    }

    fn apply_selection_transform_for(
        &self,
        ctx: &mut ViewContext,
        registers: &RegisterBank,
        transform: SelectionTransform,
    ) {
        if !matches!(
            transform,
            SelectionTransform::ExpandSyntax | SelectionTransform::ShrinkSyntax
        ) {
            ctx.syntax_expansion_stack.clear();
        }
        let rope = self.buffer.as_rope();
        let current = self.selections_for(ctx);
        let prev = current.clone();
        let is_expand = matches!(transform, SelectionTransform::ExpandSyntax);
        let is_shrink = matches!(transform, SelectionTransform::ShrinkSyntax);
        let tab_size = u32::from(self.tab_width.max(1));
        let next = match transform {
            SelectionTransform::MoveGrapheme {
                dir,
                count,
                behavior,
            } => {
                let extend = behavior == MoveBehavior::Extend;
                current.transform(|r| {
                    let cur = r.cursor(rope);
                    let target = match dir {
                        Direction::Forward => {
                            let next = nth_next_grapheme_boundary(rope, cur, count as usize);
                            if !extend && next == rope.len() && !rope.is_empty() {
                                prev_grapheme_boundary(rope, rope.len())
                            } else {
                                next
                            }
                        }
                        Direction::Backward => {
                            nth_prev_grapheme_boundary(rope, cur, count as usize)
                        }
                    };
                    r.put_cursor(rope, target, extend)
                })
            }
            SelectionTransform::MoveLine {
                dir,
                count,
                behavior,
            } => {
                let extend = behavior == MoveBehavior::Extend;
                let max_row = rope.max_point().row;
                current.transform(|r| {
                    let cur = r.cursor(rope);
                    let row = rope.offset_to_point(cur).row;
                    let goal_col = r
                        .goal_column
                        .unwrap_or_else(|| display_column_with_tab(rope, cur, tab_size));
                    let target_row = match dir {
                        Direction::Forward => row.saturating_add(count).min(max_row),
                        Direction::Backward => row.saturating_sub(count),
                    };
                    let (line_start, line_end) = line_content_range(rope, target_row);
                    let raw_target = offset_at_display_column_covering_with_tab(
                        rope, target_row, goal_col, tab_size,
                    )
                    .unwrap_or(line_end);
                    let target = if ctx.mode != Mode::Insert
                        && raw_target == line_end
                        && line_end > line_start
                    {
                        prev_grapheme_boundary(rope, line_end)
                    } else {
                        raw_target
                    };
                    let mut moved = r.put_cursor(rope, target, extend);
                    moved.goal_column = Some(goal_col);
                    moved
                })
            }
            SelectionTransform::MoveWordStart {
                dir,
                kind,
                count,
                behavior,
            } => {
                let motion = match dir {
                    Direction::Forward => WordMotion::NextStart(kind),
                    Direction::Backward => WordMotion::PrevStart(kind),
                };
                self.apply_word_motion(current, motion, count as usize, behavior)
            }
            SelectionTransform::MoveWordEnd {
                dir,
                kind,
                count,
                behavior,
            } => {
                let motion = match dir {
                    Direction::Forward => WordMotion::NextEnd(kind),
                    Direction::Backward => WordMotion::PrevEnd(kind),
                };
                self.apply_word_motion(current, motion, count as usize, behavior)
            }
            SelectionTransform::GotoLineStart { behavior } => {
                let extend = behavior == MoveBehavior::Extend;
                current.transform(|r| {
                    let cur = r.cursor(rope);
                    let row = rope.offset_to_point(cur).row;
                    let start = line_content_range(rope, row).0;
                    if extend && ctx.mode == Mode::Insert && r.is_empty() {
                        SelectionRange::new(cur, start)
                    } else {
                        r.put_cursor(rope, start, extend)
                    }
                })
            }
            SelectionTransform::GotoFirstNonBlank { behavior } => {
                let extend = behavior == MoveBehavior::Extend;
                current.transform(|r| {
                    let cur = r.cursor(rope);
                    let row = rope.offset_to_point(cur).row;
                    let (start, end) = line_content_range(rope, row);
                    let mut pos = start;
                    for ch in rope.chunks_in_range(start..end).flat_map(str::chars) {
                        if ch.is_whitespace() && !char_is_line_ending(ch) {
                            pos += ch.len_utf8();
                        } else {
                            break;
                        }
                    }
                    let target = if pos == end && end > start {
                        prev_grapheme_boundary(rope, end)
                    } else {
                        pos
                    };
                    if extend && ctx.mode == Mode::Insert && r.is_empty() {
                        SelectionRange::new(cur, target)
                    } else {
                        r.put_cursor(rope, target, extend)
                    }
                })
            }
            SelectionTransform::GotoLineEnd { behavior } => {
                let extend = behavior == MoveBehavior::Extend;
                current.transform(|r| {
                    let row = rope.offset_to_point(r.cursor(rope)).row;
                    let (start, end) = line_content_range(rope, row);
                    let target = if end > start {
                        prev_grapheme_boundary(rope, end)
                    } else {
                        end
                    };
                    if end == start && extend && ctx.mode == Mode::Insert && r.is_empty() {
                        SelectionRange::point(start)
                    } else {
                        r.put_cursor(rope, target, extend)
                    }
                })
            }
            SelectionTransform::GotoLine {
                line_1_based,
                behavior,
            } => {
                let extend = behavior == MoveBehavior::Extend;
                let max_row = rope.max_point().row;
                let target_row = line_1_based
                    .map(|l| l.saturating_sub(1).min(max_row))
                    .unwrap_or(max_row);
                let start = line_content_range(rope, target_row).0;
                current.transform(|r| r.put_cursor(rope, start, extend))
            }
            SelectionTransform::GotoDocumentEnd { behavior } => {
                let extend = behavior == MoveBehavior::Extend;
                let max_row = rope.max_point().row;
                let (start, end) = line_content_range(rope, max_row);
                let target = if end > start {
                    prev_grapheme_boundary(rope, end)
                } else {
                    end
                };
                current.transform(|r| r.put_cursor(rope, target, extend))
            }
            SelectionTransform::FindChar {
                ch,
                dir,
                inclusive,
                count,
                behavior,
            } => {
                let extend = behavior == MoveBehavior::Extend;
                current.transform(|r| {
                    let cur = r.cursor(rope);
                    if let Some(target) =
                        find_char_offset(rope, cur, ch, dir, inclusive, count as usize)
                    {
                        if extend
                            && ctx.mode == Mode::Insert
                            && r.is_empty()
                            && dir == Direction::Backward
                        {
                            SelectionRange::new(cur, target)
                        } else {
                            r.put_cursor(rope, target, extend)
                        }
                    } else {
                        r
                    }
                })
            }
            SelectionTransform::GotoMatchingBracket { behavior } => {
                let extend = behavior == MoveBehavior::Extend;
                current.transform(|r| {
                    let cur = r.cursor(rope);
                    if let Some(target) = find_matching_bracket(rope, cur) {
                        r.put_cursor(rope, target, extend)
                    } else {
                        r
                    }
                })
            }
            SelectionTransform::SelectLine { count } => {
                // Helix `extend_line_below`: select the lines the range touches, or extend
                // by `count` more lines when they are already fully selected.
                let count = count.max(1);
                let max_row = rope.max_point().row;
                let line_offset = |row: u32| {
                    if row > max_row {
                        rope.len()
                    } else {
                        rope.point_to_offset(Point::new(row, 0))
                    }
                };
                current.transform(|r| {
                    let start_row = rope.offset_to_point(r.from()).row;
                    let last = if r.is_empty() {
                        r.to()
                    } else {
                        prev_grapheme_boundary(rope, r.to())
                    };
                    let end_row = rope.offset_to_point(last).row;
                    let start = line_offset(start_row);
                    let end = line_offset(end_row + 1);
                    let extra = if r.from() == start && r.to() == end {
                        count
                    } else {
                        count - 1
                    };
                    let new_end_row = end_row.saturating_add(extra).min(max_row);
                    SelectionRange::new(start, line_offset(new_end_row + 1))
                })
            }
            SelectionTransform::SelectAll => {
                SelectionSet::single(SelectionRange::new(0, rope.len()))
            }
            SelectionTransform::TextObject { object, scope } => {
                let syntax = self.syntax.as_deref();
                let doc_syntax = &self.doc_syntax;
                current.transform(|r| {
                    let cur = r.cursor(rope);
                    let found = match object {
                        TextObject::Word(kind) => word_text_object(rope, cur, kind, scope),
                        TextObject::SurroundingPair(open, close) => {
                            surrounding_pair_text_object(rope, cur, open, close, scope)
                        }
                        TextObject::Paragraph => paragraph_text_object(rope, cur, scope),
                        TextObject::Syntax(kind) => syntax
                            .and_then(|s| s.syntax_object_range(rope, cur, kind, scope))
                            .or_else(|| doc_syntax.syntax_object_range(rope, cur, kind, scope))
                            .map(|range| (range.start, range.end)),
                    };
                    if let Some((s, e)) = found {
                        SelectionRange::new(s, e)
                    } else {
                        r
                    }
                })
            }
            SelectionTransform::ExpandSyntax => {
                let syntax = self.syntax.as_deref();
                let doc_syntax = &self.doc_syntax;
                current.transform(|r| {
                    if let Some(range) = syntax
                        .and_then(|s| s.expand_syntax_selection(rope, r.from()..r.to()))
                        .or_else(|| doc_syntax.expand_syntax_selection(r.from()..r.to()))
                    {
                        SelectionRange::new(range.start, range.end)
                    } else {
                        r
                    }
                })
            }
            SelectionTransform::ShrinkSyntax => {
                let syntax = self.syntax.as_deref();
                let doc_syntax = &self.doc_syntax;
                current.transform(|r| {
                    if let Some(range) = syntax
                        .and_then(|s| s.shrink_syntax_selection(rope, r.from()..r.to()))
                        .or_else(|| doc_syntax.shrink_syntax_selection(r.from()..r.to()))
                    {
                        SelectionRange::new(range.start, range.end)
                    } else {
                        r
                    }
                })
            }
            SelectionTransform::CollapseToCursor => {
                current.transform(|r| SelectionRange::point(r.cursor(rope)))
            }
            SelectionTransform::PlacePointAtStart => {
                current.transform(|r| SelectionRange::point(r.from()))
            }
            SelectionTransform::PlacePointAtEnd => {
                current.transform(|r| SelectionRange::point(r.to()))
            }
            SelectionTransform::FlipDirection => current.transform(|r| r.flip()),
            SelectionTransform::KeepPrimaryOnly => current.into_single(),
            SelectionTransform::CopySelectionVertical { dir, count } => {
                // Helix `copy_selection_on_{next,prev}_line`: copy every range `count` times,
                // one selection-height apart, skipping lines too short to hold the columns.
                // The last copy of the primary range becomes primary so repeats keep going.
                let max_row = rope.max_point().row;
                let mut ranges: SmallVec<[SelectionRange; 1]> = current.ranges().into();
                let mut primary_index = current.primary_index();
                for (ix, r) in current.ranges().iter().enumerate() {
                    let (anchor_end, head_end) = match r.anchor.cmp(&r.head) {
                        std::cmp::Ordering::Less => {
                            (r.anchor, prev_grapheme_boundary(rope, r.head))
                        }
                        std::cmp::Ordering::Greater => {
                            (prev_grapheme_boundary(rope, r.anchor), r.head)
                        }
                        std::cmp::Ordering::Equal => (r.anchor, r.head),
                    };
                    let a_row = rope.offset_to_point(anchor_end).row;
                    let h_row = rope.offset_to_point(head_end).row;
                    let a_col = display_column_with_tab(rope, anchor_end, tab_size);
                    let h_col = display_column_with_tab(rope, head_end, tab_size);
                    let height = a_row.abs_diff(h_row) + 1;
                    let mut added = 0;
                    let mut shift = height;
                    while added < count {
                        let rows = match dir {
                            Direction::Forward => {
                                a_row.checked_add(shift).zip(h_row.checked_add(shift))
                            }
                            Direction::Backward => {
                                a_row.checked_sub(shift).zip(h_row.checked_sub(shift))
                            }
                        };
                        let Some((ar, hr)) = rows.filter(|&(ar, hr)| ar.max(hr) <= max_row) else {
                            break;
                        };
                        shift = shift.saturating_add(height);
                        let (Some(new_a), Some(new_h)) = (
                            offset_at_display_column_covering_with_tab(rope, ar, a_col, tab_size),
                            offset_at_display_column_covering_with_tab(rope, hr, h_col, tab_size),
                        ) else {
                            continue;
                        };
                        if ix == current.primary_index() {
                            primary_index = ranges.len();
                        }
                        ranges.push(SelectionRange::point(new_a).put_cursor(rope, new_h, true));
                        added += 1;
                    }
                }
                SelectionSet::new(ranges, primary_index)
            }
            SelectionTransform::SplitSelectionOnNewlines => current.transform_iter(|r| {
                let from = r.from();
                let to = r.to();
                let mut out: SmallVec<[SelectionRange; 2]> = SmallVec::new();
                let mut seg_start = from;
                let mut pos = from;
                for ch in rope.chunks_in_range(from..to).flat_map(str::chars) {
                    let ch_len = ch.len_utf8();
                    if ch == '\n' {
                        if pos > seg_start {
                            out.push(SelectionRange::new(seg_start, pos));
                        }
                        seg_start = pos + ch_len;
                    }
                    pos += ch_len;
                }
                if to > seg_start || out.is_empty() {
                    out.push(SelectionRange::new(seg_start, to));
                }
                out.into_iter()
            }),
            SelectionTransform::MoveGraphemeOnLine {
                dir,
                count,
                behavior,
                clamp_before_eol,
            } => {
                let extend = behavior == MoveBehavior::Extend;
                current.transform(|r| {
                    let cur = r.cursor(rope);
                    let row = rope.offset_to_point(cur).row;
                    let (line_start, line_end) = line_content_range(rope, row);
                    let max_offset = if clamp_before_eol && line_end > line_start {
                        prev_grapheme_boundary(rope, line_end)
                    } else {
                        line_end
                    };
                    let mut target = cur;
                    for _ in 0..count {
                        match dir {
                            Direction::Forward => {
                                if target < max_offset {
                                    target = next_grapheme_boundary(rope, target).min(max_offset);
                                } else {
                                    break;
                                }
                            }
                            Direction::Backward => {
                                if target > line_start {
                                    target = prev_grapheme_boundary(rope, target).max(line_start);
                                } else {
                                    break;
                                }
                            }
                        }
                    }
                    if extend && ctx.mode == Mode::Insert && r.is_empty() {
                        SelectionRange::new(cur, target)
                    } else {
                        r.put_cursor(rope, target, extend)
                    }
                })
            }
            SelectionTransform::VimWordMotion {
                motion,
                kind,
                count,
                op_scope,
                behavior,
            } => {
                let extend = behavior == MoveBehavior::Extend;
                current.transform(|r| {
                    let cur = r.cursor(rope);
                    let target =
                        vim_word_motion_offset(rope, cur, motion, kind, count as usize, op_scope);
                    if op_scope.is_some() {
                        match motion {
                            VimWordTarget::NextStart | VimWordTarget::NextEnd => {
                                SelectionRange::new(cur, target.max(cur))
                            }
                            VimWordTarget::PrevStart => SelectionRange::new(target.min(cur), cur),
                            VimWordTarget::PrevEnd => {
                                let end = if target < cur && cur < rope.len() {
                                    next_grapheme_boundary(rope, cur)
                                } else {
                                    cur
                                };
                                SelectionRange::new(target.min(cur), end)
                            }
                        }
                    } else {
                        r.put_cursor(rope, target, extend)
                    }
                })
            }
            SelectionTransform::SelectLineRange { dir, count } => {
                let max_row = rope.max_point().row;
                let line_offset = |row: u32| {
                    if row > max_row {
                        rope.len()
                    } else {
                        rope.point_to_offset(Point::new(row, 0))
                    }
                };
                current.transform(|r| {
                    let row = rope.offset_to_point(r.cursor(rope)).row;
                    let (start_row, end_row) = match dir {
                        Direction::Forward => {
                            let Some(target) = row.checked_add(count) else {
                                return SelectionRange::point(r.cursor(rope));
                            };
                            if target > max_row {
                                return SelectionRange::point(r.cursor(rope));
                            }
                            (row, target)
                        }
                        Direction::Backward => {
                            let Some(target) = row.checked_sub(count) else {
                                return SelectionRange::point(r.cursor(rope));
                            };
                            (target, row)
                        }
                    };
                    SelectionRange::new(line_offset(start_row), line_offset(end_row + 1))
                })
            }
            SelectionTransform::EnsureLinewiseSelection => {
                let max_row = rope.max_point().row;
                let line_offset = |row: u32| {
                    if row > max_row {
                        rope.len()
                    } else {
                        rope.point_to_offset(Point::new(row, 0))
                    }
                };
                current.transform(|r| {
                    if r.anchor <= r.head {
                        let a_row = rope.offset_to_point(r.anchor).row;
                        let h_end = if r.is_empty() {
                            r.head
                        } else {
                            prev_grapheme_boundary(rope, r.head)
                        };
                        let h_row = rope.offset_to_point(h_end).row;
                        SelectionRange::new(line_offset(a_row), line_offset(h_row + 1))
                    } else {
                        let a_end = prev_grapheme_boundary(rope, r.anchor);
                        let a_row = rope.offset_to_point(a_end).row;
                        let h_row = rope.offset_to_point(r.head).row;
                        SelectionRange::new(line_offset(a_row + 1), line_offset(h_row))
                    }
                })
            }
            SelectionTransform::MoveParagraph {
                dir,
                count,
                behavior,
            } => {
                let extend = behavior == MoveBehavior::Extend;
                current.transform(|r| {
                    let cur = r.cursor(rope);
                    let target = move_paragraph_offset(rope, cur, dir, count as usize);
                    if extend && ctx.mode == Mode::Insert && r.is_empty() {
                        SelectionRange::new(cur, target)
                    } else {
                        r.put_cursor(rope, target, extend)
                    }
                })
            }
            SelectionTransform::SearchNext {
                dir,
                count,
                behavior,
            } => {
                let Some(query) = registers.search_pattern() else {
                    return;
                };
                let extend = behavior == MoveBehavior::Extend;
                current.transform(|r| {
                    let cur = r.cursor(rope);
                    let Some((start, end)) =
                        search_literal_next(rope, cur, query, dir, count as usize)
                    else {
                        return r;
                    };
                    if extend && ctx.mode == Mode::Insert && r.is_empty() {
                        SelectionRange::new(cur, start)
                    } else if extend {
                        r.put_cursor(rope, start, true)
                    } else {
                        SelectionRange::new(start, end)
                    }
                })
            }
        };
        if is_expand && next != prev {
            ctx.syntax_expansion_stack.push(prev);
        } else if is_shrink
            && let Some(prev) = ctx.syntax_expansion_stack.pop()
            && prev.ranges().iter().all(|r| r.to() <= rope.len())
        {
            self.set_selections_for(ctx, prev);
            return;
        }
        self.set_selections_for(ctx, next);
    }

    fn apply_word_motion(
        &self,
        current: SelectionSet,
        motion: WordMotion,
        count: usize,
        behavior: MoveBehavior,
    ) -> SelectionSet {
        let rope = self.buffer.as_rope();
        let extend = behavior == MoveBehavior::Extend;
        current.transform(|r| {
            let (new_a, new_h) = word_move_step(rope, r.anchor, r.head, count, motion);
            if extend {
                let target_range = SelectionRange::new(new_a, new_h);
                let target_cursor = if new_h == rope.len() && new_a == new_h {
                    new_h
                } else {
                    target_range.cursor(rope)
                };
                if target_cursor == rope.len() {
                    SelectionRange::new(r.anchor, rope.len())
                } else {
                    r.put_cursor(rope, target_cursor, true)
                }
            } else {
                SelectionRange::new(new_a, new_h)
            }
        })
    }

    fn apply_edit_command_for(
        &mut self,
        ctx: &mut ViewContext,
        registers: &mut RegisterBank,
        edit: EditCommand,
    ) {
        ctx.syntax_expansion_stack.clear();
        let current = self.selections_for(ctx);
        let rope = self.buffer.as_rope();

        match edit {
            EditCommand::InsertText(text) => {
                let edits: Vec<(Range<usize>, &str)> = current
                    .ranges()
                    .iter()
                    .map(|r| (r.from()..r.to(), text.as_str()))
                    .collect();
                let mut post = Vec::with_capacity(current.len());
                let mut delta: isize = 0;
                for r in current.ranges() {
                    let new_pos = (r.from() as isize + delta + text.len() as isize) as usize;
                    post.push(SelectionRange::point(new_pos));
                    delta += text.len() as isize - r.len() as isize;
                }
                self.commit_human_edits_for(
                    ctx,
                    edits,
                    SelectionSet::new(post.into(), current.primary_index()),
                );
            }
            EditCommand::InsertNewline => {
                self.apply_edit_command_for(
                    ctx,
                    registers,
                    EditCommand::InsertText("\n".to_owned()),
                );
            }
            EditCommand::InsertTab => {
                let tab_size = u32::from(self.tab_width.max(1));
                let mut edits: Vec<(Range<usize>, String)> = Vec::with_capacity(current.len());
                let mut post = Vec::with_capacity(current.len());
                let mut delta: isize = 0;
                for r in current.ranges() {
                    let text = if self.insert_spaces {
                        let col = display_column_with_tab(rope, r.from(), tab_size);
                        " ".repeat((tab_size - col % tab_size) as usize)
                    } else {
                        "\t".to_owned()
                    };
                    let new_pos = (r.from() as isize + delta + text.len() as isize) as usize;
                    post.push(SelectionRange::point(new_pos));
                    delta += text.len() as isize - r.len() as isize;
                    edits.push((r.from()..r.to(), text));
                }
                self.commit_human_edits_for(
                    ctx,
                    edits,
                    SelectionSet::new(post.into(), current.primary_index()),
                );
            }
            EditCommand::DeleteBackward { count } => {
                let deletions = current.ranges().iter().map(|r| {
                    if r.is_empty() {
                        nth_prev_grapheme_boundary(rope, r.from(), count as usize)..r.from()
                    } else {
                        r.from()..r.to()
                    }
                });
                self.commit_deletions_for(ctx, deletions.collect(), current.primary_index());
            }
            EditCommand::DeleteForward { count } => {
                let deletions = current.ranges().iter().map(|r| {
                    if r.is_empty() {
                        r.from()..nth_next_grapheme_boundary(rope, r.from(), count as usize)
                    } else {
                        r.from()..r.to()
                    }
                });
                self.commit_deletions_for(ctx, deletions.collect(), current.primary_index());
            }
            EditCommand::DeleteSelection { register } => {
                let has_non_empty = current.ranges().iter().any(|r| !r.is_empty());
                if let Some(reg) = register
                    && has_non_empty
                {
                    let yanked: Vec<String> = current
                        .ranges()
                        .iter()
                        .map(|r| rope.chunks_in_range(r.from()..r.to()).collect())
                        .collect();
                    registers.set(reg, yanked, false);
                }
                let deletions = current.ranges().iter().map(|r| r.from()..r.to());
                self.commit_deletions_for(ctx, deletions.collect(), current.primary_index());
            }
            EditCommand::DeleteSelectionLinewise { register } => {
                self.delete_lines_for(ctx, registers, &current, register, false);
            }
            EditCommand::ChangeSelectionLinewise { register } => {
                self.delete_lines_for(ctx, registers, &current, register, true);
            }
            EditCommand::ReplaceWithChar(ch) => {
                // Replace each grapheme cluster with `ch`, keeping line endings so a
                // multi-line selection keeps its line structure.
                let mut edits: Vec<(Range<usize>, String)> = Vec::new();
                let mut post = SmallVec::<[SelectionRange; 1]>::new();
                let mut delta: isize = 0;
                for r in current.ranges() {
                    let mut replacement = String::new();
                    let mut pos = r.from();
                    while pos < r.to() {
                        let next = next_grapheme_boundary(rope, pos).min(r.to());
                        if rope.chars_at(pos).next().is_some_and(char_is_line_ending) {
                            replacement.extend(rope.chunks_in_range(pos..next));
                        } else {
                            replacement.push(ch);
                        }
                        pos = next;
                    }
                    let new_from = r
                        .from()
                        .checked_add_signed(delta)
                        .expect("selections are sorted and disjoint");
                    post.push(
                        SelectionRange::new(new_from, new_from + replacement.len())
                            .with_direction(r.direction()),
                    );
                    delta += replacement.len() as isize - r.len() as isize;
                    if !r.is_empty() {
                        edits.push((r.from()..r.to(), replacement));
                    }
                }
                self.commit_human_edits_for(
                    ctx,
                    edits,
                    SelectionSet::new(post, current.primary_index()),
                );
            }
            EditCommand::ReplaceCharsAtCursor { ch, count } => {
                let count = count.max(1) as usize;
                let shift = |offset: usize, delta: isize| {
                    offset
                        .checked_add_signed(delta)
                        .expect("selections are sorted and disjoint")
                };
                let mut edits: Vec<(Range<usize>, String)> = Vec::new();
                let mut post = SmallVec::<[SelectionRange; 1]>::new();
                let mut delta: isize = 0;
                for r in current.ranges() {
                    let cur = r.cursor(rope);
                    let line_end = line_content_range(rope, rope.offset_to_point(cur).row).1;
                    let mut end = cur;
                    let mut taken = 0;
                    while taken < count && end < line_end {
                        end = next_grapheme_boundary(rope, end).min(line_end);
                        taken += 1;
                    }
                    if taken < count {
                        post.push(SelectionRange::new(
                            shift(r.anchor, delta),
                            shift(r.head, delta),
                        ));
                        continue;
                    }
                    let text = ch.to_string().repeat(count);
                    post.push(SelectionRange::point(
                        shift(cur, delta) + text.len() - ch.len_utf8(),
                    ));
                    delta += text.len() as isize - (end - cur) as isize;
                    edits.push((cur..end, text));
                }
                self.commit_human_edits_for(
                    ctx,
                    edits,
                    SelectionSet::new(post, current.primary_index()),
                );
            }
            EditCommand::Yank { register } => {
                if current.ranges().iter().any(|r| !r.is_empty()) {
                    let yanked: Vec<String> = current
                        .ranges()
                        .iter()
                        .map(|r| rope.chunks_in_range(r.from()..r.to()).collect())
                        .collect();
                    registers.set(register, yanked, false);
                }
            }
            EditCommand::YankLinewise { register } => {
                if current.ranges().iter().any(|r| !r.is_empty()) {
                    let yanked: Vec<String> = current
                        .ranges()
                        .iter()
                        .map(|r| rope.chunks_in_range(r.from()..r.to()).collect())
                        .collect();
                    registers.set(register, yanked, true);
                }
            }
            EditCommand::Paste {
                direction,
                register,
                count,
            } => {
                let Some(entry) = registers.get(register).cloned() else {
                    return;
                };
                if entry.values.is_empty() {
                    return;
                }
                let mut edits: Vec<(Range<usize>, Arc<str>)> = Vec::new();
                let mut post = SmallVec::<[SelectionRange; 1]>::new();
                let mut delta: isize = 0;
                if entry.linewise {
                    let max_row = rope.max_point().row;
                    for (ix, r) in current.ranges().iter().enumerate() {
                        let val = &entry.values[ix % entry.values.len()];
                        let content = val.strip_suffix('\n').unwrap_or(val.as_str());
                        let unit_nl = format!("{content}\n");
                        let row = rope.offset_to_point(r.cursor(rope)).row;
                        let (insert_at, payload, cursor_offset_in_payload) = match direction {
                            Direction::Forward => {
                                if row < max_row {
                                    let pos = rope.point_to_offset(Point::new(row + 1, 0));
                                    let rep = unit_nl.repeat(count.max(1) as usize);
                                    let lead = first_non_blank_in_str(content);
                                    (pos, rep, lead)
                                } else {
                                    let pos = rope.len();
                                    let need_prefix_nl =
                                        pos > 0 && rope.reversed_chars_at(pos).next() != Some('\n');
                                    let mut rep = String::new();
                                    if need_prefix_nl {
                                        rep.push('\n');
                                    }
                                    for i in 0..count.max(1) {
                                        if i > 0 {
                                            rep.push('\n');
                                        }
                                        rep.push_str(content);
                                    }
                                    if !need_prefix_nl {
                                        rep.push('\n');
                                    }
                                    let lead = usize::from(need_prefix_nl)
                                        + first_non_blank_in_str(content);
                                    (pos, rep, lead)
                                }
                            }
                            Direction::Backward => {
                                let pos = rope.point_to_offset(Point::new(row, 0));
                                let rep = unit_nl.repeat(count.max(1) as usize);
                                let lead = first_non_blank_in_str(content);
                                (pos, rep, lead)
                            }
                        };
                        let rep_len = payload.len();
                        let new_cursor =
                            (insert_at as isize + delta) as usize + cursor_offset_in_payload;
                        edits.push((insert_at..insert_at, Arc::from(payload)));
                        post.push(SelectionRange::point(new_cursor));
                        delta += rep_len as isize;
                    }
                } else {
                    for (ix, r) in current.ranges().iter().enumerate() {
                        let val = &entry.values[ix % entry.values.len()];
                        let repeated = val.repeat(count.max(1) as usize);
                        let rep_len = repeated.len();
                        let insert_at = match direction {
                            Direction::Forward => r.to(),
                            Direction::Backward => r.from(),
                        };
                        let new_start = (insert_at as isize + delta) as usize;
                        edits.push((insert_at..insert_at, Arc::from(repeated)));
                        post.push(SelectionRange::new(new_start, new_start + rep_len));
                        delta += rep_len as isize;
                    }
                }
                self.commit_human_edits_arc_for(
                    ctx,
                    edits,
                    SelectionSet::new(post, current.primary_index()),
                );
            }
            EditCommand::OpenLine { direction } => {
                let max_row = rope.max_point().row;
                let mut per_cursor: SmallVec<[(usize, usize); 1]> = SmallVec::new();
                for r in current.ranges() {
                    let row = rope.offset_to_point(r.cursor(rope)).row;
                    let (insert_at, cursor_shift) = match direction {
                        Direction::Forward => {
                            if row < max_row {
                                (rope.point_to_offset(Point::new(row + 1, 0)), 0)
                            } else {
                                (rope.len(), 1)
                            }
                        }
                        Direction::Backward => (rope.point_to_offset(Point::new(row, 0)), 0),
                    };
                    per_cursor.push((insert_at, cursor_shift));
                }
                let mut unique_inserts: Vec<usize> = per_cursor.iter().map(|(i, _)| *i).collect();
                unique_inserts.sort_unstable();
                unique_inserts.dedup();
                let edits: Vec<(Range<usize>, &str)> =
                    unique_inserts.iter().map(|&pos| (pos..pos, "\n")).collect();
                let mut post = SmallVec::<[SelectionRange; 1]>::new();
                for (insert_at, cursor_shift) in per_cursor {
                    let prior_inserts = unique_inserts.partition_point(|&p| p < insert_at);
                    let new_cursor = insert_at + prior_inserts + cursor_shift;
                    post.push(SelectionRange::point(new_cursor));
                }
                self.commit_human_edits_for(
                    ctx,
                    edits,
                    SelectionSet::new(post, current.primary_index()),
                );
            }
            EditCommand::Indent { count } => {
                let indent_unit = if self.insert_spaces {
                    " ".repeat(usize::from(self.tab_width.max(1)))
                } else {
                    "\t".to_owned()
                };
                let indent_str = indent_unit.repeat(count.max(1) as usize);
                let mut rows = Vec::new();
                for r in current.ranges() {
                    let start_row = rope.offset_to_point(r.from()).row;
                    let end_anchor = if !r.is_empty() {
                        prev_grapheme_boundary(rope, r.to())
                    } else {
                        r.to()
                    };
                    let end_row = rope.offset_to_point(end_anchor).row;
                    for row in start_row..=end_row {
                        rows.push(row);
                    }
                }
                rows.sort_unstable();
                rows.dedup();
                let edits: Vec<(Range<usize>, Arc<str>)> = rows
                    .iter()
                    .map(|&row| {
                        let off = rope.point_to_offset(Point::new(row, 0));
                        (off..off, Arc::from(indent_str.as_str()))
                    })
                    .collect();
                self.commit_human_edits_preserve_anchors_for(ctx, edits);
            }
            EditCommand::Outdent { count } => {
                let max_remove = (count.max(1) * u32::from(self.tab_width.max(1))) as usize;
                let mut rows = Vec::new();
                for r in current.ranges() {
                    let start_row = rope.offset_to_point(r.from()).row;
                    let end_anchor = if !r.is_empty() {
                        prev_grapheme_boundary(rope, r.to())
                    } else {
                        r.to()
                    };
                    let end_row = rope.offset_to_point(end_anchor).row;
                    for row in start_row..=end_row {
                        rows.push(row);
                    }
                }
                rows.sort_unstable();
                rows.dedup();
                let mut edits: Vec<(Range<usize>, &str)> = Vec::new();
                for row in rows {
                    let (start, end) = line_content_range(rope, row);
                    let mut remove_bytes = 0usize;
                    for ch in rope.chunks_in_range(start..end).flat_map(str::chars) {
                        if ch == '\t' && remove_bytes == 0 {
                            remove_bytes = 1;
                            break;
                        } else if ch == ' ' && remove_bytes < max_remove {
                            remove_bytes += 1;
                        } else {
                            break;
                        }
                    }
                    if remove_bytes > 0 {
                        edits.push((start..start + remove_bytes, ""));
                    }
                }
                self.commit_human_edits_preserve_anchors_for(ctx, edits);
            }
            EditCommand::JoinLines => {
                let max_row = rope.max_point().row;
                let mut rows_to_join = Vec::new();
                for r in current.ranges() {
                    let start_row = rope.offset_to_point(r.from()).row;
                    let end_anchor = if !r.is_empty() {
                        prev_grapheme_boundary(rope, r.to())
                    } else {
                        r.to()
                    };
                    let end_row = rope.offset_to_point(end_anchor).row;
                    if start_row == end_row {
                        if start_row < max_row {
                            rows_to_join.push(start_row);
                        }
                    } else {
                        for row in start_row..end_row {
                            rows_to_join.push(row);
                        }
                    }
                }
                rows_to_join.sort_unstable();
                rows_to_join.dedup();
                let mut edits: Vec<(Range<usize>, &str)> = Vec::new();
                for row in rows_to_join {
                    let (_, line_end) = line_content_range(rope, row);
                    let (next_start, next_end) = line_content_range(rope, row + 1);
                    let mut ws = next_start;
                    for ch in rope
                        .chunks_in_range(next_start..next_end)
                        .flat_map(str::chars)
                    {
                        if ch.is_whitespace() && !char_is_line_ending(ch) {
                            ws += ch.len_utf8();
                        } else {
                            break;
                        }
                    }
                    if line_end < ws {
                        edits.push((line_end..ws, " "));
                    }
                }
                self.commit_human_edits_preserve_anchors_for(ctx, edits);
            }
            EditCommand::SwitchCase { mode } => {
                let mut edits: Vec<(Range<usize>, Arc<str>)> = Vec::new();
                for r in current.ranges() {
                    if r.is_empty() {
                        continue;
                    }
                    let slice: String = rope.chunks_in_range(r.from()..r.to()).collect();
                    let converted: String = slice
                        .chars()
                        .flat_map(|c| {
                            let converted: Vec<char> = match mode {
                                CaseMode::Lower => c.to_lowercase().collect(),
                                CaseMode::Upper => c.to_uppercase().collect(),
                                CaseMode::Toggle => {
                                    if c.is_lowercase() {
                                        c.to_uppercase().collect()
                                    } else {
                                        c.to_lowercase().collect()
                                    }
                                }
                            };
                            converted.into_iter()
                        })
                        .collect();
                    edits.push((r.from()..r.to(), Arc::from(converted)));
                }
                self.commit_human_edits_preserve_anchors_for(ctx, edits);
            }
        }
    }

    /// Deletes the selected whole lines, yanking them linewise into `register`.
    ///
    /// `keep_last_line_break` leaves one empty line behind, as Vim's linewise change does;
    /// otherwise deleting the final line (which has no line break) also removes the line break
    /// before it so no empty line is left over.
    fn delete_lines_for(
        &mut self,
        ctx: &mut ViewContext,
        registers: &mut RegisterBank,
        current: &SelectionSet,
        register: Option<char>,
        keep_last_line_break: bool,
    ) {
        let rope = self.buffer.as_rope();
        if let Some(reg) = register
            && current.ranges().iter().any(|r| !r.is_empty())
        {
            let yanked: Vec<String> = current
                .ranges()
                .iter()
                .map(|r| rope.chunks_in_range(r.from()..r.to()).collect())
                .collect();
            registers.set(reg, yanked, true);
        }
        let mut deletions: SmallVec<[Range<usize>; 1]> = SmallVec::new();
        for r in current.ranges() {
            let (from, to) = (r.from(), r.to());
            let ends_with_line_break = to > from && rope.reversed_chars_at(to).next() == Some('\n');
            let range = if keep_last_line_break && ends_with_line_break {
                from..to - 1
            } else if !keep_last_line_break
                && from < to
                && to == rope.len()
                && from > 0
                && !ends_with_line_break
                && rope.reversed_chars_at(from).next() == Some('\n')
            {
                (from - 1)..to
            } else {
                from..to
            };
            deletions.push(range);
        }
        self.commit_deletions_for(ctx, deletions, current.primary_index());
    }

    /// Deletes one range per selection (sorted by start) and leaves a cursor at the
    /// post-edit position of each range's start. Ranges overlap when a delete count exceeds
    /// the gap between neighbouring cursors; they are merged into the disjoint edit list
    /// `Buffer::edit` requires.
    fn commit_deletions_for(
        &mut self,
        ctx: &mut ViewContext,
        deletions: SmallVec<[Range<usize>; 1]>,
        primary_index: usize,
    ) {
        let mut merged: Vec<Range<usize>> = Vec::with_capacity(deletions.len());
        for d in &deletions {
            match merged.last_mut() {
                Some(last) if d.start <= last.end => last.end = last.end.max(d.end),
                _ => merged.push(d.clone()),
            }
        }

        let mut post = SmallVec::with_capacity(deletions.len());
        let mut removed = 0;
        let mut next = 0;
        for d in &deletions {
            while let Some(m) = merged.get(next).filter(|m| m.end <= d.start) {
                removed += m.len();
                next += 1;
            }
            // Inside a merged range, the cursor collapses to that range's start.
            let inside = merged
                .get(next)
                .map_or(0, |m| d.start.saturating_sub(m.start));
            post.push(SelectionRange::point(d.start - removed - inside));
        }

        let edits = merged
            .into_iter()
            .filter(|m| !m.is_empty())
            .map(|m| (m, ""))
            .collect();
        self.commit_human_edits_for(ctx, edits, SelectionSet::new(post, primary_index));
    }

    fn commit_human_edits_for<T: Into<Arc<str>>>(
        &mut self,
        ctx: &mut ViewContext,
        edits: Vec<(Range<usize>, T)>,
        post_selections: SelectionSet,
    ) {
        self.commit_human_edits_arc_for(
            ctx,
            edits.into_iter().map(|(r, t)| (r, t.into())).collect(),
            post_selections,
        );
    }

    fn commit_human_edits_arc_for(
        &mut self,
        ctx: &mut ViewContext,
        edits: Vec<(Range<usize>, Arc<str>)>,
        post_selections: SelectionSet,
    ) {
        if edits.is_empty() {
            self.set_selections_for(ctx, post_selections);
            return;
        }
        let pre = (ctx.anchored_selections.clone(), ctx.primary_index);
        let old_rope = self
            .needs_syntax_sync()
            .then(|| self.buffer.as_rope().clone());
        self.buffer.start_transaction();
        self.buffer.edit(edits);
        self.set_selections_for(ctx, post_selections);
        if let Some((tx_id, _)) = self.buffer.end_transaction() {
            self.finish_human_transaction_for(ctx, tx_id, pre);
        }
        self.sync_syntax_after_mutation(old_rope);
    }

    fn commit_human_edits_preserve_anchors_for<T: Into<Arc<str>>>(
        &mut self,
        ctx: &mut ViewContext,
        edits: Vec<(Range<usize>, T)>,
    ) {
        if edits.is_empty() {
            return;
        }
        let pre = (ctx.anchored_selections.clone(), ctx.primary_index);
        let old_rope = self
            .needs_syntax_sync()
            .then(|| self.buffer.as_rope().clone());
        self.buffer.start_transaction();
        self.buffer.edit(edits);
        self.reconcile_selections_for(ctx);
        if let Some((tx_id, _)) = self.buffer.end_transaction() {
            self.finish_human_transaction_for(ctx, tx_id, pre);
        }
        self.sync_syntax_after_mutation(old_rope);
    }

    fn finish_human_transaction_for(
        &mut self,
        ctx: &mut ViewContext,
        tx_id: TransactionId,
        pre: SelectionCheckpoint,
    ) {
        self.buffer.finalize_last_transaction();
        if ctx.open_tx_depth > 0 {
            if let Some(parent_tx) = ctx.active_tx_id
                && self.buffer.get_transaction(parent_tx).is_some()
            {
                self.buffer.merge_transactions(tx_id, parent_tx);
                let post = (ctx.anchored_selections.clone(), ctx.primary_index);
                if let Some(entry) = self.human_undo_selections.get_mut(&parent_tx) {
                    entry.1 = post;
                }
                return;
            }
            let tx_pre = ctx.pending_tx_pre_selections.take().unwrap_or(pre);
            ctx.active_tx_id = Some(tx_id);
            self.record_human_transaction_checkpoint(
                tx_id,
                tx_pre,
                (ctx.anchored_selections.clone(), ctx.primary_index),
            );
        } else {
            self.record_human_transaction_checkpoint(
                tx_id,
                pre,
                (ctx.anchored_selections.clone(), ctx.primary_index),
            );
        }
    }

    /// Stores pre/post selection checkpoints for a finalized human transaction.
    fn record_human_transaction_checkpoint(
        &mut self,
        tx_id: TransactionId,
        pre: SelectionCheckpoint,
        post: SelectionCheckpoint,
    ) {
        if self.human_redo_pending {
            // A new transaction after an undo discards the buffer's redo stack; drop the
            // checkpoints of those transactions so the map tracks only live history.
            self.human_redo_pending = false;
            let buffer = &self.buffer;
            self.human_undo_selections
                .retain(|id, _| buffer.get_transaction(*id).is_some());
        }
        self.human_undo_selections.insert(tx_id, (pre, post));
    }

    fn apply_history_command_for(&mut self, ctx: &mut ViewContext, cmd: HistoryCommand) {
        match cmd {
            HistoryCommand::BeginTransaction => {
                if ctx.open_tx_depth == 0 {
                    ctx.pending_tx_pre_selections =
                        Some((ctx.anchored_selections.clone(), ctx.primary_index));
                    ctx.active_tx_id = None;
                }
                ctx.open_tx_depth += 1;
            }
            HistoryCommand::CommitTransaction => {
                if ctx.open_tx_depth == 0 {
                    return;
                }
                ctx.open_tx_depth -= 1;
                if ctx.open_tx_depth == 0 {
                    ctx.active_tx_id = None;
                    ctx.pending_tx_pre_selections = None;
                }
            }
            HistoryCommand::Undo { actor, count } => {
                for _ in 0..count {
                    if !self.undo_actor_for(ctx, actor) {
                        break;
                    }
                }
            }
            HistoryCommand::Redo { actor, count } => {
                for _ in 0..count {
                    if !self.redo_actor_for(ctx, actor) {
                        break;
                    }
                }
            }
        }
    }

    /// Undoes the most recent transaction belonging exclusively to `actor` on `ctx`.
    pub fn undo_actor_for(&mut self, ctx: &mut ViewContext, actor: Actor) -> bool {
        ctx.syntax_expansion_stack.clear();
        match actor {
            Actor::Human => {
                while ctx.open_tx_depth > 0 {
                    self.apply_history_command_for(ctx, HistoryCommand::CommitTransaction);
                }
                let old_rope = self
                    .needs_syntax_sync()
                    .then(|| self.buffer.as_rope().clone());
                if let Some((tx_id, _)) = self.buffer.undo() {
                    self.human_redo_pending = true;
                    if let Some(((pre_sel, pre_primary), _)) =
                        self.human_undo_selections.get(&tx_id).cloned()
                    {
                        ctx.anchored_selections = pre_sel;
                        ctx.primary_index = pre_primary;
                    }
                    self.reconcile_selections_for(ctx);
                    self.sync_syntax_after_mutation(old_rope);
                    true
                } else {
                    false
                }
            }
            Actor::External => {
                let Some(tx) = self.external_undo_stack.pop() else {
                    return false;
                };
                let old_rope = self
                    .needs_syntax_sync()
                    .then(|| self.buffer.as_rope().clone());
                let mut counts = rustc_hash::FxHashMap::default();
                for &edit_id in &tx.edit_ids {
                    let next_count = self.buffer.snapshot().undo_count(edit_id).saturating_add(1);
                    counts.insert(edit_id, next_count);
                }
                self.buffer.undo_operations(counts);
                self.external_redo_stack.push(tx);
                self.reconcile_selections_for(ctx);
                self.sync_syntax_after_mutation(old_rope);
                true
            }
        }
    }

    /// Redoes the most recently undone transaction belonging exclusively to `actor` on `ctx`.
    pub fn redo_actor_for(&mut self, ctx: &mut ViewContext, actor: Actor) -> bool {
        ctx.syntax_expansion_stack.clear();
        match actor {
            Actor::Human => {
                let old_rope = self
                    .needs_syntax_sync()
                    .then(|| self.buffer.as_rope().clone());
                if let Some((tx_id, _)) = self.buffer.redo() {
                    if let Some((_, (post_sel, post_primary))) =
                        self.human_undo_selections.get(&tx_id).cloned()
                    {
                        ctx.anchored_selections = post_sel;
                        ctx.primary_index = post_primary;
                    }
                    self.reconcile_selections_for(ctx);
                    self.sync_syntax_after_mutation(old_rope);
                    true
                } else {
                    false
                }
            }
            Actor::External => {
                let Some(tx) = self.external_redo_stack.pop() else {
                    return false;
                };
                let old_rope = self
                    .needs_syntax_sync()
                    .then(|| self.buffer.as_rope().clone());
                let mut counts = rustc_hash::FxHashMap::default();
                for &edit_id in &tx.edit_ids {
                    let next_count = self.buffer.snapshot().undo_count(edit_id).saturating_add(1);
                    counts.insert(edit_id, next_count);
                }
                self.buffer.undo_operations(counts);
                self.external_undo_stack.push(tx);
                self.reconcile_selections_for(ctx);
                self.sync_syntax_after_mutation(old_rope);
                true
            }
        }
    }

    /// Undoes the most recent transaction belonging exclusively to `actor`.
    ///
    /// Undoing [`Actor::External`] never reverts human edits or mutates the human undo stack,
    /// and undoing [`Actor::Human`] never reverts external edits.
    pub fn undo_actor(&mut self, actor: Actor) -> bool {
        let mut ctx = std::mem::replace(
            &mut self.default_view,
            ViewContext::from_snapshot(self.buffer.snapshot()),
        );
        let res = self.undo_actor_for(&mut ctx, actor);
        self.default_view = ctx;
        res
    }

    /// Redoes the most recently undone transaction belonging exclusively to `actor`.
    pub fn redo_actor(&mut self, actor: Actor) -> bool {
        let mut ctx = std::mem::replace(
            &mut self.default_view,
            ViewContext::from_snapshot(self.buffer.snapshot()),
        );
        let res = self.redo_actor_for(&mut ctx, actor);
        self.default_view = ctx;
        res
    }

    /// Applies concurrent edits authored by [`Actor::External`] (`ReplicaId::EXTERNAL_EDITS`)
    /// anchored against an earlier `base_snapshot` (e.g. the last disk snapshot seen by an
    /// external agent).
    ///
    /// Edits may be given in any order. Returns the assigned external transaction ID, or
    /// `None` if every edit was empty.
    ///
    /// # Errors
    ///
    /// Returns an error, without changing the document, if a range is reversed, ends past
    /// `base_snapshot`, splits a UTF-8 character, or overlaps another range.
    pub fn apply_external_edits<I, T>(
        &mut self,
        base_snapshot: &BufferSnapshot,
        edits: I,
    ) -> anyhow::Result<Option<u64>>
    where
        I: IntoIterator<Item = (Range<usize>, T)>,
        T: Into<Arc<str>>,
    {
        let mut collected: Vec<(Range<usize>, Arc<str>)> = edits
            .into_iter()
            .map(|(r, t)| (r, t.into()))
            .filter(|(r, t)| !(r.is_empty() && t.is_empty()))
            .collect();
        collected.sort_by_key(|(r, _)| (r.start, r.end));

        let rope = base_snapshot.as_rope();
        let mut prev_end = 0;
        for (r, _) in &collected {
            anyhow::ensure!(r.start <= r.end, "external edit range {r:?} is reversed");
            anyhow::ensure!(
                r.end <= rope.len(),
                "external edit range {r:?} ends past the base snapshot (len {})",
                rope.len()
            );
            anyhow::ensure!(
                rope.clip_offset(r.start, Bias::Left) == r.start
                    && rope.clip_offset(r.end, Bias::Left) == r.end,
                "external edit range {r:?} splits a UTF-8 character"
            );
            anyhow::ensure!(
                r.start >= prev_end,
                "external edit range {r:?} overlaps the previous edit"
            );
            prev_end = r.end;
        }
        Ok(self.apply_sorted_external_edits(base_snapshot, collected))
    }

    /// Applies external edits that are already sorted, disjoint, and valid in `base_snapshot`.
    fn apply_sorted_external_edits(
        &mut self,
        base_snapshot: &BufferSnapshot,
        edits: Vec<(Range<usize>, Arc<str>)>,
    ) -> Option<u64> {
        if edits.is_empty() {
            return None;
        }
        let old_rope = self
            .needs_syntax_sync()
            .then(|| self.buffer.as_rope().clone());
        self.external_edit_clock.observe(self.buffer.lamport_clock);
        let timestamp = self.external_edit_clock.tick();
        let edit_op = base_snapshot.create_edit_operation(edits, timestamp);
        self.buffer.apply_ops([Operation::Edit(edit_op)]);

        let tx_id = self.next_external_tx_id;
        self.next_external_tx_id += 1;
        self.external_undo_stack.push(ExternalTransaction {
            id: tx_id,
            edit_ids: vec![timestamp],
        });
        self.external_redo_stack.clear();
        self.reconcile_default_view();
        self.sync_syntax_after_mutation(old_rope);
        Some(tx_id)
    }

    /// Computes minimal CRDT operations from an external file rewrite (`new_text`) relative to
    /// `base_snapshot` and merges them concurrently into the live buffer under
    /// `ReplicaId::EXTERNAL_EDITS`.
    pub fn apply_external_text_diff(
        &mut self,
        base_snapshot: &BufferSnapshot,
        new_text: &str,
    ) -> Option<u64> {
        let hunks = compute_line_diff_hunks(base_snapshot, new_text);
        // Line-diff hunks are sorted, disjoint, and char-aligned by construction.
        self.apply_sorted_external_edits(base_snapshot, hunks)
    }

    /// Computes minimal CRDT operations from a new external disk write relative to the tracked
    /// `disk_buffer`, advancing both `disk_buffer` and the live `buffer` concurrently so multiple
    /// consecutive external rewrites never clobber unsaved human edits.
    pub fn apply_external_disk_write(&mut self, new_disk_text: &str) -> Option<u64> {
        let hunks = compute_line_diff_hunks(self.disk_buffer.snapshot(), new_disk_text);
        if hunks.is_empty() {
            return None;
        }
        let old_rope = self
            .needs_syntax_sync()
            .then(|| self.buffer.as_rope().clone());
        self.external_clock.observe(self.buffer.lamport_clock);
        let timestamp = self.external_clock.tick();
        let edit_op = self
            .disk_buffer
            .snapshot()
            .create_edit_operation(hunks, timestamp);
        self.disk_buffer
            .apply_ops([Operation::Edit(edit_op.clone())]);
        self.buffer.apply_ops([Operation::Edit(edit_op)]);

        let tx_id = self.next_external_tx_id;
        self.next_external_tx_id += 1;
        self.external_undo_stack.push(ExternalTransaction {
            id: tx_id,
            edit_ids: vec![timestamp],
        });
        self.external_redo_stack.clear();
        self.reconcile_default_view();
        self.sync_syntax_after_mutation(old_rope);
        Some(tx_id)
    }

    /// Returns `true` if the buffer holds operations it cannot apply yet. External writes are
    /// built so this never happens; tests use it to check that.
    pub fn has_deferred_ops(&self) -> bool {
        self.buffer.deferred_ops_len() > 0
    }

    pub fn external_undo_depth(&self) -> usize {
        self.external_undo_stack.len()
    }

    pub fn last_external_tx_id(&self) -> Option<u64> {
        self.external_undo_stack.last().map(|tx| tx.id)
    }

    pub fn external_redo_depth(&self) -> usize {
        self.external_redo_stack.len()
    }
}

fn compute_line_diff_hunks(
    base_snapshot: &BufferSnapshot,
    new_text: &str,
) -> Vec<(Range<usize>, Arc<str>)> {
    let old_text = base_snapshot.text();
    let mut normalized_new = new_text.to_owned();
    LineEnding::normalize(&mut normalized_new);
    if old_text == normalized_new {
        return Vec::new();
    }

    let old_line_starts = line_byte_starts(&old_text);
    let new_line_starts = line_byte_starts(&normalized_new);
    let diff = TextDiff::from_lines(&old_text, &normalized_new);

    let mut hunks: Vec<(Range<usize>, Arc<str>)> = Vec::new();
    for op in diff.ops() {
        let (old_lines, new_lines) = match *op {
            DiffOp::Equal { .. } => continue,
            DiffOp::Delete {
                old_index, old_len, ..
            } => (old_index..old_index + old_len, 0..0),
            DiffOp::Insert {
                new_index, new_len, ..
            } => (0..0, new_index..new_index + new_len),
            DiffOp::Replace {
                old_index,
                old_len,
                new_index,
                new_len,
            } => (
                old_index..old_index + old_len,
                new_index..new_index + new_len,
            ),
        };

        let old_start = match *op {
            DiffOp::Insert { old_index, .. } => old_line_starts[old_index],
            _ => old_line_starts[old_lines.start],
        };
        let old_end = match *op {
            DiffOp::Insert { old_index, .. } => old_line_starts[old_index],
            _ => old_line_starts[old_lines.end],
        };
        let new_start = match *op {
            DiffOp::Delete { new_index, .. } => new_line_starts[new_index],
            _ => new_line_starts[new_lines.start],
        };
        let new_end = match *op {
            DiffOp::Delete { new_index, .. } => new_line_starts[new_index],
            _ => new_line_starts[new_lines.end],
        };

        let (trimmed_old, trimmed_new) = trim_common_affixes(
            &old_text[old_start..old_end],
            &normalized_new[new_start..new_end],
        );
        let adj_old_start = old_start + trimmed_old.start;
        let adj_old_end = old_start + trimmed_old.end;
        let adj_new_slice =
            &normalized_new[new_start + trimmed_new.start..new_start + trimmed_new.end];

        if adj_old_start == adj_old_end && adj_new_slice.is_empty() {
            continue;
        }
        if let Some((prev_range, prev_text)) = hunks.last_mut()
            && prev_range.end == adj_old_start
        {
            let mut combined = String::from(prev_text.as_ref());
            combined.push_str(adj_new_slice);
            prev_range.end = adj_old_end;
            *prev_text = Arc::from(combined);
            continue;
        }
        hunks.push((adj_old_start..adj_old_end, Arc::from(adj_new_slice)));
    }
    hunks
}

fn line_byte_starts(text: &str) -> Vec<usize> {
    let mut starts = vec![0];
    for (idx, byte) in text.bytes().enumerate() {
        if byte == b'\n' {
            starts.push(idx + 1);
        }
    }
    if *starts.last().unwrap_or(&0) != text.len() {
        starts.push(text.len());
    }
    starts
}

/// Trims common UTF-8 char-aligned prefix and suffix between two strings to keep
/// CRDT replacements minimal when only part of a line changed.
fn trim_common_affixes(old: &str, new: &str) -> (Range<usize>, Range<usize>) {
    let mut prefix = 0;
    for (a, b) in old.chars().zip(new.chars()) {
        if a == b {
            prefix += a.len_utf8();
        } else {
            break;
        }
    }

    let old_rem = &old[prefix..];
    let new_rem = &new[prefix..];
    let mut suffix = 0;
    for (a, b) in old_rem.chars().rev().zip(new_rem.chars().rev()) {
        if a == b {
            suffix += a.len_utf8();
        } else {
            break;
        }
    }

    (prefix..(old.len() - suffix), prefix..(new.len() - suffix))
}

fn first_non_blank_in_str(line: &str) -> usize {
    let mut off = 0usize;
    for c in line.chars() {
        if c.is_whitespace() && !char_is_line_ending(c) {
            off += c.len_utf8();
        } else {
            break;
        }
    }
    off
}
