//! Pilobolus: the terminal editor, the workspace server and the libraries they share.

pub const testdata = @import("testdata.zig");
pub const unicode = @import("unicode/root.zig");
pub const protocol = @import("protocol/root.zig");
pub const tui = @import("tui/root.zig");
pub const capture = @import("capture/root.zig");
pub const clock = @import("clock/root.zig");
pub const sum_tree = @import("sum_tree/root.zig");
pub const rope = @import("rope/root.zig");
pub const text = @import("text/root.zig");
pub const diff = @import("diff/diff.zig");
pub const core = @import("core/root.zig");
pub const index = @import("index/root.zig");
pub const regex = @import("regex/root.zig");
pub const lsp = @import("lsp/root.zig");
pub const lua = @import("lua/root.zig");
pub const plugin = @import("plugin/root.zig");
test {
    _ = @import("official-plugins/notebook/notebook.zig");
    _ = @import("official-plugins/devcontainer/container.zig");
    _ = @import("official-plugins/rex/placement.zig");
    _ = @import("official-plugins/typst-preview/pages.zig");
}
pub const server = @import("server/root.zig");
pub const app = @import("app/root.zig");
pub const shell = @import("shell/root.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
