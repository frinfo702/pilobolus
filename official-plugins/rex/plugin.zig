//! Rex panes for Pilobolus: splits open as Rex panes, and pickers and popups as floating
//! ones. Those panes run `pb` as another client of the same workspace server; `:term` opens a
//! shell.

const std = @import("std");
const Value = std.json.Value;

extern "pb" fn pb_host_call(op_ptr: u32, op_len: u32, req_ptr: u32, req_len: u32, out_ptr: u32, out_cap: u32) i32;

const Bounds = [4]f64;

/// `plugins.rex.settings`; bounds are fractions of the Rex window: x, y, width, height.
const Settings = struct {
    float_pickers: bool = true,
    float_popups: bool = true,
    picker_bounds: Bounds = .{ 0.1, 0.1, 0.8, 0.75 },
    popup_bounds: Bounds = .{ 0.5, 0.6, 0.48, 0.36 },
    /// Where `:term` opens: floating at `term_bounds`, or a split `term_size` of the pane.
    term_position: enum { float, below, above, left, right } = .float,
    term_bounds: Bounds = .{ 0.1, 0.1, 0.8, 0.75 },
    term_size: f64 = 0.35,
};

var settings: Settings = .{};

var heap_buf: [512 * 1024]u8 = undefined;
var fba = std.heap.FixedBufferAllocator.init(&heap_buf);
var resp_buf: [64 * 1024]u8 = undefined;

fn hostCall(op: []const u8, request: anytype) !Value {
    const a = fba.allocator();
    const req = try std.json.Stringify.valueAlloc(a, request, .{});
    const n = pb_host_call(@intFromPtr(op.ptr), @intCast(op.len), @intFromPtr(req.ptr), @intCast(req.len), @intFromPtr(&resp_buf), resp_buf.len);
    if (n <= 0) return error.HostCall;
    // `resp_buf` is reused by the next call, so the strings are copied out.
    const v = try std.json.parseFromSliceLeaky(Value, a, resp_buf[0..@intCast(n)], .{ .allocate = .alloc_always });
    if (v != .object) return error.HostCall;
    return v;
}

export fn pb_abi_version() u32 {
    return 1;
}

export fn pb_alloc(len: u32) u32 {
    // The host allocates only the request of a call, and nothing outlives a call.
    fba.reset();
    const buf = fba.allocator().alloc(u8, len) catch return 0;
    return @intFromPtr(buf.ptr);
}

export fn pb_dealloc(_: u32, _: u32) void {}

const Command = enum { split, sp, vsplit, vs, term, @"pane-left", @"pane-down", @"pane-up", @"pane-right" };

export fn pb_init(ptr: u32, len: u32) u64 {
    if (len > 0) {
        const json = @as([*]const u8, @ptrFromInt(ptr))[0..len];
        if (std.json.parseFromSliceLeaky(Settings, fba.allocator(), json, .{ .ignore_unknown_fields = true })) |s| {
            settings = s;
        } else |_| {
            _ = hostCall("ui.post_message", .{ .level = "warning", .text = "rex: invalid settings; using the defaults" }) catch {};
        }
    }
    const commands = [_]struct { name: Command, detail: []const u8 }{
        .{ .name = .split, .detail = "split below, in a Rex pane" },
        .{ .name = .sp, .detail = "split below, in a Rex pane" },
        .{ .name = .vsplit, .detail = "split right, in a Rex pane" },
        .{ .name = .vs, .detail = "split right, in a Rex pane" },
        .{ .name = .term, .detail = "open a terminal, or run a command in one, in a Rex pane" },
        .{ .name = .@"pane-left", .detail = "focus the Rex pane on the left" },
        .{ .name = .@"pane-down", .detail = "focus the Rex pane below" },
        .{ .name = .@"pane-up", .detail = "focus the Rex pane above" },
        .{ .name = .@"pane-right", .detail = "focus the Rex pane on the right" },
    };
    for (commands) |c| _ = hostCall("ui.register_command", .{ .name = @tagName(c.name), .detail = c.detail }) catch {};
    if (settings.float_pickers) _ = hostCall("ui.claim_surface", .{ .surface = "picker" }) catch {};
    if (settings.float_popups) _ = hostCall("ui.claim_surface", .{ .surface = "popup" }) catch {};
    return 0;
}

const Event = struct {
    kind: []const u8,
    view_id: u64,
    name: []const u8 = "",
    args: []const u8 = "",
    surface: []const u8 = "",
    title: []const u8 = "",
    /// Where the editor would draw a popup, when its anchor is on screen.
    placement: ?Placement = null,
};

/// In cells of the editor's pane: the anchor, the pane's size and the popup's text.
const Placement = struct {
    anchor: struct { row: u16, col: u16 },
    view_size: Size,
    content: Size,

    const Size = struct { width: u16, height: u16 };
};

export fn pb_handle(ptr: u32, len: u32) u64 {
    const json = @as([*]const u8, @ptrFromInt(ptr))[0..len];
    const ev = std.json.parseFromSliceLeaky(Event, fba.allocator(), json, .{ .ignore_unknown_fields = true }) catch return 0;
    if (std.mem.eql(u8, ev.kind, "surface_open")) {
        // Outside Rex, or when Rex refuses, the editor draws it itself.
        openFloat(ev) catch return pack("{\"handled\":false}");
        return pack("{\"handled\":true}");
    }
    if (std.mem.eql(u8, ev.kind, "command")) runCommand(ev) catch |err| {
        const text = if (err == error.NotInRex) "rex: this editor is not running in a Rex pane" else rex_error;
        _ = hostCall("ui.set_status", .{ .view_id = ev.view_id, .text = text }) catch {};
    };
    return 0;
}

fn pack(s: []const u8) u64 {
    return (@as(u64, @intFromPtr(s.ptr)) << 32) | s.len;
}

fn runCommand(ev: Event) !void {
    switch (std.meta.stringToEnum(Command, ev.name) orelse return) {
        .split, .sp => try openSplit(ev, "vertical"),
        .vsplit, .vs => try openSplit(ev, "horizontal"),
        .term => try openTerm(ev),
        .@"pane-left" => try focus(ev, "left"),
        .@"pane-down" => try focus(ev, "down"),
        .@"pane-up" => try focus(ev, "up"),
        .@"pane-right" => try focus(ev, "right"),
    }
}

fn focus(ev: Event, direction: []const u8) !void {
    const env = try clientEnv(ev.view_id);
    try rex(env, "session.focus_direction", .{ .direction = direction });
}

fn openSplit(ev: Event, direction: []const u8) !void {
    const env = try clientEnv(ev.view_id);
    try rex(env, "session.new_split", .{
        .anchor_id = env.block,
        .direction = direction,
        .side = "after",
        .focus = true,
        .layout = try pane("pb", "--beside", ev.view_id, if (ev.args.len > 0) ev.args else null),
    });
}

fn openTerm(ev: Event) !void {
    const env = try clientEnv(ev.view_id);
    const info = try hostCall("editor.get_server_info", .{});
    const run = ev.args.len > 0;
    const layout: Layout = .{
        .block = .{
            .label = if (run) ev.args else "term",
            .options = .{
                .command = if (run) &.{ "sh", "-c", ev.args } else null,
                .cwd = str(info, "workspace_root") orelse "",
                .shell = "",
                // A command's output stays to be read; a shell's pane closes with it.
                .exit = .{ .on_completion = !run },
            },
        },
    };
    const position = settings.term_position;
    if (position == .float) return rex(env, "session.new_layer", .{
        .window_id = (try findWindow(env)).id,
        .bounds = settings.term_bounds,
        .focus = true,
        .layout = layout,
    });
    const before = position == .above or position == .left;
    try rex(env, "session.new_split", .{
        .anchor_id = env.block,
        .direction = if (position == .left or position == .right) "horizontal" else "vertical",
        .side = if (before) "before" else "after",
        // Rex takes the share of the left or top part.
        .ratio = if (before) settings.term_size else 1 - settings.term_size,
        .focus = true,
        .layout = layout,
    });
}

fn openFloat(ev: Event) !void {
    const env = try clientEnv(ev.view_id);
    const window = try findWindow(env);
    // An answer can come after the user went to another window: focusing the float would pull
    // them back, so the editor draws it.
    if (!window.active) return error.Inactive;
    const is_picker = std.mem.eql(u8, ev.surface, "picker");
    const bounds = if (is_picker)
        settings.picker_bounds
    else if (ev.placement) |p| atAnchor(p, window.rect) else settings.popup_bounds;
    try rex(env, "session.new_layer", .{
        .window_id = window.id,
        .bounds = bounds,
        .focus = true,
        .layout = try pane(ev.title, "--float-of", ev.view_id, null),
    });
}

/// Rows and columns a Rex pane's frame takes from its terminal (measured on Rex 2026.12: a
/// floating layer of `h` rows of the window shows `h - 4` of them, and of `w` columns `w - 3`).
/// Tiled panes are taken to have the same frame.
const frame_rows = 4;
const frame_cols = 3;
/// Of them, the rows above the terminal.
const frame_top = 2;

/// Bounds for a popup where the editor would draw it: under the anchor's line, or over it
/// when it does not fit below, its text starting at the anchor's column.
fn atAnchor(p: Placement, pane_rect: Bounds) Bounds {
    if (pane_rect[2] <= 0 or pane_rect[3] <= 0) return settings.popup_bounds;
    // The window in cells, from the pane's share of it.
    const win_w = (@as(f64, @floatFromInt(p.view_size.width)) + frame_cols) / pane_rect[2];
    const win_h = (@as(f64, @floatFromInt(p.view_size.height)) + frame_rows) / pane_rect[3];
    const pane_x = pane_rect[0] * win_w;
    const pane_y = pane_rect[1] * win_h;
    const row: f64 = @floatFromInt(p.anchor.row);
    const col: f64 = @floatFromInt(p.anchor.col);
    const w = @min(@as(f64, @floatFromInt(p.content.width)) + frame_cols, win_w);
    var h = @as(f64, @floatFromInt(@max(p.content.height, 1))) + frame_rows;
    // The float's frame is as wide as the pane's, so their terminals line up: the anchor's
    // next row is the float's first, and the float's margin column sits left of the anchor.
    const below_top = pane_y + row + 1;
    const below_room = win_h - below_top;
    // Above, the float's frame ends on the row over the anchor's.
    const anchor_y = pane_y + frame_top + row;
    const above_room = anchor_y;
    var y: f64 = undefined;
    if (h <= below_room) {
        y = below_top;
    } else if (h <= above_room) {
        y = anchor_y - h;
    } else if (below_room >= above_room) {
        h = below_room;
        y = below_top;
    } else {
        h = above_room;
        y = 0;
    }
    if (h < frame_rows + 1) return settings.popup_bounds;
    const x = std.math.clamp(pane_x + col - 1, 0, win_w - w);
    // Rex refuses bounds past the window's edge, rounding included.
    const fx = x / win_w;
    const fy = y / win_h;
    return .{ fx, fy, @min(w / win_w, 1 - fx), @min(h / win_h, 1 - fy) };
}

/// A Rex layout of one terminal running `pb <flag> <view> [file]` on this server.
fn pane(label: []const u8, flag: []const u8, view_id: u64, file: ?[]const u8) !Layout {
    const a = fba.allocator();
    const info = try hostCall("editor.get_server_info", .{});
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{
        str(info, "executable") orelse "pb",
        "--socket",
        str(info, "socket") orelse return error.HostCall,
        flag,
        try std.fmt.allocPrint(a, "{d}", .{view_id}),
    });
    if (file) |f| try argv.append(a, f);
    return .{ .block = .{ .label = label, .options = .{
        .command = argv.items,
        .cwd = str(info, "workspace_root") orelse "",
    } } };
}

const Layout = struct {
    block: struct {
        flavor: []const u8 = "com.superlogical.terminal.shell",
        label: []const u8,
        options: struct {
            command: ?[]const []const u8,
            cwd: []const u8,
            shell: []const u8 = "none",
            // A picker answered at once is not a crash: without this Rex keeps its pane.
            exit: struct { on_completion: bool = true, quick_exit_threshold_ms: u32 = 0 } = .{},
        },
    },
};

const Env = struct { block: []const u8, server: ?[]const u8 };

fn clientEnv(view_id: u64) !Env {
    const res = try hostCall("editor.get_client_env", .{ .view_id = view_id });
    const env = res.object.get("env") orelse return error.NotInRex;
    return .{ .block = str(env, "REX_BLOCK") orelse return error.NotInRex, .server = str(env, "REX_SERVER") };
}

/// The Rex window holding the client's pane, and where the pane sits in it.
fn findWindow(env: Env) !struct { id: []const u8, active: bool, rect: Bounds } {
    const out = try rexOutput(env, "session.view", struct {}{}); // `.{}` would be `[]`
    const v = std.json.parseFromSliceLeaky(Value, fba.allocator(), out, .{}) catch return error.Rex;
    const active = str(v, "active_window_id") orelse "";
    for (items(v, "windows")) |w| for (items(w, "layers")) |l| for (items(l, "blocks")) |b| {
        if (!std.mem.eql(u8, str(b, "block_id") orelse "", env.block)) continue;
        const id = str(w, "window_id") orelse continue;
        const rect = if (field(l, "layout")) |root| rectOf(root, env.block) else null;
        return .{ .id = id, .active = std.mem.eql(u8, id, active), .rect = rect orelse .{ 0, 0, 0, 0 } };
    };
    rex_error = "rex: cannot find the window of this pane";
    return error.Rex;
}

/// The rect of `block` in a layout tree, as fractions of the window.
fn rectOf(node: Value, block: []const u8) ?Bounds {
    if (str(node, "block_id")) |id| {
        if (!std.mem.eql(u8, id, block)) return null;
        const r = items(node, "rect");
        if (r.len != 4) return null;
        var out: Bounds = undefined;
        for (r, &out) |x, *o| o.* = switch (x) {
            .float => |f| f,
            .integer => |n| @floatFromInt(n),
            else => return null,
        };
        return out;
    }
    const split = field(node, "split") orelse return null;
    if (field(split, "before")) |b| if (rectOf(b, block)) |r| return r;
    if (field(split, "after")) |a| if (rectOf(a, block)) |r| return r;
    return null;
}

fn field(v: Value, name: []const u8) ?Value {
    if (v != .object) return null;
    const f = v.object.get(name) orelse return null;
    return if (f == .null) null else f;
}

fn items(v: Value, name: []const u8) []const Value {
    const f = field(v, name) orelse return &.{};
    return if (f == .array) f.array.items else &.{};
}

/// Why the last `rex` call failed, for the status line.
var rex_error: []const u8 = "";

/// Calls a method of the session holding the client's pane.
fn rex(env: Env, method: []const u8, request: anytype) !void {
    _ = try rexOutput(env, method, request);
}

fn rexOutput(env: Env, method: []const u8, request: anytype) ![]const u8 {
    const a = fba.allocator();
    rex_error = "rex: cannot call the rex command";
    var args: std.ArrayList([]const u8) = .empty;
    if (env.server) |s| try args.appendSlice(a, &.{ "-S", s });
    try args.appendSlice(a, &.{ "api", "call", "-s", env.block, method, try std.json.Stringify.valueAlloc(a, request, .{}) });
    const res = try hostCall("backend.exec", .{ .command = "rex", .args = args.items });
    const code = res.object.get("exit_code") orelse {
        if (str(res, "error")) |e| rex_error = try std.fmt.allocPrint(a, "rex: {s}", .{e});
        return error.Rex;
    };
    if (code == .integer and code.integer == 0) return str(res, "stdout") orelse "";
    const stderr = std.mem.trim(u8, str(res, "stderr") orelse "", " \n");
    const line = stderr[0 .. std.mem.indexOfScalar(u8, stderr, '\n') orelse stderr.len];
    if (line.len > 0) rex_error = try std.fmt.allocPrint(a, "rex: {s}", .{line});
    return error.Rex;
}

fn str(v: Value, name: []const u8) ?[]const u8 {
    if (v != .object) return null;
    const f = v.object.get(name) orelse return null;
    return if (f == .string) f.string else null;
}
