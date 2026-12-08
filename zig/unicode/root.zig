//! Unicode text segmentation shared by every module that lays out text.

pub const grapheme = @import("grapheme.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
