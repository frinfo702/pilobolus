//! The workspace index. Port of `crates/editor_index`, starting with what is extracted from
//! each file: tags and imports from `tags.scm` and import queries, and trigrams.

const std = @import("std");

pub const lang = @import("lang.zig");
pub const trigram = @import("trigram.zig");
pub const ignore = @import("ignore.zig");
pub const scan = @import("scan.zig");
pub const extract = @import("extract.zig");
pub const sqlite = @import("sqlite.zig");
pub const store = @import("store.zig");
pub const paths = @import("paths.zig");
pub const names = @import("names.zig");
pub const idset = @import("idset.zig");
pub const segment = @import("segment.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("extract_fixture_test.zig");
    _ = @import("scan_fixture_test.zig");
    _ = @import("store_fixture_test.zig");
    _ = @import("names_fixture_test.zig");
    _ = @import("segment_fixture_test.zig");
}
