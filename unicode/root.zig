//! Unicode text segmentation and character properties, shared by every module that lays
//! out or edits text.

pub const grapheme = @import("grapheme.zig");
pub const chars = @import("chars.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
