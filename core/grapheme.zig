//! Grapheme cluster, word, bracket and text object boundaries in a `Rope`. Port of
//! `crates/editor_core/src/grapheme.rs`.
//!
//! Offsets are UTF-8 byte offsets on extended grapheme cluster boundaries. Where Rust feeds
//! `unicode-segmentation`'s `GraphemeCursor` chunk by chunk, this rebuilds the segmenter's
//! state from the code points before a position (`grapheme.State.before`), so it needs
//! neither a copy of the text nor an allocator. ASCII takes the same fast paths as Rust.

const std = @import("std");
const Allocator = std.mem.Allocator;
const rope_ = @import("../rope/rope.zig");
const Rope = rope_.Rope;
const Point = rope_.Point;
const segment = @import("../unicode/grapheme.zig");
const chars = @import("../unicode/chars.zig");
const width = @import("../protocol/width.zig");
const command = @import("command.zig");
const Direction = command.Direction;
const TextObjectScope = command.TextObjectScope;
const VimMotionOp = command.VimMotionOp;
const VimWordTarget = command.VimWordTarget;
const WordKind = command.WordKind;
const ByteRange = command.ByteRange;

/// Character categories of word motions and word text objects.
pub const CharClass = enum { line_break, whitespace, word, punctuation };

pub fn charIsLineEnding(ch: u21) bool {
    return switch (ch) {
        '\n', '\r', 0x0B, 0x0C, 0x85, 0x2028, 0x2029 => true,
        else => false,
    };
}

pub fn categorizeChar(ch: u21) CharClass {
    if (charIsLineEnding(ch)) return .line_break;
    if (chars.isWhitespace(ch)) return .whitespace;
    if (chars.isAlphanumeric(ch) or ch == '_') return .word;
    return .punctuation;
}

fn cpLen(ch: u21) usize {
    return std.unicode.utf8CodepointSequenceLength(ch) catch unreachable;
}

fn props(ch: u21) segment.Props {
    return segment.props(ch);
}

/// The characters of `start..end`.
fn charsIn(rope: *const Rope, start: usize, end: usize) rope_.Chars {
    return .{ .chunks = rope.chunksInRange(start, end) };
}

/// The first character at `offset`, if any.
fn charAt(rope: *const Rope, offset: usize) ?u21 {
    var it = rope.charsAt(offset);
    return it.next();
}

/// The last character before `offset`, if any.
fn charBefore(rope: *const Rope, offset: usize) ?u21 {
    var it = rope.reversedCharsAt(offset);
    return it.next();
}

/// The byte offset of the next extended grapheme cluster boundary strictly after `offset`,
/// or `rope.len()` at the end.
pub fn nextGraphemeBoundary(rope: *const Rope, offset_: usize) usize {
    const len = rope.len();
    if (offset_ >= len) return len;
    const offset = rope.clipOffset(offset_, .left);

    // ASCII fast path: two ASCII bytes in a row that are not CRLF always break.
    const b = twoBytesAt(rope, offset);
    if (b.first < 0x80 and !(b.first == '\r' and b.second == '\n') and (b.second orelse 0) < 0x80) {
        return offset + 1;
    }

    var back = rope.reversedCharsAt(offset);
    var state = segment.State.before(&back);
    var it = rope.charsAt(offset);
    const first = it.next() orelse return len;
    if (state) |*s| s.track(props(first)) else state = .init(props(first));
    var pos = offset + cpLen(first);
    while (it.next()) |ch| {
        const p = props(ch);
        if (state.?.breaksBefore(p)) return pos;
        state.?.track(p);
        pos += cpLen(ch);
    }
    return len;
}

/// The byte offset of the previous extended grapheme cluster boundary strictly before
/// `offset`, or 0 at the start.
pub fn prevGraphemeBoundary(rope: *const Rope, offset_: usize) usize {
    if (offset_ == 0) return 0;
    const offset = rope.clipOffset(@min(offset_, rope.len()), .right);
    if (offset == 0) return 0;

    // ASCII fast path: the byte before and the one before it are ASCII, and not CRLF.
    const b = prevTwoBytesAt(rope, offset);
    if (b.first < 0x80) {
        if (b.second) |prev2| {
            if (prev2 < 0x80 and !(prev2 == '\r' and b.first == '\n')) return offset - 1;
        } else return offset - 1;
    }

    var pos = offset;
    while (true) {
        var back = rope.reversedCharsAt(pos);
        const ch = back.next() orelse return 0;
        pos -= cpLen(ch);
        // `back` now walks back from `pos`.
        const state = segment.State.before(&back) orelse return 0;
        if (state.breaksBefore(props(ch))) return pos;
    }
}

const TwoBytes = struct { first: u8, second: ?u8 };

/// The bytes at `offset` and after it (`offset` is before the end).
fn twoBytesAt(rope: *const Rope, offset: usize) TwoBytes {
    var it = rope.chunksInRange(offset, @min(offset + 2, rope.len()));
    const c = it.next().?;
    if (c.len >= 2) return .{ .first = c[0], .second = c[1] };
    const next = it.next();
    return .{ .first = c[0], .second = if (next) |n| n[0] else null };
}

/// The bytes before `offset` (not 0), nearest first.
fn prevTwoBytesAt(rope: *const Rope, offset: usize) TwoBytes {
    var it = rope.reversedChunksInRange(offset -| 2, offset);
    const c = it.next().?;
    if (c.len >= 2) return .{ .first = c[c.len - 1], .second = c[c.len - 2] };
    const next = it.next();
    return .{ .first = c[0], .second = if (next) |n| n[n.len - 1] else null };
}

pub fn nthNextGraphemeBoundary(rope: *const Rope, offset_: usize, count: usize) usize {
    var offset = offset_;
    for (0..count) |_| {
        const next = nextGraphemeBoundary(rope, offset);
        if (next == offset) break;
        offset = next;
    }
    return offset;
}

pub fn nthPrevGraphemeBoundary(rope: *const Rope, offset_: usize, count: usize) usize {
    var offset = offset_;
    for (0..count) |_| {
        const prev = prevGraphemeBoundary(rope, offset);
        if (prev == offset) break;
        offset = prev;
    }
    return offset;
}

/// `offset` if it is a cluster boundary, else the boundary before it.
pub fn ensureGraphemeBoundaryPrev(rope: *const Rope, offset_: usize) usize {
    const offset = rope.clipOffset(@min(offset_, rope.len()), .left);
    if (offset == 0 or offset == rope.len()) return offset;
    const prev = prevGraphemeBoundary(rope, offset);
    return if (nextGraphemeBoundary(rope, prev) == offset) offset else prev;
}

/// `offset` if it is a cluster boundary, else the boundary after it.
pub fn ensureGraphemeBoundaryNext(rope: *const Rope, offset_: usize) usize {
    const offset = rope.clipOffset(@min(offset_, rope.len()), .right);
    if (offset == 0 or offset == rope.len()) return offset;
    const prev = prevGraphemeBoundary(rope, offset);
    const next = nextGraphemeBoundary(rope, prev);
    return if (next == offset) offset else next;
}

/// The byte range of line `row` (clamped to the last), without its trailing `\n`.
pub fn lineContentRange(rope: *const Rope, row_: u32) ByteRange {
    const row = @min(row_, rope.maxPoint().row);
    const start = rope.pointToOffset(.init(row, 0));
    return .{ .start = start, .end = start + rope.lineLen(row) };
}

fn lineStartOf(rope: *const Rope, offset: usize) usize {
    return offset - rope.offsetToPoint(offset).column;
}

/// The column of `offset` in its line, in extended grapheme clusters.
pub fn graphemeColumn(rope: *const Rope, offset: usize) u32 {
    var col: u32 = 0;
    var pos = lineStartOf(rope, offset);
    while (pos < offset) {
        pos = nextGraphemeBoundary(rope, pos);
        col += 1;
    }
    return col;
}

/// The byte offset `col` clusters into line `row`, or null if the line is shorter. `col`
/// equal to the line's cluster count gives the line end.
pub fn offsetAtGraphemeColumn(rope: *const Rope, row: u32, col: u32) ?usize {
    const line = lineContentRange(rope, row);
    var pos = line.start;
    for (0..col) |_| {
        if (pos >= line.end) return null;
        pos = nextGraphemeBoundary(rope, pos);
    }
    return pos;
}

fn graphemeWidthAtRange(rope: *const Rope, start: usize, end: usize, col: u32, tab_size: u32) u32 {
    var it = charsIn(rope, start, end);
    return width.codePointsWidth(&it, col, tab_size);
}

/// The terminal cell column of `offset` in its line, with `tab_size` tab stops.
pub fn displayColumnWithTab(rope: *const Rope, offset: usize, tab_size: u32) u32 {
    var col: u32 = 0;
    var pos = lineStartOf(rope, offset);
    while (pos < offset) {
        const next = @min(nextGraphemeBoundary(rope, pos), offset);
        col +|= graphemeWidthAtRange(rope, pos, next, col, tab_size);
        pos = next;
    }
    return col;
}

/// The terminal cell column of `offset` in its line.
pub fn displayColumn(rope: *const Rope, offset: usize) u32 {
    return displayColumnWithTab(rope, offset, width.tab_width);
}

/// The byte offset on `row` of the cluster that covers cell `target_col` with `tab_size` tab
/// stops; the line end when `target_col` is the line's width, null when the line is
/// narrower.
pub fn offsetAtDisplayColumnCoveringWithTab(rope: *const Rope, row: u32, target_col: u32, tab_size: u32) ?usize {
    const line = lineContentRange(rope, row);
    var pos = line.start;
    var col: u32 = 0;
    while (pos < line.end) {
        const next = @min(nextGraphemeBoundary(rope, pos), line.end);
        const w = graphemeWidthAtRange(rope, pos, next, col, tab_size);
        if (target_col < col +| w) return pos;
        col +|= w;
        pos = next;
    }
    return if (target_col == col) line.end else null;
}

/// The byte offset on `row` of the cluster that covers cell `target_col`; the line end when
/// `target_col` is the line's width, null when the line is narrower.
pub fn offsetAtDisplayColumnCovering(rope: *const Rope, row: u32, target_col: u32) ?usize {
    return offsetAtDisplayColumnCoveringWithTab(rope, row, target_col, width.tab_width);
}

/// Helix word motions.
pub const WordMotion = union(enum) {
    next_start: WordKind,
    next_end: WordKind,
    prev_start: WordKind,
    prev_end: WordKind,

    fn isPrev(m: WordMotion) bool {
        return m == .prev_start or m == .prev_end;
    }

    fn kind(m: WordMotion) WordKind {
        return switch (m) {
            inline else => |k| k,
        };
    }
};

fn isBoundary(kind: WordKind, a: u21, b: u21) bool {
    const ca = categorizeChar(a);
    const cb = categorizeChar(b);
    return switch (kind) {
        .word => ca != cb,
        .long_word => if ((ca == .word and cb == .punctuation) or (ca == .punctuation and cb == .word)) false else ca != cb,
    };
}

fn reachedWordTarget(motion: WordMotion, prev_ch: u21, next_ch: u21) bool {
    if (!isBoundary(motion.kind(), prev_ch, next_ch)) return false;
    return switch (motion) {
        .next_start, .prev_end => charIsLineEnding(next_ch) or !chars.isWhitespace(next_ch),
        .next_end, .prev_start => !chars.isWhitespace(prev_ch) or charIsLineEnding(next_ch),
    };
}

/// A selection's two ends.
pub const AnchorHead = struct { anchor: usize, head: usize };

/// The `(anchor, head)` a Helix word motion (`w`/`W`/`e`/`E`/`b`/`B`) selects.
pub fn wordMoveStep(rope: *const Rope, origin_anchor: usize, origin_head: usize, count: usize, motion: WordMotion) AnchorHead {
    const is_prev = motion.isPrev();
    const len = rope.len();
    if ((is_prev and origin_head == 0) or (!is_prev and origin_head == len)) {
        return .{ .anchor = origin_anchor, .head = origin_head };
    }
    var r: AnchorHead = if (is_prev)
        (if (origin_anchor < origin_head)
            .{ .anchor = origin_head, .head = prevGraphemeBoundary(rope, origin_head) }
        else
            .{ .anchor = nextGraphemeBoundary(rope, origin_head), .head = origin_head })
    else if (origin_anchor < origin_head)
        .{ .anchor = prevGraphemeBoundary(rope, origin_head), .head = origin_head }
    else
        .{ .anchor = origin_head, .head = nextGraphemeBoundary(rope, origin_head) };

    for (0..count) |_| {
        const next = stepSingleWord(rope, r.anchor, r.head, motion);
        if (next.anchor == r.anchor and next.head == r.head) break;
        r = next;
    }
    return r;
}

fn stepSingleWord(rope: *const Rope, anchor_: usize, head_: usize, motion: WordMotion) AnchorHead {
    var anchor = anchor_;
    var head = head_;
    const backward = motion.isPrev();
    var prev_ch: ?u21 = if (backward) charAt(rope, head) else charBefore(rope, head);
    var it = if (backward) rope.reversedCharsAt(head) else rope.charsAt(head);
    var peeked = it.next();

    // Skip the line endings at the start.
    while (peeked) |ch| {
        if (!charIsLineEnding(ch)) break;
        prev_ch = ch;
        if (backward) head -= cpLen(ch) else head += cpLen(ch);
        peeked = it.next();
    }
    if (prev_ch) |p| {
        if (charIsLineEnding(p)) anchor = head;
    }

    const head_start = head;
    while (peeked) |next_ch| : (peeked = it.next()) {
        if (prev_ch == null or reachedWordTarget(motion, prev_ch.?, next_ch)) {
            if (head == head_start) anchor = head else break;
        }
        prev_ch = next_ch;
        if (backward) head -= cpLen(next_ch) else head += cpLen(next_ch);
    }
    return .{ .anchor = anchor, .head = head };
}

/// The `count`-th `target` from `cursor_offset` (not counting one at `cursor_offset`): its
/// start, or with `!inclusive` the cluster before it (forward) or after it (backward).
pub fn findCharOffset(rope: *const Rope, cursor_offset: usize, target: u21, dir: Direction, inclusive: bool, count: usize) ?usize {
    var remaining = @max(count, 1);
    switch (dir) {
        .forward => {
            const start = nextGraphemeBoundary(rope, cursor_offset);
            var pos = start;
            var it = rope.charsAt(start);
            while (it.next()) |ch| {
                const ch_start = pos;
                pos += cpLen(ch);
                if (ch == target) {
                    remaining -= 1;
                    if (remaining == 0) return if (inclusive) ch_start else prevGraphemeBoundary(rope, ch_start);
                }
            }
            return null;
        },
        .backward => {
            var pos = cursor_offset;
            var it = rope.reversedCharsAt(cursor_offset);
            while (it.next()) |ch| {
                pos -= cpLen(ch);
                if (ch == target) {
                    remaining -= 1;
                    if (remaining == 0) return if (inclusive) pos else nextGraphemeBoundary(rope, pos);
                }
            }
            return null;
        },
    }
}

const bracket_pairs = [_][2]u21{ .{ '(', ')' }, .{ '[', ']' }, .{ '{', '}' }, .{ '<', '>' } };

/// The offset of the bracket matching the one at `cursor_offset`, if there is one.
pub fn findMatchingBracket(rope: *const Rope, cursor_offset: usize) ?usize {
    const ch = charAt(rope, cursor_offset) orelse return null;
    for (bracket_pairs) |pair| {
        if (pair[0] == ch) {
            var depth: usize = 0;
            var pos = cursor_offset;
            var it = rope.charsAt(cursor_offset);
            while (it.next()) |c| {
                if (c == ch) {
                    depth += 1;
                } else if (c == pair[1]) {
                    depth -= 1;
                    if (depth == 0) return pos;
                }
                pos += cpLen(c);
            }
            return null;
        }
    }
    for (bracket_pairs) |pair| {
        if (pair[1] == ch) {
            var depth: usize = 1;
            var pos = cursor_offset;
            var it = rope.reversedCharsAt(cursor_offset);
            while (it.next()) |c| {
                pos -= cpLen(c);
                if (c == ch) {
                    depth += 1;
                } else if (c == pair[0]) {
                    depth -= 1;
                    if (depth == 0) return pos;
                }
            }
            return null;
        }
    }
    return null;
}

/// Horizontal whitespace: whitespace that does not end a line.
fn isBlank(ch: u21) bool {
    return chars.isWhitespace(ch) and !charIsLineEnding(ch);
}

/// The word text object (`miw`, `maw`, `miW`, `maW`) around `cursor_offset`.
pub fn wordTextObject(rope: *const Rope, cursor_offset: usize, kind: WordKind, scope: TextObjectScope) ?ByteRange {
    if (cursor_offset >= rope.len()) return null;
    const target_class = categorizeChar(charAt(rope, cursor_offset) orelse return null);
    const matches = struct {
        fn f(k: WordKind, target: CharClass, c: u21) bool {
            const cls = categorizeChar(c);
            return switch (k) {
                .word => cls == target,
                .long_word => if ((target == .word or target == .punctuation) and (cls == .word or cls == .punctuation)) true else cls == target,
            };
        }
    }.f;

    var start = cursor_offset;
    var back = rope.reversedCharsAt(cursor_offset);
    while (back.next()) |c| {
        if (!matches(kind, target_class, c)) break;
        start -= cpLen(c);
    }
    var end = cursor_offset;
    var fwd = rope.charsAt(cursor_offset);
    while (fwd.next()) |c| {
        if (!matches(kind, target_class, c)) break;
        end += cpLen(c);
    }

    if (scope == .around and target_class != .whitespace) {
        var expanded_end = end;
        var after = rope.charsAt(end);
        while (after.next()) |c| {
            if (!isBlank(c)) break;
            expanded_end += cpLen(c);
        }
        if (expanded_end > end) {
            end = expanded_end;
        } else {
            var before = rope.reversedCharsAt(start);
            while (before.next()) |c| {
                if (!isBlank(c)) break;
                start -= cpLen(c);
            }
        }
    }
    return .{ .start = start, .end = end };
}

/// The paired delimiter text object (`mi(`, `ma{`, `mi"`, ...) around `cursor_offset`.
pub fn surroundingPairTextObject(rope: *const Rope, cursor_offset: usize, open: u21, close: u21, scope: TextObjectScope) ?ByteRange {
    if (open == close) return symmetricPairTextObject(rope, cursor_offset, open, scope);

    const on_open = charAt(rope, cursor_offset) == open;
    const open_pos = if (on_open) cursor_offset else blk: {
        var depth: usize = 1;
        var pos = cursor_offset;
        var it = rope.reversedCharsAt(cursor_offset);
        while (it.next()) |c| {
            pos -= cpLen(c);
            if (c == close) {
                depth += 1;
            } else if (c == open) {
                depth -= 1;
                if (depth == 0) break :blk pos;
            }
        }
        return null;
    };

    var depth: usize = 1;
    var pos = open_pos + cpLen(open);
    var it = rope.charsAt(pos);
    const close_pos = while (it.next()) |c| {
        if (c == open) {
            depth += 1;
        } else if (c == close) {
            depth -= 1;
            if (depth == 0) break pos;
        }
        pos += cpLen(c);
    } else return null;

    return switch (scope) {
        .inside => .{ .start = open_pos + cpLen(open), .end = close_pos },
        .around => .{ .start = open_pos, .end = close_pos + cpLen(close) },
    };
}

/// A quote text object: the quotes of the cursor's line pair up from the line start, and the
/// first pair around the cursor wins.
fn symmetricPairTextObject(rope: *const Rope, cursor_offset: usize, quote: u21, scope: TextObjectScope) ?ByteRange {
    const line = lineContentRange(rope, rope.offsetToPoint(cursor_offset).row);
    var pending_open: ?usize = null;
    var pos = line.start;
    var it = rope.charsAt(line.start);
    while (it.next()) |c| {
        if (pos >= line.end) break;
        if (c == quote) {
            if (pending_open) |open_pos| {
                pending_open = null;
                if (cursor_offset >= open_pos and cursor_offset <= pos) {
                    return switch (scope) {
                        .inside => .{ .start = open_pos + cpLen(quote), .end = pos },
                        .around => .{ .start = open_pos, .end = pos + cpLen(quote) },
                    };
                }
            } else pending_open = pos;
        }
        pos += cpLen(c);
    }
    return null;
}

/// Whether line `row` holds only horizontal whitespace.
fn isBlankLine(rope: *const Rope, row: u32) bool {
    const line = lineContentRange(rope, row);
    var it = charsIn(rope, line.start, line.end);
    while (it.next()) |c| if (!isBlank(c)) return false;
    return true;
}

/// Whether `row` starts with `prefix`.
pub fn lineStartsWith(rope: *const Rope, row: u32, prefix: []const u8) bool {
    if (rope.lineLen(row) < prefix.len) return false;
    const start = rope.pointToOffset(.{ .row = row, .column = 0 });
    var chunks = rope.chunksInRange(start, start + prefix.len);
    var n: usize = 0;
    while (chunks.next()) |chunk| : (n += chunk.len) if (!std.mem.eql(u8, chunk, prefix[n..][0..chunk.len])) return false;
    return true;
}

fn isStop(rope: *const Rope, stop: []const u8, row: u32) bool {
    return stop.len > 0 and lineStartsWith(rope, row, stop);
}

/// The paragraph text object (`mip`, `map`) around `cursor_offset`. A line starting with
/// `stop` (a cell marker; none when empty) ends a paragraph like a blank one, and is never
/// part of one.
pub fn paragraphTextObject(rope: *const Rope, cursor_offset: usize, scope: TextObjectScope, stop: []const u8) ?ByteRange {
    const max_row = rope.maxPoint().row;
    var row = rope.offsetToPoint(cursor_offset).row;
    if (isStop(rope, stop, row)) return null;
    if (isBlankLine(rope, row)) {
        while (row < max_row and isBlankLine(rope, row)) row += 1;
        if (isBlankLine(rope, row) or isStop(rope, stop, row)) return null;
    }
    var start_row = row;
    while (start_row > 0 and !isBlankLine(rope, start_row - 1) and !isStop(rope, stop, start_row - 1)) start_row -= 1;
    var end_row = row;
    while (end_row < max_row and !isBlankLine(rope, end_row + 1) and !isStop(rope, stop, end_row + 1)) end_row += 1;

    const start = lineContentRange(rope, start_row).start;
    var end = if (end_row < max_row) rope.pointToOffset(.init(end_row + 1, 0)) else rope.len();
    if (scope == .around) {
        var trail_row = end_row + 1;
        while (trail_row <= max_row and isBlankLine(rope, trail_row)) : (trail_row += 1) {
            end = if (trail_row < max_row) rope.pointToOffset(.init(trail_row + 1, 0)) else rope.len();
        }
    }
    return .{ .start = start, .end = end };
}

fn vimSameWordGroup(kind: WordKind, ch: u21) u8 {
    return switch (categorizeChar(ch)) {
        .line_break => 0,
        .whitespace => 1,
        .word => 2,
        .punctuation => switch (kind) {
            .word => 3,
            .long_word => 2,
        },
    };
}

/// Advances `pos` past the horizontal whitespace after it.
fn skipBlanks(rope: *const Rope, pos_: usize) usize {
    var pos = pos_;
    var it = rope.charsAt(pos);
    while (it.next()) |c| {
        if (!isBlank(c)) break;
        pos += cpLen(c);
    }
    return pos;
}

/// Advances `pos` past the characters after it in word group `group`.
fn skipGroup(rope: *const Rope, kind: WordKind, group: u8, pos_: usize) usize {
    var pos = pos_;
    var it = rope.charsAt(pos);
    while (it.next()) |c| {
        if (vimSameWordGroup(kind, c) != group) break;
        pos += cpLen(c);
    }
    return pos;
}

/// Moves `pos` back over the characters before it in word group `group`.
fn skipGroupBack(rope: *const Rope, kind: WordKind, group: u8, pos_: usize) usize {
    var pos = pos_;
    var it = rope.reversedCharsAt(pos);
    while (it.next()) |c| {
        if (vimSameWordGroup(kind, c) != group) break;
        pos -= cpLen(c);
    }
    return pos;
}

/// Moves `pos` back over the whitespace (line endings included) before it.
fn skipWhitespaceBack(rope: *const Rope, pos_: usize) usize {
    var pos = pos_;
    var it = rope.reversedCharsAt(pos);
    while (it.next()) |c| {
        if (!chars.isWhitespace(c)) break;
        pos -= cpLen(c);
    }
    return pos;
}

/// Where a Vim word motion (`w`/`W`/`e`/`E`/`b`/`B`/`ge`/`gE`) lands.
///
/// With an operator (`op_scope`), the exclusive end (forward) or inclusive start (backward)
/// of the text it covers:
/// - `dw` stops at the end of the line instead of deleting its `\n`;
/// - `cw` on non-whitespace acts like `ce`, keeping the spaces after the word;
/// - `de`/`ce`/`ye` include the cluster at the word end.
pub fn vimWordMotionOffset(rope: *const Rope, cursor_offset: usize, motion: VimWordTarget, kind: WordKind, count_: usize, op_scope: ?VimMotionOp) usize {
    const count = @max(count_, 1);
    const len = rope.len();
    if (len == 0) return 0;
    var pos = @min(cursor_offset, len);

    // Vim `cw` / `cW` on non-whitespace is `ce` / `cE`.
    if (op_scope == .change and motion == .next_start) {
        if (charAt(rope, pos)) |ch| {
            if (!chars.isWhitespace(ch)) return vimWordMotionOffset(rope, pos, .next_end, kind, count, op_scope);
        }
    }

    switch (motion) {
        .next_start => {
            for (0..count) |step| {
                if (pos >= len) break;
                const start_row = rope.offsetToPoint(pos).row;
                var cur = pos;
                const first = charAt(rope, cur) orelse break;
                if (first == '\n') {
                    cur += 1;
                    // On a blank line, `dw` stops at the `\n` on its last step.
                    if (op_scope != null and step + 1 == count) {
                        pos = cur;
                        break;
                    }
                    pos = skipBlanks(rope, cur);
                    continue;
                }
                const first_group = vimSameWordGroup(kind, first);
                if (first_group >= 2) cur = skipGroup(rope, kind, first_group, cur);
                cur = skipBlanks(rope, cur);

                if (charAt(rope, cur)) |c| {
                    if (charIsLineEnding(c)) {
                        // `dw` / `yw` / `cw` on a line's last word stop before the newline.
                        if (op_scope != null and step + 1 == count) {
                            pos = lineContentRange(rope, start_row).end;
                            break;
                        }
                        cur = skipBlanks(rope, cur + cpLen(c));
                    }
                }
                pos = cur;
            }
            if (op_scope == null and pos == len and len > 0) pos = prevGraphemeBoundary(rope, len);
            return pos;
        },
        .next_end => {
            for (0..count) |_| {
                if (pos >= len) break;
                // Always move at least one cluster to find the next word end.
                var cur = nextGraphemeBoundary(rope, pos);
                var it = rope.charsAt(cur);
                while (it.next()) |c| {
                    if (!chars.isWhitespace(c)) break;
                    cur += cpLen(c);
                }
                if (cur >= len) {
                    pos = prevGraphemeBoundary(rope, len);
                    break;
                }
                const group = if (charAt(rope, cur)) |c| vimSameWordGroup(kind, c) else 0;
                pos = prevGraphemeBoundary(rope, skipGroup(rope, kind, group, cur));
            }
            return if (op_scope != null and pos < len) nextGraphemeBoundary(rope, pos) else pos;
        },
        .prev_start => {
            for (0..count) |_| {
                if (pos == 0) break;
                const cur = skipWhitespaceBack(rope, pos);
                if (cur == 0) {
                    pos = 0;
                    break;
                }
                const group = if (charBefore(rope, cur)) |c| vimSameWordGroup(kind, c) else 0;
                pos = skipGroupBack(rope, kind, group, cur);
            }
            return pos;
        },
        .prev_end => {
            for (0..count) |_| {
                if (pos == 0) break;
                var cur = pos;
                // Inside a word (the characters on both sides share a group), go to its start.
                if (charBefore(rope, cur)) |prev_c| {
                    if (charAt(rope, cur)) |cur_c| {
                        if (!chars.isWhitespace(prev_c) and !chars.isWhitespace(cur_c) and
                            vimSameWordGroup(kind, prev_c) == vimSameWordGroup(kind, cur_c))
                        {
                            cur = skipGroupBack(rope, kind, vimSameWordGroup(kind, cur_c), cur);
                        }
                    }
                }
                cur = skipWhitespaceBack(rope, cur);
                pos = if (cur == 0) 0 else prevGraphemeBoundary(rope, cur);
            }
            return pos;
        },
    }
}

/// Moves `count` paragraph (blank line) boundaries back or forward (`{` / `}`).
pub fn moveParagraphOffset(rope: *const Rope, cursor_offset: usize, dir: Direction, count: usize) usize {
    const max_row = rope.maxPoint().row;
    var row = rope.offsetToPoint(@min(cursor_offset, rope.len())).row;
    for (0..@max(count, 1)) |_| switch (dir) {
        .forward => {
            while (row < max_row and isBlankLine(rope, row)) row += 1;
            while (row < max_row and !isBlankLine(rope, row)) row += 1;
            if (row == max_row and !isBlankLine(rope, row)) return rope.len();
        },
        .backward => {
            if (row == 0) return 0;
            while (row > 0 and isBlankLine(rope, row)) row -= 1;
            while (row > 0 and !isBlankLine(rope, row)) row -= 1;
            if (row == 0 and !isBlankLine(rope, 0)) return 0;
        },
    };
    return lineContentRange(rope, row).start;
}

/// The `count`-th literal `query` from `cursor_offset`, wrapping around.
pub fn searchLiteralNext(gpa: Allocator, rope: *const Rope, cursor_offset: usize, query: []const u8, dir: Direction, count_: usize) ?ByteRange {
    if (query.len == 0 or rope.isEmpty()) return null;
    // As Rust, copies the rope per search (O(n), the same order as the scan itself).
    const text = rope.toOwnedSlice(gpa);
    defer gpa.free(text);
    const count = @max(count_, 1);
    var pos = @min(cursor_offset, text.len);
    var found: ?ByteRange = null;
    switch (dir) {
        .forward => for (0..count) |_| {
            const start = if (pos < text.len) nextGraphemeBoundary(rope, pos) else 0;
            const idx = if (std.mem.indexOf(u8, text[start..], query)) |i| start + i else std.mem.indexOf(u8, text, query) orelse return null;
            found = .{ .start = idx, .end = idx + query.len };
            pos = idx;
        },
        .backward => for (0..count) |_| {
            const idx = std.mem.lastIndexOf(u8, text[0..pos], query) orelse std.mem.lastIndexOf(u8, text, query) orelse return null;
            found = .{ .start = idx, .end = idx + query.len };
            pos = idx;
        },
    }
    return found;
}
