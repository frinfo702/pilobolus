//! The part of the `similar` crate (2.7) Pilobolus uses: Myers' diff with `similar`'s hooks,
//! as `capture_diff_slices(Algorithm::Myers, ..)` and `TextDiff::from_lines(..).ops()` run it.
//!
//! Several shortest edit scripts exist for most inputs, and which one comes out decides the
//! hunks callers derive, so this follows `similar` step by step: the divide-and-conquer
//! Myers (`algorithms/myers.rs`, no deadline), then `Compact` (`algorithms/compact.rs`),
//! which slides inserts and deletes past equal runs and merges neighbours, then `Replace`
//! (`algorithms/replace.rs`), which joins a delete and the insert after it into a replace,
//! into `Capture`'s list of ops.

const std = @import("std");
const Allocator = std.mem.Allocator;
const oom = @import("../sum_tree/sum_tree.zig").oom;

pub const Tag = enum { equal, delete, insert, replace };

/// `similar::DiffOp`, with each variant's lengths spelled out: an equal run has
/// `old_len == new_len`, a delete `new_len == 0` and an insert `old_len == 0`. The index on
/// the side a delete or insert does not touch is where it happens on that side.
pub const DiffOp = struct {
    tag: Tag,
    old_index: usize,
    old_len: usize,
    new_index: usize,
    new_len: usize,

    pub fn equal(old_index: usize, new_index: usize, len: usize) DiffOp {
        return .{ .tag = .equal, .old_index = old_index, .old_len = len, .new_index = new_index, .new_len = len };
    }

    pub fn delete(old_index: usize, old_len: usize, new_index: usize) DiffOp {
        return .{ .tag = .delete, .old_index = old_index, .old_len = old_len, .new_index = new_index, .new_len = 0 };
    }

    pub fn insert(old_index: usize, new_index: usize, new_len: usize) DiffOp {
        return .{ .tag = .insert, .old_index = old_index, .old_len = 0, .new_index = new_index, .new_len = new_len };
    }

    pub fn replace(old_index: usize, old_len: usize, new_index: usize, new_len: usize) DiffOp {
        return .{ .tag = .replace, .old_index = old_index, .old_len = old_len, .new_index = new_index, .new_len = new_len };
    }

    pub fn oldRange(op: DiffOp) Range {
        return .{ .start = op.old_index, .end = op.old_index + op.old_len };
    }

    pub fn newRange(op: DiffOp) Range {
        return .{ .start = op.new_index, .end = op.new_index + op.new_len };
    }

    fn isEmpty(op: DiffOp) bool {
        return op.old_len == 0 and op.new_len == 0;
    }

    fn shiftLeft(op: *DiffOp, n: usize) void {
        op.adjust(.{ n, true }, .{ 0, false });
    }

    fn shiftRight(op: *DiffOp, n: usize) void {
        op.adjust(.{ n, false }, .{ 0, false });
    }

    fn growLeft(op: *DiffOp, n: usize) void {
        op.adjust(.{ n, true }, .{ n, false });
    }

    fn growRight(op: *DiffOp, n: usize) void {
        op.adjust(.{ 0, false }, .{ n, false });
    }

    fn shrinkLeft(op: *DiffOp, n: usize) void {
        op.adjust(.{ 0, false }, .{ n, true });
    }

    fn shrinkRight(op: *DiffOp, n: usize) void {
        op.adjust(.{ n, false }, .{ n, true });
    }

    /// `DiffOp::adjust`: moves both indices by `offset` and the lengths the variant has by
    /// `len` (`true` subtracts).
    fn adjust(op: *DiffOp, offset: struct { usize, bool }, len: struct { usize, bool }) void {
        modify(&op.old_index, offset);
        modify(&op.new_index, offset);
        if (op.tag != .insert) modify(&op.old_len, len);
        if (op.tag != .delete) modify(&op.new_len, len);
    }

    fn modify(v: *usize, by: struct { usize, bool }) void {
        if (by[1]) v.* -= by[0] else v.* += by[0];
    }
};

pub const Range = struct {
    start: usize,
    end: usize,

    fn len(r: Range) usize {
        return r.end - r.start;
    }

    fn isEmpty(r: Range) bool {
        return !(r.start < r.end);
    }
};

/// The ops turning `old_len` items into `new_len` items, as `similar::capture_diff` with
/// Myers' algorithm gives them. `context.eql(i, j)` says whether old item `i` equals new item
/// `j`. Caller owns the slice.
pub fn captureDiff(gpa: Allocator, context: anytype, old_len: usize, new_len: usize) []DiffOp {
    var compact: std.ArrayList(DiffOp) = .empty;
    defer compact.deinit(gpa);
    Myers(@TypeOf(context)).diff(gpa, context, &compact, old_len, new_len);
    cleanup(gpa, context, &compact);
    var r: Replace = .{ .gpa = gpa };
    for (compact.items) |op| r.apply(op);
    r.finish();
    return r.out.toOwnedSlice(gpa) catch oom();
}

/// `TextDiff::from_lines(old, new).ops()`: the ops in units of the lines `tokenizeLines`
/// splits each text into. Caller owns the slice.
pub fn diffLines(gpa: Allocator, old: []const u8, new: []const u8) []DiffOp {
    const old_lines = tokenizeLines(gpa, old);
    defer gpa.free(old_lines);
    const new_lines = tokenizeLines(gpa, new);
    defer gpa.free(new_lines);
    // Myers compares lines many times over; compare ids instead (as `similar` does past 100
    // lines, which cannot change the answer).
    var ids: std.StringHashMapUnmanaged(u32) = .empty;
    defer ids.deinit(gpa);
    const old_ids = intern(gpa, &ids, old_lines);
    defer gpa.free(old_ids);
    const new_ids = intern(gpa, &ids, new_lines);
    defer gpa.free(new_ids);
    return captureDiff(gpa, SliceEql(u32){ .old = old_ids, .new = new_ids }, old_ids.len, new_ids.len);
}

fn intern(gpa: Allocator, ids: *std.StringHashMapUnmanaged(u32), lines: []const []const u8) []u32 {
    const out = gpa.alloc(u32, lines.len) catch oom();
    for (lines, out) |line, *id| {
        const entry = ids.getOrPut(gpa, line) catch oom();
        if (!entry.found_existing) entry.value_ptr.* = @intCast(ids.count() - 1);
        id.* = entry.value_ptr.*;
    }
    return out;
}

/// A `captureDiff` context comparing two slices with `==`.
pub fn SliceEql(comptime T: type) type {
    return struct {
        old: []const T,
        new: []const T,

        pub fn eql(c: @This(), i: usize, j: usize) bool {
            return c.old[i] == c.new[j];
        }
    };
}

/// `DiffableStr::tokenize_lines` for `str`: lines with their terminators, which are `\n`,
/// `\r\n` and a lone `\r`; a last line without one is kept. Caller owns the slice.
pub fn tokenizeLines(gpa: Allocator, text: []const u8) []const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var last: usize = 0;
    var i: usize = 0;
    // Bytewise: `\r` and `\n` never occur inside a multi-byte UTF-8 sequence.
    while (i < text.len) : (i += 1) {
        switch (text[i]) {
            '\r' => {
                if (i + 1 < text.len and text[i + 1] == '\n') i += 1;
                lines.append(gpa, text[last .. i + 1]) catch oom();
                last = i + 1;
            },
            '\n' => {
                lines.append(gpa, text[last .. i + 1]) catch oom();
                last = i + 1;
            },
            else => {},
        }
    }
    if (last < text.len) lines.append(gpa, text[last..]) catch oom();
    return lines.toOwnedSlice(gpa) catch oom();
}

fn Myers(comptime Ctx: type) type {
    return struct {
        const Self = @This();

        ctx: Ctx,
        out: *std.ArrayList(DiffOp),
        gpa: Allocator,
        /// `V`: the furthest x reached on each diagonal k, at `v[k + offset]`. Shared by every
        /// subproblem, as in `similar` (each reads only what it wrote).
        vf: []usize,
        vb: []usize,
        offset: isize,

        fn diff(gpa: Allocator, ctx: Ctx, out: *std.ArrayList(DiffOp), old_len: usize, new_len: usize) void {
            const md = maxD(old_len, new_len);
            const vf = gpa.alloc(usize, 2 * md) catch oom();
            defer gpa.free(vf);
            const vb = gpa.alloc(usize, 2 * md) catch oom();
            defer gpa.free(vb);
            @memset(vf, 0);
            @memset(vb, 0);
            var m: Self = .{ .ctx = ctx, .out = out, .gpa = gpa, .vf = vf, .vb = vb, .offset = @intCast(md) };
            m.conquer(.{ .start = 0, .end = old_len }, .{ .start = 0, .end = new_len });
        }

        fn f(m: *Self, k: isize) *usize {
            return &m.vf[@intCast(k + m.offset)];
        }

        fn b(m: *Self, k: isize) *usize {
            return &m.vb[@intCast(k + m.offset)];
        }

        fn push(m: *Self, op: DiffOp) void {
            m.out.append(m.gpa, op) catch oom();
        }

        fn findMiddleSnake(m: *Self, old: Range, new: Range) ?struct { usize, usize } {
            const n = old.len();
            const mm = new.len();
            const delta: isize = @as(isize, @intCast(n)) - @as(isize, @intCast(mm));
            const odd = delta & 1 == 1;
            m.f(1).* = 0;
            m.b(1).* = 0;
            const d_max: isize = @intCast(maxD(n, mm));
            std.debug.assert(m.vf.len >= d_max and m.vb.len >= d_max);

            var d: isize = 0;
            while (d < d_max) : (d += 1) {
                // Forward: k = d, d - 2, ..., -d.
                var k = d;
                while (k >= -d) : (k -= 2) {
                    var x = if (k == -d or (k != d and m.f(k - 1).* < m.f(k + 1).*))
                        m.f(k + 1).*
                    else
                        m.f(k - 1).* + 1;
                    const y: usize = @intCast(@as(isize, @intCast(x)) - k);
                    const x0 = x;
                    const y0 = y;
                    if (x < n and y < mm) {
                        x += commonPrefixLen(m.ctx, .{ .start = old.start + x, .end = old.end }, .{ .start = new.start + y, .end = new.end });
                    }
                    m.f(k).* = x;
                    if (odd and @abs(k - delta) <= d - 1) {
                        if (m.f(k).* + m.b(-(k - delta)).* >= n) return .{ x0 + old.start, y0 + new.start };
                    }
                }

                // Backward, along the reversed sequences.
                k = d;
                while (k >= -d) : (k -= 2) {
                    var x = if (k == -d or (k != d and m.b(k - 1).* < m.b(k + 1).*))
                        m.b(k + 1).*
                    else
                        m.b(k - 1).* + 1;
                    var y: usize = @intCast(@as(isize, @intCast(x)) - k);
                    if (x < n and y < mm) {
                        const advance = commonSuffixLen(m.ctx, .{ .start = old.start, .end = old.start + n - x }, .{ .start = new.start, .end = new.start + mm - y });
                        x += advance;
                        y += advance;
                    }
                    m.b(k).* = x;
                    if (!odd and @abs(k - delta) <= d) {
                        if (m.b(k).* + m.f(-(k - delta)).* >= n) return .{ n - x + old.start, mm - y + new.start };
                    }
                }
            }
            return null;
        }

        fn conquer(m: *Self, old_in: Range, new_in: Range) void {
            var old = old_in;
            var new = new_in;
            const prefix = commonPrefixLen(m.ctx, old, new);
            if (prefix > 0) m.push(.equal(old.start, new.start, prefix));
            old.start += prefix;
            new.start += prefix;

            const suffix = commonSuffixLen(m.ctx, old, new);
            const suffix_at = .{ old.end - suffix, new.end - suffix };
            old.end -= suffix;
            new.end -= suffix;

            if (old.isEmpty() and new.isEmpty()) {
                // Nothing between the common ends.
            } else if (new.isEmpty()) {
                m.push(.delete(old.start, old.len(), new.start));
            } else if (old.isEmpty()) {
                m.push(.insert(old.start, new.start, new.len()));
            } else if (m.findMiddleSnake(old, new)) |snake| {
                m.conquer(.{ .start = old.start, .end = snake[0] }, .{ .start = new.start, .end = snake[1] });
                m.conquer(.{ .start = snake[0], .end = old.end }, .{ .start = snake[1], .end = new.end });
            } else {
                // Only reachable past a deadline, which the port does not have.
                m.push(.delete(old.start, old.end - old.start, new.start));
                m.push(.insert(old.start, new.start, new.end - new.start));
            }

            if (suffix > 0) m.push(.equal(suffix_at[0], suffix_at[1], suffix));
        }
    };
}

fn maxD(len1: usize, len2: usize) usize {
    return (len1 + len2 + 1) / 2 + 1;
}

fn commonPrefixLen(ctx: anytype, old: Range, new: Range) usize {
    if (old.isEmpty() or new.isEmpty()) return 0;
    var i: usize = 0;
    while (i < old.len() and i < new.len() and ctx.eql(old.start + i, new.start + i)) i += 1;
    return i;
}

fn commonSuffixLen(ctx: anytype, old: Range, new: Range) usize {
    if (old.isEmpty() or new.isEmpty()) return 0;
    var i: usize = 0;
    while (i < old.len() and i < new.len() and ctx.eql(old.end - 1 - i, new.end - 1 - i)) i += 1;
    return i;
}

/// `cleanup_diff_ops`: each delete, then each insert, slides as far up and then down as
/// equal runs allow, merging into its neighbours.
fn cleanup(gpa: Allocator, ctx: anytype, ops: *std.ArrayList(DiffOp)) void {
    for ([_]Tag{ .delete, .insert }) |tag| {
        var pointer: usize = 0;
        while (pointer < ops.items.len) : (pointer += 1) {
            if (ops.items[pointer].tag == tag) {
                pointer = shiftUp(gpa, ctx, ops, pointer);
                pointer = shiftDown(gpa, ctx, ops, pointer);
            }
        }
    }
}

// In both shifts a delete is compared through its (empty) new range, as in `similar`, so a
// delete never slides past an equal run: it only swaps past inserts and merges.

fn shiftUp(gpa: Allocator, ctx: anytype, ops: *std.ArrayList(DiffOp), start: usize) usize {
    var pointer = start;
    while (pointer > 0) {
        const prev_op = ops.items[pointer - 1];
        const this_op = ops.items[pointer];
        switch (this_op.tag) {
            .insert, .delete => {},
            else => unreachable,
        }
        switch (prev_op.tag) {
            .equal => {
                const suffix_len = commonSuffixLen(ctx, prev_op.oldRange(), this_op.newRange());
                if (suffix_len > 0) {
                    if (pointer + 1 < ops.items.len and ops.items[pointer + 1].tag == .equal) {
                        ops.items[pointer + 1].growLeft(suffix_len);
                    } else {
                        // `similar` sizes the new run differently for a delete (unreachable:
                        // see above).
                        const len = if (this_op.tag == .insert) suffix_len else prev_op.old_len - suffix_len;
                        ops.insert(gpa, pointer + 1, .equal(
                            prev_op.oldRange().end - suffix_len,
                            this_op.newRange().end - suffix_len,
                            len,
                        )) catch oom();
                    }
                    ops.items[pointer].shiftLeft(suffix_len);
                    ops.items[pointer - 1].shrinkLeft(suffix_len);
                    if (ops.items[pointer - 1].isEmpty()) {
                        _ = ops.orderedRemove(pointer - 1);
                        pointer -= 1;
                    }
                } else if (ops.items[pointer - 1].isEmpty()) {
                    _ = ops.orderedRemove(pointer - 1);
                    pointer -= 1;
                } else break;
            },
            .insert, .delete => if (prev_op.tag != this_op.tag) {
                std.mem.swap(DiffOp, &ops.items[pointer - 1], &ops.items[pointer]);
                pointer -= 1;
            } else {
                ops.items[pointer - 1].growRight(if (this_op.tag == .insert) this_op.new_len else this_op.old_len);
                _ = ops.orderedRemove(pointer);
                pointer -= 1;
            },
            .replace => unreachable,
        }
    }
    return pointer;
}

fn shiftDown(gpa: Allocator, ctx: anytype, ops: *std.ArrayList(DiffOp), start: usize) usize {
    var pointer = start;
    while (pointer + 1 < ops.items.len) {
        const next_op = ops.items[pointer + 1];
        const this_op = ops.items[pointer];
        switch (this_op.tag) {
            .insert, .delete => {},
            else => unreachable,
        }
        switch (next_op.tag) {
            .equal => {
                const prefix_len = commonPrefixLen(ctx, next_op.oldRange(), this_op.newRange());
                if (prefix_len > 0) {
                    if (pointer > 0 and ops.items[pointer - 1].tag == .equal) {
                        ops.items[pointer - 1].growRight(prefix_len);
                    } else {
                        ops.insert(gpa, pointer, .equal(next_op.old_index, this_op.new_index, prefix_len)) catch oom();
                        pointer += 1;
                    }
                    ops.items[pointer].shiftRight(prefix_len);
                    ops.items[pointer + 1].shrinkRight(prefix_len);
                    if (ops.items[pointer + 1].isEmpty()) _ = ops.orderedRemove(pointer + 1);
                } else if (ops.items[pointer + 1].isEmpty()) {
                    _ = ops.orderedRemove(pointer + 1);
                } else break;
            },
            .insert, .delete => if (next_op.tag != this_op.tag) {
                std.mem.swap(DiffOp, &ops.items[pointer], &ops.items[pointer + 1]);
                pointer += 1;
            } else {
                ops.items[pointer].growRight(if (next_op.tag == .insert) next_op.new_len else next_op.old_len);
                _ = ops.orderedRemove(pointer + 1);
            },
            .replace => unreachable,
        }
    }
    return pointer;
}

/// `similar::algorithms::Replace` feeding `Capture`: joins runs of equal ops, and a pending
/// delete with the inserts after it into one replace.
const Replace = struct {
    gpa: Allocator,
    out: std.ArrayList(DiffOp) = .empty,
    del: ?struct { old_index: usize, old_len: usize, new_index: usize } = null,
    ins: ?struct { old_index: usize, new_index: usize, new_len: usize } = null,
    eq: ?struct { old_index: usize, new_index: usize, len: usize } = null,

    fn emit(r: *Replace, op: DiffOp) void {
        r.out.append(r.gpa, op) catch oom();
    }

    fn flushEq(r: *Replace) void {
        if (r.eq) |e| r.emit(.equal(e.old_index, e.new_index, e.len));
        r.eq = null;
    }

    fn flushDelIns(r: *Replace) void {
        if (r.del) |del| {
            if (r.ins) |ins| {
                r.emit(.replace(del.old_index, del.old_len, ins.new_index, ins.new_len));
                r.ins = null;
            } else {
                r.emit(.delete(del.old_index, del.old_len, del.new_index));
            }
            r.del = null;
        } else if (r.ins) |ins| {
            r.emit(.insert(ins.old_index, ins.new_index, ins.new_len));
            r.ins = null;
        }
    }

    fn apply(r: *Replace, op: DiffOp) void {
        switch (op.tag) {
            .equal => {
                r.flushDelIns();
                if (r.eq) |*e| e.len += op.old_len else r.eq = .{ .old_index = op.old_index, .new_index = op.new_index, .len = op.old_len };
            },
            .delete => {
                r.flushEq();
                if (r.del) |*d| {
                    std.debug.assert(op.old_index == d.old_index + d.old_len);
                    d.old_len += op.old_len;
                } else r.del = .{ .old_index = op.old_index, .old_len = op.old_len, .new_index = op.new_index };
            },
            .insert => {
                r.flushEq();
                if (r.ins) |*i| {
                    std.debug.assert(i.new_index + i.new_len == op.new_index);
                    i.new_len += op.new_len;
                } else r.ins = .{ .old_index = op.old_index, .new_index = op.new_index, .new_len = op.new_len };
            },
            .replace => {
                r.flushEq();
                r.emit(op);
            },
        }
    }

    fn finish(r: *Replace) void {
        r.flushEq();
        r.flushDelIns();
    }
};

fn expectOps(want: []const DiffOp, old: []const u8, new: []const u8) !void {
    const gpa = std.testing.allocator;
    const ops = captureDiff(gpa, SliceEql(u8){ .old = old, .new = new }, old.len, new.len);
    defer gpa.free(ops);
    try std.testing.expectEqualSlices(DiffOp, want, ops);
}

test "small diffs" {
    // What `capture_diff_slices(Algorithm::Myers, ..)` gives.
    try expectOps(&.{
        .delete(0, 2, 0),
        .equal(2, 0, 1),
        .delete(3, 1, 1),
        .equal(4, 1, 1),
        .insert(5, 2, 1),
        .equal(5, 3, 2),
        .insert(7, 5, 1),
    }, "ABCABBA", "CBABAC");
    try expectOps(&.{}, "", "");
    try expectOps(&.{.insert(0, 0, 2)}, "", "ab");
    try expectOps(&.{.equal(0, 0, 3)}, "abc", "abc");
}

test "lines keep their terminators" {
    const gpa = std.testing.allocator;
    const lines = tokenizeLines(gpa, "a\nb\r\nc\rd\r\r\n\ne");
    defer gpa.free(lines);
    const want = [_][]const u8{ "a\n", "b\r\n", "c\r", "d\r", "\r\n", "\n", "e" };
    try std.testing.expectEqual(want.len, lines.len);
    for (want, lines) |w, l| try std.testing.expectEqualStrings(w, l);
}

test {
    _ = @import("diff_fixture_test.zig");
}
