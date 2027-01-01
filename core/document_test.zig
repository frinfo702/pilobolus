//! Port of `crates/editor_core/tests/phase0.rs`: the document driven through the Helix
//! dialect and the command algebra, two actors' undo, and outside writes. The proptest is a
//! seeded random walk here.

const std = @import("std");
const t = std.testing;
const Allocator = std.mem.Allocator;
const Rope = @import("../rope/rope.zig").Rope;
const input = @import("../protocol/input.zig");
const command = @import("command.zig");
const Command = command.Command;
const ByteRange = command.ByteRange;
const Dialect = @import("dialect/dialect.zig").Dialect;
const document = @import("document.zig");
const Document = document.Document;
const SelectionSet = @import("selection.zig").SelectionSet;

fn runKeys(doc: *Document, dialect: *Dialect, keys: []const u8) !void {
    const gpa = doc.gpa;
    const events = try input.parseKeyNotation(gpa, keys);
    defer gpa.free(events);
    var cmds: std.ArrayList(Command) = .empty;
    defer cmds.deinit(gpa);
    for (events) |ev| {
        cmds.clearRetainingCapacity();
        dialect.onKey(gpa, ev, &cmds);
        doc.executeAll(cmds.items);
    }
}

fn expectText(doc: *const Document, want: []const u8) !void {
    const got = doc.text(t.allocator);
    defer t.allocator.free(got);
    try t.expectEqualStrings(want, got);
}

fn expectDiskText(doc: *const Document, want: []const u8) !void {
    const got = doc.diskText(t.allocator);
    defer t.allocator.free(got);
    try t.expectEqualStrings(want, got);
}

/// The text the primary selection covers.
fn expectPrimary(doc: *const Document, want: []const u8) !void {
    var set = doc.selections();
    defer set.deinit(t.allocator);
    const p = set.primary();
    const got = doc.text(t.allocator);
    defer t.allocator.free(got);
    try t.expectEqualStrings(want, got[p.from()..p.to()]);
}

/// The (anchor, head) of every selection.
fn expectRanges(doc: *const Document, want: []const [2]usize) !void {
    var set = doc.selections();
    defer set.deinit(t.allocator);
    try t.expectEqual(want.len, set.len());
    for (want, set.items()) |w, r| {
        try t.expectEqual(w[0], r.anchor);
        try t.expectEqual(w[1], r.head);
    }
}

fn selectionCount(doc: *const Document) usize {
    var set = doc.selections();
    defer set.deinit(t.allocator);
    return set.len();
}

/// A provider that finds `fn ... { ... }` by searching the text.
const MockSyntaxProvider = struct {
    const vtable: command.SyntaxProvider.VTable = .{
        .syntaxObjectRange = syntaxObjectRange,
        .expandSyntaxSelection = expand,
        .shrinkSyntaxSelection = shrink,
    };

    fn provider() command.SyntaxProvider {
        return .{ .ptr = undefined, .vtable = &vtable };
    }

    const Fn = struct { start: usize, open: usize, close: usize };

    fn findFn(text: []const u8, fn_start: usize) ?Fn {
        const open = fn_start + (std.mem.indexOfScalar(u8, text[fn_start..], '{') orelse return null);
        const close = open + (std.mem.indexOfScalar(u8, text[open..], '}') orelse return null);
        return .{ .start = fn_start, .open = open, .close = close };
    }

    fn syntaxObjectRange(_: *const anyopaque, rope: *const Rope, byte_offset: usize, kind: command.SyntaxNodeKind, scope: command.TextObjectScope) ?ByteRange {
        if (kind != .function) return null;
        const text = rope.toOwnedSlice(t.allocator);
        defer t.allocator.free(text);
        const upto = @min(byte_offset, text.len -| 1) + 1;
        const f = findFn(text, std.mem.lastIndexOf(u8, text[0..@min(upto, text.len)], "fn ") orelse return null) orelse return null;
        if (byte_offset < f.start or byte_offset > f.close) return null;
        return switch (scope) {
            .around => .{ .start = f.start, .end = f.close + 1 },
            .inside => .{ .start = f.open + 1, .end = f.close },
        };
    }

    fn eql(a: ByteRange, b: ByteRange) bool {
        return a.start == b.start and a.end == b.end;
    }

    fn expand(_: *const anyopaque, rope: *const Rope, range: ByteRange) ?ByteRange {
        const text = rope.toOwnedSlice(t.allocator);
        defer t.allocator.free(text);
        const f = findFn(text, std.mem.indexOf(u8, text, "fn ") orelse return null) orelse return null;
        const inner: ByteRange = .{ .start = f.open + 1, .end = f.close };
        const outer: ByteRange = .{ .start = f.start, .end = f.close + 1 };
        if (range.start >= inner.start and range.end <= inner.end and !eql(range, inner)) return inner;
        if (range.start >= outer.start and range.end <= outer.end and !eql(range, outer)) return outer;
        return null;
    }

    fn shrink(_: *const anyopaque, rope: *const Rope, range: ByteRange) ?ByteRange {
        const text = rope.toOwnedSlice(t.allocator);
        defer t.allocator.free(text);
        const f = findFn(text, std.mem.indexOf(u8, text, "fn ") orelse return null) orelse return null;
        const inner: ByteRange = .{ .start = f.open + 1, .end = f.close };
        if (range.start <= inner.start and range.end >= inner.end and !eql(range, inner)) return inner;
        return null;
    }
};

test "helix basic motions and modal undo" {
    var doc: Document = .init(t.allocator, "hello world\nsecond line");
    defer doc.deinit();
    var helix: Dialect = .init(.helix);

    // Move to "world" (`ww`), change the word to "galaxy", escape back to normal.
    try runKeys(&doc, &helix, "wwcgalaxy<esc>");
    try expectText(&doc, "hello galaxy\nsecond line");
    try t.expectEqual(.normal, doc.mode());

    // One `u` reverts the whole `c` and insert session.
    try runKeys(&doc, &helix, "u");
    try expectText(&doc, "hello world\nsecond line");
    try runKeys(&doc, &helix, "U");
    try expectText(&doc, "hello galaxy\nsecond line");
}

test "helix select, extend, yank, paste and lines" {
    var doc: Document = .init(t.allocator, "alpha beta gamma\n");
    defer doc.deinit();
    var helix: Dialect = .init(.helix);
    try runKeys(&doc, &helix, "wdglp");
    try expectText(&doc, "beta gammaalpha \n");
    try runKeys(&doc, &helix, "x~");
    try expectText(&doc, "BETA GAMMAALPHA \n");
}

test "helix text objects and a syntax provider" {
    var doc: Document = .init(t.allocator, "fn greet() { let x = (1 + 2); }");
    defer doc.deinit();
    doc.setSyntaxProvider(MockSyntaxProvider.provider());
    var helix: Dialect = .init(.helix);

    try runKeys(&doc, &helix, "f1mi(c42<esc>");
    try expectText(&doc, "fn greet() { let x = (42); }");

    try runKeys(&doc, &helix, "<A-o>");
    try expectPrimary(&doc, " let x = (42); ");
    try runKeys(&doc, &helix, "<A-o>");
    try expectPrimary(&doc, "fn greet() { let x = (42); }");
    try runKeys(&doc, &helix, "<A-i>");
    try expectPrimary(&doc, " let x = (42); ");

    try runKeys(&doc, &helix, "mafd");
    try expectText(&doc, "");
}

test "grapheme clusters: CJK, combining marks and ZWJ emoji" {
    var doc: Document = .init(t.allocator, "a\u{0301} 日本語 🏳️‍🌈 end");
    defer doc.deinit();
    var helix: Dialect = .init(.helix);
    try expectPrimary(&doc, "a\u{0301}");
    try runKeys(&doc, &helix, "ll");
    try expectPrimary(&doc, "日");
    try runKeys(&doc, &helix, "lllld");
    try expectText(&doc, "a\u{0301} 日本語  end");
}

test "multicursor: spawn, split and edit together" {
    var doc: Document = .init(t.allocator, "foo\nbar\nbaz");
    defer doc.deinit();
    var helix: Dialect = .init(.helix);

    try runKeys(&doc, &helix, "%<A-s>ilet <esc>");
    try expectText(&doc, "let foo\nlet bar\nlet baz");
    try t.expectEqual(3, selectionCount(&doc));

    try runKeys(&doc, &helix, "u");
    try expectText(&doc, "foo\nbar\nbaz");

    try runKeys(&doc, &helix, "2CA!<esc>");
    try expectText(&doc, "foo!\nbar!\nbaz!");

    try runKeys(&doc, &helix, ",");
    try t.expectEqual(1, selectionCount(&doc));
}

test "concurrent external diff and actor-isolated undo" {
    const gpa = t.allocator;
    var doc: Document = .init(gpa, "line 1\nline 2\nline 3\nline 4\n");
    defer doc.deinit();
    var disk_snapshot = doc.snapshot().clone(gpa);
    defer disk_snapshot.deinit(gpa);
    var helix: Dialect = .init(.helix);

    try runKeys(&doc, &helix, "3jA // human<esc>");
    try expectText(&doc, "line 1\nline 2\nline 3\nline 4 // human\n");
    var before = doc.selections();
    defer before.deinit(gpa);

    const agent_disk_text = "line 1 [AGENT]\nline 1.5 [AGENT]\nline 2\nline 3\nline 4\n";
    try t.expectEqual(1, doc.applyExternalTextDiff(&disk_snapshot, agent_disk_text).?);
    try expectText(&doc, "line 1 [AGENT]\nline 1.5 [AGENT]\nline 2\nline 3\nline 4 // human\n");

    // The human cursor stayed on line 4's edit while lines were inserted above it.
    var after = doc.selections();
    defer after.deinit(gpa);
    try t.expect(after.primary().from() > before.primary().from());
    const text = doc.text(gpa);
    defer gpa.free(text);
    try t.expect(after.primary().from() >= std.mem.indexOf(u8, text, "line 4 // human").?);

    try t.expect(doc.undoActor(.external));
    try expectText(&doc, "line 1\nline 2\nline 3\nline 4 // human\n");
    try t.expect(doc.redoActor(.external));
    try expectText(&doc, "line 1 [AGENT]\nline 1.5 [AGENT]\nline 2\nline 3\nline 4 // human\n");

    try runKeys(&doc, &helix, "u");
    try expectText(&doc, "line 1 [AGENT]\nline 1.5 [AGENT]\nline 2\nline 3\nline 4\n");
    try runKeys(&doc, &helix, "U");
    try expectText(&doc, "line 1 [AGENT]\nline 1.5 [AGENT]\nline 2\nline 3\nline 4 // human\n");
}

test "the command algebra works without a dialect" {
    var doc: Document = .init(t.allocator, "one two three");
    defer doc.deinit();
    doc.executeAll(&.{
        .{ .select = .{ .move_word_start = .{ .dir = .forward, .kind = .word, .count = 1, .behavior = .move } } },
        .{ .history = .begin_transaction },
        .{ .set_mode = .insert },
        .{ .edit = .{ .delete_selection = .{ .register = null } } },
        .{ .edit = .{ .insert_text = "ONE " } },
        .{ .set_mode = .normal },
        .{ .history = .commit_transaction },
    });
    try expectText(&doc, "ONE two three");
    doc.execute(.{ .history = .{ .undo = .{ .actor = .human, .count = 1 } } });
    try expectText(&doc, "one two three");
}

test "helix extend, counts, brackets, indent, join and open line" {
    var doc: Document = .init(t.allocator, "one two three four\n(abc [123])\n\npara two\nline two");
    defer doc.deinit();
    var helix: Dialect = .init(.helix);

    try runKeys(&doc, &helix, "v3wd");
    try expectText(&doc, "four\n(abc [123])\n\npara two\nline two");
    try t.expectEqual(.normal, doc.mode());

    try runKeys(&doc, &helix, "jf[mmr}");
    try expectText(&doc, "four\n(abc [123})\n\npara two\nline two");

    try runKeys(&doc, &helix, ">");
    try expectText(&doc, "four\n    (abc [123})\n\npara two\nline two");
    try runKeys(&doc, &helix, "<");
    try expectText(&doc, "four\n(abc [123})\n\npara two\nline two");

    try runKeys(&doc, &helix, "2jmipJ");
    try expectText(&doc, "four\n(abc [123})\n\npara two line two");

    try runKeys(&doc, &helix, "obelow<esc>");
    try expectText(&doc, "four\n(abc [123})\n\npara two line two\nbelow");
    try runKeys(&doc, &helix, "u");
    try expectText(&doc, "four\n(abc [123})\n\npara two line two");
    try runKeys(&doc, &helix, "Oabove<esc>");
    try expectText(&doc, "four\n(abc [123})\n\nabove\npara two line two");
}

fn randomWord(rng: std.Random, buf: *[6]u8) []const u8 {
    const n = rng.intRangeAtMost(usize, 1, 6);
    for (buf[0..n]) |*c| c.* = rng.intRangeAtMost(u8, 'a', 'z');
    return buf[0..n];
}

test "interleaved human and external edits keep the invariants" {
    const gpa = t.allocator;
    const keys = [_][]const u8{ "h", "l", "j", "k", "w", "b", "e", "x", "d", "iX<esc>", "aY<esc>", "oZ<esc>", "v" };
    var prng: std.Random.DefaultPrng = .init(0x70686173_65300000);
    const rng = prng.random();
    for (0..96) |_| {
        var doc: Document = .init(gpa, "alpha beta\ngamma delta\nepsilon");
        defer doc.deinit();
        var helix: Dialect = .init(.helix);
        var stale = doc.snapshot().clone(gpa);
        defer stale.deinit(gpa);
        const steps = rng.intRangeLessThan(usize, 1, 40);
        for (0..steps) |idx| {
            var word_buf: [6]u8 = undefined;
            switch (rng.uintLessThan(u8, 9)) {
                0 => try runKeys(&doc, &helix, keys[rng.uintLessThan(usize, keys.len)]),
                1 => {
                    const old = stale.text(gpa);
                    defer gpa.free(old);
                    const new = try std.mem.concat(gpa, u8, &.{ old, "\n", randomWord(rng, &word_buf) });
                    defer gpa.free(new);
                    _ = doc.applyExternalTextDiff(&stale, new);
                },
                2 => {
                    const old = stale.text(gpa);
                    defer gpa.free(old);
                    const rest = if (std.mem.indexOfScalar(u8, old, '\n')) |p| old[p..] else "";
                    const new = try std.mem.concat(gpa, u8, &.{ randomWord(rng, &word_buf), rest });
                    defer gpa.free(new);
                    _ = doc.applyExternalTextDiff(&stale, new);
                },
                3 => {
                    const disk = doc.diskText(gpa);
                    defer gpa.free(disk);
                    const head = if (std.mem.lastIndexOfScalar(u8, disk, '\n')) |p| disk[0 .. p + 1] else "";
                    const new = try std.mem.concat(gpa, u8, &.{ head, randomWord(rng, &word_buf) });
                    defer gpa.free(new);
                    _ = doc.applyExternalDiskWrite(new);
                },
                4 => {
                    if (helix.mode() == .insert) try runKeys(&doc, &helix, "<esc>");
                    doc.resetDiskSnapshotToBuffer();
                    try t.expect(!doc.isDirty());
                },
                5 => {
                    if (helix.mode() == .insert) try runKeys(&doc, &helix, "<esc>");
                    _ = doc.undoActor(.human);
                },
                6 => _ = doc.redoActor(.human),
                7 => _ = doc.undoActor(.external),
                else => _ = doc.redoActor(.external),
            }
            if (idx % 5 == 0) {
                stale.deinit(gpa);
                stale = doc.snapshot().clone(gpa);
            }

            // Every external operation applies at once: none waits on a version it lacks.
            try t.expect(!doc.hasDeferredOps());
            const text = doc.text(gpa);
            defer gpa.free(text);
            var sel = doc.selections();
            defer sel.deinit(gpa);
            try t.expect(sel.len() > 0);
            try t.expect(sel.primary_index < sel.len());
            var prev_to: usize = 0;
            for (sel.items(), 0..) |r, i| {
                try t.expect(r.from() <= r.to());
                try t.expect(r.to() <= text.len);
                try t.expect(isCharBoundary(text, r.from()));
                try t.expect(isCharBoundary(text, r.to()));
                if (i > 0) try t.expect(r.from() >= prev_to);
                prev_to = r.to();
            }
        }
    }
}

fn isCharBoundary(s: []const u8, i: usize) bool {
    return i == s.len or (i < s.len and s[i] & 0xC0 != 0x80);
}

test "replace keeps line endings and counts graphemes" {
    const gpa = t.allocator;
    const cases = [_][3][]const u8{
        .{ "ab\ncd\n", "%rz", "zz\nzz\n" },
        // A block cursor on a blank line: replacing the newline itself changes nothing.
        .{ "a\n\nb", "jrz", "a\n\nb" },
        // One grapheme becomes one replacement character.
        .{ "a\u{0301}b", "rx", "xb" },
        .{ "👨\u{200D}👩\u{200D}👧!", "rx", "x!" },
    };
    for (cases) |c| {
        var doc: Document = .init(gpa, c[0]);
        defer doc.deinit();
        var helix: Dialect = .init(.helix);
        try runKeys(&doc, &helix, c[1]);
        try expectText(&doc, c[2]);
    }
}

test "repeated x extends the line selection" {
    const gpa = t.allocator;
    {
        var doc: Document = .init(gpa, "one\ntwo\nthree\nfour\n");
        defer doc.deinit();
        var helix: Dialect = .init(.helix);
        try runKeys(&doc, &helix, "x");
        try expectRanges(&doc, &.{.{ 0, 4 }});
        try runKeys(&doc, &helix, "x");
        try expectRanges(&doc, &.{.{ 0, 8 }});
        try runKeys(&doc, &helix, "d");
        try expectText(&doc, "three\nfour\n");
    }
    {
        // A count on an already linewise selection extends by that many lines.
        var doc: Document = .init(gpa, "one\ntwo\nthree\nfour\n");
        defer doc.deinit();
        var helix: Dialect = .init(.helix);
        try runKeys(&doc, &helix, "x2xd");
        try expectText(&doc, "four\n");
    }
    {
        // Extending past the last line clamps to the end of the document.
        var doc: Document = .init(gpa, "a\nb");
        defer doc.deinit();
        doc.execute(.{ .select = .{ .select_line = .{ .count = 0 } } });
        doc.execute(.{ .select = .{ .select_line = .{ .count = std.math.maxInt(u32) } } });
        try expectRanges(&doc, &.{.{ 0, 3 }});
    }
}

test "vertical motion keeps the display column across multibyte lines" {
    var doc: Document = .init(t.allocator, "abcde\nあいう\nxyz12\n");
    defer doc.deinit();
    var helix: Dialect = .init(.helix);
    try runKeys(&doc, &helix, "llj");
    try expectPrimary(&doc, "い");
    try runKeys(&doc, &helix, "j");
    try expectPrimary(&doc, "z");
    try runKeys(&doc, &helix, "gglllj");
    try expectPrimary(&doc, "い");
    try runKeys(&doc, &helix, "j");
    try expectPrimary(&doc, "1");
}

test "consecutive external disk writes keep human edits" {
    var doc: Document = .init(t.allocator, "one\ntwo\nthree\nfour\n");
    defer doc.deinit();
    var helix: Dialect = .init(.helix);
    try t.expect(!doc.isDirty());

    try runKeys(&doc, &helix, "3jA // local<esc>");
    try t.expect(doc.isDirty());

    try t.expect(doc.applyExternalDiskWrite("ONE\ntwo\nthree\nfour\n") != null);
    try t.expect(doc.applyExternalDiskWrite("ONE\nTWO\nthree\nfour\n") != null);
    try expectText(&doc, "ONE\nTWO\nthree\nfour // local\n");
    try expectDiskText(&doc, "ONE\nTWO\nthree\nfour\n");
    try t.expect(doc.isDirty());

    try t.expect(doc.undoActor(.external));
    try expectText(&doc, "ONE\ntwo\nthree\nfour // local\n");
    try t.expect(doc.undoActor(.external));
    try expectText(&doc, "one\ntwo\nthree\nfour // local\n");
}

test "repeated copy selection keeps adding cursors" {
    const gpa = t.allocator;
    {
        var doc: Document = .init(gpa, "a\nb\nc\nd\n");
        defer doc.deinit();
        var helix: Dialect = .init(.helix);
        try runKeys(&doc, &helix, "CC");
        try expectRanges(&doc, &.{ .{ 0, 1 }, .{ 2, 3 }, .{ 4, 5 } });
        var set = doc.selections();
        defer set.deinit(gpa);
        try t.expectEqual(2, set.primary_index);
    }
    {
        // Lines too short for the column are skipped, not clamped.
        var doc: Document = .init(gpa, "abc\nx\nxyz\n");
        defer doc.deinit();
        var helix: Dialect = .init(.helix);
        try runKeys(&doc, &helix, "llC");
        try expectRanges(&doc, &.{ .{ 2, 3 }, .{ 8, 9 } });
    }
}

test "delete counts larger than the gap between cursors merge" {
    const gpa = t.allocator;
    {
        var doc: Document = .init(gpa, "ab\ncd\nef");
        defer doc.deinit();
        var helix: Dialect = .init(.helix);
        try runKeys(&doc, &helix, "CCA");
        try t.expectEqual(3, selectionCount(&doc));
        doc.execute(.{ .edit = .{ .delete_backward = .{ .count = 4 } } });
        try expectText(&doc, "");
        try expectRanges(&doc, &.{.{ 0, 0 }});
    }
    {
        // Cursors at 0, 3, 6 delete 0..4, 3..7, 6..8: one merged deletion of everything.
        var doc: Document = .init(gpa, "ab\ncd\nef");
        defer doc.deinit();
        var helix: Dialect = .init(.helix);
        try runKeys(&doc, &helix, "CCi");
        doc.execute(.{ .edit = .{ .delete_forward = .{ .count = 4 } } });
        try expectText(&doc, "");
        try expectRanges(&doc, &.{.{ 0, 0 }});
    }
}

test "external edits reject invalid ranges" {
    const gpa = t.allocator;
    var doc: Document = .init(gpa, "héllo world");
    defer doc.deinit();
    var base = doc.snapshot().clone(gpa);
    defer base.deinit(gpa);
    try t.expectError(error.Overlap, doc.applyExternalEdits(&base, &.{ .{ .start = 0, .end = 5, .text = "A" }, .{ .start = 3, .end = 8, .text = "B" } }));
    try t.expectError(error.PastEnd, doc.applyExternalEdits(&base, &.{.{ .start = 3, .end = 99, .text = "A" }}));
    try t.expectError(error.SplitsChar, doc.applyExternalEdits(&base, &.{.{ .start = 2, .end = 3, .text = "A" }}));
    try t.expectError(error.ReversedRange, doc.applyExternalEdits(&base, &.{.{ .start = 3, .end = 2, .text = "A" }}));
    try expectText(&doc, "héllo world");
    try t.expectEqual(0, doc.externalUndoDepth());

    try t.expect((try doc.applyExternalEdits(&base, &.{ .{ .start = 7, .end = 12, .text = "there" }, .{ .start = 0, .end = 6, .text = "hi" } })) != null);
    try expectText(&doc, "hi there");
    try t.expectEqual(null, try doc.applyExternalEdits(&base, &.{.{ .start = 0, .end = 0, .text = "" }}));
}

test "pending states ignore ctrl and alt chords" {
    const gpa = t.allocator;
    var doc: Document = .init(gpa, "abc");
    defer doc.deinit();
    var helix: Dialect = .init(.helix);
    for ([_][]const u8{ "f<C-c>", "r<A-x>", "\"<C-a>", "mi<C-w>" }) |keys| {
        const events = try input.parseKeyNotation(gpa, keys);
        defer gpa.free(events);
        var cmds: std.ArrayList(Command) = .empty;
        defer cmds.deinit(gpa);
        for (events) |ev| helix.onKey(gpa, ev, &cmds);
        try t.expectEqual(0, cmds.items.len);
    }
    // The register prefix was aborted, so a plain yank still targets `"`.
    try runKeys(&doc, &helix, "y");
    const vals = doc.registerValues('"').?;
    try t.expectEqual(1, vals.len);
    try t.expectEqualStrings("a", vals[0]);
}

test "human undo skips external disk writes" {
    var doc: Document = .init(t.allocator, "one\ntwo\n");
    defer doc.deinit();
    var helix: Dialect = .init(.helix);
    try runKeys(&doc, &helix, "jA // mine<esc>");
    try t.expect(doc.applyExternalDiskWrite("ONE\ntwo\n") != null);
    try expectText(&doc, "ONE\ntwo // mine\n");

    try t.expect(doc.undoActor(.human));
    try expectText(&doc, "ONE\ntwo\n");
    try t.expect(!doc.undoActor(.human));
    try expectText(&doc, "ONE\ntwo\n");
    try t.expect(doc.redoActor(.human));
    try expectText(&doc, "ONE\ntwo // mine\n");
}

test "a disk write after an external undo applies at once" {
    var doc: Document = .init(t.allocator, "a\nb\n");
    defer doc.deinit();
    try t.expect(doc.applyExternalDiskWrite("A\nb\n") != null);
    try t.expect(doc.undoActor(.external));
    try expectText(&doc, "a\nb\n");

    // The agent writes again on top of what it last wrote; its undone line stays undone.
    try t.expect(doc.applyExternalDiskWrite("A\nB\n") != null);
    try t.expect(!doc.hasDeferredOps());
    try expectText(&doc, "a\nB\n");
    try expectDiskText(&doc, "A\nB\n");
}

test "a disk write merges a line diff that slid its edits" {
    // The line diff slides `a\n` deletions past an equal blank line, which leaves the
    // insertion after it claiming a position inside them; the write must still merge in order.
    for ([_][2][]const u8{
        .{ "a\na\n\n", "\n\n\n" },
        .{ "x\na\na\n\ny\n", "x\n\n\n\ny\n\na" },
    }) |texts| {
        var doc: Document = .init(t.allocator, "");
        defer doc.deinit();
        try t.expect(doc.applyExternalDiskWrite(texts[0]) != null);
        try t.expect(doc.applyExternalDiskWrite(texts[1]) != null);
        try expectText(&doc, texts[1]);
        try expectDiskText(&doc, texts[1]);
        try t.expect(!doc.hasDeferredOps());
    }
}

test "outside edits do not shift later disk writes" {
    const gpa = t.allocator;
    {
        // An outside edit reaches the buffer but not the disk branch; the disk writes after
        // it must still delete what they deleted on disk.
        var doc: Document = .init(gpa, "ab\nc");
        defer doc.deinit();
        var base = doc.snapshot().clone(gpa);
        defer base.deinit(gpa);
        _ = try doc.applyExternalEdits(&base, &.{.{ .start = 0, .end = 0, .text = "xyz\n" }});
        try t.expect(doc.applyExternalDiskWrite("c") != null);
        try expectText(&doc, "xyz\nc");
        try t.expect(doc.applyExternalDiskWrite("") != null);
        try expectText(&doc, "xyz\n");
        try expectDiskText(&doc, "");
    }
    {
        // Placed off by the outside insertion, the second write used to split a character.
        var doc: Document = .init(gpa, "ab\n ");
        defer doc.deinit();
        var base = doc.snapshot().clone(gpa);
        defer base.deinit(gpa);
        _ = doc.applyExternalTextDiff(&base, "日本\nab\n ");
        try t.expect(doc.applyExternalDiskWrite(" ") != null);
        try t.expect(doc.applyExternalDiskWrite("") != null);
        try expectText(&doc, "日本\n");
        try t.expect(!doc.hasDeferredOps());
    }
}

test "an edit after an undo drops the undone transactions' selections" {
    var doc: Document = .init(t.allocator, "one\n");
    defer doc.deinit();
    var helix: Dialect = .init(.helix);
    try runKeys(&doc, &helix, "A two<esc>A three<esc>");
    try t.expectEqual(2, doc.human_undo_selections.count());
    try t.expect(doc.undoActor(.human));
    // Undone, the transaction can still be redone: its selections stay.
    try t.expectEqual(2, doc.human_undo_selections.count());
    try runKeys(&doc, &helix, "A four<esc>");
    try expectText(&doc, "one two four\n");
    try t.expect(!doc.redoActor(.human));
    try t.expectEqual(2, doc.human_undo_selections.count());
}

test "a linewise paste gives each cursor its own value" {
    var doc: Document = .init(t.allocator, "a\nb\nc\n");
    defer doc.deinit();
    var helix: Dialect = .init(.helix);
    try runKeys(&doc, &helix, "C");
    try t.expectEqual(2, selectionCount(&doc));
    doc.executeAll(&.{
        .{ .edit = .{ .yank_linewise = .{ .register = 'a' } } },
        .{ .edit = .{ .paste = .{ .direction = .forward, .register = 'a', .count = 1 } } },
    });
    try expectText(&doc, "a\na\nb\nb\nc\n");
}

test "auto-indent: Enter keeps the indentation and opens bracket pairs" {
    var doc: Document = .init(t.allocator, "    foo(\n");
    defer doc.deinit();
    doc.setAutoIndent(true);
    var helix: Dialect = .init(.helix);
    // After an opening bracket: one unit more.
    try runKeys(&doc, &helix, "A<ret>bar<esc>");
    try expectText(&doc, "    foo(\n        bar\n");
    // A plain line keeps its indentation.
    try runKeys(&doc, &helix, "A<ret>baz<esc>");
    try expectText(&doc, "    foo(\n        bar\n        baz\n");
    // A closing bracket on a blank line takes one unit back.
    try runKeys(&doc, &helix, "A<ret>)<esc>");
    try expectText(&doc, "    foo(\n        bar\n        baz\n    )\n");
}

test "auto-indent: Enter between a bracket pair" {
    var doc: Document = .init(t.allocator, "  if x {}");
    defer doc.deinit();
    doc.setAutoIndent(true);
    doc.setTabConfig(2, true);
    var helix: Dialect = .init(.helix);
    try runKeys(&doc, &helix, "f}i<ret>y<esc>");
    try expectText(&doc, "  if x {\n    y\n  }");
}

test "auto-indent: o and O" {
    var doc: Document = .init(t.allocator, "\tfn f() {\n\t}\n");
    defer doc.deinit();
    doc.setAutoIndent(true);
    doc.setTabConfig(4, false);
    var helix: Dialect = .init(.helix);
    try runKeys(&doc, &helix, "ob<esc>");
    try expectText(&doc, "\tfn f() {\n\t\tb\n\t}\n");
    try runKeys(&doc, &helix, "Oa<esc>");
    try expectText(&doc, "\tfn f() {\n\t\ta\n\t\tb\n\t}\n");
    // The last line, which has no line break after it.
    var vim_doc: Document = .init(t.allocator, "  x");
    defer vim_doc.deinit();
    vim_doc.setAutoIndent(true);
    var vim: Dialect = .init(.vim);
    defer vim.deinit(t.allocator);
    try runKeys(&vim_doc, &vim, "oy<esc>");
    try expectText(&vim_doc, "  x\n  y");
}

test "auto-indent off inserts a bare line break" {
    var doc: Document = .init(t.allocator, "    foo(");
    defer doc.deinit();
    var helix: Dialect = .init(.helix);
    try runKeys(&doc, &helix, "A<ret>)<esc>");
    try expectText(&doc, "    foo(\n)");
}

/// Types `keys` into `initial` with Helix and auto pairs on, and checks the result.
fn expectAutoPairs(initial: []const u8, keys: []const u8, want: []const u8) !void {
    var doc: Document = .init(t.allocator, initial);
    defer doc.deinit();
    doc.setAutoPairs(true);
    var helix: Dialect = .init(.helix);
    try runKeys(&doc, &helix, keys);
    try expectText(&doc, want);
}

test "auto-pairs are off by default" {
    var doc: Document = .init(t.allocator, "");
    defer doc.deinit();
    var helix: Dialect = .init(.helix);
    try runKeys(&doc, &helix, "i(<esc>");
    try expectText(&doc, "(");
    try runKeys(&doc, &helix, "u");
    try expectText(&doc, "");
    try runKeys(&doc, &helix, "i(<bs><esc>");
    try expectText(&doc, "");

    var doc2: Document = .init(t.allocator, "()");
    defer doc2.deinit();
    var helix2: Dialect = .init(.helix);
    try runKeys(&doc2, &helix2, "li)<esc>");
    try expectText(&doc2, "())");
}

test "auto-pairs insert brackets and keep the cursor inside" {
    try expectAutoPairs("", "i(<esc>", "()");
    try expectAutoPairs("", "i[<esc>", "[]");
    try expectAutoPairs("", "i{<esc>", "{}");
    try expectAutoPairs("", "i(a<esc>", "(a)");
    // Before whitespace and closing brackets, but not before a word.
    try expectAutoPairs(" ", "i(<esc>", "() ");
    try expectAutoPairs(")", "i(<esc>", "())");
    try expectAutoPairs("a", "i(<esc>", "(a");
    try expectAutoPairs("a", "A(<esc>", "a()");
    try expectAutoPairs("a\n", "A(<esc>", "a()\n");
}

test "auto-pairs quotes pair only outside words" {
    try expectAutoPairs("", "i\"<esc>", "\"\"");
    try expectAutoPairs("", "i'<esc>", "''");
    try expectAutoPairs("", "i`<esc>", "``");
    try expectAutoPairs("", "i\"a<esc>", "\"a\"");
    try expectAutoPairs(" ", "i\"<esc>", "\"\" ");
    try expectAutoPairs("a", "i\"<esc>", "\"a");
    try expectAutoPairs("don", "A't<esc>", "don't");
    // A quote before the same quote steps over it.
    try expectAutoPairs("\"\"", "li\"x<esc>", "\"\"x");
    try expectAutoPairs("''", "li'x<esc>", "''x");
    try expectAutoPairs("``", "li`x<esc>", "``x");
}

test "auto-pairs step over closing brackets" {
    try expectAutoPairs("()", "li)x<esc>", "()x");
    try expectAutoPairs("[]", "li]x<esc>", "[]x");
    try expectAutoPairs("{}", "li}x<esc>", "{}x");
    // A different closer is inserted as typed.
    try expectAutoPairs("()", "li]<esc>", "(])");
}

test "auto-pairs Backspace deletes an empty pair" {
    try expectAutoPairs("", "i(<bs><esc>", "");
    try expectAutoPairs("", "i[<bs><esc>", "");
    try expectAutoPairs("", "i{<bs><esc>", "");
    try expectAutoPairs("", "i\"<bs><esc>", "");
    try expectAutoPairs("", "i'<bs><esc>", "");
    try expectAutoPairs("", "i`<bs><esc>", "");
    // Only at the exact middle of a matching pair.
    try expectAutoPairs("()", "A<bs><esc>", "(");
    try expectAutoPairs("(]", "li<bs><esc>", "]");
}

test "auto-pairs compose with auto-indent" {
    var doc: Document = .init(t.allocator, "");
    defer doc.deinit();
    doc.setAutoPairs(true);
    doc.setAutoIndent(true);
    doc.setTabConfig(2, true);
    var helix: Dialect = .init(.helix);
    try runKeys(&doc, &helix, "i{<ret>y<esc>");
    try expectText(&doc, "{\n  y\n}");

    var doc2: Document = .init(t.allocator, "    foo(");
    defer doc2.deinit();
    doc2.setAutoPairs(true);
    doc2.setAutoIndent(true);
    var helix2: Dialect = .init(.helix);
    try runKeys(&doc2, &helix2, "A<ret>)<esc>");
    try expectText(&doc2, "    foo(\n    )");
}

test "auto-pairs insert a pair as one undo step" {
    var doc: Document = .init(t.allocator, "foo");
    defer doc.deinit();
    doc.setAutoPairs(true);
    var helix: Dialect = .init(.helix);
    try runKeys(&doc, &helix, "A(<esc>");
    try expectText(&doc, "foo()");
    try runKeys(&doc, &helix, "u");
    try expectText(&doc, "foo");

    var doc2: Document = .init(t.allocator, "");
    defer doc2.deinit();
    doc2.setAutoPairs(true);
    doc2.executeAll(&.{
        .{ .set_mode = .insert },
        .{ .edit = .{ .insert_char = '(' } },
    });
    try expectText(&doc2, "()");
    try t.expect(doc2.undoActor(.human));
    try expectText(&doc2, "");
}

test "auto-pairs apply to every cursor" {
    try expectAutoPairs("foo\nbar\nbaz", "%<A-s>A(<esc>", "foo()\nbar()\nbaz()");
    try expectAutoPairs("foo\nbar\nbaz", "%<A-s>A(x<esc>", "foo(x)\nbar(x)\nbaz(x)");
    // One cursor pairs before a space while another inserts plainly before a word.
    try expectAutoPairs(" a\na", "%<A-s>i(<esc>", "() a\n(a");
}

test "auto-pairs leave a non-empty selection to the plain insert" {
    const gpa = t.allocator;
    var doc: Document = .init(gpa, "abc");
    defer doc.deinit();
    doc.setAutoPairs(true);
    var ctx = doc.newViewContext();
    defer ctx.deinit(gpa);
    var regs: document.RegisterBank = .{};
    defer regs.deinit(gpa);
    doc.executeAllFor(&ctx, &regs, &.{
        .{ .select = .select_all },
        .{ .set_mode = .insert },
        .{ .edit = .{ .insert_char = '(' } },
    });
    const got = doc.text(gpa);
    defer gpa.free(got);
    try t.expectEqualStrings("(", got);
}

test "gj and gk move by the rows the view wraps lines into, keeping the column" {
    var doc: Document = .init(t.allocator, "abcdefghij\nxy");
    defer doc.deinit();
    var vim: Dialect = .init(.vim);
    defer vim.deinit(t.allocator);
    // Without the view's wrapping, they move by lines as `j` and `k` do.
    try runKeys(&doc, &vim, "lgj");
    try expectRanges(&doc, &.{.{ 12, 13 }});
    try runKeys(&doc, &vim, "gk");
    try expectRanges(&doc, &.{.{ 1, 2 }});

    // Rows `abcd`, `efgh` and `ij`, then `xy`.
    doc.visual_wrap = .{ .width = 4, .tab_size = 4 };
    try runKeys(&doc, &vim, "gj");
    try expectRanges(&doc, &.{.{ 5, 6 }});
    try runKeys(&doc, &vim, "gj");
    try expectRanges(&doc, &.{.{ 9, 10 }});
    try runKeys(&doc, &vim, "gj");
    try expectRanges(&doc, &.{.{ 12, 13 }});
    try runKeys(&doc, &vim, "gj");
    try expectRanges(&doc, &.{.{ 12, 13 }});
    try runKeys(&doc, &vim, "3gk");
    try expectRanges(&doc, &.{.{ 1, 2 }});
    // A shorter row takes its last character.
    try runKeys(&doc, &vim, "2lgj");
    try expectRanges(&doc, &.{.{ 7, 8 }});
    try runKeys(&doc, &vim, "gj");
    try expectRanges(&doc, &.{.{ 9, 10 }});
    try runKeys(&doc, &vim, "gk");
    try expectRanges(&doc, &.{.{ 7, 8 }});
}

test "gj and gk keep the column j and k keep, and the other way round" {
    // Rows `abcd`, `efgh`, `ijkl`, then `1234`, `5678`, `90AB`.
    var doc: Document = .init(t.allocator, "abcdefghijkl\n1234567890AB");
    defer doc.deinit();
    doc.visual_wrap = .{ .width = 4, .tab_size = 4 };
    var vim: Dialect = .init(.vim);
    defer vim.deinit(t.allocator);
    // From `c`, `gj` reaches `g` at line column 6, which `j` keeps: `7`.
    try runKeys(&doc, &vim, "2lgj");
    try expectRanges(&doc, &.{.{ 6, 7 }});
    try runKeys(&doc, &vim, "j");
    try expectRanges(&doc, &.{.{ 19, 20 }});
    // `j` leaves line column 6, column 2 of `7`'s row, which `gj` keeps: `A`; `k` keeps 10.
    try runKeys(&doc, &vim, "gj");
    try expectRanges(&doc, &.{.{ 23, 24 }});
    try runKeys(&doc, &vim, "k");
    try expectRanges(&doc, &.{.{ 10, 11 }});
}

test "gj and gk keep the column across a tab expanded after the wrap indicator" {
    // Rows `abcdefgh`, then `↪ ` and the tab in 2 columns (to the stop at 4), `XYZ`; on the
    // line, the tab takes columns 8..12 and `X` is at 12. Then `01234567`, `↪ 89AB`, `↪ CDEF`.
    var doc: Document = .init(t.allocator, "abcdefgh\tXYZ\n0123456789ABCDEF");
    defer doc.deinit();
    doc.visual_wrap = .{ .width = 8, .tab_size = 4, .indent = 2 };
    var vim: Dialect = .init(.vim);
    defer vim.deinit(t.allocator);
    // `X`, on column 4 of its row, then column 4 of the next row: `4`.
    try runKeys(&doc, &vim, "j12lk");
    try expectRanges(&doc, &.{.{ 9, 10 }});
    try runKeys(&doc, &vim, "gj");
    try expectRanges(&doc, &.{.{ 17, 18 }});
    try runKeys(&doc, &vim, "gg0");
    // From `e`, `gj` reaches `X`, whose line column 12 `j` keeps: `C`.
    try runKeys(&doc, &vim, "j4lk");
    try expectRanges(&doc, &.{.{ 4, 5 }});
    try runKeys(&doc, &vim, "gj");
    try expectRanges(&doc, &.{.{ 9, 10 }});
    try runKeys(&doc, &vim, "j");
    try expectRanges(&doc, &.{.{ 25, 26 }});
}

test "gj steps over the empty row of a line that fills its last row" {
    var doc: Document = .init(t.allocator, "abcd\nx");
    defer doc.deinit();
    doc.visual_wrap = .{ .width = 4, .tab_size = 4 };
    var vim: Dialect = .init(.vim);
    defer vim.deinit(t.allocator);
    try runKeys(&doc, &vim, "gj");
    try expectRanges(&doc, &.{.{ 5, 6 }});
    try runKeys(&doc, &vim, "gk");
    try expectRanges(&doc, &.{.{ 0, 1 }});
}

test "visual gj extends the selection by rows" {
    var doc: Document = .init(t.allocator, "abcdefgh");
    defer doc.deinit();
    doc.visual_wrap = .{ .width = 4, .tab_size = 4 };
    var vim: Dialect = .init(.vim);
    defer vim.deinit(t.allocator);
    try runKeys(&doc, &vim, "vgj");
    try expectPrimary(&doc, "abcde");
}

fn expectKeys(kind: command.DialectKind, before: []const u8, keys: []const u8, after: []const u8) !void {
    errdefer std.debug.print("{t} {s}\n", .{ kind, keys });
    var doc = Document.init(t.allocator, before);
    defer doc.deinit();
    var dialect: Dialect = .init(kind);
    defer dialect.deinit(t.allocator);
    if (kind == .emacs) doc.executeAll(&.{ .{ .set_mode = .insert }, .{ .select = .place_point_at_start } });
    try runKeys(&doc, &dialect, keys);
    try expectText(&doc, after);
}

test "kakoune keys select, extend and edit" {
    const cases = [_][3][]const u8{
        .{ "one two three", "wd", "two three" },
        .{ "one two three", "wWd", "three" },
        .{ "a.b c d", "<A-w>d", "c d" },
        .{ "abcdef", "LLd", "def" },
        .{ "abcdef", "fcd", "def" },
        .{ "abcdef", "tcd", "cdef" },
        .{ "a,b,c", "f,F,d", "c" },
        .{ "abcdef", "gl<A-f>cd", "ab" },
        .{ "abcdef", "lll<A-h>d", "ef" },
        .{ "abcdef", "ll<A-l>d", "ab" },
        .{ "a\nb\nc", "xd", "b\nc" },
        .{ "a\nb\nc", "Jxd", "c" },
        .{ "a\nb\nc", "3gd", "a\nb\n" },
        .{ "a\nb\nc", "gjd", "a\nb\n" },
        .{ "f(a, b)", "ll<A-i>bd", "f()" },
        .{ "f(a, b)", "ll<A-a>bd", "f" },
        .{ "f(a, b)", "lmd", "f" },
        .{ "a.b c", "<A-i><A-w>d", " c" },
        .{ "ab", "ryiX<esc>", "Xyb" },
        .{ "ab", "ylR", "aa" },
        .{ "Ab", "%<A-`>", "aB" },
        .{ "Ab", "%~", "AB" },
        .{ "a\nb", "<A-j>", "a b" },
        .{ "a\nb", "Cd", "\n" },
        .{ "abc", "cxy<esc>u", "abc" },
        .{ "a\n\nb\n", "jaX<esc>", "a\nX\nb\n" },
        .{ "a\n\nb\n", "jAX<esc>", "a\nX\nb\n" },
        .{ "a\nb\n", "xaX<esc>", "a\nXb\n" },
        .{ "abc", "cxy<esc>uU", "xybc" },
    };
    for (cases) |c| try expectKeys(.kakoune, c[0], c[1], c[2]);
}

test "emacs keys move, kill and yank around the point" {
    const cases = [_][3][]const u8{
        .{ "one two", "<A-f>X", "oneX two" },
        .{ "one two", "<C-e><A-b>X", "one Xtwo" },
        .{ "abc\nde", "<C-e><C-n><C-n>X", "abc\ndeX" },
        .{ "abc\nde\nfgh", "<C-e><C-n><C-n>X", "abc\nde\nfghX" },
        .{ "  ab", "<C-e><A-m>X", "  Xab" },
        .{ "ab\ncd", "<A-gt>X<A-lt>Y", "Yab\ncdX" },
        // The region ends before the point.
        .{ "ab\ncd\nef", "<C-space><C-n><C-w>", "cd\nef" },
        .{ "abcd", "<C-f><C-f><C-space><C-b><C-w>", "acd" },
        .{ "abcd", "<C-space><C-f><C-f><C-x><C-x>X", "Xabcd" },
        // Typing leaves the region's text alone, and an edit ends the region.
        .{ "abcd", "<C-space><C-f>X<C-f><C-w>", "aXbcd" },
        .{ "abcd", "<C-space><C-f><C-g><C-f><C-w>", "abcd" },
        .{ "ab cd", "<C-space><A-f><A-w><C-e><C-y>", "ab cdab" },
        .{ "abc", "<C-x>h<C-w>", "" },
        .{ "ab\ncd", "<C-f><C-k>", "a\ncd" },
        // Kills in a row are yanked back as one, in the order of the text.
        .{ "ab\ncd", "<C-k><C-k><C-e><C-y>", "cdab\n" },
        .{ "a b c", "<C-e><A-bs><A-bs><C-a><C-y>", "b ca " },
        .{ "a b", "<C-k><C-y><C-y>", "a ba b" },
        .{ "a b", "<A-d><C-f><A-d><C-y>", " b" },
        // A kill that deletes nothing starts over: what was copied before is not added to.
        .{ "ab cd", "<C-space><A-f><A-w><C-a><C-w><C-k><C-y>", "ab cd" },
        .{ "ab cd", "<C-space><A-f><A-w><C-e><C-k><A-bs><C-y>", "ab cd" },
        .{ "abc", "<C-d><right><bs>", "c" },
        .{ "ab", "<C-f><C-o>X", "aX\nb" },
        .{ "ab cd", "<A-u><A-l>", "AB cd" },
        // A run of typing is one undo step, apart from what follows it.
        .{ "x", "abc<C-/>", "x" },
        .{ "x", "abc<C-d><C-/>", "abcx" },
        .{ "x", "abc<C-/><A-_>", "abcx" },
        .{ "ab", "<C-k><C-/>X", "Xab" },
    };
    for (cases) |c| try expectKeys(.emacs, c[0], c[1], c[2]);
}

test "appending on an empty line stays on it, in every modal dialect" {
    for ([_]command.DialectKind{ .helix, .vim, .kakoune }) |kind| {
        try expectKeys(kind, "a\n\nb\n", "jaX<esc>", "a\nX\nb\n");
        try expectKeys(kind, "a\n\nb\n", "jAX<esc>", "a\nX\nb\n");
        try expectKeys(kind, "\n", "aX<esc>", "X\n");
        try expectKeys(kind, "ab", "aX<esc>", "aXb");
    }
}

test "emacs yanks a line break past it" {
    try expectKeys(.emacs, "a\nb", "<C-e><C-k><C-y>X", "a\nXb");
}
