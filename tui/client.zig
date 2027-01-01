//! The view client: keeps the view state the server sends as diffs, lays it out on a
//! `ScreenGrid`, and drives the protocol. Port of `crates/editor_tui/src/client.rs`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const protocol = @import("../protocol/root.zig");
const view = protocol.view;
const layout = protocol.layout;
const width = protocol.width;
const clone = protocol.clone;
const grapheme = @import("../unicode/grapheme.zig");
const input = protocol.input;
const InputEvent = input.InputEvent;
const ClientMessage = protocol.ClientMessage;
const ServerMessage = protocol.ServerMessage;
const TextPoint = view.TextPoint;
const ViewSelection = view.ViewSelection;
const grid_mod = @import("grid.zig");
const ScreenGrid = grid_mod.ScreenGrid;
const style_mod = @import("style.zig");
const CellStyle = style_mod.CellStyle;
const Theme = style_mod.Theme;
const AnsiRenderer = @import("renderer.zig").AnsiRenderer;
const InputDecoder = @import("input_decoder.zig").InputDecoder;
const DecodedInput = @import("input_decoder.zig").DecodedInput;
const appearance = @import("appearance.zig");

const StatusSegment = struct { start: usize, end: usize, style: CellStyle };

/// Lays `top` over a cell's style (`ScreenGrid.restyle`).
const OverStyle = struct {
    top: CellStyle,
    pub fn apply(o: OverStyle, st: CellStyle) CellStyle {
        return Theme.over(st, o.top);
    }
};
const PlacedSegment = struct { x: u16, seg: StatusSegment };
const over = Theme.over;

/// What the caller should do after the client handled input or a server message.
pub const Action = enum { @"continue", rendered, quit, reconnect };

/// Where the server sent the client (`ServerMessage.reconnect`), owned.
pub const Reconnect = struct {
    command: []const []const u8,
    document: ?[]const u8,

    pub fn deinit(r: *Reconnect, gpa: Allocator) void {
        for (r.command) |a| gpa.free(a);
        gpa.free(r.command);
        if (r.document) |d| gpa.free(d);
        r.* = undefined;
    }
};

pub const DiffError = error{ RevisionDesync, SpliceOutOfBounds } || Allocator.Error;

/// The parts of a view that every diff replaces whole.
const Overlay = struct {
    selections: []const ViewSelection = &.{},
    prompt: ?view.PromptView = null,
    status_message: ?[]const u8 = null,
    picker: ?view.PickerView = null,
    popup: ?view.PopupView = null,
    completion: ?view.CompletionView = null,
    key_hints: ?view.KeyHintsView = null,
    tabs: []const view.TabView = &.{},
    breadcrumb: ?[]const u8 = null,
    indicators: []const view.StatusIndicator = &.{},
    mode_label: ?[]const u8 = null,
    section: ?view.LineRange = null,
};

/// A short string copied inline, so `Display` copies by value.
pub const Mark = struct {
    buf: [32]u8 = @splat(0),
    len: u8 = 0,

    pub fn of(s: ?[]const u8) Mark {
        const src = s orelse return .{};
        var m: Mark = .{};
        // At a character boundary: the server sends at most 32 bytes.
        const n = floorCharBoundary(src, @intCast(@min(src.len, m.buf.len)));
        @memcpy(m.buf[0..n], src[0..n]);
        m.len = @intCast(n);
        return m;
    }

    pub fn slice(m: *const Mark) []const u8 {
        return m.buf[0..m.len];
    }

    /// The mark's first cluster and its width, for one cell of whitespace; null when unset.
    fn cell(m: *const Mark) ?struct { text: []const u8, width: u8 } {
        var it = grapheme.iterate(m.slice());
        const g = it.next() orelse return null;
        const d = width.sanitize(g, 0, 1);
        if (d.width != 1) return null;
        return .{ .text = d.text, .width = 1 };
    }
};

/// `view.DisplaySpec` as the client keeps it.
pub const Display = struct {
    wrap_indicator: Mark = .{},
    whitespace_tab: Mark = .{},
    whitespace_space: Mark = .{},
    whitespace_trailing: Mark = .{},
    whitespace_eol: Mark = .{},
    mouse: bool = false,

    pub fn fromSpec(spec: ?view.DisplaySpec) Display {
        const d = spec orelse return .{};
        return .{
            .wrap_indicator = .of(d.wrap_indicator),
            .whitespace_tab = .of(d.whitespace_tab),
            .whitespace_space = .of(d.whitespace_space),
            .whitespace_trailing = .of(d.whitespace_trailing),
            .whitespace_eol = .of(d.whitespace_eol),
            .mouse = d.mouse orelse false,
        };
    }

    /// Columns the wrap indicator takes, as the server counts them.
    fn wrapIndent(d: *const Display) u16 {
        return @intCast(@min(width.strWidth(d.wrap_indicator.slice(), 1), std.math.maxInt(u16)));
    }
};

/// Turns on the terminal's mouse reports: clicks and drags of any button, in SGR form.
const mouse_on = "\x1b[?1002h\x1b[?1006h";
pub const mouse_off = "\x1b[?1006l\x1b[?1002l";

/// Shown in the statusline of a debug build until the first input event.
pub const debug_build_notice = "! You're running a debug build. Performance will be degraded.";

/// The view as the client knows it from the diffs so far. Owns everything it holds.
pub const ClientViewState = struct {
    gpa: Allocator,
    view_id: view.ViewId,
    document_id: view.DocumentId,
    revision: u64 = 0,
    ack_seq: u64 = 0,
    viewport: view.ViewportState,
    mode: input.Mode = .normal,
    dirty: bool = false,
    title: []const u8 = "",
    visible_lines: std.ArrayList(view.VisibleLine) = .empty,
    overlay: Overlay = .{},
    /// A transient client-side notice shown in the statusline until the first input.
    notice: ?[]const u8 = null,
    layout: layout.LayoutOptions = .default,
    /// Draw the picker or popup alone, filling the terminal.
    float: bool = false,
    display: Display = .{},
    /// The document's rulers (`viewport.rulers` points into the diff, so it is copied here).
    rulers: [8]u16 = @splat(0),
    rulers_len: u8 = 0,
    syntax_colors: bool = true,
    /// The last error the server reported, until the next diff or save.
    status_error: ?[]const u8 = null,
    read_only: bool = false,
    diagnostics: ?view.DiagnosticCounts = null,
    ctrl_s_is_key: bool = false,

    pub fn initEmpty(gpa: Allocator, view_id: view.ViewId, document_id: view.DocumentId, size: view.ViewportSize) ClientViewState {
        return .{
            .gpa = gpa,
            .view_id = view_id,
            .document_id = document_id,
            .viewport = .{ .top_line = 0, .sub_line_row_offset = 0, .total_lines = 1, .size = size },
        };
    }

    pub fn deinit(s: *ClientViewState) void {
        s.gpa.free(s.title);
        s.freeLines(s.visible_lines.items);
        s.visible_lines.deinit(s.gpa);
        clone.free(Overlay, s.gpa, s.overlay);
        s.setStatusError(null) catch unreachable;
        s.* = undefined;
    }

    /// Frees the contents of `lines`, which belong to `visible_lines`.
    fn freeLines(s: *ClientViewState, lines: []const view.VisibleLine) void {
        for (lines) |line| clone.free(view.VisibleLine, s.gpa, line);
    }

    pub fn setStatusError(s: *ClientViewState, message: ?[]const u8) Allocator.Error!void {
        const copy = if (message) |m| try s.gpa.dupe(u8, m) else null;
        if (s.status_error) |old| s.gpa.free(old);
        s.status_error = copy;
    }

    /// Applies a diff, full or incremental. On an error other than running out of memory the
    /// state is unchanged.
    pub fn applyDiff(s: *ClientViewState, diff: view.ViewDiff) DiffError!void {
        if (!diff.is_full and diff.revision != s.revision + 1) return error.RevisionDesync;

        // Check every splice against the line count it will see before changing anything.
        var len: usize = if (diff.is_full) 0 else s.visible_lines.items.len;
        var max_len = len;
        for (diff.line_ops) |op| {
            const sp = op.splice;
            if (@as(usize, sp.index) + sp.delete_count > len) return error.SpliceOutOfBounds;
            len = len - sp.delete_count + sp.insert.len;
            max_len = @max(max_len, len);
        }

        // Copy everything the diff brings, then commit without failing.
        const inserts = try s.gpa.alloc([]const view.VisibleLine, diff.line_ops.len);
        defer s.gpa.free(inserts);
        var copied: usize = 0;
        errdefer for (inserts[0..copied]) |ins| clone.free([]const view.VisibleLine, s.gpa, ins);
        for (diff.line_ops, inserts) |op, *ins| {
            ins.* = try clone.clone([]const view.VisibleLine, s.gpa, op.splice.insert);
            copied += 1;
        }
        const overlay = try clone.clone(Overlay, s.gpa, .{
            .selections = diff.selections,
            .prompt = diff.prompt,
            .status_message = diff.status_message,
            .picker = diff.picker,
            .popup = diff.popup,
            .completion = diff.completion,
            .key_hints = diff.key_hints,
            .tabs = diff.tabs,
            .breadcrumb = diff.breadcrumb,
            .indicators = diff.indicators,
            .mode_label = diff.mode_label,
            .section = diff.section,
        });
        errdefer clone.free(Overlay, s.gpa, overlay);
        const title = if (diff.title) |t| try s.gpa.dupe(u8, t) else null;
        errdefer if (title) |t| s.gpa.free(t);
        try s.visible_lines.ensureTotalCapacity(s.gpa, max_len);

        if (diff.is_full) {
            s.freeLines(s.visible_lines.items);
            s.visible_lines.clearRetainingCapacity();
        }
        for (diff.line_ops, inserts) |op, ins| {
            const sp = op.splice;
            s.freeLines(s.visible_lines.items[sp.index..][0..sp.delete_count]);
            s.visible_lines.replaceRangeAssumeCapacity(sp.index, sp.delete_count, ins);
            // The lines moved into the list; only their slice is left to free.
            s.gpa.free(ins);
        }
        copied = 0;

        s.view_id = diff.view_id;
        s.document_id = diff.document_id;
        s.revision = diff.revision;
        s.ack_seq = diff.ack_seq;
        s.viewport = diff.viewport;
        s.rulers_len = @intCast(@min(diff.viewport.rulers.len, s.rulers.len));
        @memcpy(s.rulers[0..s.rulers_len], diff.viewport.rulers[0..s.rulers_len]);
        s.viewport.rulers = &.{};
        s.mode = diff.mode;
        s.dirty = diff.dirty;
        if (title) |t| {
            s.gpa.free(s.title);
            s.title = t;
        }
        clone.free(Overlay, s.gpa, s.overlay);
        s.overlay = overlay;
        s.setStatusError(null) catch unreachable;
        s.read_only = diff.read_only;
        s.diagnostics = diff.diagnostics;
        s.ctrl_s_is_key = diff.ctrl_s_is_key orelse false;
    }

    fn primarySelection(s: *const ClientViewState) ?ViewSelection {
        for (s.overlay.selections) |sel| if (sel.is_primary) return sel;
        return null;
    }

    /// Lays out the view on a new grid.
    pub fn renderGrid(s: *const ClientViewState, theme: *const Theme) Allocator.Error!ScreenGrid {
        const w = @max(s.viewport.size.width, 1);
        const h = @max(s.viewport.size.height, 1);
        var grid: ScreenGrid = try .init(s.gpa, w, h);
        errdefer grid.deinit();
        try s.renderGridInto(&grid, theme);
        return grid;
    }

    /// Lays out the view on `grid`, reusing its cells and clearing it first; temporary
    /// layout data lives in one scratch arena released at the end of the frame.
    pub fn renderGridInto(s: *const ClientViewState, grid: *ScreenGrid, theme: *const Theme) Allocator.Error!void {
        const w = @max(s.viewport.size.width, 1);
        const h = @max(s.viewport.size.height, 1);
        try grid.resizeClear(w, h);
        var scratch_state: std.heap.ArenaAllocator = .init(s.gpa);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();
        if (s.float) return s.renderFloat(grid, theme, scratch);

        const number_w = layout.gutterWidthFor(s.viewport.total_lines, w, s.layout.line_numbers);
        const ed_rows = layout.editorRowsForLayout(w, h, s.layout);
        const header_rows = layout.headerRowsFor(w, h, s.layout);
        const area = s.textArea(w);
        const gutter_w = area.left;
        const text_w = area.width;
        const wrap = s.wrapFor(text_w);
        const left = s.leftCol();
        const indicator = s.display.wrap_indicator.slice();
        const ws_tab = s.display.whitespace_tab.cell();
        const ws_space = s.display.whitespace_space.cell();
        const ws_trailing = s.display.whitespace_trailing.cell();
        const ws_eol = s.display.whitespace_eol.cell();

        grid.fillRect(0, 0, w, h, theme.text);
        var header_row: u16 = 0;
        if (header_rows > 0) {
            if (s.layout.tab_bar) {
                try renderTabBar(grid, header_row, s.overlay.tabs, theme);
                header_row += 1;
            }
            if (s.layout.breadcrumb) {
                try renderBreadcrumb(grid, header_row, s.overlay.breadcrumb orelse s.displayTitle(), theme);
                header_row += 1;
            }
        }
        const top_row = header_row;
        const ed_end = top_row +| ed_rows;

        const primary = s.primarySelection();
        const primary_line: ?u32 = if (primary) |p| p.cursor.line else null;
        const highlight_primary = if (primary) |sel|
            s.mode == .select or s.overlay.selections.len > 1 or sel.start.line != sel.end.line or
                s.selectionSpansMultipleCells(sel)
        else
            false;

        const cursorline_on = !theme.cursorline.eql(.{});
        // A section shows even in a theme without a cursorline: its mode acts on it.
        const section_base = over(theme.text, if (cursorline_on) theme.cursorline else theme.selection_secondary);

        const text_end = gutter_w + text_w;
        const framed = gutter_w > number_w;
        const active_cell = s.cellAround(primary_line);

        var screen_row: u16 = top_row;
        for (s.visible_lines.items, 0..) |*line, vis_idx| {
            if (screen_row >= ed_end) break;
            const logical_line = s.viewport.top_line +% @as(u32, @truncate(vis_idx));
            const wrapped = try layout.wrapLineWith(scratch, line.text, wrap);
            defer wrapped.deinit(scratch);
            // Where the line's trailing whitespace starts.
            const trailing_from = std.mem.trimEnd(u8, line.text, " \t").len;
            const skip_rows: usize = if (vis_idx == 0) s.viewport.sub_line_row_offset else 0;
            const line_len: u32 = @truncate(line.text.len);
            const in_section = if (s.overlay.section) |r| logical_line >= r.start and logical_line <= r.end else false;
            // A framed section shows in its frame's color, without the cursorline in it, as
            // its mode acts on whole cells; one without a frame is filled.
            const filled = in_section and !framed;
            const on_cursorline = filled or (cursorline_on and !in_section and primary_line == logical_line);
            // What the line's cells start from: the text, over the cursorline on its line.
            const base = if (filled) section_base else if (on_cursorline) over(theme.cursorline, theme.text) else theme.text;

            const active = if (active_cell) |r| logical_line >= r.start and logical_line <= r.end else false;
            const part: ?view.CellLine.Part = if (line.cell) |c| c.part else null;
            // In a cell the cursorline stops at its frame: the frame and the gutter beside it
            // stay on the text.
            const outer = if (filled or part == null) base else theme.text;
            const edge = over(outer, if (in_section) theme.cell_selected else if (active) theme.gutter_active else theme.gutter);

            for (wrapped.rows, 0..) |row, sub_row| {
                if (sub_row < skip_rows) continue;
                if (screen_row >= ed_end) break;
                if (framed and part == .head) {
                    try drawEdge(grid, screen_row, number_w, w, "╭", "╮", edge);
                    try grid.putGrapheme(screen_row, gutter_w, " ", 1, edge);
                    const used = try writeTruncatedText(grid, screen_row, gutter_w + 1, text_w - 2, line.text, edge);
                    try grid.putGrapheme(screen_row, gutter_w + 1 + used, " ", 1, edge);
                    screen_row += 1;
                    continue;
                }
                if (on_cursorline) {
                    if (framed and part == .body)
                        grid.fillRect(screen_row, number_w + 1, text_end - number_w - 1, 1, base)
                    else
                        grid.fillRect(screen_row, gutter_w, text_w, 1, base);
                }

                // 1. The line number gutter, colored by the line's worst diagnostic.
                if (number_w > 0) {
                    var g_style = over(outer, if (in_section or primary_line == logical_line) theme.gutter_active else theme.gutter);
                    if (line.gutter) |sev| g_style.fg = theme.diagnostic(sev).fg;
                    if (sub_row == 0 and (part == null or part == .body)) {
                        const display_num = if (s.layout.relative_line_numbers and primary_line != null and primary_line.? != logical_line)
                            @max(logical_line, primary_line.?) - @min(logical_line, primary_line.?)
                        else if (line.cell) |c|
                            c.number
                        else
                            logical_line +% 1;
                        var buf: [32]u8 = undefined;
                        const label = std.fmt.bufPrint(&buf, "{d: >[1]} ", .{ display_num, number_w - 1 }) catch unreachable;
                        _ = try writeClippedText(grid, screen_row, 0, number_w, label, g_style);
                    } else {
                        grid.fillRect(screen_row, 0, number_w, 1, g_style);
                    }
                }
                if (framed and part == .body) {
                    try grid.putGrapheme(screen_row, number_w, "│", 1, edge);
                    try grid.putGrapheme(screen_row, w - 1, "│", 1, edge);
                }

                // 2. The wrap indicator at the start of a continuation row.
                if (sub_row > 0 and wrap.indent > 0 and indicator.len > 0) {
                    _ = try writeClippedText(grid, screen_row, gutter_w, wrap.indent, indicator, over(base, theme.wrap_indicator));
                }

                // 3. Text, colored by syntax spans, diagnostics and selections, from the
                // view's left edge when lines do not wrap.
                for (row.cells) |cell| {
                    if (cell.col < left or @as(u32, cell.col) + cell.width > left + text_w) continue;
                    const col = gutter_w + @as(u16, @intCast(cell.col - left));
                    const st = s.cellStyleAt(logical_line, cell.byte_start, cell.byte_end, line, base, highlight_primary, theme);
                    const ch = line.text[cell.byte_start];
                    const mark = if (cell.byte_end - cell.byte_start != 1)
                        null
                    else if (ch == '\t')
                        (if (cell.byte_start >= trailing_from) ws_trailing orelse ws_tab else ws_tab)
                    else if (ch == ' ')
                        (if (cell.byte_start >= trailing_from) ws_trailing orelse ws_space else ws_space)
                    else
                        null;
                    if (mark) |m| {
                        const ws_st = over(st, theme.whitespace);
                        try grid.putGrapheme(screen_row, col, m.text, 1, ws_st);
                        if (cell.width > 1) grid.fillRect(screen_row, col + 1, cell.width - 1, 1, ws_st);
                    } else try putDisplay(grid, screen_row, col, cell.display, cell.width, st);
                }

                // 4. A selection or secondary cursor at the end of the line, or the end-of-line
                // mark, then the line's diagnostic after it.
                if (row.has_eol_slot and row.eol_col >= left) {
                    const eol_col = gutter_w +| @as(u16, @intCast(@min(row.eol_col - left, std.math.maxInt(u16))));
                    if (eol_col < text_end and row.eol_col - left < text_w) {
                        const st = s.selectionStyle(base, .{ .line = logical_line, .column_byte = line_len }, highlight_primary, theme);
                        if (ws_eol) |m| {
                            try grid.putGrapheme(screen_row, eol_col, m.text, 1, over(st, theme.whitespace));
                        } else if (!st.eql(base)) try grid.putGrapheme(screen_row, eol_col, " ", 1, st);
                    }
                    if (theme.diagnostic_text) if (line.diagnostic) |d| {
                        const dst = over(base, theme.diagnosticText(d.severity));
                        if (dst.bg != .default) {
                            const at = eol_col +| 2;
                            if (at +| 4 < text_end) {
                                _ = try writeClippedText(grid, screen_row, at, 1, " ", dst);
                                const tw = try writeTruncatedText(grid, screen_row, at + 1, text_end -| at -| 2, d.message, dst);
                                if (at + 1 + tw < text_end) try grid.putGrapheme(screen_row, at + 1 + tw, " ", 1, dst);
                            }
                        } else {
                            const at = eol_col +| 3;
                            if (at +| 4 < text_end) _ = try writeTruncatedText(grid, screen_row, at, text_end - at, d.message, dst);
                        }
                    };
                }

                // 5. The terminal cursor, at the primary selection's cursor.
                if (primary) |p| if (p.cursor.line == logical_line) {
                    const pos = layout.byteColToVisualPosWith(line.text, p.cursor.column_byte, wrap);
                    if (pos.row == sub_row and pos.col >= left) grid.cursor_pos = .{ .row = screen_row, .col = @intCast(@min(gutter_w + (pos.col - left), w - 1)) };
                };

                screen_row += 1;
            }

            // The line's block: rows that are shown but are not part of the text.
            for (line.below, wrapped.rows.len..) |block, sub_row| {
                if (sub_row < skip_rows) continue;
                if (screen_row >= ed_end) break;
                const under = if (filled) base else theme.text;
                if (block.image) |img| {
                    // Left blank: the client draws the image over it after the frame.
                    if (filled) grid.fillRect(screen_row, 0, w, 1, under);
                    try grid.images.append(grid.gpa, .{
                        .row = screen_row,
                        .col = gutter_w,
                        .cols = @min(img.cols, text_w),
                        .id = img.id,
                        .image_row = img.row,
                        .rows = img.rows,
                        .style = under,
                    });
                    screen_row += 1;
                    continue;
                }
                if (block.style == .frame) {
                    if (filled) grid.fillRect(screen_row, 0, w, 1, under);
                    if (framed) try drawEdge(grid, screen_row, number_w, w, "╰", "╯", edge);
                    screen_row += 1;
                    continue;
                }
                const st = switch (block.style) {
                    .normal, .frame => under,
                    .muted => over(under, theme.comment),
                    .@"error" => over(under, .{ .fg = theme.diagnostic(.@"error").fg }),
                };
                if (filled) grid.fillRect(screen_row, 0, w, 1, under);
                _ = try writeTruncatedText(grid, screen_row, gutter_w, text_w, block.text, st);
                screen_row += 1;
            }
        }

        // Rows past the end of the document.
        const tilde_st = over(theme.text, theme.eof_tilde);
        while (screen_row < ed_end) : (screen_row += 1) {
            try grid.putGrapheme(screen_row, 0, "~", 1, tilde_st);
        }

        // Rulers, over the text area's rows.
        for (s.rulers[0..s.rulers_len]) |ruler| {
            if (ruler == 0 or ruler - 1 < left) continue;
            const x = ruler - 1 - left;
            if (x >= text_w) continue;
            var r = top_row;
            rows: while (r < ed_end) : (r += 1) {
                // An image covers its rows.
                for (grid.images.items) |img| if (img.row == r) continue :rows;
                grid.restyle(r, gutter_w + @as(u16, @intCast(x)), OverStyle{ .top = theme.ruler });
            }
        }

        grid.cursor_shape = if (s.mode == .insert) .bar else .block;

        // The bottom row: the mode, then the file, a message or a prompt (`:`, `/`, `?`,
        // `select:`), and the status on the right. A prompt shows even without a
        // statusline, on the editor's last row.
        const prompt_active = s.overlay.prompt != null and h >= 2;
        if (prompt_active or layout.hasStatuslineFor(h, s.layout.statusline)) {
            const input_col = try s.renderStatusline(grid, scratch, h - 1, primary, theme);
            if (prompt_active) try renderCompletions(grid, s.overlay.prompt.?, input_col, h - 1, theme);
        }

        if (s.overlay.completion) |comp| try s.renderCompletion(grid, comp, top_row, ed_rows, gutter_w, text_w, theme);
        if (s.overlay.popup) |popup| try s.renderPopup(grid, popup, top_row, ed_rows, gutter_w, text_w, theme);
        if (s.overlay.picker) |picker| try renderPicker(grid, picker, ed_rows, theme, s.syntax_colors, top_row, scratch, false);
        if (s.overlay.key_hints) |hints| try renderKeyHints(grid, hints, top_row, ed_rows, theme);
    }

    /// The picker or popup of another view, filling the terminal.
    fn renderFloat(s: *const ClientViewState, grid: *ScreenGrid, theme: *const Theme, scratch: Allocator) Allocator.Error!void {
        const w = grid.width;
        const h = grid.height;
        if (s.overlay.picker) |picker| {
            grid.fillRect(0, 0, w, h, theme.picker);
            return renderPicker(grid, picker, h, theme, s.syntax_colors, 0, scratch, true);
        }
        const popup = s.overlay.popup orelse return;
        grid.fillRect(0, 0, w, h, theme.popup);
        // A margin column each side and at least one for text; a narrower float
        // (`layout.popupFloatSize` on a terminal under three columns) stays empty.
        if (w < 3) return;
        var row: u16 = 0;
        const first = @min(s.viewport.top_line, popup.lines.len);
        for (popup.lines[first..], first..) |line, ix| {
            const spans = popupSpans(popup, ix);
            // Lines that fit keep their indentation; longer ones wrap at words. The server
            // counts the rows the same way (`layout.popupFloatSize`).
            if (layout.floatLineFits(line, w - 2)) {
                if (row >= h) return;
                _ = try writeHighlightedLine(grid, row, 1, w - 2, line, spans, theme.popup, theme, s.syntax_colors);
                row += 1;
                continue;
            }
            var it: WrapIter = .{ .text = line, .max_w = w - 2 };
            while (it.next()) |part| : (row += 1) {
                if (row >= h) return;
                const part_spans = try shiftSpans(scratch, spans, @intCast(part.ptr - line.ptr));
                _ = try writeHighlightedLine(grid, row, 1, w - 2, part, part_spans, theme.popup, theme, s.syntax_colors);
            }
        }
    }

    /// The anchor's visual row (relative to the editor top) and column, when its line is
    /// on screen.
    fn anchorPosition(s: *const ClientViewState, anchor: TextPoint, ed_rows: u16, text_w: u16) ?layout.AnchorCell {
        return layout.anchorCell(s.visible_lines.items, s.viewport.top_line, s.viewport.sub_line_row_offset, s.leftCol(), s.wrapFor(text_w), anchor.line, anchor.column_byte, ed_rows, text_w);
    }

    /// Where the document's text goes on a row `w` wide.
    fn textArea(s: *const ClientViewState, w: u16) layout.TextArea {
        const lines = s.visible_lines.items;
        return layout.textAreaFor(s.viewport.total_lines, w, s.layout.line_numbers, lines.len > 0 and lines[0].cell != null);
    }

    /// The shown lines of the cell that `line` is in.
    fn cellAround(s: *const ClientViewState, line: ?u32) ?view.LineRange {
        const lines = s.visible_lines.items;
        const at = (line orelse return null) -% s.viewport.top_line;
        if (at >= lines.len or lines[at].cell == null) return null;
        var first = at;
        while (first > 0 and lines[first].cell.?.part != .head) first -= 1;
        var last = at;
        while (last + 1 < lines.len and lines[last + 1].cell.?.part == .body) last += 1;
        return .{ .start = s.viewport.top_line + first, .end = s.viewport.top_line + last };
    }

    /// The document's tab size.
    fn tabSize(s: *const ClientViewState) u32 {
        return @max(s.viewport.tab_width orelse s.layout.tab_width, 1);
    }

    /// How the view lays its lines out in `text_w` columns.
    fn wrapFor(s: *const ClientViewState, text_w: u16) layout.Wrap {
        return .of(text_w, s.tabSize(), s.display.wrapIndent(), s.viewport.left_col == null);
    }

    /// Columns scrolled off to the left (when lines do not wrap).
    fn leftCol(s: *const ClientViewState) u32 {
        return s.viewport.left_col orelse 0;
    }

    /// The place in the document drawn at screen cell `(row, col)`: the character there, the
    /// end of the line past its text, or the end of the row's text past a wrapped row. Null
    /// outside the text area or below the document's end.
    pub fn pointAt(s: *const ClientViewState, row: u16, col: u16) ?TextPoint {
        const w = @max(s.viewport.size.width, 1);
        const h = @max(s.viewport.size.height, 1);
        const top_row = layout.headerRowsFor(w, h, s.layout);
        const ed_rows = layout.editorRowsForLayout(w, h, s.layout);
        if (row < top_row or row >= top_row + ed_rows) return null;
        const area = s.textArea(w);
        const gutter_w = area.left;
        const text_w = area.width;
        if (col < gutter_w) return null;
        const x: u32 = @as(u32, col - gutter_w) + s.leftCol();
        const wrap = s.wrapFor(text_w);
        // Rows to go down from the first one shown.
        var want: u32 = @as(u32, row - top_row) + s.viewport.sub_line_row_offset;
        for (s.visible_lines.items, 0..) |line, i| {
            var it = layout.Wrapper.initWrap(line.text, wrap);
            var sub: u32 = 0;
            var last_on_row: ?u32 = null;
            while (it.next()) |e| switch (e) {
                .cell => |c| if (sub == want) {
                    if (x < @as(u32, c.col) + c.width) return .{ .line = s.viewport.top_line + @as(u32, @intCast(i)), .column_byte = c.byte_start };
                    last_on_row = c.byte_start;
                },
                .row => |r| {
                    if (sub == want) {
                        const byte = if (r.has_eol_slot) @as(u32, @intCast(line.text.len)) else last_on_row orelse r.byte_start;
                        return .{ .line = s.viewport.top_line + @as(u32, @intCast(i)), .column_byte = byte };
                    }
                    sub += 1;
                },
            };
            want -= sub;
            // A click on a block row lands on its line's end.
            if (want < line.below.len) return .{ .line = s.viewport.top_line + @as(u32, @intCast(i)), .column_byte = @intCast(line.text.len) };
            want -= @intCast(line.below.len);
        }
        return null;
    }

    /// A hover box under the anchor, or over it when there is no room below, in a thin
    /// border starting at the anchor's column. It never covers the anchor's own row: on a
    /// short view it shrinks to fit one side, and if not even one line fits, it is skipped.
    /// Anchors outside the visible rows are skipped.
    fn renderPopup(s: *const ClientViewState, grid: *ScreenGrid, popup: view.PopupView, top_row: u16, ed_rows: u16, gutter_w: u16, text_w: u16, theme: *const Theme) Allocator.Error!void {
        const w = grid.width;
        if (popup.lines.len == 0 or w < 6 or ed_rows < 4) return;
        var rows: u16 = @min(@as(u16, @truncate(popup.lines.len)), ed_rows -| 3, layout.popup_rows);
        var widest: u16 = 0;
        for (popup.lines) |l| widest = @max(widest, @as(u16, @truncate(width.strWidth(l, width.tab_width))));
        const box_w = @min(widest +| 4, @max(w -| gutter_w, 6), layout.popup_text_width + 4);
        const anchor = s.anchorPosition(popup.anchor, ed_rows, text_w) orelse return;
        const anchor_row = anchor.row;
        const anchor_col = anchor.col;
        // Below the anchor when the whole box fits there, else above it; never over the
        // anchor's own row when either side has room, shrinking the box on very short views.
        const below_room = ed_rows -| (anchor_row + 1);
        var top: u16 = undefined;
        if (rows + 2 <= below_room) {
            top = anchor_row + 1;
        } else if (rows + 2 <= anchor_row) {
            top = anchor_row - (rows + 2);
        } else if (below_room >= anchor_row) {
            rows = below_room -| 2;
            if (rows == 0) return;
            top = anchor_row + 1;
        } else {
            rows = anchor_row -| 2;
            if (rows == 0) return;
            top = anchor_row - (rows + 2);
        }
        const left = @min((gutter_w + anchor_col) -| 2, w -| box_w);
        const st = theme.popup;
        try drawBox(grid, top_row + top, left, box_w, rows + 2, st, over(st, theme.popup_border));
        for (popup.lines[0..rows], 0..) |line, i| {
            const row = top_row + top + 1 + @as(u16, @intCast(i));
            _ = try writeTruncatedHighlighted(grid, row, left + 2, box_w -| 4, line, popupSpans(popup, i), st, theme, s.syntax_colors);
        }
    }

    /// The code completion menu below the cursor: the selected row is filled, labels are
    /// blue, details right-aligned, and the selected entry's documentation sits in a second
    /// pane to the right when there is room.
    fn renderCompletion(s: *const ClientViewState, grid: *ScreenGrid, comp: view.CompletionView, top_row: u16, ed_rows: u16, gutter_w: u16, text_w: u16, theme: *const Theme) Allocator.Error!void {
        const w = grid.width;
        if (comp.items.len == 0 or !layout.completionFits(w, grid.height, s.layout)) return;
        const anchor = s.anchorPosition(comp.anchor, ed_rows, text_w) orelse return;
        const selected: usize = @min(@as(usize, comp.selected), comp.items.len - 1);
        var label_w: u16 = 0;
        var detail_w: u16 = 0;
        for (comp.items) |it| {
            label_w = @max(label_w, @as(u16, @truncate(width.strWidth(it.label, width.tab_width))));
            detail_w = @max(detail_w, @as(u16, @truncate(width.strWidth(it.detail, width.tab_width))));
        }
        const max_comp_w: u16 = @min(w -| 2, 72);
        var comp_w: u16 = @min(label_w +| detail_w +| 5, max_comp_w);
        comp_w = @max(comp_w, @min(@as(u16, 22), max_comp_w));
        const doc_text = comp.items[selected].documentation;
        var show_doc = doc_text.len > 0 and w >= 72;
        var doc_w: u16 = 0;
        var doc_inner: u16 = 0;
        var doc_line_count: u16 = 0;
        if (show_doc) {
            comp_w = @min(comp_w, w -| 3 -| 22);
            comp_w = @max(comp_w, @min(@as(u16, 20), max_comp_w));
            doc_w = @min(@as(u16, 34), w -| comp_w -| 3);
            if (doc_w < 18) {
                show_doc = false;
            } else {
                doc_inner = doc_w -| 4;
                var it: WrapIter = .{ .text = doc_text, .max_w = doc_inner };
                while (it.next() != null) doc_line_count += 1;
                if (doc_line_count == 0) show_doc = false;
            }
        }
        var rows: u16 = @min(@as(u16, @truncate(comp.items.len)), 6);
        const box_h = rows + 2;
        const below_room = ed_rows -| (anchor.row + 1);
        var top: u16 = undefined;
        if (box_h <= below_room) {
            top = anchor.row + 1;
        } else if (box_h <= anchor.row) {
            top = anchor.row - box_h;
        } else if (below_room >= 3) {
            rows = @min(rows, below_room - 2);
            top = anchor.row + 1;
        } else if (anchor.row >= 3) {
            rows = @min(rows, anchor.row - 2);
            top = anchor.row - (rows + 2);
        } else {
            // A tiny editor can leave no room clear of the cursor's row: fit it inside the
            // text area, over that row if needed, so the menu the server keys control is visible.
            rows = @min(rows, ed_rows -| 2);
            top = 0;
        }
        if (rows == 0) return;
        const first: u32 = if (selected >= rows) @intCast(selected + 1 - rows) else 0;

        var left = @min((gutter_w + anchor.col) -| 3, w -| comp_w);
        if (show_doc) {
            const max_left = w -| comp_w -| 1 -| doc_w;
            left = @min(left, max_left);
        }
        const fill = theme.picker;
        const border = over(fill, theme.picker_border);
        const box_top = top_row + top;
        try drawBox(grid, box_top, left, comp_w, rows + 2, fill, border);

        var i: u16 = 0;
        while (i < rows) : (i += 1) {
            const ix = first + i;
            if (ix >= comp.items.len) break;
            const item = comp.items[ix];
            const row = box_top + 1 + i;
            const is_sel = ix == selected;
            const row_st = if (is_sel) over(fill, theme.picker_selected) else fill;
            grid.fillRect(row, left + 1, comp_w -| 2, 1, row_st);
            const inner_w = comp_w -| 4;
            _ = try writeTruncatedText(grid, row, left + 2, inner_w, item.label, over(row_st, theme.picker_match));
            if (detail_w > 0 and item.detail.len > 0) {
                const lw = @min(label_w, inner_w);
                const max_detail = inner_w -| lw -| 1;
                if (max_detail > 0) {
                    const full = @as(u16, @truncate(width.strWidth(item.detail, width.tab_width)));
                    const dw = @min(full, max_detail);
                    const d_left = left + comp_w - 2 - dw;
                    _ = try writeTruncatedText(grid, row, d_left, dw, item.detail, over(row_st, theme.picker_detail));
                }
            }
        }

        if (show_doc) {
            const pop_fill = theme.popup;
            const docs_h = @min(doc_line_count +| 2, rows +| 2);
            if (doc_line_count > 0 and doc_w >= 4) {
                const doc_left = left + comp_w + 1;
                try drawBox(grid, box_top, doc_left, doc_w, docs_h, pop_fill, over(pop_fill, theme.popup_border));
                var it: WrapIter = .{ .text = doc_text, .max_w = doc_inner };
                var line_ix: u16 = 0;
                while (line_ix + 2 < docs_h) : (line_ix += 1) {
                    const line = it.next() orelse break;
                    _ = try writeClippedText(grid, box_top + 1 + line_ix, doc_left + 2, doc_inner, line, pop_fill);
                }
            }
        }
    }

    /// Whether `sel` covers more than one cluster of its line (a one-cluster selection is
    /// just the cursor).
    fn selectionSpansMultipleCells(s: *const ClientViewState, sel: ViewSelection) bool {
        if (sel.start.line < s.viewport.top_line) return true;
        const vis_idx = sel.start.line - s.viewport.top_line;
        if (vis_idx >= s.visible_lines.items.len) return true;
        const text = s.visible_lines.items[vis_idx].text;
        const start = sel.start.column_byte;
        const end = @min(sel.end.column_byte, text.len);
        if (start >= end) return false;
        var it = grapheme.iterate(text[start..end]);
        _ = it.next();
        return it.next() != null;
    }

    /// Applies the selections to `base`, the style at `pos`.
    fn selectionStyle(s: *const ClientViewState, base: CellStyle, pos: TextPoint, highlight_primary: bool, theme: *const Theme) CellStyle {
        var st = base;
        for (s.overlay.selections) |sel| {
            if (sel.is_primary) {
                if (highlight_primary and pos.within(sel.start, sel.end)) st = theme.selection_primary;
            } else {
                if (std.meta.eql(sel.cursor, pos)) return theme.cursor_secondary;
                if (pos.within(sel.start, sel.end)) st = theme.selection_secondary;
            }
        }
        return st;
    }

    /// The style of the cell covering `byte_start..byte_end` of `vl`, starting from `base`.
    fn cellStyleAt(s: *const ClientViewState, line: u32, byte_start: u32, byte_end: u32, vl: *const view.VisibleLine, base: CellStyle, highlight_primary: bool, theme: *const Theme) CellStyle {
        var st = base;
        for (vl.spans) |span| {
            if (span.end_byte > byte_start and span.start_byte < byte_end) {
                if (theme.styleForSpan(span.kind, s.syntax_colors)) |x| st = over(base, x);
            }
        }
        // Marks come most severe last; the last one touching the cell wins.
        for (vl.marks) |mark| {
            const touches = if (mark.start_byte == mark.end_byte)
                byte_start == mark.start_byte
            else
                mark.end_byte > byte_start and mark.start_byte < byte_end;
            if (touches) {
                const d = theme.diagnostic(mark.kind.diagnostic);
                st.fg = d.fg;
                st.attrs = st.attrs.@"union"(d.attrs);
            }
        }
        return s.selectionStyle(st, .{ .line = line, .column_byte = byte_start }, highlight_primary, theme);
    }

    /// The bottom row: the mode, what the left shows (a prompt, an error, a message or the
    /// file) and the right segments, dropped from the left when the row is too narrow.
    /// Returns the column where a prompt's input starts.
    fn renderStatusline(s: *const ClientViewState, grid: *ScreenGrid, scratch: Allocator, row: u16, primary: ?ViewSelection, theme: *const Theme) Allocator.Error!u16 {
        const w = grid.width;
        const bar = theme.statusline;
        grid.fillRect(row, 0, w, 1, bar);
        const tab_size: u32 = @max(s.layout.tab_width, 1);

        var label_buf: [24]u8 = undefined;
        const mode_label, const mode_style = if (s.overlay.mode_label) |name| .{
            std.fmt.bufPrint(&label_buf, " {s} ", .{name}) catch " ... ", theme.statusline_select,
        } else switch (s.mode) {
            .normal => .{ " NOR ", theme.statusline_normal },
            .select => .{ " SEL ", theme.statusline_select },
            .insert => .{ " INS ", theme.statusline_insert },
        };
        const col = @min(try writeClippedText(grid, row, 0, w, mode_label, over(bar, mode_style)) +| 1, w);

        var text: Writer.Allocating = .init(scratch);
        defer text.deinit();
        const tw = &text.writer;
        var segs: std.ArrayList(StatusSegment) = .empty;
        defer segs.deinit(scratch);
        s.appendRight(tw, primary, tab_size, theme, &segs, scratch) catch return error.OutOfMemory;
        const right = text.written();

        // What the left needs. A prompt keeps all of it, pushing the right side out; the
        // file or a message keeps a share of the row.
        const prompt = s.overlay.prompt;
        const left_w: u16 = if (prompt) |p|
            @truncate(width.strWidth(p.prefix, tab_size) + width.strWidth(p.input, tab_size) + 1)
        else if (s.status_error) |err|
            @truncate(width.strWidth(err, tab_size) + "error: ".len)
        else if (s.overlay.status_message) |m|
            @truncate(width.strWidth(m, tab_size))
        else if (s.notice) |notice|
            @truncate(width.strWidth(notice, tab_size) + 2)
        else
            @truncate(width.strWidth(s.displayTitle(), tab_size) + 2);
        const rem = w -| col;
        const right_limit = if (prompt != null) rem -| @min(left_w +| 1, rem) else rem -| @min(@min(left_w, 12), rem / 2);

        // Place the right side from the right edge. The cursor position is kept anyway
        // (except for a prompt), so it survives the narrowest terminal.
        const pos_index: ?usize = if (primary != null and segs.items.len > 0) segs.items.len - 1 else null;
        var edge = w;
        var placed: std.ArrayList(PlacedSegment) = .empty;
        defer placed.deinit(scratch);
        if (pos_index) |pi| if (prompt == null) {
            const seg = segs.items[pi];
            const seg_w: u16 = @truncate(width.strWidth(right[seg.start..seg.end], tab_size));
            if (seg_w <= rem) {
                edge = w - seg_w;
                try placed.append(scratch, .{ .x = edge, .seg = seg });
            } else if (rem > 0) {
                try placed.append(scratch, .{ .x = col, .seg = seg });
                edge = col;
            }
        };
        var i = segs.items.len;
        while (i > 0) {
            i -= 1;
            if (prompt == null and pos_index != null and i == pos_index.?) continue;
            const seg = segs.items[i];
            const seg_w: u16 = @truncate(width.strWidth(right[seg.start..seg.end], tab_size));
            if (seg_w == 0) continue;
            const room = @min(right_limit -| (w - edge), edge -| col);
            if (seg_w <= room) {
                edge -= seg_w;
                try placed.append(scratch, .{ .x = edge, .seg = seg });
            } else break;
        }
        for (placed.items) |p| {
            _ = try writeClippedText(grid, row, p.x, w - p.x, right[p.seg.start..p.seg.end], over(bar, p.seg.style));
        }

        const avail = edge -| col -| @intFromBool(edge < w);
        if (prompt) |p| return s.renderPromptInput(grid, row, col, avail, p, theme);
        if (avail == 0) return col;
        if (s.status_error) |err| {
            text.clearRetainingCapacity();
            tw.print("error: {s}", .{err}) catch return error.OutOfMemory;
            _ = try writeTruncatedText(grid, row, col, avail, text.written(), over(bar, theme.statusline_error));
        } else if (s.overlay.status_message) |m| {
            _ = try writeTruncatedText(grid, row, col, avail, m, bar);
        } else if (s.notice) |notice| {
            _ = try writeTruncatedText(grid, row, col, avail, notice, over(bar, theme.indicator_busy));
        } else {
            // `dir/` dim, the name bold, then the dirty and read-only marks.
            var marks_w: u16 = 0;
            if (s.dirty) marks_w += 2;
            if (s.read_only) marks_w += 5;
            const name_w = avail -| marks_w;
            const title = s.displayTitle();
            const split = pathSplit(title);
            const used = if (split == 0)
                try writeTruncatedText(grid, row, col, name_w, title, over(bar, theme.statusline_title))
            else
                try writePath(grid, row, col, name_w, title, split, over(bar, theme.statusline_path), over(bar, theme.statusline_title), &.{}, bar);
            var x = col + used;
            if (s.dirty and x + 2 <= w) {
                x += try writeClippedText(grid, row, x + 1, 1, "●", over(bar, theme.statusline_dirty)) + 1;
            }
            if (s.read_only and x + 5 <= w) _ = try writeClippedText(grid, row, x + 1, 4, "[RO]", over(bar, theme.statusline_info));
        }
        return col;
    }

    fn displayTitle(s: *const ClientViewState) []const u8 {
        return if (s.title.len == 0) "[scratch]" else s.title;
    }

    /// The prompt's prefix and input in `avail` cells from `col`, scrolled to keep the
    /// cursor in view, with the terminal cursor on it. Returns where the input starts.
    fn renderPromptInput(s: *const ClientViewState, grid: *ScreenGrid, row: u16, col: u16, avail: u16, p: view.PromptView, theme: *const Theme) Allocator.Error!u16 {
        const tab_size: u32 = @max(s.layout.tab_width, 1);
        const bar = theme.statusline;
        const prefix_w = try writeClippedText(grid, row, col, avail, p.prefix, over(bar, theme.prompt));
        const input_col = col + prefix_w;
        const room = avail -| prefix_w;
        const end = floorCharBoundary(p.input, p.cursor_byte);
        const cursor_w: u32 = width.strWidth(p.input[0..end], tab_size);
        // Skip whole clusters from the start until the cursor fits.
        var start: usize = 0;
        var skipped: u32 = 0;
        if (room > 0 and cursor_w + 1 > room) {
            const need = cursor_w + 1 - room;
            var it = grapheme.iterate(p.input);
            while (skipped < need) {
                const g = it.next() orelse break;
                skipped += width.strWidth(g, tab_size);
                start += g.len;
            }
        }
        _ = try writeClippedText(grid, row, input_col, room, p.input[start..], bar);
        grid.cursor_pos = .{ .row = row, .col = @min(input_col +| @as(u16, @truncate(cursor_w -| skipped)), grid.width -| 1) };
        grid.cursor_shape = .bar;
        return input_col;
    }

    /// The right side of the statusline, in display order: indicators, diagnostic counts,
    /// selection count and position. Each part is recorded with its style so the caller can
    /// drop the least important ones on a narrow line.
    fn appendRight(s: *const ClientViewState, tw: *Writer, primary: ?ViewSelection, tab_size: u32, theme: *const Theme, segs: *std.ArrayList(StatusSegment), scratch: Allocator) (Writer.Error || Allocator.Error)!void {
        for (s.overlay.indicators) |ind| {
            const start = tw.buffered().len;
            try tw.print("{s}  ", .{ind.text});
            const st = switch (ind.level) {
                .normal => theme.statusline_info,
                .busy => theme.indicator_busy,
                .@"error" => theme.indicator_error,
            };
            try segs.append(scratch, .{ .start = start, .end = tw.buffered().len, .style = st });
        }
        if (s.diagnostics) |d| {
            const counts = [_]struct { n: u32, sev: protocol.events.Severity }{
                .{ .n = d.errors, .sev = .@"error" },
                .{ .n = d.warnings, .sev = .warning },
                .{ .n = d.info, .sev = .info },
                .{ .n = d.hints, .sev = .hint },
            };
            for (counts) |c| if (c.n > 0) {
                const start = tw.buffered().len;
                try tw.print("● {d}  ", .{c.n});
                try segs.append(scratch, .{ .start = start, .end = tw.buffered().len, .style = .{ .fg = theme.diagnostic(c.sev).fg } });
            };
        }
        if (s.overlay.selections.len > 1) {
            const start = tw.buffered().len;
            try tw.print("{d} sel  ", .{s.overlay.selections.len});
            try segs.append(scratch, .{ .start = start, .end = tw.buffered().len, .style = theme.statusline_info });
        }
        if (primary) |sel| {
            const disp_col: u32 = col: {
                if (sel.cursor.line >= s.viewport.top_line) {
                    const i = sel.cursor.line - s.viewport.top_line;
                    if (i < s.visible_lines.items.len) {
                        const text = s.visible_lines.items[i].text;
                        break :col width.strWidth(text[0..floorCharBoundary(text, sel.cursor.column_byte)], tab_size) +% 1;
                    }
                }
                break :col sel.cursor.column_byte +% 1;
            };
            const start = tw.buffered().len;
            const at = sel.cursor.line -% s.viewport.top_line;
            const cell = if (at < s.visible_lines.items.len) s.visible_lines.items[at].cell else null;
            try tw.print("{d}:{d} ", .{ if (cell) |c| c.number else sel.cursor.line +% 1, disp_col });
            try segs.append(scratch, .{ .start = start, .end = tw.buffered().len, .style = theme.statusline_position });
        }
    }
};

/// The top or bottom of a cell's frame, from column `from` to the last.
fn drawEdge(grid: *ScreenGrid, row: u16, from: u16, w: u16, left: []const u8, right: []const u8, st: CellStyle) Allocator.Error!void {
    try grid.putGrapheme(row, from, left, 1, st);
    for (from + 1..w - 1) |col| try grid.putGrapheme(row, @intCast(col), "─", 1, st);
    try grid.putGrapheme(row, w - 1, right, 1, st);
}

/// Greedy word wrapping for the documentation pane and floats.
const WrapIter = layout.WordWrap;

/// The tab strip at the top: the active tab sits on the editor's background, the others on
/// the bar, each with a close mark and a dirty mark when needed. The active tab is kept in
/// view on narrow terminals.
fn renderTabBar(grid: *ScreenGrid, row: u16, tabs: []const view.TabView, theme: *const Theme) Allocator.Error!void {
    const w = grid.width;
    const bar = theme.tab_bar;
    grid.fillRect(row, 0, w, 1, bar);
    if (tabs.len == 0) return;
    const tabWidth = struct {
        fn f(tab: view.TabView) u16 {
            return @as(u16, @truncate(width.strWidth(tab.title, width.tab_width))) + 4; // " title × "
        }
    }.f;
    var active_ix: usize = 0;
    for (tabs, 0..) |tab, ix| if (tab.active) {
        active_ix = ix;
        break;
    };
    var first: usize = 0;
    while (first < active_ix) : (first += 1) {
        var total: u16 = 1;
        for (tabs[first..]) |tab| total +|= tabWidth(tab);
        if (total <= w) break;
    }
    var x: u16 = 1;
    for (tabs[first..]) |tab| {
        const tw: u16 = @truncate(width.strWidth(tab.title, width.tab_width));
        const seg_w = tw + 4;
        if (x >= w) break;
        const st = if (tab.active) theme.tab_active else theme.tab_inactive;
        grid.fillRect(row, x, @min(seg_w, w - x), 1, st);
        _ = try writeClippedText(grid, row, x + 1, w -| (x + 1), tab.title, st);
        const mark: []const u8 = if (tab.active) (if (tab.dirty) " ● " else " × ") else (if (tab.dirty) " ● " else "   ");
        if (x + 1 + tw < w) _ = try writeClippedText(grid, row, x + 1 + tw, w -| (x + 1 + tw), mark, st);
        x +|= seg_w;
    }
}

/// The path row under the tabs.
fn renderBreadcrumb(grid: *ScreenGrid, row: u16, label: []const u8, theme: *const Theme) Allocator.Error!void {
    const w = grid.width;
    const st = theme.breadcrumb;
    grid.fillRect(row, 0, w, 1, st);
    if (w > 2) _ = try writeTruncatedText(grid, row, 1, w - 2, label, st);
}

/// What the `:` prompt could complete to, in a box standing on the prompt row with its
/// labels under the input.
fn renderCompletions(grid: *ScreenGrid, p: view.PromptView, input_col: u16, prompt_row: u16, theme: *const Theme) Allocator.Error!void {
    const w = grid.width;
    if (p.completions.len == 0 or prompt_row < 3 or w < 12) return;
    const rows: u16 = @min(@as(u16, @truncate(p.completions.len)), 8, prompt_row - 2);
    var label_w: u16 = 0;
    var detail_w: u16 = 0;
    for (p.completions) |it| {
        label_w = @max(label_w, @as(u16, @truncate(width.strWidth(it.label, width.tab_width))));
        detail_w = @max(detail_w, @as(u16, @truncate(width.strWidth(it.detail, width.tab_width))));
    }
    const box_w = @min(label_w + detail_w + 7, w);
    const left = @min(input_col -| 3, w - box_w);
    const top = prompt_row - rows - 2;
    const st = theme.picker;
    try drawBox(grid, top, left, box_w, rows + 2, st, over(st, theme.picker_border));
    const selected = p.completion_selected;
    const first: u32 = if (selected) |sel| (if (sel >= rows) sel + 1 - rows else 0) else 0;
    var i: u16 = 0;
    while (i < rows) : (i += 1) {
        const ix = first + i;
        if (ix >= p.completions.len) break;
        const item = p.completions[ix];
        const row = top + 1 + i;
        const is_sel = selected != null and selected.? == ix;
        const row_st = if (is_sel) over(st, theme.picker_selected) else st;
        grid.fillRect(row, left + 1, box_w -| 2, 1, row_st);
        if (is_sel) _ = try writeClippedText(grid, row, left + 1, 1, "›", over(row_st, theme.picker_match));
        const lw = try writeTruncatedText(grid, row, left + 3, box_w -| 5, item.label, row_st);
        const dcol = left + 3 + @max(lw, label_w) + 2;
        if (dcol + 1 < left + box_w - 1) _ = try writeTruncatedText(grid, row, dcol, (left + box_w - 1) - dcol - 1, item.detail, over(row_st, theme.picker_detail));
    }
}

/// What the next key can do, in a box in the editor's bottom-right corner titled with the
/// keys typed so far: each key, then what it does. Rows that do not fit are dropped.
fn renderKeyHints(grid: *ScreenGrid, hints: view.KeyHintsView, top_row: u16, ed_rows: u16, theme: *const Theme) Allocator.Error!void {
    const w = grid.width;
    if (hints.hints.len == 0 or ed_rows < 3 or w < 12) return;
    const rows: u16 = @min(@as(u16, @truncate(hints.hints.len)), ed_rows - 2);
    var key_w: u16 = 0;
    var label_w: u16 = 0;
    for (hints.hints) |h| {
        key_w = @max(key_w, @as(u16, @truncate(width.strWidth(h.key, width.tab_width))));
        label_w = @max(label_w, @as(u16, @truncate(width.strWidth(h.label, width.tab_width))));
    }
    const title_w: u16 = @truncate(width.strWidth(hints.title, width.tab_width));
    const box_w = @min(@max(key_w + label_w + 7, title_w + 6), w);
    const left = w - box_w;
    const top = top_row + ed_rows - (rows + 2);
    const st = theme.popup;
    try drawBox(grid, top, left, box_w, rows + 2, st, over(st, theme.popup_border));
    if (box_w > 6) _ = try writeTruncatedText(grid, top, left + 2, box_w - 4, hints.title, over(st, theme.picker_title));
    for (hints.hints[0..rows], 0..) |h, i| {
        const row = top + 1 + @as(u16, @intCast(i));
        _ = try writeTruncatedText(grid, row, left + 2, box_w -| 4, h.key, over(st, theme.picker_match));
        const lcol = left + 2 + key_w + 2;
        if (lcol + 1 < left + box_w - 1) _ = try writeTruncatedText(grid, row, lcol, (left + box_w - 1) - lcol - 1, h.label, st);
    }
}

/// A `box_w × box_h` box at `(top, left)`: its inside filled with `fill`, its thin rounded
/// border in `border`.
fn drawBox(grid: *ScreenGrid, top: u16, left: u16, box_w: u16, box_h: u16, fill: CellStyle, border: CellStyle) Allocator.Error!void {
    if (box_w < 2 or box_h < 2) return;
    grid.fillRect(top, left, box_w, box_h, fill);
    const right = left + box_w - 1;
    const bottom = top + box_h - 1;
    var x = left + 1;
    while (x < right) : (x += 1) {
        try grid.putGrapheme(top, x, "─", 1, border);
        try grid.putGrapheme(bottom, x, "─", 1, border);
    }
    var y = top + 1;
    while (y < bottom) : (y += 1) {
        try grid.putGrapheme(y, left, "│", 1, border);
        try grid.putGrapheme(y, right, "│", 1, border);
    }
    try grid.putGrapheme(top, left, "╭", 1, border);
    try grid.putGrapheme(top, right, "╮", 1, border);
    try grid.putGrapheme(bottom, left, "╰", 1, border);
    try grid.putGrapheme(bottom, right, "╯", 1, border);
}

/// Where the file name starts in a path-like label: after the last `/` before the first
/// `:` or space (so `dir/a.zig:12: x/y` splits at `dir/`). 0 when there is no directory.
fn pathSplit(label: []const u8) usize {
    const stop = std.mem.indexOfAny(u8, label, ": ") orelse label.len;
    const slash = std.mem.lastIndexOfScalar(u8, label[0..stop], '/') orelse return 0;
    return slash + 1;
}

/// The bytes of `label` that the query's terms match, for highlighting: each term as a
/// substring (preferring one in the file name), else as a subsequence, ignoring ASCII
/// case. Set bits in `out`, one per byte of `label` (up to its length).
fn matchQuery(label: []const u8, query: []const u8, name_start: usize, out: *std.DynamicBitSetUnmanaged) void {
    var terms = std.mem.tokenizeScalar(u8, query, ' ');
    while (terms.next()) |term| {
        if (findIgnoreCase(label, term, name_start) orelse findIgnoreCase(label, term, 0)) |at| {
            out.setRangeValue(.{ .start = at, .end = at + term.len }, true);
            continue;
        }
        // A subsequence, from the left.
        var i: usize = 0;
        var marks: [64]usize = undefined;
        var n: usize = 0;
        for (term) |q| {
            while (i < label.len and std.ascii.toLower(label[i]) != std.ascii.toLower(q)) i += 1;
            if (i == label.len or n == marks.len) break;
            marks[n] = i;
            n += 1;
            i += 1;
        } else for (marks[0..n]) |m| out.set(m);
    }
}

fn findIgnoreCase(hay: []const u8, needle: []const u8, from: usize) ?usize {
    if (needle.len == 0 or from > hay.len) return null;
    return std.ascii.findIgnoreCasePos(hay, from, needle);
}

/// Writes a path-like `label` in at most `max_w` cells: its directory part (`label[0..split]`)
/// in `dir_st`, the rest in `name_st`, and the bytes set in `matched` in `match_st` laid
/// over them. Too long, it loses clusters from the left behind a `…`. Returns the cells used.
fn writePath(grid: *ScreenGrid, row: u16, col: u16, max_w: u16, label: []const u8, split: usize, dir_st: CellStyle, name_st: CellStyle, matched: []const bool, match_st: CellStyle) Allocator.Error!u16 {
    if (max_w == 0) return 0;
    const total: u32 = width.strWidth(label, width.tab_width);
    var dx: u16 = 0;
    var skip: u32 = 0;
    if (total > max_w) {
        try grid.putGrapheme(row, col, "…", 1, dir_st);
        dx = 1;
        skip = total - (max_w - 1);
    }
    var skipped: u32 = 0;
    var at: usize = 0;
    var it = grapheme.iterate(label);
    while (it.next()) |g| : (at += g.len) {
        const d = width.sanitize(g, dx, width.tab_width);
        if (d.width == 0) continue;
        if (skipped < skip) {
            skipped += d.width;
            continue;
        }
        if (dx + d.width > max_w) break;
        var st = if (at < split) dir_st else name_st;
        if (at < matched.len and matched[at]) st = over(st, match_st);
        try putDisplay(grid, row, col + dx, d.text, d.width, st);
        dx += d.width;
    }
    return dx;
}

/// The floating picker: a thin box with the title and count on its top edge, the query
/// line over a rule, and the rows around the selection, their matches highlighted. On a
/// wide enough screen, what the selected item points at shows on the right. The box takes
/// the whole screen with `fill_screen` (a picker in a window of its own).
fn renderPicker(grid: *ScreenGrid, picker: view.PickerView, ed_rows: u16, theme: *const Theme, syntax_colors: bool, top_row: u16, scratch: Allocator, fill_screen: bool) Allocator.Error!void {
    const w = grid.width;
    if (w < 12 or ed_rows < 5) return;
    const preview = if (w >= 70) picker.preview else null;
    const box_w = if (fill_screen) w else std.math.clamp(w -| 4, 12, @as(u16, if (preview != null) 160 else 100));
    const left = (w - box_w) / 2;
    // The rows the server reserves for the list, so the box keeps its shape as the query
    // filters, down to no match at all.
    const list_rows: u32 = picker.rows orelse @intCast(picker.items.len);
    const item_rows: u16 = @intCast(@min(@max(list_rows, 1), ed_rows -| 4));
    // A preview keeps the box tall enough to read, whatever the list's length.
    const height = if (fill_screen) ed_rows else if (preview != null) @max(item_rows + 4, @min(ed_rows, layout.picker_preview_rows + 2)) else item_rows + 4;
    const top = top_row + (ed_rows -| height) / 3;
    const bottom = top + height - 1;
    // The list's right edge: the box's, or the rule before the preview.
    const list_right = if (preview != null) left + @max(box_w * 2 / 5, 30) else left + box_w - 1;
    const inner = list_right - left - 1;
    const fill = theme.picker;
    const border = over(fill, theme.picker_border);
    try drawBox(grid, top, left, box_w, height, fill, border);

    // A file icon takes one or two cells, then a space, before the label. The column stays
    // blank on rows without one so labels line up.
    var icon_w: u16 = 0;
    for (picker.items) |item| if (item.icon) |icon| {
        icon_w = @max(icon_w, @as(u16, @truncate(width.strWidth(icon.glyph, width.tab_width))));
    };
    var icon_col_w: u16 = if (icon_w > 0) @min(icon_w, 2) + 1 else 0;
    if (icon_col_w > 0 and (inner -| 4) < icon_col_w + 8) icon_col_w = 0;

    var buf: Writer.Allocating = .init(scratch);
    defer buf.deinit();

    // Top edge: `╭ title ──── 3/120 ╮`.
    if (picker.loading) {
        if (picker.total == 0) {
            buf.writer.writeAll(" … ") catch return error.OutOfMemory;
        } else {
            buf.writer.print(" … {d} ", .{picker.total}) catch return error.OutOfMemory;
        }
    } else {
        buf.writer.print(" {d}/{d} ", .{ @min(picker.selected +% 1, picker.total), picker.total }) catch return error.OutOfMemory;
    }
    const count = buf.written();
    const count_w: u16 = @truncate(width.strWidth(count, width.tab_width));
    const count_col = list_right -| (count_w + 1);
    _ = try writeTruncatedText(grid, top, count_col, count_w, count, over(border, theme.picker_detail));
    const title_w = count_col -| (left + 2);
    if (title_w > 2) {
        try grid.putGrapheme(top, left + 1, " ", 1, border);
        const tw = try writeTruncatedText(grid, top, left + 2, title_w - 2, picker.title, over(fill, theme.picker_title));
        try grid.putGrapheme(top, left + 2 + tw, " ", 1, border);
    }

    // Query line, then the rule under it.
    const qrow = top + 1;
    _ = try writeClippedText(grid, qrow, left + 2, 1, "›", over(fill, theme.prompt));
    _ = try writeClippedText(grid, qrow, left + 4, inner -| 3, picker.query, fill);
    const end = floorCharBoundary(picker.query, picker.cursor_byte);
    const cursor_col = (left + 4) +| @as(u16, @truncate(width.strWidth(picker.query[0..end], width.tab_width)));
    grid.cursor_pos = .{ .row = qrow, .col = @min(cursor_col, list_right - 1) };
    grid.cursor_shape = .bar;
    var sx = left + 1;
    while (sx < list_right) : (sx += 1) try grid.putGrapheme(qrow + 1, sx, "─", 1, border);
    try grid.putGrapheme(qrow + 1, left, "├", 1, border);
    try grid.putGrapheme(qrow + 1, list_right, "┤", 1, border);

    // A scrollbar on the list's right edge when the list is longer than the box.
    const scroll = item_rows >= 3 and picker.total > @as(u32, item_rows);
    var thumb_start: u16 = 0;
    var thumb_len: u16 = 0;
    if (scroll) {
        thumb_len = @intCast(@max((@as(u64, item_rows) * @as(u64, item_rows)) / @as(u64, picker.total), 1));
        thumb_start = @intCast((@as(u64, picker.offset) * @as(u64, item_rows)) / @as(u64, picker.total));
        thumb_start = @min(thumb_start, item_rows - thumb_len);
    }

    // The rule between the list and the preview.
    if (preview != null) {
        var y = top + 1;
        while (y < bottom) : (y += 1) if (y != qrow + 1) try grid.putGrapheme(y, list_right, "│", 1, border);
        try grid.putGrapheme(top, list_right, "┬", 1, border);
        try grid.putGrapheme(bottom, list_right, "┴", 1, border);
    }

    var matched: std.ArrayList(bool) = .empty;
    defer matched.deinit(scratch);
    var bits: std.DynamicBitSetUnmanaged = .{};
    defer bits.deinit(scratch);

    // Items, with a marker on the selected one.
    const first_row = qrow + 2;
    var i: u16 = 0;
    while (i < item_rows) : (i += 1) {
        const row = first_row + i;
        if (scroll and i >= thumb_start and i < thumb_start + thumb_len)
            try grid.putGrapheme(row, list_right, "┃", 1, border);
        if (i >= picker.items.len) {
            if (i == 0 and picker.items.len == 0) {
                const msg = if (picker.loading) "loading…" else "no matches";
                _ = try writeTruncatedText(grid, row, left + 4, inner -| 4, msg, over(fill, theme.picker_detail));
            }
            continue;
        }
        const item = picker.items[i];
        const selected = picker.offset +% i == picker.selected;
        const st = if (selected) over(fill, theme.picker_selected) else fill;
        grid.fillRect(row, left + 1, inner, 1, st);
        if (selected) _ = try writeClippedText(grid, row, left + 2, 1, "›", over(st, theme.picker_match));
        const icon_left = left + 4;
        const text_left = icon_left + icon_col_w;
        const text_w = (inner -| 4) -| icon_col_w;
        if (icon_col_w > 0) if (item.icon) |icon| {
            const icon_style: CellStyle = if (icon.color) |color| over(st, .{ .fg = style_mod.Color.fromWire(color) }) else st;
            _ = try writeClippedText(grid, row, icon_left, icon_col_w -| 1, icon.glyph, icon_style);
        };
        const detail_w = @min(@as(u16, @truncate(width.strWidth(item.detail, width.tab_width))), text_w / 2);
        const label_w = (text_w -| detail_w) -| @intFromBool(detail_w > 0);

        // Which bytes of the label the query matches.
        try bits.resize(scratch, item.label.len, false);
        bits.unsetAll();
        const split = pathSplit(item.label);
        matchQuery(item.label, picker.query, split, &bits);
        try matched.resize(scratch, item.label.len);
        for (matched.items, 0..) |*m, b| m.* = bits.isSet(b);
        _ = try writePath(grid, row, text_left, label_w, item.label, split, over(st, theme.picker_dir), st, matched.items, theme.picker_match);
        if (detail_w > 0) _ = try writeTruncatedText(grid, row, list_right - 1 - detail_w, detail_w, item.detail, over(st, theme.picker_detail));
    }

    if (preview) |pv| try renderPreview(grid, pv, top + 1, list_right + 1, (left + box_w - 1) - (list_right + 1), height - 2, theme, syntax_colors);
}

/// The picker's preview in the `pw × rows` area at `(top, x0)`: line numbers, then the
/// lines, syntax-highlighted and with the one the item points at marked.
fn renderPreview(grid: *ScreenGrid, pv: view.PickerPreview, top: u16, x0: u16, pw: u16, rows: u16, theme: *const Theme, syntax_colors: bool) Allocator.Error!void {
    if (pw < 8) return;
    const fill = theme.picker;
    if (pv.message) |m| {
        _ = try writeTruncatedText(grid, top, x0 + 2, pw -| 3, m, over(fill, theme.picker_detail));
        return;
    }
    // The lines from `skip` on, so that the focus line shows however few rows there are.
    const skip: u32 = if (pv.focus) |f| (if (f >= rows) f + 1 - rows else 0) else 0;
    const lines = pv.lines[@min(skip, pv.lines.len)..];
    const first_line = pv.first_line +| skip;
    const shown: u16 = @min(@as(u16, @truncate(lines.len)), rows);
    var digits: u16 = 1;
    var n = first_line +| shown;
    while (n >= 10) : (n /= 10) digits += 1;
    const num_w = digits + 2;
    const focus_st: CellStyle = .{ .bg = theme.picker_selected.bg };
    var nbuf: [16]u8 = undefined;
    for (lines[0..shown], 0..) |line, k| {
        const row = top + @as(u16, @intCast(k));
        const is_focus = pv.focus != null and pv.focus.? == skip + k;
        const st = if (is_focus) over(fill, focus_st) else fill;
        if (is_focus) grid.fillRect(row, x0, pw, 1, st);
        const num = std.fmt.bufPrint(&nbuf, "{d: >[1]} ", .{ first_line + k + 1, digits + 1 }) catch unreachable;
        _ = try writeClippedText(grid, row, x0, num_w, num, over(st, if (is_focus) theme.gutter_active else theme.gutter));
        const line_index: usize = @as(usize, skip) + k;
        const spans: []const view.SemanticSpan = if (pv.spans.len == pv.lines.len) pv.spans[line_index] else &.{};
        _ = try writeHighlightedLine(grid, row, x0 + num_w, pw -| (num_w + 1), line, spans, over(st, theme.text), theme, syntax_colors);
    }
}

/// Writes the clusters of `line` that fit whole in `max_w` cells, colored by syntax
/// `spans`; returns the cells used.
fn writeHighlightedLine(grid: *ScreenGrid, row: u16, start_col: u16, max_w: u16, line: []const u8, spans: []const view.SemanticSpan, base: CellStyle, theme: *const Theme, syntax_colors: bool) Allocator.Error!u16 {
    var dx: u16 = 0;
    var at: usize = 0;
    var it = grapheme.iterate(line);
    while (it.next()) |g| : (at += g.len) {
        const d = width.sanitize(g, dx, width.tab_width);
        if (d.width == 0) continue;
        if (dx + d.width > max_w) break;
        var st = base;
        const byte_start: u32 = @intCast(at);
        const byte_end: u32 = @intCast(at + g.len);
        for (spans) |span| {
            if (span.end_byte > byte_start and span.start_byte < byte_end) {
                if (theme.styleForSpan(span.kind, syntax_colors)) |x| st = over(base, x);
            }
        }
        try putDisplay(grid, row, start_col + dx, d.text, d.width, st);
        dx += d.width;
    }
    return dx;
}

/// The spans of a popup's line `i`, if it has any.
fn popupSpans(popup: view.PopupView, i: usize) []const view.SemanticSpan {
    return if (popup.spans.len == popup.lines.len) popup.spans[i] else &.{};
}

/// `spans` for the part of a line that starts `offset` bytes into it.
fn shiftSpans(scratch: Allocator, spans: []const view.SemanticSpan, offset: u32) Allocator.Error![]const view.SemanticSpan {
    if (spans.len == 0) return spans;
    const out = try scratch.alloc(view.SemanticSpan, spans.len);
    for (out, spans) |*o, sp| o.* = .{ .start_byte = sp.start_byte -| offset, .end_byte = sp.end_byte -| offset, .kind = sp.kind };
    return out;
}

/// `writeHighlightedLine`, ending in `…` when `line` does not fit in `max_w`.
fn writeTruncatedHighlighted(grid: *ScreenGrid, row: u16, start_col: u16, max_w: u16, line: []const u8, spans: []const view.SemanticSpan, base: CellStyle, theme: *const Theme, syntax_colors: bool) Allocator.Error!u16 {
    if (spans.len == 0) return writeTruncatedText(grid, row, start_col, max_w, line, base);
    if (max_w == 0) return 0;
    if (width.strWidth(line, width.tab_width) <= max_w) return writeHighlightedLine(grid, row, start_col, max_w, line, spans, base, theme, syntax_colors);
    const dx = try writeHighlightedLine(grid, row, start_col, max_w - 1, line, spans, base, theme, syntax_colors);
    try grid.putGrapheme(row, start_col + dx, "…", 1, base);
    return dx + 1;
}

/// `writeClippedText`, ending in `…` when `text` does not fit in `max_w`.
fn writeTruncatedText(grid: *ScreenGrid, row: u16, start_col: u16, max_w: u16, text: []const u8, st: CellStyle) Allocator.Error!u16 {
    if (max_w == 0) return 0;
    if (width.strWidth(text, width.tab_width) <= max_w) return writeClippedText(grid, row, start_col, max_w, text, st);
    if (max_w == 1) {
        try grid.putGrapheme(row, start_col, "…", 1, st);
        return 1;
    }
    const dx = try writeClippedText(grid, row, start_col, max_w - 1, text, st);
    try grid.putGrapheme(row, start_col + dx, "…", 1, st);
    return dx + 1;
}

/// Writes the clusters of `text` that fit whole in `max_w` cells; returns the cells used.
fn writeClippedText(grid: *ScreenGrid, row: u16, start_col: u16, max_w: u16, text: []const u8, st: CellStyle) Allocator.Error!u16 {
    var dx: u16 = 0;
    var it = grapheme.iterate(text);
    while (it.next()) |g| {
        const d = width.sanitize(g, dx, width.tab_width);
        if (d.width == 0) continue;
        if (dx + d.width > max_w) break;
        try putDisplay(grid, row, start_col + dx, d.text, d.width, st);
        dx += d.width;
    }
    return dx;
}

/// Puts a sanitized cluster at `(row, col)`. A tab (spaces wider than a cell) takes one
/// space per cell, so each redraws on its own.
fn putDisplay(grid: *ScreenGrid, row: u16, col: u16, text: []const u8, w: u8, st: CellStyle) Allocator.Error!void {
    if (w > 1 and text.len == w and text[0] == ' ') {
        var k: u16 = 0;
        while (k < w) : (k += 1) try grid.putGrapheme(row, col + k, " ", 1, st);
    } else try grid.putGrapheme(row, col, text, w, st);
}

/// The largest char boundary of `s` at or before `byte` (clamped to its length).
fn floorCharBoundary(s: []const u8, byte: u32) usize {
    var i = @min(byte, s.len);
    while (i > 0 and i < s.len and s[i] & 0xC0 == 0x80) i -= 1;
    return i;
}

/// Keeps the view state and draws it; sends input to the server and applies its replies.
pub const TuiClient = struct {
    gpa: Allocator,
    /// Where messages for the server go, one frame each.
    to_server: *Writer,
    encoder: protocol.codec.Encoder,
    decoder: InputDecoder,
    initial_size: view.ViewportSize = .{ .width = 80, .height = 24 },
    view_state: ?ClientViewState = null,
    renderer: AnsiRenderer,
    /// Reused across frames so each redraw does not allocate a fresh cell grid.
    grid: ?ScreenGrid = null,
    /// A transient client-side statusline notice.
    notice: ?[]const u8 = null,
    /// The theme being drawn: `theme_base`, or the light/dark one selected by `theme_mode`
    /// and the terminal's appearance.
    theme: Theme = .{},
    theme_base: Theme = .{},
    theme_light: ?Theme = null,
    theme_dark: ?Theme = null,
    /// `theme.mode`: null uses one static theme (`theme_base`).
    theme_mode: ?view.ThemeMode = null,
    /// What the terminal reported (or `COLORFGBG` said); null until learned.
    terminal_appearance: ?appearance.Appearance = null,
    /// Ask the terminal for its color scheme before the next frame (or now).
    pending_terminal_query: bool = false,
    /// A color-scheme report changed the theme while reading input; `flush` redraws.
    theme_dirty: bool = false,
    /// Whether the terminal draws images (kitty graphics protocol), as it answered
    /// `terminal.graphics_query`; null until it has.
    graphics: ?bool = null,
    /// The terminal said it draws no images while an image was shown; `flush` takes the
    /// image's columns back and says why.
    graphics_dirty: bool = false,
    layout: layout.LayoutOptions = .default,
    display: Display = .{},
    syntax_colors: bool = true,
    next_seq: u64 = 1,
    /// The last place a drag was sent for, so a drag within one cell sends nothing more.
    last_drag: ?TextPoint = null,
    /// A full sync was requested after a desync; incremental diffs wait for it.
    pending_full_sync: bool = false,
    /// Attach to this existing open document id (`attach_view.document_id`).
    document_id: ?view.DocumentId = null,
    /// Attach next to this view (`attach_view.beside`).
    beside: ?view.ViewId = null,
    /// Attach as the window of this view's picker or popup (`attach_view.float_of`).
    float_of: ?view.ViewId = null,
    /// Attach as the window of this view's image (`attach_view.image_of`): draw it over the
    /// whole terminal, and nothing else.
    image_of: ?view.ViewId = null,
    /// Where the variables the server asks for are looked up; without it none are sent.
    env: ?*const std.process.Environ.Map = null,
    /// What of them is set (names owned, values borrowed from `env`).
    env_vars: std.ArrayList(view.EnvVar) = .empty,
    exited: bool = false,
    /// The message of a server error that ended the session, for the caller to show.
    fatal_message: ?[]const u8 = null,
    /// Set when `onServer` answers `.reconnect`; the caller takes it.
    reconnect_to: ?Reconnect = null,
    /// The picture shown beside the view's text (`ServerMessage.image`).
    image: ?Image = null,
    /// Draw the image again after the next frame (it changed, or the screen was cleared).
    image_dirty: bool = false,
    /// The size of a cell in pixels (width, height), when the terminal says: the image is
    /// fitted to it so that it is not stretched.
    cell_px: ?[2]u16 = null,
    /// The blocks' images the server sent (`ServerMessage.block_image`), by id.
    block_images: std.AutoArrayHashMapUnmanaged(u64, BlockImage) = .empty,
    /// Where they are placed in the terminal now.
    placed: std.ArrayList(Placement) = .empty,

    pub const BlockImage = struct {
        /// Owned.
        png_base64: []u8,
        px: [2]u32,
        /// Sent to the terminal (kitty graphics `a=t`), to be placed by id.
        transmitted: bool = false,
    };

    /// Rows `first` to `first + rows` of a block's image, fitted to `fit` cells, drawn from
    /// screen row `row`.
    const Placement = struct {
        id: u64,
        row: u16,
        col: u16,
        first: u16,
        rows: u16,
        fit: [2]u16,
    };

    pub const Image = struct {
        /// Owned; checked by the server to be a PNG in base64 and nothing else.
        png_base64: []u8,
        width_percent: u8,
        /// Its width and height in pixels, from the PNG header.
        px: [2]u32,
    };

    pub fn init(gpa: Allocator, to_server: *Writer) TuiClient {
        return .{
            .gpa = gpa,
            .to_server = to_server,
            .encoder = .init(gpa),
            .decoder = .init(gpa),
            .renderer = .init(gpa),
        };
    }

    pub fn deinit(c: *TuiClient) void {
        c.encoder.deinit();
        c.decoder.deinit();
        if (c.view_state) |*s| s.deinit();
        c.renderer.deinit();
        if (c.grid) |*g| g.deinit();
        if (c.fatal_message) |m| c.gpa.free(m);
        if (c.reconnect_to) |*r| r.deinit(c.gpa);
        if (c.image) |img| c.gpa.free(img.png_base64);
        for (c.block_images.values()) |img| c.gpa.free(img.png_base64);
        c.block_images.deinit(c.gpa);
        c.placed.deinit(c.gpa);
        for (c.env_vars.items) |v| c.gpa.free(v.name);
        c.env_vars.deinit(c.gpa);
        c.* = undefined;
    }

    pub fn viewId(c: *const TuiClient) ?view.ViewId {
        return if (c.view_state) |s| s.view_id else null;
    }

    fn send(c: *TuiClient, msg: ClientMessage) !void {
        try c.encoder.writeFrame(c.to_server, msg);
    }

    /// Sends `Hello` and `AttachView`.
    pub fn startSession(c: *TuiClient, client_name: []const u8, document: ?[]const u8, size: view.ViewportSize) !void {
        c.initial_size = size;
        c.exited = false;
        c.pending_full_sync = false;
        try c.send(.{ .hello = .{ .protocol_version = protocol.protocol_version, .client_name = client_name } });
        try c.send(.{ .attach_view = .{ .document = document, .size = size, .document_id = c.document_id, .beside = c.beside, .float_of = c.float_of, .image_of = c.image_of } });
    }

    /// Decodes terminal input and handles each event.
    pub fn onStdin(c: *TuiClient, bytes: []const u8) !Action {
        return c.handleDecoded(try c.decoder.feedComplete(bytes));
    }

    /// No more input came in right now: resolves an ambiguous escape prefix.
    pub fn onStdinTimeout(c: *TuiClient) !Action {
        return c.handleDecoded(try c.decoder.flushPendingEscape());
    }

    fn handleDecoded(c: *TuiClient, items: []const DecodedInput) !Action {
        for (items) |item| switch (item) {
            .event => |ev| if (try c.onInputEvent(ev) == .quit) return .quit,
            .ignored_release => {},
            .mouse => |m| try c.onMouse(m),
            .background => |rgb| c.setTerminalAppearance(appearance.fromRgb(rgb)),
            .color_scheme => |a| c.setTerminalAppearance(a),
            .color_scheme_changed => {
                if (c.theme_mode == .system and c.hasThemeVariants()) c.pending_terminal_query = true;
            },
            .graphics_supported => {
                // Late, after the device attributes said no: the image comes back.
                if (c.graphics == false) c.graphics_dirty = c.image != null;
                if (c.graphics != true) try c.sendGraphics(true);
                c.graphics = true;
            },
            // Answered after the graphics query: no answer to that came first.
            .device_attributes => if (c.graphics == null) {
                c.graphics = false;
                c.graphics_dirty = c.image != null;
                try c.sendGraphics(false);
            },
        };
        return .@"continue";
    }

    fn hasThemeVariants(c: *const TuiClient) bool {
        return c.theme_light != null or c.theme_dark != null;
    }

    fn selectTheme(c: *const TuiClient) Theme {
        const mode = c.theme_mode orelse return c.theme_base;
        return switch (mode) {
            .light => c.theme_light orelse c.theme_base,
            .dark => c.theme_dark orelse c.theme_base,
            .system => {
                // Until the terminal answers, prefer the dark theme: most terminals are dark.
                const a = c.terminal_appearance orelse return c.theme_dark orelse c.theme_light orelse c.theme_base;
                return switch (a) {
                    .light => c.theme_light orelse c.theme_base,
                    .dark => c.theme_dark orelse c.theme_base,
                };
            },
        };
    }

    fn setTerminalAppearance(c: *TuiClient, a: appearance.Appearance) void {
        if (c.terminal_appearance) |old| if (old == a) return;
        c.terminal_appearance = a;
        if (c.theme_mode != .system) return;
        const next = c.selectTheme();
        if (!std.meta.eql(next, c.theme)) {
            c.theme = next;
            c.theme_dirty = true;
        }
    }

    /// Writes a pending terminal query and redraws when a color-scheme report changed the
    /// theme while reading stdin. The input loop calls this after terminal input.
    pub fn flush(c: *TuiClient, out: *Writer) !void {
        if (c.pending_terminal_query) {
            c.pending_terminal_query = false;
            try out.writeAll(appearance.query);
            try out.flush();
        }
        if (c.theme_dirty) {
            c.theme_dirty = false;
            if (c.view_state != null) _ = try c.render(true, out);
        }
        if (c.graphics_dirty) {
            c.graphics_dirty = false;
            // The image had its columns: the view gets them back, or gives them again.
            if (c.graphics == true) try c.restoreImage(out) else try c.refuseImage(true, out);
        }
    }

    /// The terminal draws images after all: the image takes its columns back and the
    /// notice that it could not goes.
    fn restoreImage(c: *TuiClient, out: *Writer) !void {
        if (c.notice) |n| if (n.ptr == no_graphics_notice.ptr) {
            c.notice = null;
        };
        // An image's window has no text to give columns back from: it draws the image.
        if (c.image_of != null) return c.drawImage(out);
        c.image_dirty = c.image != null;
        c.renderer.invalidate();
        if (c.viewId()) |view_id| try c.send(.{ .resize = .{ .view_id = view_id, .size = c.viewSize() } });
        if (c.view_state != null) _ = try c.render(false, out);
    }

    pub const no_graphics_notice = "! this terminal cannot show images: it does not support the kitty graphics protocol";

    /// The terminal draws no images: the view gets the whole terminal back, the statusline
    /// says why, and an image's window says it in place of the image.
    fn refuseImage(c: *TuiClient, resize: bool, out: *Writer) !void {
        c.notice = no_graphics_notice;
        if (c.image_of != null) return c.drawImage(out);
        c.image_dirty = false;
        if (resize) {
            c.renderer.invalidate();
            if (c.viewId()) |view_id| try c.send(.{ .resize = .{ .view_id = view_id, .size = c.viewSize() } });
        }
        if (c.view_state != null) _ = try c.render(false, out);
    }

    /// `Ctrl+Q` quits and `Ctrl+S` saves, unless the view wants it; everything else goes to the server.
    pub fn onInputEvent(c: *TuiClient, event: InputEvent) !Action {
        c.notice = null;
        if (event == .key and event.key.modifiers.ctrl and event.key.code == .char) {
            switch (event.key.code.char.cp) {
                'q' => {
                    c.exited = true;
                    c.sendDetach() catch {};
                    return .quit;
                },
                's' => if (c.view_state == null or !c.view_state.?.ctrl_s_is_key) {
                    if (c.viewId() != null and c.float_of == null) try c.sendSave();
                    return .@"continue";
                },
                else => {},
            }
        }
        // An image's window takes no keys but those that close it.
        if (c.image_of != null) {
            const close = event == .key and !event.key.modifiers.ctrl and switch (event.key.code) {
                .escape => true,
                .char => |ch| ch.cp == 'q',
                else => false,
            };
            if (!close) return .@"continue";
            c.exited = true;
            c.sendDetach() catch {};
            return .quit;
        }
        if (c.viewId() != null) _ = try c.sendInput(event);
        return .@"continue";
    }

    /// A click, drag or wheel turn: sent with the place in the document under it.
    pub fn onMouse(c: *TuiClient, m: @import("input_decoder.zig").Mouse) !void {
        if (!c.display.mouse or c.image_of != null) return;
        const s = if (c.view_state) |*s| s else return;
        // On the image beside the view.
        if (m.col >= s.viewport.size.width) return;
        c.notice = null;
        const point = s.pointAt(m.row, m.col);
        switch (m.kind) {
            .press, .drag => {
                const p = point orelse return;
                if (m.kind == .drag) {
                    if (c.last_drag) |last| if (std.meta.eql(last, p)) return;
                    c.last_drag = p;
                } else c.last_drag = null;
            },
            .scroll_up, .scroll_down => {},
        }
        _ = try c.sendInput(.{ .mouse = .{ .kind = m.kind, .point = point } });
    }

    /// Sends `event` with the next sequence number, which it returns.
    pub fn sendInput(c: *TuiClient, event: InputEvent) !u64 {
        const view_id = c.viewId() orelse return error.NoView;
        const seq = c.next_seq;
        c.next_seq += 1;
        try c.send(.{ .input = .{ .view_id = view_id, .seq = seq, .event = event } });
        return seq;
    }

    /// The terminal resized: tell the server, and redraw everything next frame.
    pub fn onResize(c: *TuiClient, size: view.ViewportSize) !void {
        c.initial_size = size;
        c.renderer.invalidate();
        if (c.viewId()) |view_id| try c.send(.{ .resize = .{ .view_id = view_id, .size = c.viewSize() } });
    }

    /// What the view gets of the terminal: all of it, or what the image leaves.
    pub fn viewSize(c: *const TuiClient) view.ViewportSize {
        if (c.image_of != null or c.graphics == false) return c.initial_size;
        const img = c.image orelse return c.initial_size;
        const split = imageSplit(c.initial_size.width, img.width_percent) orelse return c.initial_size;
        return .{ .width = split.text, .height = c.initial_size.height };
    }

    /// The first column and the number of columns the image is drawn in: the right of the
    /// terminal beside the view, or all of it in an image's window. Null when there is no room.
    fn imageColumns(c: *const TuiClient, img: Image) ?struct { col: u16, cols: u16 } {
        if (c.image_of != null) return if (c.initial_size.width > 0) .{ .col = 0, .cols = c.initial_size.width } else null;
        const split = imageSplit(c.initial_size.width, img.width_percent) orelse return null;
        return .{ .col = split.image_col, .cols = split.image_cols };
    }

    /// The id of the client's one image in the terminal (kitty graphics protocol).
    const image_id = 7062;
    /// Removes it from the terminal, data included; quietly (`q=2`), as nothing reads
    /// the answer.
    const image_delete = "\x1b_Ga=d,d=I,i=7062,q=2\x1b\\";

    /// Takes the images off the terminal, for leaving it as it was found.
    pub fn dropImage(c: *TuiClient, out: *Writer) void {
        for (c.block_images.values(), c.block_images.keys()) |img, id| {
            if (img.transmitted) out.print("\x1b_Ga=d,d=I,i={d},q=2\x1b\\", .{kittyId(id)}) catch {};
            c.gpa.free(img.png_base64);
        }
        c.block_images.clearRetainingCapacity();
        c.placed.clearRetainingCapacity();
        if (c.image) |img| {
            c.gpa.free(img.png_base64);
            c.image = null;
            out.writeAll(image_delete) catch {};
        }
        out.flush() catch {};
    }

    /// Draws the image in its columns, fitted to them and to the rows without stretching,
    /// with the kitty graphics protocol. Terminals without it ignore the sequences.
    fn drawImage(c: *TuiClient, out: *Writer) !void {
        c.image_dirty = false;
        const img = c.image orelse return;
        if (c.graphics == false) {
            if (c.image_of != null) {
                try out.print("\x1b[2J\x1b[?25l\x1b[1;1H{s}\r\n(q closes this window)", .{no_graphics_notice});
                try out.flush();
            }
            return;
        }
        const area = c.imageColumns(img) orelse return;
        const fit = fitImage(img.px, area.cols, c.initial_size.height, c.cell_px orelse .{ 8, 16 });
        const col = area.col + (area.cols - fit.cols) / 2;
        // In one synchronized update, so the old picture and the new one never both miss. An
        // image's window has no frames of text, so it clears its own screen.
        const clear = if (c.image_of != null) "\x1b[2J\x1b[?25l" else "";
        try out.print("\x1b[?2026h\x1b7{s}{s}\x1b[1;{d}H", .{ clear, image_delete, col + 1 });
        var rest: []const u8 = img.png_base64;
        var first = true;
        while (true) {
            const n = @min(rest.len, 4096);
            const more: u8 = @intFromBool(rest.len > n);
            if (first) {
                try out.print("\x1b_Ga=T,f=100,i={d},p=1,c={d},r={d},C=1,q=2,m={d};", .{ image_id, fit.cols, fit.rows, more });
            } else try out.print("\x1b_Gm={d};", .{more});
            try out.writeAll(rest[0..n]);
            try out.writeAll("\x1b\\");
            rest = rest[n..];
            first = false;
            if (more == 0) break;
        }
        try out.writeAll("\x1b8\x1b[?2026l");
        try out.flush();
    }

    /// Takes the image of `msg` in place of the one shown. When the view's share of the
    /// terminal changes, the server is told and the next frame redraws everything;
    /// otherwise only the image is drawn again.
    fn setImage(c: *TuiClient, spec: ?view.ImageView, out: *Writer) !void {
        const before = c.viewSize();
        const px: ?[2]u32 = if (spec) |sp| pngSize(sp.png_base64) else null;
        if (spec != null and px == null) return;
        if (c.image) |old| {
            c.gpa.free(old.png_base64);
            c.image = null;
            if (spec == null) {
                try out.writeAll(image_delete);
                try out.flush();
            }
        }
        if (spec) |sp| c.image = .{
            .png_base64 = try c.gpa.dupe(u8, sp.png_base64),
            .width_percent = if (c.image_of != null) 100 else std.math.clamp(sp.width_percent, 10, 90),
            .px = px.?,
        };
        c.image_dirty = c.image != null;
        if (c.image != null and c.graphics == false) return c.refuseImage(false, out);
        const after = c.viewSize();
        if (!std.meta.eql(before, after)) {
            c.renderer.invalidate();
            if (c.viewId()) |view_id| try c.send(.{ .resize = .{ .view_id = view_id, .size = after } });
            return;
        }
        if (c.view_state != null and c.image_dirty) try c.drawImage(out);
    }

    pub fn sendSave(c: *TuiClient) !void {
        try c.send(.{ .save = .{ .view_id = c.viewId() orelse return error.NoView } });
    }

    pub fn sendRequestFullSync(c: *TuiClient) !void {
        try c.send(.{ .request_full_sync = .{ .view_id = c.viewId() orelse return error.NoView } });
    }

    pub fn sendDetach(c: *TuiClient) !void {
        try c.send(.{ .detach_view = .{ .view_id = c.viewId() orelse return } });
    }

    /// OSC 52: asks the terminal to put `text` on the system clipboard. Terminals that do
    /// not know it ignore it.
    fn writeOsc52(out: *Writer, text: []const u8) !void {
        try out.writeAll("\x1b]52;c;");
        try std.base64.standard.Encoder.encodeWriter(out, text);
        try out.writeByte(0x07);
    }

    fn render(c: *TuiClient, force_full: bool, out: *Writer) !Action {
        if (c.grid == null) c.grid = try .init(c.gpa, 1, 1);
        const grid = &c.grid.?;
        c.view_state.?.notice = c.notice;
        try c.view_state.?.renderGridInto(grid, &c.theme);
        try c.renderer.renderFrame(grid, force_full, out);
        // Clearing the screen took the image away.
        if (c.renderer.last_full) c.image_dirty = c.image != null;
        if (c.image_dirty) try c.drawImage(out);
        try c.placeBlockImages(out, c.renderer.last_full);
        return .rendered;
    }

    fn sendGraphics(c: *TuiClient, supported: bool) !void {
        const view_id = c.viewId() orelse return;
        try c.send(.{ .graphics = .{ .view_id = view_id, .supported = supported } });
    }

    /// The id of block image `id` in the terminal, clear of the side image's.
    fn kittyId(id: u64) u32 {
        return @intCast(10_000 + id % 2_000_000_000);
    }

    /// Keeps block image `id` (`ServerMessage.block_image`), or forgets it and takes it off
    /// the terminal when `png` is null. A frame that showed it before it came gets it now.
    fn setBlockImage(c: *TuiClient, id: u64, png: ?[]const u8, out: *Writer) !void {
        if (png) |data| {
            const px = pngSize(data) orelse return;
            const copy = try c.gpa.dupe(u8, data);
            const got = c.block_images.getOrPut(c.gpa, id) catch |e| {
                c.gpa.free(copy);
                return e;
            };
            if (got.found_existing) c.gpa.free(got.value_ptr.png_base64);
            got.value_ptr.* = .{ .png_base64 = copy, .px = px };
            if (c.view_state != null) try c.placeBlockImages(out, false);
            return;
        }
        const kv = c.block_images.fetchSwapRemove(id) orelse return;
        c.gpa.free(kv.value.png_base64);
        if (!kv.value.transmitted) return;
        // Its placements go with it.
        var i: usize = 0;
        while (i < c.placed.items.len) {
            if (c.placed.items[i].id == id) _ = c.placed.orderedRemove(i) else i += 1;
        }
        try out.print("\x1b_Ga=d,d=I,i={d},q=2\x1b\\", .{kittyId(id)});
        try out.flush();
    }

    /// Where the last frame wants the blocks' images: over its image rows that nothing
    /// was drawn on, fitted to their columns and rows without stretching.
    fn blockPlacements(c: *const TuiClient, grid: *const ScreenGrid, into: *std.ArrayList(Placement)) !void {
        if (c.graphics == false) return;
        const cell = c.cell_px orelse .{ 8, 16 };
        for (grid.images.items) |r| {
            const img = c.block_images.get(r.id) orelse continue;
            const fit = fitImage(img.px, r.cols, r.rows, cell);
            if (r.image_row >= fit.rows or !grid.imageRowClear(r, fit.cols)) continue;
            if (into.items.len > 0) {
                const last = &into.items[into.items.len - 1];
                if (last.id == r.id and last.row + last.rows == r.row and last.first + last.rows == r.image_row) {
                    last.rows += 1;
                    continue;
                }
            }
            try into.append(c.gpa, .{ .id = r.id, .row = r.row, .col = r.col, .first = r.image_row, .rows = 1, .fit = .{ fit.cols, fit.rows } });
        }
    }

    /// Places the blocks' images where the last frame wants them, sending the terminal an
    /// image the first time. Nothing is written when they stay where they are, unless
    /// `force` (the screen was cleared).
    fn placeBlockImages(c: *TuiClient, out: *Writer, force: bool) !void {
        const grid = if (c.grid) |*g| g else return;
        var want: std.ArrayList(Placement) = .empty;
        defer want.deinit(c.gpa);
        try c.blockPlacements(grid, &want);
        if (want.items.len == 0 and c.placed.items.len == 0) return;
        const same = want.items.len == c.placed.items.len and for (want.items, c.placed.items) |a, b| {
            if (!std.meta.eql(a, b)) break false;
        } else true;
        if (same and !force) return;

        // Transmit image payloads before synchronized output (`?2026h`) so large PNGs
        // cannot exceed a terminal's sync-update buffer limit (`a=t` does not draw).
        // On a full redraw (`force`, e.g. resize / split startup / theme switch), re-transmit
        // visible images in case the terminal reset its graphics state.
        for (want.items, 0..) |p, i| {
            const img = c.block_images.getPtr(p.id).?;
            if (!img.transmitted or force) {
                const seen = for (want.items[0..i]) |q| {
                    if (q.id == p.id) break true;
                } else false;
                if (!seen) {
                    try transmit(out, kittyId(p.id), img.png_base64);
                    img.transmitted = true;
                }
            }
        }

        try out.writeAll("\x1b[?2026h\x1b7");
        // Placements are replaced whole: those of every image placed before go first.
        for (c.placed.items, 0..) |p, i| {
            const seen = for (c.placed.items[0..i]) |q| {
                if (q.id == p.id) break true;
            } else false;
            if (!seen) try out.print("\x1b_Ga=d,d=i,i={d},q=2\x1b\\", .{kittyId(p.id)});
        }
        for (want.items, 0..) |p, i| {
            const img = c.block_images.getPtr(p.id).?;
            var n: u32 = 1;
            for (want.items[0..i]) |q| n += @intFromBool(q.id == p.id);
            // The rows' share of the picture, in its pixels.
            const h: u64 = img.px[1];
            const y: u64 = h * p.first / p.fit[1];
            const end: u64 = h * (p.first + p.rows) / p.fit[1];
            try out.print("\x1b[{d};{d}H\x1b_Ga=p,i={d},p={d},x=0,y={d},w={d},h={d},c={d},r={d},C=1,q=2\x1b\\", .{
                p.row + 1, p.col + 1, kittyId(p.id), n, y, img.px[0], @max(end - y, 1), p.fit[0], p.rows,
            });
        }
        try out.writeAll("\x1b8\x1b[?2026l");
        try out.flush();
        c.placed.clearRetainingCapacity();
        try c.placed.appendSlice(c.gpa, want.items);
    }

    /// Sends the terminal a PNG to keep as image `id`, in chunks, without showing it.
    fn transmit(out: *Writer, id: u32, png_base64: []const u8) !void {
        var rest = png_base64;
        var first = true;
        while (true) {
            const n = @min(rest.len, 4096);
            const more: u8 = @intFromBool(rest.len > n);
            if (first) {
                try out.print("\x1b_Ga=t,f=100,i={d},q=2,m={d};", .{ id, more });
            } else try out.print("\x1b_Gm={d};", .{more});
            try out.writeAll(rest[0..n]);
            try out.writeAll("\x1b\\");
            rest = rest[n..];
            first = false;
            if (more == 0) break;
        }
    }

    fn newState(c: *const TuiClient, view_id: view.ViewId, document_id: view.DocumentId, size: view.ViewportSize) ClientViewState {
        var s: ClientViewState = .initEmpty(c.gpa, view_id, document_id, size);
        s.layout = c.layout;
        s.display = c.display;
        s.syntax_colors = c.syntax_colors;
        s.float = c.float_of != null;
        return s;
    }

    /// Applies one message from the server, drawing to `out` when the view changed. An
    /// incremental diff that does not apply asks for a full sync instead of failing.
    pub fn onServer(c: *TuiClient, msg: ServerMessage, force_full: bool, out: *Writer) !Action {
        switch (msg) {
            .welcome => |m| {
                if (m.protocol_version != protocol.protocol_version) return error.ProtocolVersionMismatch;
                return .@"continue";
            },
            .client_config => |cfg| {
                c.theme_base = .fromWire(cfg.theme);
                c.theme_light = if (cfg.theme_light) |spec| .fromWire(spec) else null;
                c.theme_dark = if (cfg.theme_dark) |spec| .fromWire(spec) else null;
                c.theme_mode = cfg.theme_mode;
                if (c.terminal_appearance == null) if (c.env) |env| {
                    if (env.get("COLORFGBG")) |v| c.terminal_appearance = appearance.fromColorFgbg(v);
                };
                c.theme = c.selectTheme();
                const wants_query = c.theme_mode == .system and c.hasThemeVariants();
                c.pending_terminal_query = wants_query;
                c.layout = cfg.layout;
                c.syntax_colors = cfg.syntax_colors;
                for (c.env_vars.items) |v| c.gpa.free(v.name);
                c.env_vars.clearRetainingCapacity();
                if (c.env) |env| for (cfg.client_env) |name| {
                    const value = env.get(name) orelse continue;
                    try c.env_vars.ensureUnusedCapacity(c.gpa, 1);
                    c.env_vars.appendAssumeCapacity(.{ .name = try c.gpa.dupe(u8, name), .value = value });
                };
                const display: Display = .fromSpec(cfg.display);
                if (display.mouse != c.display.mouse) try out.writeAll(if (display.mouse) mouse_on else mouse_off);
                c.display = display;
                const has_view = c.view_state != null;
                if (c.view_state) |*s| {
                    s.layout = c.layout;
                    s.display = c.display;
                    s.syntax_colors = c.syntax_colors;
                    _ = try c.render(force_full, out);
                }
                if (c.pending_terminal_query) {
                    c.pending_terminal_query = false;
                    try out.writeAll(appearance.query);
                    try out.flush();
                }
                return if (has_view) .rendered else .@"continue";
            },
            .view_attached => |m| {
                const size = if (c.view_state) |s| s.viewport.size else c.initial_size;
                if (c.view_state) |*s| s.deinit();
                c.view_state = c.newState(m.view_id, m.document_id, size);
                if (c.env_vars.items.len > 0) try c.send(.{ .client_env = .{ .view_id = m.view_id, .vars = c.env_vars.items } });
                if (c.graphics) |g| try c.send(.{ .graphics = .{ .view_id = m.view_id, .supported = g } });
                c.pending_full_sync = false;
                return .@"continue";
            },
            .view_detached => {
                c.exited = true;
                return .quit;
            },
            .view_update => |diff| {
                if (c.view_state == null) c.view_state = c.newState(diff.view_id, diff.document_id, diff.viewport.size);
                if (!diff.is_full and c.pending_full_sync) return .@"continue";
                c.view_state.?.applyDiff(diff) catch |err| switch (err) {
                    error.OutOfMemory => |e| return e,
                    error.RevisionDesync, error.SpliceOutOfBounds => {
                        if (diff.is_full) return err;
                        c.pending_full_sync = true;
                        try c.send(.{ .request_full_sync = .{ .view_id = diff.view_id } });
                        return .@"continue";
                    },
                };
                c.pending_full_sync = false;
                return c.render(force_full, out);
            },
            .saved => {
                const s = if (c.view_state) |*s| s else return .@"continue";
                if (s.status_error == null) return .@"continue";
                try s.setStatusError(null);
                return c.render(force_full, out);
            },
            .shutdown_ack => {
                c.exited = true;
                return .quit;
            },
            .@"error" => |m| {
                if (c.view_state) |*s| {
                    try s.setStatusError(m.message);
                    return c.render(force_full, out);
                }
                if (c.fatal_message) |old| c.gpa.free(old);
                c.fatal_message = try c.gpa.dupe(u8, m.message);
                return error.ServerError;
            },
            .set_clipboard => |m| {
                try writeOsc52(out, m.text);
                try out.flush();
                return .@"continue";
            },
            .reconnect => |m| {
                if (m.command.len == 0) return .@"continue";
                const command = try c.gpa.alloc([]const u8, m.command.len);
                var done: usize = 0;
                errdefer {
                    for (command[0..done]) |a| c.gpa.free(a);
                    c.gpa.free(command);
                }
                for (command, m.command) |*dst, a| {
                    dst.* = try c.gpa.dupe(u8, a);
                    done += 1;
                }
                const document = if (m.document) |d| try c.gpa.dupe(u8, d) else null;
                if (c.reconnect_to) |*old| old.deinit(c.gpa);
                c.reconnect_to = .{ .command = command, .document = document };
                return .reconnect;
            },
            .image => |m| {
                if (c.viewId() == null or c.viewId().? != m.view_id) return .@"continue";
                try c.setImage(m.image, out);
                return .@"continue";
            },
            .block_image => |m| {
                if (c.viewId() == null or c.viewId().? != m.view_id) return .@"continue";
                try c.setBlockImage(m.id, m.png_base64, out);
                return .@"continue";
            },
            // The terminal client asks no queries and subscribes to nothing.
            // requests; all it shows arrives in view diffs.
            .query_result, .query_error, .event, .lsp_response => return .@"continue",
        }
    }
};

/// The columns of a terminal `cols` wide left for the text, and those of an image taking
/// `percent` of it after a blank column; null when it is too narrow for both.
fn imageSplit(cols: u16, percent: u8) ?struct { text: u16, image_col: u16, image_cols: u16 } {
    const share: u16 = @intCast(@as(u32, cols) * percent / 100);
    if (share < 9 or cols - share < 20) return null;
    const text = cols - share;
    return .{ .text = text, .image_col = text + 1, .image_cols = share - 1 };
}

/// The cells an image of `px` pixels covers when it is as large as fits in `max_cols` by
/// `max_rows` cells of `cell` pixels, keeping its shape.
fn fitImage(px: [2]u32, max_cols: u16, max_rows: u16, cell: [2]u16) struct { cols: u16, rows: u16 } {
    const iw: u64 = @max(px[0], 1);
    const ih: u64 = @max(px[1], 1);
    const cw: u64 = @max(cell[0], 1);
    const ch: u64 = @max(cell[1], 1);
    var cols: u64 = @max(max_cols, 1);
    // Its height at that width, in rows, rounded.
    var rows: u64 = (2 * ih * cols * cw + iw * ch) / (2 * iw * ch);
    if (rows > max_rows) {
        rows = max_rows;
        cols = (2 * iw * rows * ch + ih * cw) / (2 * ih * cw);
    }
    return .{ .cols = @intCast(std.math.clamp(cols, 1, max_cols)), .rows = @intCast(std.math.clamp(rows, 1, @max(max_rows, 1))) };
}

/// Width and height of the PNG `b64` encodes, from its header; null when it is not one.
fn pngSize(b64: []const u8) ?[2]u32 {
    if (b64.len < 32) return null;
    var head: [24]u8 = undefined;
    std.base64.standard.Decoder.decode(&head, b64[0..32]) catch return null;
    if (!std.mem.eql(u8, head[0..8], "\x89PNG\r\n\x1a\n") or !std.mem.eql(u8, head[12..16], "IHDR")) return null;
    return .{ std.mem.readInt(u32, head[16..20], .big), std.mem.readInt(u32, head[20..24], .big) };
}

const testing = std.testing;

test "an image fits its columns and rows without stretching" {
    // A tall page is as high as the rows; a wide one as wide as the columns.
    try testing.expectEqual(@as(u16, 30), fitImage(.{ 1000, 2000 }, 40, 30, .{ 10, 20 }).cols);
    try testing.expectEqual(@as(u16, 30), fitImage(.{ 1000, 2000 }, 40, 30, .{ 10, 20 }).rows);
    try testing.expectEqual(@as(u16, 40), fitImage(.{ 2000, 1000 }, 40, 30, .{ 10, 20 }).cols);
    try testing.expectEqual(@as(u16, 10), fitImage(.{ 2000, 1000 }, 40, 30, .{ 10, 20 }).rows);
    try testing.expectEqual(null, imageSplit(30, 50));
    const split = imageSplit(100, 40).?;
    try testing.expectEqual(@as(u16, 60), split.text);
    try testing.expectEqual(@as(u16, 61), split.image_col);
    try testing.expectEqual(@as(u16, 39), split.image_cols);
}

test "an image takes the right of the terminal, and the view what is left" {
    var to_server: Writer.Allocating = .init(testing.allocator);
    defer to_server.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var c: TuiClient = .init(testing.allocator, &to_server.writer);
    defer c.deinit();
    c.initial_size = .{ .width = 100, .height = 30 };
    const v: view.ViewId = @fromBackingInt(@intCast(1));
    _ = try c.onServer(.{ .view_attached = .{ .view_id = v, .document_id = @fromBackingInt(@intCast(1)) } }, false, &out.writer);

    const head = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x03\x20\x00\x00\x04\xb0";
    var b64: [32]u8 = undefined;
    const png = std.base64.standard.Encoder.encode(&b64, head);
    try testing.expectEqual([2]u32{ 800, 1200 }, pngSize(png).?);
    // Another view's image is not this one's.
    _ = try c.onServer(.{ .image = .{ .view_id = @fromBackingInt(@intCast(2)), .image = .{ .png_base64 = png } } }, false, &out.writer);
    try testing.expectEqual(null, c.image);

    to_server.clearRetainingCapacity();
    _ = try c.onServer(.{ .image = .{ .view_id = v, .image = .{ .png_base64 = png, .width_percent = 40 } } }, false, &out.writer);
    try testing.expectEqual(view.ViewportSize{ .width = 60, .height = 30 }, c.viewSize());
    // The server hears of the narrower view; the image waits for the frame it answers.
    try testing.expect(std.mem.indexOf(u8, to_server.written(), "\"width\":60") != null);
    try testing.expectEqual(true, c.image_dirty);
    _ = try c.render(false, &out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\x1b_Ga=T,f=100,i=7062,p=1,c=") != null);
    try testing.expect(!c.image_dirty);

    // The same share: only the image is drawn again.
    out.clearRetainingCapacity();
    to_server.clearRetainingCapacity();
    _ = try c.onServer(.{ .image = .{ .view_id = v, .image = .{ .png_base64 = png, .width_percent = 40 } } }, false, &out.writer);
    try testing.expectEqual(@as(usize, 0), to_server.written().len);
    try testing.expect(std.mem.indexOf(u8, out.written(), "a=T") != null);

    // Clicks on it do not reach the text (once the server answered with the narrower view).
    c.display.mouse = true;
    c.view_state.?.viewport.size = c.viewSize();
    try c.onMouse(.{ .kind = .press, .row = 2, .col = 70 });
    try testing.expectEqual(@as(usize, 0), to_server.written().len);

    out.clearRetainingCapacity();
    _ = try c.onServer(.{ .image = .{ .view_id = v } }, false, &out.writer);
    try testing.expectEqual(null, c.image);
    try testing.expectEqualStrings(TuiClient.image_delete, out.written());
    try testing.expectEqual(view.ViewportSize{ .width = 100, .height = 30 }, c.viewSize());
    try testing.expect(std.mem.indexOf(u8, to_server.written(), "\"width\":100") != null);
}

test "a terminal without kitty graphics shows no image and says so" {
    var to_server: Writer.Allocating = .init(testing.allocator);
    defer to_server.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var c: TuiClient = .init(testing.allocator, &to_server.writer);
    defer c.deinit();
    c.initial_size = .{ .width = 100, .height = 30 };
    const v: view.ViewId = @fromBackingInt(@intCast(1));
    _ = try c.onServer(.{ .view_attached = .{ .view_id = v, .document_id = @fromBackingInt(@intCast(1)) } }, false, &out.writer);
    const head = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x03\x20\x00\x00\x04\xb0";
    var b64: [32]u8 = undefined;
    const png = std.base64.standard.Encoder.encode(&b64, head);

    // Shown before the terminal answered: it takes its columns, as any terminal might draw it.
    _ = try c.onServer(.{ .image = .{ .view_id = v, .image = .{ .png_base64 = png, .width_percent = 40 } } }, false, &out.writer);
    try testing.expectEqual(@as(u16, 60), c.viewSize().width);
    // The device attributes come without a graphics answer before them.
    to_server.clearRetainingCapacity();
    out.clearRetainingCapacity();
    _ = try c.onStdin("\x1b[?62;22c");
    try c.flush(&out.writer);
    try testing.expectEqual(@as(?bool, false), c.graphics);
    try testing.expectEqualStrings(TuiClient.no_graphics_notice, c.notice.?);
    try testing.expectEqual(@as(u16, 100), c.viewSize().width);
    try testing.expect(std.mem.indexOf(u8, to_server.written(), "\"width\":100") != null);

    // A later image is not drawn, and says so again after a key cleared the notice.
    c.notice = null;
    out.clearRetainingCapacity();
    _ = try c.onServer(.{ .image = .{ .view_id = v, .image = .{ .png_base64 = png, .width_percent = 40 } } }, false, &out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "a=T") == null);
    try testing.expectEqualStrings(TuiClient.no_graphics_notice, c.notice.?);

    // A terminal that answers the query keeps drawing.
    var d: TuiClient = .init(testing.allocator, &to_server.writer);
    defer d.deinit();
    _ = try d.onStdin("\x1b_Gi=31;OK\x1b\\\x1b[?62c");
    try testing.expectEqual(@as(?bool, true), d.graphics);

    // A graphics answer after the device attributes still counts: the image comes back and
    // the notice goes.
    to_server.clearRetainingCapacity();
    out.clearRetainingCapacity();
    _ = try c.onStdin("\x1b_Gi=31;OK\x1b\\");
    try c.flush(&out.writer);
    try testing.expectEqual(@as(?bool, true), c.graphics);
    try testing.expectEqual(@as(?[]const u8, null), c.notice);
    try testing.expectEqual(@as(u16, 60), c.viewSize().width);
    try testing.expect(std.mem.indexOf(u8, to_server.written(), "\"width\":60") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "a=T") != null);
}

test "an image's window draws it over the whole terminal, and leaves on q" {
    var to_server: Writer.Allocating = .init(testing.allocator);
    defer to_server.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var c: TuiClient = .init(testing.allocator, &to_server.writer);
    defer c.deinit();
    c.image_of = @fromBackingInt(@intCast(1));
    try c.startSession("test", null, .{ .width = 60, .height = 20 });
    try testing.expect(std.mem.indexOf(u8, to_server.written(), "\"image_of\":1") != null);
    const w: view.ViewId = @fromBackingInt(@intCast(5));
    _ = try c.onServer(.{ .view_attached = .{ .view_id = w, .document_id = @fromBackingInt(@intCast(1)) } }, false, &out.writer);

    // A square image in a terminal 600 by 400 pixels: 40 columns by 20 rows, in the middle.
    c.cell_px = .{ 10, 20 };
    const head = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x64\x00\x00\x00\x64";
    var b64: [32]u8 = undefined;
    const png = std.base64.standard.Encoder.encode(&b64, head);
    to_server.clearRetainingCapacity();
    _ = try c.onServer(.{ .image = .{ .view_id = w, .image = .{ .png_base64 = png, .width_percent = 100 } } }, false, &out.writer);
    try testing.expectEqual(@as(usize, 0), to_server.written().len);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[2J") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[1;11H") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "c=40,r=20") != null);

    // Keys do not reach the server, but q closes the window.
    try testing.expectEqual(Action.@"continue", try c.onInputEvent(.{ .key = .char('j') }));
    try testing.expectEqual(@as(usize, 0), to_server.written().len);
    try testing.expectEqual(Action.quit, try c.onInputEvent(.{ .key = .char('q') }));
    try testing.expect(std.mem.indexOf(u8, to_server.written(), "DetachView") != null);
}

test "a diff that does not apply leaves the state as it was" {
    var s: ClientViewState = .initEmpty(testing.allocator, @fromBackingInt(@intCast(1)), @fromBackingInt(@intCast(1)), .{ .width = 10, .height = 3 });
    defer s.deinit();
    const lines: []const view.VisibleLine = &.{ .{ .text = "a", .spans = &.{} }, .{ .text = "b", .spans = &.{} } };
    var diff: view.ViewDiff = .{
        .view_id = @fromBackingInt(@intCast(1)),
        .document_id = @fromBackingInt(@intCast(1)),
        .revision = 1,
        .ack_seq = 0,
        .is_full = true,
        .viewport = s.viewport,
        .mode = .normal,
        .dirty = false,
        .title = "t",
        .line_ops = &.{.{ .splice = .{ .index = 0, .delete_count = 0, .insert = lines } }},
        .selections = &.{},
    };
    try s.applyDiff(diff);
    try testing.expectEqual(2, s.visible_lines.items.len);

    diff.is_full = false;
    diff.revision = 3;
    try testing.expectError(error.RevisionDesync, s.applyDiff(diff));
    diff.revision = 2;
    diff.title = null;
    diff.line_ops = &.{
        .{ .splice = .{ .index = 1, .delete_count = 1, .insert = lines[0..1] } },
        .{ .splice = .{ .index = 2, .delete_count = 1, .insert = &.{} } },
    };
    try testing.expectError(error.SpliceOutOfBounds, s.applyDiff(diff));
    try testing.expectEqual(1, s.revision);
    try testing.expectEqualStrings("b", s.visible_lines.items[1].text);

    diff.line_ops = diff.line_ops[0..1];
    try s.applyDiff(diff);
    try testing.expectEqualStrings("a", s.visible_lines.items[1].text);
    try testing.expectEqualStrings("t", s.title);
}

test "the picker preview colors syntax spans unless colors are off" {
    const theme: Theme = .{};
    const line_spans: []const view.SemanticSpan = &.{
        .{ .start_byte = 0, .end_byte = 2, .kind = .keyword },
        .{ .start_byte = 3, .end_byte = 7, .kind = .function },
    };
    const pv: view.PickerPreview = .{
        .lines = &.{"fn main() {}"},
        .spans = &.{line_spans},
    };
    var grid = try ScreenGrid.init(testing.allocator, 30, 2);
    defer grid.deinit();
    try renderPreview(&grid, pv, 0, 0, 30, 2, &theme, true);
    // The gutter is " 1 "; text starts at column 3.
    try testing.expectEqual(theme.keyword.fg, grid.cell(0, 3).?.style.fg);
    try testing.expectEqual(theme.function.fg, grid.cell(0, 6).?.style.fg);
    try testing.expectEqual(theme.text.fg, grid.cell(0, 5).?.style.fg);

    grid.clear();
    try renderPreview(&grid, pv, 0, 0, 30, 2, &theme, false);
    try testing.expectEqual(theme.text.fg, grid.cell(0, 3).?.style.fg);
}

test "picker icons draw before the label in their theme color" {
    const theme: Theme = .{};
    const picker: view.PickerView = .{
        .title = "files",
        .query = "",
        .cursor_byte = 0,
        .items = &.{
            .{
                .label = "src/zed.rs",
                .detail = "",
                .icon = .{ .glyph = "R", .color = .{ .rgb = .{ 0xc4, 0x63, 0x2a } } },
            },
            .{ .label = "page-toc.js", .detail = "", .icon = .{ .glyph = "J", .color = .{ .ansi = 3 } } },
        },
        .offset = 0,
        .selected = 0,
        .total = 2,
        .rows = 2,
        .loading = false,
    };
    var grid = try ScreenGrid.init(testing.allocator, 40, 8);
    defer grid.deinit();
    try renderPicker(&grid, picker, 8, &theme, true, 0, testing.allocator, false);
    // The box starts at column 2; icons begin at its text column (6), then one space, then
    // the label at column 8.
    try testing.expectEqualStrings("R", grid.cell(3, 6).?.text().?);
    try testing.expectEqual(style_mod.Color{ .rgb = .{ 0xc4, 0x63, 0x2a } }, grid.cell(3, 6).?.style.fg);
    try testing.expectEqualStrings("s", grid.cell(3, 8).?.text().?);
    try testing.expectEqual(theme.picker_dir.fg, grid.cell(3, 8).?.style.fg);
    try testing.expectEqualStrings("J", grid.cell(4, 6).?.text().?);
    try testing.expectEqual(style_mod.Color{ .ansi = 3 }, grid.cell(4, 6).?.style.fg);
    try testing.expectEqualStrings("p", grid.cell(4, 8).?.text().?);
    try testing.expectEqual(theme.picker.fg, grid.cell(4, 8).?.style.fg);

    // Without icons the label keeps the original column, as before icon themes existed.
    var plain = picker;
    plain.items = &.{
        .{ .label = "src/zed.rs", .detail = "" },
        .{ .label = "page-toc.js", .detail = "" },
    };
    var plain_grid = try ScreenGrid.init(testing.allocator, 40, 8);
    defer plain_grid.deinit();
    try renderPicker(&plain_grid, plain, 8, &theme, true, 0, testing.allocator, false);
    try testing.expectEqualStrings("s", plain_grid.cell(3, 6).?.text().?);
}

test "a hover popup never covers the anchor's line" {
    const theme: Theme = .{};
    const mkState = struct {
        fn f(lines: []const view.VisibleLine, size: view.ViewportSize, anchor: TextPoint, popup_lines: []const []const u8) !ClientViewState {
            var s: ClientViewState = .initEmpty(testing.allocator, @fromBackingInt(@intCast(1)), @fromBackingInt(@intCast(1)), size);
            errdefer s.deinit();
            var vp = s.viewport;
            vp.total_lines = @intCast(lines.len);
            const diff: view.ViewDiff = .{
                .view_id = @fromBackingInt(@intCast(1)),
                .document_id = @fromBackingInt(@intCast(1)),
                .revision = 1,
                .ack_seq = 0,
                .is_full = true,
                .viewport = vp,
                .mode = .normal,
                .dirty = false,
                .title = null,
                .line_ops = &.{.{ .splice = .{ .index = 0, .delete_count = 0, .insert = lines } }},
                .selections = &.{},
                .popup = .{ .anchor = anchor, .lines = popup_lines },
            };
            try s.applyDiff(diff);
            return s;
        }
    }.f;

    // Near the bottom: the box goes above the anchor, ending one row above it.
    const bottom_lines = [_]view.VisibleLine{
        .{ .text = "l0", .spans = &.{} }, .{ .text = "l1", .spans = &.{} },
        .{ .text = "l2", .spans = &.{} }, .{ .text = "l3", .spans = &.{} },
        .{ .text = "l4", .spans = &.{} }, .{ .text = "l5", .spans = &.{} },
        .{ .text = "l6", .spans = &.{} }, .{ .text = "l7", .spans = &.{} },
        .{ .text = "l8", .spans = &.{} },
    };
    var bottom = try mkState(&bottom_lines, .{ .width = 30, .height = 12 }, .{ .line = 8, .column_byte = 0 }, &.{ "fn foo", "    code" });
    defer bottom.deinit();
    var grid = try bottom.renderGrid(&theme);
    defer grid.deinit();
    try testing.expectEqualStrings("\u{256d}", grid.cell(4, 0).?.text().?);
    try testing.expectEqualStrings("\u{2570}", grid.cell(7, 0).?.text().?);
    try testing.expectEqualStrings("l", grid.cell(8, 2).?.text().?);
    try testing.expectEqualStrings("8", grid.cell(8, 3).?.text().?);

    // Wrapped lines above the anchor shift its screen row down.
    const wrap_lines = [_]view.VisibleLine{
        .{ .text = "aaaaaaaaaaaaaaa", .spans = &.{} },
        .{ .text = "target", .spans = &.{} },
    };
    var wrapped = try mkState(&wrap_lines, .{ .width = 12, .height = 10 }, .{ .line = 1, .column_byte = 0 }, &.{ "fn foo", "    code" });
    defer wrapped.deinit();
    var wgrid = try wrapped.renderGrid(&theme);
    defer wgrid.deinit();
    try testing.expectEqualStrings("t", wgrid.cell(2, 2).?.text().?);
    try testing.expectEqualStrings("\u{256d}", wgrid.cell(3, 0).?.text().?);

    // An anchor on a continuation row uses that visual row and its wrapped column.
    var cont = try mkState(&wrap_lines, .{ .width = 12, .height = 10 }, .{ .line = 0, .column_byte = 12 }, &.{ "fn foo", "    code" });
    defer cont.deinit();
    var cgrid = try cont.renderGrid(&theme);
    defer cgrid.deinit();
    try testing.expectEqualStrings("a", cgrid.cell(1, 2).?.text().?);
    try testing.expectEqualStrings("\u{256d}", cgrid.cell(2, 2).?.text().?);

    const hasBorder = struct {
        fn f(g: *const ScreenGrid) bool {
            for (g.cells) |*c| if (c.text()) |txt| {
                if (std.mem.eql(u8, txt, "\u{256d}") or std.mem.eql(u8, txt, "\u{2570}")) return true;
            };
            return false;
        }
    }.f;

    // On a short screen the box shrinks to the side that has room, keeping the anchor row.
    var short = try mkState(&bottom_lines, .{ .width = 30, .height = 6 }, .{ .line = 1, .column_byte = 0 }, &.{ "fn foo", "    code" });
    defer short.deinit();
    var sgrid = try short.renderGrid(&theme);
    defer sgrid.deinit();
    try testing.expectEqualStrings("l", sgrid.cell(1, 2).?.text().?);
    try testing.expectEqualStrings("\u{256d}", sgrid.cell(2, 0).?.text().?);
    try testing.expectEqualStrings("f", sgrid.cell(3, 2).?.text().?);
    try testing.expectEqualStrings("\u{2570}", sgrid.cell(4, 0).?.text().?);

    // When not even one line fits on either side, the popup is skipped.
    var none = try mkState(&bottom_lines, .{ .width = 30, .height = 6 }, .{ .line = 2, .column_byte = 0 }, &.{ "fn foo", "    code" });
    defer none.deinit();
    var ngrid = try none.renderGrid(&theme);
    defer ngrid.deinit();
    try testing.expectEqualStrings("l", ngrid.cell(2, 2).?.text().?);
    try testing.expect(!hasBorder(&ngrid));

    // An anchor scrolled out of the visible rows is not drawn at the top edge.
    var off = try mkState(&bottom_lines, .{ .width = 30, .height = 6 }, .{ .line = 8, .column_byte = 0 }, &.{ "fn foo", "    code" });
    defer off.deinit();
    var ogrid = try off.renderGrid(&theme);
    defer ogrid.deinit();
    try testing.expect(!hasBorder(&ogrid));
}

/// A view of `lines` at `size`, as a full diff with `vp`'s extra fields and `display` sets it.
fn displayState(lines: []const view.VisibleLine, size: view.ViewportSize, vp_extra: view.ViewportState, display: Display, cursor: ?TextPoint) !ClientViewState {
    var s: ClientViewState = .initEmpty(testing.allocator, @fromBackingInt(@intCast(1)), @fromBackingInt(@intCast(1)), size);
    errdefer s.deinit();
    s.layout.line_numbers = false;
    s.layout.statusline = false;
    s.display = display;
    var vp = vp_extra;
    vp.size = size;
    vp.total_lines = @intCast(lines.len);
    const sels: []const ViewSelection = if (cursor) |c| &.{.{ .start = c, .end = c, .cursor = c, .is_primary = true }} else &.{};
    try s.applyDiff(.{
        .view_id = @fromBackingInt(@intCast(1)),
        .document_id = @fromBackingInt(@intCast(1)),
        .revision = 1,
        .ack_seq = 0,
        .is_full = true,
        .viewport = vp,
        .mode = .insert,
        .dirty = false,
        .title = null,
        .line_ops = &.{.{ .splice = .{ .index = 0, .delete_count = 0, .insert = lines } }},
        .selections = sels,
    });
    return s;
}

fn rowText(g: *const ScreenGrid, row: u16, gpa: Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var col: u16 = 0;
    while (col < g.width) : (col += 1) {
        if (g.cell(row, col).?.text()) |txt| try out.appendSlice(gpa, txt);
    }
    return out.toOwnedSlice(gpa);
}

fn expectRow(g: *const ScreenGrid, row: u16, want: []const u8) !void {
    const got = try rowText(g, row, testing.allocator);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "wrapped rows start with the wrap indicator, and the cursor and clicks follow" {
    const theme: Theme = .{};
    const lines = [_]view.VisibleLine{ .{ .text = "abcdefghij", .spans = &.{} }, .{ .text = "z", .spans = &.{} } };
    const vp: view.ViewportState = .{ .top_line = 0, .sub_line_row_offset = 0, .total_lines = 0, .size = undefined };
    var s = try displayState(&lines, .{ .width = 6, .height = 4 }, vp, .{ .wrap_indicator = .of("> ") }, .{ .line = 0, .column_byte = 7 });
    defer s.deinit();
    var grid = try s.renderGrid(&theme);
    defer grid.deinit();
    try expectRow(&grid, 0, "abcdef");
    try expectRow(&grid, 1, "> ghij");
    try expectRow(&grid, 2, ">     ");
    try expectRow(&grid, 3, "z     ");
    try testing.expectEqual(grid_mod.Pos{ .row = 1, .col = 3 }, grid.cursor_pos.?);
    try testing.expectEqual(Theme.over(Theme.over(theme.cursorline, theme.text), theme.wrap_indicator), grid.cell(1, 0).?.style);

    // Clicks: a character, the indicator (the row's first character), past a row's text and
    // past the line's end, and below the document.
    try testing.expectEqual(TextPoint{ .line = 0, .column_byte = 7 }, s.pointAt(1, 3).?);
    try testing.expectEqual(TextPoint{ .line = 0, .column_byte = 6 }, s.pointAt(1, 0).?);
    try testing.expectEqual(TextPoint{ .line = 0, .column_byte = 10 }, s.pointAt(2, 4).?);
    try testing.expectEqual(TextPoint{ .line = 1, .column_byte = 1 }, s.pointAt(3, 5).?);
    var short = try displayState(lines[1..], .{ .width = 6, .height = 4 }, vp, .{}, null);
    defer short.deinit();
    try testing.expectEqual(null, short.pointAt(2, 0));
}

test "whitespace marks, rulers and sideways scrolling" {
    const theme: Theme = .{};
    const lines = [_]view.VisibleLine{.{ .text = "\ta b  ", .spans = &.{} }};
    const display: Display = .{
        .whitespace_tab = .of("→"),
        .whitespace_space = .of("·"),
        .whitespace_trailing = .of("•"),
        .whitespace_eol = .of("¬"),
    };
    const vp: view.ViewportState = .{ .top_line = 0, .sub_line_row_offset = 0, .total_lines = 0, .size = undefined, .rulers = &.{3} };
    var s = try displayState(&lines, .{ .width = 12, .height = 2 }, vp, display, null);
    defer s.deinit();
    var grid = try s.renderGrid(&theme);
    defer grid.deinit();
    try expectRow(&grid, 0, "→   a·b••¬  ");
    try testing.expectEqual(Theme.over(theme.text, theme.whitespace), grid.cell(0, 0).?.style);
    // The ruler at column 3 colors the cell under it, here and on the empty row below.
    try testing.expectEqual(Theme.over(theme.text, theme.ruler).bg, grid.cell(0, 2).?.style.bg);
    try testing.expectEqual(Theme.over(theme.text, theme.ruler).bg, grid.cell(1, 2).?.style.bg);

    // Without wrapping, the view starts `left_col` columns in, and the line stays one row.
    const long = [_]view.VisibleLine{.{ .text = "0123456789abcdef", .spans = &.{} }};
    const nowrap: view.ViewportState = .{ .top_line = 0, .sub_line_row_offset = 0, .total_lines = 0, .size = undefined, .left_col = 10, .tab_width = 2 };
    var side = try displayState(&long, .{ .width = 4, .height = 2 }, nowrap, .{ .wrap_indicator = .of("> ") }, .{ .line = 0, .column_byte = 12 });
    defer side.deinit();
    var sgrid = try side.renderGrid(&theme);
    defer sgrid.deinit();
    try expectRow(&sgrid, 0, "abcd");
    try expectRow(&sgrid, 1, "~   ");
    try testing.expectEqual(grid_mod.Pos{ .row = 0, .col = 2 }, sgrid.cursor_pos.?);
    try testing.expectEqual(TextPoint{ .line = 0, .column_byte = 11 }, side.pointAt(0, 1).?);
    try testing.expectEqual(@as(u32, 2), side.tabSize());
}

test "a client told to report the mouse turns it on and sends clicks with their place" {
    var to_server: std.Io.Writer.Allocating = .init(testing.allocator);
    defer to_server.deinit();
    var c: TuiClient = .init(testing.allocator, &to_server.writer);
    defer c.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    _ = try c.onServer(.{ .client_config = .{ .layout = .default, .syntax_colors = true, .theme = .{}, .display = .{ .mouse = true } } }, false, &out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), mouse_on) != null);
    // Without a view the click goes nowhere.
    _ = try c.onStdin("\x1b[<0;1;1M");
    try testing.expectEqual(0, to_server.written().len);
}

test "set_clipboard is written to the terminal as OSC 52" {
    var buf: [64]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try TuiClient.writeOsc52(&w, "hi ✓");
    try testing.expectEqualStrings("\x1b]52;c;aGkg4pyT\x07", w.buffered());
}

test "the Zed tabs, breadcrumb and completion panes draw on the grid" {
    const gpa = testing.allocator;
    var s: ClientViewState = .initEmpty(gpa, @fromBackingInt(@intCast(1)), @fromBackingInt(@intCast(1)), .{ .width = 84, .height = 24 });
    defer s.deinit();
    s.layout = .{
        .line_numbers = true,
        .relative_line_numbers = false,
        .statusline = true,
        .tab_width = 4,
        .tab_bar = true,
        .breadcrumb = true,
    };
    const lines: []const view.VisibleLine = &.{
        .{ .text = "cursor.se", .spans = &.{}, .diagnostic = .{ .severity = .warning, .message = "unused import: `SumTree`" } },
        .{ .text = "    }", .spans = &.{} },
        .{ .text = "    cursor.seek()", .spans = &.{} },
    };
    const items: []const view.CompletionItem = &.{
        .{ .label = "seek", .detail = "fn(&mut self, &D, Bias) → bool", .documentation = "Moves the cursor to the first item at or past target. Returns whether an item matched it exactly." },
        .{ .label = "seek_forward", .detail = "fn(&mut self, &D, Bias) → bool" },
        .{ .label = "search_forward", .detail = "fn(&mut self, F) → bool" },
        .{ .label = "search_backward", .detail = "fn(&mut self, F) → bool" },
        .{ .label = "slice", .detail = "fn(&mut self, &D, Bias) → SumTree" },
    };
    const tabs: []const view.TabView = &.{
        .{ .title = "movement.rs", .active = true },
        .{ .title = "lib.rs", .active = false, .dirty = true },
    };
    var vp = s.viewport;
    vp.total_lines = 3;
    const diff: view.ViewDiff = .{
        .view_id = @fromBackingInt(@intCast(1)),
        .document_id = @fromBackingInt(@intCast(1)),
        .revision = 1,
        .ack_seq = 0,
        .is_full = true,
        .viewport = vp,
        .mode = .insert,
        .dirty = false,
        .title = "movement.rs",
        .line_ops = &.{.{ .splice = .{ .index = 0, .delete_count = 0, .insert = lines } }},
        .selections = &.{.{ .start = .{ .line = 0, .column_byte = 9 }, .end = .{ .line = 0, .column_byte = 9 }, .cursor = .{ .line = 0, .column_byte = 9 }, .is_primary = true }},
        .completion = .{ .anchor = .{ .line = 0, .column_byte = 9 }, .items = items, .selected = 0 },
        .tabs = tabs,
        .breadcrumb = "crates/editor/src/movement.rs",
    };
    try s.applyDiff(diff);
    var grid = try s.renderGrid(&Theme.zed);
    defer grid.deinit();
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    try grid.writeFramedSnapshot(&out.writer);
    const snap = out.written();
    try testing.expect(std.mem.indexOf(u8, snap, "movement.rs ×") != null);
    try testing.expect(std.mem.indexOf(u8, snap, "lib.rs ●") != null);
    try testing.expect(std.mem.indexOf(u8, snap, "crates/editor/src/movement.rs") != null);
    try testing.expect(std.mem.indexOf(u8, snap, "seek") != null);
    try testing.expect(std.mem.indexOf(u8, snap, "search_backward") != null);
    try testing.expect(std.mem.indexOf(u8, snap, "Moves the cursor") != null);
    try testing.expect(std.mem.indexOf(u8, snap, "unused import: `SumTree`") != null);
    try testing.expectEqual(Theme.zed.diagnostic_text_warning.bg, grid.cell(2, 15).?.style.bg);
    // The selected row is filled with the selection color and the labels are blue.
    var found = false;
    for (0..grid.height) |r| for (0..grid.width) |c| {
        const cell = grid.cell(@intCast(r), @intCast(c)).?;
        if (cell.text()) |txt| if (std.mem.eql(u8, txt, "s")) {
            // First "s" of the selected "seek" in the completion box.
            if (std.meta.eql(cell.style.bg, Theme.zed.picker_selected.bg) and std.meta.eql(cell.style.fg, Theme.zed.picker_match.fg)) found = true;
        };
    };
    try testing.expect(found);
    try testing.expectEqual(style_mod.Color{ .rgb = .{ 0xeb, 0xeb, 0xec } }, grid.cell(0, 0).?.style.bg);
    try testing.expectEqual(style_mod.Color{ .rgb = .{ 0xfa, 0xfa, 0xfa } }, grid.cell(0, 2).?.style.bg);
}

test "key hints draw in the bottom-right corner above the statusline" {
    const gpa = testing.allocator;
    var s: ClientViewState = .initEmpty(gpa, @fromBackingInt(@intCast(1)), @fromBackingInt(@intCast(1)), .{ .width = 60, .height = 12 });
    defer s.deinit();
    s.layout.statusline = true;
    const hints: []const view.KeyHint = &.{
        .{ .key = "f", .label = "file picker" },
        .{ .key = "b", .label = "buffer picker" },
    };
    const diff: view.ViewDiff = .{
        .view_id = @fromBackingInt(@intCast(1)),
        .document_id = @fromBackingInt(@intCast(1)),
        .revision = 1,
        .ack_seq = 0,
        .is_full = true,
        .viewport = s.viewport,
        .mode = .normal,
        .dirty = false,
        .title = "a.txt",
        .line_ops = &.{},
        .selections = &.{},
        .key_hints = .{ .title = "space", .hints = hints },
    };
    try s.applyDiff(diff);
    var grid = try s.renderGrid(&Theme.zed);
    defer grid.deinit();
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    try grid.writeFramedSnapshot(&out.writer);
    const snap = out.written();
    try testing.expect(std.mem.indexOf(u8, snap, "space") != null);
    try testing.expect(std.mem.indexOf(u8, snap, "f  file picker") != null);
    try testing.expect(std.mem.indexOf(u8, snap, "b  buffer picker") != null);
    // The box's bottom border sits on the row above the statusline, at the right edge.
    try testing.expectEqualStrings("╯", grid.cell(grid.height - 2, grid.width - 1).?.text().?);
}

test "a debug-build notice shows in the statusline" {
    const gpa = testing.allocator;
    var s: ClientViewState = .initEmpty(gpa, @fromBackingInt(@intCast(1)), @fromBackingInt(@intCast(1)), .{ .width = 80, .height = 4 });
    defer s.deinit();
    s.notice = debug_build_notice;
    var grid = try s.renderGrid(&Theme.zed);
    defer grid.deinit();
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    try grid.writeFramedSnapshot(&out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "running a debug build") != null);
}

test "a cramped completion menu still draws inside the text area" {
    const gpa = testing.allocator;
    var s: ClientViewState = .initEmpty(gpa, @fromBackingInt(@intCast(1)), @fromBackingInt(@intCast(1)), .{ .width = 20, .height = 5 });
    defer s.deinit();
    const lines: []const view.VisibleLine = &.{
        .{ .text = "one()", .spans = &.{} },
        .{ .text = "se", .spans = &.{} },
    };
    const items: []const view.CompletionItem = &.{
        .{ .label = "seek", .detail = "fn() -> bool" },
        .{ .label = "slice", .detail = "fn() -> SumTree" },
    };
    var vp = s.viewport;
    vp.total_lines = 2;
    const diff: view.ViewDiff = .{
        .view_id = @fromBackingInt(@intCast(1)),
        .document_id = @fromBackingInt(@intCast(1)),
        .revision = 1,
        .ack_seq = 0,
        .is_full = true,
        .viewport = vp,
        .mode = .insert,
        .dirty = false,
        .title = "a.rs",
        .line_ops = &.{.{ .splice = .{ .index = 0, .delete_count = 0, .insert = lines } }},
        .selections = &.{.{ .start = .{ .line = 1, .column_byte = 0 }, .end = .{ .line = 1, .column_byte = 2 }, .cursor = .{ .line = 1, .column_byte = 2 }, .is_primary = true }},
        .completion = .{ .anchor = .{ .line = 1, .column_byte = 0 }, .items = items, .selected = 0 },
    };
    try s.applyDiff(diff);
    var grid = try s.renderGrid(&Theme.zed);
    defer grid.deinit();
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    try grid.writeFramedSnapshot(&out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "seek") != null);
}

test "a plugin mode names itself and highlights its section, in a theme with a text background" {
    var s: ClientViewState = .initEmpty(testing.allocator, @fromBackingInt(@intCast(1)), @fromBackingInt(@intCast(1)), .{ .width = 30, .height = 6 });
    defer s.deinit();
    var vp = s.viewport;
    vp.total_lines = 3;
    try s.applyDiff(.{
        .view_id = @fromBackingInt(@intCast(1)),
        .document_id = @fromBackingInt(@intCast(1)),
        .revision = 1,
        .ack_seq = 0,
        .is_full = true,
        .viewport = vp,
        .mode = .normal,
        .dirty = false,
        .title = "a.py",
        .line_ops = &.{.{ .splice = .{ .index = 0, .delete_count = 0, .insert = &.{
            .{ .text = "# %%", .spans = &.{} },
            .{ .text = "x", .spans = &.{}, .below = &.{.{ .text = "out" }} },
            .{ .text = "y", .spans = &.{} },
        } } }},
        .selections = &.{.{ .start = .{ .line = 0, .column_byte = 0 }, .end = .{ .line = 0, .column_byte = 0 }, .cursor = .{ .line = 0, .column_byte = 0 }, .is_primary = true }},
        .mode_label = "CELL",
        .section = .{ .start = 0, .end = 1 },
    });
    var grid = try s.renderGrid(&Theme.zed);
    defer grid.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try grid.writeFramedSnapshot(&out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), " CELL ") != null);
    const top = layout.headerRowsFor(30, 6, s.layout);
    // Two lines and the output under the second, then a line outside.
    for ([_]style_mod.Color{ Theme.zed.cursorline.bg, Theme.zed.cursorline.bg, Theme.zed.cursorline.bg, Theme.zed.text.bg }, top..) |bg, row|
        try testing.expectEqual(bg, grid.cell(@intCast(row), 20).?.style.bg);
}

test "a plugin mode's section of framed cells shows in its frame's color, not a fill" {
    var s: ClientViewState = .initEmpty(testing.allocator, @fromBackingInt(@intCast(1)), @fromBackingInt(@intCast(1)), .{ .width = 24, .height = 8 });
    defer s.deinit();
    var vp = s.viewport;
    vp.total_lines = 4;
    try s.applyDiff(.{
        .view_id = @fromBackingInt(@intCast(1)),
        .document_id = @fromBackingInt(@intCast(1)),
        .revision = 1,
        .ack_seq = 0,
        .is_full = true,
        .viewport = vp,
        .mode = .normal,
        .dirty = false,
        .title = "a.ipynb",
        .line_ops = &.{.{ .splice = .{ .index = 0, .delete_count = 0, .insert = &.{
            .{ .text = "[1]", .spans = &.{}, .cell = .{ .part = .head } },
            .{ .text = "x = 1", .spans = &.{}, .cell = .{ .part = .body, .number = 1 }, .below = &.{.{ .text = "", .style = .frame }} },
            .{ .text = "", .spans = &.{}, .cell = .{ .part = .gap } },
            .{ .text = "Markdown", .spans = &.{}, .cell = .{ .part = .head } },
        } } }},
        .selections = &.{.{ .start = .{ .line = 1, .column_byte = 0 }, .end = .{ .line = 1, .column_byte = 0 }, .cursor = .{ .line = 1, .column_byte = 0 }, .is_primary = true }},
        .mode_label = "CELL",
        .section = .{ .start = 0, .end = 1 },
    });
    const theme = Theme.zed;
    var grid = try s.renderGrid(&theme);
    defer grid.deinit();
    const top = layout.headerRowsFor(24, 8, s.layout);
    // The selected cell's top, side and bottom, then the next cell's top.
    for ([_]u16{ top, top + 1, top + 2 }) |row| {
        const edge = grid.cell(row, 23).?.style;
        try testing.expectEqual(theme.cell_selected.fg, edge.fg);
        try testing.expectEqual(theme.text.bg, edge.bg);
    }
    try testing.expectEqual(theme.gutter.fg, grid.cell(top + 4, 23).?.style.fg);
    // Inside the frame: the text's background, as outside it.
    try testing.expectEqual(theme.text.bg, grid.cell(top + 1, 20).?.style.bg);
}

test "cells are framed, with their label, line numbers and output" {
    var s: ClientViewState = .initEmpty(testing.allocator, @fromBackingInt(@intCast(1)), @fromBackingInt(@intCast(1)), .{ .width = 24, .height = 7 });
    defer s.deinit();
    var vp = s.viewport;
    vp.total_lines = 4;
    try s.applyDiff(.{
        .view_id = @fromBackingInt(@intCast(1)),
        .document_id = @fromBackingInt(@intCast(1)),
        .revision = 1,
        .ack_seq = 0,
        .is_full = true,
        .viewport = vp,
        .mode = .normal,
        .dirty = false,
        .title = "a.ipynb",
        .line_ops = &.{.{ .splice = .{ .index = 0, .delete_count = 0, .insert = &.{
            .{ .text = "[1]", .spans = &.{}, .cell = .{ .part = .head } },
            .{ .text = "x = 1", .spans = &.{}, .cell = .{ .part = .body, .number = 1 }, .below = &.{ .{ .text = "", .style = .frame }, .{ .text = "out" } } },
            .{ .text = "", .spans = &.{}, .cell = .{ .part = .gap } },
            .{ .text = "Markdown", .spans = &.{}, .cell = .{ .part = .head } },
        } } }},
        .selections = &.{.{ .start = .{ .line = 1, .column_byte = 0 }, .end = .{ .line = 1, .column_byte = 0 }, .cursor = .{ .line = 1, .column_byte = 0 }, .is_primary = true }},
    });
    var grid = try s.renderGrid(&Theme.zed);
    defer grid.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try grid.writeFramedSnapshot(&out.writer);
    const top = layout.headerRowsFor(24, 7, s.layout);
    for ([_][]const u8{ "╭─ [1] ──────────────╮", "1 │ x = 1", "╰────────────────────╯", "    out", "╭─ Markdown" }) |want|
        testing.expect(std.mem.indexOf(u8, out.written(), want) != null) catch |e| {
            std.debug.print("no {s} in\n{s}\n", .{ want, out.written() });
            return e;
        };
    try testing.expectEqual(top + 1, grid.cursor_pos.?.row);
    try testing.expectEqual(4, grid.cursor_pos.?.col);
    try testing.expectEqual(TextPoint{ .line = 1, .column_byte = 2 }, s.pointAt(top + 1, 6).?);
    // The cursorline fills the cell's inside only: not its gutter, frame or the rows around it.
    var theme = Theme.zed;
    theme.text.bg = .default;
    var lit = try s.renderGrid(&theme);
    defer lit.deinit();
    for ([_]u16{ 0, 2, 23 }) |col| try testing.expectEqual(.default, lit.cell(top + 1, col).?.style.bg);
    for ([_]u16{ 3, 10, 22 }) |col| try testing.expectEqual(theme.cursorline.bg, lit.cell(top + 1, col).?.style.bg);
    for ([_]u16{ 2, 10 }) |col| try testing.expectEqual(.default, lit.cell(top + 2, col).?.style.bg);
}

test "only the variables the server asks for are sent, once attached" {
    var to_server: std.Io.Writer.Allocating = .init(testing.allocator);
    defer to_server.deinit();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("REX_BLOCK", "block:1");
    try env.put("SECRET", "hunter2");
    var c: TuiClient = .init(testing.allocator, &to_server.writer);
    defer c.deinit();
    c.env = &env;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    _ = try c.onServer(.{ .client_config = .{ .layout = .default, .syntax_colors = true, .theme = .{}, .client_env = &.{ "REX_BLOCK", "UNSET" } } }, false, &out.writer);
    try testing.expectEqual(0, to_server.written().len);
    _ = try c.onServer(.{ .view_attached = .{ .view_id = @fromBackingInt(@intCast(7)), .document_id = @fromBackingInt(@intCast(1)) } }, false, &out.writer);

    var want: std.Io.Writer.Allocating = .init(testing.allocator);
    defer want.deinit();
    var encoder: @TypeOf(c.encoder) = .init(testing.allocator);
    defer encoder.deinit();
    try encoder.writeFrame(&want.writer, ClientMessage{ .client_env = .{
        .view_id = @fromBackingInt(@intCast(7)),
        .vars = &.{.{ .name = "REX_BLOCK", .value = "block:1" }},
    } });
    try testing.expectEqualStrings(want.written(), to_server.written());
}

test "a reconnect is kept for the caller, which leaves the server" {
    var to_server: std.Io.Writer.Allocating = .init(testing.allocator);
    defer to_server.deinit();
    var c: TuiClient = .init(testing.allocator, &to_server.writer);
    defer c.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const msg: ServerMessage = .{ .reconnect = .{ .command = &.{ "docker", "exec", "-i", "c1", "pb", "proxy" }, .document = "/w/a.zig" } };
    try testing.expectEqual(Action.reconnect, try c.onServer(msg, false, &out.writer));
    const r = c.reconnect_to.?;
    try testing.expectEqualStrings("proxy", r.command[5]);
    try testing.expectEqualStrings("/w/a.zig", r.document.?);
    // An empty command is not followed.
    try testing.expectEqual(Action.@"continue", try c.onServer(.{ .reconnect = .{ .command = &.{} } }, false, &out.writer));
}

fn floatState(size: view.ViewportSize, scroll: u32, popup: ?[]const []const u8, picker: ?view.PickerView, spans: []const []const view.SemanticSpan) !ClientViewState {
    var s: ClientViewState = .initEmpty(testing.allocator, @fromBackingInt(@intCast(1)), @fromBackingInt(@intCast(1)), size);
    errdefer s.deinit();
    s.float = true;
    try s.applyDiff(.{
        .view_id = @fromBackingInt(@intCast(1)),
        .document_id = @fromBackingInt(@intCast(1)),
        .revision = 1,
        .ack_seq = 0,
        .is_full = true,
        .viewport = .{ .top_line = scroll, .sub_line_row_offset = 0, .total_lines = 1, .size = size },
        .mode = .normal,
        .dirty = false,
        .title = "",
        .line_ops = &.{},
        .selections = &.{},
        .popup = if (popup) |lines| .{ .anchor = .{ .line = 0, .column_byte = 0 }, .lines = lines, .spans = spans } else null,
        .picker = picker,
    });
    return s;
}

test "a float fills the terminal with its popup, wrapped and scrolled" {
    const theme: Theme = .{};
    const lines: []const []const u8 = &.{ "first", "  code", "one two three", "last" };
    var s = try floatState(.{ .width = 10, .height = 4 }, 0, lines, null, &.{});
    defer s.deinit();
    var grid = try s.renderGrid(&theme);
    defer grid.deinit();
    try expectRow(&grid, 0, " first    ");
    try expectRow(&grid, 1, "   code   ");
    try expectRow(&grid, 2, " one two  ");
    try expectRow(&grid, 3, " three    ");

    var down = try floatState(.{ .width = 10, .height = 4 }, 2, lines, null, &.{});
    defer down.deinit();
    var dgrid = try down.renderGrid(&theme);
    defer dgrid.deinit();
    try expectRow(&dgrid, 0, " one two  ");
    try expectRow(&dgrid, 1, " three    ");
    try expectRow(&dgrid, 2, " last     ");
    try expectRow(&dgrid, 3, "          ");
}

test "a float as narrow as a popup of one-column lines still shows them" {
    const theme: Theme = .{};
    const lines: []const []const u8 = &.{ "x", "y" };
    const size = layout.popupFloatSize(lines, 80);
    var s = try floatState(.{ .width = size.width, .height = size.height }, 0, lines, null, &.{});
    defer s.deinit();
    var grid = try s.renderGrid(&theme);
    defer grid.deinit();
    try expectRow(&grid, 0, " x ");
    try expectRow(&grid, 1, " y ");
}

test "a float's wrapped popup line keeps each part's syntax colors" {
    const theme: Theme = .{};
    const line_spans: []const view.SemanticSpan = &.{
        .{ .start_byte = 0, .end_byte = 2, .kind = .keyword },
        .{ .start_byte = 3, .end_byte = 8, .kind = .function },
        .{ .start_byte = 9, .end_byte = 19, .kind = .type },
    };
    var s = try floatState(.{ .width = 12, .height = 3 }, 0, &.{"fn alpha beta_gamma"}, null, &.{line_spans});
    defer s.deinit();
    var grid = try s.renderGrid(&theme);
    defer grid.deinit();
    try expectRow(&grid, 0, " fn alpha   ");
    try expectRow(&grid, 1, " beta_gamma ");
    try testing.expectEqual(theme.keyword.fg, grid.cell(0, 1).?.style.fg);
    try testing.expectEqual(theme.function.fg, grid.cell(0, 4).?.style.fg);
    // The second part starts 9 bytes in: its span is moved back to its first column.
    try testing.expectEqual(theme.type_name.fg, grid.cell(1, 1).?.style.fg);
    try testing.expectEqual(theme.type_name.fg, grid.cell(1, 10).?.style.fg);
}

test "a highlighted line too long for its room ends in an ellipsis and keeps its colors" {
    const theme: Theme = .{};
    const spans: []const view.SemanticSpan = &.{.{ .start_byte = 0, .end_byte = 2, .kind = .keyword }};
    var grid = try ScreenGrid.init(testing.allocator, 8, 1);
    defer grid.deinit();
    try testing.expectEqual(6, try writeTruncatedHighlighted(&grid, 0, 0, 6, "fn alpha", spans, .{}, &theme, true));
    try expectRow(&grid, 0, "fn al…  ");
    try testing.expectEqual(theme.keyword.fg, grid.cell(0, 0).?.style.fg);
    try testing.expectEqual(theme.keyword.fg, grid.cell(0, 1).?.style.fg);
}

test "a system theme follows the terminal's dark and light color scheme" {
    var to_server: Writer.Allocating = .init(testing.allocator);
    defer to_server.deinit();
    var c: TuiClient = .init(testing.allocator, &to_server.writer);
    defer c.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    const light_spec: view.ThemeWireSpec = .{ .preset = .zed };
    const dark_spec: view.ThemeWireSpec = .{ .preset = .quiet, .text = .{ .fg = .{ .rgb = .{ 1, 2, 3 } } } };
    _ = try c.onServer(.{ .client_config = .{
        .layout = .default,
        .syntax_colors = true,
        .theme = .{},
        .theme_mode = .system,
        .theme_light = light_spec,
        .theme_dark = dark_spec,
    } }, false, &out.writer);
    // Until the terminal answers, the dark theme is shown, and the terminal is asked.
    try testing.expectEqualDeep(Theme.fromWire(dark_spec), c.theme);
    try testing.expect(std.mem.indexOf(u8, out.written(), appearance.query) != null);
    try testing.expectEqual(0, to_server.written().len);

    // A view exists so an appearance change can redraw.
    _ = try c.onServer(.{ .view_attached = .{ .view_id = @fromBackingInt(@intCast(1)), .document_id = @fromBackingInt(@intCast(1)) } }, false, &out.writer);
    out.clearRetainingCapacity();
    _ = try c.onStdin("\x1b]11;rgb:fafa/fafa/fafa\x1b\\");
    try testing.expectEqualDeep(Theme.fromWire(light_spec), c.theme);
    try testing.expectEqual(@as(?appearance.Appearance, .light), c.terminal_appearance);
    try c.flush(&out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[?2026h") != null);
    try testing.expectEqual(0, to_server.written().len);

    // A DEC mode 2031 report switches back; a bare report asks the terminal again.
    out.clearRetainingCapacity();
    _ = try c.onStdin("\x1b[?997;1n");
    try testing.expectEqualDeep(Theme.fromWire(dark_spec), c.theme);
    try c.flush(&out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[?2026h") != null);
    out.clearRetainingCapacity();
    _ = try c.onStdin("\x1b[?997n");
    try c.flush(&out.writer);
    try testing.expectEqualStrings(appearance.query, out.written());

    // A color report split across reads types nothing until it is complete, then switches
    // the theme without sending a byte to the server.
    out.clearRetainingCapacity();
    _ = try c.onStdin("\x1b]1");
    try testing.expectEqualDeep(Theme.fromWire(dark_spec), c.theme);
    try c.flush(&out.writer);
    try testing.expectEqual(@as(usize, 0), out.written().len);
    try testing.expectEqual(0, to_server.written().len);
    _ = try c.onStdin("1;rgb:fafa/fafa/fafa\x07");
    try testing.expectEqualDeep(Theme.fromWire(light_spec), c.theme);
    try testing.expectEqual(@as(?appearance.Appearance, .light), c.terminal_appearance);
    try c.flush(&out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[?2026h") != null);
    try testing.expectEqual(0, to_server.written().len);
}

test "fixed light and dark theme modes do not query the terminal" {
    var to_server: Writer.Allocating = .init(testing.allocator);
    defer to_server.deinit();
    var c: TuiClient = .init(testing.allocator, &to_server.writer);
    defer c.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    const light_spec: view.ThemeWireSpec = .{ .preset = .bare };
    const dark_spec: view.ThemeWireSpec = .{ .preset = .quiet };
    _ = try c.onServer(.{ .client_config = .{
        .layout = .default,
        .syntax_colors = true,
        .theme = .{},
        .theme_mode = .light,
        .theme_light = light_spec,
        .theme_dark = dark_spec,
    } }, false, &out.writer);
    try testing.expectEqualDeep(Theme.fromWire(light_spec), c.theme);
    try testing.expectEqual(@as(usize, 0), out.written().len);
    // Terminal reports and environment changes do not override a fixed mode.
    _ = try c.onStdin("\x1b[?997;1n");
    try testing.expectEqualDeep(Theme.fromWire(light_spec), c.theme);

    out.clearRetainingCapacity();
    _ = try c.onServer(.{ .client_config = .{
        .layout = .default,
        .syntax_colors = true,
        .theme = .{},
        .theme_mode = .dark,
        .theme_light = light_spec,
        .theme_dark = dark_spec,
    } }, false, &out.writer);
    try testing.expectEqualDeep(Theme.fromWire(dark_spec), c.theme);
    try testing.expectEqual(@as(usize, 0), out.written().len);
}

test "COLORFGBG picks the theme when the terminal has not answered yet" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("COLORFGBG", "0;15");
    var to_server: Writer.Allocating = .init(testing.allocator);
    defer to_server.deinit();
    var c: TuiClient = .init(testing.allocator, &to_server.writer);
    defer c.deinit();
    c.env = &env;
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    const light_spec: view.ThemeWireSpec = .{ .preset = .zed };
    const dark_spec: view.ThemeWireSpec = .{ .preset = .quiet };
    _ = try c.onServer(.{ .client_config = .{
        .layout = .default,
        .syntax_colors = true,
        .theme = .{},
        .theme_mode = .system,
        .theme_light = light_spec,
        .theme_dark = dark_spec,
    } }, false, &out.writer);
    try testing.expectEqualDeep(Theme.fromWire(light_spec), c.theme);
    try testing.expectEqual(@as(?appearance.Appearance, .light), c.terminal_appearance);

    // The terminal's own report wins over the environment.
    _ = try c.onStdin("\x1b[?997;1n");
    try testing.expectEqualDeep(Theme.fromWire(dark_spec), c.theme);
}

test "a null theme mode uses the static theme even with light and dark variants" {
    var to_server: Writer.Allocating = .init(testing.allocator);
    defer to_server.deinit();
    var c: TuiClient = .init(testing.allocator, &to_server.writer);
    defer c.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    const static_spec: view.ThemeWireSpec = .{ .preset = .bare, .text = .{ .fg = .{ .rgb = .{ 4, 5, 6 } } } };
    const light_spec: view.ThemeWireSpec = .{ .preset = .zed };
    const dark_spec: view.ThemeWireSpec = .{ .preset = .quiet };
    _ = try c.onServer(.{ .client_config = .{
        .layout = .default,
        .syntax_colors = true,
        .theme = static_spec,
        .theme_mode = null,
        .theme_light = light_spec,
        .theme_dark = dark_spec,
    } }, false, &out.writer);
    try testing.expectEqualDeep(Theme.fromWire(static_spec), c.theme);
    try testing.expectEqual(@as(?view.ThemeMode, null), c.theme_mode);
    try testing.expectEqual(@as(usize, 0), out.written().len);

    // Terminal reports do not switch away from the static theme.
    _ = try c.onStdin("\x1b[?997;1n");
    try testing.expectEqualDeep(Theme.fromWire(static_spec), c.theme);
    _ = try c.onStdin("\x1b]11;rgb:fafa/fafa/fafa\x07");
    try testing.expectEqualDeep(Theme.fromWire(static_spec), c.theme);
    try c.flush(&out.writer);
    try testing.expectEqual(@as(usize, 0), out.written().len);
    try testing.expectEqual(0, to_server.written().len);
}

test "a float's picker reaches every edge of the terminal" {
    const theme: Theme = .{};
    var s = try floatState(.{ .width = 30, .height = 10 }, 0, null, .{
        .title = "files",
        .query = "",
        .cursor_byte = 0,
        .items = &.{},
        .offset = 0,
        .selected = 0,
        .total = 0,
        .loading = false,
    }, &.{});
    defer s.deinit();
    var grid = try s.renderGrid(&theme);
    defer grid.deinit();
    try testing.expectEqualStrings("\u{256d}", grid.cell(0, 0).?.text().?);
    try testing.expectEqualStrings("\u{256e}", grid.cell(0, 29).?.text().?);
    try testing.expectEqualStrings("\u{2570}", grid.cell(9, 0).?.text().?);
    try testing.expectEqualStrings("\u{256f}", grid.cell(9, 29).?.text().?);
}

test "a block's image is placed over its rows, cut where they scroll off, and taken away" {
    var to_server: Writer.Allocating = .init(testing.allocator);
    defer to_server.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var c: TuiClient = .init(testing.allocator, &to_server.writer);
    defer c.deinit();
    c.initial_size = .{ .width = 40, .height = 12 };
    c.cell_px = .{ 8, 16 };
    c.layout.tab_bar = false;
    c.layout.breadcrumb = false;
    const v: view.ViewId = @fromBackingInt(@intCast(1));
    const doc: view.DocumentId = @fromBackingInt(@intCast(1));
    _ = try c.onServer(.{ .view_attached = .{ .view_id = v, .document_id = doc } }, false, &out.writer);

    var rows: [4]view.BlockLine = undefined;
    for (&rows, 0..) |*r, i| r.* = .{ .text = "", .image = .{ .id = 5, .row = @intCast(i), .rows = 4, .cols = 10 } };
    const lines = [_]view.VisibleLine{
        .{ .text = "plot()", .spans = &.{}, .below = &rows },
        .{ .text = "b", .spans = &.{} },
    };
    const ops = [_]view.LinePatchOp{.{ .splice = .{ .index = 0, .delete_count = 0, .insert = &lines } }};
    const frame = struct {
        fn f(revision: u64, skip: u16, line_ops: []const view.LinePatchOp) view.ServerMessage {
            return .{ .view_update = .{
                .view_id = @fromBackingInt(@intCast(1)),
                .document_id = @fromBackingInt(@intCast(1)),
                .revision = revision,
                .ack_seq = 0,
                .is_full = true,
                .viewport = .{ .top_line = 0, .sub_line_row_offset = skip, .total_lines = 2, .size = .{ .width = 40, .height = 12 } },
                .mode = .normal,
                .dirty = false,
                .title = "a.py",
                .line_ops = line_ops,
                .selections = &.{},
            } };
        }
    }.f;

    // The frame comes before the picture: nothing to place yet.
    _ = try c.onServer(frame(1, 0, &ops), false, &out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\x1b_G") == null);

    // 80 x 64 pixels fill the 10 columns and 4 rows in cells of 8 x 16.
    const head = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x50\x00\x00\x00\x40";
    var b64: [32]u8 = undefined;
    const png = std.base64.standard.Encoder.encode(&b64, head);
    out.clearRetainingCapacity();
    _ = try c.onServer(.{ .block_image = .{ .view_id = v, .id = 5, .png_base64 = png } }, false, &out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\x1b_Ga=t,f=100,i=10005,q=2,m=0;") != null);
    // Under the line, from the text's left edge.
    const top = layout.headerRowsFor(40, 12, c.layout);
    const at = try std.fmt.allocPrint(testing.allocator, "\x1b[{d};", .{top + 2});
    defer testing.allocator.free(at);
    try testing.expect(std.mem.indexOf(u8, out.written(), at) != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "a=p,i=10005,p=1,x=0,y=0,w=80,h=64,c=10,r=4,") != null);

    // The same frame again writes no image.
    out.clearRetainingCapacity();
    _ = try c.render(false, &out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\x1b_G") == null);

    // Scrolled past the line and the image's first row: the rest of it, from its second.
    out.clearRetainingCapacity();
    _ = try c.onServer(frame(2, 2, &ops), false, &out.writer);
    const del = std.mem.indexOf(u8, out.written(), "a=d,d=i,i=10005").?;
    const place = std.mem.indexOf(u8, out.written(), "a=p,i=10005,p=1,x=0,y=16,w=80,h=48,c=10,r=3,").?;
    try testing.expect(del < place);
    // Sent once on incremental scroll.
    try testing.expect(std.mem.indexOf(u8, out.written(), "a=t") == null);

    // Full redraw (e.g. resize or theme switch) re-transmits before `?2026h` and re-places.
    out.clearRetainingCapacity();
    _ = try c.render(true, &out.writer);
    const tx = std.mem.indexOf(u8, out.written(), "a=t,f=100,i=10005").?;
    const sync_start = std.mem.lastIndexOf(u8, out.written(), "\x1b[?2026h").?;
    try testing.expect(tx < sync_start);
    try testing.expect(std.mem.indexOf(u8, out.written(), "a=p,i=10005,p=1,x=0,y=16,w=80,h=48,c=10,r=3,") != null);

    // Gone from the server: the terminal forgets it, and no frame places it again.
    out.clearRetainingCapacity();
    _ = try c.onServer(.{ .block_image = .{ .view_id = v, .id = 5 } }, false, &out.writer);
    try testing.expectEqualStrings("\x1b_Ga=d,d=I,i=10005,q=2\x1b\\", out.written());
    out.clearRetainingCapacity();
    _ = try c.render(false, &out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\x1b_G") == null);
}

test "the client tells the server whether its terminal draws images" {
    var to_server: Writer.Allocating = .init(testing.allocator);
    defer to_server.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var c: TuiClient = .init(testing.allocator, &to_server.writer);
    defer c.deinit();
    // Inside tmux it is known before the view attaches.
    c.graphics = false;
    _ = try c.onServer(.{ .view_attached = .{ .view_id = @fromBackingInt(@intCast(1)), .document_id = @fromBackingInt(@intCast(1)) } }, false, &out.writer);
    try testing.expect(std.mem.indexOf(u8, to_server.written(), "\"supported\":false") != null);
    // A late answer that it does.
    to_server.clearRetainingCapacity();
    _ = try c.handleDecoded(&.{.graphics_supported});
    try testing.expect(std.mem.indexOf(u8, to_server.written(), "\"supported\":true") != null);
}
