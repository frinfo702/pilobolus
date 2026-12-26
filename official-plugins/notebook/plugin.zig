//! Jupyter notebooks: edits `.ipynb` files as cells, runs the cells of those and of
//! Python files in a Jupyter kernel (`bridge.py`), and shows their output under them.

const std = @import("std");
const nb = @import("notebook.zig");
const Value = std.json.Value;

extern "pb" fn pb_host_call(op_ptr: u32, op_len: u32, req_ptr: u32, req_len: u32, out_ptr: u32, out_cap: u32) i32;
extern "pb" fn pb_host_take(out_ptr: u32, out_cap: u32) i32;

const gpa = std.heap.wasm_allocator;

/// Freed after every call; what outlives one is in `gpa`.
var call_arena: std.heap.ArenaAllocator = .init(gpa);

const Kernel = struct { document_id: u64, process_id: u64 };
/// A cell waiting for output.
const Run = struct { request: u64, document_id: u64, process_id: u64, block: u64, form: nb.Form, view_id: u64 };

/// The kernel chosen for a buffer (`nb-kernel`), and in a notebook the block that carries it
/// until a save.
const Choice = struct { document_id: u64, kernel: []const u8 = "", block: ?u64 = null };

var kernels: std.ArrayList(Kernel) = .empty;
var choices: std.ArrayList(Choice) = .empty;
var runs: std.ArrayList(Run) = .empty;
/// The image shown beside a view (`ui.show_image`), and the output block it came from.
const Shown = struct { view_id: u64, document_id: u64, block: u64 };
var shown: std.ArrayList(Shown) = .empty;
var next_request: u64 = 1;

/// `plugins.notebook.settings`.
const Settings = struct {
    /// The running kernel in the statusline of its buffer's views.
    kernel_indicator: bool = true,
    /// A cell's image shown beside the text when the cell runs.
    images: bool = true,
    /// The share of the terminal the image takes, in percent.
    image_width: u32 = 50,
};
var settings: Settings = .{};
/// The cell cut or copied last; a cut one keeps what it was (`nb.isIdentity`).
var clipboard: ?struct { text: []const u8, kind: nb.Kind, form: nb.Form, identity: []const u8 = "" } = null;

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

/// Calls the host; null when it refused.
fn host(op: []const u8, request: anytype) ?Value {
    const a = call_arena.allocator();
    const json = std.json.Stringify.valueAlloc(a, request, .{}) catch return null;
    var out = a.alloc(u8, 16 * 1024) catch return null;
    var n = pb_host_call(@intFromPtr(op.ptr), @intCast(op.len), @intFromPtr(json.ptr), @intCast(json.len), @intFromPtr(out.ptr), @intCast(out.len));
    if (n <= -2) {
        out = a.alloc(u8, @intCast(-n)) catch return null;
        n = pb_host_take(@intFromPtr(out.ptr), @intCast(out.len));
    }
    if (n <= 0) return null;
    const answer = std.json.parseFromSliceLeaky(Value, a, out[0..@intCast(n)], .{}) catch return null;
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

fn number(v: Value, name: []const u8) u64 {
    const f = field(v, name) orelse return 0;
    return std.math.cast(u64, nb.int(f) orelse 0) orelse 0;
}

const commands = [_]struct { []const u8, []const u8 }{
    .{ "nb-run", "run the cell" },
    .{ "nb-run-next", "run the cell and go to the next" },
    .{ "nb-run-add", "run the cell and type in a new one below" },
    .{ "nb-run-all", "run every code cell" },
    .{ "nb-next", "go to the next cell" },
    .{ "nb-prev", "go to the previous cell" },
    .{ "nb-first", "go to the first cell" },
    .{ "nb-last", "go to the last cell" },
    .{ "nb-add", "add a code cell below" },
    .{ "nb-add-above", "add a code cell above" },
    .{ "nb-add-markdown", "add a markdown cell below" },
    .{ "nb-cut", "cut the cell" },
    .{ "nb-copy", "copy the cell" },
    .{ "nb-paste", "paste the cell below" },
    .{ "nb-paste-above", "paste the cell above" },
    .{ "nb-merge", "merge the cell with the one below" },
    .{ "nb-to-code", "make it a code cell" },
    .{ "nb-to-markdown", "make it a markdown cell" },
    .{ "nb-to-raw", "make it a raw cell" },
    .{ "nb-clear", "clear every output" },
    .{ "nb-output", "show the cell's whole output in a buffer" },
    .{ "nb-image", "show or hide the cell's image beside the text" },
    .{ "nb-open", "open the cell's image in the system's viewer" },
    .{ "nb-interrupt", "interrupt the kernel" },
    .{ "nb-restart", "restart the kernel" },
    .{ "nb-kernel", "select the kernel" },
};

const Binding = struct {
    keys: []const u8,
    command: ?[]const u8 = null,
    mode: ?[]const u8 = null,
    send: ?[]const u8 = null,
    label: ?[]const u8 = null,
};

/// As in JupyterLab, running a cell leaves its text.
const run_keys = [_]Binding{
    .{ .keys = "<S-ret>", .command = "nb-run-next", .mode = "cell" },
    .{ .keys = "<C-ret>", .command = "nb-run", .mode = "cell" },
    .{ .keys = "<A-ret>", .command = "nb-run-add", .mode = "normal" },
};

const normal_keys = run_keys ++ [_]Binding{
    .{ .keys = "<esc>", .mode = "cell" },
    .{ .keys = "<space>r", .command = "nb-run", .label = "run cell" },
    .{ .keys = "<space>R", .command = "nb-run-all", .label = "run all cells" },
    .{ .keys = "<space>a", .command = "nb-add", .label = "add cell below" },
    .{ .keys = "<space>m", .command = "nb-add-markdown", .label = "add markdown below" },
    .{ .keys = "<space>o", .command = "nb-output", .label = "show whole output" },
    .{ .keys = "<space>i", .command = "nb-image", .label = "show/hide image" },
    .{ .keys = "<space>I", .command = "nb-open", .label = "open image in viewer" },
    .{ .keys = "<space>c", .command = "nb-clear", .label = "clear outputs" },
    .{ .keys = "<space>x", .command = "nb-interrupt", .label = "interrupt kernel" },
    .{ .keys = "<space>0", .command = "nb-restart", .label = "restart kernel" },
    .{ .keys = "<space>k", .command = "nb-kernel", .label = "select kernel" },
};

/// JupyterLab's command mode, with Vim's `gg` and `G`.
const cell_keys = run_keys ++ [_]Binding{
    .{ .keys = "<ret>", .mode = "normal" },
    .{ .keys = "j", .command = "nb-next" },
    .{ .keys = "<down>", .command = "nb-next" },
    .{ .keys = "k", .command = "nb-prev" },
    .{ .keys = "<up>", .command = "nb-prev" },
    .{ .keys = "gg", .command = "nb-first" },
    .{ .keys = "G", .command = "nb-last" },
    .{ .keys = "a", .command = "nb-add-above" },
    .{ .keys = "b", .command = "nb-add" },
    .{ .keys = "x", .command = "nb-cut" },
    .{ .keys = "dd", .command = "nb-cut" },
    .{ .keys = "c", .command = "nb-copy" },
    .{ .keys = "v", .command = "nb-paste" },
    .{ .keys = "V", .command = "nb-paste-above" },
    .{ .keys = "M", .command = "nb-merge" },
    .{ .keys = "y", .command = "nb-to-code" },
    .{ .keys = "m", .command = "nb-to-markdown" },
    .{ .keys = "r", .command = "nb-to-raw" },
    .{ .keys = "z", .send = "u", .label = "undo" },
    .{ .keys = "u", .send = "u", .label = "undo" },
    .{ .keys = "o", .command = "nb-output" },
    .{ .keys = "I", .command = "nb-image" },
    .{ .keys = "s", .command = "write" },
    .{ .keys = "ii", .command = "nb-interrupt" },
    .{ .keys = "00", .command = "nb-restart" },
};

export fn pb_init(ptr: u32, len: u32) u64 {
    defer _ = call_arena.reset(.retain_capacity);
    if (len > 0) {
        const json = @as([*]const u8, @ptrFromInt(ptr))[0..len];
        // Settings that do not parse are left at their defaults.
        settings = std.json.parseFromSliceLeaky(Settings, call_arena.allocator(), json, .{ .ignore_unknown_fields = true }) catch .{};
    }
    _ = host("backend.register_format", .{ .extensions = [_][]const u8{"ipynb"}, .language = "python", .cells = .{
        .marker = nb.marker,
        .label = "[ ]",
        .comment = "# ",
        .plain = [_]struct { tag: []const u8, label: []const u8 }{
            .{ .tag = "[markdown]", .label = "Markdown" },
            .{ .tag = "[md]", .label = "Markdown" },
            .{ .tag = "[raw]", .label = "Raw" },
        },
    } });
    for (commands) |c| _ = host("ui.register_command", .{ .name = c[0], .detail = c[1] });
    _ = host("ui.register_mode", .{ .name = "cell", .label = "CELL", .section = nb.marker });
    _ = host("ui.register_keymap", .{ .mode = "cell", .bindings = &cell_keys });
    // A Python file is a notebook while it has a cell.
    const Files = struct { extensions: [1][]const u8, line_prefix: ?[]const u8 = null };
    for ([_]Files{ .{ .extensions = .{"ipynb"} }, .{ .extensions = .{"py"}, .line_prefix = nb.marker } }) |files| {
        _ = host("ui.register_keymap", .{ .mode = "normal", .files = files, .bindings = &normal_keys });
        for ([_][]const u8{ "insert", "select" }) |mode|
            _ = host("ui.register_keymap", .{ .mode = mode, .files = files, .bindings = &run_keys });
    }
    return 0;
}

export fn pb_handle(ptr: u32, len: u32) u64 {
    _ = call_arena.reset(.retain_capacity);
    const a = call_arena.allocator();
    const json = @as([*]const u8, @ptrFromInt(ptr))[0..len];
    const event = std.json.parseFromSliceLeaky(Value, a, json, .{}) catch return 0;
    const kind = text(event, "kind");

    // The format events are pure: they run in an instance of their own.
    if (std.mem.eql(u8, kind, "format_decode")) {
        const got = nb.decode(a, text(event, "text")) catch return 0;
        return reply(.{ .ok = true, .text = got.text, .blocks = got.blocks });
    }
    if (std.mem.eql(u8, kind, "format_encode")) {
        const Event = struct { text: []const u8, previous: []const u8, blocks: []const nb.Saved };
        const e = std.json.parseFromValueLeaky(Event, a, event, .{ .ignore_unknown_fields = true }) catch return 0;
        const got = nb.encode(a, e.text, e.previous, e.blocks) catch return 0;
        return reply(.{ .ok = true, .text = got.text, .blocks = got.blocks });
    }
    if (std.mem.eql(u8, kind, "command")) {
        command(text(event, "name"), number(event, "view_id")) catch status(number(event, "view_id"), "notebook: out of memory");
    } else if (std.mem.eql(u8, kind, "picker_select")) {
        choose(number(event, "view_id"), text(event, "item_id")) catch status(number(event, "view_id"), "notebook: out of memory");
    } else if (std.mem.eql(u8, kind, "process_output")) {
        output(number(event, "process_id"), text(event, "data")) catch {};
    } else if (std.mem.eql(u8, kind, "process_exit")) {
        exited(number(event, "process_id"));
    } else if (std.mem.eql(u8, kind, "image_closed")) {
        // Its window was closed: the image is gone already.
        forgetImage(number(event, "view_id"));
    }
    return 0;
}

fn reply(value: anytype) u64 {
    const json = std.json.Stringify.valueAlloc(call_arena.allocator(), value, .{}) catch return 0;
    // The host frees what it is handed, so it gets a copy of its own.
    const out = gpa.dupe(u8, json) catch return 0;
    return (@as(u64, @intFromPtr(out.ptr)) << 32) | out.len;
}

fn status(view_id: u64, message: []const u8) void {
    _ = host("ui.set_status", .{ .view_id = view_id, .text = message });
}

/// The view's buffer and where its cursor is.
const Here = struct {
    view_id: u64,
    document_id: u64,
    line: u32,
    cells: []const nb.Cell,
    text: []const u8,
    form: nb.Form,
    path: []const u8,
};

fn here(view_id: u64) !?Here {
    const a = call_arena.allocator();
    const view = host("editor.get_active_view", .{ .view_id = view_id }) orelse return null;
    const document_id = number(view, "document_id");
    const buffer = host("editor.get_buffer_text", .{ .document_id = document_id }) orelse return null;
    const source = text(buffer, "text");
    const form: nb.Form = .of(text(view, "path"));
    return .{
        .view_id = view_id,
        .document_id = document_id,
        .line = @intCast(number(view, "line")),
        .cells = try nb.parse(a, source, form),
        .text = source,
        .form = form,
        .path = text(view, "path"),
    };
}

fn command(name: []const u8, view_id: u64) !void {
    const h = try here(view_id) orelse return;
    const current = nb.cellAt(h.cells, h.line);
    // An image whose output went, by an edit before or by this command, goes too.
    prune(h.document_id);
    defer prune(h.document_id);

    if (std.mem.startsWith(u8, name, "nb-run") and !std.mem.eql(u8, name, "nb-run-all")) {
        const i = current orelse return status(view_id, "not in a cell");
        run(h, h.cells[i], 0);
        if (std.mem.eql(u8, name, "nb-run-add")) {
            _ = try insert(h, h.cells[i].end, new_code);
            _ = host("ui.set_mode", .{ .view_id = view_id, .mode = "insert" });
        } else if (std.mem.eql(u8, name, "nb-run-next")) {
            if (i + 1 < h.cells.len) move(h, i + 1) else _ = try insert(h, h.cells[i].end, new_code);
        }
    } else if (std.mem.eql(u8, name, "nb-run-all")) {
        // Its cells share a batch, which stops at the first that fails.
        const batch = next_request;
        for (h.cells) |c| run(h, c, batch);
    } else if (std.mem.eql(u8, name, "nb-next")) {
        move(h, if (current) |i| i + 1 else 0);
    } else if (std.mem.eql(u8, name, "nb-prev")) {
        const i = current orelse return;
        move(h, i -| 1);
    } else if (std.mem.eql(u8, name, "nb-first")) {
        move(h, 0);
    } else if (std.mem.eql(u8, name, "nb-last")) {
        move(h, h.cells.len -| 1);
    } else if (std.mem.startsWith(u8, name, "nb-add") or std.mem.startsWith(u8, name, "nb-paste")) {
        const pasted = if (std.mem.startsWith(u8, name, "nb-paste")) blk: {
            const got = clipboard orelse return status(view_id, "no cell was cut or copied");
            // ponytail: its lines would need commenting out, or back in.
            if (got.form != h.form and got.kind != .code) return status(view_id, "only code cells paste between a notebook and a script");
            break :blk got;
        } else null;
        const cell = if (pasted) |got| got.text else if (!std.mem.endsWith(u8, name, "markdown"))
            new_code
        else if (h.form == .notebook) "# %% [markdown]\n\n" else "# %% [markdown]\n# \n";
        const above = std.mem.endsWith(u8, name, "above");
        const at: u32 = if (current) |i| (if (above) h.cells[i].head else h.cells[i].end) else if (above) 0 else std.math.maxInt(u32);
        const head = try insert(h, at, cell) orelse return;
        // A cut cell goes back with its id and attachments, once: a second paste is a copy.
        if (pasted) |got| if (got.identity.len > 0 and h.form == .notebook) {
            _ = host("editor.set_block", .{ .document_id = h.document_id, .line = head, .until = nb.marker, .data = got.identity });
            gpa.free(got.identity);
            clipboard.?.identity = "";
        };
    } else if (std.mem.eql(u8, name, "nb-cut") or std.mem.eql(u8, name, "nb-copy")) {
        const i = current orelse return status(view_id, "not in a cell");
        const cut = std.mem.eql(u8, name, "nb-cut");
        var identity: []const u8 = "";
        if (cut and h.form == .notebook) {
            const head = h.cells[i].head;
            // Refused when too large for one reply: cutting then would lose the id and attachments.
            const got = host("editor.get_blocks", .{ .document_id = h.document_id, .from = head, .to = head + 1 }) orelse
                return status(view_id, "the cell's output and attachments are too large to cut (:nb-clear removes outputs)");
            for (field(got, "blocks").?.array.items) |b| if (nb.isIdentity(text(b, "data"))) {
                identity = text(b, "data");
            };
        }
        // Computed first: once the clipboard owns `kept`, nothing here may fail.
        const removal = if (cut) try nb.removeCell(call_arena.allocator(), h.text, h.cells[i]) else undefined;
        const kept = try gpa.dupe(u8, identity);
        errdefer gpa.free(kept);
        const copy = try gpa.dupe(u8, try nb.cellText(call_arena.allocator(), h.text, h.cells[i]));
        if (clipboard) |old| {
            gpa.free(old.text);
            gpa.free(old.identity);
        }
        clipboard = .{ .text = copy, .kind = h.cells[i].kind, .form = h.form, .identity = kept };
        if (!cut) return status(view_id, "copied the cell");
        // The one after it moves up; the last one leaves the one before.
        const line = if (i + 1 < h.cells.len) h.cells[i].head + 1 else if (i > 0) h.cells[i - 1].head + 1 else 0;
        if (edit(h, &.{removal})) place(h, line, 0);
    } else if (std.mem.eql(u8, name, "nb-merge")) {
        const i = current orelse return status(view_id, "not in a cell");
        if (i + 1 >= h.cells.len) return status(view_id, "no cell below");
        const next = h.cells[i + 1];
        if (next.kind != h.cells[i].kind) return status(view_id, "the cell below is of another kind");
        _ = edit(h, &.{.{ .start = .{ .line = next.head }, .end = .{ .line = next.head + 1 }, .new_text = "" }});
    } else if (std.mem.startsWith(u8, name, "nb-to-")) {
        const i = current orelse return status(view_id, "not in a cell");
        const to = std.meta.stringToEnum(nb.Kind, name["nb-to-".len..]) orelse return;
        if (!edit(h, try nb.convertCell(call_arena.allocator(), h.text, h.cells[i], to, h.form))) return;
        if (to != .code) for (outputBlocks(h, h.cells[i].head, h.cells[i].end, false)) |b| {
            _ = host("editor.remove_blocks", .{ .document_id = h.document_id, .id = number(b, "id") });
        };
    } else if (std.mem.eql(u8, name, "nb-clear")) {
        for (outputBlocks(h, 0, std.math.maxInt(u32), false)) |b| _ = host("editor.remove_blocks", .{ .document_id = h.document_id, .id = number(b, "id") });
        forget(h.document_id);
    } else if (std.mem.eql(u8, name, "nb-image")) {
        const i = current orelse return status(view_id, "not in a cell");
        try toggleImage(h, h.cells[i]);
    } else if (std.mem.eql(u8, name, "nb-output") or std.mem.eql(u8, name, "nb-open")) {
        const i = current orelse return status(view_id, "not in a cell");
        try show(h, h.cells[i], std.mem.eql(u8, name, "nb-open"));
    } else if (std.mem.eql(u8, name, "nb-interrupt")) {
        const k = kernelOf(h.document_id) orelse return status(view_id, "no kernel is running");
        send(k.process_id, .{ .op = "interrupt" });
    } else if (std.mem.eql(u8, name, "nb-restart")) {
        const k = kernelOf(h.document_id) orelse return status(view_id, "no kernel is running");
        _ = host("backend.process_kill", .{ .process_id = k.process_id });
        drop(k.process_id);
        status(view_id, "kernel stopped; the next run starts a new one");
    } else if (std.mem.eql(u8, name, "nb-kernel")) {
        const args = [_][]const u8{ "-c", launcher, bridge, "--list", workspaceRoot() };
        // Where the kernel would start, for its .venv.
        const dir = std.fs.path.dirname(h.path) orelse "";
        const in_dir = if (dir.len > 0) host("backend.exec", .{ .command = "python3", .args = args, .cwd = dir }) else null;
        const listed = in_dir orelse host("backend.exec", .{ .command = "python3", .args = args }) orelse
            return status(view_id, "cannot run python3 (is the plugin allowed to run it?)");
        const items = std.json.parseFromSliceLeaky(Value, call_arena.allocator(), text(listed, "stdout"), .{}) catch
            return status(view_id, "cannot list the kernels");
        _ = host("ui.open_picker", .{ .view_id = view_id, .title = "kernel", .callback_id = @as(u64, 1), .items = items });
    }
}

/// A kernel picked in `nb-kernel`'s picker: `{"kernel": …, "kernelspec": {…}}`.
fn choose(view_id: u64, item: []const u8) !void {
    const a = call_arena.allocator();
    const h = try here(view_id) orelse return;
    const picked = std.json.parseFromSliceLeaky(Value, a, item, .{}) catch return;
    const spec = field(picked, "kernelspec") orelse return;
    const c = choiceOf(h.document_id) orelse blk: {
        try choices.append(gpa, .{ .document_id = h.document_id });
        break :blk &choices.items[choices.items.len - 1];
    };
    // ponytail: on the first cell's marker, so cutting that cell before a save loses it;
    // a block on no line would keep it.
    if (h.form == .notebook) {
        // The earlier choice goes, wherever its cell moved, unless a save gave its block a
        // new cell's id in its place.
        if (c.block) |id| if (lineOf(h, id)) |line| {
            const got = host("editor.get_blocks", .{ .document_id = h.document_id, .from = line, .to = line + 1 }) orelse
                return status(view_id, "cannot pick again: the cell the kernel was picked on has too large outputs and attachments");
            for (field(got, "blocks").?.array.items) |b| if (number(b, "id") == id and nb.isKernelspec(text(b, "data"))) {
                _ = host("editor.remove_blocks", .{ .document_id = h.document_id, .id = id });
            };
        };
        const data = try std.json.Stringify.valueAlloc(a, .{ .kernelspec = spec }, .{});
        const set = host("editor.set_block", .{ .document_id = h.document_id, .line = @as(u32, 0), .until = nb.marker, .data = data });
        c.block = if (set) |got| number(got, "id") else null;
    }
    const kernel = try gpa.dupe(u8, text(picked, "kernel"));
    gpa.free(c.kernel);
    c.kernel = kernel;
    if (kernelOf(h.document_id)) |k| {
        _ = host("backend.process_kill", .{ .process_id = k.process_id });
        drop(k.process_id);
    }
    status(view_id, try std.fmt.allocPrint(a, "kernel: {s}; the next run starts it", .{text(spec, "display_name")}));
}

/// The row of block `id`, read without any block's data.
fn lineOf(h: Here, id: u64) ?u32 {
    const all = host("editor.get_blocks", .{ .document_id = h.document_id, .data = false }) orelse return null;
    for (field(all, "blocks").?.array.items) |b| if (number(b, "id") == id) return @intCast(number(b, "line"));
    return null;
}

fn choiceOf(document_id: u64) ?*Choice {
    for (choices.items) |*c| if (c.document_id == document_id) return c;
    return null;
}

fn workspaceRoot() []const u8 {
    const info = host("editor.get_server_info", .{}) orelse return "";
    return text(info, "workspace_root");
}

/// Runs `bridge` with its arguments after it, which it needs to run itself again.
const launcher = "import sys; exec(sys.argv[1])";
const bridge = @embedFile("bridge.py");
const running: nb.Line = .{ .text = "└ [*] running…", .style = .muted };
const new_code = nb.marker ++ "\n\n";

fn move(h: Here, cell: usize) void {
    if (cell >= h.cells.len) return;
    const c = h.cells[cell];
    place(h, @min(c.head + 1, c.end -| 1), 0);
}

fn place(h: Here, line: u32, col: u32) void {
    _ = host("editor.set_cursor", .{ .view_id = h.view_id, .line = line, .col = col });
}

/// Whether the buffer changed.
fn edit(h: Here, edits: []const nb.Edit) bool {
    return edits.len > 0 and host("editor.apply_edits", .{ .document_id = h.document_id, .edits = edits }) != null;
}

/// Puts a cell at row `at` and the cursor in it, after a comment mark; its marker's row.
fn insert(h: Here, at: u32, cell: []const u8) !?u32 {
    const got = try nb.insertCell(call_arena.allocator(), h.text, at, cell);
    if (!edit(h, &.{got.edit})) return null;
    place(h, got.head + 1, if (h.form == .script and std.mem.startsWith(u8, cell, "# %% [")) 2 else 0);
    return got.head;
}

fn kernelOfProcess(process_id: u64) ?Kernel {
    for (kernels.items) |k| if (k.process_id == process_id) return k;
    return null;
}

/// Names the buffer's running kernel in its views' statusline; null clears it.
fn indicate(document_id: u64, name: ?[]const u8) void {
    if (!settings.kernel_indicator) return;
    const label = if (name) |n| std.fmt.allocPrint(call_arena.allocator(), "kernel: {s}", .{n}) catch return else null;
    _ = host("ui.set_indicator", .{ .id = "kernel", .text = label, .document_id = document_id });
}

fn kernelOf(document_id: u64) ?Kernel {
    for (kernels.items) |k| if (k.document_id == document_id) return k;
    return null;
}

// ponytail: one kernel per buffer, kept until the server stops; the host tells plugins
// nothing about closed buffers yet.
fn kernelFor(h: Here) ?Kernel {
    if (kernelOf(h.document_id)) |k| return k;
    const chosen = if (choiceOf(h.document_id)) |c| c.kernel else "";
    const args = [_][]const u8{ "-u", "-c", launcher, bridge, chosen, workspaceRoot(), h.path };
    // In the notebook's folder, as Jupyter starts it; the workspace root where the plugin
    // may not go there.
    const dir = std.fs.path.dirname(h.path) orelse "";
    const in_dir = if (dir.len > 0) host("backend.spawn", .{ .command = "python3", .args = args, .cwd = dir }) else null;
    const spawned = in_dir orelse host("backend.spawn", .{ .command = "python3", .args = args }) orelse return null;
    const k: Kernel = .{ .document_id = h.document_id, .process_id = number(spawned, "process_id") };
    kernels.append(gpa, k) catch return null;
    return k;
}

fn send(process_id: u64, message: anytype) void {
    const a = call_arena.allocator();
    const json = std.json.Stringify.valueAlloc(a, message, .{}) catch return;
    const line = std.mem.concat(a, u8, &.{ json, "\n" }) catch return;
    _ = host("backend.process_write", .{ .process_id = process_id, .data = line });
}

/// The output blocks on rows `from` to `to`, with their data only when asked: all of it
/// may not fit in one reply. A block that carries what a cell is has no badge.
fn outputBlocks(h: Here, from: u32, to: u32, data: bool) []const Value {
    const got = host("editor.get_blocks", .{ .document_id = h.document_id, .from = from, .to = to, .data = data }) orelse return &.{};
    const all = field(got, "blocks") orelse return &.{};
    var out: std.ArrayList(Value) = .empty;
    for (all.array.items) |b| {
        if (text(b, "badge").len == 0) continue;
        out.append(call_arena.allocator(), b) catch break;
    }
    return out.items;
}

fn run(h: Here, c: nb.Cell, batch: u64) void {
    if (c.kind != .code or std.mem.trim(u8, c.source, " \t\r\n").len == 0) return;
    const k = kernelFor(h) orelse return status(h.view_id, "cannot start python3 (is the plugin allowed to run it?)");
    const old = outputBlocks(h, c.head, c.end, false);
    for (old) |b| _ = host("editor.remove_blocks", .{ .document_id = h.document_id, .id = number(b, "id") });
    const set = host("editor.set_block", .{
        .document_id = h.document_id,
        .line = c.head,
        .until = nb.marker,
        .badge = "[*]",
        .lines = if (h.form == .script) &[_]nb.Line{running} else &.{},
    }) orelse return;
    const request = next_request;
    next_request += 1;
    // The image this view shows from the cell's old output is now the new output's, to
    // replace or close when it is done; other views get no new one, so theirs closes
    // (`prune`).
    for (shown.items) |*s| for (old) |b| if (s.view_id == h.view_id and s.block == number(b, "id")) {
        s.block = number(set, "id");
    };
    runs.append(gpa, .{ .request = request, .document_id = h.document_id, .process_id = k.process_id, .block = number(set, "id"), .form = h.form, .view_id = h.view_id }) catch return;
    send(k.process_id, .{ .op = "execute", .id = request, .code = c.source, .batch = batch, .view_id = h.view_id });
}

fn output(process_id: u64, line: []const u8) !void {
    const a = call_arena.allocator();
    const message = try std.json.parseFromSliceLeaky(Value, a, line, nb.keep_numbers);
    // `"kernel": null`: it stopped (died, or failed to start).
    if (field(message, "kernel")) |name| if (kernelOfProcess(process_id)) |k|
        indicate(k.document_id, if (name == .string) name.string else null);
    if (field(message, "status") != null) return status(number(message, "view_id"), text(message, "status"));
    const request = number(message, "id");
    const i = for (runs.items, 0..) |r, i| {
        if (r.request == request and r.process_id == process_id) break i;
    } else return;
    const r = runs.items[i];
    const done = if (field(message, "done")) |d| d == .bool and d.bool else false;
    if (done) _ = runs.swapRemove(i);
    const outputs = field(message, "outputs") orelse return;
    const count = field(message, "count") orelse .null;
    var rows = try nb.render(a, outputs.array.items, count, false, r.form);
    if (!done and r.form == .script) rows = try std.mem.concat(a, nb.Line, &.{ rows[0 .. rows.len - 1], &.{running} });
    // Keeps its place: the line given here is ignored for an existing block.
    _ = host("editor.set_block", .{
        .document_id = r.document_id,
        .id = r.block,
        .line = @as(u32, 0),
        .until = nb.marker,
        .badge = if (done) try nb.badge(a, count) else "[*]",
        .lines = rows,
        .data = try std.json.Stringify.valueAlloc(a, .{ .execution_count = count, .outputs = outputs }, .{}),
    });
    if (!done) return;
    // The earlier output's image, now this block's (`run`), goes unless this one replaced it.
    const replaced = settings.images and try showImage(r.view_id, r.document_id, r.block, outputs.array.items);
    if (!replaced) if (shownIn(r.view_id)) |s| if (s.block == r.block) closeImage(r.view_id);
}

fn shownIn(view_id: u64) ?Shown {
    for (shown.items) |s| if (s.view_id == view_id) return s;
    return null;
}

/// Shows the cell's image, or takes it away when it is the one shown.
fn toggleImage(h: Here, c: nb.Cell) !void {
    const a = call_arena.allocator();
    for (outputBlocks(h, c.head, c.end, true)) |b| {
        const data = std.json.parseFromSliceLeaky(Value, a, text(b, "data"), nb.keep_numbers) catch continue;
        const outputs = field(data, "outputs") orelse continue;
        if (try nb.image(a, outputs.array.items) == null) continue;
        if (shownIn(h.view_id)) |s| if (s.block == number(b, "id")) return closeImage(h.view_id);
        _ = try showImage(h.view_id, h.document_id, number(b, "id"), outputs.array.items);
        return;
    }
    status(h.view_id, "the cell has no image");
}

/// Shows the first image of `outputs` beside the view, with the kitty graphics protocol.
/// A terminal without it says so in its statusline. False when nothing was shown.
fn showImage(view_id: u64, document_id: u64, block: u64, outputs: []const Value) !bool {
    const a = call_arena.allocator();
    const found = try nb.image(a, outputs) orelse return false;
    if (!std.mem.eql(u8, found.kind, "png")) {
        status(view_id, "only PNG images show in the terminal; :nb-open opens this one in the system's viewer");
        return false;
    }
    const png = try nb.compactBase64(a, found.base64);
    const width = std.math.clamp(settings.image_width, 10, 90);
    if (host("ui.show_image", .{ .view_id = view_id, .png = png, .width = width }) == null) {
        status(view_id, "the image cannot be shown (:nb-open opens it in the system's viewer)");
        return false;
    }
    for (shown.items) |*s| if (s.view_id == view_id) {
        s.* = .{ .view_id = view_id, .document_id = document_id, .block = block };
        return true;
    };
    try shown.append(gpa, .{ .view_id = view_id, .document_id = document_id, .block = block });
    return true;
}

/// Closes the images of the buffer's output blocks that are gone.
fn prune(document_id: u64) void {
    const any = for (shown.items) |s| {
        if (s.document_id == document_id) break true;
    } else false;
    if (!any) return;
    const got = host("editor.get_blocks", .{ .document_id = document_id, .data = false }) orelse return;
    const blocks = field(got, "blocks") orelse return;
    var i = shown.items.len;
    while (i > 0) {
        i -= 1;
        const s = shown.items[i];
        if (s.document_id != document_id) continue;
        for (blocks.array.items) |b| {
            if (number(b, "id") == s.block) break;
        } else closeImage(s.view_id);
    }
}

/// Closes the images of output block `block`.
fn closeImagesOf(block: u64) void {
    var i = shown.items.len;
    while (i > 0) {
        i -= 1;
        if (shown.items[i].block == block) closeImage(shown.items[i].view_id);
    }
}

fn closeImage(view_id: u64) void {
    _ = host("ui.close_image", .{ .view_id = view_id });
    forgetImage(view_id);
}

fn forgetImage(view_id: u64) void {
    for (shown.items, 0..) |s, i| if (s.view_id == view_id) {
        _ = shown.swapRemove(i);
        return;
    };
}

fn show(h: Here, c: nb.Cell, open: bool) !void {
    const a = call_arena.allocator();
    for (outputBlocks(h, c.head, c.end, true)) |b| {
        const data = std.json.parseFromSliceLeaky(Value, a, text(b, "data"), nb.keep_numbers) catch continue;
        const outputs = field(data, "outputs") orelse continue;
        if (open) {
            const found = try nb.image(a, outputs.array.items) orelse continue;
            const k = kernelFor(h) orelse return;
            return send(k.process_id, .{ .op = "open", .view_id = h.view_id, .kind = found.kind, .base64 = found.base64 });
        }
        var all: std.ArrayList(u8) = .empty;
        for (try nb.render(a, outputs.array.items, field(data, "execution_count") orelse .null, true, .notebook)) |row| {
            try all.appendSlice(a, row.text);
            try all.append(a, '\n');
        }
        _ = host("editor.open_virtual_buffer", .{ .view_id = h.view_id, .title = "*output*", .text = all.items });
        return;
    }
    status(h.view_id, if (open) "the cell has no image" else "the cell has no output");
}

fn forget(document_id: u64) void {
    var i = runs.items.len;
    while (i > 0) {
        i -= 1;
        if (runs.items[i].document_id == document_id) _ = runs.swapRemove(i);
    }
}

fn drop(process_id: u64) void {
    for (kernels.items, 0..) |k, i| if (k.process_id == process_id) {
        indicate(k.document_id, null);
        _ = kernels.swapRemove(i);
        break;
    };
    var i = runs.items.len;
    while (i > 0) {
        i -= 1;
        const r = runs.items[i];
        if (r.process_id != process_id) continue;
        _ = host("editor.set_block", .{
            .document_id = r.document_id,
            .id = r.block,
            .line = @as(u32, 0),
            .until = nb.marker,
            .badge = "[ ]",
            .lines = [_]nb.Line{.{ .text = if (r.form == .script) "└ kernel stopped" else "kernel stopped", .style = .@"error" }},
        });
        // Its output is gone, and the earlier image shown in its place with it.
        closeImagesOf(r.block);
        _ = runs.swapRemove(i);
    }
}

fn exited(process_id: u64) void {
    drop(process_id);
}
