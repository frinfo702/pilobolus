//! `pb-zig run`: one command under a pseudo-terminal, recorded through the workspace server.

pub const run = @import("run.zig");
pub const sink = @import("sink.zig");

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("run.zig");
    _ = @import("integration.zig");
}
