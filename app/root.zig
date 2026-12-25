//! What the `pb` binary needs around the editor: finding the workspace and its server, and
//! updating itself.

pub const paths = @import("paths.zig");
pub const query_cli = @import("query_cli.zig");
pub const connect = @import("connect.zig");
pub const update = @import("update.zig");
pub const proxy = @import("proxy.zig");
pub const plugin_cli = @import("plugin_cli.zig");
pub const project_trust_prompt = @import("project_trust_prompt.zig");

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("query_cli_test.zig");
}
