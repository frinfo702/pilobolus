//! The client/server protocol and the text geometry both sides share.
//! Port of `crates/editor_protocol`.

pub const width = @import("width.zig");
pub const layout = @import("layout.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
