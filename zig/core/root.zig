//! The headless editing engine: the command algebra, cluster and word boundaries,
//! selections and keymap dialects. Port of `crates/editor_core`, in progress.

const std = @import("std");

pub const command = @import("command.zig");
pub const grapheme = @import("grapheme.zig");
pub const selection = @import("selection.zig");
pub const dialect = @import("dialect/dialect.zig");

pub const Command = command.Command;
pub const SelectionRange = selection.SelectionRange;
pub const SelectionSet = selection.SelectionSet;
pub const AnchoredSelection = selection.AnchoredSelection;
pub const Dialect = dialect.Dialect;

test {
    std.testing.refAllDecls(command);
    std.testing.refAllDecls(grapheme);
    std.testing.refAllDecls(selection);
    std.testing.refAllDecls(dialect);
    _ = @import("dialect/dialect_fixture_test.zig");
    _ = @import("grapheme_fixture_test.zig");
}
