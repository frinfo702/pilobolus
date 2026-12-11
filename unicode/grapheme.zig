//! Extended grapheme clusters (UAX #29), matching the `unicode-segmentation` crate's
//! `graphemes(s, true)`, which the Rust code splits text with. Both use the same Unicode
//! version (`tables.unicode_version`); `GraphemeBreakTest.txt` from that version is the
//! conformance test below.

const std = @import("std");
const tables = @import("grapheme_tables.zig");

pub const unicode_version = tables.unicode_version;
pub const Props = tables.Props;

/// Returns the segmentation properties of `cp`.
pub fn props(cp: u21) Props {
    const ranges = &tables.ranges;
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (cp < ranges[mid].first) {
            hi = mid;
        } else if (cp > ranges[mid].last) {
            lo = mid + 1;
        } else {
            return ranges[mid].props;
        }
    }
    return .{};
}

pub const Decoded = struct { cp: u21, len: u3 };

/// Decodes the code point at the start of `bytes` (non-empty). A byte that does not start a
/// valid UTF-8 sequence decodes as U+FFFD of length 1, so invalid input still advances.
pub fn decode(bytes: []const u8) Decoded {
    const len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return .{ .cp = 0xFFFD, .len = 1 };
    if (len > bytes.len) return .{ .cp = 0xFFFD, .len = 1 };
    const cp = std.unicode.utf8Decode(bytes[0..len]) catch return .{ .cp = 0xFFFD, .len = 1 };
    return .{ .cp = cp, .len = len };
}

/// What the code points before a candidate boundary say about it. Build one with `init` from
/// the first code point of a text, or with `before` from the code points before a position.
pub const State = struct {
    prev: Props,
    /// Regional indicators in a row ending at `prev` (GB12, GB13).
    ri_run: usize = 0,
    /// GB11: `ExtPict Extend*` ends at `prev` (`.pict`), or that followed by a ZWJ (`.zwj`).
    emoji: enum { none, pict, zwj } = .none,
    /// GB9c: `Consonant [Extend Linker]*` ends at `prev` (`.consonant`), with at least one
    /// Linker in the bracketed part (`.linker`).
    conjunct: enum { none, consonant, linker } = .none,

    pub fn init(first: Props) State {
        var s: State = .{ .prev = first };
        s.track(first);
        return s;
    }

    /// The state after the code points `prev` yields, nearest first (an iterator with
    /// `next() ?u21` that walks backward), or null when there are none. It is the state that
    /// walking forward from the start of the text would reach, so a text can be segmented from
    /// any position, without the text before it in memory.
    pub fn before(prev: anytype) ?State {
        const first = props(prev.next() orelse return null);
        var s: State = .{ .prev = first };
        var ri_open = first.gcb == .regional_indicator;
        if (ri_open) s.ri_run = 1;
        // GB11: `ExtPict Extend*` or `ExtPict Extend* ZWJ` ending at `first`.
        var emoji_open = false;
        var emoji_after: @TypeOf(s.emoji) = .none;
        if (first.ext_pict) {
            s.emoji = .pict;
        } else if (first.gcb == .extend or first.gcb == .zwj) {
            emoji_open = true;
            emoji_after = if (first.gcb == .zwj) .zwj else .pict;
        }
        // GB9c: `Consonant [Extend Linker]*` ending at `first`.
        var conjunct_open = false;
        var saw_linker = false;
        switch (first.incb) {
            .consonant => s.conjunct = .consonant,
            .linker, .extend => {
                conjunct_open = true;
                saw_linker = first.incb == .linker;
            },
            .none => {},
        }
        while (ri_open or emoji_open or conjunct_open) {
            const p = props(prev.next() orelse break);
            if (ri_open) {
                if (p.gcb == .regional_indicator) s.ri_run += 1 else ri_open = false;
            }
            if (emoji_open) {
                if (p.ext_pict) {
                    s.emoji = emoji_after;
                    emoji_open = false;
                } else if (p.gcb != .extend) {
                    emoji_open = false;
                }
            }
            if (conjunct_open) switch (p.incb) {
                .consonant => {
                    s.conjunct = if (saw_linker) .linker else .consonant;
                    conjunct_open = false;
                },
                .linker => saw_linker = true,
                .extend => {},
                .none => conjunct_open = false,
            };
        }
        return s;
    }

    /// Moves past a code point with properties `p`.
    pub fn track(s: *State, p: Props) void {
        s.ri_run = if (p.gcb == .regional_indicator) s.ri_run + 1 else 0;
        s.emoji = if (p.ext_pict)
            .pict
        else if (s.emoji == .pict and p.gcb == .extend)
            .pict
        else if (s.emoji == .pict and p.gcb == .zwj)
            .zwj
        else
            .none;
        s.conjunct = switch (p.incb) {
            .consonant => .consonant,
            .extend => if (s.conjunct == .none) .none else s.conjunct,
            .linker => if (s.conjunct == .none) .none else .linker,
            .none => .none,
        };
        s.prev = p;
    }

    /// Whether there is a cluster boundary between `prev` and `next`.
    pub fn breaksBefore(s: *const State, next: Props) bool {
        const a = s.prev.gcb;
        const b = next.gcb;
        if (a == .cr and b == .lf) return false; // GB3
        if (a == .control or a == .cr or a == .lf) return true; // GB4
        if (b == .control or b == .cr or b == .lf) return true; // GB5
        switch (a) {
            .l => if (b == .l or b == .v or b == .lv or b == .lvt) return false, // GB6
            .lv, .v => if (b == .v or b == .t) return false, // GB7
            .lvt, .t => if (b == .t) return false, // GB8
            else => {},
        }
        if (b == .extend or b == .zwj) return false; // GB9
        if (b == .spacing_mark) return false; // GB9a
        if (a == .prepend) return false; // GB9b
        if (s.conjunct == .linker and next.incb == .consonant) return false; // GB9c
        if (s.emoji == .zwj and next.ext_pict) return false; // GB11
        if (a == .regional_indicator and b == .regional_indicator and s.ri_run % 2 == 1) return false; // GB12, GB13
        return true; // GB999
    }
};

/// Iterates the extended grapheme clusters of `bytes`, as subslices.
pub const Iterator = struct {
    bytes: []const u8,
    pos: usize = 0,

    pub fn next(it: *Iterator) ?[]const u8 {
        if (it.pos >= it.bytes.len) return null;
        const start = it.pos;
        const first = decode(it.bytes[it.pos..]);
        it.pos += first.len;
        var state = State.init(props(first.cp));
        while (it.pos < it.bytes.len) {
            const d = decode(it.bytes[it.pos..]);
            const p = props(d.cp);
            if (state.breaksBefore(p)) break;
            state.track(p);
            it.pos += d.len;
        }
        return it.bytes[start..it.pos];
    }
};

pub fn iterate(bytes: []const u8) Iterator {
    return .{ .bytes = bytes };
}

/// Whether a cluster boundary falls at byte `pos` of `bytes` (as `unicode-segmentation`'s
/// `GraphemeCursor::is_boundary` with all of `bytes` as context). The start and end are
/// boundaries. Walks from the start, so it suits short texts, like a line of a rope chunk.
pub fn isBoundary(bytes: []const u8, pos: usize) bool {
    if (pos == 0 or pos == bytes.len) return true;
    var it = iterate(bytes);
    while (it.next()) |_| {
        if (it.pos == pos) return true;
        if (it.pos > pos) return false;
    }
    return false;
}

test isBoundary {
    const text = "e\u{301}x🏳️‍🌈";
    try std.testing.expect(isBoundary(text, 0));
    try std.testing.expect(!isBoundary(text, 1)); // between "e" and its combining accent
    try std.testing.expect(isBoundary(text, 3));
    try std.testing.expect(isBoundary(text, 4));
    try std.testing.expect(!isBoundary(text, 8)); // inside the flag's ZWJ sequence
    try std.testing.expect(isBoundary(text, text.len));
}

test "GraphemeBreakTest.txt conformance" {
    const data = @import("../testdata.zig").grapheme_break_test;
    var lines = std.mem.tokenizeScalar(u8, data, '\n');
    var cases: usize = 0;
    var line_no: usize = 0;
    while (lines.next()) |raw| {
        line_no += 1;
        const line = std.mem.trim(u8, raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len], " \t\r");
        if (line.len == 0) continue;

        // "÷ 0061 × 0308 ÷": the text, and the byte offsets of the expected boundaries.
        var text: [128]u8 = undefined;
        var text_len: usize = 0;
        var expected: [64]usize = undefined;
        var n_expected: usize = 0;
        var tokens = std.mem.tokenizeAny(u8, line, " \t");
        while (tokens.next()) |tok| {
            if (std.mem.eql(u8, tok, "÷")) {
                if (text_len > 0) {
                    expected[n_expected] = text_len;
                    n_expected += 1;
                }
            } else if (!std.mem.eql(u8, tok, "×")) {
                const cp = try std.fmt.parseInt(u21, tok, 16);
                text_len += try std.unicode.utf8Encode(cp, text[text_len..]);
            }
        }

        var it = iterate(text[0..text_len]);
        var got: [64]usize = undefined;
        var n_got: usize = 0;
        while (it.next()) |g| {
            got[n_got] = @intFromPtr(g.ptr) - @intFromPtr(&text) + g.len;
            n_got += 1;
        }
        std.testing.expectEqualSlices(usize, expected[0..n_expected], got[0..n_got]) catch |err| {
            std.debug.print("GraphemeBreakTest.txt line {d}: {s}\n", .{ line_no, raw });
            return err;
        };
        // The same boundaries, each decided from the state `before` builds walking back.
        var pos: usize = 0;
        while (pos < text_len) {
            const d = decode(text[pos..text_len]);
            var back: Backward = .{ .bytes = text[0..pos] };
            const breaks = if (State.before(&back)) |state| state.breaksBefore(props(d.cp)) else true;
            const want = pos == 0 or std.mem.indexOfScalar(usize, expected[0..n_expected], pos) != null;
            if (breaks != want) {
                std.debug.print("GraphemeBreakTest.txt line {d}, byte {d}: {s}\n", .{ line_no, pos, raw });
                return error.TestUnexpectedResult;
            }
            pos += d.len;
        }
        cases += 1;
    }
    try std.testing.expect(cases > 700);
}

test "State.before agrees with segmenting from the start" {
    // Code points for each rule: RI, ExtPict, Extend, ZWJ, InCB consonant/linker/extend,
    // Hangul L/V/T/LV, Prepend, SpacingMark, CR, LF, control, plain letters.
    const pool = [_]u21{
        0x1F1E6, 0x1F1E7, 0x1F6D1, 0x1F476, 0x0301, 0x1F3FF, 0x200D, 0x0915, 0x0924, 0x094D,
        0x093C,  0x1100,  0x1161,  0x11A8,  0xAC00, 0x0600,  0x0903, '\r',   '\n',   0x01,
        'a',     'b',
    };
    var prng: std.Random.DefaultPrng = .init(0);
    const rng = prng.random();
    for (0..20_000) |_| {
        var text: [64]u8 = undefined;
        var len: usize = 0;
        for (0..rng.intRangeAtMost(usize, 1, 12)) |_| {
            len += std.unicode.utf8Encode(pool[rng.uintLessThan(usize, pool.len)], text[len..]) catch unreachable;
        }
        var it = iterate(text[0..len]);
        var boundaries: [16]usize = undefined;
        var n: usize = 0;
        while (it.next()) |_| {
            boundaries[n] = it.pos;
            n += 1;
        }
        var pos: usize = 0;
        while (pos < len) {
            const d = decode(text[pos..len]);
            var back: Backward = .{ .bytes = text[0..pos] };
            const breaks = if (State.before(&back)) |state| state.breaksBefore(props(d.cp)) else true;
            const want = pos == 0 or std.mem.indexOfScalar(usize, boundaries[0..n], pos) != null;
            if (breaks != want) {
                std.debug.print("{x} at byte {d}\n", .{ text[0..len], pos });
                return error.TestUnexpectedResult;
            }
            pos += d.len;
        }
        // Walking forward from the state at a random position finds the same boundaries.
        var start: usize = rng.uintLessThan(usize, len);
        while (text[start] & 0xC0 == 0x80) start -= 1;
        var back: Backward = .{ .bytes = text[0..start] };
        var state = State.before(&back);
        pos = start;
        while (pos < len) {
            const d = decode(text[pos..len]);
            const p = props(d.cp);
            if (state) |*st| {
                const want = std.mem.indexOfScalar(usize, boundaries[0..n], pos) != null;
                if (st.breaksBefore(p) != want) {
                    std.debug.print("{x} from byte {d}, at byte {d}\n", .{ text[0..len], start, pos });
                    return error.TestUnexpectedResult;
                }
                st.track(p);
            } else state = .init(p);
            pos += d.len;
        }
    }
}

/// The code points of valid UTF-8 `bytes`, last first.
const Backward = struct {
    bytes: []const u8,

    fn next(b: *Backward) ?u21 {
        if (b.bytes.len == 0) return null;
        var i = b.bytes.len - 1;
        while (b.bytes[i] & 0xC0 == 0x80) i -= 1;
        defer b.bytes = b.bytes[0..i];
        return decode(b.bytes[i..]).cp;
    }
};

test "invalid UTF-8 advances one byte at a time" {
    var it = iterate("a\xff\xc3");
    try std.testing.expectEqualStrings("a", it.next().?);
    try std.testing.expectEqualStrings("\xff", it.next().?);
    try std.testing.expectEqualStrings("\xc3", it.next().?);
    try std.testing.expectEqual(null, it.next());
}
