//! Shared implementation of the official plugins that register a language together with
//! its server (Core Wasm ABI v1).
//!
//! Each plugin's `plugin.zig` links here. The directory's `language.json` is sent as both
//! the `backend.register_language` payload (`id`, `extensions`, `filenames`) and the
//! `backend.register_lsp` one (`language`, `command`, `args`, `root_markers`), so the
//! server works without any `init.lua` binding.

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

const registration: []const u8 = @embedFile("language.json");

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
    hostCall("backend.register_language", registration);
    hostCall("backend.register_lsp", registration);
    return 0;
}
