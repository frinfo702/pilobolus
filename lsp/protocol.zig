//! The LSP payloads the client builds and reads, apart from the plumbing: document changes,
//! the capabilities exchanged at `initialize`, hover text and symbol kinds. Port of the free
//! functions of `crates/editor_lsp/src/manager.rs`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const text = @import("../text/root.zig");
const rope_mod = @import("../rope/rope.zig");
const chars = @import("../unicode/chars.zig");
const wire = @import("wire.zig");

const BufferSnapshot = text.BufferSnapshot;

pub const Range = struct { start: wire.Position, end: wire.Position };

/// One of `didChange`'s `contentChanges`: an edit of `range`, or the whole text when `range`
/// is null.
pub const Change = struct {
    range: ?Range = null,
    text: []const u8,

    /// Without `range` when it is null: a whole-text change has none, not a null one.
    pub fn jsonStringify(c: Change, w: anytype) !void {
        try w.beginObject();
        if (c.range) |r| {
            try w.objectField("range");
            try w.write(r);
        }
        try w.objectField("text");
        try w.write(c.text);
        try w.endObject();
    }
};

/// Past this many edits, the whole text is sent instead.
const max_edits = 256;

/// The `contentChanges` taking a server from `old` to `new`: each edit, last first, so every
/// range is in the text the server has when it applies it (LSP applies them in order). The
/// whole text when `full`, when `new` is not a later version of `old`, or when there are no
/// edits or too many. Allocated in `arena`.
pub fn contentChanges(arena: Allocator, old: *const BufferSnapshot, new: *const BufferSnapshot, enc: wire.Encoding, full: bool) []const Change {
    const whole = arena.dupe(Change, &.{.{ .text = new.text(arena) }}) catch oom();
    if (full or old.version.changedSince(&new.version)) return whole;
    var edits: std.ArrayList(text.Edit(usize)) = .empty;
    {
        var it = new.editsSince(rope_mod.dim.Offset, arena, &old.version);
        defer it.deinit();
        while (it.next()) |e| {
            if (edits.items.len == max_edits) return whole;
            edits.append(arena, e) catch oom();
        }
    }
    if (edits.items.len == 0) return whole;
    const old_rope = old.asRope();
    const new_rope = new.asRope();
    const out = arena.alloc(Change, edits.items.len) catch oom();
    for (out, 0..) |*c, i| {
        const e = edits.items[edits.items.len - 1 - i];
        var inserted: std.ArrayList(u8) = .empty;
        var chunks = new_rope.chunksInRange(e.new.start, e.new.end);
        while (chunks.next()) |chunk| inserted.appendSlice(arena, chunk) catch oom();
        c.* = .{
            .range = .{
                .start = enc.toLsp(old_rope, old_rope.offsetToPoint(e.old.start)),
                .end = enc.toLsp(old_rope, old_rope.offsetToPoint(e.old.end)),
            },
            .text = inserted.items,
        };
    }
    return out;
}

/// An empty JSON object (`.{}` would be an empty tuple, written as `[]`).
const Empty = struct {};

/// The client's capabilities, sent with `initialize`.
pub const client_capabilities = .{
    .general = .{ .positionEncodings = .{ "utf-8", "utf-16" } },
    .textDocument = .{
        .synchronization = .{ .dynamicRegistration = false, .didSave = true, .willSave = false },
        .publishDiagnostics = .{ .relatedInformation = false, .versionSupport = true },
        .definition = .{ .linkSupport = true },
        .typeDefinition = .{ .linkSupport = true },
        .implementation = .{ .linkSupport = true },
        .references = Empty{},
        .documentSymbol = .{ .hierarchicalDocumentSymbolSupport = true },
        // Markdown first: the popup highlights its code blocks.
        .hover = .{ .contentFormat = .{ "markdown", "plaintext" } },
        .completion = .{ .completionItem = .{
            .snippetSupport = false,
            .documentationFormat = .{ "plaintext", "markdown" },
        } },
    },
    .workspace = .{
        .configuration = true,
        .workspaceFolders = true,
        .symbol = Empty{},
        .applyEdit = false,
    },
    .window = .{ .workDoneProgress = true, .showMessage = Empty{} },
};

/// What a server's `initialize` answer says about how to talk to it.
pub const Caps = struct {
    encoding: wire.Encoding = .utf16,
    /// How `didChange` sends changes.
    change: enum(u2) { none = 0, full = 1, incremental = 2 } = .none,
    open_close: bool = false,
    /// Non-null when the server wants `didSave`: whether with the text.
    save: ?bool = null,
};

/// `serde_json::Value::as_u64`.
fn asU64(v: Value) ?u64 {
    return switch (v) {
        .integer => |n| std.math.cast(u64, n),
        .number_string => |s| std.fmt.parseInt(u64, s, 10) catch null,
        else => null,
    };
}

fn field(v: Value, name: []const u8) ?Value {
    return if (v == .object) v.object.get(name) else null;
}

fn boolField(v: Value, name: []const u8) ?bool {
    const f = field(v, name) orelse return null;
    return if (f == .bool) f.bool else null;
}

/// Reads `capabilities` from an `initialize` answer, in each shape `textDocumentSync` takes.
pub fn parseCaps(caps: Value) Caps {
    var out: Caps = .{};
    if (field(caps, "positionEncoding")) |e| out.encoding = .fromName(if (e == .string) e.string else null);
    const sync = field(caps, "textDocumentSync") orelse return out;
    // Rust casts the kind to `u8` before clamping it to 2, so it wraps first.
    const kind = struct {
        fn of(v: ?Value) u2 {
            const n: u8 = @truncate(if (v) |x| asU64(x) orelse 0 else 0);
            return @intCast(@min(n, 2));
        }
    }.of;
    switch (sync) {
        .integer, .float, .number_string => {
            out.change = @fromBackingInt(@intCast(kind(sync)));
            out.open_close = true;
            out.save = false;
        },
        .object => {
            out.change = @fromBackingInt(@intCast(kind(sync.object.get("change"))));
            out.open_close = boolField(sync, "openClose") orelse false;
            if (sync.object.get("save")) |s| switch (s) {
                .bool => |b| if (b) {
                    out.save = false;
                },
                .object => out.save = boolField(s, "includeText") orelse false,
                else => {},
            };
        },
        else => {},
    }
    return out;
}

/// A hover answer's `contents` as lines, without blank lines around them. Allocated in
/// `arena`.
pub fn hoverLines(arena: Allocator, hover: Value) []const []const u8 {
    var buf: std.ArrayList(u8) = .empty;
    if (field(hover, "contents")) |c| appendHoverText(arena, &buf, c);
    var lines: std.ArrayList([]const u8) = .empty;
    // As `str::lines` splits (the empty line after a last `\n` is blank, so dropped below).
    var it = std.mem.splitScalar(u8, buf.items, '\n');
    while (it.next()) |line| lines.append(arena, std.mem.trimEnd(u8, line, "\r")) catch oom();
    var start: usize = 0;
    while (start < lines.items.len and isBlank(lines.items[start])) start += 1;
    var end = lines.items.len;
    while (end > start and isBlank(lines.items[end - 1])) end -= 1;
    return lines.items[start..end];
}

fn isBlank(line: []const u8) bool {
    return chars.trimWhitespace(line).len == 0;
}

/// A `MarkedString`, `MarkupContent` or an array of them, as markdown: a `MarkedString`'s
/// code goes in a fence of its language, and plain text is escaped.
fn appendHoverText(arena: Allocator, out: *std.ArrayList(u8), c: Value) void {
    switch (c) {
        .string => |s| out.appendSlice(arena, s) catch oom(),
        .object => if (field(c, "value")) |v| if (v == .string) {
            if (field(c, "language")) |lang| if (lang == .string) {
                out.print(arena, "```{s}\n{s}\n```", .{ lang.string, v.string }) catch oom();
                return;
            };
            const kind = field(c, "kind");
            if (kind != null and kind.? == .string and std.mem.eql(u8, kind.?.string, "plaintext")) {
                for (v.string) |ch| {
                    if (std.mem.indexOfScalar(u8, "\\`*[]#~-_", ch) != null) out.append(arena, '\\') catch oom();
                    out.append(arena, ch) catch oom();
                }
                return;
            }
            out.appendSlice(arena, v.string) catch oom();
        },
        .array => |a| for (a.items, 0..) |item, i| {
            if (i > 0) out.appendSlice(arena, "\n\n") catch oom();
            appendHoverText(arena, out, item);
        },
        else => {},
    }
}

/// One completion entry, with everything the client shows and inserts.
pub const CompletionItem = struct {
    label: []const u8,
    detail: []const u8 = "",
    insert_text: []const u8,
    documentation: []const u8 = "",
};

/// At most this many completion entries are kept from one answer.
pub const max_completion_items = 64;

/// Reads a `textDocument/completion` answer, either a `CompletionList` or a bare array.
/// Allocated in `arena`.
pub fn completionItems(arena: Allocator, value: Value) []CompletionItem {
    const list = switch (value) {
        .array => |a| a,
        .object => |o| switch (o.get("items") orelse return &.{}) {
            .array => |a| a,
            else => return &.{},
        },
        else => return &.{},
    };
    var out: std.ArrayList(CompletionItem) = .empty;
    for (list.items) |item| {
        if (out.items.len == max_completion_items) break;
        if (item != .object) continue;
        const label = switch (field(item, "label") orelse continue) {
            .string => |s| s,
            else => continue,
        };
        var detail: []const u8 = switch (field(item, "detail") orelse Value.null) {
            .string => |s| s,
            else => "",
        };
        if (detail.len == 0) if (field(item, "labelDetails")) |ld| {
            if (field(ld, "detail")) |d| if (d == .string) {
                detail = d.string;
            };
            if (field(ld, "description")) |d| if (d == .string and d.string.len > 0) {
                detail = if (detail.len == 0)
                    d.string
                else
                    std.fmt.allocPrint(arena, "{s} {s}", .{ detail, d.string }) catch oom();
            };
        };
        const insert_text: []const u8 = blk: {
            if (field(item, "textEdit")) |te| if (field(te, "newText")) |nt| if (nt == .string) {
                break :blk nt.string;
            };
            if (field(item, "insertText")) |it| if (it == .string) {
                break :blk it.string;
            };
            break :blk label;
        };
        const documentation: []const u8 = blk: {
            const doc = field(item, "documentation") orelse break :blk "";
            const raw: []const u8 = switch (doc) {
                .string => |s| s,
                .object => |o| switch (o.get("value") orelse break :blk "") {
                    .string => |s| s,
                    else => break :blk "",
                },
                else => break :blk "",
            };
            break :blk oneLine(arena, raw);
        };
        out.append(arena, .{
            .label = arena.dupe(u8, label) catch oom(),
            .detail = arena.dupe(u8, detail) catch oom(),
            .insert_text = arena.dupe(u8, insert_text) catch oom(),
            .documentation = documentation,
        }) catch oom();
    }
    return out.items;
}

/// `text` with runs of whitespace collapsed to one space, without the ends.
fn oneLine(arena: Allocator, source: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    var pending_space = false;
    for (source) |c| switch (c) {
        ' ', '\t', '\r', '\n' => if (out.items.len > 0) {
            pending_space = true;
        },
        else => {
            if (pending_space) out.append(arena, ' ') catch oom();
            pending_space = false;
            out.append(arena, c) catch oom();
        },
    };
    return out.items;
}

/// An LSP `SymbolKind` as the index names kinds.
pub fn symbolKind(k: u64) []const u8 {
    return switch (k) {
        2...4 => "module",
        5, 10, 23 => "class",
        6, 9 => "method",
        11 => "interface",
        12 => "function",
        13, 14 => "constant",
        22 => "variant",
        else => "other",
    };
}

const t = std.testing;

fn parse(arena: Allocator, json: []const u8) Value {
    return std.json.parseFromSliceLeaky(Value, arena, json, .{}) catch unreachable;
}

/// Applies `changes` the way a server does.
fn apply(gpa: Allocator, server: *std.ArrayList(u8), changes: []const Change, enc: wire.Encoding) void {
    for (changes) |c| {
        const r = c.range orelse {
            server.clearRetainingCapacity();
            server.appendSlice(gpa, c.text) catch oom();
            continue;
        };
        var rope: rope_mod.Rope = .fromSlice(gpa, server.items);
        defer rope.deinit(gpa);
        const s = rope.pointToOffset(enc.pointOf(&rope, r.start));
        const e = rope.pointToOffset(enc.pointOf(&rope, r.end));
        server.replaceRange(gpa, s, e - s, c.text) catch oom();
    }
}

test "changes rebuild the new text" {
    const gpa = t.allocator;
    const inserts = [_][]const u8{ "", "z", "é", "😀", "\n", "q\nr", "ẞ\u{301}" };
    for ([_]wire.Encoding{ .utf8, .utf16 }) |enc| {
        var buf: text.Buffer = .init(gpa, .local, try .init(1), "ab😀c\nd\n");
        defer buf.deinit(gpa);
        var server: std.ArrayList(u8) = .empty;
        defer server.deinit(gpa);
        server.appendSlice(gpa, "ab😀c\nd\n") catch oom();
        var prng: std.Random.DefaultPrng = .init(3);
        const r = prng.random();
        for (0..600) |step| {
            var arena_state: std.heap.ArenaAllocator = .init(gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var old = buf.snapshot.clone(gpa);
            defer old.deinit(gpa);
            for (0..1 + r.uintLessThan(usize, 3)) |_| {
                const now = buf.snapshot.text(arena);
                var bounds: std.ArrayList(usize) = .empty;
                for (0..now.len + 1) |i| {
                    if (i == now.len or now[i] & 0xC0 != 0x80) bounds.append(arena, i) catch oom();
                }
                const x = bounds.items[r.uintLessThan(usize, bounds.items.len)];
                const y = bounds.items[r.uintLessThan(usize, bounds.items.len)];
                if (r.uintLessThan(usize, 8) == 0) {
                    if (buf.undo(gpa)) |u| {
                        var op = u.op;
                        op.deinit(gpa);
                    }
                } else {
                    var op = buf.edit(gpa, &.{.{ .start = @min(x, y), .end = @max(x, y), .text = inserts[r.uintLessThan(usize, inserts.len)] }});
                    op.deinit(gpa);
                }
            }
            const changes = contentChanges(arena, &old, &buf.snapshot, enc, false);
            apply(gpa, &server, changes, enc);
            t.expectEqualStrings(buf.snapshot.text(arena), server.items) catch |e| {
                std.debug.print("{t} step {d}\n", .{ enc, step });
                return e;
            };
        }
    }
}

test "changes fall back to the whole text" {
    const gpa = t.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: text.Buffer = .init(gpa, .local, try .init(1), "abc");
    defer buf.deinit(gpa);
    var old = buf.snapshot.clone(gpa);
    defer old.deinit(gpa);
    // No edits.
    try t.expectEqual(null, contentChanges(arena, &old, &buf.snapshot, .utf8, false)[0].range);
    var op = buf.edit(gpa, &.{.{ .start = 1, .end = 2, .text = "X" }});
    op.deinit(gpa);
    try t.expect(contentChanges(arena, &old, &buf.snapshot, .utf8, false)[0].range != null);
    // Asked for.
    try t.expectEqual(null, contentChanges(arena, &old, &buf.snapshot, .utf8, true)[0].range);
    // Diverged (a document reloaded into another buffer): the whole text.
    var other: text.Buffer = .init(gpa, .agent, try .init(1), "abc");
    defer other.deinit(gpa);
    var op_other = other.edit(gpa, &.{.{ .start = 3, .end = 3, .text = "Y" }});
    op_other.deinit(gpa);
    const diverged = contentChanges(arena, &buf.snapshot, &other.snapshot, .utf8, false);
    try t.expectEqual(1, diverged.len);
    try t.expectEqual(null, diverged[0].range);
    try t.expectEqualStrings("abcY", diverged[0].text);
    // Too many: 256 edits are sent, 257 are not.
    const many = try arena.alloc(text.EditSpec, 257);
    var base: std.ArrayList(u8) = .empty;
    for (0..257) |_| try base.appendSlice(arena, "ab");
    var big: text.Buffer = .init(gpa, .local, try .init(2), base.items);
    defer big.deinit(gpa);
    var before = big.snapshot.clone(gpa);
    defer before.deinit(gpa);
    for (many, 0..) |*m, i| m.* = .{ .start = 2 * i, .end = 2 * i + 1, .text = "" };
    var op2 = big.edit(gpa, many[0..256]);
    op2.deinit(gpa);
    try t.expectEqual(256, contentChanges(arena, &before, &big.snapshot, .utf8, false).len);
    var op3 = big.edit(gpa, &.{.{ .start = 256, .end = 257, .text = "" }});
    op3.deinit(gpa);
    const all = contentChanges(arena, &before, &big.snapshot, .utf8, false);
    try t.expectEqual(1, all.len);
    try t.expectEqual(null, all[0].range);
}

test "hover contents become lines" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const expectLines = struct {
        fn f(want: []const []const u8, got: []const []const u8) !void {
            try t.expectEqual(want.len, got.len);
            for (want, got) |w, g| try t.expectEqualStrings(w, g);
        }
    }.f;
    try expectLines(&.{ "```rust", "fn a()", "```" }, hoverLines(a, parse(a, "{\"contents\": {\"kind\":\"markdown\",\"value\":\"\\n```rust\\nfn a()\\n```\\n\"}}")));
    try expectLines(&.{ "a", "", "```rust", "b", "```" }, hoverLines(a, parse(a, "{\"contents\": [\"a\", {\"language\":\"rust\",\"value\":\"b\"}]}")));
    try expectLines(&.{"\\*a\\* b"}, hoverLines(a, parse(a, "{\"contents\": {\"kind\":\"plaintext\",\"value\":\"*a* b\"}}")));
    try expectLines(&.{}, hoverLines(a, .null));
    // `\r\n` endings, and blank lines of Unicode spaces around the text.
    try expectLines(&.{ "x", "\u{3000}", "y" }, hoverLines(a, parse(a, "{\"contents\": \"\\u3000\\r\\nx\\r\\n\\u3000\\r\\ny\\r\\n \\u00a0\\n\"}")));
    try expectLines(&.{"z"}, hoverLines(a, parse(a, "{\"contents\": \"z\"}")));
}

test "capabilities are read in every shape" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var c = parseCaps(parse(a, "{\"positionEncoding\":\"utf-8\",\"textDocumentSync\":{\"openClose\":true,\"change\":2,\"save\":{\"includeText\":true}}}"));
    try t.expectEqual(Caps{ .encoding = .utf8, .change = .incremental, .open_close = true, .save = true }, c);
    c = parseCaps(parse(a, "{\"textDocumentSync\":1}"));
    try t.expectEqual(Caps{ .encoding = .utf16, .change = .full, .open_close = true, .save = false }, c);
    try t.expectEqual(Caps{}, parseCaps(parse(a, "{}")));
    c = parseCaps(parse(a, "{\"textDocumentSync\":{\"change\":7,\"save\":true}}"));
    try t.expectEqual(Caps{ .change = .incremental, .save = false }, c);
    c = parseCaps(parse(a, "{\"textDocumentSync\":{\"change\":258,\"save\":false}}"));
    try t.expectEqual(Caps{ .change = .incremental }, c);
    c = parseCaps(parse(a, "{\"textDocumentSync\":{\"change\":256,\"save\":{}}}"));
    try t.expectEqual(Caps{ .save = false }, c);
    c = parseCaps(parse(a, "{\"textDocumentSync\":-1}"));
    try t.expectEqual(Caps{ .open_close = true, .save = false }, c);
}

test "symbol kinds follow the index's names" {
    const want = [_][]const u8{ "other", "other", "module", "module", "module", "class", "method", "other", "other", "method", "class", "interface", "function", "constant", "constant", "other", "other", "other", "other", "other", "other", "other", "variant", "class", "other" };
    for (want, 0..) |w, k| try t.expectEqualStrings(w, symbolKind(k));
    try t.expectEqualStrings("module", symbolKind(2));
    try t.expectEqualStrings("module", symbolKind(4));
    try t.expectEqualStrings("class", symbolKind(23));
    try t.expectEqualStrings("method", symbolKind(9));
    try t.expectEqualStrings("interface", symbolKind(11));
    try t.expectEqualStrings("function", symbolKind(12));
    try t.expectEqualStrings("constant", symbolKind(14));
    try t.expectEqualStrings("variant", symbolKind(22));
    try t.expectEqualStrings("other", symbolKind(1));
    try t.expectEqualStrings("other", symbolKind(26));
}

test "the client's capabilities are JSON" {
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try std.json.Stringify.value(client_capabilities, .{}, &out.writer);
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const v = parse(arena_state.allocator(), out.written());
    try t.expectEqualStrings("utf-8", v.object.get("general").?.object.get("positionEncodings").?.array.items[0].string);
    try t.expectEqual(0, v.object.get("workspace").?.object.get("symbol").?.object.count());
    try t.expectEqual(0, v.object.get("textDocument").?.object.get("references").?.object.count());
    try t.expectEqual(0, v.object.get("window").?.object.get("showMessage").?.object.count());
}

test "completion answers become items with details, inserts and one-line docs" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const items = completionItems(a, parse(a,
        \\{"isIncomplete":false,"items":[
        \\{"label":"seek","detail":"fn(&mut self) -> bool","documentation":{"kind":"markdown","value":"Moves the cursor\n  to the item."}},
        \\{"label":"slice","labelDetails":{"detail":"fn()","description":"Cursor"},"insertText":"slice_it"}
        \\]}
    ));
    try t.expectEqual(2, items.len);
    try t.expectEqualStrings("seek", items[0].label);
    try t.expectEqualStrings("fn(&mut self) -> bool", items[0].detail);
    try t.expectEqualStrings("seek", items[0].insert_text);
    try t.expectEqualStrings("Moves the cursor to the item.", items[0].documentation);
    try t.expectEqualStrings("slice", items[1].label);
    try t.expectEqualStrings("fn() Cursor", items[1].detail);
    try t.expectEqualStrings("slice_it", items[1].insert_text);
    // A textEdit's newText wins, and a bare array works too.
    const bare = completionItems(a, parse(a, "[{\"label\":\"a\",\"textEdit\":{\"newText\":\"alpha\"}}]"));
    try t.expectEqual(1, bare.len);
    try t.expectEqualStrings("alpha", bare[0].insert_text);
    try t.expectEqual(0, completionItems(a, .null).len);
}

test "a whole-text change has no range" {
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try std.json.Stringify.value(&[_]Change{
        .{ .text = "all" },
        .{ .range = .{ .start = .{ .line = 0, .character = 1 }, .end = .{ .line = 2, .character = 3 } }, .text = "x" },
    }, .{}, &w);
    try t.expectEqualStrings("[{\"text\":\"all\"},{\"range\":{\"start\":{\"line\":0,\"character\":1},\"end\":{\"line\":2,\"character\":3}},\"text\":\"x\"}]", w.buffered());
}
