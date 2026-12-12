//! The headless editing engine: the command algebra, cluster and word boundaries,
//! selections and keymap dialects. Port of `crates/editor_core`.

const std = @import("std");

pub const command = @import("command.zig");
pub const grapheme = @import("grapheme.zig");
pub const search = @import("search.zig");
pub const selection = @import("selection.zig");
pub const dialect = @import("dialect/dialect.zig");
pub const syntax = @import("syntax/syntax.zig");
pub const document = @import("document.zig");

pub const Command = command.Command;
pub const SelectionRange = selection.SelectionRange;
pub const SelectionSet = selection.SelectionSet;
pub const AnchoredSelection = selection.AnchoredSelection;
pub const Dialect = dialect.Dialect;
pub const Document = document.Document;
pub const ViewContext = document.ViewContext;
pub const RegisterBank = document.RegisterBank;

test {
    std.testing.refAllDecls(command);
    std.testing.refAllDecls(grapheme);
    std.testing.refAllDecls(search);
    _ = search;
    std.testing.refAllDecls(selection);
    std.testing.refAllDecls(dialect);
    _ = @import("dialect/dialect_fixture_test.zig");
    std.testing.refAllDecls(syntax);
    std.testing.refAllDecls(@import("syntax/query.zig"));
    _ = @import("syntax/syntax_test.zig");
    _ = @import("syntax/syntax_fixture_test.zig");
    _ = @import("syntax/regex_fixture_test.zig");
    _ = @import("grapheme_fixture_test.zig");
    std.testing.refAllDecls(document);
    _ = @import("document_test.zig");
    _ = @import("document_fixture_test.zig");
}
