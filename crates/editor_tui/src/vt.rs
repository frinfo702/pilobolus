//! In-memory ANSI/VT terminal emulator parsing [`crate::renderer::AnsiRenderer`] byte streams
//! into a 2D [`ScreenGrid`] using the shared [`editor_protocol::width`] rules for deterministic
//! E2E regression tests.

use crate::grid::{CellKind, ScreenGrid};
use crate::style::{CellAttrs, CellStyle, Color, CursorShape};
use editor_protocol::{grapheme_display_width, is_zero_width_scalar};
use std::io;
use utf8parse::{Parser, Receiver};

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
enum EscState {
    #[default]
    Ground,
    Escape,
    Csi,
}

/// Virtual terminal emulator implementing [`io::Write`] for zero-PTY E2E screen verification.
#[derive(Debug)]
pub struct VirtualTerminal {
    grid: ScreenGrid,
    cursor: (u16, u16),
    pending_wrap: bool,
    cursor_visible: bool,
    cursor_shape: CursorShape,
    current_style: CellStyle,
    sync_output_active: bool,
    alt_screen: bool,
    kitty_keyboard_enabled: bool,
    bracketed_paste_enabled: bool,
    last_written_cell: Option<(u16, u16)>,
    utf8: Parser,
    esc_state: EscState,
    csi_buf: Vec<u8>,
}

impl VirtualTerminal {
    pub fn new(width: u16, height: u16) -> Self {
        Self {
            grid: ScreenGrid::new(width, height),
            cursor: (0, 0),
            pending_wrap: false,
            cursor_visible: true,
            cursor_shape: CursorShape::Block,
            current_style: CellStyle::default(),
            sync_output_active: false,
            alt_screen: false,
            kitty_keyboard_enabled: false,
            bracketed_paste_enabled: false,
            last_written_cell: None,
            utf8: Parser::new(),
            esc_state: EscState::Ground,
            csi_buf: Vec::new(),
        }
    }

    pub fn resize(&mut self, width: u16, height: u16) {
        let w = width.max(1);
        let h = height.max(1);
        if w == self.grid.width() && h == self.grid.height() {
            return;
        }
        self.grid.resize_clear(w, h);
        self.cursor = (
            self.cursor.0.min(self.grid.height() - 1),
            self.cursor.1.min(self.grid.width() - 1),
        );
        self.pending_wrap = false;
        self.last_written_cell = None;
    }

    pub fn feed(&mut self, bytes: &[u8]) {
        for &b in bytes {
            self.process_byte(b);
        }
        self.sync_grid_cursor();
    }

    pub fn grid(&self) -> &ScreenGrid {
        &self.grid
    }

    pub fn cursor(&self) -> Option<(u16, u16)> {
        if self.cursor_visible {
            Some(self.cursor)
        } else {
            None
        }
    }

    pub fn cursor_shape(&self) -> CursorShape {
        self.cursor_shape
    }

    pub fn in_synchronized_update(&self) -> bool {
        self.sync_output_active
    }

    pub fn alt_screen(&self) -> bool {
        self.alt_screen
    }

    pub fn kitty_keyboard_enabled(&self) -> bool {
        self.kitty_keyboard_enabled
    }

    pub fn bracketed_paste_enabled(&self) -> bool {
        self.bracketed_paste_enabled
    }

    fn sync_grid_cursor(&mut self) {
        self.grid.cursor_pos = self.cursor();
        self.grid.cursor_shape = self.cursor_shape;
    }

    fn process_byte(&mut self, byte: u8) {
        match self.esc_state {
            EscState::Ground => {
                if byte == 0x1b {
                    self.esc_state = EscState::Escape;
                    self.last_written_cell = None;
                    return;
                }
                let mut utf8 = std::mem::take(&mut self.utf8);
                let mut receiver = VtUtf8Receiver { vt: self };
                utf8.advance(&mut receiver, byte);
                self.utf8 = utf8;
            }
            EscState::Escape => match byte {
                b'[' => {
                    self.esc_state = EscState::Csi;
                    self.csi_buf.clear();
                }
                _ => {
                    self.esc_state = EscState::Ground;
                }
            },
            EscState::Csi => {
                if (0x40..=0x7E).contains(&byte) {
                    let params = std::mem::take(&mut self.csi_buf);
                    self.esc_state = EscState::Ground;
                    self.handle_csi(&params, byte);
                } else {
                    self.csi_buf.push(byte);
                }
            }
        }
    }

    fn handle_codepoint(&mut self, ch: char) {
        match ch {
            '\n' => {
                self.pending_wrap = false;
                self.last_written_cell = None;
                self.cursor.0 = (self.cursor.0 + 1).min(self.grid.height() - 1);
                return;
            }
            '\r' => {
                self.pending_wrap = false;
                self.last_written_cell = None;
                self.cursor.1 = 0;
                return;
            }
            c if c.is_control() => {
                self.last_written_cell = None;
                return;
            }
            _ => {}
        }

        // Check if `ch` extends the previous grapheme cluster (combining mark, ZWJ, VS, RI pair).
        if let Some((lr, lc)) = self.last_written_cell
            && let Some(prev_cell) = self.grid.cell(lr, lc).cloned()
            && let CellKind::Grapheme(mut combined) = prev_cell.kind
            && should_join_into_prev(&combined, ch)
        {
            let old_w = u16::from(self.grid.cell_width(lr, lc).max(1));
            combined.push(ch);
            let new_w = (grapheme_display_width(&combined, u32::from(lc)) as u16).max(1);
            if new_w == 2 && lc + 1 >= self.grid.width() {
                // Keep width 1 if at the last column
                self.grid
                    .put_grapheme(lr, lc, &combined, 1, prev_cell.style);
            } else {
                self.grid
                    .put_grapheme(lr, lc, &combined, new_w as u8, prev_cell.style);
                if new_w > old_w {
                    if lc + new_w >= self.grid.width() {
                        self.cursor = (lr, self.grid.width() - 1);
                        self.pending_wrap = true;
                    } else {
                        self.cursor = (lr, lc + new_w);
                        self.pending_wrap = false;
                    }
                }
            }
            return;
        }

        if self.pending_wrap {
            self.pending_wrap = false;
            self.cursor.1 = 0;
            self.cursor.0 = (self.cursor.0 + 1).min(self.grid.height() - 1);
        }

        let mut buf = [0u8; 4];
        let s = if is_zero_width_scalar(ch) {
            "\u{FFFD}"
        } else {
            ch.encode_utf8(&mut buf)
        };
        let mut w = grapheme_display_width(s, u32::from(self.cursor.1)) as u16;
        let mut disp = s;

        if w == 2 && self.cursor.1 + 1 >= self.grid.width() {
            if self.grid.width() == 1 {
                disp = "\u{2026}";
                w = 1;
            } else {
                self.cursor.1 = 0;
                self.cursor.0 = (self.cursor.0 + 1).min(self.grid.height() - 1);
            }
        }

        let (r, c) = self.cursor;
        self.grid
            .put_grapheme(r, c, disp, w as u8, self.current_style);
        self.last_written_cell = Some((r, c));

        if c + w >= self.grid.width() {
            self.cursor = (r, self.grid.width() - 1);
            self.pending_wrap = true;
        } else {
            self.cursor = (r, c + w);
            self.pending_wrap = false;
        }
    }

    fn handle_csi(&mut self, raw_params: &[u8], final_byte: u8) {
        self.last_written_cell = None;
        let params_str = std::str::from_utf8(raw_params).unwrap_or("");

        if let Some(priv_str) = params_str.strip_prefix('?') {
            let enable = match final_byte {
                b'h' => true,
                b'l' => false,
                _ => return,
            };
            for part in priv_str.split(';') {
                match part {
                    "25" => self.cursor_visible = enable,
                    "1049" => self.alt_screen = enable,
                    "2004" => self.bracketed_paste_enabled = enable,
                    "2026" => self.sync_output_active = enable,
                    _ => {}
                }
            }
            return;
        }

        if params_str.starts_with('>') && final_byte == b'u' {
            self.kitty_keyboard_enabled = true;
            return;
        }
        if params_str.starts_with('<') && final_byte == b'u' {
            self.kitty_keyboard_enabled = false;
            return;
        }

        if let Some(cursor_str) = params_str.strip_suffix(' ')
            && final_byte == b'q'
        {
            let n: u16 = cursor_str.parse().unwrap_or(0);
            self.cursor_shape = match n {
                0..=2 => CursorShape::Block,
                3 | 4 => CursorShape::Underline,
                5 | 6 => CursorShape::Bar,
                _ => self.cursor_shape,
            };
            return;
        }

        match final_byte {
            b'H' | b'f' => {
                let mut parts = params_str.split(';');
                let row = parts
                    .next()
                    .and_then(|s| s.parse::<u16>().ok())
                    .unwrap_or(1)
                    .max(1);
                let col = parts
                    .next()
                    .and_then(|s| s.parse::<u16>().ok())
                    .unwrap_or(1)
                    .max(1);
                self.cursor = (
                    (row - 1).min(self.grid.height() - 1),
                    (col - 1).min(self.grid.width() - 1),
                );
                self.pending_wrap = false;
            }
            b'J' => {
                let mode: u16 = params_str.parse().unwrap_or(0);
                if mode == 2 || mode == 3 {
                    self.grid.clear();
                }
            }
            b'K' => {
                let (r, c) = self.cursor;
                for col in c..self.grid.width() {
                    self.grid.put_grapheme(r, col, " ", 1, CellStyle::default());
                }
            }
            b'm' => {
                self.apply_sgr(params_str);
            }
            _ => {}
        }
    }

    fn apply_sgr(&mut self, params_str: &str) {
        if params_str.is_empty() {
            self.current_style = CellStyle::default();
            return;
        }
        let nums: Vec<u16> = params_str
            .split(';')
            .map(|p| p.parse::<u16>().unwrap_or(0))
            .collect();
        let mut i = 0usize;
        while i < nums.len() {
            match nums[i] {
                0 => self.current_style = CellStyle::default(),
                1 => self.current_style.attrs = self.current_style.attrs | CellAttrs::BOLD,
                2 => self.current_style.attrs = self.current_style.attrs | CellAttrs::DIM,
                3 => self.current_style.attrs = self.current_style.attrs | CellAttrs::ITALIC,
                4 => self.current_style.attrs = self.current_style.attrs | CellAttrs::UNDERLINE,
                7 => self.current_style.attrs = self.current_style.attrs | CellAttrs::REVERSE,
                22 => {
                    self.current_style.attrs = CellAttrs::from_bits_without(
                        self.current_style.attrs,
                        CellAttrs::BOLD | CellAttrs::DIM,
                    );
                }
                23 => {
                    self.current_style.attrs =
                        CellAttrs::from_bits_without(self.current_style.attrs, CellAttrs::ITALIC);
                }
                24 => {
                    self.current_style.attrs = CellAttrs::from_bits_without(
                        self.current_style.attrs,
                        CellAttrs::UNDERLINE,
                    );
                }
                27 => {
                    self.current_style.attrs =
                        CellAttrs::from_bits_without(self.current_style.attrs, CellAttrs::REVERSE);
                }
                30..=37 => self.current_style.fg = Color::Ansi((nums[i] - 30) as u8),
                39 => self.current_style.fg = Color::Default,
                40..=47 => self.current_style.bg = Color::Ansi((nums[i] - 40) as u8),
                49 => self.current_style.bg = Color::Default,
                90..=97 => self.current_style.fg = Color::Ansi((nums[i] - 90 + 8) as u8),
                100..=107 => self.current_style.bg = Color::Ansi((nums[i] - 100 + 8) as u8),
                38 if i + 1 < nums.len() && nums[i + 1] == 5 && i + 2 < nums.len() => {
                    self.current_style.fg = Color::Ansi256(nums[i + 2] as u8);
                    i += 2;
                }
                48 if i + 1 < nums.len() && nums[i + 1] == 5 && i + 2 < nums.len() => {
                    self.current_style.bg = Color::Ansi256(nums[i + 2] as u8);
                    i += 2;
                }
                38 if i + 1 < nums.len() && nums[i + 1] == 2 && i + 4 < nums.len() => {
                    self.current_style.fg =
                        Color::Rgb(nums[i + 2] as u8, nums[i + 3] as u8, nums[i + 4] as u8);
                    i += 4;
                }
                48 if i + 1 < nums.len() && nums[i + 1] == 2 && i + 4 < nums.len() => {
                    self.current_style.bg =
                        Color::Rgb(nums[i + 2] as u8, nums[i + 3] as u8, nums[i + 4] as u8);
                    i += 4;
                }
                _ => {}
            }
            i += 1;
        }
    }
}

impl CellAttrs {
    fn from_bits_without(base: CellAttrs, clear: CellAttrs) -> CellAttrs {
        let mut out = CellAttrs::NONE;
        for flag in [
            CellAttrs::BOLD,
            CellAttrs::DIM,
            CellAttrs::ITALIC,
            CellAttrs::UNDERLINE,
            CellAttrs::REVERSE,
        ] {
            if base.contains(flag) && !clear.contains(flag) {
                out = out | flag;
            }
        }
        out
    }
}

fn should_join_into_prev(prev: &str, next: char) -> bool {
    if is_zero_width_scalar(next) {
        return true;
    }
    if prev.ends_with('\u{200D}') {
        return true;
    }
    if ('\u{1F1E6}'..='\u{1F1FF}').contains(&next) {
        let ri_count = prev
            .chars()
            .filter(|c| ('\u{1F1E6}'..='\u{1F1FF}').contains(c))
            .count();
        if ri_count == 1 {
            return true;
        }
    }
    false
}

struct VtUtf8Receiver<'a> {
    vt: &'a mut VirtualTerminal,
}

impl Receiver for VtUtf8Receiver<'_> {
    fn codepoint(&mut self, c: char) {
        self.vt.handle_codepoint(c);
    }

    fn invalid_sequence(&mut self) {
        self.vt.handle_codepoint('\u{FFFD}');
    }
}

impl io::Write for VirtualTerminal {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.feed(buf);
        Ok(buf.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}
