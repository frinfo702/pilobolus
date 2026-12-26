//! Hover text as the popup shows it: the language server's markdown without its markup, and
//! the code blocks in it highlighted.
//!
//! - A fenced block (```` ``` ```` or `~~~`) loses its fences; its lines are highlighted in
//!   the fence's language, or in the document's when the fence names none.
//! - Outside blocks, `**`, inline code's backticks, backslash escapes, heading marks and a
//!   link's target are dropped, and a rule (`---`) becomes a blank line.
//! - Runs of blank prose lines become one. A code block's lines stay as they are, blank ones
//!   included, except that no blank line is left at either end of the popup.

const std = @import("std");
const Allocator = std.mem.Allocator;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const Rope = @import("../rope/rope.zig").Rope;
const view = @import("../protocol/view.zig");
const syntax = @import("../core/syntax/syntax.zig");
const chars = @import("../unicode/chars.zig");

/// The popup's lines and their spans, owned by `gpa` (as `NavState.freePopup` frees them).
pub const Rendered = struct {
    lines: []const []const u8,
    /// Parallel to `lines`, or empty when nothing is highlighted.
    spans: []const []const view.SemanticSpan,
};

/// Renders markdown `lines`; `fallback` is the language of a fence that names none.
pub fn render(gpa: Allocator, lines: []const []const u8, fallback: ?syntax.LanguageId, options: syntax.SyntaxOptions) Rendered {
    var out_lines: std.ArrayList([]const u8) = .empty;
    var out_spans: std.ArrayList([]const view.SemanticSpan) = .empty;
    var any_span = false;
    var i: usize = 0;
    while (i < lines.len) {
        const line = lines[i];
        if (fence(line)) |f| {
            // The block runs to the closing fence, or to the end when there is none.
            var end = i + 1;
            while (end < lines.len and !closes(lines[end], f.marker)) end += 1;
            const code = lines[i + 1 .. end];
            const lang = if (f.info.len == 0) fallback else syntax.LanguageId.fromName(f.info);
            const spans = highlight(gpa, code, lang, options);
            for (code, 0..) |c, k| {
                out_lines.append(gpa, gpa.dupe(u8, std.mem.trimEnd(u8, c, " \t\r")) catch oom()) catch oom();
                const s: []const view.SemanticSpan = if (spans) |sp| clip(gpa, sp[k], out_lines.getLast().len) else &.{};
                if (s.len > 0) any_span = true;
                out_spans.append(gpa, s) catch oom();
            }
            if (spans) |sp| syntax.freeLines(gpa, sp);
            i = @min(end + 1, lines.len);
            continue;
        }
        const text = prose(gpa, line);
        const blank = text.len == 0;
        const last_blank = out_lines.items.len == 0 or out_lines.getLast().len == 0;
        if (blank and last_blank) {
            gpa.free(text);
        } else {
            out_lines.append(gpa, text) catch oom();
            out_spans.append(gpa, &.{}) catch oom();
        }
        i += 1;
    }
    // No blank line at either end: a last blank prose line, or a code block's blank lines
    // at the start or end of the popup.
    while (out_lines.items.len > 0 and out_lines.getLast().len == 0) {
        gpa.free(out_lines.pop().?);
        gpa.free(out_spans.pop().?);
    }
    while (out_lines.items.len > 0 and out_lines.items[0].len == 0) {
        gpa.free(out_lines.orderedRemove(0));
        gpa.free(out_spans.orderedRemove(0));
    }
    if (!any_span) {
        for (out_spans.items) |s| gpa.free(s);
        out_spans.deinit(gpa);
        return .{ .lines = out_lines.toOwnedSlice(gpa) catch oom(), .spans = &.{} };
    }
    return .{ .lines = out_lines.toOwnedSlice(gpa) catch oom(), .spans = out_spans.toOwnedSlice(gpa) catch oom() };
}

const Fence = struct { marker: []const u8, info: []const u8 };

/// An opening fence: up to three spaces, then three or more backticks or tildes, then the
/// language.
fn fence(line: []const u8) ?Fence {
    const t = std.mem.trimStart(u8, line, " ");
    if (line.len - t.len > 3 or t.len < 3) return null;
    const c = t[0];
    if (c != '`' and c != '~') return null;
    var n: usize = 0;
    while (n < t.len and t[n] == c) n += 1;
    if (n < 3) return null;
    const info = chars.trimWhitespace(t[n..]);
    // The first word names the language (`rust,ignore` and `zig {.attr}` too).
    const word_end = std.mem.indexOfAny(u8, info, " \t,{") orelse info.len;
    return .{ .marker = t[0..n], .info = info[0..word_end] };
}

/// Whether `line` closes a block opened with `marker`: as many of its characters or more,
/// and nothing else.
fn closes(line: []const u8, marker: []const u8) bool {
    const t = chars.trimWhitespace(line);
    if (t.len < marker.len) return false;
    for (t) |c| if (c != marker[0]) return false;
    return true;
}

/// The largest code block highlighted. `render` runs under the server's lock, and parsing a
/// document's worth of code there would hold up every client's input.
const max_highlight_bytes = 8 * 1024;

/// Spans for each of `code`'s lines, or null when `lang` is unknown, highlighting is off or
/// the block is too large.
fn highlight(gpa: Allocator, code: []const []const u8, lang: ?syntax.LanguageId, options: syntax.SyntaxOptions) ?[][]view.SemanticSpan {
    const language = lang orelse return null;
    if (code.len == 0 or !options.enabled or !options.highlight) return null;
    const text = std.mem.join(gpa, "\n", code) catch oom();
    defer gpa.free(text);
    if (text.len == 0 or text.len > max_highlight_bytes) return null;
    var rope: Rope = .fromSlice(gpa, text);
    defer rope.deinit(gpa);
    var syn: syntax.DocumentSyntax = .init(options);
    defer syn.deinit(gpa);
    syn.setLanguage(language);
    const job = syn.takeParseJob(gpa, &rope) orelse return null;
    _ = syn.finishParse(job.run(gpa));
    const raw = syn.highlightLines(gpa, &rope, 0, @intCast(code.len));
    if (raw.len == code.len) return raw;
    syntax.freeLines(gpa, raw);
    return null;
}

/// `spans` cut to a line of `len` bytes (its trailing blanks were trimmed), owned by `gpa`.
fn clip(gpa: Allocator, spans: []const view.SemanticSpan, len: usize) []const view.SemanticSpan {
    var kept: std.ArrayList(view.SemanticSpan) = .empty;
    const limit: u32 = @intCast(len);
    for (spans) |s| {
        const end = @min(s.end_byte, limit);
        if (s.start_byte < end) kept.append(gpa, .{ .start_byte = s.start_byte, .end_byte = end, .kind = s.kind }) catch oom();
    }
    return kept.toOwnedSlice(gpa) catch oom();
}

/// A prose line without its markup, owned by `gpa`.
fn prose(gpa: Allocator, line_in: []const u8) []const u8 {
    const line = std.mem.trimEnd(u8, line_in, " \t\r");
    const t = chars.trimWhitespace(line);
    if (isRule(t)) return gpa.dupe(u8, "") catch oom();
    var rest = line;
    // `# Title` keeps its title.
    if (t.len > 0 and t[0] == '#') {
        var n: usize = 0;
        while (n < t.len and t[n] == '#') n += 1;
        if (n <= 6 and (n == t.len or t[n] == ' ')) rest = chars.trimWhitespace(t[n..]);
    }
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < rest.len) {
        const c = rest[i];
        if (c == '\\' and i + 1 < rest.len and isPunct(rest[i + 1])) {
            out.append(gpa, rest[i + 1]) catch oom();
            i += 2;
        } else if (c == '`') {
            // Inline code stays as it is written, without its backticks.
            var n: usize = 0;
            while (i + n < rest.len and rest[i + n] == '`') n += 1;
            const tick = rest[i .. i + n];
            if (std.mem.indexOfPos(u8, rest, i + n, tick)) |close| {
                out.appendSlice(gpa, std.mem.trim(u8, rest[i + n .. close], " ")) catch oom();
                i = close + n;
            } else {
                out.appendSlice(gpa, tick) catch oom();
                i += n;
            }
        } else if (c == '*' and i + 1 < rest.len and rest[i + 1] == '*') {
            i += 2;
        } else if (c == ']' and i + 1 < rest.len and rest[i + 1] == '(') {
            // `[text](target)` keeps its text.
            if (std.mem.indexOfScalarPos(u8, rest, i + 2, ')')) |close| {
                i = close + 1;
            } else {
                out.append(gpa, c) catch oom();
                i += 1;
            }
        } else if (c == '[' and linkText(rest, i)) {
            i += 1;
        } else {
            out.append(gpa, c) catch oom();
            i += 1;
        }
    }
    return out.toOwnedSlice(gpa) catch oom();
}

/// ASCII punctuation, which a backslash escapes in markdown.
fn isPunct(c: u8) bool {
    return std.ascii.isPrint(c) and !std.ascii.isAlphanumeric(c) and c != ' ';
}

/// Whether the `[` at `i` opens a link's text: its `]` is followed by `(`.
fn linkText(s: []const u8, i: usize) bool {
    const close = std.mem.indexOfScalarPos(u8, s, i + 1, ']') orelse return false;
    return close + 1 < s.len and s[close + 1] == '(';
}

/// `---`, `***` or `___`, spaces allowed between.
fn isRule(t: []const u8) bool {
    if (t.len < 3) return false;
    const c = t[0];
    if (c != '-' and c != '*' and c != '_') return false;
    var n: usize = 0;
    for (t) |x| {
        if (x == c) {
            n += 1;
        } else if (x != ' ') return false;
    }
    return n >= 3;
}

pub fn free(gpa: Allocator, r: Rendered) void {
    for (r.lines) |l| gpa.free(l);
    gpa.free(r.lines);
    for (r.spans) |s| gpa.free(s);
    gpa.free(r.spans);
}

const testing = std.testing;

fn expectLines(want: []const []const u8, got: []const []const u8) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
}

test "fences go, and the code in them is highlighted" {
    const gpa = testing.allocator;
    const r = render(gpa, &.{ "```rust", "fn a() {}", "```", "", "---", "", "Says **hi** to `x`." }, null, .{});
    defer free(gpa, r);
    try expectLines(&.{ "fn a() {}", "", "Says hi to x." }, r.lines);
    try testing.expectEqual(@as(usize, 3), r.spans.len);
    try testing.expect(r.spans[0].len > 0);
    try testing.expectEqual(view.SpanKind.keyword, r.spans[0][0].kind);
    try testing.expectEqual(@as(usize, 0), r.spans[2].len);
}

test "a code block keeps its blank lines, but none at the popup's ends" {
    const gpa = testing.allocator;
    const r = render(gpa, &.{ "```zig", "", "const a = 1;", "", "", "const b = 2;", "", "```" }, null, .{});
    defer free(gpa, r);
    try expectLines(&.{ "const a = 1;", "", "", "const b = 2;" }, r.lines);
    // The spans stay with their lines once the ends are dropped.
    try testing.expectEqual(@as(usize, 4), r.spans.len);
    try testing.expectEqual(view.SpanKind.keyword, r.spans[0][0].kind);
    try testing.expectEqual(@as(usize, 0), r.spans[1].len);
    try testing.expectEqual(view.SpanKind.keyword, r.spans[3][0].kind);

    // Between prose, a block's blank ends stay.
    const mid = render(gpa, &.{ "a", "```", "", "x", "", "```", "b" }, null, .{});
    defer free(gpa, mid);
    try expectLines(&.{ "a", "", "x", "", "b" }, mid.lines);
}

test "a large code block is shown without highlighting" {
    const gpa = testing.allocator;
    const stmt = "const a = 1;";
    const line = try gpa.alloc(u8, stmt.len * 1024);
    defer gpa.free(line);
    for (0..1024) |k| @memcpy(line[k * stmt.len ..][0..stmt.len], stmt);
    const r = render(gpa, &.{ "```zig", line, "```" }, null, .{});
    defer free(gpa, r);
    try expectLines(&.{line}, r.lines);
    try testing.expectEqual(@as(usize, 0), r.spans.len);
}

test "a fence without a language takes the document's" {
    const gpa = testing.allocator;
    const r = render(gpa, &.{ "```", "pub fn f() void {}", "```" }, .zig, .{});
    defer free(gpa, r);
    try expectLines(&.{"pub fn f() void {}"}, r.lines);
    try testing.expect(r.spans[0].len > 0);

    const plain = render(gpa, &.{ "```", "x", "```" }, null, .{});
    defer free(gpa, plain);
    try expectLines(&.{"x"}, plain.lines);
    try testing.expectEqual(@as(usize, 0), plain.spans.len);
}

test "prose loses its markup, and blank runs collapse" {
    const gpa = testing.allocator;
    const r = render(gpa, &.{ "", "# Title", "", "", "a\\_b see [docs](https://x.y) `` a`b `` x[i]", "***" }, null, .{});
    defer free(gpa, r);
    try expectLines(&.{ "Title", "", "a_b see docs a`b x[i]" }, r.lines);
}

test "an unclosed fence runs to the end" {
    const gpa = testing.allocator;
    const r = render(gpa, &.{ "~~~~ python extra", "x = 1  ", "~~~" }, null, .{});
    defer free(gpa, r);
    try expectLines(&.{ "x = 1", "~~~" }, r.lines);
}
