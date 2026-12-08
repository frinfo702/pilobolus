//! Zig port of Pilobolus. Modules land here crate by crate (see README.md); until the
//! cutover the Rust workspace is the shipping build and the reference these modules are
//! tested against.

pub const testdata = @import("testdata.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
