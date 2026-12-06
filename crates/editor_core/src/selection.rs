//! Multi-cursor selection model following Helix `(anchor, head)` range semantics,
//! backed by CRDT `text::Anchor` persistence across concurrent edits.

use crate::command::{Direction, Mode};
use crate::grapheme::{
    ensure_grapheme_boundary_next, ensure_grapheme_boundary_prev, next_grapheme_boundary,
    prev_grapheme_boundary,
};
use rope::Rope;
use smallvec::{SmallVec, smallvec};
use std::cmp::{max, min};
use text::{Anchor, BufferSnapshot};

/// A single directional selection range in UTF-8 byte offsets.
///
/// `anchor` is the fixed end and `head` is the moving end.
/// In `Normal` and `Select` modes, non-EOF selections always span at least one
/// extended grapheme cluster (`cursor()` is the left edge of the block cursor).
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct SelectionRange {
    pub anchor: usize,
    pub head: usize,
    /// Sticky column for vertical motion, in grapheme clusters from the line start.
    /// Becomes a display-cell column once Phase 1 adds width calculation.
    pub goal_column: Option<u32>,
}

impl SelectionRange {
    #[inline]
    pub const fn new(anchor: usize, head: usize) -> Self {
        Self {
            anchor,
            head,
            goal_column: None,
        }
    }

    #[inline]
    pub const fn point(offset: usize) -> Self {
        Self::new(offset, offset)
    }

    #[inline]
    pub fn from(&self) -> usize {
        min(self.anchor, self.head)
    }

    #[inline]
    pub fn to(&self) -> usize {
        max(self.anchor, self.head)
    }

    #[inline]
    pub fn len(&self) -> usize {
        self.to() - self.from()
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.anchor == self.head
    }

    #[inline]
    pub fn direction(&self) -> Direction {
        if self.head < self.anchor {
            Direction::Backward
        } else {
            Direction::Forward
        }
    }

    #[inline]
    pub fn flip(self) -> Self {
        Self {
            anchor: self.head,
            head: self.anchor,
            goal_column: self.goal_column,
        }
    }

    #[inline]
    pub fn with_direction(self, dir: Direction) -> Self {
        if self.direction() == dir {
            self
        } else {
            self.flip()
        }
    }

    /// Returns `true` if `self` and `other` overlap (Helix range overlap rules).
    pub fn overlaps(&self, other: &Self) -> bool {
        self.from() == other.from() || (self.to() > other.from() && other.to() > self.from())
    }

    /// Merges two ranges preserving backward orientation when both are backward.
    pub fn merge(self, other: Self) -> Self {
        if self.anchor > self.head && other.anchor > other.head {
            Self::new(max(self.anchor, other.anchor), min(self.head, other.head))
        } else {
            Self::new(min(self.from(), other.from()), max(self.to(), other.to()))
        }
    }

    /// Left-side byte offset of the block cursor on `head`.
    pub fn cursor(&self, rope: &Rope) -> usize {
        if self.head > self.anchor {
            prev_grapheme_boundary(rope, self.head)
        } else {
            self.head
        }
    }

    /// Moves or extends the block cursor to `char_byte_idx` using Helix 1-width block semantics.
    pub fn put_cursor(self, rope: &Rope, char_byte_idx: usize, extend: bool) -> Self {
        if extend {
            let anchor = if self.head >= self.anchor && char_byte_idx < self.anchor {
                next_grapheme_boundary(rope, self.anchor)
            } else if self.head < self.anchor && char_byte_idx >= self.anchor {
                prev_grapheme_boundary(rope, self.anchor)
            } else {
                self.anchor
            };

            if anchor <= char_byte_idx {
                Self::new(anchor, next_grapheme_boundary(rope, char_byte_idx))
            } else {
                Self::new(anchor, char_byte_idx)
            }
        } else {
            Self::point(char_byte_idx)
        }
    }

    pub fn grapheme_aligned(self, rope: &Rope) -> Self {
        let len = rope.len();
        let a = self.anchor.min(len);
        let h = self.head.min(len);
        let (new_anchor, new_head) = match a.cmp(&h) {
            std::cmp::Ordering::Equal => {
                let p = ensure_grapheme_boundary_prev(rope, a);
                (p, p)
            }
            std::cmp::Ordering::Less => (
                ensure_grapheme_boundary_prev(rope, a),
                ensure_grapheme_boundary_next(rope, h),
            ),
            std::cmp::Ordering::Greater => (
                ensure_grapheme_boundary_next(rope, a),
                ensure_grapheme_boundary_prev(rope, h),
            ),
        };
        Self {
            anchor: new_anchor,
            head: new_head,
            goal_column: if new_anchor == self.anchor {
                self.goal_column
            } else {
                None
            },
        }
    }

    pub fn min_width_1(self, rope: &Rope) -> Self {
        if self.anchor == self.head {
            Self {
                anchor: self.anchor,
                head: next_grapheme_boundary(rope, self.head),
                goal_column: self.goal_column,
            }
        } else {
            self
        }
    }

    pub fn into_anchored(self, snapshot: &BufferSnapshot) -> AnchoredSelection {
        let (anchor, head) = match self.anchor.cmp(&self.head) {
            std::cmp::Ordering::Equal => (
                snapshot.anchor_after(self.anchor),
                snapshot.anchor_after(self.head),
            ),
            std::cmp::Ordering::Less => (
                snapshot.anchor_after(self.anchor),
                snapshot.anchor_before(self.head),
            ),
            std::cmp::Ordering::Greater => (
                snapshot.anchor_before(self.anchor),
                snapshot.anchor_after(self.head),
            ),
        };
        AnchoredSelection {
            anchor,
            head,
            goal_column: self.goal_column,
        }
    }
}

/// A non-empty, sorted, non-overlapping set of selections with a primary selection index.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct SelectionSet {
    ranges: SmallVec<[SelectionRange; 1]>,
    primary_index: usize,
}

impl SelectionSet {
    pub fn single(range: SelectionRange) -> Self {
        Self {
            ranges: smallvec![range],
            primary_index: 0,
        }
    }

    pub fn point(offset: usize) -> Self {
        Self::single(SelectionRange::point(offset))
    }

    pub fn new(ranges: SmallVec<[SelectionRange; 1]>, primary_index: usize) -> Self {
        assert!(!ranges.is_empty(), "SelectionSet cannot be empty");
        let primary_index = primary_index.min(ranges.len() - 1);
        Self {
            ranges,
            primary_index,
        }
        .normalize()
    }

    #[inline]
    pub fn ranges(&self) -> &[SelectionRange] {
        &self.ranges
    }

    #[inline]
    pub fn primary_index(&self) -> usize {
        self.primary_index
    }

    #[inline]
    pub fn primary(&self) -> SelectionRange {
        self.ranges[self.primary_index]
    }

    #[inline]
    pub fn len(&self) -> usize {
        self.ranges.len()
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        false
    }

    pub fn into_single(self) -> Self {
        Self::single(self.ranges[self.primary_index])
    }

    pub fn transform<F>(mut self, mut f: F) -> Self
    where
        F: FnMut(SelectionRange) -> SelectionRange,
    {
        for r in &mut self.ranges {
            *r = f(*r);
        }
        self.normalize()
    }

    pub fn transform_iter<F, I>(mut self, f: F) -> Self
    where
        F: FnMut(SelectionRange) -> I,
        I: Iterator<Item = SelectionRange>,
    {
        let primary = self.ranges[self.primary_index];
        let new_ranges: SmallVec<[SelectionRange; 1]> =
            self.ranges.into_iter().flat_map(f).collect();
        if new_ranges.is_empty() {
            return Self::single(primary);
        }
        self.ranges = new_ranges;
        self.primary_index = self.primary_index.min(self.ranges.len() - 1);
        self.normalize()
    }

    pub fn normalize(mut self) -> Self {
        if self.ranges.len() < 2 {
            return self;
        }
        let mut primary = self.ranges[self.primary_index];
        self.ranges.sort_unstable_by_key(|r| r.from());

        self.ranges.dedup_by(|curr, prev| {
            if prev.overlaps(curr) {
                let merged = curr.merge(*prev);
                if *prev == primary || *curr == primary {
                    primary = merged;
                }
                *prev = merged;
                true
            } else {
                false
            }
        });

        self.primary_index = self.ranges.iter().position(|r| *r == primary).unwrap_or(0);
        self
    }

    /// Enforces grapheme alignment, minimum 1-grapheme width in Normal/Select modes,
    /// and non-overlapping sorted normalization.
    pub fn ensure_invariants(self, rope: &Rope, mode: Mode) -> Self {
        match mode {
            Mode::Insert => self.transform(|r| r.grapheme_aligned(rope)),
            Mode::Normal | Mode::Select => self.transform(|r| {
                r.grapheme_aligned(rope)
                    .min_width_1(rope)
                    .grapheme_aligned(rope)
            }),
        }
    }

    pub fn into_anchored(
        self,
        snapshot: &BufferSnapshot,
    ) -> (SmallVec<[AnchoredSelection; 1]>, usize) {
        let anchored = self
            .ranges
            .into_iter()
            .map(|r| r.into_anchored(snapshot))
            .collect();
        (anchored, self.primary_index)
    }

    pub fn from_anchored(
        anchored: &[AnchoredSelection],
        primary_index: usize,
        snapshot: &BufferSnapshot,
        mode: Mode,
    ) -> Self {
        if anchored.is_empty() {
            return Self::point(0).ensure_invariants(snapshot.as_rope(), mode);
        }
        let ranges: SmallVec<[SelectionRange; 1]> =
            anchored.iter().map(|a| a.resolve(snapshot)).collect();
        Self::new(ranges, primary_index).ensure_invariants(snapshot.as_rope(), mode)
    }
}

/// CRDT-anchored selection that tracks concurrent local and external buffer mutations.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct AnchoredSelection {
    pub anchor: Anchor,
    pub head: Anchor,
    pub goal_column: Option<u32>,
}

impl AnchoredSelection {
    pub fn resolve(&self, snapshot: &BufferSnapshot) -> SelectionRange {
        SelectionRange {
            anchor: snapshot.offset_for_anchor(&self.anchor),
            head: snapshot.offset_for_anchor(&self.head),
            goal_column: self.goal_column,
        }
    }
}
