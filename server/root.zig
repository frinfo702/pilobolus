//! The headless server. Port of `crates/editor_server`, starting with its core: documents,
//! views and their diffs, prompts and outside writes.

const std = @import("std");

pub const line_ops = @import("line_ops.zig");
pub const viewport = @import("viewport.zig");
pub const blocks = @import("blocks.zig");
pub const cells = @import("cells.zig");
pub const plugin_keys = @import("plugin_keys.zig");
pub const server = @import("server.zig");
pub const clipboard = @import("clipboard.zig");
pub const ipc = @import("ipc.zig");
pub const watcher = @import("watcher.zig");
pub const services = @import("services.zig");
pub const config = @import("config.zig");
pub const editorconfig = @import("editorconfig.zig");
pub const project_trust = @import("project_trust.zig");
pub const lang_registry = @import("lang_registry.zig");
pub const editor_settings = @import("editor_settings.zig");
pub const Server = server.Server;
pub const Outcome = server.Outcome;

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(server);
    _ = @import("server_test.zig");
    _ = @import("nav_test.zig");
    _ = @import("lsp_test.zig");
    _ = @import("capture_test.zig");
    _ = @import("fixture_test.zig");
    _ = @import("ipc_test.zig");
    _ = @import("watcher.zig");
    _ = @import("substitute.zig");
    _ = @import("cmdline.zig");
    _ = @import("nav.zig");
    _ = @import("hover.zig");
    _ = @import("clipboard.zig");
    _ = @import("snap_test.zig");
    _ = @import("services_test.zig");
    _ = @import("plugin_test.zig");
    _ = @import("settings_test.zig");
    _ = @import("editor_settings.zig");
    _ = @import("viewport.zig");
    _ = @import("blocks.zig");
    _ = @import("cells.zig");
    _ = @import("plugin_keys.zig");
}
