//! View-client state machine, semantic layout to [`ScreenGrid`], and protocol driver.

use crate::grid::ScreenGrid;
use crate::input_decoder::{DecodedInput, InputDecoder};
use crate::renderer::AnsiRenderer;
use crate::style::{CellStyle, CursorShape, Theme};
use anyhow::{Result, bail};
use editor_protocol::{
    ClientMessage, DocumentId, IndicatorLevel, InputEvent, KeyCode, LayoutOptions, LinePatchOp,
    MarkKind, MarkSpan, MemoryEndpoint, MessageReceiver, MessageSender, Mode, Modifiers,
    PROTOCOL_VERSION, PickerView, PopupView, PromptView, SemanticSpan, ServerMessage,
    StatusIndicator, TAB_WIDTH, TextPoint, ViewDiff, ViewId, ViewSelection, ViewportSize,
    ViewportState, VisibleLine, byte_col_to_visual_pos_with_tab, editor_rows_for,
    grapheme_clusters, gutter_width_for, has_statusline_for, sanitize_grapheme_for_display,
    str_display_width_with_tab, text_area_width_for, wrap_line_with_tab,
};
use std::io::Write;

/// High-level action produced by [`TuiClient`] after processing input or a server message.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ClientAction {
    Continue,
    Rendered,
    Quit,
}

/// Cached semantic view state maintained by a terminal/GUI client from [`ViewDiff`] updates.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct ClientViewState {
    pub view_id: ViewId,
    pub document_id: DocumentId,
    pub revision: u64,
    pub ack_seq: u64,
    pub viewport: ViewportState,
    pub mode: Mode,
    pub dirty: bool,
    pub title: String,
    pub visible_lines: Vec<VisibleLine>,
    pub selections: Vec<ViewSelection>,
    pub layout: LayoutOptions,
    pub syntax_colors: bool,
    pub prompt: Option<PromptView>,
    pub status_message: Option<String>,
    pub status_error: Option<String>,
    pub picker: Option<PickerView>,
    pub popup: Option<PopupView>,
    pub indicators: Vec<StatusIndicator>,
    pub read_only: bool,
}

impl ClientViewState {
    pub fn empty(view_id: ViewId, document_id: DocumentId, size: ViewportSize) -> Self {
        Self {
            view_id,
            document_id,
            revision: 0,
            ack_seq: 0,
            viewport: ViewportState {
                top_line: 0,
                sub_line_row_offset: 0,
                total_lines: 1,
                size,
            },
            mode: Mode::Normal,
            dirty: false,
            title: String::new(),
            visible_lines: Vec::new(),
            selections: Vec::new(),
            layout: LayoutOptions::default(),
            syntax_colors: true,
            prompt: None,
            status_message: None,
            status_error: None,
            picker: None,
            popup: None,
            indicators: Vec::new(),
            read_only: false,
        }
    }

    /// Applies an incremental or full [`ViewDiff`] to the client's cached view state.
    pub fn apply_diff(&mut self, diff: ViewDiff) -> Result<()> {
        if !diff.is_full && diff.revision != self.revision + 1 {
            bail!(
                "view {} revision desync: expected {}, got {}",
                self.view_id,
                self.revision + 1,
                diff.revision
            );
        }

        let mut next_lines = if diff.is_full {
            Vec::new()
        } else {
            self.visible_lines.clone()
        };

        for op in diff.line_ops {
            match op {
                LinePatchOp::Splice {
                    index,
                    delete_count,
                    insert,
                } => {
                    let start = index as usize;
                    let end = start
                        .checked_add(delete_count as usize)
                        .ok_or_else(|| anyhow::anyhow!("line splice range overflow"))?;
                    if end > next_lines.len() {
                        bail!(
                            "view {} splice out of bounds: {start}..{end} (len={})",
                            diff.view_id,
                            next_lines.len()
                        );
                    }
                    next_lines.splice(start..end, insert);
                }
            }
        }

        self.view_id = diff.view_id;
        self.document_id = diff.document_id;
        self.revision = diff.revision;
        self.ack_seq = diff.ack_seq;
        self.viewport = diff.viewport;
        self.mode = diff.mode;
        self.dirty = diff.dirty;
        if let Some(title) = diff.title {
            self.title = title;
        }
        self.visible_lines = next_lines;
        self.selections = diff.selections;
        self.prompt = diff.prompt;
        self.status_message = diff.status_message;
        self.status_error = None;
        self.picker = diff.picker;
        self.popup = diff.popup;
        self.indicators = diff.indicators;
        self.read_only = diff.read_only;
        Ok(())
    }

    /// Lays out the current semantic view state into a 2D [`ScreenGrid`].
    pub fn render_grid(&self, theme: &Theme) -> ScreenGrid {
        let w = self.viewport.size.width.max(1);
        let h = self.viewport.size.height.max(1);
        let mut grid = ScreenGrid::new(w, h);

        let ed_rows = editor_rows_for(h, self.layout.statusline);
        let gutter_w = gutter_width_for(self.viewport.total_lines, w, self.layout.line_numbers);
        let text_w = text_area_width_for(self.viewport.total_lines, w, self.layout.line_numbers);
        let tab_size = u32::from(self.layout.tab_width.max(1));

        let primary_sel = self.selections.iter().find(|s| s.is_primary).copied();
        let primary_line = primary_sel.map(|s| s.cursor.line);
        let highlight_primary_sel = primary_sel.is_some_and(|sel| {
            self.mode == Mode::Select
                || self.selections.len() > 1
                || sel.start.line != sel.end.line
                || self.selection_spans_multiple_cells(&sel)
        });

        let mut screen_row: u16 = 0;
        for (vis_idx, line) in self.visible_lines.iter().enumerate() {
            if screen_row >= ed_rows {
                break;
            }
            let logical_line = self.viewport.top_line + vis_idx as u32;
            let wrapped = wrap_line_with_tab(&line.text, text_w, tab_size);
            let skip_rows = if vis_idx == 0 {
                usize::from(self.viewport.sub_line_row_offset)
            } else {
                0
            };

            let line_len = line.text.len() as u32;
            for (sub_row, wrow) in wrapped.iter().enumerate().skip(skip_rows) {
                if screen_row >= ed_rows {
                    break;
                }

                // 1. Line number gutter
                if gutter_w > 0 {
                    let mut g_style = if primary_line == Some(logical_line) {
                        theme.gutter_active
                    } else {
                        theme.gutter
                    };
                    if let Some(sev) = line.gutter {
                        g_style.fg = theme.diagnostic(sev).fg;
                    }
                    if sub_row == 0 {
                        let num_w = usize::from(gutter_w - 1);
                        let display_num = if self.layout.relative_line_numbers {
                            match primary_line {
                                Some(p) if p != logical_line => logical_line.abs_diff(p),
                                _ => logical_line + 1,
                            }
                        } else {
                            logical_line + 1
                        };
                        let label = format!("{display_num:>num_w$} ");
                        write_clipped_text(&mut grid, screen_row, 0, gutter_w, &label, g_style);
                    } else {
                        grid.fill_rect(screen_row, 0, gutter_w, 1, g_style);
                    }
                }

                // 2. Text cells + semantic spans + selection highlights
                for cell in &wrow.cells {
                    let style = self.cell_style_at(
                        logical_line,
                        cell.byte_start,
                        cell.byte_end,
                        (&line.spans, &line.marks),
                        highlight_primary_sel,
                        theme,
                    );
                    grid.put_grapheme(
                        screen_row,
                        gutter_w + cell.col,
                        &cell.display,
                        cell.width,
                        style,
                    );
                }

                // 3. EOL selection / secondary cursor highlight on final wrapped row of the line
                if wrow.has_eol_slot {
                    let eol_col = gutter_w + wrow.eol_col;
                    if eol_col < w {
                        let eol_style =
                            self.eol_style_at(logical_line, line_len, highlight_primary_sel, theme);
                        if eol_style != theme.text {
                            grid.put_grapheme(screen_row, eol_col, " ", 1, eol_style);
                        }
                    }
                }

                // 4. Primary hardware cursor coordinates
                if let Some(prim) = primary_sel
                    && prim.cursor.line == logical_line
                {
                    let (c_sub, c_col) = byte_col_to_visual_pos_with_tab(
                        &line.text,
                        prim.cursor.column_byte,
                        text_w,
                        tab_size,
                    );
                    if usize::from(c_sub) == sub_row {
                        let abs_col = (gutter_w + c_col).min(w - 1);
                        grid.cursor_pos = Some((screen_row, abs_col));
                    }
                }

                screen_row += 1;
            }
        }

        // Fill empty rows below EOF with `~`
        while screen_row < ed_rows {
            grid.put_grapheme(screen_row, 0, "~", 1, theme.eof_tilde);
            screen_row += 1;
        }

        grid.cursor_shape = match self.mode {
            Mode::Insert => CursorShape::Bar,
            Mode::Normal | Mode::Select => CursorShape::Block,
        };

        // Active command (`:`) or search (`/`) prompt takes precedence on the bottom row.
        if let Some(prompt) = &self.prompt
            && h >= 2
        {
            let row = h - 1;
            grid.fill_rect(row, 0, w, 1, theme.statusline);
            let mut full = String::with_capacity(1 + prompt.input.len());
            full.push(prompt.prefix);
            full.push_str(&prompt.input);
            write_clipped_text(&mut grid, row, 0, w, &full, theme.statusline);
            let byte_end = prompt
                .input
                .floor_char_boundary((prompt.cursor_byte as usize).min(prompt.input.len()));
            let prefix_disp =
                str_display_width_with_tab(&prompt.input[..byte_end], tab_size) as u16 + 1;
            grid.cursor_pos = Some((row, prefix_disp.min(w - 1)));
            grid.cursor_shape = CursorShape::Bar;
        } else if has_statusline_for(h, self.layout.statusline) {
            self.render_statusline(&mut grid, h - 1, primary_sel, theme);
        }

        if let Some(popup) = &self.popup {
            self.render_popup(&mut grid, popup, ed_rows, gutter_w, theme);
        }
        if let Some(picker) = &self.picker {
            render_picker(&mut grid, picker, ed_rows, theme);
        }

        grid
    }

    /// Draws a hover box below (or above) the anchor line, in a rounded border.
    fn render_popup(
        &self,
        grid: &mut ScreenGrid,
        popup: &PopupView,
        ed_rows: u16,
        gutter_w: u16,
        theme: &Theme,
    ) {
        let w = grid.width();
        if popup.lines.is_empty() || w < 6 || ed_rows < 4 {
            return;
        }
        let rows = (popup.lines.len() as u16)
            .min(ed_rows.saturating_sub(3))
            .min(12);
        let width = popup
            .lines
            .iter()
            .map(|l| editor_protocol::str_display_width(l) as u16)
            .max()
            .unwrap_or(0)
            .saturating_add(4)
            .min(w.saturating_sub(gutter_w).max(6))
            .min(84);
        let anchor_row = popup.anchor.line.saturating_sub(self.viewport.top_line) as u16;
        let top = if anchor_row + 1 + rows + 2 <= ed_rows {
            anchor_row + 1
        } else {
            anchor_row.saturating_sub(rows + 1)
        };
        let left = gutter_w.min(w.saturating_sub(width));
        let style = theme.popup;
        let corner = |grid: &mut ScreenGrid, row, col, glyph| {
            grid.put_grapheme(row, col, glyph, 1, style);
        };

        // Top edge.
        grid.fill_rect(top, left, width, 1, style);
        corner(grid, top, left, "╭");
        corner(grid, top, left + width - 1, "╮");
        for (i, line) in popup.lines.iter().take(usize::from(rows)).enumerate() {
            let row = top + 1 + i as u16;
            grid.fill_rect(row, left + 1, width.saturating_sub(2), 1, style);
            corner(grid, row, left, "│");
            corner(grid, row, left + width - 1, "│");
            write_truncated_text(grid, row, left + 2, width.saturating_sub(4), line, style);
        }
        // Bottom edge.
        let brow = top + 1 + rows;
        grid.fill_rect(brow, left, width, 1, style);
        corner(grid, brow, left, "╰");
        corner(grid, brow, left + width - 1, "╯");
    }

    fn selection_spans_multiple_cells(&self, sel: &ViewSelection) -> bool {
        let Some(vis_idx) = sel.start.line.checked_sub(self.viewport.top_line) else {
            return true;
        };
        let Some(line) = self.visible_lines.get(vis_idx as usize) else {
            return true;
        };
        let s = sel.start.column_byte as usize;
        let e = (sel.end.column_byte as usize).min(line.text.len());
        if s >= e {
            return false;
        }
        grapheme_clusters(&line.text[s..e]).nth(1).is_some()
    }

    fn cell_style_at(
        &self,
        line: u32,
        byte_start: u32,
        byte_end: u32,
        (spans, marks): (&[SemanticSpan], &[MarkSpan]),
        highlight_primary_sel: bool,
        theme: &Theme,
    ) -> CellStyle {
        let mut style = theme.text;
        for span in spans {
            if span.end_byte > byte_start
                && span.start_byte < byte_end
                && let Some(s) = theme.style_for_span(span.kind, self.syntax_colors)
            {
                style = s;
            }
        }
        // Marks come most severe last from the server; the last one touching the cell wins.
        for mark in marks {
            let touches = if mark.start_byte == mark.end_byte {
                byte_start == mark.start_byte
            } else {
                mark.end_byte > byte_start && mark.start_byte < byte_end
            };
            if touches {
                let MarkKind::Diagnostic(sev) = mark.kind;
                let d = theme.diagnostic(sev);
                style.fg = d.fg;
                style.attrs = style.attrs.union(d.attrs);
            }
        }

        let pos = TextPoint::new(line, byte_start);
        for sel in &self.selections {
            if sel.is_primary {
                if highlight_primary_sel && pos >= sel.start && pos < sel.end {
                    style = theme.selection_primary;
                }
            } else {
                if sel.cursor == pos {
                    return theme.cursor_secondary;
                }
                if pos >= sel.start && pos < sel.end {
                    style = theme.selection_secondary;
                }
            }
        }

        style
    }

    fn eol_style_at(
        &self,
        line: u32,
        line_len: u32,
        highlight_primary_sel: bool,
        theme: &Theme,
    ) -> CellStyle {
        let mut style = theme.text;
        let pos = TextPoint::new(line, line_len);
        for sel in &self.selections {
            if sel.is_primary {
                if highlight_primary_sel && pos >= sel.start && pos < sel.end {
                    style = theme.selection_primary;
                }
            } else {
                if sel.cursor == pos {
                    return theme.cursor_secondary;
                }
                if pos >= sel.start && pos < sel.end {
                    style = theme.selection_secondary;
                }
            }
        }
        style
    }

    fn render_statusline(
        &self,
        grid: &mut ScreenGrid,
        row: u16,
        primary_sel: Option<ViewSelection>,
        theme: &Theme,
    ) {
        let w = grid.width();
        grid.fill_rect(row, 0, w, 1, theme.statusline);

        let (mode_label, mode_style) = match self.mode {
            Mode::Normal => (" NOR ", theme.statusline_normal),
            Mode::Select => (" SEL ", theme.statusline_select),
            Mode::Insert => (" INS ", theme.statusline_insert),
        };
        let col = write_clipped_text(grid, row, 0, w, mode_label, mode_style);

        if let Some(err) = &self.status_error {
            let rem = w.saturating_sub(col);
            if rem > 0 {
                grid.fill_rect(row, col, rem, 1, theme.statusline_error);
                let msg = format!(" error: {err}");
                write_clipped_text(grid, row, col, rem, &msg, theme.statusline_error);
            }
            return;
        }

        let title = if let Some(msg) = &self.status_message {
            msg.as_str()
        } else if self.title.is_empty() {
            "[scratch]"
        } else {
            &self.title
        };

        let tab_size = u32::from(self.layout.tab_width.max(1));
        let mut segments: Vec<(String, bool)> = Vec::new();
        for ind in &self.indicators {
            let mut text = format!(" {}", ind.text);
            if ind.level == IndicatorLevel::Error {
                text.push('!');
            }
            segments.push((text, false));
        }
        if self.read_only {
            segments.push((" [RO]".to_owned(), false));
        }
        if self.dirty {
            segments.push((" ●".to_owned(), false));
        }
        if self.selections.len() > 1 {
            segments.push((format!(" ({} sel)", self.selections.len()), false));
        }
        if let Some(sel) = primary_sel {
            let disp_col = sel
                .cursor
                .line
                .checked_sub(self.viewport.top_line)
                .and_then(|i| self.visible_lines.get(i as usize))
                .map_or(sel.cursor.column_byte + 1, |line| {
                    let b = line.text.floor_char_boundary(
                        (sel.cursor.column_byte as usize).min(line.text.len()),
                    );
                    str_display_width_with_tab(&line.text[..b], tab_size) + 1
                });
            segments.push((format!(" {}:{} ", sel.cursor.line + 1, disp_col), true));
        }

        // Place the right side from the right edge, leaving the title a share of the line.
        // A part that does not fit is dropped; the cursor position is kept anyway, so it
        // survives the narrowest terminal.
        let rem = w.saturating_sub(col);
        let title_w = str_display_width_with_tab(title, tab_size) as u16;
        let right_limit = rem.saturating_sub(title_w.min(10).min(rem / 2));
        let position = if segments.last().is_some_and(|(_, p)| *p) {
            segments.pop()
        } else {
            None
        };
        let mut edge = w;
        let mut placed: Vec<(u16, &str)> = Vec::new();
        if let Some((text, _)) = &position {
            let seg_w = str_display_width_with_tab(text, tab_size) as u16;
            if seg_w <= rem {
                edge = w - seg_w;
                placed.push((edge, text.as_str()));
            } else if rem > 0 {
                placed.push((col, text.as_str()));
                edge = col;
            }
        }
        for (text, _) in segments.iter().rev() {
            let seg_w = str_display_width_with_tab(text, tab_size) as u16;
            if seg_w == 0 {
                continue;
            }
            let room = right_limit
                .saturating_sub(w.saturating_sub(edge))
                .min(edge.saturating_sub(col));
            if seg_w <= room {
                edge -= seg_w;
                placed.push((edge, text.as_str()));
            }
        }
        for (x, text) in placed.iter().rev() {
            write_clipped_text(grid, row, *x, w - *x, text, theme.statusline);
        }

        let right_w = w.saturating_sub(edge);
        let title_col = col.saturating_add(1).min(w);
        let avail_title = w.saturating_sub(title_col).saturating_sub(right_w);
        if avail_title > 0 {
            write_truncated_text(grid, row, title_col, avail_title, title, theme.statusline);
        }
    }
}

/// Draws the floating picker: a rounded box with the title and count on its top edge, the
/// query line, and the rows around the selection.
fn render_picker(grid: &mut ScreenGrid, picker: &PickerView, ed_rows: u16, theme: &Theme) {
    let w = grid.width();
    if w < 12 || ed_rows < 5 {
        return;
    }
    let width = w.saturating_sub(4).clamp(12, 110);
    let left = (w - width) / 2;
    let item_rows = (picker.items.len() as u16)
        .max(1)
        .min(ed_rows.saturating_sub(3));
    let height = item_rows + 3;
    let top = ed_rows.saturating_sub(height) / 3;
    let inner = width.saturating_sub(2);
    let border = theme.picker_border;
    let corner = |grid: &mut ScreenGrid, row, col, glyph| {
        grid.put_grapheme(row, col, glyph, 1, border);
    };

    // Top edge: `╭ title      3/120 ╮`.
    grid.fill_rect(top, left, width, 1, border);
    corner(grid, top, left, "╭");
    corner(grid, top, left + width - 1, "╮");
    let count = if picker.loading {
        if picker.total == 0 {
            "…".to_owned()
        } else {
            format!("… {}", picker.total)
        }
    } else {
        format!(
            "{}/{}",
            (picker.selected + 1).min(picker.total),
            picker.total
        )
    };
    let count_w = editor_protocol::str_display_width(&count) as u16;
    let count_col = (left + width - 1).saturating_sub(count_w + 1);
    write_truncated_text(grid, top, count_col, count_w, &count, border);
    let title_w = count_col.saturating_sub(left + 2);
    if title_w > 0 {
        write_truncated_text(grid, top, left + 2, title_w, &picker.title, border);
    }

    // Query line.
    let qrow = top + 1;
    grid.fill_rect(qrow, left + 1, inner, 1, theme.picker);
    corner(grid, qrow, left, "│");
    corner(grid, qrow, left + width - 1, "│");
    let prompt = format!("> {}", picker.query);
    write_clipped_text(
        grid,
        qrow,
        left + 2,
        inner.saturating_sub(1),
        &prompt,
        theme.picker,
    );
    let byte_end = picker
        .query
        .floor_char_boundary((picker.cursor_byte as usize).min(picker.query.len()));
    let cursor_col =
        left + 4 + editor_protocol::str_display_width(&picker.query[..byte_end]) as u16;
    grid.cursor_pos = Some((qrow, cursor_col.min(left + width - 2)));
    grid.cursor_shape = CursorShape::Bar;

    // A scrollbar on the right border when the list is longer than the box.
    let scroll = item_rows >= 3 && picker.total > u32::from(item_rows);
    let thumb_len = if scroll {
        ((u64::from(item_rows) * u64::from(item_rows)) / u64::from(picker.total)).max(1) as u16
    } else {
        0
    };
    let thumb_start = if scroll {
        let start =
            (u64::from(picker.offset) * u64::from(item_rows) / u64::from(picker.total)) as u16;
        start.min(item_rows - thumb_len)
    } else {
        0
    };

    // Items, with a marker on the selected one.
    for i in 0..item_rows {
        let right_border = if scroll && i >= thumb_start && i < thumb_start + thumb_len {
            "┃"
        } else {
            "│"
        };
        let row = qrow + 1 + i;
        let Some(item) = picker.items.get(usize::from(i)) else {
            grid.fill_rect(row, left + 1, inner, 1, theme.picker);
            corner(grid, row, left, "│");
            corner(grid, row, left + width - 1, right_border);
            if i == 0 && picker.items.is_empty() {
                let msg = if picker.loading {
                    "loading…"
                } else {
                    "no matches"
                };
                write_truncated_text(
                    grid,
                    row,
                    left + 3,
                    inner.saturating_sub(2),
                    msg,
                    theme.picker_detail,
                );
            }
            continue;
        };
        let selected = picker.offset + u32::from(i) == picker.selected;
        let (style, detail_style) = if selected {
            (theme.picker_selected, theme.picker_selected)
        } else {
            (theme.picker, theme.picker_detail)
        };
        grid.fill_rect(row, left + 1, inner, 1, style);
        corner(grid, row, left, "│");
        corner(grid, row, left + width - 1, right_border);
        if selected {
            grid.put_grapheme(row, left + 1, "▍", 1, style);
        }
        let text_left = left + 3;
        let text_w = inner.saturating_sub(2);
        let detail_w = (editor_protocol::str_display_width(&item.detail) as u16).min(text_w / 2);
        let label_w = text_w.saturating_sub(detail_w).saturating_sub(1);
        write_truncated_text(grid, row, text_left, label_w, &item.label, style);
        if detail_w > 0 {
            write_truncated_text(
                grid,
                row,
                left + width - 1 - detail_w - 1,
                detail_w,
                &item.detail,
                detail_style,
            );
        }
    }

    // Bottom edge.
    let brow = qrow + 1 + item_rows;
    grid.fill_rect(brow, left, width, 1, border);
    corner(grid, brow, left, "╰");
    corner(grid, brow, left + width - 1, "╯");
}

fn write_truncated_text(
    grid: &mut ScreenGrid,
    row: u16,
    start_col: u16,
    max_w: u16,
    text: &str,
    style: CellStyle,
) -> u16 {
    if max_w == 0 {
        return 0;
    }
    if editor_protocol::str_display_width(text) <= u32::from(max_w) {
        return write_clipped_text(grid, row, start_col, max_w, text, style);
    }
    if max_w == 1 {
        grid.put_grapheme(row, start_col, "…", 1, style);
        return 1;
    }
    let dx = write_clipped_text(grid, row, start_col, max_w - 1, text, style);
    grid.put_grapheme(row, start_col + dx, "…", 1, style);
    dx + 1
}

fn write_clipped_text(
    grid: &mut ScreenGrid,
    row: u16,
    start_col: u16,
    max_w: u16,
    text: &str,
    style: CellStyle,
) -> u16 {
    let mut dx: u16 = 0;
    for g in grapheme_clusters(text) {
        let (disp, w) = sanitize_grapheme_for_display(g, u32::from(dx), TAB_WIDTH);
        if w == 0 {
            continue;
        }
        let w16 = u16::from(w);
        if dx + w16 > max_w {
            break;
        }
        grid.put_grapheme(row, start_col + dx, &disp, w, style);
        dx += w16;
    }
    dx
}

/// High-level view client managing handshake, input decoding, keybindings, [`ClientViewState`], and [`AnsiRenderer`].
pub struct TuiClient<S> {
    endpoint: S,
    decoder: InputDecoder,
    initial_size: ViewportSize,
    view_state: Option<ClientViewState>,
    renderer: AnsiRenderer,
    theme: Theme,
    layout: LayoutOptions,
    syntax_colors: bool,
    next_seq: u64,
    pending_full_sync: bool,
    exited: bool,
}

impl<S> TuiClient<S> {
    pub fn new(endpoint: S) -> Self {
        Self {
            endpoint,
            decoder: InputDecoder::new(),
            initial_size: ViewportSize::new(80, 24),
            view_state: None,
            renderer: AnsiRenderer::new(),
            theme: Theme::default(),
            layout: LayoutOptions::default(),
            syntax_colors: true,
            next_seq: 1,
            pending_full_sync: false,
            exited: false,
        }
    }

    pub fn layout(&self) -> LayoutOptions {
        self.layout
    }

    pub fn syntax_colors(&self) -> bool {
        self.syntax_colors
    }

    pub fn view_state(&self) -> Option<&ClientViewState> {
        self.view_state.as_ref()
    }

    pub fn view_id(&self) -> Option<ViewId> {
        self.view_state.as_ref().map(|v| v.view_id)
    }

    pub fn status_error(&self) -> Option<&str> {
        self.view_state
            .as_ref()
            .and_then(|v| v.status_error.as_deref())
    }

    pub fn has_exited(&self) -> bool {
        self.exited
    }

    pub fn theme(&self) -> &Theme {
        &self.theme
    }

    pub fn endpoint_mut(&mut self) -> &mut S {
        &mut self.endpoint
    }

    pub fn renderer_mut(&mut self) -> &mut AnsiRenderer {
        &mut self.renderer
    }
}

impl<S> TuiClient<S>
where
    S: MessageSender<ClientMessage>,
{
    /// Sends `Hello` and `AttachView` to begin a view session.
    pub fn start_session(
        &mut self,
        client_name: &str,
        document: Option<String>,
        size: ViewportSize,
    ) -> Result<()> {
        self.initial_size = size;
        self.exited = false;
        self.pending_full_sync = false;
        self.endpoint.send(&ClientMessage::Hello {
            protocol_version: PROTOCOL_VERSION,
            client_name: client_name.to_owned(),
        })?;
        self.endpoint
            .send(&ClientMessage::AttachView { document, size })?;
        Ok(())
    }

    /// Feeds raw stdin/terminal bytes into [`InputDecoder`] and dispatches all decoded events.
    pub fn on_stdin(&mut self, bytes: &[u8]) -> Result<ClientAction> {
        for item in self.decoder.feed_complete(bytes) {
            if let DecodedInput::Event(ev) = item
                && self.on_input_event(ev)? == ClientAction::Quit
            {
                return Ok(ClientAction::Quit);
            }
        }
        Ok(ClientAction::Continue)
    }

    /// Handles client-level keybindings (`Ctrl+Q`, `Ctrl+S`) or forwards normalized input to the server.
    pub fn on_input_event(&mut self, event: InputEvent) -> Result<ClientAction> {
        if let InputEvent::Key(k) = &event
            && k.modifiers.contains(Modifiers::CTRL)
        {
            if k.code == KeyCode::Char('q') {
                self.exited = true;
                let _ = self.send_detach();
                return Ok(ClientAction::Quit);
            }
            if k.code == KeyCode::Char('s') {
                if self.view_id().is_some() {
                    self.send_save()?;
                }
                return Ok(ClientAction::Continue);
            }
        }

        if self.view_id().is_some() {
            self.send_input(event)?;
        }
        Ok(ClientAction::Continue)
    }

    /// Sends a normalized [`InputEvent`] with a monotonically increasing sequence number.
    pub fn send_input(&mut self, event: InputEvent) -> Result<u64> {
        let view_id = self
            .view_id()
            .ok_or_else(|| anyhow::anyhow!("cannot send input before view is attached"))?;
        let seq = self.next_seq;
        self.next_seq += 1;
        self.endpoint.send(&ClientMessage::Input {
            view_id,
            seq,
            event,
        })?;
        Ok(seq)
    }

    /// Sends a viewport resize notification when a view is attached and forces a clean redraw.
    pub fn on_resize(&mut self, size: ViewportSize) -> Result<()> {
        self.initial_size = size;
        self.renderer.invalidate();
        if let Some(view_id) = self.view_id() {
            self.endpoint
                .send(&ClientMessage::Resize { view_id, size })?;
        }
        Ok(())
    }

    /// Requests the current document be saved to disk.
    pub fn send_save(&mut self) -> Result<()> {
        let view_id = self
            .view_id()
            .ok_or_else(|| anyhow::anyhow!("cannot save before view is attached"))?;
        self.endpoint.send(&ClientMessage::Save { view_id })
    }

    /// Requests a full state resync from the server.
    pub fn send_request_full_sync(&mut self) -> Result<()> {
        let view_id = self
            .view_id()
            .ok_or_else(|| anyhow::anyhow!("cannot request sync before view is attached"))?;
        self.endpoint
            .send(&ClientMessage::RequestFullSync { view_id })
    }

    /// Detaches the view cleanly.
    pub fn send_detach(&mut self) -> Result<()> {
        let Some(view_id) = self.view_id() else {
            return Ok(());
        };
        self.endpoint.send(&ClientMessage::DetachView { view_id })
    }

    /// Applies one incoming [`ServerMessage`], recovering from incremental desyncs via
    /// `RequestFullSync` and showing in-session server errors on the statusline.
    pub fn on_server(
        &mut self,
        msg: ServerMessage,
        force_full_render: bool,
        out: &mut impl Write,
    ) -> Result<ClientAction> {
        match msg {
            ServerMessage::Welcome { protocol_version } => {
                if protocol_version != PROTOCOL_VERSION {
                    bail!("server protocol version mismatch: {protocol_version}");
                }
                Ok(ClientAction::Continue)
            }
            ServerMessage::ClientConfig(cfg) => {
                self.theme = Theme::from_wire(&cfg.theme);
                self.layout = cfg.layout;
                self.syntax_colors = cfg.syntax_colors;
                if let Some(state) = self.view_state.as_mut() {
                    state.layout = self.layout;
                    state.syntax_colors = self.syntax_colors;
                    let grid = state.render_grid(&self.theme);
                    self.renderer.render_frame(&grid, force_full_render, out)?;
                    return Ok(ClientAction::Rendered);
                }
                Ok(ClientAction::Continue)
            }
            ServerMessage::ViewAttached {
                view_id,
                document_id,
            } => {
                let default_size = self
                    .view_state
                    .as_ref()
                    .map_or(self.initial_size, |v| v.viewport.size);
                let mut state = ClientViewState::empty(view_id, document_id, default_size);
                state.layout = self.layout;
                state.syntax_colors = self.syntax_colors;
                self.view_state = Some(state);
                self.pending_full_sync = false;
                Ok(ClientAction::Continue)
            }
            ServerMessage::ViewDetached { .. } => {
                self.exited = true;
                Ok(ClientAction::Quit)
            }
            ServerMessage::ViewUpdate(diff) => {
                let is_full = diff.is_full;
                let vid = diff.view_id;
                let state = self.view_state.get_or_insert_with(|| {
                    let mut s =
                        ClientViewState::empty(diff.view_id, diff.document_id, diff.viewport.size);
                    s.layout = self.layout;
                    s.syntax_colors = self.syntax_colors;
                    s
                });

                if !is_full && self.pending_full_sync {
                    return Ok(ClientAction::Continue);
                }

                if let Err(err) = state.apply_diff(*diff) {
                    if is_full {
                        return Err(err);
                    }
                    self.pending_full_sync = true;
                    self.endpoint
                        .send(&ClientMessage::RequestFullSync { view_id: vid })?;
                    return Ok(ClientAction::Continue);
                }

                self.pending_full_sync = false;
                let grid = state.render_grid(&self.theme);
                self.renderer.render_frame(&grid, force_full_render, out)?;
                Ok(ClientAction::Rendered)
            }
            ServerMessage::Saved { .. } => {
                if let Some(state) = self.view_state.as_mut()
                    && state.status_error.take().is_some()
                {
                    let grid = state.render_grid(&self.theme);
                    self.renderer.render_frame(&grid, force_full_render, out)?;
                    return Ok(ClientAction::Rendered);
                }
                Ok(ClientAction::Continue)
            }
            ServerMessage::ShutdownAck => {
                self.exited = true;
                Ok(ClientAction::Quit)
            }
            ServerMessage::Error { message, .. } => {
                if let Some(state) = self.view_state.as_mut() {
                    state.status_error = Some(message);
                    let grid = state.render_grid(&self.theme);
                    self.renderer.render_frame(&grid, force_full_render, out)?;
                    Ok(ClientAction::Rendered)
                } else {
                    bail!("server error: {message}");
                }
            }
            // The terminal client asks no queries, subscribes to nothing and sends no plugin
            // requests; everything it shows arrives in view diffs.
            ServerMessage::QueryResult { .. }
            | ServerMessage::QueryError { .. }
            | ServerMessage::Event(_)
            | ServerMessage::LspResponse { .. }
            | ServerMessage::EditsApplied { .. } => Ok(ClientAction::Continue),
        }
    }
}

impl<E> TuiClient<E>
where
    E: MessageSender<ClientMessage> + MessageReceiver<ServerMessage>,
{
    /// Reads one message from `endpoint`, applies it, and returns the resulting [`ClientAction`];
    /// returns `Ok(None)` on EOF.
    pub fn recv_once(
        &mut self,
        force_full_render: bool,
        out: &mut impl Write,
    ) -> Result<Option<ClientAction>> {
        let Some(msg) = self.endpoint.recv()? else {
            return Ok(None);
        };
        let action = self.on_server(msg, force_full_render, out)?;
        Ok(Some(action))
    }

    /// Reads messages until at least one frame has been rendered (or EOF / quit occurs).
    pub fn recv_until_rendered(&mut self, out: &mut impl Write) -> Result<ClientAction> {
        loop {
            match self.recv_once(false, out)? {
                None | Some(ClientAction::Quit) => return Ok(ClientAction::Quit),
                Some(ClientAction::Rendered) => return Ok(ClientAction::Rendered),
                Some(ClientAction::Continue) => continue,
            }
        }
    }
}

impl TuiClient<MemoryEndpoint> {
    /// Drains all currently queued server messages and renders each update to `out`.
    pub fn drain_and_render(
        &mut self,
        force_full_render: bool,
        out: &mut impl Write,
    ) -> Result<usize> {
        let mut updates = 0usize;
        while self.endpoint.has_pending() {
            if let Some(ClientAction::Rendered) = self.recv_once(force_full_render, out)? {
                updates += 1;
            }
        }
        Ok(updates)
    }
}
