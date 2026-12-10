//! The language server client. Port of `crates/editor_lsp`, starting with what goes over a
//! server's pipes.

const std = @import("std");

pub const wire = @import("wire.zig");

test {
    std.testing.refAllDecls(@This());
}
