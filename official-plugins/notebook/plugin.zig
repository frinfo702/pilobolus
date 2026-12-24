//! Jupyter notebooks: edits `.ipynb` files as `# %%` cells, runs the cells of those and of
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
const Run = struct { request: u64, document_id: u64, process_id: u64, block: u64 };

var kernels: std.ArrayList(Kernel) = .empty;
var runs: std.ArrayList(Run) = .empty;
var next_request: u64 = 1;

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
    return if (f == .integer) std.math.cast(u64, f.integer) orelse 0 else 0;
}

const commands = [_]struct { []const u8, []const u8 }{
    .{ "nb-run", "run the cell" },
    .{ "nb-run-next", "run the cell and go to the next" },
    .{ "nb-run-all", "run every code cell" },
    .{ "nb-next", "go to the next cell" },
    .{ "nb-prev", "go to the previous cell" },
    .{ "nb-add", "add a code cell below" },
    .{ "nb-add-markdown", "add a markdown cell below" },
    .{ "nb-clear", "clear every output" },
    .{ "nb-output", "show the cell's whole output in a buffer" },
    .{ "nb-open", "open the cell's image" },
    .{ "nb-interrupt", "interrupt the kernel" },
    .{ "nb-restart", "restart the kernel" },
};

export fn pb_init(_: u32, _: u32) u64 {
    defer _ = call_arena.reset(.retain_capacity);
    _ = host("backend.register_format", .{ .extensions = [_][]const u8{"ipynb"}, .language = "python" });
    for (commands) |c| _ = host("ui.register_command", .{ .name = c[0], .detail = c[1] });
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
        const bytes = nb.encode(a, e.text, e.previous, e.blocks) catch return 0;
        return reply(.{ .ok = true, .text = bytes });
    }
    if (std.mem.eql(u8, kind, "command")) {
        command(text(event, "name"), number(event, "view_id")) catch status(number(event, "view_id"), "notebook: out of memory");
    } else if (std.mem.eql(u8, kind, "process_output")) {
        output(number(event, "process_id"), text(event, "data")) catch {};
    } else if (std.mem.eql(u8, kind, "process_exit")) {
        exited(number(event, "process_id"));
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
    lines: u32,
};

fn here(view_id: u64) !?Here {
    const a = call_arena.allocator();
    const view = host("editor.get_active_view", .{ .view_id = view_id }) orelse return null;
    const document_id = number(view, "document_id");
    const buffer = host("editor.get_buffer_text", .{ .document_id = document_id }) orelse return null;
    const source = text(buffer, "text");
    return .{
        .view_id = view_id,
        .document_id = document_id,
        .line = @intCast(number(view, "line")),
        .cells = try nb.parse(a, source),
        .lines = @intCast(std.mem.count(u8, source, "\n")),
    };
}

fn command(name: []const u8, view_id: u64) !void {
    const h = try here(view_id) orelse return;
    const current = nb.cellAt(h.cells, h.line);

    if (std.mem.eql(u8, name, "nb-run") or std.mem.eql(u8, name, "nb-run-next")) {
        const i = current orelse return status(view_id, "not in a cell");
        run(h, h.cells[i]);
        if (std.mem.eql(u8, name, "nb-run-next")) move(h, i + 1);
    } else if (std.mem.eql(u8, name, "nb-run-all")) {
        for (h.cells) |c| run(h, c);
    } else if (std.mem.eql(u8, name, "nb-next")) {
        move(h, if (current) |i| i + 1 else 0);
    } else if (std.mem.eql(u8, name, "nb-prev")) {
        const i = current orelse return;
        move(h, i -| 1);
    } else if (std.mem.startsWith(u8, name, "nb-add")) {
        add(h, current, std.mem.endsWith(u8, name, "markdown"));
    } else if (std.mem.eql(u8, name, "nb-clear")) {
        _ = host("editor.remove_blocks", .{ .document_id = h.document_id });
        forget(h.document_id);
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
    }
}

fn move(h: Here, cell: usize) void {
    if (cell >= h.cells.len) return;
    const c = h.cells[cell];
    _ = host("editor.set_cursor", .{ .view_id = h.view_id, .line = @min(c.head + 1, c.end -| 1) });
}

fn add(h: Here, current: ?usize, markdown: bool) void {
    const at = if (current) |i| h.cells[i].end else h.lines;
    // Before the next cell's marker, or after the last line.
    const head = if (markdown) "# %% [markdown]\n# " else "# %%\n";
    const a = call_arena.allocator();
    const last = at >= h.lines;
    const new_text = std.mem.concat(a, u8, &.{ if (last) "\n" else "", head, "\n", if (last) "" else "\n" }) catch return;
    const point = .{ .line = at, .col = @as(u32, 0) };
    _ = host("editor.apply_edits", .{ .document_id = h.document_id, .edits = .{.{ .start = point, .end = point, .new_text = new_text }} }) orelse return;
    _ = host("editor.set_cursor", .{ .view_id = h.view_id, .line = at + 1 + @intFromBool(last), .col = @as(u32, if (markdown) 2 else 0) });
}

fn kernelOf(document_id: u64) ?Kernel {
    for (kernels.items) |k| if (k.document_id == document_id) return k;
    return null;
}

// ponytail: one kernel per buffer, kept until the server stops; the host tells plugins
// nothing about closed buffers yet.
fn kernelFor(document_id: u64) ?Kernel {
    if (kernelOf(document_id)) |k| return k;
    const spawned = host("backend.spawn", .{
        .command = "python3",
        .args = [_][]const u8{ "-u", "-c", @embedFile("bridge.py") },
    }) orelse return null;
    const k: Kernel = .{ .document_id = document_id, .process_id = number(spawned, "process_id") };
    kernels.append(gpa, k) catch return null;
    return k;
}

fn send(process_id: u64, message: anytype) void {
    const a = call_arena.allocator();
    const json = std.json.Stringify.valueAlloc(a, message, .{}) catch return;
    const line = std.mem.concat(a, u8, &.{ json, "\n" }) catch return;
    _ = host("backend.process_write", .{ .process_id = process_id, .data = line });
}

fn cellBlocks(h: Here, c: nb.Cell) []const Value {
    const got = host("editor.get_blocks", .{ .document_id = h.document_id }) orelse return &.{};
    const all = field(got, "blocks") orelse return &.{};
    var out: std.ArrayList(Value) = .empty;
    for (all.array.items) |b| {
        const line = number(b, "line");
        if (line >= c.head and line < c.end) out.append(call_arena.allocator(), b) catch break;
    }
    return out.items;
}

fn run(h: Here, c: nb.Cell) void {
    if (c.kind != .code or std.mem.trim(u8, c.source, " \t\r\n").len == 0) return;
    const k = kernelFor(h.document_id) orelse return status(h.view_id, "cannot start python3 (is the plugin allowed to run it?)");
    for (cellBlocks(h, c)) |b| _ = host("editor.remove_blocks", .{ .document_id = h.document_id, .id = number(b, "id") });
    const set = host("editor.set_block", .{
        .document_id = h.document_id,
        .line = c.head,
        .until = nb.marker,
        .lines = [_]nb.Line{.{ .text = "└ [*] running…", .style = .muted }},
    }) orelse return;
    const request = next_request;
    next_request += 1;
    runs.append(gpa, .{ .request = request, .document_id = h.document_id, .process_id = k.process_id, .block = number(set, "id") }) catch return;
    send(k.process_id, .{ .op = "execute", .id = request, .code = c.source });
}

fn output(process_id: u64, line: []const u8) !void {
    const a = call_arena.allocator();
    const message = try std.json.parseFromSliceLeaky(Value, a, line, .{});
    const request = number(message, "id");
    const i = for (runs.items, 0..) |r, i| {
        if (r.request == request and r.process_id == process_id) break i;
    } else return;
    const r = runs.items[i];
    const done = if (field(message, "done")) |d| d == .bool and d.bool else false;
    if (done) _ = runs.swapRemove(i);
    const outputs = field(message, "outputs") orelse return;
    const count = field(message, "count") orelse .null;
    var rows = try nb.render(a, outputs.array.items, count, false);
    if (!done) rows = try std.mem.concat(a, nb.Line, &.{ rows[0 .. rows.len - 1], &.{.{ .text = "└ [*] running…", .style = .muted }} });
    // Keeps its place: the line given here is ignored for an existing block.
    _ = host("editor.set_block", .{
        .document_id = r.document_id,
        .id = r.block,
        .line = @as(u32, 0),
        .until = nb.marker,
        .lines = rows,
        .data = try std.json.Stringify.valueAlloc(a, .{ .execution_count = count, .outputs = outputs }, .{}),
    });
}

fn show(h: Here, c: nb.Cell, open: bool) !void {
    const a = call_arena.allocator();
    for (cellBlocks(h, c)) |b| {
        const data = std.json.parseFromSliceLeaky(Value, a, text(b, "data"), .{}) catch continue;
        const outputs = field(data, "outputs") orelse continue;
        if (open) {
            const found = try nb.image(a, outputs.array.items) orelse continue;
            const k = kernelFor(h.document_id) orelse return;
            return send(k.process_id, .{ .op = "open", .kind = found.kind, .base64 = found.base64 });
        }
        var all: std.ArrayList(u8) = .empty;
        for (try nb.render(a, outputs.array.items, field(data, "execution_count") orelse .null, true)) |row| {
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
            .lines = [_]nb.Line{.{ .text = "└ kernel stopped", .style = .@"error" }},
        });
        _ = runs.swapRemove(i);
    }
}

fn exited(process_id: u64) void {
    drop(process_id);
}
