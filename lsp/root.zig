//! The language server client. Port of `crates/editor_lsp`, starting with what goes over a
//! server's pipes.

const std = @import("std");

pub const wire = @import("wire.zig");
pub const protocol = @import("protocol.zig");
pub const proc = @import("proc.zig");
pub const supervisor = @import("supervisor.zig");
pub const manager = @import("manager.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("fake_lsp_test.zig");
    _ = @import("supervisor_test.zig");
    _ = @import("manager_test.zig");
}
