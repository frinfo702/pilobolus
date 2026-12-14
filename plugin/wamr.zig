//! Hand-written bindings for the WAMR (WebAssembly Micro Runtime) C API (`wasm_export.h`),
//! compiled from the release tarball `build.zig.zon` pins. Kept minimal so only the symbols
//! `plugin/runtime.zig` calls are linked.

const std = @import("std");

pub const Module = opaque {};
pub const ModuleInst = opaque {};
pub const ExecEnv = opaque {};
pub const FunctionInst = opaque {};

pub const NativeSymbol = extern struct {
    symbol: [*:0]const u8,
    func_ptr: *const anyopaque,
    signature: ?[*:0]const u8 = null,
    attachment: ?*anyopaque = null,
};

/// `wasm_runtime_init`: initializes WAMR with the system allocator.
pub extern fn wasm_runtime_init() bool;
pub extern fn wasm_runtime_destroy() void;

pub extern fn wasm_runtime_register_natives(
    module_name: [*:0]const u8,
    native_symbols: [*]NativeSymbol,
    n_native_symbols: u32,
) bool;

pub extern fn wasm_runtime_load(
    buf: [*]u8,
    size: u32,
    error_buf: [*]u8,
    error_buf_size: u32,
) ?*Module;

pub extern fn wasm_runtime_unload(module: *Module) void;

pub extern fn wasm_runtime_instantiate(
    module: *Module,
    default_stack_size: u32,
    host_managed_heap_size: u32,
    error_buf: [*]u8,
    error_buf_size: u32,
) ?*ModuleInst;

pub extern fn wasm_runtime_deinstantiate(module_inst: *ModuleInst) void;

pub extern fn wasm_runtime_create_exec_env(
    module_inst: *ModuleInst,
    stack_size: u32,
) ?*ExecEnv;

pub extern fn wasm_runtime_destroy_exec_env(exec_env: *ExecEnv) void;

pub extern fn wasm_runtime_get_module_inst(exec_env: *ExecEnv) ?*ModuleInst;

pub extern fn wasm_runtime_set_user_data(exec_env: *ExecEnv, user_data: ?*anyopaque) void;
pub extern fn wasm_runtime_get_user_data(exec_env: *ExecEnv) ?*anyopaque;

pub extern fn wasm_runtime_lookup_function(
    module_inst: *ModuleInst,
    name: [*:0]const u8,
) ?*FunctionInst;

pub extern fn wasm_runtime_call_wasm(
    exec_env: *ExecEnv,
    function: *FunctionInst,
    argc: u32,
    argv: [*]u32,
) bool;

pub extern fn wasm_runtime_get_exception(module_inst: *ModuleInst) ?[*:0]const u8;
pub extern fn wasm_runtime_clear_exception(module_inst: *ModuleInst) void;
pub extern fn wasm_runtime_terminate(module_inst: *ModuleInst) void;

pub extern fn wasm_runtime_validate_app_addr(
    module_inst: *ModuleInst,
    app_offset: u64,
    size: u64,
) bool;

pub extern fn wasm_runtime_addr_app_to_native(
    module_inst: *ModuleInst,
    app_offset: u64,
) ?*anyopaque;
