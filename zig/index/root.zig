//! The workspace index. Port of `crates/editor_index`: what is extracted from each file (tags
//! and imports from `tags.scm` and import queries, and trigrams), the stores they go to, the
//! service that keeps them up to date (`index.zig`) and the queries over them (`query.zig`).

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
pub const index = @import("index.zig");
pub const query = @import("query.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("extract_fixture_test.zig");
    _ = @import("scan_fixture_test.zig");
    _ = @import("store_fixture_test.zig");
    _ = @import("names_fixture_test.zig");
    _ = @import("segment_fixture_test.zig");
    _ = @import("index_test.zig");
    _ = @import("incremental_test.zig");
    _ = @import("sigkill_test.zig");
}
