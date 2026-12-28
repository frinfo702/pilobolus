//! Typst preview: compiles the Typst buffer being edited into PNG pages and shows them in
//! a read-only virtual buffer (opened in a split pane — a Rex pane when the `rex` plugin is
//! loaded), updating as the buffer changes, unsaved edits included.
//!
//! Each page is attached as an inline block image (`editor.set_block`) on its page heading
//! line, so the preview behaves like any other buffer and can be scrolled interactively.

const std = @import("std");
const Value = std.json.Value;
const pages = @import("pages.zig");

extern "pb" fn pb_host_call(op_ptr: u32, op_len: u32, req_ptr: u32, req_len: u32, out_ptr: u32, out_cap: u32) i32;
extern "pb" fn pb_host_take(out_ptr: u32, out_cap: u32) i32;

const gpa = std.heap.wasm_allocator;

/// Freed after every call; what outlives one is in `gpa`.
var call_arena: std.heap.ArenaAllocator = .init(gpa);

const max_pages: u32 = 50;
const page_max_cols: u16 = 100;
const page_max_rows: u16 = 60;
const cell_px = [2]u32{ 8, 16 };

const Settings = struct {
    /// The share of the terminal the preview split takes, in percent.
    width: u32 = 50,
    /// Pixels per inch of the page image.
    ppi: u32 = 144,
    /// Look for fonts installed on the system. Without them `typst` starts faster (by
    /// about 60 ms on a Mac) but has only its own fonts.
    system_fonts: bool = true,
};

var settings: Settings = .{};

const PageSlot = struct {
    block_id: ?u64 = null,
    hash: u64 = 0,
};

const PageFile = struct {
    page: u32,
    name: []const u8,
};

/// The preview shown, tracking the source Typst document and its virtual preview buffer.
const Preview = struct {
    view_id: u64,
    source_doc_id: u64,
    preview_doc_id: ?u64 = null,
    /// Owned.
    path: []u8,
    /// Per-page block id and PNG hash (index 0 = page 1).
    slots: std.ArrayList(PageSlot) = .empty,
    /// Source line -> compiled page mapping, updated on every render.
    page_map: pages.PageMap = .{},
    /// Whether `page_map` heading anchors need a lazy `typst eval` refresh on cursor sync.
    heading_pages_stale: bool = false,
    /// Current page for `:typst-preview-page` and cursor sync (1-based).
    page: u32 = 1,

    fn deinit(p: *Preview) void {
        gpa.free(p.path);
        p.slots.deinit(gpa);
        p.page_map.deinit(gpa);
    }
};

var preview: ?Preview = null;

export fn pb_abi_version() u32 {
    return 1;
}

export fn pb_alloc(len: u32) u32 {
    const b = gpa.alloc(u8, len) catch return 0;
    return @intFromPtr(b.ptr);
}

export fn pb_dealloc(ptr: u32, len: u32) void {
    gpa.free(@as([*]u8, @ptrFromInt(ptr))[0..len]);
}

/// Calls the host using `a`; the answer, or null when the call failed. `ok` is not checked.
fn callWith(a: std.mem.Allocator, op: []const u8, request: anytype) ?Value {
    const json = std.json.Stringify.valueAlloc(a, request, .{}) catch return null;
    var out = a.alloc(u8, 16 * 1024) catch return null;
    var n = pb_host_call(@intFromPtr(op.ptr), @intCast(op.len), @intFromPtr(json.ptr), @intCast(json.len), @intFromPtr(out.ptr), @intCast(out.len));
    if (n <= -2) {
        out = a.alloc(u8, @intCast(-n)) catch return null;
        n = pb_host_take(@intFromPtr(out.ptr), @intCast(out.len));
    }
    if (n <= 0) return null;
    return std.json.parseFromSliceLeaky(Value, a, out[0..@intCast(n)], .{}) catch null;
}

/// Calls the host; the answer, or null when the call failed. `ok` is not checked.
fn call(op: []const u8, request: anytype) ?Value {
    return callWith(call_arena.allocator(), op, request);
}

/// Calls the host using `a`; null when it refused.
fn hostWith(a: std.mem.Allocator, op: []const u8, request: anytype) ?Value {
    const answer = callWith(a, op, request) orelse return null;
    const ok = field(answer, "ok") orelse return null;
    return if (ok == .bool and ok.bool) answer else null;
}

/// Calls the host; null when it refused.
fn host(op: []const u8, request: anytype) ?Value {
    return hostWith(call_arena.allocator(), op, request);
}

fn field(v: Value, name: []const u8) ?Value {
    return if (v == .object) v.object.get(name) else null;
}

fn text(v: Value, name: []const u8) []const u8 {
    const f = field(v, name) orelse return "";
    return if (f == .string) f.string else "";
}

fn number(v: Value, name: []const u8) ?u64 {
    const f = field(v, name) orelse return null;
    return if (f == .integer) std.math.cast(u64, f.integer) else null;
}

fn status(view_id: u64, comptime fmt: []const u8, args: anytype) void {
    const msg = std.fmt.allocPrint(call_arena.allocator(), fmt, args) catch return;
    _ = host("ui.set_status", .{ .view_id = view_id, .text = msg });
}

/// The statusline says what keeps the page from being drawn, until it is drawn again.
fn setError(message: ?[]const u8) void {
    _ = host("ui.set_indicator", .{ .id = "typst-preview", .text = message, .level = "error" });
}

export fn pb_init(ptr: u32, len: u32) u64 {
    defer _ = call_arena.reset(.free_all);
    const raw = @as([*]const u8, @ptrFromInt(ptr))[0..len];
    if (std.json.parseFromSliceLeaky(Settings, call_arena.allocator(), raw, .{ .ignore_unknown_fields = true })) |s| {
        settings = s;
    } else |_| {}
    settings.width = std.math.clamp(settings.width, 10, 90);
    settings.ppi = std.math.clamp(settings.ppi, 24, 600);
    const typst_files = .{ .extensions = .{"typ"} };
    _ = host("ui.register_command", .{ .name = "typst-preview", .detail = "show or hide the scrollable preview buffer for this Typst file", .files = typst_files });
    _ = host("ui.register_command", .{ .name = "typst-preview-page", .detail = "jump to the next, previous or n-th page in the preview buffer", .files = typst_files });
    // Changes that land while a page compiles wait for it and come as one, so waiting for
    // more before the first adds only delay.
    _ = host("backend.watch_documents", .{ .extensions = .{"typ"}, .debounce_ms = 30 });
    return 0;
}

export fn pb_handle(ptr: u32, len: u32) u64 {
    defer _ = call_arena.reset(.free_all);
    const raw = @as([*]const u8, @ptrFromInt(ptr))[0..len];
    const event = std.json.parseFromSliceLeaky(Value, call_arena.allocator(), raw, .{}) catch return 0;
    const kind = text(event, "kind");
    if (std.mem.eql(u8, kind, "command")) {
        const view_id = number(event, "view_id") orelse return 0;
        const name = text(event, "name");
        if (std.mem.eql(u8, name, "typst-preview")) {
            openOrRefresh(view_id);
        } else if (std.mem.eql(u8, name, "typst-preview-page")) {
            turnPage(view_id, std.mem.trim(u8, text(event, "args"), " "));
        }
    } else if (std.mem.eql(u8, kind, "document_changed")) {
        const p = &(preview orelse return 0);
        if (number(event, "document_id") != p.source_doc_id) return 0;
        if (!render(p)) forget();
    } else if (std.mem.eql(u8, kind, "cursor_moved")) {
        const p = &(preview orelse return 0);
        const doc_id = number(event, "document_id") orelse return 0;
        if (p.preview_doc_id == doc_id) return 0;
        const line: u32 = @intCast(number(event, "line") orelse 0);
        if (doc_id == p.source_doc_id) {
            syncPageToLine(p, line);
        } else {
            const path = text(event, "path");
            if (!std.mem.endsWith(u8, path, ".typ")) return 0;
            const view_id = number(event, "view_id") orelse p.view_id;
            const owned = gpa.dupe(u8, path) catch return 0;
            gpa.free(p.path);
            p.path = owned;
            p.view_id = view_id;
            p.source_doc_id = doc_id;
            p.page = 0;
            if (!render(p)) {
                forget();
                return 0;
            }
            syncPageToLine(p, line);
        }
    } else if (std.mem.eql(u8, kind, "document_closed")) {
        const p = preview orelse return 0;
        const closed_id = number(event, "document_id") orelse return 0;
        if (closed_id == p.source_doc_id) forget();
    } else if (std.mem.eql(u8, kind, "virtual_buffer_closed")) {
        const p = &(preview orelse return 0);
        const closed_id = number(event, "document_id") orelse return 0;
        if (p.preview_doc_id == closed_id) {
            p.preview_doc_id = null;
            forget();
        }
    }
    return 0;
}

fn openOrRefresh(view_id: u64) void {
    const view = host("editor.get_active_view", .{ .view_id = view_id }) orelse return;
    const doc_id = number(view, "document_id") orelse return;
    const path = text(view, "path");
    if (!std.mem.endsWith(u8, path, ".typ")) {
        // Running `:typst-preview` from the preview buffer itself closes it.
        if (preview) |p| if (p.preview_doc_id == doc_id) return forget();
        return status(view_id, "typst-preview: not a Typst file", .{});
    }
    if (preview) |p| {
        if (p.source_doc_id == doc_id) return forget();
        forget();
    }
    const initial_line: u32 = @intCast(number(view, "line") orelse 0);
    const owned = gpa.dupe(u8, path) catch return;
    preview = .{ .view_id = view_id, .source_doc_id = doc_id, .path = owned };
    if (!render(&preview.?)) return forget();
    syncPageToLine(&preview.?, initial_line);
}

fn syncPageToLine(p: *Preview, line: u32) void {
    const pid = p.preview_doc_id orelse return;
    const total: u32 = @intCast(p.slots.items.len);
    if (total == 0) return;
    if (p.heading_pages_stale) {
        p.heading_pages_stale = false;
        if (host("editor.get_buffer_text", .{ .document_id = p.source_doc_id })) |buf| {
            const dir = std.fs.path.dirname(p.path) orelse "/";
            queryHeadingPages(call_arena.allocator(), p, dir, text(buf, "text"));
        }
    }
    const want = p.page_map.pageForLine(line, total);
    if (want == p.page) return;
    if (host("editor.set_cursor", .{ .document_id = pid, .line = want - 1, .col = 0 }) != null) {
        p.page = want;
    }
}

fn forget() void {
    if (preview) |*p| {
        if (p.preview_doc_id) |pid| {
            _ = host("editor.close_virtual_buffer", .{ .document_id = pid });
        }
        setError(null);
        p.deinit();
        preview = null;
    }
}

fn turnPage(view_id: u64, how: []const u8) void {
    const p = &(preview orelse return status(view_id, "typst-preview: no preview is open", .{}));
    const pid = p.preview_doc_id orelse return status(view_id, "typst-preview: no preview is open", .{});
    const total: u32 = @intCast(p.slots.items.len);
    if (total == 0) return status(view_id, "typst-preview: no pages", .{});
    const want = pages.wanted(p.page, how) catch |e| return switch (e) {
        error.NotAPage => status(view_id, "typst-preview-page: next, prev or a page number", .{}),
        error.PageZero => status(view_id, "typst-preview-page: pages start at 1", .{}),
    };
    const clamped = @min(want, total);
    if (host("editor.set_cursor", .{ .document_id = pid, .line = clamped - 1, .col = 0 }) == null) {
        return status(view_id, "typst-preview: preview buffer is not open", .{});
    }
    p.page = clamped;
    status(view_id, "typst-preview: page {d}/{d}", .{ clamped, total });
}

/// Compiles up to `max_pages` pages of the Typst buffer in a single `typst compile`
/// invocation and updates the virtual preview buffer and its block images.
fn render(p: *Preview) bool {
    const a = call_arena.allocator();
    const buffer = host("editor.get_buffer_text", .{ .document_id = p.source_doc_id }) orelse return false;
    const src_text = text(buffer, "text");
    p.page_map.update(gpa, src_text);
    const dir = std.fs.path.dirname(p.path) orelse "/";
    const ppi = std.fmt.allocPrint(a, "{d}", .{settings.ppi}) catch return false;
    const page_range = std.fmt.allocPrint(a, "1-{d}", .{max_pages}) catch return false;

    const common = [_][]const u8{ "compile", "--root", dir, "--format", "png", "--ppi", ppi, "--pages", page_range, "--diagnostic-format", "short" };
    const with_system_fonts = common ++ [_][]const u8{ "-", "{output_dir}/page-{p}.png" };
    const without_system_fonts = common ++ [_][]const u8{ "--ignore-system-fonts", "-", "{output_dir}/page-{p}.png" };
    const args: []const []const u8 = if (settings.system_fonts) &with_system_fonts else &without_system_fonts;
    const res = call("backend.exec", .{
        .command = "typst",
        .args = args,
        .stdin = src_text,
        .output_dir = true,
        // Leave headroom under the 15 s plugin watchdog for reading output pages and updating blocks.
        .timeout_ms = 8_000,
    }) orelse {
        setError("typst: host call failed");
        return p.preview_doc_id != null;
    };
    if (field(res, "ok")) |ok| if (ok != .bool or !ok.bool) {
        const why = text(res, "error");
        setError(std.fmt.allocPrint(a, "typst: {s}", .{why}) catch "typst failed");
        status(p.view_id, "typst-preview: cannot run typst: {s}", .{why});
        return p.preview_doc_id != null;
    };
    if (number(res, "exit_code") != 0) {
        setError(firstError(a, text(res, "stderr")));
        return true;
    }

    var page_files: std.ArrayList(PageFile) = .empty;
    if (field(res, "files")) |files_val| if (files_val == .array) {
        for (files_val.array.items) |item| {
            if (item != .string) continue;
            const page_num = parsePageNumber(item.string) orelse continue;
            page_files.append(a, .{ .page = page_num, .name = item.string }) catch return false;
        }
    };
    std.mem.sort(PageFile, page_files.items, {}, struct {
        fn lt(_: void, x: PageFile, y: PageFile) bool {
            return x.page < y.page;
        }
    }.lt);

    if (page_files.items.len == 0) {
        setError("typst: the document has no pages");
        return true;
    }

    // Build one heading line per page so each page's image attaches cleanly to its line
    // and the user can scroll freely across all pages.
    var buf_text: std.ArrayList(u8) = .empty;
    for (0..page_files.items.len) |i| {
        if (i > 0) buf_text.append(a, '\n') catch return false;
        const heading = std.fmt.allocPrint(a, "── Page {d}/{d} ──", .{ i + 1, page_files.items.len }) catch return false;
        buf_text.appendSlice(a, heading) catch return false;
    }

    const base = std.fs.path.basename(p.path);
    const title = std.fmt.allocPrint(a, "*typst-preview: {s}*", .{base}) catch "*typst-preview*";

    const vbuf = if (p.preview_doc_id) |pid|
        host("editor.open_virtual_buffer", .{
            .view_id = p.view_id,
            .document_id = pid,
            .title = title,
            .text = buf_text.items,
            .read_only = true,
            .split = false,
            .width = settings.width,
            .focus = false,
        })
    else
        host("editor.open_virtual_buffer", .{
            .view_id = p.view_id,
            .title = title,
            .text = buf_text.items,
            .read_only = true,
            .split = true,
            .width = settings.width,
            .focus = false,
        });

    const preview_doc_id = number(vbuf orelse return false, "document_id") orelse return false;
    // Updating existing blocks in place (`reset_blocks == false`) relies on `buf_text`
    // being byte-for-byte identical whenever the page count is unchanged: `open_virtual_buffer`
    // then leaves the document text untouched, preserving each block's line anchor. If
    // headings ever include page-specific content that can change at the same page count,
    // `reset_blocks` must be forced to `true` whenever `buf_text` changes.
    const reset_blocks = p.preview_doc_id != preview_doc_id or p.slots.items.len != page_files.items.len;
    p.preview_doc_id = preview_doc_id;

    if (reset_blocks) {
        _ = host("editor.remove_blocks", .{ .document_id = preview_doc_id });
        p.slots.clearRetainingCapacity();
        p.slots.resize(gpa, page_files.items.len) catch return false;
        @memset(p.slots.items, .{});
    }

    var read_err: ?[]const u8 = null;
    var page_arena: std.heap.ArenaAllocator = .init(gpa);
    defer page_arena.deinit();
    for (page_files.items, 0..) |pf, i| {
        defer _ = page_arena.reset(.retain_capacity);
        const pa = page_arena.allocator();
        const read_res = callWith(pa, "backend.read_output", .{ .name = pf.name, .encoding = "base64" }) orelse {
            if (read_err == null) read_err = std.fmt.allocPrint(a, "typst: failed to read page {d}", .{i + 1}) catch "typst: failed to read page";
            p.slots.items[i].hash = 0;
            continue;
        };
        if (field(read_res, "ok")) |ok| if (ok != .bool or !ok.bool) {
            if (read_err == null) {
                const why = text(read_res, "error");
                read_err = if (why.len > 0)
                    std.fmt.allocPrint(a, "typst: page {d}: {s}", .{ i + 1, why }) catch "typst: failed to read page"
                else
                    std.fmt.allocPrint(a, "typst: failed to read page {d}", .{i + 1}) catch "typst: failed to read page";
            }
            p.slots.items[i].hash = 0;
            continue;
        };
        const png = text(read_res, "data");
        if (png.len == 0) {
            if (read_err == null) read_err = std.fmt.allocPrint(a, "typst: page {d} image is empty", .{i + 1}) catch "typst: page image is empty";
            p.slots.items[i].hash = 0;
            continue;
        }
        const hash = std.hash.Wyhash.hash(0, png);
        if (!reset_blocks and p.slots.items[i].block_id != null and p.slots.items[i].hash == hash) continue;
        const dims = pageCells(png);
        const fallback = std.fmt.allocPrint(pa, "[page {d}]", .{i + 1}) catch "[page]";
        const line_item = .{
            .text = fallback,
            .style = "muted",
            .image = .{
                .png = png,
                .cols = dims.cols,
                .rows = dims.rows,
            },
        };
        const set_res = if (!reset_blocks and p.slots.items[i].block_id != null)
            hostWith(pa, "editor.set_block", .{
                .document_id = preview_doc_id,
                .id = p.slots.items[i].block_id.?,
                .line = @as(u32, @intCast(i)),
                .lines = .{line_item},
            })
        else
            hostWith(pa, "editor.set_block", .{
                .document_id = preview_doc_id,
                .line = @as(u32, @intCast(i)),
                .lines = .{line_item},
            });
        const block_id = number(set_res orelse {
            p.slots.items[i].hash = 0;
            continue;
        }, "id") orelse {
            p.slots.items[i].hash = 0;
            continue;
        };
        p.slots.items[i] = .{ .block_id = block_id, .hash = hash };
    }
    setError(read_err);

    p.heading_pages_stale = page_files.items.len > 1 and p.page_map.headings.items.len > 0;
    p.page = @min(p.page, @as(u32, @intCast(page_files.items.len)));
    return true;
}

fn parsePageNumber(name: []const u8) ?u32 {
    if (!std.mem.startsWith(u8, name, "page-") or !std.mem.endsWith(u8, name, ".png")) return null;
    const digits = name["page-".len .. name.len - ".png".len];
    return std.fmt.parseInt(u32, digits, 10) catch null;
}

/// Queries compiled heading page locations via `typst eval --in -` (similar to `typst-ide`'s
/// `jump_from_cursor` layout lookup). Silently falls back to `#pagebreak()` + proportional
/// mapping on older Typst versions or if evaluation fails.
fn queryHeadingPages(a: std.mem.Allocator, p: *Preview, dir: []const u8, src_text: []const u8) void {
    const expr = "query(heading).map(h => (level: h.level, page: h.location().page()))";
    const with_fonts = [_][]const u8{ "eval", "--root", dir, "--in", "-", expr };
    const without_fonts = [_][]const u8{ "eval", "--root", dir, "--ignore-system-fonts", "--in", "-", expr };
    const eval_args: []const []const u8 = if (settings.system_fonts) &with_fonts else &without_fonts;
    const res = call("backend.exec", .{
        .command = "typst",
        .args = eval_args,
        .stdin = src_text,
        .timeout_ms = 2_000,
    }) orelse return;
    if (field(res, "ok")) |ok| if (ok != .bool or !ok.bool) return;
    if (number(res, "exit_code") != 0) return;
    const stdout = text(res, "stdout");
    const parsed = std.json.parseFromSliceLeaky(Value, a, stdout, .{}) catch return;
    if (parsed != .array) return;
    var compiled: std.ArrayList(pages.PageMap.HeadingPage) = .empty;
    for (parsed.array.items) |item| {
        const lvl = number(item, "level") orelse continue;
        const pg = number(item, "page") orelse continue;
        compiled.append(a, .{
            .level = @intCast(@min(lvl, std.math.maxInt(u32))),
            .page = @intCast(@min(pg, std.math.maxInt(u32))),
        }) catch break;
    }
    p.page_map.applyHeadingPages(gpa, compiled.items);
}

/// Computes block image cell dimensions from the PNG IHDR header, keeping aspect ratio.
fn pageCells(b64: []const u8) struct { cols: u16, rows: u16 } {
    if (b64.len < 32) return .{ .cols = 80, .rows = 40 };
    var head: [24]u8 = undefined;
    std.base64.standard.Decoder.decode(&head, b64[0..32]) catch return .{ .cols = 80, .rows = 40 };
    if (!std.mem.eql(u8, head[0..8], "\x89PNG\r\n\x1a\n") or !std.mem.eql(u8, head[12..16], "IHDR")) {
        return .{ .cols = 80, .rows = 40 };
    }
    const w: u64 = @max(std.mem.readInt(u32, head[16..20], .big), 1);
    const h: u64 = @max(std.mem.readInt(u32, head[20..24], .big), 1);
    const cols: u64 = std.math.clamp((w + cell_px[0] - 1) / cell_px[0], 40, page_max_cols);
    const rows: u64 = (2 * h * cols * cell_px[0] + w * cell_px[1]) / (2 * w * cell_px[1]);
    return .{
        .cols = @intCast(cols),
        .rows = @intCast(std.math.clamp(rows, 10, page_max_rows)),
    };
}

/// The first diagnostic of `stderr` (`--diagnostic-format short`: `<stdin>:3:5: error: …`),
/// with `<stdin>` left out, for the statusline.
fn firstError(a: std.mem.Allocator, stderr: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, stderr, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "error:") == null) continue;
        const rest = if (std.mem.startsWith(u8, line, "<stdin>:")) line["<stdin>:".len..] else line;
        return std.fmt.allocPrint(a, "typst {s}", .{std.mem.trim(u8, rest, " \r")}) catch "typst: error";
    }
    return "typst: the document does not compile";
}
