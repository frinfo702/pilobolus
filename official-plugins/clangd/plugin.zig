//! Official Pilobolus plugin: clangd.
//!
//! Registers clangd as a language server tool. Select it per language in `init.lua`,
//! for example `lsp = { servers = { cpp = "clangd", c = "clangd" } }`.

extern "pb" fn pb_host_call(
    op_ptr: u32,
    op_len: u32,
    req_ptr: u32,
    req_len: u32,
    out_ptr: u32,
    out_cap: u32,
) i32;

var heap_buf: [64 * 1024]u8 = undefined;
var heap_used: usize = 0;
var resp_buf: [512]u8 = undefined;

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
    const n: usize = @intCast(len);
    if (n == 0 or n > heap_buf.len) return 0;
    if (heap_used + n > heap_buf.len) heap_used = 0;
    const ptr = @intFromPtr(&heap_buf) + heap_used;
    heap_used += n;
    return @intCast(ptr);
}

export fn pb_dealloc(_: u32, _: u32) void {}

export fn pb_init(_: u32, _: u32) u64 {
    hostCall("backend.register_lsp_tool", "{\"id\":\"clangd\",\"command\":\"clangd\",\"args\":[],\"root_markers\":[\"compile_commands.json\",\"compile_flags.txt\",\"CMakeLists.txt\",\".clangd\"]}");
    return 0;
}
