//! The client/server protocol and the text geometry both sides share.
//! Port of `crates/editor_protocol`.

pub const width = @import("width.zig");
pub const layout = @import("layout.zig");
pub const serde = @import("serde.zig");
pub const input = @import("input.zig");
pub const events = @import("events.zig");
pub const query = @import("query.zig");
pub const view = @import("view.zig");
pub const codec = @import("codec.zig");
pub const clone = @import("clone.zig");

pub const ClientMessage = view.ClientMessage;
pub const ServerMessage = view.ServerMessage;
pub const protocol_version = view.protocol_version;

test {
    @import("std").testing.refAllDecls(@This());
}
