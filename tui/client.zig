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

const StatusSegment = struct { start: usize, end: usize };
const PlacedSegment = struct { x: u16, seg: StatusSegment };

/// What the caller should do after the client handled input or a server message.
pub const Action = enum { @"continue", rendered, quit };

pub const DiffError = error{ RevisionDesync, SpliceOutOfBounds } || Allocator.Error;

/// The parts of a view that every diff replaces whole.
const Overlay = struct {
    selections: []const ViewSelection = &.{},
    prompt: ?view.PromptView = null,
    status_message: ?[]const u8 = null,
    picker: ?view.PickerView = null,
    popup: ?view.PopupView = null,
    indicators: []const view.StatusIndicator = &.{},
};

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
    layout: layout.LayoutOptions = .default,
    syntax_colors: bool = true,
    /// The last error the server reported, until the next diff or save.
    status_error: ?[]const u8 = null,
    read_only: bool = false,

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
            .indicators = diff.indicators,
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

        const ed_rows = layout.editorRowsFor(h, s.layout.statusline);
        const gutter_w = layout.gutterWidthFor(s.viewport.total_lines, w, s.layout.line_numbers);
        const text_w = layout.textAreaWidthFor(s.viewport.total_lines, w, s.layout.line_numbers);
        const tab_size: u32 = @max(s.layout.tab_width, 1);

        const primary = s.primarySelection();
        const primary_line: ?u32 = if (primary) |p| p.cursor.line else null;
        const highlight_primary = if (primary) |sel|
            s.mode == .select or s.overlay.selections.len > 1 or sel.start.line != sel.end.line or
                s.selectionSpansMultipleCells(sel)
        else
            false;

        var screen_row: u16 = 0;
        for (s.visible_lines.items, 0..) |*line, vis_idx| {
            if (screen_row >= ed_rows) break;
            const logical_line = s.viewport.top_line +% @as(u32, @truncate(vis_idx));
            const wrapped = try layout.wrapLine(s.gpa, line.text, text_w, tab_size);
            defer wrapped.deinit(s.gpa);
            const skip_rows: usize = if (vis_idx == 0) s.viewport.sub_line_row_offset else 0;
            const line_len: u32 = @truncate(line.text.len);

            for (wrapped.rows, 0..) |row, sub_row| {
                if (sub_row < skip_rows) continue;
                if (screen_row >= ed_rows) break;

                // 1. The line number gutter.
                if (gutter_w > 0) {
                    var g_style = if (primary_line == logical_line) theme.gutter_active else theme.gutter;
                    if (line.gutter) |sev| g_style.fg = theme.diagnostic(sev).fg;
                    if (sub_row == 0) {
                        const display_num = if (s.layout.relative_line_numbers and primary_line != null and primary_line.? != logical_line)
                            @max(logical_line, primary_line.?) - @min(logical_line, primary_line.?)
                        else
                            logical_line +% 1;
                        var buf: [32]u8 = undefined;
                        const label = std.fmt.bufPrint(&buf, "{d: >[1]} ", .{ display_num, gutter_w - 1 }) catch unreachable;
                        _ = try writeClippedText(&grid, screen_row, 0, gutter_w, label, g_style);
                    } else {
                        grid.fillRect(screen_row, 0, gutter_w, 1, g_style);
                    }
                }

                // 2. Text, colored by syntax spans, diagnostics and selections.
                for (row.cells) |cell| {
                    const st = s.cellStyleAt(logical_line, cell.byte_start, cell.byte_end, line, highlight_primary, theme);
                    try grid.putGrapheme(screen_row, gutter_w + cell.col, cell.display, cell.width, st);
                }

                // 3. A selection or secondary cursor at the end of the line.
                if (row.has_eol_slot) {
                    const eol_col = gutter_w + row.eol_col;
                    if (eol_col < w) {
                        const st = s.eolStyleAt(logical_line, line_len, highlight_primary, theme);
                        if (!st.eql(theme.text)) try grid.putGrapheme(screen_row, eol_col, " ", 1, st);
                    }
                }

                // 4. The terminal cursor, at the primary selection's cursor.
                if (primary) |p| if (p.cursor.line == logical_line) {
                    const pos = layout.byteColToVisualPos(line.text, p.cursor.column_byte, text_w, tab_size);
                    if (pos.row == sub_row) grid.cursor_pos = .{ .row = screen_row, .col = @min(gutter_w + pos.col, w - 1) };
                };

                screen_row += 1;
            }
        }

        // Rows past the end of the document.
        while (screen_row < ed_rows) : (screen_row += 1) {
            try grid.putGrapheme(screen_row, 0, "~", 1, theme.eof_tilde);
        }

        grid.cursor_shape = if (s.mode == .insert) .bar else .block;

        // A command (`:`), search (`/`, `?`) or regex selection (`select:`) prompt replaces
        // the statusline.
        if (s.overlay.prompt != null and h >= 2) {
            const prompt = s.overlay.prompt.?;
            const row = h - 1;
            grid.fillRect(row, 0, w, 1, theme.statusline);
            var full: std.ArrayList(u8) = .empty;
            defer full.deinit(s.gpa);
            try full.appendSlice(s.gpa, prompt.prefix);
            try full.appendSlice(s.gpa, prompt.input);
            _ = try writeClippedText(&grid, row, 0, w, full.items, theme.statusline);
            const end = floorCharBoundary(prompt.input, prompt.cursor_byte);
            const prefix_disp: u16 = @truncate(width.strWidth(prompt.prefix, tab_size) + width.strWidth(prompt.input[0..end], tab_size));
            grid.cursor_pos = .{ .row = row, .col = @min(prefix_disp, w - 1) };
            grid.cursor_shape = .bar;
        } else if (layout.hasStatuslineFor(h, s.layout.statusline)) {
            try s.renderStatusline(&grid, h - 1, primary, theme);
        }

        if (s.overlay.popup) |popup| try s.renderPopup(&grid, popup, ed_rows, gutter_w, theme);
        if (s.overlay.picker) |picker| try renderPicker(&grid, picker, ed_rows, theme);
        return grid;
    }

    /// A hover box below the anchor line, or above it when there is no room below, in a
    /// rounded border.
    fn renderPopup(s: *const ClientViewState, grid: *ScreenGrid, popup: view.PopupView, ed_rows: u16, gutter_w: u16, theme: *const Theme) Allocator.Error!void {
        const w = grid.width;
        if (popup.lines.len == 0 or w < 6 or ed_rows < 4) return;
        const rows: u16 = @min(@as(u16, @truncate(popup.lines.len)), ed_rows -| 3, 12);
        var widest: u16 = 0;
        for (popup.lines) |l| widest = @max(widest, @as(u16, @truncate(width.strWidth(l, width.tab_width))));
        const box_w = @min(widest +| 4, @max(w -| gutter_w, 6), 84);
        const anchor_row: u16 = @truncate(popup.anchor.line -| s.viewport.top_line);
        const top = if (@as(u32, anchor_row) + 1 + rows + 2 <= ed_rows) anchor_row + 1 else anchor_row -| (rows + 1);
        const left = @min(gutter_w, w -| box_w);
        const st = theme.popup;

        // Top edge.
        grid.fillRect(top, left, box_w, 1, st);
        try grid.putGrapheme(top, left, "╭", 1, st);
        try grid.putGrapheme(top, left + box_w - 1, "╮", 1, st);
        for (popup.lines[0..rows], 0..) |line, i| {
            const row = top + 1 + @as(u16, @intCast(i));
            grid.fillRect(row, left + 1, box_w -| 2, 1, st);
            try grid.putGrapheme(row, left, "│", 1, st);
            try grid.putGrapheme(row, left + box_w - 1, "│", 1, st);
            _ = try writeTruncatedText(grid, row, left + 2, box_w -| 4, line, st);
        }
        // Bottom edge.
        const brow = top + 1 + rows;
        grid.fillRect(brow, left, box_w, 1, st);
        try grid.putGrapheme(brow, left, "╰", 1, st);
        try grid.putGrapheme(brow, left + box_w - 1, "╯", 1, st);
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

    fn cellStyleAt(s: *const ClientViewState, line: u32, byte_start: u32, byte_end: u32, vl: *const view.VisibleLine, highlight_primary: bool, theme: *const Theme) CellStyle {
        var st = theme.text;
        for (vl.spans) |span| {
            if (span.end_byte > byte_start and span.start_byte < byte_end) {
                if (theme.styleForSpan(span.kind, s.syntax_colors)) |x| st = x;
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

    fn eolStyleAt(s: *const ClientViewState, line: u32, line_len: u32, highlight_primary: bool, theme: *const Theme) CellStyle {
        return s.selectionStyle(theme.text, .{ .line = line, .column_byte = line_len }, highlight_primary, theme);
    }

    fn renderStatusline(s: *const ClientViewState, grid: *ScreenGrid, row: u16, primary: ?ViewSelection, theme: *const Theme) Allocator.Error!void {
        const w = grid.width;
        grid.fillRect(row, 0, w, 1, theme.statusline);

        const mode_label, const mode_style = switch (s.mode) {
            .normal => .{ " NOR ", theme.statusline_normal },
            .select => .{ " SEL ", theme.statusline_select },
            .insert => .{ " INS ", theme.statusline_insert },
        };
        const col = try writeClippedText(grid, row, 0, w, mode_label, mode_style);

        var text: Writer.Allocating = .init(s.gpa);
        defer text.deinit();
        const tw = &text.writer;

        if (s.status_error) |err| {
            const rem = w -| col;
            if (rem > 0) {
                grid.fillRect(row, col, rem, 1, theme.statusline_error);
                tw.print(" error: {s}", .{err}) catch return error.OutOfMemory;
                _ = try writeClippedText(grid, row, col, rem, text.written(), theme.statusline_error);
            }
            return;
        }

        const title = if (s.overlay.status_message) |m| m else if (s.title.len == 0) "[scratch]" else s.title;

        const tab_size: u32 = @max(s.layout.tab_width, 1);
        var segs: std.ArrayList(StatusSegment) = .empty;
        defer segs.deinit(s.gpa);
        s.appendRight(tw, primary, tab_size, &segs) catch return error.OutOfMemory;
        const right = text.written();

        // Place the right side from the right edge, leaving the title a share of the line.
        // A part that does not fit is dropped; the cursor position is kept anyway, so it
        // survives the narrowest terminal.
        const rem = w -| col;
        const title_w: u16 = @truncate(width.strWidth(title, tab_size));
        const right_limit = rem -| @min(@min(title_w, 10), rem / 2);
        const pos_index: ?usize = if (primary != null and segs.items.len > 0) segs.items.len - 1 else null;
        var edge = w;
        var placed: std.ArrayList(PlacedSegment) = .empty;
        defer placed.deinit(s.gpa);
        if (pos_index) |pi| {
            const seg = segs.items[pi];
            const seg_w: u16 = @truncate(width.strWidth(right[seg.start..seg.end], tab_size));
            if (seg_w <= rem) {
                edge = w - seg_w;
                try placed.append(s.gpa, .{ .x = edge, .seg = seg });
            } else if (rem > 0) {
                try placed.append(s.gpa, .{ .x = col, .seg = seg });
                edge = col;
            }
        }
        var i = segs.items.len;
        while (i > 0) {
            i -= 1;
            if (pos_index != null and i == pos_index.?) continue;
            const seg = segs.items[i];
            const seg_w: u16 = @truncate(width.strWidth(right[seg.start..seg.end], tab_size));
            if (seg_w == 0) continue;
            const room = @min(right_limit -| (w - edge), edge -| col);
            if (seg_w <= room) {
                edge -= seg_w;
                try placed.append(s.gpa, .{ .x = edge, .seg = seg });
            }
        }
        i = placed.items.len;
        while (i > 0) {
            i -= 1;
            const p = placed.items[i];
            _ = try writeClippedText(grid, row, p.x, w - p.x, right[p.seg.start..p.seg.end], theme.statusline);
        }

        const right_w = w - edge;
        const title_col = @min(col +| 1, w);
        const avail_title = (w -| title_col) -| right_w;
        if (avail_title > 0) _ = try writeTruncatedText(grid, row, title_col, avail_title, title, theme.statusline);
    }

    /// The right side of the statusline, in display order: indicators, flags, selection
    /// count and position. Each part is recorded so the caller can drop the least important
    /// ones on a narrow line.
    fn appendRight(s: *const ClientViewState, tw: *Writer, primary: ?ViewSelection, tab_size: u32, segs: *std.ArrayList(StatusSegment)) (Writer.Error || Allocator.Error)!void {
        for (s.overlay.indicators) |ind| {
            const start = tw.buffered().len;
            try tw.print(" {s}", .{ind.text});
            if (ind.level == .@"error") try tw.writeByte('!');
            try segs.append(s.gpa, .{ .start = start, .end = tw.buffered().len });
        }
        if (s.read_only) {
            const start = tw.buffered().len;
            try tw.writeAll(" [RO]");
            try segs.append(s.gpa, .{ .start = start, .end = tw.buffered().len });
        }
        if (s.dirty) {
            const start = tw.buffered().len;
            try tw.writeAll(" ●");
            try segs.append(s.gpa, .{ .start = start, .end = tw.buffered().len });
        }
        if (s.overlay.selections.len > 1) {
            const start = tw.buffered().len;
            try tw.print(" ({d} sel)", .{s.overlay.selections.len});
            try segs.append(s.gpa, .{ .start = start, .end = tw.buffered().len });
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
            try tw.print(" {d}:{d} ", .{ sel.cursor.line +% 1, disp_col });
            try segs.append(s.gpa, .{ .start = start, .end = tw.buffered().len });
        }
    }
};

/// The floating picker: a rounded box with the title and count on its top edge, the query
/// line, and the rows around the selection.
fn renderPicker(grid: *ScreenGrid, picker: view.PickerView, ed_rows: u16, theme: *const Theme) Allocator.Error!void {
    const w = grid.width;
    if (w < 12 or ed_rows < 5) return;
    const box_w = std.math.clamp(w -| 4, 12, 110);
    const left = (w - box_w) / 2;
    const item_rows = @min(@max(@as(u16, @truncate(picker.items.len)), 1), ed_rows -| 3);
    const height = item_rows + 3;
    const top = (ed_rows -| height) / 3;
    const inner = box_w -| 2;
    const border = theme.picker_border;

    var buf: Writer.Allocating = .init(grid.gpa);
    defer buf.deinit();

    // Top edge: `╭ title      3/120 ╮`.
    grid.fillRect(top, left, box_w, 1, border);
    try grid.putGrapheme(top, left, "╭", 1, border);
    try grid.putGrapheme(top, left + box_w - 1, "╮", 1, border);
    if (picker.loading) {
        if (picker.total == 0) {
            buf.writer.writeAll("…") catch return error.OutOfMemory;
        } else {
            buf.writer.print("… {d}", .{picker.total}) catch return error.OutOfMemory;
        }
    } else {
        buf.writer.print("{d}/{d}", .{ @min(picker.selected +% 1, picker.total), picker.total }) catch return error.OutOfMemory;
    }
    const count = buf.written();
    const count_w: u16 = @truncate(width.strWidth(count, width.tab_width));
    const count_col = (left + box_w - 1) -| (count_w + 1);
    _ = try writeTruncatedText(grid, top, count_col, count_w, count, border);
    const title_w = count_col -| (left + 2);
    if (title_w > 0) _ = try writeTruncatedText(grid, top, left + 2, title_w, picker.title, border);

    // Query line.
    const qrow = top + 1;
    grid.fillRect(qrow, left + 1, inner, 1, theme.picker);
    try grid.putGrapheme(qrow, left, "│", 1, border);
    try grid.putGrapheme(qrow, left + box_w - 1, "│", 1, border);
    buf.clearRetainingCapacity();
    buf.writer.print("> {s}", .{picker.query}) catch return error.OutOfMemory;
    _ = try writeClippedText(grid, qrow, left + 2, inner -| 1, buf.written(), theme.picker);
    const end = floorCharBoundary(picker.query, picker.cursor_byte);
    const cursor_col = (left + 4) +| @as(u16, @truncate(width.strWidth(picker.query[0..end], width.tab_width)));
    grid.cursor_pos = .{ .row = qrow, .col = @min(cursor_col, left + box_w - 2) };
    grid.cursor_shape = .bar;

    // A scrollbar on the right border when the list is longer than the box.
    const scroll = item_rows >= 3 and picker.total > @as(u32, item_rows);
    var thumb_start: u16 = 0;
    var thumb_len: u16 = 0;
    if (scroll) {
        thumb_len = @intCast(@max((@as(u64, item_rows) * @as(u64, item_rows)) / @as(u64, picker.total), 1));
        thumb_start = @intCast((@as(u64, picker.offset) * @as(u64, item_rows)) / @as(u64, picker.total));
        thumb_start = @min(thumb_start, item_rows - thumb_len);
    }

    // Items, with a marker on the selected one.
    var i: u16 = 0;
    while (i < item_rows) : (i += 1) {
        const row = qrow + 1 + i;
        const in_thumb = scroll and i >= thumb_start and i < thumb_start + thumb_len;
        const right_border: []const u8 = if (in_thumb) "┃" else "│";
        if (i >= picker.items.len) {
            grid.fillRect(row, left + 1, inner, 1, theme.picker);
            try grid.putGrapheme(row, left, "│", 1, border);
            try grid.putGrapheme(row, left + box_w - 1, right_border, 1, border);
            if (i == 0 and picker.items.len == 0) {
                const msg = if (picker.loading) "loading…" else "no matches";
                _ = try writeTruncatedText(grid, row, left + 3, inner -| 2, msg, theme.picker_detail);
            }
            continue;
        }
        const item = picker.items[i];
        const selected = picker.offset +% i == picker.selected;
        const st = if (selected) theme.picker_selected else theme.picker;
        const detail_st = if (selected) theme.picker_selected else theme.picker_detail;
        grid.fillRect(row, left + 1, inner, 1, st);
        try grid.putGrapheme(row, left, "│", 1, border);
        try grid.putGrapheme(row, left + box_w - 1, right_border, 1, border);
        if (selected) try grid.putGrapheme(row, left + 1, "▍", 1, st);
        const text_left = left + 3;
        const text_w = inner -| 2;
        const detail_w = @min(@as(u16, @truncate(width.strWidth(item.detail, width.tab_width))), text_w / 2);
        const label_w = (text_w -| detail_w) -| 1;
        _ = try writeTruncatedText(grid, row, text_left, label_w, item.label, st);
        if (detail_w > 0) _ = try writeTruncatedText(grid, row, left + box_w - 1 - detail_w - 1, detail_w, item.detail, detail_st);
    }

    // Bottom edge.
    const brow = qrow + 1 + item_rows;
    grid.fillRect(brow, left, box_w, 1, border);
    try grid.putGrapheme(brow, left, "╰", 1, border);
    try grid.putGrapheme(brow, left + box_w - 1, "╯", 1, border);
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
        try grid.putGrapheme(row, start_col + dx, d.text, d.width, st);
        dx += d.width;
    }
    return dx;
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
    theme: Theme = .{},
    layout: layout.LayoutOptions = .default,
    syntax_colors: bool = true,
    next_seq: u64 = 1,
    /// A full sync was requested after a desync; incremental diffs wait for it.
    pending_full_sync: bool = false,
    exited: bool = false,
    /// The message of a server error that ended the session, for the caller to show.
    fatal_message: ?[]const u8 = null,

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
        if (c.fatal_message) |m| c.gpa.free(m);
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
        try c.send(.{ .attach_view = .{ .document = document, .size = size } });
    }

    /// Decodes terminal input and handles each event.
    pub fn onStdin(c: *TuiClient, bytes: []const u8) !Action {
        for (try c.decoder.feedComplete(bytes)) |item| switch (item) {
            .event => |ev| if (try c.onInputEvent(ev) == .quit) return .quit,
            .ignored_release => {},
        };
        return .@"continue";
    }

    /// `Ctrl+Q` quits and `Ctrl+S` saves; everything else goes to the server.
    pub fn onInputEvent(c: *TuiClient, event: InputEvent) !Action {
        if (event == .key and event.key.modifiers.ctrl and event.key.code == .char) {
            switch (event.key.code.char.cp) {
                'q' => {
                    c.exited = true;
                    c.sendDetach() catch {};
                    return .quit;
                },
                's' => {
                    if (c.viewId() != null) try c.sendSave();
                    return .@"continue";
                },
                else => {},
            }
        }
        if (c.viewId() != null) _ = try c.sendInput(event);
        return .@"continue";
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
        if (c.viewId()) |view_id| try c.send(.{ .resize = .{ .view_id = view_id, .size = size } });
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
        var grid = try c.view_state.?.renderGrid(&c.theme);
        defer grid.deinit();
        try c.renderer.renderFrame(&grid, force_full, out);
        return .rendered;
    }

    fn newState(c: *const TuiClient, view_id: view.ViewId, document_id: view.DocumentId, size: view.ViewportSize) ClientViewState {
        var s: ClientViewState = .initEmpty(c.gpa, view_id, document_id, size);
        s.layout = c.layout;
        s.syntax_colors = c.syntax_colors;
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
                c.theme = .fromWire(cfg.theme);
                c.layout = cfg.layout;
                c.syntax_colors = cfg.syntax_colors;
                const s = if (c.view_state) |*s| s else return .@"continue";
                s.layout = c.layout;
                s.syntax_colors = c.syntax_colors;
                return c.render(force_full, out);
            },
            .view_attached => |m| {
                const size = if (c.view_state) |s| s.viewport.size else c.initial_size;
                if (c.view_state) |*s| s.deinit();
                c.view_state = c.newState(m.view_id, m.document_id, size);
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
            // The terminal client asks no queries and subscribes to nothing.
            // requests; all it shows arrives in view diffs.
            .query_result, .query_error, .event, .lsp_response => return .@"continue",
        }
    }
};

const testing = std.testing;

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

test "set_clipboard is written to the terminal as OSC 52" {
    var buf: [64]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try TuiClient.writeOsc52(&w, "hi ✓");
    try testing.expectEqualStrings("\x1b]52;c;aGkg4pyT\x07", w.buffered());
}
