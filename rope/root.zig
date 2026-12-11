//! UTF-8 text in a sum tree of chunks. Port of `crates/rope` (from Zed).

const rope = @import("rope.zig");
pub const Rope = rope.Rope;
pub const Cursor = rope.Cursor;
pub const Chunks = rope.Chunks;
pub const Chars = rope.Chars;
pub const Bytes = rope.Bytes;
pub const Lines = rope.Lines;
pub const ChunkBitmaps = rope.ChunkBitmaps;
pub const dim = rope.dim;
pub const Chunk = rope.Chunk;
pub const ChunkSlice = rope.ChunkSlice;
pub const ChunkSummary = rope.ChunkSummary;
pub const Bitmap = rope.Bitmap;
pub const Point = rope.Point;
pub const PointUtf16 = rope.PointUtf16;
pub const OffsetUtf16 = rope.OffsetUtf16;
pub const TextSummary = rope.TextSummary;
pub const Bias = rope.Bias;
pub const random_text = @import("random_text.zig");

test {
    _ = @import("chunk_test.zig");
    _ = @import("rope_test.zig");
    _ = @import("rope_fixture_test.zig");
    @import("std").testing.refAllDecls(@This());
    @import("std").testing.refAllDecls(rope);
    @import("std").testing.refAllDecls(@import("chunk.zig"));
    @import("std").testing.refAllDecls(@import("types.zig"));
}
