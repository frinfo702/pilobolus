//! Pure viewport layout and soft-wrapping geometry shared by server and TUI client.

use crate::width::{TAB_WIDTH, sanitize_grapheme_for_display};
use serde::{Deserialize, Serialize};
use std::borrow::Cow;
use unicode_segmentation::UnicodeSegmentation;

/// Layout toggles shared between server configuration and client screen rendering.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash, Serialize, Deserialize)]
pub struct LayoutOptions {
    pub line_numbers: bool,
    pub relative_line_numbers: bool,
    pub statusline: bool,
    pub tab_width: u8,
}

impl Default for LayoutOptions {
    fn default() -> Self {
        Self {
            line_numbers: true,
            relative_line_numbers: false,
            statusline: true,
            tab_width: TAB_WIDTH as u8,
        }
    }
}

/// Number of terminal rows dedicated to the text area when `statusline` visibility is configured.
#[inline]
pub const fn editor_rows_for(viewport_height: u16, statusline: bool) -> u16 {
    if statusline && viewport_height >= 2 {
        viewport_height - 1
    } else if viewport_height >= 1 {
        viewport_height
    } else {
        1
    }
}

/// Whether the bottom row displays a statusline under `statusline` setting.
#[inline]
pub const fn has_statusline_for(viewport_height: u16, statusline: bool) -> bool {
    statusline && viewport_height >= 2
}

/// Computes the line-number gutter width for `line_numbers` setting.
#[inline]
pub fn gutter_width_for(total_lines: u32, viewport_width: u16, line_numbers: bool) -> u16 {
    if !line_numbers {
        return 0;
    }
    let digits = total_lines.max(1).ilog10() as u16 + 1;
    let desired = digits + 1;
    if viewport_width > desired + 2 {
        desired
    } else {
        0
    }
}

/// Computes the available text-area width in terminal columns (always `>= 1`).
#[inline]
pub fn text_area_width_for(total_lines: u32, viewport_width: u16, line_numbers: bool) -> u16 {
    let w = viewport_width.max(1);
    w - gutter_width_for(total_lines, w, line_numbers)
}

/// Number of terminal rows dedicated to the text area (reserving 1 bottom row for the statusline
/// when `viewport_height >= 2`).
#[inline]
pub const fn editor_rows(viewport_height: u16) -> u16 {
    editor_rows_for(viewport_height, true)
}

/// Whether the bottom row displays a statusline.
#[inline]
pub const fn has_statusline(viewport_height: u16) -> bool {
    has_statusline_for(viewport_height, true)
}

/// Computes the line-number gutter width (digits + 1 trailing space), collapsing to `0` on
/// ultra-narrow viewports so at least 3 text columns remain when possible.
#[inline]
pub fn gutter_width(total_lines: u32, viewport_width: u16) -> u16 {
    gutter_width_for(total_lines, viewport_width, true)
}

/// Computes the available text-area width in terminal columns (always `>= 1`).
#[inline]
pub fn text_area_width(total_lines: u32, viewport_width: u16) -> u16 {
    text_area_width_for(total_lines, viewport_width, true)
}

/// A single grapheme placed inside a wrapped visual row.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct PlacedGrapheme<'a> {
    pub byte_start: u32,
    pub byte_end: u32,
    pub col: u16,
    pub width: u8,
    pub display: Cow<'a, str>,
}

/// A single visual row produced by soft-wrapping one logical line.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct WrappedRow<'a> {
    pub byte_start: u32,
    pub byte_end: u32,
    pub cells: Vec<PlacedGrapheme<'a>>,
    /// `true` on the final visual row of a logical line, where an EOL/Insert-mode cursor sits.
    pub has_eol_slot: bool,
    /// Column within the text area of the EOL slot (`0..text_width`).
    pub eol_col: u16,
}

/// Soft-wraps a single logical line (without trailing `\n`) into visual rows of `text_width` cells.
///
/// Guarantees:
/// - Returns at least 1 [`WrappedRow`].
/// - Every cell has `col + width <= text_width`.
/// - When a line exactly fills `text_width` cells, a trailing row with `has_eol_slot = true` at
///   `eol_col = 0` is opened so Normal/Insert cursor positions at line end never collide or overflow.
pub fn wrap_line(line: &str, text_width: u16) -> Vec<WrappedRow<'_>> {
    wrap_line_with_tab(line, text_width, TAB_WIDTH)
}

/// Soft-wraps a single logical line (without trailing `\n`) into visual rows of `text_width` cells
/// using `tab_size` tab stops.
pub fn wrap_line_with_tab(line: &str, text_width: u16, tab_size: u32) -> Vec<WrappedRow<'_>> {
    let max_w = text_width.max(1);
    let tab_size = tab_size.max(1);
    let mut rows = Vec::new();
    let mut cur_cells: Vec<PlacedGrapheme<'_>> = Vec::new();
    let mut row_byte_start: u32 = 0;
    let mut col: u16 = 0;

    for (byte_idx, grapheme) in UnicodeSegmentation::grapheme_indices(line, true) {
        let byte_start = byte_idx as u32;
        let byte_end = (byte_idx + grapheme.len()) as u32;

        let (mut display, mut width) =
            sanitize_grapheme_for_display(grapheme, u32::from(col), tab_size);
        if width == 0 {
            continue;
        }

        if grapheme == "\t" {
            let rem = max_w - col;
            if u16::from(width) > rem {
                // On wrap or narrow viewports, clamp tab expansion to current row width if at col 0,
                // or wrap to next row if there is already content on this row.
                if col > 0 {
                    rows.push(WrappedRow {
                        byte_start: row_byte_start,
                        byte_end: byte_start,
                        cells: std::mem::take(&mut cur_cells),
                        has_eol_slot: false,
                        eol_col: col,
                    });
                    row_byte_start = byte_start;
                    col = 0;
                    let (d2, w2) = sanitize_grapheme_for_display(grapheme, 0, tab_size);
                    width = w2.min(u8::try_from(max_w).unwrap_or(u8::MAX));
                    display = match d2 {
                        Cow::Borrowed(s) => Cow::Borrowed(&s[..usize::from(width)]),
                        Cow::Owned(mut s) => {
                            s.truncate(usize::from(width));
                            Cow::Owned(s)
                        }
                    };
                } else {
                    width = rem as u8;
                    if let Cow::Borrowed(s) = display {
                        display = Cow::Borrowed(&s[..usize::from(width)]);
                    }
                }
            }
        } else if u16::from(width) > max_w {
            // Viewport is 1 cell wide and grapheme is 2 cells wide: render ellipsis so progress is guaranteed.
            display = Cow::Borrowed("\u{2026}");
            width = 1;
        } else if col + u16::from(width) > max_w {
            rows.push(WrappedRow {
                byte_start: row_byte_start,
                byte_end: byte_start,
                cells: std::mem::take(&mut cur_cells),
                has_eol_slot: false,
                eol_col: col,
            });
            row_byte_start = byte_start;
            col = 0;
        }

        cur_cells.push(PlacedGrapheme {
            byte_start,
            byte_end,
            col,
            width,
            display,
        });
        col += u16::from(width);

        if col == max_w {
            rows.push(WrappedRow {
                byte_start: row_byte_start,
                byte_end,
                cells: std::mem::take(&mut cur_cells),
                has_eol_slot: false,
                eol_col: col,
            });
            row_byte_start = byte_end;
            col = 0;
        }
    }

    rows.push(WrappedRow {
        byte_start: row_byte_start,
        byte_end: line.len() as u32,
        cells: cur_cells,
        has_eol_slot: true,
        eol_col: col,
    });

    rows
}

/// Counts how many visual rows `line` occupies at `text_width` using `tab_size` tab stops.
#[inline]
pub fn visual_row_count_with_tab(line: &str, text_width: u16, tab_size: u32) -> u32 {
    wrap_line_with_tab(line, text_width, tab_size).len() as u32
}

/// Counts how many visual rows `line` occupies at `text_width`.
#[inline]
pub fn visual_row_count(line: &str, text_width: u16) -> u32 {
    visual_row_count_with_tab(line, text_width, TAB_WIDTH)
}

/// Maps a byte offset `byte_col` within `line` to `(sub_row, col_in_text_area)` using `tab_size`.
pub fn byte_col_to_visual_pos_with_tab(
    line: &str,
    byte_col: u32,
    text_width: u16,
    tab_size: u32,
) -> (u16, u16) {
    let clamped = byte_col.min(line.len() as u32);
    let rows = wrap_line_with_tab(line, text_width, tab_size);
    for (row_idx, row) in rows.iter().enumerate() {
        for cell in &row.cells {
            if clamped >= cell.byte_start && clamped < cell.byte_end {
                return (row_idx as u16, cell.col);
            }
        }
        if row.has_eol_slot {
            return (row_idx as u16, row.eol_col);
        }
    }
    (0, 0)
}

/// Maps a byte offset `byte_col` within `line` to `(sub_row, col_in_text_area)`.
pub fn byte_col_to_visual_pos(line: &str, byte_col: u32, text_width: u16) -> (u16, u16) {
    byte_col_to_visual_pos_with_tab(line, byte_col, text_width, TAB_WIDTH)
}
