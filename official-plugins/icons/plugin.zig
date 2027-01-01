//! Official file-icon theme plugin for Pilobolus (Core Wasm ABI v1).
//!
//! Registers the embedded Zed-style icon theme family with
//! `ui.register_icon_theme` during `pb_init`. The host validates the payload
//! and makes each theme selectable from the `:icons` picker.

const std = @import("std");

extern "pb" fn pb_host_call(
    op_ptr: u32,
    op_len: u32,
    req_ptr: u32,
    req_len: u32,
    out_ptr: u32,
    out_cap: u32,
) i32;

const theme_json = @embedFile("theme.json");

/// Error responses from the host are small JSON objects. Keep enough room for
/// them without a fallback fetch.
var resp_buf: [4096]u8 = undefined;

/// Linear-memory buffer handed out by `pb_alloc` for host-written request data
/// (the `pb_init` settings JSON). Guest inputs stay in ordinary static memory,
/// so this only serves the allocator contract.
var arena_buf: [64 * 1024]u8 = undefined;
var arena: std.heap.FixedBufferAllocator = .init(&arena_buf);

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
    const buf = arena.allocator().alloc(u8, len) catch return 0;
    return @intFromPtr(buf.ptr);
}

export fn pb_dealloc(_: u32, _: u32) void {}

export fn pb_init(_: u32, _: u32) u64 {
    _ = hostCall("ui.register_icon_theme", theme_json);
    return 0;
}

export fn pb_handle(_: u32, _: u32) u64 {
    return 0;
}
