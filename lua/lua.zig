//! Bindings for the part of Lua 5.4's C API the config loader uses, and the sandboxed VM
//! `init.lua` runs in. Declared by hand, from `lua.h`/`lauxlib.h` of the `lua-src` crate
//! (Lua 5.4.8) `build.zig.zon` pins and `build.zig` compiles.

const std = @import("std");

pub const State = opaque {};
/// The debug record a hook gets; the port does not read it.
pub const Debug = opaque {};

pub const Number = f64;
pub const Integer = i64;

/// `lua_CFunction`.
pub const CFn = *const fn (?*State) callconv(.c) c_int;
/// `lua_Alloc`: Lua's memory comes from here (`ptr == null` allocates, `nsize == 0` frees).
pub const AllocFn = *const fn (ud: ?*anyopaque, ptr: ?*anyopaque, osize: usize, nsize: usize) callconv(.c) ?*anyopaque;
/// `lua_Hook`; hooks take no userdata.
pub const HookFn = *const fn (?*State, ?*Debug) callconv(.c) void;

pub const ok: c_int = 0; // LUA_OK
pub const multret: c_int = -1; // LUA_MULTRET
pub const tnil: c_int = 0;
pub const tboolean: c_int = 1;
pub const tnumber: c_int = 3;
pub const tstring: c_int = 4;
pub const ttable: c_int = 5;
/// `LUA_MASKCOUNT`: call the hook every `count` instructions.
pub const mask_count: c_int = 1 << 3;
/// `LUA_REGISTRYINDEX` = `-LUAI_MAXSTACK - 1000` with the default `LUAI_MAXSTACK`.
pub const registry_index: c_int = -1_001_000;
/// `LUA_RIDX_GLOBALS`: where the global table lives in the registry.
pub const ridx_globals: Integer = 2;

pub extern fn lua_newstate(f: AllocFn, ud: ?*anyopaque) ?*State;
pub extern fn lua_close(L: ?*State) void;
pub extern fn lua_settop(L: ?*State, idx: c_int) void;
pub extern fn lua_gettop(L: ?*State) c_int;
pub extern fn lua_type(L: ?*State, idx: c_int) c_int;
pub extern fn lua_typename(L: ?*State, tp: c_int) [*:0]const u8;
pub extern fn lua_absindex(L: ?*State, idx: c_int) c_int;
pub extern fn lua_tolstring(L: ?*State, idx: c_int, len: ?*usize) ?[*]const u8;
pub extern fn lua_tonumberx(L: ?*State, idx: c_int, isnum: ?*c_int) Number;
pub extern fn lua_toboolean(L: ?*State, idx: c_int) c_int;
pub extern fn lua_rawlen(L: ?*State, idx: c_int) usize;
pub extern fn lua_getglobal(L: ?*State, name: [*:0]const u8) c_int;
pub extern fn lua_setglobal(L: ?*State, name: [*:0]const u8) void;
pub extern fn lua_getfield(L: ?*State, idx: c_int, k: [*:0]const u8) c_int;
pub extern fn lua_setfield(L: ?*State, idx: c_int, k: [*:0]const u8) void;
pub extern fn lua_rawgeti(L: ?*State, idx: c_int, n: Integer) c_int;
pub extern fn lua_rawget(L: ?*State, idx: c_int) c_int;
pub extern fn lua_rawset(L: ?*State, idx: c_int) void;
pub extern fn lua_next(L: ?*State, idx: c_int) c_int;
pub extern fn lua_createtable(L: ?*State, narr: c_int, nrec: c_int) void;
pub extern fn lua_pushnil(L: ?*State) void;
pub extern fn lua_pushnumber(L: ?*State, n: Number) void;
pub extern fn lua_pushinteger(L: ?*State, n: Integer) void;
pub extern fn lua_checkstack(L: ?*State, n: c_int) c_int;
pub extern fn lua_rotate(L: ?*State, idx: c_int, n: c_int) void;
pub extern fn lua_pushlightuserdata(L: ?*State, p: ?*anyopaque) void;
pub extern fn lua_touserdata(L: ?*State, idx: c_int) ?*anyopaque;
pub extern fn lua_pushboolean(L: ?*State, b: c_int) void;
pub extern fn lua_pushlstring(L: ?*State, s: [*]const u8, len: usize) ?[*]const u8;
pub extern fn lua_pushcclosure(L: ?*State, f: CFn, n: c_int) void;
pub extern fn lua_pushvalue(L: ?*State, idx: c_int) void;
pub extern fn lua_tointegerx(L: ?*State, idx: c_int, isnum: ?*c_int) Integer;
pub extern fn lua_isinteger(L: ?*State, idx: c_int) c_int;
pub extern fn lua_sethook(L: ?*State, f: ?HookFn, mask: c_int, count: c_int) c_int;
/// `lua_getextraspace`: the `LUA_EXTRASPACE` bytes right before the state.
pub fn getextraspace(L: ?*State) ?*anyopaque {
    const p: [*]u8 = @ptrCast(L orelse return null);
    return @ptrCast(p - @sizeOf(usize));
}
pub extern fn lua_error(L: ?*State) c_int;
pub extern fn luaL_loadbufferx(L: ?*State, buff: [*]const u8, sz: usize, name: [*:0]const u8, mode: ?[*:0]const u8) c_int;
pub extern fn luaL_requiref(L: ?*State, modname: [*:0]const u8, openf: CFn, glb: c_int) void;
extern fn luaopen_base(L: ?*State) c_int;
extern fn luaopen_string(L: ?*State) c_int;
extern fn luaopen_math(L: ?*State) c_int;
extern fn luaopen_utf8(L: ?*State) c_int;

/// Pushes the global table.
pub fn pushGlobals(L: ?*State) void {
    _ = lua_rawgeti(L, registry_index, ridx_globals);
}

/// The globals table as the absolute stack index below these values.
pub fn globalsIndex(L: ?*State) c_int {
    pushGlobals(L);
    const idx = lua_gettop(L);
    lua_pushnil(L); // Keep the table on the stack; callers pop it with `lua_settop`.
    return idx;
}

/// What the sandbox's allocator and hook share.
pub const Budget = struct {
    used: usize = 0,
    limit: usize,
    /// Instructions run so far, in hook steps.
    steps: u64 = 0,
    step_limit: u64,
};

fn allocate(ud: ?*anyopaque, ptr: ?*anyopaque, osize: usize, nsize: usize) callconv(.c) ?*anyopaque {
    const budget: *Budget = @ptrCast(@alignCast(ud orelse return null));
    if (nsize == 0) {
        if (ptr) |p| {
            budget.used -|= osize;
            std.c.free(p);
        }
        return null;
    }
    // With no block, `osize` is the kind of object being allocated, not a size.
    const old: usize = if (ptr == null) 0 else osize;
    if (budget.used -| old + nsize > budget.limit) return null;
    budget.used = budget.used -| old + nsize;
    if (ptr) |p| return std.c.realloc(p, nsize);
    return std.c.malloc(nsize);
}

/// The instruction limit, raised from the hook: Lua unwinds to the running `pcall` with the
/// message on the stack.
fn onHook(L: ?*State, _: ?*Debug) callconv(.c) void {
    const slot: *?*Budget = @ptrCast(@alignCast(getextraspace(L) orelse return));
    const budget = slot.* orelse return;
    budget.steps += 10_000;
    if (budget.steps <= budget.step_limit) return;
    const msg = "lua config exceeded instruction limit";
    _ = lua_pushlstring(L, msg, msg.len);
    _ = lua_error(L);
    unreachable;
}

/// How a VM's evaluation ends.
pub const Error = error{Lua};

/// A sandboxed Lua VM with a memory cap and an instruction budget.
pub const Vm = struct {
    gpa: std.mem.Allocator,
    L: *State,
    budget: *Budget,

    /// The sandbox of Rust's `eval_lua_config`: no I/O, OS, package or debug libraries, at
    /// most `limit_bytes` of Lua memory and `step_limit` instructions.
    pub fn init(gpa: std.mem.Allocator, limit_bytes: usize, step_limit: u64) !Vm {
        const budget = try gpa.create(Budget);
        errdefer gpa.destroy(budget);
        budget.* = .{ .limit = limit_bytes, .step_limit = step_limit };
        const L = lua_newstate(allocate, budget) orelse return error.Lua;
        errdefer lua_close(L);
        const extra = getextraspace(L) orelse return error.Lua;
        @as(*?*Budget, @ptrCast(@alignCast(extra))).* = budget;
        _ = lua_sethook(L, onHook, mask_count, 10_000);
        // Base is always there (Rust's mlua loads it too); string, math and utf8 are what
        // the config language needs.
        luaL_requiref(L, "_G", luaopen_base, 1);
        lua_settop(L, 0);
        luaL_requiref(L, "string", luaopen_string, 1);
        luaL_requiref(L, "math", luaopen_math, 1);
        luaL_requiref(L, "utf8", luaopen_utf8, 1);
        lua_settop(L, 0);
        return .{ .gpa = gpa, .L = L, .budget = budget };
    }

    pub fn deinit(v: *Vm) void {
        lua_close(v.L);
        v.gpa.destroy(v.budget);
        v.* = undefined;
    }

    /// Loads `source` as the chunk `init.lua` and runs it with one result, which stays on
    /// the stack. On `error.Lua` the error message is on the stack instead.
    pub fn eval(v: *Vm, source: []const u8) Error!void {
        return v.evalChunk(source, "@init.lua");
    }

    /// `eval` with the chunk named `name` in error messages (`@` + a file name).
    pub fn evalChunk(v: *Vm, source: []const u8, name: [*:0]const u8) Error!void {
        if (luaL_loadbufferx(v.L, source.ptr, source.len, name, null) != ok) return error.Lua;
        if (lua_pcallk(v.L, 0, 1, 0, null, null) != ok) return error.Lua;
    }

    /// Calls `f` under `pcall` with `ctx` (light userdata) as its first argument and the
    /// `nargs` values on top of the stack after it, which it consumes; `nresults` results stay
    /// on the stack. Anything Lua raises inside, running out of the memory budget or an
    /// `error`, unwinds to here as `error.Lua` with the message on the stack, instead of
    /// reaching Lua's panic handler. `f` must keep no Zig resources across Lua calls that may
    /// raise, since unwinding skips its frames.
    pub fn protect(v: *Vm, f: CFn, ctx: ?*anyopaque, nargs: c_int, nresults: c_int) Error!void {
        // Neither push allocates: a C function without upvalues is a light value.
        if (lua_checkstack(v.L, 2) == 0) return error.Lua;
        lua_pushcclosure(v.L, f, 0);
        lua_pushlightuserdata(v.L, ctx);
        lua_rotate(v.L, -(nargs + 2), 2);
        if (lua_pcallk(v.L, nargs + 1, nresults, 0, null, null) != ok) return error.Lua;
    }

    /// The string at `idx`, or null.
    pub fn string(v: *Vm, idx: c_int, len: *usize) ?[]const u8 {
        const p = lua_tolstring(v.L, idx, len) orelse return null;
        return p[0..len.*];
    }

    /// Copies the string at `idx` into `arena`.
    pub fn stringOwned(v: *Vm, arena: std.mem.Allocator, idx: c_int) ?[]const u8 {
        var len: usize = 0;
        const s = v.string(idx, &len) orelse return null;
        return arena.dupe(u8, s) catch @panic("out of memory");
    }

    pub fn number(v: *Vm, idx: c_int) ?Number {
        var is_num: c_int = 0;
        const n = lua_tonumberx(v.L, idx, &is_num);
        return if (is_num != 0) n else null;
    }

    pub fn boolean(v: *Vm, idx: c_int) bool {
        return lua_toboolean(v.L, idx) != 0;
    }

    pub fn isTable(v: *Vm, idx: c_int) bool {
        return lua_type(v.L, idx) == ttable;
    }

    pub fn isNil(v: *Vm, idx: c_int) bool {
        return lua_type(v.L, idx) == tnil;
    }

    pub fn getfield(v: *Vm, idx: c_int, key: []const u8) void {
        var buf: [64]u8 = undefined;
        if (key.len >= buf.len - 1) @panic("lua field key too long");
        @memcpy(buf[0..key.len], key);
        buf[key.len] = 0;
        _ = lua_getfield(v.L, idx, @ptrCast(&buf));
    }

    pub fn settop(v: *Vm, idx: c_int) void {
        lua_settop(v.L, idx);
    }

    pub fn pop(v: *Vm, n: usize) void {
        lua_settop(v.L, lua_gettop(v.L) - @as(c_int, @intCast(n)));
    }

    /// Removes what the config language must not reach: the file loaders, `require` (C
    /// modules), and `print` (the process's stdout may be the editor's terminal).
    pub fn sandbox(v: *Vm) void {
        for ([_][*:0]const u8{ "dofile", "loadfile", "load", "require", "print" }) |name| {
            lua_pushnil(v.L);
            lua_setglobal(v.L, name);
        }
    }

    /// Registers `pb = { config = {}, setup = function(opts) pb.config = opts end }`.
    pub fn installPb(v: *Vm) void {
        lua_createtable(v.L, 0, 2);
        lua_createtable(v.L, 0, 0);
        lua_setfield(v.L, -2, "config");
        lua_pushcclosure(v.L, setup, 0);
        lua_setfield(v.L, -2, "setup");
        lua_setglobal(v.L, "pb");
    }

    fn setup(L: ?*State) callconv(.c) c_int {
        _ = lua_getglobal(L, "pb");
        lua_pushvalue(L, 1);
        lua_setfield(L, -2, "config");
        lua_settop(L, 0);
        return 0;
    }

    /// `pb.config`, the table `pb.setup` installs (it stays on the stack).
    pub fn pushPbConfig(v: *Vm) void {
        _ = lua_getglobal(v.L, "pb");
        _ = lua_getfield(v.L, -1, "config");
    }

    /// Reads the integer at `idx`, when it is one.
    pub fn integer(v: *Vm, idx: c_int) ?Integer {
        var is_num: c_int = 0;
        if (lua_isinteger(v.L, idx) == 0) return null;
        const n = lua_tointegerx(v.L, idx, &is_num);
        return if (is_num != 0) n else null;
    }

    /// The error message on top of the stack, copied into `arena`.
    pub fn errorText(v: *Vm, arena: std.mem.Allocator) []const u8 {
        var len: usize = 0;
        const s = v.string(-1, &len) orelse return "lua config error";
        return arena.dupe(u8, s) catch @panic("out of memory");
    }
};

extern fn lua_pcallk(L: ?*State, nargs: c_int, nresults: c_int, errfunc: c_int, ctx: ?*anyopaque, k: ?*anyopaque) c_int;

const t = std.testing;

test "a runtime error comes back as text" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    var vm: Vm = try .init(t.allocator, 16 << 20, 100_000_000);
    defer vm.deinit();
    try t.expectError(error.Lua, vm.eval("error('boom')"));
    const text = vm.errorText(arena_state.allocator());
    try t.expect(std.mem.indexOf(u8, text, "boom") != null);
}

test "a syntax error comes back as text" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    var vm: Vm = try .init(t.allocator, 16 << 20, 100_000_000);
    defer vm.deinit();
    try t.expectError(error.Lua, vm.eval("local = ="));
    const text = vm.errorText(arena_state.allocator());
    try t.expect(std.mem.indexOf(u8, text, "init.lua") != null);
}

test "a sandboxed VM evaluates a table" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    var vm: Vm = try .init(t.allocator, 16 << 20, 100_000_000);
    defer vm.deinit();
    try vm.eval("return { answer = 42, name = 'ok' }");
    try t.expectEqual(ttable, lua_type(vm.L, -1));
    vm.getfield(-1, "answer");
    try t.expectEqual(@as(?f64, 42), vm.number(-1));
    vm.pop(1);
    vm.getfield(-1, "name");
    var len: usize = 0;
    try t.expectEqualStrings("ok", vm.string(-1, &len).?);
}

test "the instruction limit ends the loop" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    var vm: Vm = try .init(t.allocator, 16 << 20, 1_000_000);
    defer vm.deinit();
    try t.expectError(error.Lua, vm.eval("while true do end"));
    const text = vm.errorText(arena_state.allocator());
    try t.expect(std.mem.indexOf(u8, text, "instruction limit") != null);
}

test "the memory limit fails an allocation" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    var vm: Vm = try .init(t.allocator, 1 << 20, 1_000_000_000);
    defer vm.deinit();
    try t.expectError(error.Lua, vm.eval("local t = {} for i = 1, 1000000 do t[i] = ('x'):rep(64) end"));
}
