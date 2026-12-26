//! Typst preview: shows a page of the Typst file being edited beside its text, and draws it
//! again as the buffer changes, unsaved edits included.
//!
//! Each change (`backend.watch_documents`) compiles the buffer with `typst compile - -`,
//! which reads it on standard input and writes the page as a PNG to standard output
//! (`backend.exec` with `stdin` and `stdout_encoding`), and the PNG goes to the view's
//! client (`ui.show_image`).

const std = @import("std");
const Value = std.json.Value;

extern "pb" fn pb_host_call(op_ptr: u32, op_len: u32, req_ptr: u32, req_len: u32, out_ptr: u32, out_cap: u32) i32;
extern "pb" fn pb_host_take(out_ptr: u32, out_cap: u32) i32;

const gpa = std.heap.wasm_allocator;

/// Freed after every call; what outlives one is in `gpa`.
var call_arena: std.heap.ArenaAllocator = .init(gpa);

const Settings = struct {
    /// The share of the terminal the page takes, in percent.
    width: u32 = 50,
    /// Pixels per inch of the page image.
    ppi: u32 = 144,
    /// Look for fonts installed on the system. Without them `typst` starts faster (by
    /// about 60 ms on a Mac) but has only its own fonts.
    system_fonts: bool = true,
};

var settings: Settings = .{};

/// The preview shown, in one view at a time.
const Preview = struct {
    view_id: u64,
    document_id: u64,
    /// Owned.
    path: []u8,
    /// 1-based.
    page: u32 = 1,
    /// Of the image last shown, to send no image that did not change.
    shown_hash: ?u64 = null,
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

/// Calls the host; the answer, or null when the call failed. `ok` is not checked.
fn call(op: []const u8, request: anytype) ?Value {
    const a = call_arena.allocator();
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

/// Calls the host; null when it refused.
fn host(op: []const u8, request: anytype) ?Value {
    const answer = call(op, request) orelse return null;
    const ok = field(answer, "ok") orelse return null;
    return if (ok == .bool and ok.bool) answer else null;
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
    _ = host("ui.register_command", .{ .name = "typst-preview", .detail = "show or hide the preview of this Typst file" });
    _ = host("ui.register_command", .{ .name = "typst-preview-page", .detail = "show the next, previous or n-th page: next | prev | <n>" });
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
            toggle(view_id);
        } else if (std.mem.eql(u8, name, "typst-preview-page")) {
            turnPage(view_id, std.mem.trim(u8, text(event, "args"), " "));
        }
    } else if (std.mem.eql(u8, kind, "document_changed")) {
        const p = &(preview orelse return 0);
        if (number(event, "document_id") != p.document_id) return 0;
        // Its view is gone (the client left), or `typst` is.
        if (!render(p, p.page)) close();
    } else if (std.mem.eql(u8, kind, "document_closed")) {
        const p = preview orelse return 0;
        if (number(event, "document_id") != p.document_id) return 0;
        close();
    } else if (std.mem.eql(u8, kind, "image_closed")) {
        // Its window was closed (a pane of a terminal multiplexer): the image is gone already.
        const p = preview orelse return 0;
        if (number(event, "view_id") != p.view_id) return 0;
        forget();
    }
    return 0;
}

fn toggle(view_id: u64) void {
    if (preview) |p| if (p.view_id == view_id) return close();
    const view = host("editor.get_active_view", .{ .view_id = view_id }) orelse return;
    const path = text(view, "path");
    if (!std.mem.endsWith(u8, path, ".typ")) return status(view_id, "typst-preview: not a Typst file", .{});
    close();
    const owned = gpa.dupe(u8, path) catch return;
    preview = .{ .view_id = view_id, .document_id = number(view, "document_id") orelse return gpa.free(owned), .path = owned };
    if (!render(&preview.?, 1)) close();
}

fn close() void {
    const p = preview orelse return;
    _ = host("ui.close_image", .{ .view_id = p.view_id });
    forget();
}

/// Drops the preview, its image already gone.
fn forget() void {
    const p = preview orelse return;
    setError(null);
    gpa.free(p.path);
    preview = null;
}

fn turnPage(view_id: u64, how: []const u8) void {
    const p = &(preview orelse return status(view_id, "typst-preview: no preview is shown", .{}));
    if (p.view_id != view_id) return status(view_id, "typst-preview: no preview is shown in this view", .{});
    const want: u32 = if (std.mem.eql(u8, how, "next") or how.len == 0)
        p.page + 1
    else if (std.mem.eql(u8, how, "prev"))
        @max(p.page, 2) - 1
    else
        std.fmt.parseInt(u32, how, 10) catch return status(view_id, "typst-preview-page: next, prev or a page number", .{});
    if (want == 0) return status(view_id, "typst-preview-page: pages start at 1", .{});
    if (want == p.page) return;
    const before = p.page;
    if (!render(p, want)) return;
    if (p.page == before) {
        status(view_id, "typst-preview: page {d} is the last", .{before});
    } else status(view_id, "typst-preview: page {d}", .{p.page});
}

/// Compiles page `page` of the previewed buffer and shows it. A page past the end shows
/// the last one: going back a page at a time a few times (the document got a little
/// shorter), then halving the gap. False when nothing could be compiled (no `typst`,
/// an unknown document).
fn render(p: *Preview, page: u32) bool {
    const a = call_arena.allocator();
    const buffer = host("editor.get_buffer_text", .{ .document_id = p.document_id }) orelse return false;
    // As `typst compile` run on the file: its directory is the project root, which
    // imports and absolute paths start from.
    const dir = std.fs.path.dirname(p.path) orelse "/";
    const ppi = std.fmt.allocPrint(a, "{d}", .{settings.ppi}) catch return false;
    var want = page;
    // The last page known to exist (0: none yet) and its image; the first known not to.
    var found: u32 = 0;
    var found_png: []const u8 = "";
    var missing: ?u32 = null;
    var tries: u32 = 0;
    const png = while (true) : (tries += 1) {
        const pages = std.fmt.allocPrint(a, "{d}", .{want}) catch return false;
        const common = [_][]const u8{ "compile", "--root", dir, "--format", "png", "--ppi", ppi, "--pages", pages, "--diagnostic-format", "short" };
        // The input and the output, `-` both.
        const with_system_fonts = common ++ [_][]const u8{ "-", "-" };
        const without_system_fonts = common ++ [_][]const u8{ "--ignore-system-fonts", "-", "-" };
        const args: []const []const u8 = if (settings.system_fonts) &with_system_fonts else &without_system_fonts;
        const res = call("backend.exec", .{
            .command = "typst",
            .args = args,
            .stdin = text(buffer, "text"),
            .stdout_encoding = "base64",
        }) orelse return false;
        if (field(res, "ok")) |ok| if (ok != .bool or !ok.bool) {
            const why = text(res, "error");
            setError(std.fmt.allocPrint(a, "typst: {s}", .{why}) catch "typst failed");
            status(p.view_id, "typst-preview: cannot run typst: {s}", .{why});
            return false;
        };
        if (number(res, "exit_code") != 0) {
            setError(firstError(a, text(res, "stderr")));
            return true;
        }
        const out = text(res, "stdout");
        if (out.len > 0) {
            found = want;
            found_png = out;
        } else {
            // No such page: the document is shorter.
            missing = want;
        }
        const end = missing orelse break out;
        if (found + 1 >= end) {
            if (found == 0) {
                setError("typst: the document has no pages");
                return true;
            }
            want = found;
            break found_png;
        }
        want = if (found == 0 and tries < 3) end - 1 else found + (end - found) / 2;
    };
    setError(null);
    p.page = want;
    const hash = std.hash.Wyhash.hash(0, png);
    if (p.shown_hash == hash) return true;
    if (host("ui.show_image", .{ .view_id = p.view_id, .png = png, .width = settings.width }) == null) {
        status(p.view_id, "typst-preview: the view cannot show the page", .{});
        return false;
    }
    p.shown_hash = hash;
    return true;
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
