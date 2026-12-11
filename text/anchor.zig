//! Ported from zed-industries/zed@344bcda06a42124147911e689684d48a8853ef6b,
//! `crates/text/src/anchor.rs` (vendored here as `crates/text`). GPL-3.0-or-later.
//!
//! `OffsetRangeExt` is not ported: convert each end with `BufferSnapshot.toOffset` and
//! friends.

const std = @import("std");
const Order = std.math.Order;
const st = @import("../sum_tree/sum_tree.zig");
const clock = @import("../clock/clock.zig");
const text = @import("text.zig");
const BufferId = text.BufferId;
const BufferSnapshot = text.BufferSnapshot;
const Bias = st.Bias;
const Range = @import("patch.zig").Range;

/// A timestamped position in a buffer: the text inserted by the operation at `timestamp`,
/// at byte `offset` into it, attached to the character before (`.left`) or after
/// (`.right`) that offset.
pub const Anchor = struct {
    timestamp: clock.Lamport,
    offset: u32,
    bias: Bias,
    buffer_id: BufferId,

    pub fn init(timestamp: clock.Lamport, offset: u32, bias: Bias, buffer_id: BufferId) Anchor {
        return .{ .timestamp = timestamp, .offset = offset, .bias = bias, .buffer_id = buffer_id };
    }

    /// Before every position of the buffer.
    pub fn minForBuffer(buffer_id: BufferId) Anchor {
        return .init(.min, 0, .left, buffer_id);
    }

    /// After every position of the buffer.
    pub fn maxForBuffer(buffer_id: BufferId) Anchor {
        return .init(.max, std.math.maxInt(u32), .right, buffer_id);
    }

    pub fn minMinRangeForBuffer(buffer_id: BufferId) Range(Anchor) {
        return .init(minForBuffer(buffer_id), minForBuffer(buffer_id));
    }

    pub fn minMaxRangeForBuffer(buffer_id: BufferId) Range(Anchor) {
        return .init(minForBuffer(buffer_id), maxForBuffer(buffer_id));
    }

    /// The order of two anchors in `buffer`, which must be able to resolve both.
    pub fn cmp(a: *const Anchor, b: *const Anchor, buffer: *const BufferSnapshot) Order {
        const fragment_id_comparison: Order = if (a.timestamp.eql(b.timestamp))
            .eq
        else
            buffer.fragmentIdForAnchor(a).order(buffer.fragmentIdForAnchor(b).*);
        if (fragment_id_comparison != .eq) return fragment_id_comparison;
        const offset_comparison = std.math.order(a.offset, b.offset);
        if (offset_comparison != .eq) return offset_comparison;
        return std.math.order(@backingInt(a.bias), @backingInt(b.bias));
    }

    pub fn min(a: *const Anchor, b: *const Anchor, buffer: *const BufferSnapshot) *const Anchor {
        return if (a.cmp(b, buffer) != .gt) a else b;
    }

    pub fn max(a: *const Anchor, b: *const Anchor, buffer: *const BufferSnapshot) *const Anchor {
        return if (a.cmp(b, buffer) != .lt) a else b;
    }

    /// The anchor at the same position with bias `bias`.
    pub fn withBias(a: *const Anchor, bias: Bias, buffer: *const BufferSnapshot) Anchor {
        return switch (bias) {
            .left => a.biasLeft(buffer),
            .right => a.biasRight(buffer),
        };
    }

    pub fn biasLeft(a: *const Anchor, buffer: *const BufferSnapshot) Anchor {
        return switch (a.bias) {
            .left => a.*,
            .right => buffer.anchorBefore(a.*),
        };
    }

    pub fn biasRight(a: *const Anchor, buffer: *const BufferSnapshot) Anchor {
        return switch (a.bias) {
            .left => buffer.anchorAfter(a.*),
            .right => a.*,
        };
    }

    /// The position of the anchor in `content`, measured in text dimension `D` (one of
    /// `rope.dim`).
    pub fn summary(a: *const Anchor, comptime D: type, content: *const BufferSnapshot) D.Value {
        return content.summaryForAnchor(D, a);
    }

    /// Whether the anchor is inside a visible fragment of `buffer`.
    pub fn isValid(a: *const Anchor, buffer: *const BufferSnapshot) bool {
        if (a.buffer_id != buffer.remote_id) return false;
        if (a.isMin() or a.isMax()) return true;
        const fragment_id = buffer.tryFragmentIdForAnchor(a) orelse return false;
        const fragment = buffer.findFragment(fragment_id) orelse return false;
        return fragment.visible;
    }

    pub fn isMin(a: *const Anchor) bool {
        return a.timestamp.eql(.min) and a.offset == 0 and a.bias == .left;
    }

    pub fn isMax(a: *const Anchor) bool {
        return a.timestamp.eql(.max) and a.offset == std.math.maxInt(u32) and a.bias == .right;
    }

    pub fn eql(a: Anchor, b: Anchor) bool {
        return a.timestamp.eql(b.timestamp) and a.offset == b.offset and a.bias == b.bias and a.buffer_id == b.buffer_id;
    }

    /// The anchor's fields as bytes: buffer id, offset, timestamp value, replica id (all
    /// little-endian) and bias.
    pub fn opaqueId(a: *const Anchor) [20]u8 {
        var bytes: [20]u8 = @splat(0);
        std.mem.writeInt(u64, bytes[0..8], @backingInt(a.buffer_id), .little);
        std.mem.writeInt(u32, bytes[8..12], a.offset, .little);
        std.mem.writeInt(u32, bytes[12..16], a.timestamp.value, .little);
        std.mem.writeInt(u16, bytes[16..18], a.timestamp.replica_id.int(), .little);
        bytes[18] = @backingInt(a.bias);
        return bytes;
    }

    /// As Rust's `Debug`.
    pub fn format(a: Anchor, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (a.isMin()) return w.print("Anchor::min({d})", .{@backingInt(a.buffer_id)});
        if (a.isMax()) return w.print("Anchor::max({d})", .{@backingInt(a.buffer_id)});
        try w.print("Anchor {{ timestamp: {f}, offset: {d}, bias: {s}, buffer_id: {d} }}", .{
            a.timestamp, a.offset, @tagName(a.bias), @backingInt(a.buffer_id),
        });
    }
};

/// Comparisons of anchor ranges (Rust's `AnchorRangeExt`).
pub const AnchorRange = struct {
    /// By start, then longer ranges first.
    pub fn cmp(a: Range(Anchor), b: Range(Anchor), buffer: *const BufferSnapshot) Order {
        const o = a.start.cmp(&b.start, buffer);
        return if (o == .eq) b.end.cmp(&a.end, buffer) else o;
    }

    pub fn overlaps(a: Range(Anchor), b: Range(Anchor), buffer: *const BufferSnapshot) bool {
        return a.start.cmp(&b.end, buffer) == .lt and b.start.cmp(&a.end, buffer) == .lt;
    }

    pub fn containsAnchor(a: Range(Anchor), b: Anchor, buffer: *const BufferSnapshot) bool {
        return a.start.cmp(&b, buffer) != .gt and a.end.cmp(&b, buffer) != .lt;
    }
};
