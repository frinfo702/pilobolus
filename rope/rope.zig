//! Ported from zed-industries/zed@344bcda06a42124147911e689684d48a8853ef6b,
//! `crates/rope/src/rope.rs` (vendored here as `crates/rope`). GPL-3.0-or-later.
//!
//! A rope: UTF-8 text in a sum tree of chunks, cheap to clone and to edit in the middle, and
//! searchable by byte offset, UTF-16 offset, point or UTF-16 point.
//!
//! Text passed in must be valid UTF-8, and offsets passed in must lie on character
//! boundaries unless a function says otherwise. Read-only functions take no allocator:
//! chunk dimensions own no memory, so walking the tree never allocates.
//!
//! Not ported: the parallel construction of large ropes (`push` builds them on one thread),
//! `DimensionPair`, `Unclipped` (see `types.zig`), `io::Read` (`Bytes.read` stands in), and
//! the `Debug` output.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const st = @import("../sum_tree/sum_tree.zig");
const chunk_ = @import("chunk.zig");
const types = @import("types.zig");

pub const Chunk = chunk_.Chunk;
pub const ChunkSlice = chunk_.ChunkSlice;
pub const ChunkSummary = chunk_.ChunkSummary;
pub const Bitmap = chunk_.Bitmap;
pub const Point = types.Point;
pub const PointUtf16 = types.PointUtf16;
pub const OffsetUtf16 = types.OffsetUtf16;
pub const TextSummary = types.TextSummary;
pub const Bias = st.Bias;

const max_base = chunk_.max_base;
const min_base = chunk_.min_base;
const isCharBoundaryStr = chunk_.isCharBoundaryStr;

/// For cursors that only read: chunk dimensions own no memory, so nothing allocates.
const no_alloc = Allocator.failing;

/// The measures of text a rope can be searched and summarized by (Rust's `TextDimension`).
/// Each is a sum tree dimension of `ChunkSummary`, and also builds its value from a text
/// summary or a chunk slice.
pub const dim = struct {
    /// Bytes (Rust's `usize`).
    pub const Offset = TextDim(usize, struct {
        fn fromSummary(s: *const types.TextSummary) usize {
            return s.len;
        }
        fn fromChunk(c: ChunkSlice) usize {
            return c.len();
        }
        fn addAssign(v: *usize, o: *const usize) void {
            v.* += o.*;
        }
    });

    pub const OffsetUtf16 = TextDim(types.OffsetUtf16, struct {
        fn fromSummary(s: *const types.TextSummary) types.OffsetUtf16 {
            return s.len_utf16;
        }
        fn fromChunk(c: ChunkSlice) types.OffsetUtf16 {
            return c.lenUtf16();
        }
        fn addAssign(v: *types.OffsetUtf16, o: *const types.OffsetUtf16) void {
            v.addAssign(o.*);
        }
    });

    pub const Point = TextDim(types.Point, struct {
        fn fromSummary(s: *const types.TextSummary) types.Point {
            return s.lines;
        }
        fn fromChunk(c: ChunkSlice) types.Point {
            return c.lines();
        }
        fn addAssign(v: *types.Point, o: *const types.Point) void {
            v.addAssign(o.*);
        }
    });

    pub const PointUtf16 = TextDim(types.PointUtf16, struct {
        fn fromSummary(s: *const types.TextSummary) types.PointUtf16 {
            return s.linesUtf16();
        }
        fn fromChunk(c: ChunkSlice) types.PointUtf16 {
            return .init(c.lines().row, c.lastLineLenUtf16());
        }
        fn addAssign(v: *types.PointUtf16, o: *const types.PointUtf16) void {
            v.addAssign(o.*);
        }
    });

    pub const TextSummary = TextDim(types.TextSummary, struct {
        fn fromSummary(s: *const types.TextSummary) types.TextSummary {
            return s.*;
        }
        fn fromChunk(c: ChunkSlice) types.TextSummary {
            return c.textSummary();
        }
        fn addAssign(v: *types.TextSummary, o: *const types.TextSummary) void {
            v.addAssign(o);
        }
    });

    /// Two dimensions measured at once (Rust's `Dimensions<D1, D2, ()>`); seeking compares
    /// the first.
    pub fn Pair(comptime D1: type, comptime D2: type) type {
        const Base = st.Dimensions(D1, D2, st.Unit);
        return struct {
            pub const Value = Base.Value;
            pub const zero = Base.zero;
            pub const add = Base.add;

            pub fn fromTextSummary(s: *const types.TextSummary) Value {
                return .{ .@"0" = D1.fromTextSummary(s), .@"1" = D2.fromTextSummary(s), .@"2" = {} };
            }

            pub fn fromChunk(c: ChunkSlice) Value {
                return .{ .@"0" = D1.fromChunk(c), .@"1" = D2.fromChunk(c), .@"2" = {} };
            }

            pub fn addAssign(v: *Value, o: *const Value) void {
                D1.addAssign(&v.@"0", &o.@"0");
                D2.addAssign(&v.@"1", &o.@"1");
            }
        };
    }

    fn TextDim(comptime V: type, comptime impl: type) type {
        return struct {
            pub const Value = V;

            pub fn zero() V {
                return impl.fromSummary(&types.TextSummary{});
            }

            pub fn add(v: *V, s: *const ChunkSummary) void {
                impl.addAssign(v, &impl.fromSummary(&s.text));
            }

            pub const fromTextSummary = impl.fromSummary;
            pub const fromChunk = impl.fromChunk;
            pub const addAssign = impl.addAssign;
        };
    }
};

const ChunkCursor = st.Cursor(Chunk, dim.Offset);

pub const Rope = struct {
    tree: Tree,

    pub const Tree = st.SumTree(Chunk);

    pub fn init(gpa: Allocator) Rope {
        return .{ .tree = .init(gpa, {}) };
    }

    pub fn fromSlice(gpa: Allocator, text: []const u8) Rope {
        var r = init(gpa);
        r.push(gpa, text);
        return r;
    }

    pub fn deinit(r: *Rope, gpa: Allocator) void {
        r.tree.deinit(gpa);
        r.* = undefined;
    }

    pub fn clone(r: *const Rope, gpa: Allocator) Rope {
        return .{ .tree = r.tree.clone(gpa) };
    }

    const Found = struct { start: usize, item: ?*const Chunk };

    fn findOffset(r: *const Rope, offset: usize, bias: Bias) Found {
        const f = r.tree.find(dim.Offset, no_alloc, {}, &offset, bias);
        return .{ .start = f.start, .item = f.item };
    }

    /// Whether byte `offset` starts a character or is the end; false past the end.
    pub fn isCharBoundary(r: *const Rope, offset: usize) bool {
        if (r.tree.isEmpty()) return offset == 0;
        const f = r.findOffset(offset, .left);
        const c = f.item orelse return false;
        return c.isCharBoundary(offset - f.start);
    }

    /// Whether `offset` is a character boundary. When it is not, panics if `panic` is set or
    /// runtime safety is on, and otherwise logs an error and returns false.
    pub fn assertCharBoundary(r: *const Rope, comptime panic: bool, offset: usize) bool {
        if (r.tree.isEmpty() and offset == 0) return true;
        const f = r.findOffset(offset, .left);
        if (f.item) |c| return c.assertCharBoundary(panic, offset - f.start);
        if (panic) std.debug.panic("byte index {d} is out of bounds of rope (length: {d})", .{ offset, r.len() });
        std.log.scoped(.rope).err("byte index {d} is out of bounds of rope (length: {d})", .{ offset, r.len() });
        return false;
    }

    pub fn floorCharBoundary(r: *const Rope, index: usize) usize {
        if (index >= r.len()) return r.len();
        const f = r.findOffset(index, .left);
        const c = f.item orelse return r.len();
        return f.start + chunk_.floorCharBoundaryStr(c.text(), index - f.start);
    }

    pub fn ceilCharBoundary(r: *const Rope, index: usize) usize {
        if (index > r.len()) return r.len();
        const f = r.findOffset(index, .left);
        const c = f.item orelse return r.len();
        return f.start + chunk_.ceilCharBoundaryStr(c.text(), index - f.start);
    }

    /// Appends `other`, moved in.
    pub fn append(r: *Rope, gpa: Allocator, other_in: Rope) void {
        var other = other_in;
        if (other.tree.first()) |first_chunk| {
            const last_short = if (r.tree.last()) |c| c.len < min_base else false;
            if (last_short or first_chunk.len < min_base) {
                r.pushChunk(gpa, first_chunk.asSlice());
                var c = other.tree.cursor(st.Unit, gpa, {});
                c.next();
                c.next();
                const rest = c.suffix();
                c.deinit();
                other.deinit(gpa);
                r.tree.append(gpa, rest, {});
                r.checkInvariants();
                return;
            }
        }
        r.tree.append(gpa, other.tree, {});
        r.checkInvariants();
    }

    /// Replaces bytes `start..end` with `text`.
    pub fn replace(r: *Rope, gpa: Allocator, start: usize, end: usize, text: []const u8) void {
        var new_rope = Rope.init(gpa);
        var c = r.cursor(gpa, 0);
        new_rope.append(gpa, c.slice(start));
        c.seekForward(end);
        new_rope.push(gpa, text);
        new_rope.append(gpa, c.suffix());
        c.deinit();
        r.deinit(gpa);
        r.* = new_rope;
    }

    /// Bytes `start..end`, as a new rope.
    pub fn slice(r: *const Rope, gpa: Allocator, start: usize, end: usize) Rope {
        var c = r.cursor(gpa, 0);
        defer c.deinit();
        c.seekForward(start);
        return c.slice(end);
    }

    /// Rows `start..end`, as a new rope.
    pub fn sliceRows(r: *const Rope, gpa: Allocator, start: u32, end: u32) Rope {
        return r.slice(gpa, r.pointToOffset(.init(start, 0)), r.pointToOffset(.init(end, 0)));
    }

    pub fn push(r: *Rope, gpa: Allocator, text_in: []const u8) void {
        std.debug.assert(!std.debug.runtime_safety or std.unicode.utf8ValidateSlice(text_in));
        var text = text_in;
        r.tree.updateLast(gpa, {}, &text, struct {
            fn f(t: *[]const u8, last: *Chunk) void {
                const split_ix = if (last.len + t.len <= max_base) t.len else blk: {
                    var ix = @min(min_base -| last.len, t.len);
                    while (!isCharBoundaryStr(t.*, ix)) ix += 1;
                    break :blk ix;
                };
                last.pushStr(t.*[0..split_ix]);
                t.* = t.*[split_ix..];
            }
        }.f);

        if (text.len == 0) {
            r.checkInvariants();
            return;
        }

        const num_chunks = if (builtin.is_test) 16 else 4;
        // Room for `num_chunks` chunks, each of which may stop up to 4 bytes short of full
        // where a character would straddle its end.
        if (text.len > num_chunks * max_base - num_chunks * 4) return r.pushLarge(gpa, text);

        var new_chunks: [num_chunks]Chunk = undefined;
        var n: usize = 0;
        while (text.len > 0) : (n += 1) {
            const split_ix = splitIndex(text);
            new_chunks[n] = Chunk.init(text[0..split_ix]);
            text = text[split_ix..];
        }
        r.tree.extendSlice(gpa, new_chunks[0..n], {});
        r.checkInvariants();
    }

    /// The longest prefix of `text` that fits in a chunk and ends on a character boundary.
    fn splitIndex(text: []const u8) usize {
        var ix = @min(max_base, text.len);
        while (!isCharBoundaryStr(text, ix)) ix -= 1;
        return ix;
    }

    /// `push` for large texts: sizes the list of chunks once, for the worst case of every
    /// chunk ending 3 bytes short (a 4-byte character pushed to the next).
    fn pushLarge(r: *Rope, gpa: Allocator, text_in: []const u8) void {
        var text = text_in;
        const min_chunk_size = max_base - 3;
        var new_chunks = std.ArrayList(Chunk).initCapacity(gpa, std.math.divCeil(usize, text.len, min_chunk_size) catch unreachable) catch st.oom();
        defer new_chunks.deinit(gpa);
        while (text.len > 0) {
            const split_ix = splitIndex(text);
            new_chunks.appendAssumeCapacity(Chunk.init(text[0..split_ix]));
            text = text[split_ix..];
        }
        r.tree.extendSlice(gpa, new_chunks.items, {});
        r.checkInvariants();
    }

    fn pushChunk(r: *Rope, gpa: Allocator, chunk_in: ChunkSlice) void {
        var c = chunk_in;
        r.tree.updateLast(gpa, {}, &c, struct {
            fn f(s: *ChunkSlice, last: *Chunk) void {
                const split_ix = if (last.len + s.len() <= max_base) s.len() else blk: {
                    var ix = @min(min_base -| last.len, s.len());
                    while (!s.isCharBoundary(ix)) ix += 1;
                    break :blk ix;
                };
                const parts = s.splitAt(split_ix);
                last.append(parts[0]);
                s.* = parts[1];
            }
        }.f);
        if (!c.isEmpty()) r.tree.push(gpa, c.toChunk(), {});
    }

    pub fn pushFront(r: *Rope, gpa: Allocator, text: []const u8) void {
        if (text.len == 0) return;
        if (r.isEmpty()) return r.push(gpa, text);
        const first_len = if (r.tree.first()) |c| c.len else max_base;
        if (first_len + text.len <= max_base) {
            r.tree.updateFirst(gpa, {}, text, struct {
                fn f(t: []const u8, first: *Chunk) void {
                    first.prependStr(t);
                }
            }.f);
            r.checkInvariants();
            return;
        }
        const suffix = r.*;
        r.* = .fromSlice(gpa, text);
        r.append(gpa, suffix);
    }

    /// In tests: every chunk but the last holds at least `min_base` bytes, give or take a
    /// character that did not fit.
    fn checkInvariants(r: *const Rope) void {
        if (!builtin.is_test) return;
        var it = r.tree.iter();
        var prev: ?*const Chunk = null;
        while (it.next()) |c| {
            if (prev) |p| std.debug.assert(p.len + 3 >= min_base);
            prev = c;
        }
    }

    pub fn summary(r: *const Rope) TextSummary {
        return r.tree.summary().text;
    }

    pub fn len(r: *const Rope) usize {
        return r.summary().len;
    }

    pub fn isEmpty(r: *const Rope) bool {
        return r.len() == 0;
    }

    pub fn maxPoint(r: *const Rope) Point {
        return r.summary().lines;
    }

    pub fn maxPointUtf16(r: *const Rope) PointUtf16 {
        return r.summary().linesUtf16();
    }

    /// A cursor at byte `offset`, for slicing and summarizing forward from there.
    pub fn cursor(r: *const Rope, gpa: Allocator, offset: usize) Cursor {
        return .init(r, gpa, offset);
    }

    pub fn chars(r: *const Rope) Chars {
        return r.charsAt(0);
    }

    pub fn charsAt(r: *const Rope, start: usize) Chars {
        return .{ .chunks = r.chunksInRange(start, r.len()) };
    }

    pub fn reversedCharsAt(r: *const Rope, start: usize) Chars {
        return .{ .chunks = r.reversedChunksInRange(0, start) };
    }

    pub fn bytesInRange(r: *const Rope, start: usize, end: usize) Bytes {
        return .init(r, start, end, false);
    }

    pub fn reversedBytesInRange(r: *const Rope, start: usize, end: usize) Bytes {
        return .init(r, start, end, true);
    }

    pub fn chunks(r: *const Rope) Chunks {
        return r.chunksInRange(0, r.len());
    }

    pub fn chunksInRange(r: *const Rope, start: usize, end: usize) Chunks {
        return .init(r, start, end, false);
    }

    pub fn reversedChunksInRange(r: *const Rope, start: usize, end: usize) Chunks {
        return .init(r, start, end, true);
    }

    /// Finds the chunk containing `target` in dimension `D`, measuring its start in `D` and
    /// in `Out`.
    fn findPair(r: *const Rope, comptime D: type, comptime Out: type, target: *const D.Value, bias: Bias) struct { D.Value, Out.Value, ?*const Chunk } {
        const f = r.tree.find(dim.Pair(D, Out), no_alloc, {}, target, bias);
        return .{ f.start.@"0", f.start.@"1", f.item };
    }

    pub fn offsetToOffsetUtf16(r: *const Rope, offset: usize) OffsetUtf16 {
        const s = r.summary();
        if (offset >= s.len) return s.len_utf16;
        const start, const start_utf16, const item = r.findPair(dim.Offset, dim.OffsetUtf16, &offset, .left);
        const c = item orelse return start_utf16;
        return start_utf16.add(c.asSlice().offsetToOffsetUtf16(offset - start));
    }

    pub fn offsetUtf16ToOffset(r: *const Rope, offset: OffsetUtf16) usize {
        const s = r.summary();
        if (offset.order(s.len_utf16) != .lt) return s.len;
        const start, const start_offset, const item = r.findPair(dim.OffsetUtf16, dim.Offset, &offset, .left);
        const c = item orelse return start_offset;
        return start_offset + c.asSlice().offsetUtf16ToOffset(offset.sub(start));
    }

    pub fn offsetToPoint(r: *const Rope, offset: usize) Point {
        const s = r.summary();
        if (offset >= s.len) return s.lines;
        const start, const start_point, const item = r.findPair(dim.Offset, dim.Point, &offset, .left);
        const c = item orelse return start_point;
        return start_point.add(c.asSlice().offsetToPoint(offset - start));
    }

    pub fn offsetToPointUtf16(r: *const Rope, offset: usize) PointUtf16 {
        const s = r.summary();
        if (offset >= s.len) return s.linesUtf16();
        const start, const start_point, const item = r.findPair(dim.Offset, dim.PointUtf16, &offset, .left);
        const c = item orelse return start_point;
        return start_point.add(c.asSlice().offsetToPointUtf16(offset - start));
    }

    pub fn pointToPointUtf16(r: *const Rope, point: Point) PointUtf16 {
        const s = r.summary();
        if (point.order(s.lines) != .lt) return s.linesUtf16();
        const start, const start_point, const item = r.findPair(dim.Point, dim.PointUtf16, &point, .left);
        const c = item orelse return start_point;
        return start_point.add(c.asSlice().pointToPointUtf16(point.sub(start)));
    }

    pub fn pointUtf16ToPoint(r: *const Rope, point: PointUtf16) Point {
        const s = r.summary();
        if (point.order(s.linesUtf16()) != .lt) return s.lines;
        const start, const start_point, const item = r.findPair(dim.PointUtf16, dim.Point, &point, .left);
        const c = item orelse return start_point;
        const cs = c.asSlice();
        return start_point.add(cs.offsetToPoint(cs.pointUtf16ToOffset(point.sub(start), false)));
    }

    pub fn pointToOffset(r: *const Rope, point: Point) usize {
        const s = r.summary();
        if (point.order(s.lines) != .lt) return s.len;
        const start, const start_offset, const item = r.findPair(dim.Point, dim.Offset, &point, .left);
        const c = item orelse return start_offset;
        return start_offset + c.asSlice().pointToOffset(point.sub(start));
    }

    pub fn pointToOffsetUtf16(r: *const Rope, point: Point) OffsetUtf16 {
        const s = r.summary();
        if (point.order(s.lines) != .lt) return s.len_utf16;
        const start, const start_offset, const item = r.findPair(dim.Point, dim.OffsetUtf16, &point, .left);
        const c = item orelse return start_offset;
        return start_offset.add(c.asSlice().pointToOffsetUtf16(point.sub(start)));
    }

    pub fn pointUtf16ToOffset(r: *const Rope, point: PointUtf16) usize {
        return r.pointUtf16ToOffsetImpl(point, false);
    }

    pub fn pointUtf16ToOffsetUtf16(r: *const Rope, point: PointUtf16) OffsetUtf16 {
        const s = r.summary();
        if (point.order(s.linesUtf16()) != .lt) return s.len_utf16;
        const start, const start_offset, const item = r.findPair(dim.PointUtf16, dim.OffsetUtf16, &point, .left);
        const c = item orelse return start_offset;
        const cs = c.asSlice();
        return start_offset.add(cs.offsetToOffsetUtf16(cs.pointUtf16ToOffset(point.sub(start), false)));
    }

    /// `point` may lie past its row or inside a character; it is clipped to the left.
    pub fn unclippedPointUtf16ToOffset(r: *const Rope, point: PointUtf16) usize {
        return r.pointUtf16ToOffsetImpl(point, true);
    }

    fn pointUtf16ToOffsetImpl(r: *const Rope, point: PointUtf16, clip: bool) usize {
        const s = r.summary();
        if (point.order(s.linesUtf16()) != .lt) return s.len;
        const start, const start_offset, const item = r.findPair(dim.PointUtf16, dim.Offset, &point, .left);
        const c = item orelse return start_offset;
        return start_offset + c.asSlice().pointUtf16ToOffset(point.sub(start), clip);
    }

    /// `point` may lie past its row or inside a character; it is clipped to the left.
    pub fn unclippedPointUtf16ToPoint(r: *const Rope, point: PointUtf16) Point {
        const s = r.summary();
        if (point.order(s.linesUtf16()) != .lt) return s.lines;
        const start, const start_point, const item = r.findPair(dim.PointUtf16, dim.Point, &point, .left);
        const c = item orelse return start_point;
        return start_point.add(c.asSlice().unclippedPointUtf16ToPoint(point.sub(start)));
    }

    /// The nearest character boundary to `offset`, in the direction of `bias`.
    pub fn clipOffset(r: *const Rope, offset: usize, bias: Bias) usize {
        return switch (bias) {
            .left => r.floorCharBoundary(offset),
            .right => r.ceilCharBoundary(offset),
        };
    }

    pub fn clipOffsetUtf16(r: *const Rope, offset: OffsetUtf16, bias: Bias) OffsetUtf16 {
        const f = r.tree.find(dim.OffsetUtf16, no_alloc, {}, &offset, .right);
        const c = f.item orelse return r.summary().len_utf16;
        return f.start.add(c.asSlice().clipOffsetUtf16(offset.sub(f.start), bias));
    }

    /// The nearest grapheme cluster boundary to `point` on its row (or the end of the row, or
    /// of the rope), in the direction of `bias`.
    pub fn clipPoint(r: *const Rope, point: Point, bias: Bias) Point {
        const f = r.tree.find(dim.Point, no_alloc, {}, &point, .right);
        const c = f.item orelse return r.summary().lines;
        return f.start.add(c.asSlice().clipPoint(point.sub(f.start), bias));
    }

    /// `point` may lie past its row or inside a character.
    pub fn clipPointUtf16(r: *const Rope, point: PointUtf16, bias: Bias) PointUtf16 {
        const f = r.tree.find(dim.PointUtf16, no_alloc, {}, &point, .right);
        const c = f.item orelse return r.summary().linesUtf16();
        return f.start.add(c.asSlice().clipPointUtf16(point.sub(f.start), bias));
    }

    pub fn startsWith(r: *const Rope, pattern: []const u8) bool {
        if (pattern.len > r.len()) return false;
        var remaining = pattern;
        var it = r.chunksInRange(0, r.len());
        while (it.next()) |c| {
            const n = @min(remaining.len, c.len);
            if (!isCharBoundaryStr(c, n)) return false;
            if (!std.mem.startsWith(u8, remaining, c[0..n])) return false;
            remaining = remaining[n..];
            if (remaining.len == 0) return true;
        }
        return remaining.len == 0;
    }

    pub fn endsWith(r: *const Rope, pattern: []const u8) bool {
        if (pattern.len > r.len()) return false;
        var remaining = pattern;
        var it = r.reversedChunksInRange(0, r.len());
        while (it.next()) |c| {
            const from = c.len - @min(remaining.len, c.len);
            if (!isCharBoundaryStr(c, from)) return false;
            if (!std.mem.endsWith(u8, remaining, c[from..])) return false;
            remaining = remaining[0 .. remaining.len - (c.len - from)];
            if (remaining.len == 0) return true;
        }
        return remaining.len == 0;
    }

    /// The length of row `row` in bytes.
    pub fn lineLen(r: *const Rope, row: u32) u32 {
        return r.clipPoint(.init(row, std.math.maxInt(u32)), .left).column;
    }

    /// The whole text, in a slice the caller owns.
    pub fn toOwnedSlice(r: *const Rope, gpa: Allocator) []u8 {
        const out = gpa.alloc(u8, r.len()) catch st.oom();
        var i: usize = 0;
        var it = r.tree.iter();
        while (it.next()) |c| {
            @memcpy(out[i..][0..c.len], c.text());
            i += c.len;
        }
        return out;
    }

    /// Writes the text (Rust's `Display`).
    pub fn format(r: Rope, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var it = r.tree.iter();
        while (it.next()) |c| try w.writeAll(c.text());
    }
};

/// Slices and summarizes a rope forward from an offset.
pub const Cursor = struct {
    rope: *const Rope,
    chunks: ChunkCursor,
    offset_: usize,
    gpa: Allocator,

    pub fn init(rope: *const Rope, gpa: Allocator, start: usize) Cursor {
        var chunks = rope.tree.cursor(dim.Offset, gpa, {});
        _ = chunks.seek(&start, .right);
        return .{ .rope = rope, .chunks = chunks, .offset_ = start, .gpa = gpa };
    }

    pub fn deinit(c: *Cursor) void {
        c.chunks.deinit();
    }

    fn checkForward(c: *const Cursor, comptime what: []const u8, end_offset: usize) void {
        if (end_offset < c.offset_) std.debug.panic("cannot " ++ what ++ " backward from {d} to {d}", .{ c.offset_, end_offset });
        if (end_offset > c.rope.len()) @panic("cannot summarize past end of rope");
    }

    pub fn seekForward(c: *Cursor, end_offset: usize) void {
        c.checkForward("seek", end_offset);
        _ = c.chunks.seekForward(&end_offset, .right);
        c.offset_ = end_offset;
    }

    /// The text from here to `end_offset`, as a new rope; moves there.
    pub fn slice(c: *Cursor, end_offset: usize) Rope {
        c.checkForward("slice", end_offset);
        var s = Rope.init(c.gpa);
        if (c.chunks.item()) |start_chunk| {
            const chunk_start = c.chunks.start().*;
            const end_ix = @min(end_offset, c.chunks.end()) - chunk_start;
            s.pushChunk(c.gpa, start_chunk.slice(c.offset_ - chunk_start, end_ix));
        }
        if (end_offset > c.chunks.end()) {
            c.chunks.next();
            s.append(c.gpa, .{ .tree = c.chunks.slice(&end_offset, .right) });
            if (c.chunks.item()) |end_chunk| {
                s.pushChunk(c.gpa, end_chunk.slice(0, end_offset - c.chunks.start().*));
            }
        }
        c.offset_ = end_offset;
        return s;
    }

    /// The text from here to `end_offset`, measured in dimension `D` (one of `dim`); moves
    /// there.
    pub fn summary(c: *Cursor, comptime D: type, end_offset: usize) D.Value {
        c.checkForward("summarize", end_offset);
        var s = st.dimZero(D, {});
        if (c.chunks.item()) |start_chunk| {
            const chunk_start = c.chunks.start().*;
            const end_ix = @min(end_offset, c.chunks.end()) - chunk_start;
            D.addAssign(&s, &D.fromChunk(start_chunk.slice(c.offset_ - chunk_start, end_ix)));
        }
        if (end_offset > c.chunks.end()) {
            c.chunks.next();
            D.addAssign(&s, &c.chunks.summary(D, &end_offset, .right));
            if (c.chunks.item()) |end_chunk| {
                D.addAssign(&s, &D.fromChunk(end_chunk.slice(0, end_offset - c.chunks.start().*)));
            }
        }
        c.offset_ = end_offset;
        return s;
    }

    /// The text from here to the end, as a new rope.
    pub fn suffix(c: *Cursor) Rope {
        return c.slice(c.rope.len());
    }

    pub fn offset(c: *const Cursor) usize {
        return c.offset_;
    }
};

/// A slice of a chunk's text with the chunk's bitmaps shifted to start at it. Bits past the
/// end of `text` may be set.
pub const ChunkBitmaps = struct {
    text: []const u8,
    chars: Bitmap,
    tabs: Bitmap,
    newlines: Bitmap,
};

/// Iterates the text of a byte range as the slices the rope's chunks hold, forward or (when
/// `reversed`) backward. A plain value: copying it copies the iterator.
pub const Chunks = struct {
    chunks: ChunkCursor,
    range_start: usize,
    range_end: usize,
    offset_: usize,
    reversed: bool,

    pub fn init(rope: *const Rope, start: usize, end: usize, reversed: bool) Chunks {
        var chunks = rope.tree.cursor(dim.Offset, no_alloc, {});
        const pos = if (reversed) end else start;
        _ = chunks.seek(&pos, if (reversed) .left else .right);
        if (chunks.item()) |c| _ = c.assertCharBoundary(true, pos - chunks.start().*);
        return .{ .chunks = chunks, .range_start = start, .range_end = end, .offset_ = pos, .reversed = reversed };
    }

    fn offsetIsValid(c: *const Chunks) bool {
        if (c.reversed) return c.offset_ > c.range_start and c.offset_ <= c.range_end;
        return c.offset_ >= c.range_start and c.offset_ < c.range_end;
    }

    pub fn offset(c: *const Chunks) usize {
        return c.offset_;
    }

    fn chunkStart(c: *const Chunks) usize {
        return c.chunks.start().*;
    }

    /// Moves to `offset`, clamped to the range.
    pub fn seek(c: *Chunks, offset_in: usize) void {
        const target = std.math.clamp(offset_in, c.range_start, c.range_end);
        if (c.reversed) {
            if (target > c.chunks.end()) {
                _ = c.chunks.seekForward(&target, .left);
            } else if (target <= c.chunkStart()) {
                _ = c.chunks.seek(&target, .left);
            }
        } else {
            if (target >= c.chunks.end()) {
                _ = c.chunks.seekForward(&target, .right);
            } else if (target < c.chunkStart()) {
                _ = c.chunks.seek(&target, .right);
            }
        }
        c.offset_ = target;
    }

    pub fn setRange(c: *Chunks, start: usize, end: usize) void {
        c.range_start = start;
        c.range_end = end;
        c.seek(start);
    }

    const HasNewline = struct {
        pub fn matches(_: HasNewline, s: *const ChunkSummary) bool {
            return s.text.lines.row > 0;
        }
    };

    /// Moves to the start of the next line. Returns whether there was one in the range; if
    /// not, moves to the end of the range. Not for reversed iterators.
    pub fn nextLine(c: *Chunks) bool {
        std.debug.assert(!c.reversed);
        var found = false;
        if (c.peek()) |text| {
            if (std.mem.indexOfScalar(u8, text, '\n')) |nl| {
                c.offset_ += nl + 1;
                found = c.offset_ <= c.range_end;
            } else {
                c.chunks.searchForward(HasNewline{});
                c.offset_ = c.chunkStart();
                const nl = if (c.peek()) |t| std.mem.indexOfScalar(u8, t, '\n') else null;
                if (nl) |i| {
                    c.offset_ += i + 1;
                    found = c.offset_ <= c.range_end;
                } else {
                    c.offset_ = c.chunks.end();
                }
            }
            if (c.offset_ == c.chunks.end()) _ = c.next();
        }
        if (c.offset_ > c.range_end) {
            c.offset_ = c.range_end;
            _ = c.chunks.seek(&c.offset_, .right);
        }
        return found;
    }

    /// Moves to the start of this line, or of the previous one if already at a line start.
    /// Returns whether it moved to a line start in the range; if not, moves to the start of
    /// the range. Not for reversed iterators.
    pub fn prevLine(c: *Chunks) bool {
        std.debug.assert(!c.reversed);
        const initial_offset = c.offset_;
        if (c.offset_ == c.chunkStart()) c.chunks.prev();

        if (c.chunks.item()) |ch| {
            const text = ch.text();
            var end_ix = c.offset_ - c.chunkStart();
            if (text[end_ix - 1] == '\n') end_ix -= 1;
            if (std.mem.lastIndexOfScalar(u8, text[0..end_ix], '\n')) |nl| {
                c.offset_ = c.chunkStart() + nl + 1;
                if (c.offsetIsValid()) return true;
            }
        }

        c.chunks.searchBackward(HasNewline{});
        c.offset_ = c.chunkStart();
        const last_nl = if (c.chunks.item()) |ch| std.mem.lastIndexOfScalar(u8, ch.text(), '\n') else null;
        if (last_nl) |nl| {
            c.offset_ += nl + 1;
            if (c.offsetIsValid()) {
                if (c.offset_ == c.chunks.end()) c.chunks.next();
                return true;
            }
        }

        if (!c.offsetIsValid() or c.chunks.item() == null) {
            c.offset_ = c.range_start;
            _ = c.chunks.seek(&c.offset_, .right);
        }
        return c.offset_ < initial_offset and c.offset_ == 0;
    }

    /// The text `next` would return.
    pub fn peek(c: *const Chunks) ?[]const u8 {
        const cur = c.currentChunk() orelse return null;
        return cur.chunk.text()[cur.start..cur.end];
    }

    /// As `peek`, but may start or end inside a character (after `seek` to such an offset).
    pub fn peekBytes(c: *const Chunks) ?[]const u8 {
        return c.peek();
    }

    const Current = struct { chunk: *const Chunk, start: usize, end: usize };

    fn currentChunk(c: *const Chunks) ?Current {
        if (!c.offsetIsValid()) return null;
        const ch = c.chunks.item() orelse return null;
        const chunk_start = c.chunkStart();
        if (c.reversed) {
            return .{ .chunk = ch, .start = @max(chunk_start, c.range_start) - chunk_start, .end = c.offset_ - chunk_start };
        }
        return .{ .chunk = ch, .start = c.offset_ - chunk_start, .end = @min(c.chunks.end(), c.range_end) - chunk_start };
    }

    /// `peek` with the chunk's bitmaps.
    pub fn peekWithBitmaps(c: *const Chunks) ?ChunkBitmaps {
        const cur = c.currentChunk() orelse return null;
        return .{
            .text = cur.chunk.text()[cur.start..cur.end],
            .chars = std.math.shr(Bitmap, cur.chunk.chars, cur.start),
            .tabs = std.math.shr(Bitmap, cur.chunk.tabs, cur.start),
            .newlines = std.math.shr(Bitmap, cur.chunk.newlines, cur.start),
        };
    }

    /// The lines of the rest of the range (in reverse, for a reversed iterator).
    pub fn lines(c: Chunks, gpa: Allocator) Lines {
        return .{ .chunks = c, .gpa = gpa, .reversed = c.reversed };
    }

    /// Whether the rest of the range holds exactly `other`.
    pub fn equalsStr(c: *const Chunks, other: []const u8) bool {
        var it = c.*;
        if (it.reversed) {
            var end = other.len;
            while (it.next()) |text| {
                if (!std.mem.endsWith(u8, other[0..end], text)) return false;
                end -= text.len;
            }
            return end == 0;
        }
        var start: usize = 0;
        while (it.next()) |text| {
            if (start >= other.len) return false;
            if (!std.mem.startsWith(u8, other[start..], text)) return false;
            start += text.len;
        }
        return start == other.len;
    }

    fn advance(c: *Chunks, n: usize) void {
        if (c.reversed) {
            c.offset_ -= n;
            if (c.offset_ <= c.chunkStart()) c.chunks.prev();
        } else {
            c.offset_ += n;
            if (c.offset_ >= c.chunks.end()) c.chunks.next();
        }
    }

    pub fn next(c: *Chunks) ?[]const u8 {
        const text = c.peek() orelse return null;
        c.advance(text.len);
        return text;
    }

    /// `next` with the chunk's bitmaps (Rust's `ChunkWithBitmaps`).
    pub fn nextWithBitmaps(c: *Chunks) ?ChunkBitmaps {
        const b = c.peekWithBitmaps() orelse return null;
        c.advance(b.text.len);
        return b;
    }
};

/// Iterates the characters of a range (backward, for a reversed one) as code points.
pub const Chars = struct {
    chunks: Chunks,
    current: []const u8 = "",

    pub fn next(c: *Chars) ?u21 {
        while (c.current.len == 0) c.current = c.chunks.next() orelse return null;
        if (c.chunks.reversed) {
            var i = c.current.len - 1;
            while (!chunk_.isUtf8CharBoundary(c.current[i])) i -= 1;
            defer c.current = c.current[0..i];
            return std.unicode.utf8Decode(c.current[i..]) catch unreachable;
        }
        const n = std.unicode.utf8ByteSequenceLength(c.current[0]) catch unreachable;
        defer c.current = c.current[n..];
        return std.unicode.utf8Decode(c.current[0..n]) catch unreachable;
    }

    /// The number of characters left. Counts non-continuation bytes a machine word at a
    /// time, as Rust's `Chars::count` does.
    pub fn count(c: *Chars) usize {
        var total = countChars(c.current);
        while (c.chunks.next()) |text| total += countChars(text);
        c.current = "";
        return total;
    }
};

/// Non-continuation bytes (UTF-8 leading bytes), a word at a time.
fn countChars(text: []const u8) usize {
    const word_size = @sizeOf(usize);
    const lsb: usize = std.math.maxInt(usize) / 0xFF;
    var total: usize = 0;
    var counts: usize = 0;
    var words: usize = 0;
    var i: usize = 0;
    while (text.len - i >= word_size) : (i += word_size) {
        const word = std.mem.readInt(usize, text[i..][0..word_size], .little);
        counts +%= ((~word >> 7) | (word >> 6)) & lsb;
        words += 1;
        // Each byte lane counts at most a chunk's words; 24 keeps the lanes from
        // overflowing before they are summed.
        if (words == 24) {
            total += ((counts *% lsb) >> ((word_size - 1) * 8)) & 0xFF;
            counts = 0;
            words = 0;
        }
    }
    total += ((counts *% lsb) >> ((word_size - 1) * 8)) & 0xFF;
    for (text[i..]) |b| {
        if ((b & 0xC0) != 0x80) total += 1;
    }
    return total;
}

/// Iterates the bytes of a range in the slices the chunks hold, forward or backward (each
/// slice still in forward order).
pub const Bytes = struct {
    chunks: ChunkCursor,
    range_start: usize,
    range_end: usize,
    reversed: bool,

    pub fn init(rope: *const Rope, start: usize, end: usize, reversed: bool) Bytes {
        var chunks = rope.tree.cursor(dim.Offset, no_alloc, {});
        if (reversed) {
            _ = chunks.seek(&end, .left);
        } else {
            _ = chunks.seek(&start, .right);
        }
        return .{ .chunks = chunks, .range_start = start, .range_end = end, .reversed = reversed };
    }

    pub fn peek(b: *const Bytes) ?[]const u8 {
        const c = b.chunks.item() orelse return null;
        if (b.reversed and b.range_start >= b.chunks.end()) return null;
        const chunk_start = b.chunks.start().*;
        if (b.range_end <= chunk_start) return null;
        const start = b.range_start -| chunk_start;
        const end = b.range_end - chunk_start;
        return c.text()[start..@min(c.len, end)];
    }

    pub fn next(b: *Bytes) ?[]const u8 {
        const result = b.peek() orelse return null;
        if (b.reversed) b.chunks.prev() else b.chunks.next();
        return result;
    }

    /// Copies the next bytes into `buf` and returns how many (0 at the end). A reversed
    /// iterator copies them in reverse order (Rust's `io::Read`).
    pub fn read(b: *Bytes, buf: []u8) usize {
        const c = b.peek() orelse return 0;
        const n = @min(buf.len, c.len);
        if (b.reversed) {
            @memcpy(buf[0..n], c[c.len - n ..]);
            std.mem.reverse(u8, buf[0..n]);
            b.range_end -= n;
        } else {
            @memcpy(buf[0..n], c[0..n]);
            b.range_start += n;
        }
        if (n == c.len) {
            if (b.reversed) b.chunks.prev() else b.chunks.next();
        }
        return n;
    }
};

/// Iterates the lines of a range, without their newlines. Owns a buffer for lines that span
/// chunks: release it with `deinit`.
pub const Lines = struct {
    chunks: Chunks,
    gpa: Allocator,
    current_line: std.ArrayList(u8) = .empty,
    done: bool = false,
    reversed: bool,

    pub fn deinit(l: *Lines) void {
        l.current_line.deinit(l.gpa);
    }

    /// The next line, valid until the next call.
    pub fn next(l: *Lines) ?[]const u8 {
        if (l.done) return null;
        l.current_line.clearRetainingCapacity();
        while (l.chunks.peek()) |text| {
            if (l.reversed) {
                const nl = std.mem.lastIndexOfScalar(u8, text, '\n');
                const line = if (nl) |i| text[i + 1 ..] else text;
                if (nl != null) {
                    l.chunks.seek(l.chunks.offset() - line.len - 1);
                    if (l.current_line.items.len == 0) return line;
                }
                l.current_line.insertSlice(l.gpa, 0, line) catch st.oom();
                if (nl != null) return l.current_line.items;
            } else {
                const nl = std.mem.indexOfScalar(u8, text, '\n');
                const line = if (nl) |i| text[0..i] else text;
                if (nl != null) {
                    l.chunks.seek(l.chunks.offset() + line.len + 1);
                    if (l.current_line.items.len == 0) return line;
                }
                l.current_line.appendSlice(l.gpa, line) catch st.oom();
                if (nl != null) return l.current_line.items;
            }
            _ = l.chunks.next();
        }
        l.done = true;
        return l.current_line.items;
    }

    pub fn seek(l: *Lines, to: usize) void {
        l.chunks.seek(to);
        l.current_line.clearRetainingCapacity();
        l.done = false;
    }

    pub fn offset(l: *const Lines) usize {
        return l.chunks.offset();
    }
};
