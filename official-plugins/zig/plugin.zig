//! Reference Zig language plugin for Pilobolus (Core Wasm ABI v1).
//!
//! - Registers the `zig` language (`.zig`, `.zon`) and `zls` as its language server.
//! - Provides `:zig-check` to run `zig ast-check` on the current file and publish inline
//!   diagnostics via `backend.set_diagnostics` (works even without `zls` installed).
//! - Provides `:zig-info` to display active view/buffer metadata in a popup.

const std = @import("std");

extern "pb" fn pb_host_call(
    op_ptr: u32,
    op_len: u32,
    req_ptr: u32,
    req_len: u32,
    out_ptr: u32,
    out_cap: u32,
) i32;

var heap_buf: [512 * 1024]u8 = undefined;
var fba = std.heap.FixedBufferAllocator.init(&heap_buf);
var resp_buf: [128 * 1024]u8 = undefined;

fn alloc() std.mem.Allocator {
    return fba.allocator();
}

fn pack(slice: []const u8) u64 {
    return (@as(u64, @intFromPtr(slice.ptr)) << 32) | @as(u64, slice.len);
}

fn hostCall(op: []const u8, req: []const u8) []const u8 {
    const n = pb_host_call(
        @intFromPtr(op.ptr),
        @intCast(op.len),
        @intFromPtr(req.ptr),
        @intCast(req.len),
        @intFromPtr(&resp_buf),
        resp_buf.len,
    );
    if (n <= 0) return "";
    return resp_buf[0..@intCast(n)];
}

export fn pb_abi_version() u32 {
    return 1;
}

export fn pb_alloc(len: u32) u32 {
    if (len == 0) return 0;
    const buf = alloc().alloc(u8, len) catch {
        fba.reset();
        const retry = alloc().alloc(u8, len) catch return 0;
        return @intFromPtr(retry.ptr);
    };
    return @intFromPtr(buf.ptr);
}

export fn pb_dealloc(_: u32, _: u32) void {}

export fn pb_init(_: u32, _: u32) u64 {
    _ = hostCall(
        "backend.register_language",
        "{\"id\":\"zig\",\"extensions\":[\"zig\",\"zon\"],\"filenames\":[]}",
    );
    _ = hostCall(
        "backend.register_lsp",
        "{\"language\":\"zig\",\"command\":\"zls\",\"args\":[],\"root_markers\":[\"build.zig\",\"build.zig.zon\",\".git\"]}",
    );
    _ = hostCall(
        "ui.register_command",
        "{\"name\":\"zig-check\",\"detail\":\"run zig ast-check and show inline diagnostics\",\"files\":{\"extensions\":[\"zig\",\"zon\"]}}",
    );
    _ = hostCall(
        "ui.register_command",
        "{\"name\":\"zig-info\",\"detail\":\"show active Zig buffer info in a popup\",\"files\":{\"extensions\":[\"zig\",\"zon\"]}}",
    );
    return 0;
}

export fn pb_handle(ptr: u32, len: u32) u64 {
    // Copy request before resetting our scratch allocator.
    var req_copy: [4096]u8 = undefined;
    const n = @min(@as(usize, len), req_copy.len);
    if (ptr != 0 and n > 0) {
        @memcpy(req_copy[0..n], @as([*]const u8, @ptrFromInt(ptr))[0..n]);
    }
    fba.reset();

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, alloc(), req_copy[0..n], .{}) catch return 0;
    const kind = strField(parsed, "kind") orelse return 0;
    if (!std.mem.eql(u8, kind, "command")) return 0;

    const name = strField(parsed, "name") orelse return 0;
    const view_id = u64Field(parsed, "view_id");

    if (std.mem.eql(u8, name, "zig-check")) {
        handleZigCheck(view_id);
    } else if (std.mem.eql(u8, name, "zig-info")) {
        handleZigInfo(view_id);
    }
    return 0;
}

fn handleZigInfo(view_id: ?u64) void {
    const req = std.json.Stringify.valueAlloc(alloc(), .{ .view_id = view_id }, .{}) catch return;
    const raw = hostCall("editor.get_active_view", req);
    const v = std.json.parseFromSliceLeaky(std.json.Value, alloc(), raw, .{}) catch return;
    if (!(boolField(v, "ok") orelse false)) return;

    const path = strField(v, "path") orelse "(scratch)";
    const language = strField(v, "language") orelse "none";
    const line = u64Field(v, "line") orelse 0;
    const col = u64Field(v, "column_byte") orelse 0;

    const l1 = std.fmt.allocPrint(alloc(), "Path: {s}", .{path}) catch return;
    const l2 = std.fmt.allocPrint(alloc(), "Language: {s}", .{language}) catch return;
    const l3 = std.fmt.allocPrint(alloc(), "Cursor: line {d}, col {d}", .{ line + 1, col + 1 }) catch return;

    const popup_req = std.json.Stringify.valueAlloc(alloc(), .{
        .view_id = view_id,
        .lines = &[_][]const u8{ "Zig Plugin Info", l1, l2, l3 },
    }, .{}) catch return;
    _ = hostCall("ui.show_popup", popup_req);
}

const DiagItem = struct {
    line: u32,
    col: u32,
    end_line: u32,
    end_col: u32,
    severity: []const u8,
    message: []const u8,
};

fn handleZigCheck(view_id: ?u64) void {
    const view_req = std.json.Stringify.valueAlloc(alloc(), .{ .view_id = view_id }, .{}) catch return;
    const view_raw = hostCall("editor.get_active_view", view_req);
    const view_val = std.json.parseFromSliceLeaky(std.json.Value, alloc(), view_raw, .{}) catch return;
    const path = strField(view_val, "path") orelse {
        setStatus(view_id, "zig-check: buffer has no file path");
        return;
    };

    const exec_req = std.json.Stringify.valueAlloc(alloc(), .{
        .command = "zig",
        .args = &[_][]const u8{ "ast-check", path },
    }, .{}) catch return;
    const exec_raw = hostCall("backend.exec", exec_req);
    const exec_val = std.json.parseFromSliceLeaky(std.json.Value, alloc(), exec_raw, .{}) catch {
        setStatus(view_id, "zig-check: failed to parse exec response");
        return;
    };
    if (!(boolField(exec_val, "ok") orelse false)) {
        const msg = strField(exec_val, "error") orelse "exec failed";
        setStatus(view_id, msg);
        return;
    }

    const stderr_text = strField(exec_val, "stderr") orelse "";
    var diags: std.ArrayList(DiagItem) = .empty;
    var lines = std.mem.splitScalar(u8, stderr_text, '\n');
    while (lines.next()) |line| {
        if (parseZigDiagLine(line)) |d| {
            diags.append(alloc(), d) catch break;
        }
    }

    const diag_req = std.json.Stringify.valueAlloc(alloc(), .{
        .source = "zig-ast-check",
        .path = path,
        .items = diags.items,
    }, .{}) catch return;
    _ = hostCall("backend.set_diagnostics", diag_req);

    if (diags.items.len == 0) {
        setStatus(view_id, "zig-check: OK (0 errors)");
    } else {
        const msg = std.fmt.allocPrint(alloc(), "zig-check: {d} diagnostic(s)", .{diags.items.len}) catch "zig-check: errors found";
        setStatus(view_id, msg);
    }
}

/// Parses a Zig compiler diagnostic line of the form `<path>:<line>:<col>: <severity>: <message>`.
fn parseZigDiagLine(line: []const u8) ?DiagItem {
    const marker = ": error: ";
    const sev_pos = std.mem.indexOf(u8, line, marker) orelse return null;
    const prefix = line[0..sev_pos];
    const message = line[sev_pos + marker.len ..];

    const col_colon = std.mem.lastIndexOfScalar(u8, prefix, ':') orelse return null;
    const col_1 = std.fmt.parseInt(u32, prefix[col_colon + 1 ..], 10) catch return null;
    const before_col = prefix[0..col_colon];
    const line_colon = std.mem.lastIndexOfScalar(u8, before_col, ':') orelse return null;
    const line_1 = std.fmt.parseInt(u32, before_col[line_colon + 1 ..], 10) catch return null;

    const l0 = if (line_1 > 0) line_1 - 1 else 0;
    const c0 = if (col_1 > 0) col_1 - 1 else 0;
    return .{
        .line = l0,
        .col = c0,
        .end_line = l0,
        .end_col = c0 + 1,
        .severity = "error",
        .message = message,
    };
}

fn setStatus(view_id: ?u64, text: []const u8) void {
    const req = std.json.Stringify.valueAlloc(alloc(), .{ .view_id = view_id, .text = text }, .{}) catch return;
    _ = hostCall("ui.set_status", req);
}

fn objField(v: std.json.Value, name: []const u8) ?std.json.Value {
    if (v != .object) return null;
    return v.object.get(name);
}

fn strField(v: std.json.Value, name: []const u8) ?[]const u8 {
    const f = objField(v, name) orelse return null;
    return if (f == .string) f.string else null;
}

fn boolField(v: std.json.Value, name: []const u8) ?bool {
    const f = objField(v, name) orelse return null;
    return if (f == .bool) f.bool else null;
}

fn u64Field(v: std.json.Value, name: []const u8) ?u64 {
    const f = objField(v, name) orelse return null;
    if (f != .integer) return null;
    return std.math.cast(u64, f.integer);
}
