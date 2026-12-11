//! Test helpers for the rope: random text (see `random_text.zig`) and character offsets.

const std = @import("std");
const Allocator = std.mem.Allocator;
const random_text = @import("random_text.zig");

pub const randomChar = random_text.randomChar;
pub const randomText = random_text.randomText;
pub const randomStringWithUtf8Len = random_text.randomStringWithUtf8Len;
pub const utf8Len = random_text.utf8Len;
pub const utf16Len = random_text.utf16Len;

/// The byte offset of each character, and (with `with_end`) the end.
pub fn charOffsets(gpa: Allocator, text: []const u8, with_end: bool) []usize {
    var out: std.ArrayList(usize) = .empty;
    var i: usize = 0;
    while (i < text.len) : (i += std.unicode.utf8ByteSequenceLength(text[i]) catch unreachable) {
        out.append(gpa, i) catch @panic("OOM");
    }
    if (with_end) out.append(gpa, text.len) catch @panic("OOM");
    return out.toOwnedSlice(gpa) catch @panic("OOM");
}

/// Moves `offset` to a character boundary of `text`, in the direction of `bias`.
pub fn clipOffset(text: []const u8, offset_in: usize, bias: enum { left, right }) usize {
    var offset = offset_in;
    while (offset < text.len and offset > 0 and (text[offset] & 0xC0) == 0x80) {
        switch (bias) {
            .left => offset -= 1,
            .right => offset += 1,
        }
    }
    return offset;
}
