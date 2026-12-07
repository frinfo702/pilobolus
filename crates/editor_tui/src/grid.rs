//! Two-dimensional terminal cell buffer enforcing wide-character pair invariants.

use crate::style::{CellStyle, CursorShape};
use std::fmt::Write;

/// Content of a single terminal cell.
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum CellKind {
    Grapheme(String),
    WideContinuation,
}

/// One cell in a [`ScreenGrid`].
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Cell {
    pub kind: CellKind,
    pub style: CellStyle,
}

impl Default for Cell {
    fn default() -> Self {
        Self {
            kind: CellKind::Grapheme(" ".to_owned()),
            style: CellStyle::default(),
        }
    }
}

/// 2D terminal cell grid with cursor position and shape.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct ScreenGrid {
    width: u16,
    height: u16,
    cells: Vec<Cell>,
    pub cursor_pos: Option<(u16, u16)>,
    pub cursor_shape: CursorShape,
}

impl ScreenGrid {
    /// Allocates a blank `width x height` grid filled with default spaces.
    pub fn new(width: u16, height: u16) -> Self {
        let width = width.max(1);
        let height = height.max(1);
        let len = usize::from(width) * usize::from(height);
        Self {
            width,
            height,
            cells: vec![Cell::default(); len],
            cursor_pos: None,
            cursor_shape: CursorShape::Block,
        }
    }

    #[inline]
    pub fn width(&self) -> u16 {
        self.width
    }

    #[inline]
    pub fn height(&self) -> u16 {
        self.height
    }

    /// Resizes the grid, clearing all cells to default spaces.
    pub fn resize_clear(&mut self, width: u16, height: u16) {
        self.width = width.max(1);
        self.height = height.max(1);
        let len = usize::from(self.width) * usize::from(self.height);
        self.cells.clear();
        self.cells.resize(len, Cell::default());
        self.cursor_pos = None;
    }

    /// Clears all cells back to default spaces.
    pub fn clear(&mut self) {
        for c in &mut self.cells {
            *c = Cell::default();
        }
    }

    #[inline]
    fn idx(&self, row: u16, col: u16) -> Option<usize> {
        if row < self.height && col < self.width {
            Some(usize::from(row) * usize::from(self.width) + usize::from(col))
        } else {
            None
        }
    }

    /// Returns a reference to the cell at `(row, col)`, if in bounds.
    pub fn cell(&self, row: u16, col: u16) -> Option<&Cell> {
        self.idx(row, col).map(|i| &self.cells[i])
    }

    /// Returns the display width (`1` or `2`, or `0` for `WideContinuation`) of the cell at `(row, col)`.
    pub fn cell_width(&self, row: u16, col: u16) -> u8 {
        match self.cell(row, col).map(|c| &c.kind) {
            Some(CellKind::WideContinuation) => 0,
            Some(CellKind::Grapheme(_)) => {
                if col + 1 < self.width
                    && self
                        .cell(row, col + 1)
                        .is_some_and(|n| matches!(n.kind, CellKind::WideContinuation))
                {
                    2
                } else {
                    1
                }
            }
            None => 0,
        }
    }

    /// Clears any wide-character partner linked to `(row, col)` so overwriting one half
    /// of a 2-cell character never leaves an orphaned `WideContinuation`.
    fn break_wide_pair_at(&mut self, row: u16, col: u16) {
        let Some(idx) = self.idx(row, col) else {
            return;
        };
        match self.cells[idx].kind {
            CellKind::WideContinuation => {
                if col > 0
                    && let Some(left_idx) = self.idx(row, col - 1)
                {
                    self.cells[left_idx].kind = CellKind::Grapheme(" ".to_owned());
                }
                self.cells[idx].kind = CellKind::Grapheme(" ".to_owned());
            }
            CellKind::Grapheme(_) => {
                if col + 1 < self.width
                    && let Some(right_idx) = self.idx(row, col + 1)
                    && matches!(self.cells[right_idx].kind, CellKind::WideContinuation)
                {
                    self.cells[right_idx].kind = CellKind::Grapheme(" ".to_owned());
                }
            }
        }
    }

    /// Writes `text` (already sanitized to display width 1 or 2) at `(row, col)` with `style`,
    /// upholding the invariant that every `WideContinuation` is preceded by a width-2 grapheme.
    pub fn put_grapheme(&mut self, row: u16, col: u16, text: &str, width: u8, style: CellStyle) {
        let Some(idx) = self.idx(row, col) else {
            return;
        };
        self.break_wide_pair_at(row, col);

        if width == 2 {
            if col + 1 >= self.width {
                self.cells[idx] = Cell {
                    kind: CellKind::Grapheme(" ".to_owned()),
                    style,
                };
                return;
            }
            self.break_wide_pair_at(row, col + 1);
            self.cells[idx] = Cell {
                kind: CellKind::Grapheme(text.to_owned()),
                style,
            };
            if let Some(right_idx) = self.idx(row, col + 1) {
                self.cells[right_idx] = Cell {
                    kind: CellKind::WideContinuation,
                    style,
                };
            }
        } else {
            self.cells[idx] = Cell {
                kind: CellKind::Grapheme(text.to_owned()),
                style,
            };
        }
    }

    /// Fills a rectangular region `[row..row+h, col..col+w)` with spaces of `style`.
    pub fn fill_rect(&mut self, row: u16, col: u16, w: u16, h: u16, style: CellStyle) {
        let r_end = row.saturating_add(h).min(self.height);
        let c_end = col.saturating_add(w).min(self.width);
        for r in row..r_end {
            for c in col..c_end {
                self.put_grapheme(r, c, " ", 1, style);
            }
        }
    }

    /// Extracts each row as a visible UTF-8 string (omitting `WideContinuation` placeholders).
    pub fn plain_lines(&self) -> Vec<String> {
        let mut lines = Vec::with_capacity(usize::from(self.height));
        for r in 0..self.height {
            let mut s = String::with_capacity(usize::from(self.width));
            for c in 0..self.width {
                if let Some(cell) = self.cell(r, c)
                    && let CellKind::Grapheme(ref g) = cell.kind
                {
                    s.push_str(g);
                }
            }
            lines.push(s);
        }
        lines
    }

    /// Formats a bordered 2D visual snapshot including cursor coordinates and shape.
    ///
    /// Wide-character continuation cells are rendered as `'·'` so cell widths remain explicit.
    pub fn framed_snapshot(&self) -> String {
        let mut out = String::new();
        let _ = writeln!(
            out,
            "size={}x{} cursor={:?} shape={:?}",
            self.width, self.height, self.cursor_pos, self.cursor_shape
        );
        let border: String = std::iter::repeat_n('-', usize::from(self.width)).collect();
        let _ = writeln!(out, "+{border}+");
        for r in 0..self.height {
            out.push('|');
            for c in 0..self.width {
                if let Some(cell) = self.cell(r, c) {
                    match &cell.kind {
                        CellKind::Grapheme(g) => out.push_str(g),
                        CellKind::WideContinuation => out.push('·'),
                    }
                }
            }
            out.push_str("|\n");
        }
        let _ = write!(out, "+{border}+");
        out
    }

    /// Verifies internal grid invariants (used in tests and property assertions).
    pub fn assert_invariants(&self) {
        for r in 0..self.height {
            for c in 0..self.width {
                let cell = self.cell(r, c).expect("in-bounds cell");
                if matches!(cell.kind, CellKind::WideContinuation) {
                    assert!(c > 0, "WideContinuation at column 0 row {r}");
                    let prev = self.cell(r, c - 1).expect("left partner");
                    assert!(
                        matches!(prev.kind, CellKind::Grapheme(_)),
                        "WideContinuation at ({r}, {c}) missing left grapheme"
                    );
                }
            }
        }
    }
}
