//! Navigation in views: goto definition and friends, the floating picker, hover, the jump
//! list, and opening `path:line:col` under the cursor. Port of
//! `crates/editor_server/src/nav.rs` (so far without captured output: `:output` is not in
//! this server yet, so `gf` looks only at the document's directory and the workspace root).
//!
//! Anything that needs the index or a language server becomes a `Job.view`; its answer comes
//! back through `Server.finishViewQuery`, usually a few milliseconds later, and is dropped if
//! the view has moved on since (its token no longer matches).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const rope_mod = @import("../rope/rope.zig");
const protocol = @import("../protocol/root.zig");
const command = @import("../core/command.zig");
const syntax = @import("../core/syntax/syntax.zig");
const names = @import("../index/names.zig");
const clock = @import("../clock/root.zig");
const icon_themes = @import("icon_themes.zig");

const Rope = rope_mod.Rope;
const Point = rope_mod.Point;
const view = protocol.view;
const DocumentId = view.DocumentId;
const TextPoint = view.TextPoint;
const NavCommand = command.NavCommand;

/// Rows of picker items shown at most, unless `ui.picker_rows` says otherwise.
pub const default_picker_rows: u16 = 20;

/// A place to jump to. `path` is owned by the holder.
pub const Location = struct {
    path: []const u8,
    line: u32,
    col: u32,
};

/// `path:line` or `path:line:col` (1-based), as compilers and grep print them.
pub const LineSuffix = struct { path: []const u8, line: u32, col: ?u32 };

/// `s` split into a path and the `:line` or `:line:col` it ends with; null when it does not
/// end in one, or nothing is left of the path.
pub fn splitLineSuffix(s: []const u8) ?LineSuffix {
    const last = std.mem.lastIndexOfScalar(u8, s, ':') orelse return null;
    const n = digits(s[last + 1 ..]) orelse return null;
    const head = s[0..last];
    if (std.mem.lastIndexOfScalar(u8, head, ':')) |i| if (digits(head[i + 1 ..])) |line| {
        if (i == 0) return null;
        return .{ .path = head[0..i], .line = line, .col = n };
    };
    if (head.len == 0) return null;
    return .{ .path = head, .line = n, .col = null };
}

/// A non-empty run of decimal digits as a number.
fn digits(s: []const u8) ?u32 {
    if (s.len == 0) return null;
    for (s) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(u32, s, 10) catch null;
}

/// A place in an open document (jump list entries).
pub const Jump = struct {
    doc: DocumentId,
    point: Point,
};

/// Back/forward history of jumps, per view. The jumps are owned by the list.
pub const JumpList = struct {
    gpa: Allocator,
    jumps: std.ArrayList(Jump) = .empty,
    pos: usize = 0,

    pub fn deinit(l: *JumpList) void {
        l.jumps.deinit(l.gpa);
    }

    pub fn push(l: *JumpList, from: Jump) void {
        l.jumps.shrinkRetainingCapacity(l.pos);
        if (l.jumps.items.len > 0 and std.meta.eql(l.jumps.items[l.jumps.items.len - 1], from)) {
            l.pos = l.jumps.items.len;
            return;
        }
        l.jumps.append(l.gpa, from) catch oom();
        if (l.jumps.items.len > 100) {
            _ = l.jumps.orderedRemove(0);
        }
        l.pos = l.jumps.items.len;
    }

    pub fn back(l: *JumpList, current: Jump) ?Jump {
        if (l.pos == 0) return null;
        if (l.pos == l.jumps.items.len) l.jumps.append(l.gpa, current) catch oom();
        l.pos -= 1;
        return l.jumps.items[l.pos];
    }

    pub fn forward(l: *JumpList) ?Jump {
        if (l.pos + 1 >= l.jumps.items.len) return null;
        l.pos += 1;
        return l.jumps.items[l.pos];
    }
};

/// What a live picker asks the index again about.
pub const LiveKind = enum { symbols, grep };

/// A runtime theme choice from `:theme`: a mode (`light`/`dark`/`system`) or a preset.
pub const ThemeChoice = union(enum) {
    mode: view.ThemeMode,
    preset: view.ThemePreset,
};

pub const PickerEntry = struct {
    /// Owned by the picker.
    label: []const u8,
    /// Owned by the picker.
    detail: []const u8,
    loc: Location,
    /// An open buffer to switch to (the buffer picker) instead of `loc`.
    doc: ?DocumentId = null,
    /// Optional plugin-defined item identifier (owned by the picker when set).
    item_id: ?[]const u8 = null,
    /// A theme the picker applies (the `:theme` picker) instead of jumping to `loc`.
    theme: ?ThemeChoice = null,
    /// An icon theme the picker applies (the `:icons` picker) instead of jumping to `loc`.
    icon_theme: ?[]const u8 = null,
};

/// What a goto command is called in a picker's title and the "no … found" status.
pub fn titleFor(cmd: NavCommand) []const u8 {
    return switch (cmd) {
        .definition => "definitions",
        .type_definition => "type definitions",
        .implementation => "implementations",
        .references => "references",
        else => "results",
    };
}

/// The floating picker of a view. It owns its strings and entries.
pub const Picker = struct {
    gpa: Allocator,
    /// Owned.
    title: []const u8,
    query: std.ArrayList(u8) = .empty,
    cursor: usize = 0,
    /// null filters `entries` locally; a live kind asks the index again as the query changes.
    live: ?LiveKind,
    entries: std.ArrayList(PickerEntry) = .empty,
    visible: std.ArrayList(usize) = .empty,
    selected: usize = 0,
    scroll: usize = 0,
    /// Rows of items shown at most: `ui.picker_rows`, cut to what the view has room for
    /// (`setRows`).
    rows: usize = default_picker_rows,
    loading: bool = false,
    token: u64 = 0,
    /// The selected entry's preview, kept while the selection stays on it.
    preview: ?Preview = null,
    /// When set, confirming an item dispatches a plugin callback instead of jumping.
    plugin_callback: ?PluginCallback = null,
    /// A query ending in `:line` or `:line:col` matches by what is before it and opens the
    /// file there (the file picker, with `editor.path_line`).
    line_suffix: bool = false,

    pub const PluginCallback = struct {
        plugin_id: []u8,
        callback_id: u64,
    };

    /// Lines of what an entry points at. Owns its lines and `key_path`.
    pub const Preview = struct {
        key_path: []const u8,
        key_line: u32,
        /// Read from disk: kept while the selection stays on the entry. A preview of an
        /// open buffer is built afresh, so it follows the buffer's edits.
        from_disk: bool = false,
        /// The most lines it was built to show: a taller box needs it built again.
        rows: u32 = 0,
        first_line: u32 = 0,
        lines: []const []const u8 = &.{},
        /// Syntax spans per line, parallel to `lines`.
        spans: []const []const view.SemanticSpan = &.{},
        focus: ?u32 = null,
        /// A string literal.
        message: ?[]const u8 = null,

        /// Whether this is a disk preview of `e`, still good to show in `rows` lines.
        pub fn isDiskPreviewOf(pv: *const Preview, e: *const PickerEntry, rows: u32) bool {
            return pv.from_disk and e.doc == null and pv.rows == rows and pv.key_line == e.loc.line and
                std.mem.eql(u8, pv.key_path, e.loc.path);
        }

        pub fn deinit(pv: *Preview, gpa: Allocator) void {
            for (pv.lines) |l| gpa.free(l);
            gpa.free(pv.lines);
            for (pv.spans) |s| gpa.free(s);
            gpa.free(pv.spans);
            gpa.free(pv.key_path);
        }
    };

    pub fn setPreview(p: *Picker, pv: ?Preview) void {
        if (p.preview) |*old| old.deinit(p.gpa);
        p.preview = pv;
    }

    pub fn init(gpa: Allocator, title: []const u8, live: ?LiveKind, entries: []const PickerEntry) Picker {
        var p: Picker = .{
            .gpa = gpa,
            .title = gpa.dupe(u8, title) catch oom(),
            .live = live,
        };
        p.setEntries(entries);
        return p;
    }

    fn clearEntries(p: *Picker) void {
        for (p.entries.items) |e| {
            p.gpa.free(e.label);
            p.gpa.free(e.detail);
            p.gpa.free(e.loc.path);
            if (e.item_id) |id| p.gpa.free(id);
            if (e.icon_theme) |name| p.gpa.free(name);
        }
        p.entries.clearRetainingCapacity();
    }

    /// Replaces the entries, keeping the query and cursor (a picker still loading can
    /// already be typed into), then filters them.
    pub fn setEntries(p: *Picker, entries: []const PickerEntry) void {
        p.clearEntries();
        for (entries) |e| {
            p.entries.append(p.gpa, .{
                .label = p.gpa.dupe(u8, e.label) catch oom(),
                .detail = p.gpa.dupe(u8, e.detail) catch oom(),
                .loc = .{ .path = p.gpa.dupe(u8, e.loc.path) catch oom(), .line = e.loc.line, .col = e.loc.col },
                .doc = e.doc,
                .item_id = if (e.item_id) |id| p.gpa.dupe(u8, id) catch oom() else null,
                .theme = e.theme,
                .icon_theme = if (e.icon_theme) |name| p.gpa.dupe(u8, name) catch oom() else null,
            }) catch oom();
        }
        p.loading = false;
        p.refilter();
    }

    pub fn deinit(p: *Picker) void {
        p.gpa.free(p.title);
        p.query.deinit(p.gpa);
        p.clearEntries();
        p.entries.deinit(p.gpa);
        p.visible.deinit(p.gpa);
        p.setPreview(null);
        if (p.plugin_callback) |cb| p.gpa.free(cb.plugin_id);
    }

    /// Where the query asks to open the picked file, with `line_suffix`.
    pub fn querySuffix(p: *const Picker) ?LineSuffix {
        return if (p.line_suffix) splitLineSuffix(std.mem.trimEnd(u8, p.query.items, ":")) else null;
    }

    /// The part of the query items are matched against: without the `:line[:col]`, and the
    /// trailing `:` typed on the way to one, with `line_suffix`.
    fn matchedQuery(p: *const Picker) []const u8 {
        if (!p.line_suffix) return p.query.items;
        const query = std.mem.trimEnd(u8, p.query.items, ":");
        return if (splitLineSuffix(query)) |sfx| sfx.path else query;
    }

    pub fn refilter(p: *Picker) void {
        var q: [256]u8 = undefined;
        const query = p.matchedQuery();
        const n = @min(query.len, q.len);
        for (q[0..n], query[0..n]) |*o, c| o.* = std.ascii.toLower(c);
        p.visible.clearRetainingCapacity();
        if (p.live != null or n == 0) {
            for (0..p.entries.items.len) |i| p.visible.append(p.gpa, i) catch oom();
        } else {
            var scored: std.ArrayList(struct { score: i64, index: usize }) = .empty;
            defer scored.deinit(p.gpa);
            var hay: std.ArrayList(u8) = .empty;
            defer hay.deinit(p.gpa);
            for (p.entries.items, 0..) |e, i| {
                // The file picker's entries have no detail: no copy per entry and key.
                const text = if (e.detail.len == 0) e.label else blk: {
                    hay.clearRetainingCapacity();
                    hay.print(p.gpa, "{s} {s}", .{ e.label, e.detail }) catch oom();
                    break :blk hay.items;
                };
                if (names.fuzzyScore(text, q[0..n])) |s| scored.append(p.gpa, .{ .score = s, .index = i }) catch oom();
            }
            std.mem.sort(@TypeOf(scored.items[0]), scored.items, {}, struct {
                fn lessThan(_: void, a: @TypeOf(scored.items[0]), b: @TypeOf(scored.items[0])) bool {
                    return a.score > b.score or (a.score == b.score and a.index < b.index);
                }
            }.lessThan);
            for (scored.items) |s| p.visible.append(p.gpa, s.index) catch oom();
        }
        p.selected = 0;
        p.scroll = 0;
    }

    pub fn moveSelection(p: *Picker, delta: isize) void {
        const n = p.visible.items.len;
        if (n == 0) return;
        const d: i64 = delta;
        p.selected = @intCast(@mod(@as(i64, @intCast(p.selected)) + d, @as(i64, @intCast(n))));
        if (p.selected < p.scroll) {
            p.scroll = p.selected;
        } else if (p.selected >= p.scroll + p.rows) {
            p.scroll = p.selected + 1 - p.rows;
        }
    }

    /// Shows at most `rows` items, keeping the selection in sight.
    pub fn setRows(p: *Picker, rows: usize) void {
        p.rows = @max(rows, 1);
        if (p.selected >= p.scroll + p.rows) p.scroll = p.selected + 1 - p.rows;
    }

    /// The rows the list takes: all of `rows` while a live picker asks the index again or
    /// the entries are still loading, else as many as there are entries, so that what the
    /// query filters out (all of it, even) leaves the box as it was.
    pub fn listRows(p: *const Picker) usize {
        if (p.live != null or p.loading) return p.rows;
        return @min(p.rows, @max(p.entries.items.len, 1));
    }

    pub fn current(p: *const Picker) ?*const PickerEntry {
        if (p.selected >= p.visible.items.len) return null;
        return &p.entries.items[p.visible.items[p.selected]];
    }

    /// The picker the client is sent, allocated in `arena`. When `theme` is set, entries
    /// whose location is a file get the icon the theme gives that path.
    pub fn toView(p: *const Picker, arena: Allocator, theme: ?*const icon_themes.Theme) view.PickerView {
        const first = @min(p.scroll, p.visible.items.len);
        const last = @min(first + p.rows, p.visible.items.len);
        const items = arena.alloc(view.PickerItem, last - first) catch oom();
        for (items, p.visible.items[first..last]) |*o, i| {
            const e = p.entries.items[i];
            o.* = .{
                .label = e.label,
                .detail = e.detail,
                .icon = if (theme) |th| icon_themes.iconForPath(th, e.loc.path) else null,
            };
        }
        return .{
            .title = p.title,
            .query = p.query.items,
            .cursor_byte = @intCast(p.cursor),
            .items = items,
            .offset = @intCast(p.scroll),
            .selected = @intCast(p.selected),
            .total = @intCast(p.visible.items.len),
            .rows = @intCast(p.listRows()),
            .loading = p.loading,
            .preview = if (p.preview) |pv| .{
                .first_line = pv.first_line,
                .lines = pv.lines,
                .spans = pv.spans,
                .focus = pv.focus,
                .message = pv.message,
            } else null,
        };
    }
};

/// At most this much of a preview line is sent.
pub const preview_line_bytes = 512;

/// The first line of a preview of `rows` lines that shows `focus` a third of the way down.
fn previewStart(focus: u32, rows: u32) u32 {
    return focus -| rows / 3;
}

/// `line` without a trailing `\r`, cut to `preview_line_bytes` at a char boundary (owned).
fn previewLine(gpa: Allocator, line_in: []const u8) []const u8 {
    var line = std.mem.trimEnd(u8, line_in, "\r");
    if (line.len > preview_line_bytes) {
        var end: usize = preview_line_bytes;
        while (end > 0 and line[end] & 0xC0 == 0x80) end -= 1;
        line = line[0..end];
    }
    return gpa.dupe(u8, line) catch oom();
}

/// Fills `pv` with up to `rows` lines of `rope` around `line` (clamped to the last line).
pub fn previewRope(pv: *Picker.Preview, gpa: Allocator, rope: *const Rope, line: u32, rows: u32) void {
    const total = rope.maxPoint().row + 1;
    const focus = @min(line, total - 1);
    pv.first_line = previewStart(focus, rows);
    pv.focus = focus - pv.first_line;
    var lines: std.ArrayList([]const u8) = .empty;
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(gpa);
    var row = pv.first_line;
    while (row < total and row - pv.first_line < rows) : (row += 1) {
        scratch.clearRetainingCapacity();
        const start = rope.pointToOffset(.{ .row = row, .column = 0 });
        // A few bytes past the cut, so that `previewLine` can end it on a char boundary.
        var chunks = rope.chunksInRange(start, start + @min(rope.lineLen(row), preview_line_bytes + 4));
        while (chunks.next()) |chunk| scratch.appendSlice(gpa, chunk) catch oom();
        lines.append(gpa, previewLine(gpa, scratch.items)) catch oom();
    }
    pv.lines = lines.toOwnedSlice(gpa) catch oom();
}

/// `text_in` without its partial last line when `cut`, as `previewText` reads it.
fn previewTextSlice(text_in: []const u8, cut: bool) []const u8 {
    return if (cut) text_in[0..(std.mem.lastIndexOfScalar(u8, text_in, '\n') orelse 0)] else text_in;
}

/// Fills `pv` from `text`, the start of a file: up to `rows` lines around `line`. `cut` says
/// `text` stops before the file's end, so its last line may be partial and is left out.
pub fn previewText(pv: *Picker.Preview, gpa: Allocator, text_in: []const u8, cut: bool, line: u32, rows: u32) void {
    if (text_in.len == 0) {
        pv.message = "empty file";
        return;
    }
    const text = previewTextSlice(text_in, cut);
    if (std.mem.indexOfScalar(u8, text, 0) != null or !std.unicode.utf8ValidateSlice(text)) {
        pv.message = "binary file";
        return;
    }
    if (text.len == 0) {
        pv.message = "the first line is too long to preview";
        return;
    }
    const total: u32 = @intCast(std.mem.count(u8, text, "\n") + @intFromBool(text[text.len - 1] != '\n'));
    if (line >= total) {
        pv.message = "the line is too far into the file to preview";
        return;
    }
    pv.first_line = previewStart(line, rows);
    pv.focus = line - pv.first_line;
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    var row: u32 = 0;
    while (it.next()) |l| : (row += 1) {
        if (row >= total or row >= pv.first_line + rows) break;
        if (row >= pv.first_line) lines.append(gpa, previewLine(gpa, l)) catch oom();
    }
    pv.lines = lines.toOwnedSlice(gpa) catch oom();
}

/// Sets `pv.spans` from `raw` (highlight spans for lines starting at `pv.first_line`),
/// clipped to what each preview line holds, and frees `raw`.
pub fn setPreviewSpans(pv: *Picker.Preview, gpa: Allocator, raw: [][]view.SemanticSpan) void {
    var any = false;
    for (raw, 0..) |line_spans, i| {
        if (i >= pv.lines.len or pv.lines[i].len == 0) continue;
        const limit: u32 = @intCast(pv.lines[i].len);
        for (line_spans) |span| {
            if (span.start_byte < limit and span.start_byte < span.end_byte) any = true;
        }
    }
    if (!any) {
        syntax.freeLines(gpa, raw);
        return;
    }
    const out = gpa.alloc([]const view.SemanticSpan, pv.lines.len) catch oom();
    for (out, pv.lines, 0..) |*dst, line, i| {
        const src: []const view.SemanticSpan = if (i < raw.len) raw[i] else &.{};
        const limit: u32 = @intCast(line.len);
        var kept: std.ArrayList(view.SemanticSpan) = .empty;
        for (src) |span| {
            if (span.start_byte >= limit) continue;
            const end = @min(span.end_byte, limit);
            if (span.start_byte < end) kept.append(gpa, .{ .start_byte = span.start_byte, .end_byte = end, .kind = span.kind }) catch oom();
        }
        dst.* = kept.toOwnedSlice(gpa) catch oom();
    }
    syntax.freeLines(gpa, raw);
    pv.spans = out;
}

/// Highlights `pv`'s lines parsed from `text_in`, cut as `previewText` takes it, when
/// `lang` is supported and syntax highlighting is on.
pub fn highlightPreviewText(pv: *Picker.Preview, gpa: Allocator, text_in: []const u8, cut: bool, lang: ?syntax.LanguageId, options: syntax.SyntaxOptions) void {
    const language = lang orelse return;
    if (pv.lines.len == 0 or !options.enabled or !options.highlight) return;
    const text = previewTextSlice(text_in, cut);
    if (text.len == 0 or text.len > syntax.max_syntax_bytes) return;
    var rope: Rope = .fromSlice(gpa, text);
    defer rope.deinit(gpa);
    var syn: syntax.DocumentSyntax = .init(options);
    defer syn.deinit(gpa);
    syn.setLanguage(language);
    const job = syn.takeParseJob(gpa, &rope) orelse return;
    _ = syn.finishParse(job.run(gpa));
    const first = pv.first_line;
    const raw = syn.highlightLines(gpa, &rope, first, first +| @as(u32, @intCast(pv.lines.len)));
    setPreviewSpans(pv, gpa, raw);
}

/// What a view is waiting for.
/// What a save waiting for its formatting does once it has saved.
pub const SaveAfter = struct {
    /// Close the view (`:wq`).
    detach: bool,
};

pub const PendingNav = union(enum) {
    goto: NavCommand,
    document_symbols,
    files,
    hover: TextPoint,
    /// The cursor and document version a completion request was made for; stale answers
    /// are dropped.
    completion: struct { doc_id: DocumentId, version: clock.Global, anchor: TextPoint },
    /// Document and version snapshot at `:format` request time; stale edits are discarded.
    /// With `save`, the buffer is saved once the answer is in (`format_on_save`).
    format: struct { doc_id: DocumentId, version: clock.Global, save: ?SaveAfter = null },

    pub fn deinit(k: *PendingNav, gpa: Allocator) void {
        switch (k.*) {
            .format => |*f| f.version.deinit(gpa),
            .completion => |*c| c.version.deinit(gpa),
            else => {},
        }
    }
};

/// Per-view navigation state. Everything in it is owned and freed by `deinit`.
pub const NavState = struct {
    picker: ?Picker = null,
    popup: ?view.PopupView = null,
    jumps: JumpList,
    pending: ?struct { token: u64, kind: PendingNav } = null,

    pub fn init(gpa: Allocator) NavState {
        return .{ .jumps = .{ .gpa = gpa } };
    }

    pub fn deinit(n: *NavState) void {
        if (n.picker) |*p| p.deinit();
        if (n.popup) |pop| freePopup(n.jumps.gpa, pop);
        if (n.pending) |*p| p.kind.deinit(n.jumps.gpa);
        n.jumps.deinit();
        n.* = undefined;
    }

    pub fn freePopup(gpa: Allocator, pop: view.PopupView) void {
        for (pop.lines) |l| gpa.free(l);
        gpa.free(pop.lines);
        for (pop.spans) |s| gpa.free(s);
        gpa.free(pop.spans);
    }
};

/// Picker keys as `handle_picker_input` treats them.
pub const PickerAction = union(enum) {
    /// Redraw only.
    redraw,
    /// The query changed: a live picker requeries, a filtered one refilters.
    edited,
    close,
    accept: Location,
    /// The buffer picker's choice.
    switch_doc: DocumentId,
    /// A plugin picker's choice (caller frees `plugin_id` and `item_id`).
    plugin_select: struct { plugin_id: []u8, callback_id: u64, item_id: []u8 },
    /// A live picker's query changed and it needs a new job.
    requery,
    /// The `:theme` picker's choice.
    theme: ThemeChoice,
    /// The `:icons` picker's choice (caller frees the name).
    icon_theme: []u8,
};

const t = std.testing;

test "a path splits off the :line or :line:col it ends with" {
    try t.expectEqualDeep(LineSuffix{ .path = "src/a.py", .line = 34, .col = null }, splitLineSuffix("src/a.py:34").?);
    try t.expectEqualDeep(LineSuffix{ .path = "a.py", .line = 3, .col = 7 }, splitLineSuffix("a.py:3:7").?);
    // Only the last two numbers are the place.
    try t.expectEqualDeep(LineSuffix{ .path = "a:1", .line = 2, .col = 3 }, splitLineSuffix("a:1:2:3").?);
    try t.expectEqualDeep(LineSuffix{ .path = "a:x", .line = 2, .col = null }, splitLineSuffix("a:x:2").?);
    try t.expectEqual(null, splitLineSuffix("a.py"));
    try t.expectEqual(null, splitLineSuffix("a.py:"));
    try t.expectEqual(null, splitLineSuffix("a.py:+3"));
    try t.expectEqual(null, splitLineSuffix(":3"));
    try t.expectEqual(null, splitLineSuffix(":3:4"));
}

test "jump list goes back and forward" {
    var list: JumpList = .{ .gpa = t.allocator };
    defer list.deinit();
    const j = struct {
        fn f(row: u32) Jump {
            return .{ .doc = @fromBackingInt(1), .point = Point.init(row, 0) };
        }
    }.f;
    list.push(j(1));
    list.push(j(5));
    try t.expectEqual(j(5), list.back(j(9)).?);
    try t.expectEqual(j(1), list.back(j(5)).?);
    try t.expectEqual(@as(?Jump, null), list.back(j(1)));
    try t.expectEqual(j(5), list.forward().?);
    try t.expectEqual(j(9), list.forward().?);
    try t.expectEqual(@as(?Jump, null), list.forward());
    // A new jump drops the forward history.
    _ = list.back(j(9));
    list.push(j(5));
    try t.expectEqual(@as(?Jump, null), list.forward());
}

test "the picker filters and moves" {
    var p: Picker = .init(t.allocator, "results", null, &.{
        .{ .label = "main", .detail = "a.rs:1:1", .loc = .{ .path = "a.rs", .line = 0, .col = 0 } },
        .{ .label = "maintain", .detail = "b.rs:2:1", .loc = .{ .path = "b.rs", .line = 1, .col = 0 } },
        .{ .label = "unrelated", .detail = "c.rs:3:1", .loc = .{ .path = "c.rs", .line = 2, .col = 0 } },
    });
    defer p.deinit();
    try t.expectEqual(@as(usize, 3), p.visible.items.len);
    p.query.appendSlice(t.allocator, "main") catch oom();
    p.refilter();
    try t.expectEqual(@as(usize, 2), p.visible.items.len);
    try t.expectEqualStrings("main", p.entries.items[p.visible.items[0]].label);
    p.moveSelection(-1);
    try t.expectEqual(@as(usize, 1), p.selected);
    p.moveSelection(1);
    try t.expectEqual(@as(usize, 0), p.selected);
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const view_ = p.toView(arena_state.allocator(), null);
    try t.expectEqualStrings("main", view_.query);
    try t.expectEqual(@as(u32, 2), view_.total);
}

const testing = std.testing;

fn testPreview() Picker.Preview {
    return .{ .key_path = testing.allocator.dupe(u8, "a") catch unreachable, .key_line = 0 };
}

test "a file preview centers a third of the way down and stops at the file's end" {
    var pv = testPreview();
    defer pv.deinit(testing.allocator);
    previewText(&pv, testing.allocator, "0\n1\n2\n3\n4\n5\n6\n", false, 5, 6);
    try testing.expectEqual(@as(u32, 3), pv.first_line);
    try testing.expectEqual(@as(?u32, 2), pv.focus);
    try testing.expectEqual(@as(usize, 4), pv.lines.len);
    try testing.expectEqualStrings("6", pv.lines[3]);
}

test "a cut-off file drops its partial last line and says why it shows none" {
    var pv = testPreview();
    defer pv.deinit(testing.allocator);
    previewText(&pv, testing.allocator, "one\r\ntwo\nthr", true, 0, 8);
    try testing.expectEqual(@as(usize, 2), pv.lines.len);
    try testing.expectEqualStrings("one", pv.lines[0]);

    const cases = [_]struct { text: []const u8, cut: bool, line: u32, want: []const u8 }{
        .{ .text = "", .cut = false, .line = 0, .want = "empty file" },
        .{ .text = "a\x00b\n", .cut = false, .line = 0, .want = "binary file" },
        .{ .text = "\xff\xfe\n", .cut = false, .line = 0, .want = "binary file" },
        .{ .text = "a very long first line", .cut = true, .line = 0, .want = "the first line is too long to preview" },
        .{ .text = "a\nb\n", .cut = true, .line = 7, .want = "the line is too far into the file to preview" },
    };
    for (cases) |c| {
        var m = testPreview();
        defer m.deinit(testing.allocator);
        previewText(&m, testing.allocator, c.text, c.cut, c.line, 8);
        try testing.expectEqualStrings(c.want, m.message.?);
        try testing.expectEqual(@as(usize, 0), m.lines.len);
    }
}

test "a preview line is cut at a char boundary" {
    var long: [600]u8 = undefined;
    for (0..300) |i| @memcpy(long[i * 2 ..][0..2], "\u{e9}");
    const line = previewLine(testing.allocator, &long);
    defer testing.allocator.free(line);
    try testing.expectEqual(@as(usize, preview_line_bytes), line.len);
    try testing.expect(std.unicode.utf8ValidateSlice(line));
}

test "preview spans stop at the cut line, and plain previews have none" {
    var buf: [617]u8 = undefined;
    @memcpy(buf[0..3], "// ");
    @memset(buf[3..603], 'x');
    @memcpy(buf[603..], "\nfn main() {}\n");
    const text = buf[0..];

    var pv = testPreview();
    defer pv.deinit(testing.allocator);
    previewText(&pv, testing.allocator, text, false, 0, 8);
    highlightPreviewText(&pv, testing.allocator, text, false, .rust, .{});
    try testing.expectEqual(@as(usize, 2), pv.spans.len);
    try testing.expectEqual(@as(usize, preview_line_bytes), pv.lines[0].len);
    try testing.expect(pv.spans[0].len > 0);
    for (pv.spans[0]) |s| {
        try testing.expect(s.start_byte < s.end_byte);
        try testing.expect(s.end_byte <= preview_line_bytes);
    }
    try testing.expectEqual(@as(u32, preview_line_bytes), pv.spans[0][pv.spans[0].len - 1].end_byte);

    var plain = testPreview();
    defer plain.deinit(testing.allocator);
    previewText(&plain, testing.allocator, text, false, 0, 8);
    highlightPreviewText(&plain, testing.allocator, text, false, .rust, .{ .highlight = false });
    try testing.expectEqual(@as(usize, 0), plain.spans.len);
    highlightPreviewText(&plain, testing.allocator, text, false, null, .{});
    try testing.expectEqual(@as(usize, 0), plain.spans.len);
}
