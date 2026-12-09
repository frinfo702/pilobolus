//! The workspace index. Port of `crates/editor_index`, starting with what is extracted from
//! each file: tags and imports from `tags.scm` and import queries, and trigrams.

const std = @import("std");

pub const lang = @import("lang.zig");
pub const trigram = @import("trigram.zig");
pub const ignore = @import("ignore.zig");
pub const scan = @import("scan.zig");
pub const extract = @import("extract.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("extract_fixture_test.zig");
    _ = @import("scan_fixture_test.zig");
}
