//! The test language server's executable (`zig/lsp/fake_lsp.zig`), rooted here so that it
//! reaches the modules it shares with the port.

pub const main = @import("lsp/fake_lsp.zig").main;
