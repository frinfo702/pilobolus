//! The headless editing engine: the command algebra, cluster and word boundaries, and
//! selections. Port of `crates/editor_core`, in progress.

const std = @import("std");

pub const command = @import("command.zig");
pub const grapheme = @import("grapheme.zig");
pub const selection = @import("selection.zig");

pub const Command = command.Command;
pub const SelectionRange = selection.SelectionRange;
pub const SelectionSet = selection.SelectionSet;
pub const AnchoredSelection = selection.AnchoredSelection;

test {
    std.testing.refAllDecls(command);
    std.testing.refAllDecls(grapheme);
    std.testing.refAllDecls(selection);
    _ = @import("grapheme_fixture_test.zig");
}
