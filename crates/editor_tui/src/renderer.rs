//! Incremental ANSI terminal frame renderer wrapped in `DECSET 2026` synchronized updates.

use crate::grid::{CellKind, ScreenGrid};
use crate::style::{CellAttrs, CellStyle, Color, CursorShape};
use std::io::{self, Write};

/// Diffs consecutive [`ScreenGrid`] frames and writes minimal ANSI escape sequences.
#[derive(Debug, Default)]
pub struct AnsiRenderer {
    buf: Vec<u8>,
    prev_grid: Option<ScreenGrid>,
}

impl AnsiRenderer {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn invalidate(&mut self) {
        self.prev_grid = None;
    }

    /// Emits an incremental (or full, when `force_full` or dimensions changed) ANSI frame to `out`.
    pub fn render_frame(
        &mut self,
        next: &ScreenGrid,
        force_full: bool,
        out: &mut impl Write,
    ) -> io::Result<()> {
        self.buf.clear();
        // Begin synchronized update + hide cursor during cell mutation.
        self.buf.extend_from_slice(b"\x1b[?2026h\x1b[?25l");

        let need_full = force_full
            || self
                .prev_grid
                .as_ref()
                .is_none_or(|prev| prev.width() != next.width() || prev.height() != next.height());

        let mut term_cursor: Option<(u16, u16)> = None;
        let mut active_style: Option<CellStyle> = None;

        if need_full {
            self.buf.extend_from_slice(b"\x1b[0m\x1b[2J\x1b[H");
            term_cursor = Some((0, 0));
            active_style = Some(CellStyle::default());
        }

        let prev_ref = if need_full {
            None
        } else {
            self.prev_grid.as_ref()
        };

        for r in 0..next.height() {
            let mut c: u16 = 0;
            while c < next.width() {
                let cell = next.cell(r, c).expect("in-bounds cell");
                let cell_w = u16::from(next.cell_width(r, c).max(1));

                if matches!(cell.kind, CellKind::WideContinuation) {
                    c += 1;
                    continue;
                }

                let changed = match prev_ref {
                    None => {
                        !matches!(&cell.kind, CellKind::Grapheme(s) if s == " ")
                            || cell.style != CellStyle::default()
                    }
                    Some(prev) => {
                        let p_cell = prev.cell(r, c);
                        let left_changed = p_cell != Some(cell);
                        let right_changed =
                            cell_w == 2 && prev.cell(r, c + 1) != next.cell(r, c + 1);
                        left_changed || right_changed
                    }
                };

                if !changed {
                    c += cell_w;
                    continue;
                }

                if term_cursor != Some((r, c)) {
                    let _ = write!(self.buf, "\x1b[{};{}H", r + 1, c + 1);
                }

                if active_style != Some(cell.style) {
                    write_sgr(&mut self.buf, cell.style);
                    active_style = Some(cell.style);
                }

                if let CellKind::Grapheme(ref text) = cell.kind {
                    self.buf.extend_from_slice(text.as_bytes());
                }

                // At the right edge, terminals enter pending-wrap state; force explicit CUP next.
                if c + cell_w >= next.width() {
                    term_cursor = None;
                } else {
                    term_cursor = Some((r, c + cell_w));
                }
                c += cell_w;
            }
        }

        if active_style != Some(CellStyle::default()) {
            self.buf.extend_from_slice(b"\x1b[0m");
        }

        let shape_code = match next.cursor_shape {
            CursorShape::Block => 2,
            CursorShape::Underline => 4,
            CursorShape::Bar => 6,
        };
        let _ = write!(self.buf, "\x1b[{shape_code} q");

        if let Some((cr, cc)) = next.cursor_pos {
            let _ = write!(self.buf, "\x1b[{};{}H\x1b[?25h", cr + 1, cc + 1);
        }

        self.buf.extend_from_slice(b"\x1b[?2026l");
        out.write_all(&self.buf)?;
        out.flush()?;

        self.prev_grid = Some(next.clone());
        Ok(())
    }
}

fn write_sgr(buf: &mut Vec<u8>, style: CellStyle) {
    buf.extend_from_slice(b"\x1b[0");
    if style.attrs.contains(CellAttrs::BOLD) {
        buf.extend_from_slice(b";1");
    }
    if style.attrs.contains(CellAttrs::DIM) {
        buf.extend_from_slice(b";2");
    }
    if style.attrs.contains(CellAttrs::ITALIC) {
        buf.extend_from_slice(b";3");
    }
    if style.attrs.contains(CellAttrs::UNDERLINE) {
        buf.extend_from_slice(b";4");
    }
    if style.attrs.contains(CellAttrs::REVERSE) {
        buf.extend_from_slice(b";7");
    }
    match style.fg {
        Color::Default => {}
        Color::Ansi(n) if n < 8 => {
            let _ = write!(buf, ";{}", 30 + n);
        }
        Color::Ansi(n) => {
            let _ = write!(buf, ";{}", 90 + (n - 8));
        }
        Color::Ansi256(idx) => {
            let _ = write!(buf, ";38;5;{idx}");
        }
        Color::Rgb(r, g, b) => {
            let _ = write!(buf, ";38;2;{r};{g};{b}");
        }
    }
    match style.bg {
        Color::Default => {}
        Color::Ansi(n) if n < 8 => {
            let _ = write!(buf, ";{}", 40 + n);
        }
        Color::Ansi(n) => {
            let _ = write!(buf, ";{}", 100 + (n - 8));
        }
        Color::Ansi256(idx) => {
            let _ = write!(buf, ";48;5;{idx}");
        }
        Color::Rgb(r, g, b) => {
            let _ = write!(buf, ";48;2;{r};{g};{b}");
        }
    }
    buf.push(b'm');
}
