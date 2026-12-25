//! WAMR-backed Wasm plugin runtime.
//!
//! Each `Instance` owns one loaded Wasm module, its instantiated linear memory, and an
//! execution environment (`wasm_exec_env_t`). The global WAMR runtime is initialized once
//! per process and registers the single `pb.pb_host_call` native symbol; per-instance host
//! dispatch is routed via `wasm_runtime_set_user_data(exec_env, ctx)` so multiple plugin
//! instances can coexist safely.
//!
//! Thread ownership: an `Instance` is not concurrently callable; callers serialize calls
//! per-instance (e.g. from the plugin's worker thread) and never hold `server_mutex` while
//! invoking Wasm.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const wamr = @import("wamr.zig");
const abi = @import("abi.zig");
const GuestSlice = abi.GuestSlice;

const log = std.log.scoped(.plugin);

/// Default WAMR operand stack size per plugin instance (64 KiB).
pub const default_stack_size: u32 = 64 * 1024;
/// Default WAMR host-managed heap size (0: plugins manage their own linear memory via `pb_alloc`).
pub const default_heap_size: u32 = 0;
/// Default execution timeout for `pb_init` (ms).
pub const default_init_timeout_ms: u64 = 2000;
/// Default execution timeout for `pb_handle` (ms).
/// Longer than `default_exec_timeout_ms` (5s) so a slow `backend.exec` call can finish
/// and return its output to Wasm before the handle watchdog fires.
pub const default_handle_timeout_ms: u64 = 15_000;

/// Callback invoked whenever a Wasm plugin calls `pb.pb_host_call(op, req_json)`.
/// The returned JSON slice is allocated in `arena` (freed right after copying into guest memory).
pub const HostHandler = struct {
    ctx: ?*anyopaque = null,
    func: *const fn (ctx: ?*anyopaque, arena: Allocator, op: []const u8, req_json: []const u8) []const u8,
};

pub const LoadError = error{
    RuntimeInitFailed,
    LoadFailed,
    InstantiateFailed,
    MissingExport,
    UnsupportedAbi,
    ExecEnvFailed,
    OutOfMemory,
};

pub const CallError = error{
    MissingExport,
    Trap,
    Timeout,
    InvalidGuestMemory,
    PayloadTooLarge,
    OutOfMemory,
};

/// Global one-time WAMR runtime initialization.
var init_mutex: Io.Mutex = .init;
var runtime_initialized: bool = false;
var host_symbols = [_]wamr.NativeSymbol{
    .{
        .symbol = abi.imports.host_call,
        .func_ptr = @ptrCast(&nativeHostCall),
        .signature = abi.imports.host_call_sig,
        .attachment = null,
    },
    .{
        .symbol = abi.imports.host_take,
        .func_ptr = @ptrCast(&nativeHostTake),
        .signature = abi.imports.host_take_sig,
        .attachment = null,
    },
};

fn ensureRuntimeInit(io: Io) LoadError!void {
    init_mutex.lockUncancelable(io);
    defer init_mutex.unlock(io);
    if (runtime_initialized) return;
    if (!wamr.wasm_runtime_init()) return error.RuntimeInitFailed;
    if (!wamr.wasm_runtime_register_natives(
        abi.imports.module_name,
        &host_symbols,
        host_symbols.len,
    )) {
        wamr.wasm_runtime_destroy();
        return error.RuntimeInitFailed;
    }
    runtime_initialized = true;
}

/// Active call context attached to `exec_env` user data during a Wasm call.
const CallContext = struct {
    inst: *Instance,
    handler: HostHandler,
    /// Stashed response when `pb_host_call` exceeded `out_cap`, awaiting `pb_host_take`.
    pending_resp: ?[]u8 = null,

    fn clearPending(c: *CallContext) void {
        if (c.pending_resp) |buf| {
            c.inst.gpa.free(buf);
            c.pending_resp = null;
        }
    }
};

/// Native trampoline registered as
/// `pb.pb_host_call(op_ptr, op_len, req_ptr, req_len, out_ptr, out_cap) -> i32`.
/// Writes the JSON response directly into the guest-supplied output buffer so the host
/// never re-enters Wasm on an active `exec_env`. When the response exceeds `out_cap`,
/// stashes it on `CallContext` and returns `-@max(resp.len, 2)` (`<= -2`) so the guest
/// can allocate a buffer of that size and retrieve it via `pb_host_take` without
/// re-executing side-effecting operations.
fn nativeHostCall(
    exec_env: *wamr.ExecEnv,
    op_ptr: u32,
    op_len: u32,
    req_ptr: u32,
    req_len: u32,
    out_ptr: u32,
    out_cap: u32,
) callconv(.c) i32 {
    const raw_ud = wamr.wasm_runtime_get_user_data(exec_env) orelse return -1;
    const call_ctx: *CallContext = @ptrCast(@alignCast(raw_ud));
    const inst = call_ctx.inst;
    call_ctx.clearPending();

    if (op_len > abi.max_payload_bytes or req_len > abi.max_payload_bytes) return -1;
    const op = inst.readGuestSlice(op_ptr, op_len) orelse return -1;
    const req = inst.readGuestSlice(req_ptr, req_len) orelse return -1;

    var arena: std.heap.ArenaAllocator = .init(inst.gpa);
    defer arena.deinit();

    const op_copy = arena.allocator().dupe(u8, op) catch return -1;
    const req_copy = arena.allocator().dupe(u8, req) catch return -1;

    const resp = call_ctx.handler.func(call_ctx.handler.ctx, arena.allocator(), op_copy, req_copy);
    if (resp.len == 0) return 0;
    if (resp.len > abi.max_payload_bytes) return -1;
    if (resp.len > out_cap) {
        call_ctx.pending_resp = inst.gpa.dupe(u8, resp) catch return -1;
        return -@as(i32, @intCast(@max(resp.len, 2)));
    }

    const dst = inst.readGuestSliceMut(out_ptr, @intCast(resp.len)) orelse return -1;
    @memcpy(dst, resp);
    return @intCast(resp.len);
}

/// Native trampoline registered as `pb.pb_host_take(out_ptr, out_cap) -> i32`.
/// Drains the stashed response from the preceding `pb_host_call`.
fn nativeHostTake(
    exec_env: *wamr.ExecEnv,
    out_ptr: u32,
    out_cap: u32,
) callconv(.c) i32 {
    const raw_ud = wamr.wasm_runtime_get_user_data(exec_env) orelse return -1;
    const call_ctx: *CallContext = @ptrCast(@alignCast(raw_ud));
    const inst = call_ctx.inst;
    const resp = call_ctx.pending_resp orelse return -1;

    if (resp.len > out_cap) {
        return -@as(i32, @intCast(@max(resp.len, 2)));
    }
    const dst = inst.readGuestSliceMut(out_ptr, @intCast(resp.len)) orelse return -1;
    @memcpy(dst, resp);
    const n: i32 = @intCast(resp.len);
    call_ctx.clearPending();
    return n;
}

/// A live Wasm plugin instance.
pub const Instance = struct {
    gpa: Allocator,
    io: Io,
    /// WAMR modifies/retains the wasm buffer for the lifetime of `module`.
    wasm_buf: []u8,
    module: *wamr.Module,
    module_inst: *wamr.ModuleInst,
    exec_env: *wamr.ExecEnv,
    fn_abi_version: *wamr.FunctionInst,
    fn_alloc: *wamr.FunctionInst,
    fn_dealloc: *wamr.FunctionInst,
    fn_init: *wamr.FunctionInst,
    fn_handle: ?*wamr.FunctionInst,
    /// Last trap/load error message for diagnostics (owned).
    last_error: ?[]u8 = null,
    /// Largest request and response of a call.
    max_payload: u32 = abi.max_payload_bytes,

    pub fn load(gpa: Allocator, io: Io, wasm_bytes: []const u8) LoadError!*Instance {
        try ensureRuntimeInit(io);

        const buf = try gpa.dupe(u8, wasm_bytes);
        errdefer gpa.free(buf);

        var err_buf: [256]u8 = undefined;
        const module = wamr.wasm_runtime_load(
            buf.ptr,
            @intCast(buf.len),
            &err_buf,
            err_buf.len,
        ) orelse {
            log.warn("(plugin.Instance.load) wasm_runtime_load failed: {s}", .{cstr(&err_buf)});
            return error.LoadFailed;
        };
        errdefer wamr.wasm_runtime_unload(module);

        const module_inst = wamr.wasm_runtime_instantiate(
            module,
            default_stack_size,
            default_heap_size,
            &err_buf,
            err_buf.len,
        ) orelse {
            log.warn("(plugin.Instance.load) wasm_runtime_instantiate failed: {s}", .{cstr(&err_buf)});
            return error.InstantiateFailed;
        };
        errdefer wamr.wasm_runtime_deinstantiate(module_inst);

        const exec_env = wamr.wasm_runtime_create_exec_env(module_inst, default_stack_size) orelse {
            return error.ExecEnvFailed;
        };
        errdefer wamr.wasm_runtime_destroy_exec_env(exec_env);

        const fn_abi_version = wamr.wasm_runtime_lookup_function(module_inst, abi.exports.abi_version) orelse return error.MissingExport;
        const fn_alloc = wamr.wasm_runtime_lookup_function(module_inst, abi.exports.alloc) orelse return error.MissingExport;
        const fn_dealloc = wamr.wasm_runtime_lookup_function(module_inst, abi.exports.dealloc) orelse return error.MissingExport;
        const fn_init = wamr.wasm_runtime_lookup_function(module_inst, abi.exports.init) orelse return error.MissingExport;
        const fn_handle = wamr.wasm_runtime_lookup_function(module_inst, abi.exports.handle);

        // Verify ABI version before returning the instance.
        var argv = [_]u32{0};
        if (!wamr.wasm_runtime_call_wasm(exec_env, fn_abi_version, 0, &argv)) {
            wamr.wasm_runtime_clear_exception(module_inst);
            return error.UnsupportedAbi;
        }
        if (argv[0] != abi.version) {
            log.warn("(plugin.Instance.load) unsupported ABI version {}, expected {}", .{ argv[0], abi.version });
            return error.UnsupportedAbi;
        }

        const inst = try gpa.create(Instance);
        inst.* = .{
            .gpa = gpa,
            .io = io,
            .wasm_buf = buf,
            .module = module,
            .module_inst = module_inst,
            .exec_env = exec_env,
            .fn_abi_version = fn_abi_version,
            .fn_alloc = fn_alloc,
            .fn_dealloc = fn_dealloc,
            .fn_init = fn_init,
            .fn_handle = fn_handle,
        };
        return inst;
    }

    pub fn destroy(inst: *Instance) void {
        if (inst.last_error) |e| inst.gpa.free(e);
        wamr.wasm_runtime_destroy_exec_env(inst.exec_env);
        wamr.wasm_runtime_deinstantiate(inst.module_inst);
        wamr.wasm_runtime_unload(inst.module);
        inst.gpa.free(inst.wasm_buf);
        inst.gpa.destroy(inst);
    }

    /// Terminates a currently executing Wasm call (safe to call from a watchdog thread).
    pub fn terminate(inst: *Instance) void {
        wamr.wasm_runtime_terminate(inst.module_inst);
    }

    /// Calls `pb_init(config_json)` with the default init timeout and returns owned JSON.
    pub fn callInit(inst: *Instance, allocator: Allocator, config_json: []const u8, handler: HostHandler) CallError![]u8 {
        return inst.callInitWithTimeout(allocator, config_json, handler, default_init_timeout_ms);
    }

    pub fn callInitWithTimeout(inst: *Instance, allocator: Allocator, config_json: []const u8, handler: HostHandler, timeout_ms: u64) CallError![]u8 {
        return inst.callJsonFunc(allocator, inst.fn_init, config_json, handler, timeout_ms);
    }

    /// Calls `pb_handle(event_json)` with the default handle timeout and returns owned JSON.
    pub fn callHandle(inst: *Instance, allocator: Allocator, event_json: []const u8, handler: HostHandler) CallError![]u8 {
        return inst.callHandleWithTimeout(allocator, event_json, handler, default_handle_timeout_ms);
    }

    pub fn callHandleWithTimeout(inst: *Instance, allocator: Allocator, event_json: []const u8, handler: HostHandler, timeout_ms: u64) CallError![]u8 {
        const func = inst.fn_handle orelse return error.MissingExport;
        return inst.callJsonFunc(allocator, func, event_json, handler, timeout_ms);
    }

    const Watchdog = struct {
        mutex: Io.Mutex = .init,
        cond: Io.Condition = .init,
        done: bool = false,
        timed_out: bool = false,
        inst: *Instance,
        timeout_ms: u64,

        fn run(w: *Watchdog) void {
            const io = w.inst.io;
            const deadline = Io.Clock.Timestamp.now(io, .awake).addDuration(.{
                .raw = .fromMilliseconds(@intCast(w.timeout_ms)),
                .clock = .awake,
            });
            w.mutex.lockUncancelable(io);
            defer w.mutex.unlock(io);
            while (!w.done) {
                w.cond.waitTimeout(io, &w.mutex, .{ .deadline = deadline }) catch {
                    if (!w.done) {
                        w.timed_out = true;
                        w.inst.terminate();
                    }
                    return;
                };
            }
        }
    };

    fn callJsonFunc(
        inst: *Instance,
        allocator: Allocator,
        func: *wamr.FunctionInst,
        req_json: []const u8,
        handler: HostHandler,
        timeout_ms: u64,
    ) CallError![]u8 {
        if (req_json.len > inst.max_payload) return error.PayloadTooLarge;

        var call_ctx: CallContext = .{ .inst = inst, .handler = handler };
        defer call_ctx.clearPending();
        wamr.wasm_runtime_set_user_data(inst.exec_env, &call_ctx);
        defer wamr.wasm_runtime_set_user_data(inst.exec_env, null);

        const req_slice = try inst.writeGuestBytes(req_json);
        defer inst.freeGuestBytes(req_slice);

        var watchdog: Watchdog = .{ .inst = inst, .timeout_ms = timeout_ms };
        const wd_thread: ?std.Thread = if (timeout_ms > 0)
            std.Thread.spawn(.{}, Watchdog.run, .{&watchdog}) catch null
        else
            null;

        var argv = [_]u32{ req_slice.ptr, req_slice.len };
        const call_ok = wamr.wasm_runtime_call_wasm(inst.exec_env, func, 2, &argv);

        // Join the watchdog before inspecting `timed_out` so a late timeout firing right
        // after `call_wasm` returns cannot leave a dangling "terminated by user" exception.
        if (wd_thread) |th| {
            watchdog.mutex.lockUncancelable(inst.io);
            watchdog.done = true;
            watchdog.cond.signal(inst.io);
            watchdog.mutex.unlock(inst.io);
            th.join();
        }

        if (!call_ok) {
            inst.captureException();
            if (watchdog.timed_out) return error.Timeout;
            return error.Trap;
        }
        if (watchdog.timed_out) {
            wamr.wasm_runtime_clear_exception(inst.module_inst);
            return error.Timeout;
        }

        // WAMR returns i64 in argv[0] (low 32 bits) and argv[1] (high 32 bits) on little-endian.
        const packed_ret: u64 = (@as(u64, argv[1]) << 32) | @as(u64, argv[0]);
        const ret_slice = GuestSlice.unpack(packed_ret);
        if (ret_slice.len == 0) return allocator.dupe(u8, "");
        if (ret_slice.len > inst.max_payload) return error.PayloadTooLarge;

        const guest_bytes = inst.readGuestSlice(ret_slice.ptr, ret_slice.len) orelse return error.InvalidGuestMemory;
        const out = try allocator.dupe(u8, guest_bytes);
        inst.freeGuestBytes(ret_slice);
        return out;
    }

    fn writeGuestBytes(inst: *Instance, bytes: []const u8) CallError!GuestSlice {
        if (bytes.len == 0) return GuestSlice.empty();
        var argv = [_]u32{@intCast(bytes.len)};
        if (!wamr.wasm_runtime_call_wasm(inst.exec_env, inst.fn_alloc, 1, &argv)) {
            inst.captureException();
            return error.Trap;
        }
        const ptr = argv[0];
        if (ptr == 0) return error.InvalidGuestMemory;
        const native = inst.readGuestSliceMut(ptr, @intCast(bytes.len)) orelse return error.InvalidGuestMemory;
        @memcpy(native, bytes);
        return .{ .ptr = ptr, .len = @intCast(bytes.len) };
    }

    fn freeGuestBytes(inst: *Instance, slice: GuestSlice) void {
        if (slice.ptr == 0 or slice.len == 0) return;
        var argv = [_]u32{ slice.ptr, slice.len };
        if (!wamr.wasm_runtime_call_wasm(inst.exec_env, inst.fn_dealloc, 2, &argv)) {
            wamr.wasm_runtime_clear_exception(inst.module_inst);
        }
    }

    fn readGuestSlice(inst: *Instance, ptr: u32, len: u32) ?[]const u8 {
        if (len == 0) return "";
        if (!wamr.wasm_runtime_validate_app_addr(inst.module_inst, ptr, len)) return null;
        const native = wamr.wasm_runtime_addr_app_to_native(inst.module_inst, ptr) orelse return null;
        return @as([*]const u8, @ptrCast(native))[0..len];
    }

    fn readGuestSliceMut(inst: *Instance, ptr: u32, len: u32) ?[]u8 {
        if (len == 0) return &.{};
        if (!wamr.wasm_runtime_validate_app_addr(inst.module_inst, ptr, len)) return null;
        const native = wamr.wasm_runtime_addr_app_to_native(inst.module_inst, ptr) orelse return null;
        return @as([*]u8, @ptrCast(native))[0..len];
    }

    fn captureException(inst: *Instance) void {
        if (inst.last_error) |old| inst.gpa.free(old);
        inst.last_error = null;
        if (wamr.wasm_runtime_get_exception(inst.module_inst)) |exc| {
            inst.last_error = inst.gpa.dupe(u8, std.mem.span(exc)) catch null;
        }
        wamr.wasm_runtime_clear_exception(inst.module_inst);
    }
};

fn cstr(buf: []const u8) []const u8 {
    return std.mem.sliceTo(buf, 0);
}

const testing = std.testing;
const build_options = @import("build_options");

test "plugin.Instance: loads test_plugin.wasm, runs init, host_call, handle, and survives trap" {
    if (!@hasDecl(build_options, "test_plugin_wasm")) return;
    const wasm_bytes = try Io.Dir.cwd().readFileAlloc(testing.io, build_options.test_plugin_wasm, testing.allocator, .limited(4 * 1024 * 1024));
    defer testing.allocator.free(wasm_bytes);

    const inst = try Instance.load(testing.allocator, testing.io, wasm_bytes);
    defer inst.destroy();

    const Record = struct {
        calls: usize = 0,
        last_op: [64]u8 = undefined,
        last_op_len: usize = 0,
    };
    var rec: Record = .{};
    const handler: HostHandler = .{
        .ctx = &rec,
        .func = struct {
            fn handle(ctx: ?*anyopaque, arena: Allocator, op: []const u8, req: []const u8) []const u8 {
                const r: *Record = @ptrCast(@alignCast(ctx.?));
                r.calls += 1;
                const n = @min(op.len, r.last_op.len);
                @memcpy(r.last_op[0..n], op[0..n]);
                r.last_op_len = n;
                return std.fmt.allocPrint(arena, "{{\"ok\":true,\"echo\":{s}}}", .{req}) catch "{\"ok\":false}";
            }
        }.handle,
    };

    const init_res = try inst.callInit(testing.allocator, "{\"hello\":\"world\"}", handler);
    defer testing.allocator.free(init_res);
    try testing.expect(rec.calls >= 1);
    try testing.expectEqualStrings("ui.register_command", rec.last_op[0..rec.last_op_len]);
    try testing.expect(std.mem.indexOf(u8, init_res, "\"status\":\"ready\"") != null);

    // Normal handle call
    const h_res = try inst.callHandle(testing.allocator, "{\"kind\":\"ping\"}", handler);
    defer testing.allocator.free(h_res);
    try testing.expectEqualStrings("{\"pong\":true}", h_res);

    // Trap recovery: plugin executes unreachable, host survives and can still call it again
    try testing.expectError(error.Trap, inst.callHandle(testing.allocator, "{\"kind\":\"trap\"}", handler));
    try testing.expect(inst.last_error != null);

    const after_trap = try inst.callHandle(testing.allocator, "{\"kind\":\"ping\"}", handler);
    defer testing.allocator.free(after_trap);
    try testing.expectEqualStrings("{\"pong\":true}", after_trap);

    // Oversized host response: guest receives -(needed) and retrieves it via pb_host_take
    // without re-executing the host handler.
    const calls_before = rec.calls;
    const big_res = try inst.callHandle(testing.allocator, "{\"kind\":\"small_buf\"}", handler);
    defer testing.allocator.free(big_res);
    try testing.expectEqual(calls_before + 1, rec.calls);
    try testing.expect(std.mem.indexOf(u8, big_res, "\"ok\":true") != null);

    // Watchdog timeout: an infinite loop is terminated and returns error.Timeout.
    try testing.expectError(error.Timeout, inst.callHandleWithTimeout(testing.allocator, "{\"kind\":\"loop\"}", handler, 100));
}
