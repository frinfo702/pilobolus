//! Shared implementation of the official LSP tool plugins (Core Wasm ABI v1).
//!
//! Each tool plugin's `plugin.zig` links here. The directory's `tool.json` holds the
//! `backend.register_lsp_tool` payload, so ABI and boilerplate changes only touch this file.

const std = @import("std");

extern "pb" fn pb_host_call(
    op_ptr: u32,
    op_len: u32,
    req_ptr: u32,
    req_len: u32,
    out_ptr: u32,
    out_cap: u32,
) i32;

var heap_buf: [64 * 1024]u8 = undefined;
var fba = std.heap.FixedBufferAllocator.init(&heap_buf);
var resp_buf: [512]u8 = undefined;

const registration: []const u8 = @embedFile("tool.json");

fn hostCall(op: []const u8, req: []const u8) void {
    _ = pb_host_call(
        @intFromPtr(op.ptr),
        @intCast(op.len),
        @intFromPtr(req.ptr),
        @intCast(req.len),
        @intFromPtr(&resp_buf),
        resp_buf.len,
    );
}

export fn pb_abi_version() u32 {
    return 1;
}

export fn pb_alloc(len: u32) u32 {
    if (len == 0) return 0;
    const buf = fba.allocator().alloc(u8, len) catch {
        fba.reset();
        const retry = fba.allocator().alloc(u8, len) catch return 0;
        return @intFromPtr(retry.ptr);
    };
    return @intFromPtr(buf.ptr);
}

export fn pb_dealloc(_: u32, _: u32) void {}

export fn pb_init(_: u32, _: u32) u64 {
    hostCall("backend.register_lsp_tool", registration);
    return 0;
}
