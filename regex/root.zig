//! Regular expressions with the semantics of Rust's `regex` crate: the index's grep and,
//! through `regex.zig`, the trigram analysis of a search.

const std = @import("std");

pub const ranges = @import("ranges.zig");
pub const syntax = @import("syntax.zig");
pub const tables = @import("tables.zig");
const regex = @import("regex.zig");
pub const Regex = regex.Regex;
pub const Scratch = regex.Scratch;
pub const Match = regex.Match;
pub const Options = regex.Options;
pub const escape = regex.escape;
pub const wantsCaseInsensitive = regex.wantsCaseInsensitive;

test {
    std.testing.refAllDecls(@This());
    _ = regex;
    _ = @import("regex_fixture_test.zig");
}
