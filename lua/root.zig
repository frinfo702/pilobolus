//! The sandboxed Lua 5.4 VM `init.lua` is evaluated in.

pub const lua = @import("lua.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
