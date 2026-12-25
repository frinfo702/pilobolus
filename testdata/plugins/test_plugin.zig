//! Minimal Wasm32 plugin fixture compiled by `build.zig` for testing the WAMR runtime,
//! ABI v1 host calls, backend/UI hooks, and trap recovery.

const std = @import("std");

extern "pb" fn pb_host_call(op_ptr: u32, op_len: u32, req_ptr: u32, req_len: u32, out_ptr: u32, out_cap: u32) i32;
extern "pb" fn pb_host_take(out_ptr: u32, out_cap: u32) i32;

var heap_buf: [256 * 1024]u8 = undefined;
var fba = std.heap.FixedBufferAllocator.init(&heap_buf);
var resp_buf: [16 * 1024]u8 = undefined;

fn pack(slice: []const u8) u64 {
    return (@as(u64, @intFromPtr(slice.ptr)) << 32) | @as(u64, slice.len);
}

fn allocCopy(bytes: []const u8) []u8 {
    const out = fba.allocator().alloc(u8, bytes.len) catch return &.{};
    @memcpy(out, bytes);
    return out;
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
    const buf = fba.allocator().alloc(u8, len) catch {
        // Simple bump reset for fixture reuse across calls.
        fba.reset();
        const retry = fba.allocator().alloc(u8, len) catch return 0;
        return @intFromPtr(retry.ptr);
    };
    return @intFromPtr(buf.ptr);
}

export fn pb_dealloc(_: u32, _: u32) void {}

export fn pb_init(ptr: u32, len: u32) u64 {
    const cfg = if (ptr != 0 and len != 0) @as([*]const u8, @ptrFromInt(ptr))[0..len] else "";
    // If config requests LSP registration (for backend tests), register language & LSP.
    if (std.mem.indexOf(u8, cfg, "\"fake_lsp\"") != null) {
        _ = hostCall("backend.register_language", "{\"id\":\"fake\",\"extensions\":[\"fake\"],\"filenames\":[]}");
        // Pass through the config's fake_lsp path by forwarding the config payload.
        _ = hostCall("backend.register_lsp", cfg);
    }
    if (std.mem.indexOf(u8, cfg, "\"lsp_tool\":true") != null) {
        _ = hostCall("backend.register_lsp_tool", cfg);
    }
    _ = hostCall("ui.register_command", "{\"name\":\"hello\",\"detail\":\"plugin test command\"}");
    _ = hostCall("ui.register_command", "{\"name\":\"open-picker\",\"detail\":\"open test picker\"}");
    if (std.mem.indexOf(u8, cfg, "\"claim\":true") != null) {
        _ = hostCall("ui.claim_surface", "{\"surface\":\"picker\"}");
        _ = hostCall("ui.claim_surface", "{\"surface\":\"popup\"}");
    }
    if (std.mem.indexOf(u8, cfg, "\"trap_init\":true") != null) {
        _ = hostCall("backend.register_format", "{\"extensions\":[\"fake\"],\"language\":\"fake\"}");
        @trap();
    }
    return pack(allocCopy("{\"status\":\"ready\"}"));
}

export fn pb_handle(ptr: u32, len: u32) u64 {
    const req = if (ptr != 0 and len != 0) @as([*]const u8, @ptrFromInt(ptr))[0..len] else "";
    if (std.mem.indexOf(u8, req, "\"kind\":\"trap\"") != null) {
        @trap();
    }
    if (std.mem.indexOf(u8, req, "\"kind\":\"loop\"") != null) {
        var x: u32 = 0;
        while (true) {
            x +%= 1;
            std.mem.doNotOptimizeAway(&x);
        }
    }
    if (std.mem.indexOf(u8, req, "\"kind\":\"ping\"") != null) {
        return pack(allocCopy("{\"pong\":true}"));
    }
    if (std.mem.indexOf(u8, req, "\"kind\":\"small_buf\"") != null) {
        const op = "test.big";
        const body = "{\"payload\":\"0123456789abcdef\"}";
        var tiny: [4]u8 = undefined;
        const rc = pb_host_call(@intFromPtr(op.ptr), @intCast(op.len), @intFromPtr(body.ptr), @intCast(body.len), @intFromPtr(&tiny), tiny.len);
        if (rc >= -1) return pack(allocCopy("{\"err\":\"expected_overflow\"}"));
        const needed: usize = @intCast(-rc);
        const big = fba.allocator().alloc(u8, needed) catch return pack(allocCopy("{\"err\":\"oom\"}"));
        const taken = pb_host_take(@intFromPtr(big.ptr), @intCast(big.len));
        if (taken <= 0) return pack(allocCopy("{\"err\":\"take_failed\"}"));
        return pack(big[0..@intCast(taken)]);
    }
    if (std.mem.indexOf(u8, req, "\"kind\":\"surface_open\"") != null) {
        // Takes the overlay when the client's PB_TEST_FLOAT is "1"; PB_TEST_SECRET is not in
        // this plugin's manifest, so it must not show up.
        const env = hostCall("editor.get_client_env", req);
        // "hang" never answers: the host ends the call.
        if (std.mem.indexOf(u8, env, "\"PB_TEST_FLOAT\":\"hang\"") != null) {
            var x: u32 = 0;
            while (true) {
                x +%= 1;
                std.mem.doNotOptimizeAway(&x);
            }
        }
        const take = std.mem.indexOf(u8, env, "\"PB_TEST_FLOAT\":\"1\"") != null and std.mem.indexOf(u8, env, "SECRET") == null;
        return pack(allocCopy(if (take) "{\"handled\":true}" else "{\"handled\":false}"));
    }
    if (std.mem.indexOf(u8, req, "\"name\":\"hello\"") != null) {
        _ = hostCall("ui.set_status", "{\"text\":\"hello from wasm\"}");
        _ = hostCall("ui.show_popup", "{\"lines\":[\"Popup from Wasm\",\"Line 2\"]}");
        return pack(allocCopy("{\"ok\":true}"));
    }
    if (std.mem.indexOf(u8, req, "\"name\":\"open-picker\"") != null or std.mem.indexOf(u8, req, "\"kind\":\"open_picker\"") != null) {
        _ = hostCall("ui.open_picker", "{\"title\":\"Wasm Picker\",\"callback_id\":42,\"items\":[{\"id\":\"a\",\"label\":\"Alpha\",\"detail\":\"first\"},{\"id\":\"b\",\"label\":\"Beta\",\"detail\":\"second\"}]}");
        return pack(allocCopy("{\"ok\":true}"));
    }
    if (std.mem.indexOf(u8, req, "\"kind\":\"picker_select\"") != null) {
        if (std.mem.indexOf(u8, req, "\"callback_id\":42") != null and std.mem.indexOf(u8, req, "\"item_id\":\"a\"") != null) {
            _ = hostCall("ui.set_status", "{\"text\":\"picked:42:a\"}");
        } else if (std.mem.indexOf(u8, req, "\"callback_id\":42") != null and std.mem.indexOf(u8, req, "\"item_id\":\"b\"") != null) {
            _ = hostCall("ui.set_status", "{\"text\":\"picked:42:b\"}");
        } else {
            _ = hostCall("ui.set_status", "{\"text\":\"picked:unexpected\"}");
        }
        return pack(allocCopy("{\"ok\":true}"));
    }
    return pack(allocCopy("{\"ok\":true}"));
}
