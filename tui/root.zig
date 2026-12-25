//! The terminal client: screen grid, ANSI renderer and virtual terminal, input decoding,
//! and the view client. Port of `crates/editor_tui`.

pub const style = @import("style.zig");
pub const grid = @import("grid.zig");
pub const renderer = @import("renderer.zig");
pub const vt = @import("vt.zig");
pub const input_decoder = @import("input_decoder.zig");
pub const appearance = @import("appearance.zig");
pub const num = @import("num.zig");
pub const client = @import("client.zig");
pub const terminal = @import("terminal.zig");

test {
    _ = @import("transcript_test.zig");
}

test {
    @import("std").testing.refAllDecls(@This());
}
