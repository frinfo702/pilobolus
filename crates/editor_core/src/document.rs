//! Headless multi-actor document engine backed by Zed's CRDT `text::Buffer`.
//!
//! Models two editing actors on the shared CRDT buffer:
//! - [`Actor::Human`] (`ReplicaId::LOCAL`), driving modal commands and selections.
//! - [`Actor::External`] (`ReplicaId::AGENT`), merging filesystem snapshot diffs concurrently.
//!
//! Both actors have independent CRDT-isolated Undo/Redo stacks.

use crate::command::{
    Actor, CaseMode, Command, Direction, EditCommand, HistoryCommand, Mode, MoveBehavior,
    SelectionTransform, SyntaxProvider, TextObject,
};
use crate::grapheme::{
    WordMotion, char_is_line_ending, display_column, find_char_offset, find_matching_bracket,
    line_content_range, next_grapheme_boundary, nth_next_grapheme_boundary,
    nth_prev_grapheme_boundary, offset_at_display_column_covering, paragraph_text_object,
    prev_grapheme_boundary, surrounding_pair_text_object, word_move_step, word_text_object,
};
use crate::selection::{AnchoredSelection, SelectionRange, SelectionSet};
use rope::{Point, Rope};
use rustc_hash::FxHashMap;
use similar::{DiffOp, TextDiff};
use smallvec::SmallVec;
use std::ops::Range;
use std::sync::Arc;
use std::time::Duration;
use sum_tree::Bias;
use text::{
    Buffer, BufferId, BufferSnapshot, LineEnding, Operation, ReplicaId, TextDimension,
    TransactionId,
};

type SelectionCheckpoint = (SmallVec<[AnchoredSelection; 1]>, usize);

#[derive(Clone, Debug)]
struct ExternalTransaction {
    id: u64,
    edit_ids: Vec<clock::Lamport>,
}

/// A headless CRDT document with multi-cursor selections and actor-isolated undo/redo.
pub struct Document {
    buffer: Buffer,
    anchored_selections: SmallVec<[AnchoredSelection; 1]>,
    primary_index: usize,
    mode: Mode,
    registers: FxHashMap<char, Vec<String>>,
    syntax: Option<Arc<dyn SyntaxProvider>>,

    // Human modal transaction tracking
    open_tx_depth: u32,
    pending_tx_pre_selections: Option<SelectionCheckpoint>,
    human_undo_selections: FxHashMap<TransactionId, (SelectionCheckpoint, SelectionCheckpoint)>,
    /// Set by a human undo; the next committed transaction clears the buffer's redo stack.
    human_redo_pending: bool,

    // External actor (`ReplicaId::AGENT`) CRDT tracking
    disk_buffer: Buffer,
    external_clock: clock::Lamport,
    next_external_tx_id: u64,
    external_undo_stack: Vec<ExternalTransaction>,
    external_redo_stack: Vec<ExternalTransaction>,
    unreviewed_external_edits: Vec<clock::Lamport>,
}

impl Document {
    /// Creates a new document initialized with `initial_text`.
    pub fn new(initial_text: impl Into<String>) -> Self {
        let mut buffer = Buffer::new(ReplicaId::LOCAL, BufferId::new(1).unwrap(), initial_text);
        // Disable wall-clock transaction auto-grouping so modal command/insert
        // session boundaries control Undo granularity deterministically.
        buffer.set_group_interval(Duration::ZERO);
        let disk_buffer = buffer.branch();

        let initial_sel = SelectionSet::point(0).ensure_invariants(buffer.as_rope(), Mode::Normal);
        let (anchored_selections, primary_index) = initial_sel.into_anchored(buffer.snapshot());

        let mut external_clock = clock::Lamport::new(ReplicaId::AGENT);
        external_clock.observe(buffer.lamport_clock);

        Self {
            buffer,
            anchored_selections,
            primary_index,
            mode: Mode::Normal,
            registers: FxHashMap::default(),
            syntax: None,
            open_tx_depth: 0,
            pending_tx_pre_selections: None,
            human_undo_selections: FxHashMap::default(),
            human_redo_pending: false,
            disk_buffer,
            external_clock,
            next_external_tx_id: 1,
            external_undo_stack: Vec::new(),
            external_redo_stack: Vec::new(),
            unreviewed_external_edits: Vec::new(),
        }
    }

    pub fn set_syntax_provider(&mut self, provider: Option<Arc<dyn SyntaxProvider>>) {
        self.syntax = provider;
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
        self.mode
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

    /// Returns the resolved, invariant-checked human selections against the current snapshot.
    pub fn selections(&self) -> SelectionSet {
        SelectionSet::from_anchored(
            &self.anchored_selections,
            self.primary_index,
            self.buffer.snapshot(),
            self.mode,
        )
    }

    pub fn register_values(&self, register: char) -> Option<&[String]> {
        self.registers.get(&register).map(Vec::as_slice)
    }

    /// Executes a single command from the common command algebra.
    pub fn execute(&mut self, cmd: Command) {
        match cmd {
            Command::SetMode(mode) => {
                self.mode = mode;
                self.reconcile_selections();
            }
            Command::Select(transform) => self.apply_selection_transform(transform),
            Command::Edit(edit) => self.apply_edit_command(edit),
            Command::History(hist) => self.apply_history_command(hist),
        }
    }

    /// Executes a sequence of commands in order.
    pub fn execute_all(&mut self, cmds: impl IntoIterator<Item = Command>) {
        for cmd in cmds {
            self.execute(cmd);
        }
    }

    fn set_selections(&mut self, set: SelectionSet) {
        let checked = set.ensure_invariants(self.buffer.as_rope(), self.mode);
        let (anchored, primary) = checked.into_anchored(self.buffer.snapshot());
        self.anchored_selections = anchored;
        self.primary_index = primary;
    }

    fn reconcile_selections(&mut self) {
        let resolved = self.selections();
        let (anchored, primary) = resolved.into_anchored(self.buffer.snapshot());
        self.anchored_selections = anchored;
        self.primary_index = primary;
    }

    fn apply_selection_transform(&mut self, transform: SelectionTransform) {
        let rope = self.buffer.as_rope();
        let current = self.selections();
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
                    let goal_col = r.goal_column.unwrap_or_else(|| display_column(rope, cur));
                    let target_row = match dir {
                        Direction::Forward => row.saturating_add(count).min(max_row),
                        Direction::Backward => row.saturating_sub(count),
                    };
                    let (line_start, line_end) = line_content_range(rope, target_row);
                    let raw_target = offset_at_display_column_covering(rope, target_row, goal_col)
                        .unwrap_or(line_end);
                    let target = if self.mode != Mode::Insert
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
                    let row = rope.offset_to_point(r.cursor(rope)).row;
                    let start = line_content_range(rope, row).0;
                    r.put_cursor(rope, start, extend)
                })
            }
            SelectionTransform::GotoFirstNonBlank { behavior } => {
                let extend = behavior == MoveBehavior::Extend;
                current.transform(|r| {
                    let row = rope.offset_to_point(r.cursor(rope)).row;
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
                    r.put_cursor(rope, target, extend)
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
                    r.put_cursor(rope, target, extend)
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
                        r.put_cursor(rope, target, extend)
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
                current.transform(|r| {
                    if let Some(range) =
                        syntax.and_then(|s| s.expand_syntax_selection(rope, r.from()..r.to()))
                    {
                        SelectionRange::new(range.start, range.end)
                    } else {
                        r
                    }
                })
            }
            SelectionTransform::ShrinkSyntax => {
                let syntax = self.syntax.as_deref();
                current.transform(|r| {
                    if let Some(range) =
                        syntax.and_then(|s| s.shrink_syntax_selection(rope, r.from()..r.to()))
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
                    let a_col = display_column(rope, anchor_end);
                    let h_col = display_column(rope, head_end);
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
                            offset_at_display_column_covering(rope, ar, a_col),
                            offset_at_display_column_covering(rope, hr, h_col),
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
        };
        self.set_selections(next);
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

    fn apply_edit_command(&mut self, edit: EditCommand) {
        let current = self.selections();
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
                self.commit_human_edits(
                    edits,
                    SelectionSet::new(post.into(), current.primary_index()),
                );
            }
            EditCommand::InsertNewline => {
                self.apply_edit_command(EditCommand::InsertText("\n".to_owned()));
            }
            EditCommand::DeleteBackward { count } => {
                let deletions = current.ranges().iter().map(|r| {
                    if r.is_empty() {
                        nth_prev_grapheme_boundary(rope, r.from(), count as usize)..r.from()
                    } else {
                        r.from()..r.to()
                    }
                });
                self.commit_deletions(deletions.collect(), current.primary_index());
            }
            EditCommand::DeleteForward { count } => {
                let deletions = current.ranges().iter().map(|r| {
                    if r.is_empty() {
                        r.from()..nth_next_grapheme_boundary(rope, r.from(), count as usize)
                    } else {
                        r.from()..r.to()
                    }
                });
                self.commit_deletions(deletions.collect(), current.primary_index());
            }
            EditCommand::DeleteSelection { register } => {
                if let Some(reg) = register {
                    let yanked: Vec<String> = current
                        .ranges()
                        .iter()
                        .map(|r| rope.chunks_in_range(r.from()..r.to()).collect())
                        .collect();
                    self.registers.insert(reg, yanked);
                }
                let deletions = current.ranges().iter().map(|r| r.from()..r.to());
                self.commit_deletions(deletions.collect(), current.primary_index());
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
                self.commit_human_edits(edits, SelectionSet::new(post, current.primary_index()));
            }
            EditCommand::Yank { register } => {
                let yanked: Vec<String> = current
                    .ranges()
                    .iter()
                    .map(|r| rope.chunks_in_range(r.from()..r.to()).collect())
                    .collect();
                self.registers.insert(register, yanked);
            }
            EditCommand::Paste {
                direction,
                register,
                count,
            } => {
                let Some(values) = self.registers.get(&register).cloned() else {
                    return;
                };
                if values.is_empty() {
                    return;
                }
                let mut edits: Vec<(Range<usize>, Arc<str>)> = Vec::new();
                let mut post = SmallVec::<[SelectionRange; 1]>::new();
                let mut delta: isize = 0;
                for (ix, r) in current.ranges().iter().enumerate() {
                    let val = &values[ix % values.len()];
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
                self.commit_human_edits_arc(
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
                self.commit_human_edits(edits, SelectionSet::new(post, current.primary_index()));
            }
            EditCommand::Indent { count } => {
                let indent_str = "    ".repeat(count.max(1) as usize);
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
                self.commit_human_edits_preserve_anchors(edits);
            }
            EditCommand::Outdent { count } => {
                let max_remove = (count.max(1) * 4) as usize;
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
                self.commit_human_edits_preserve_anchors(edits);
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
                self.commit_human_edits_preserve_anchors(edits);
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
                self.commit_human_edits_preserve_anchors(edits);
            }
        }
    }

    /// Deletes one range per selection (sorted by start) and leaves a cursor at the
    /// post-edit position of each range's start. Ranges overlap when a delete count exceeds
    /// the gap between neighbouring cursors; they are merged into the disjoint edit list
    /// `Buffer::edit` requires.
    fn commit_deletions(&mut self, deletions: SmallVec<[Range<usize>; 1]>, primary_index: usize) {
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
        self.commit_human_edits(edits, SelectionSet::new(post, primary_index));
    }

    fn commit_human_edits<T: Into<Arc<str>>>(
        &mut self,
        edits: Vec<(Range<usize>, T)>,
        post_selections: SelectionSet,
    ) {
        self.commit_human_edits_arc(
            edits.into_iter().map(|(r, t)| (r, t.into())).collect(),
            post_selections,
        );
    }

    fn commit_human_edits_arc(
        &mut self,
        edits: Vec<(Range<usize>, Arc<str>)>,
        post_selections: SelectionSet,
    ) {
        if edits.is_empty() {
            self.set_selections(post_selections);
            return;
        }
        let pre = (self.anchored_selections.clone(), self.primary_index);
        let implicit_tx = self.open_tx_depth == 0;
        if implicit_tx {
            self.buffer.start_transaction();
        }
        self.buffer.edit(edits);
        self.set_selections(post_selections);
        if implicit_tx && let Some((tx_id, _)) = self.buffer.end_transaction() {
            self.record_human_transaction(tx_id, pre);
        }
    }

    fn commit_human_edits_preserve_anchors<T: Into<Arc<str>>>(
        &mut self,
        edits: Vec<(Range<usize>, T)>,
    ) {
        if edits.is_empty() {
            return;
        }
        let pre = (self.anchored_selections.clone(), self.primary_index);
        let implicit_tx = self.open_tx_depth == 0;
        if implicit_tx {
            self.buffer.start_transaction();
        }
        self.buffer.edit(edits);
        self.reconcile_selections();
        if implicit_tx && let Some((tx_id, _)) = self.buffer.end_transaction() {
            self.record_human_transaction(tx_id, pre);
        }
    }

    /// Finalizes a committed human transaction and stores its selection checkpoints.
    fn record_human_transaction(&mut self, tx_id: TransactionId, pre: SelectionCheckpoint) {
        self.buffer.finalize_last_transaction();
        if self.human_redo_pending {
            // A new transaction after an undo discards the buffer's redo stack; drop the
            // checkpoints of those transactions so the map tracks only live history.
            self.human_redo_pending = false;
            let buffer = &self.buffer;
            self.human_undo_selections
                .retain(|id, _| buffer.get_transaction(*id).is_some());
        }
        let post = (self.anchored_selections.clone(), self.primary_index);
        self.human_undo_selections.insert(tx_id, (pre, post));
    }

    fn apply_history_command(&mut self, cmd: HistoryCommand) {
        match cmd {
            HistoryCommand::BeginTransaction => {
                if self.open_tx_depth == 0 {
                    self.pending_tx_pre_selections =
                        Some((self.anchored_selections.clone(), self.primary_index));
                }
                self.buffer.start_transaction();
                self.open_tx_depth += 1;
            }
            HistoryCommand::CommitTransaction => {
                if self.open_tx_depth == 0 {
                    return;
                }
                self.open_tx_depth -= 1;
                if self.open_tx_depth == 0 {
                    let pre = self.pending_tx_pre_selections.take();
                    if let Some((tx_id, _)) = self.buffer.end_transaction()
                        && let Some(pre) = pre
                    {
                        self.record_human_transaction(tx_id, pre);
                    }
                } else {
                    self.buffer.end_transaction();
                }
            }
            HistoryCommand::Undo { actor, count } => {
                for _ in 0..count {
                    if !self.undo_actor(actor) {
                        break;
                    }
                }
            }
            HistoryCommand::Redo { actor, count } => {
                for _ in 0..count {
                    if !self.redo_actor(actor) {
                        break;
                    }
                }
            }
        }
    }

    /// Undoes the most recent transaction belonging exclusively to `actor`.
    ///
    /// Undoing [`Actor::External`] never reverts human edits or mutates the human undo stack,
    /// and undoing [`Actor::Human`] never reverts external edits.
    pub fn undo_actor(&mut self, actor: Actor) -> bool {
        match actor {
            Actor::Human => {
                if self.open_tx_depth > 0 {
                    while self.open_tx_depth > 0 {
                        self.apply_history_command(HistoryCommand::CommitTransaction);
                    }
                }
                if let Some((tx_id, _)) = self.buffer.undo() {
                    self.human_redo_pending = true;
                    if let Some(((pre_sel, pre_primary), _)) =
                        self.human_undo_selections.get(&tx_id).cloned()
                    {
                        self.anchored_selections = pre_sel;
                        self.primary_index = pre_primary;
                    }
                    self.reconcile_selections();
                    true
                } else {
                    false
                }
            }
            Actor::External => {
                let Some(tx) = self.external_undo_stack.pop() else {
                    return false;
                };
                let mut counts = rustc_hash::FxHashMap::default();
                for &edit_id in &tx.edit_ids {
                    let next_count = self.buffer.snapshot().undo_count(edit_id).saturating_add(1);
                    counts.insert(edit_id, next_count);
                }
                self.buffer.undo_operations(counts);
                self.external_redo_stack.push(tx);
                self.reconcile_selections();
                true
            }
        }
    }

    /// Redoes the most recently undone transaction belonging exclusively to `actor`.
    pub fn redo_actor(&mut self, actor: Actor) -> bool {
        match actor {
            Actor::Human => {
                if let Some((tx_id, _)) = self.buffer.redo() {
                    if let Some((_, (post_sel, post_primary))) =
                        self.human_undo_selections.get(&tx_id).cloned()
                    {
                        self.anchored_selections = post_sel;
                        self.primary_index = post_primary;
                    }
                    self.reconcile_selections();
                    true
                } else {
                    false
                }
            }
            Actor::External => {
                let Some(tx) = self.external_redo_stack.pop() else {
                    return false;
                };
                let mut counts = rustc_hash::FxHashMap::default();
                for &edit_id in &tx.edit_ids {
                    let next_count = self.buffer.snapshot().undo_count(edit_id).saturating_add(1);
                    counts.insert(edit_id, next_count);
                }
                self.buffer.undo_operations(counts);
                self.external_undo_stack.push(tx);
                self.reconcile_selections();
                true
            }
        }
    }

    /// Applies concurrent edits authored by [`Actor::External`] (`ReplicaId::AGENT`) anchored
    /// against an earlier `base_snapshot` (e.g. the last disk snapshot seen by an external agent).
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
        self.external_clock.observe(self.buffer.lamport_clock);
        let timestamp = self.external_clock.tick();
        let edit_op = base_snapshot.create_edit_operation(edits, timestamp);
        self.buffer.apply_ops([Operation::Edit(edit_op)]);

        let tx_id = self.next_external_tx_id;
        self.next_external_tx_id += 1;
        self.external_undo_stack.push(ExternalTransaction {
            id: tx_id,
            edit_ids: vec![timestamp],
        });
        self.external_redo_stack.clear();
        self.unreviewed_external_edits.push(timestamp);
        self.reconcile_selections();
        Some(tx_id)
    }

    /// Computes minimal CRDT operations from an external file rewrite (`new_text`) relative to
    /// `base_snapshot` and merges them concurrently into the live buffer under `ReplicaId::AGENT`.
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
        self.unreviewed_external_edits.push(timestamp);
        self.reconcile_selections();
        Some(tx_id)
    }

    /// Returns `true` if there are any unreviewed external edits that have not been undone.
    pub fn has_unreviewed_external_edits(&self) -> bool {
        let snap = self.buffer.snapshot();
        self.unreviewed_external_edits
            .iter()
            .any(|id| !snap.is_undone(*id))
    }

    /// Returns the currently visible byte/point ranges touched by unreviewed external edits
    /// (excluding edits that have already been undone).
    pub fn external_edited_ranges<D: TextDimension>(&self) -> Vec<Range<D>> {
        let active_ids: Vec<&clock::Lamport> = self
            .unreviewed_external_edits
            .iter()
            .filter(|id| !self.buffer.snapshot().is_undone(**id))
            .collect();
        if active_ids.is_empty() {
            return Vec::new();
        }
        self.buffer.edited_ranges_for_edit_ids(active_ids).collect()
    }

    /// Marks all pending external edits as reviewed by the human.
    pub fn approve_all_external_edits(&mut self) {
        self.unreviewed_external_edits.clear();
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
