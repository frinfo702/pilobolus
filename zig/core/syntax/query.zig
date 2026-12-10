//! Tree-sitter queries with their text predicates, as the `tree-sitter` Rust binding runs
//! them: the C library matches patterns, and the binding filters matches by `#eq?`,
//! `#match?` and `#any-of?` (and their `not-`/`any-` forms) on the captured text. Other
//! predicates (`#set!`, `#is?`, ...) do not filter, so they are skipped.

const std = @import("std");
const Allocator = std.mem.Allocator;
const oom = @import("../../sum_tree/sum_tree.zig").oom;
const Rope = @import("../../rope/rope.zig").Rope;
const ts = @import("ts.zig");
const regex_ = @import("../../regex/regex.zig");
const Regex = regex_.Regex;

pub const Error = error{
    /// `ts_query_new` rejected the source; `Diagnostic.offset` says where.
    Syntax,
    NodeType,
    Field,
    Capture,
    Structure,
    Language,
    /// A predicate with the wrong arguments, or a `#match?` regex that does not compile.
    Predicate,
} || Allocator.Error;

pub const Diagnostic = struct {
    /// The byte offset in the source of a `ts_query_new` error.
    offset: u32 = 0,
};

const TextPredicate = union(enum) {
    eq_string: struct { capture: u32, string: []const u8, positive: bool, match_all: bool },
    eq_capture: struct { a: u32, b: u32, positive: bool, match_all: bool },
    match: struct { capture: u32, regex: Regex, positive: bool, match_all: bool },
    any_string: struct { capture: u32, strings: []const []const u8, positive: bool },
};

pub const Query = struct {
    ptr: *ts.Query,
    /// Indexed by capture id; the strings live as long as the query.
    capture_names: []const []const u8,
    /// Indexed by pattern.
    text_predicates: []const []const TextPredicate,

    pub fn init(gpa: Allocator, language: *const ts.Language, source: []const u8, diag: ?*Diagnostic) Error!Query {
        var offset: u32 = 0;
        var err: ts.QueryError = .none;
        const ptr = ts.ts_query_new(language, source.ptr, @intCast(source.len), &offset, &err) orelse {
            if (diag) |d| d.offset = offset;
            return switch (err) {
                .none, .syntax => error.Syntax,
                .node_type => error.NodeType,
                .field => error.Field,
                .capture => error.Capture,
                .structure => error.Structure,
                .language => error.Language,
            };
        };
        errdefer ts.ts_query_delete(ptr);

        const capture_names = try gpa.alloc([]const u8, ts.ts_query_capture_count(ptr));
        errdefer gpa.free(capture_names);
        for (capture_names, 0..) |*name, i| {
            var len: u32 = 0;
            const p = ts.ts_query_capture_name_for_id(ptr, @intCast(i), &len);
            name.* = p[0..len];
        }

        const patterns = try gpa.alloc([]const TextPredicate, ts.ts_query_pattern_count(ptr));
        var done: usize = 0;
        errdefer {
            for (patterns[0..done]) |preds| freePredicates(gpa, preds);
            gpa.free(patterns);
        }
        for (patterns, 0..) |*preds, i| {
            preds.* = try parsePredicates(gpa, ptr, @intCast(i));
            done += 1;
        }
        return .{ .ptr = ptr, .capture_names = capture_names, .text_predicates = patterns };
    }

    pub fn deinit(q: *Query, gpa: Allocator) void {
        for (q.text_predicates) |preds| freePredicates(gpa, preds);
        gpa.free(q.text_predicates);
        gpa.free(q.capture_names);
        ts.ts_query_delete(q.ptr);
    }
};

fn freePredicates(gpa: Allocator, preds: []const TextPredicate) void {
    freeInner(gpa, preds);
    gpa.free(preds);
}

/// Frees what the predicates own, not the slice.
fn freeInner(gpa: Allocator, preds: []const TextPredicate) void {
    for (preds) |p| switch (p) {
        .match => |m| {
            var regex = m.regex;
            regex.deinit();
        },
        .any_string => |a| gpa.free(a.strings),
        else => {},
    };
}

fn stringValue(q: *const ts.Query, id: u32) []const u8 {
    var len: u32 = 0;
    const p = ts.ts_query_string_value_for_id(q, id, &len);
    return p[0..len];
}

/// The text predicates of pattern `index`, as `Query::new` in the Rust binding reads them.
fn parsePredicates(gpa: Allocator, q: *const ts.Query, index: u32) Error![]const TextPredicate {
    var step_count: u32 = 0;
    const steps = ts.ts_query_predicates_for_pattern(q, index, &step_count)[0..step_count];
    var preds: std.ArrayList(TextPredicate) = .empty;
    errdefer {
        freeInner(gpa, preds.items);
        preds.deinit(gpa);
    }

    var rest = steps;
    while (rest.len > 0) {
        const end = for (rest, 0..) |s, i| {
            if (s.type == .done) break i;
        } else rest.len;
        const p = rest[0..end];
        rest = rest[@min(end + 1, rest.len)..];
        if (p.len == 0) continue;
        if (p[0].type != .string) return error.Predicate;
        const op = stringValue(q, p[0].value_id);

        if (eqlAny(op, &.{ "eq?", "not-eq?", "any-eq?", "any-not-eq?" })) {
            if (p.len != 3 or p[1].type != .capture) return error.Predicate;
            const positive = eqlAny(op, &.{ "eq?", "any-eq?" });
            const match_all = eqlAny(op, &.{ "eq?", "not-eq?" });
            try preds.append(gpa, if (p[2].type == .capture)
                .{ .eq_capture = .{ .a = p[1].value_id, .b = p[2].value_id, .positive = positive, .match_all = match_all } }
            else
                .{ .eq_string = .{ .capture = p[1].value_id, .string = stringValue(q, p[2].value_id), .positive = positive, .match_all = match_all } });
        } else if (eqlAny(op, &.{ "match?", "not-match?", "any-match?", "any-not-match?" })) {
            if (p.len != 3 or p[1].type != .capture or p[2].type == .capture) return error.Predicate;
            var regex = Regex.compile(gpa, stringValue(q, p[2].value_id), .{}) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.Predicate,
            };
            errdefer regex.deinit();
            try preds.append(gpa, .{ .match = .{
                .capture = p[1].value_id,
                .regex = regex,
                .positive = eqlAny(op, &.{ "match?", "any-match?" }),
                .match_all = eqlAny(op, &.{ "match?", "not-match?" }),
            } });
        } else if (eqlAny(op, &.{ "any-of?", "not-any-of?" })) {
            if (p.len < 2 or p[1].type != .capture) return error.Predicate;
            const strings = try gpa.alloc([]const u8, p.len - 2);
            errdefer gpa.free(strings);
            for (p[2..], strings) |arg, *s| {
                if (arg.type == .capture) return error.Predicate;
                s.* = stringValue(q, arg.value_id);
            }
            try preds.append(gpa, .{ .any_string = .{ .capture = p[1].value_id, .strings = strings, .positive = std.mem.eql(u8, op, "any-of?") } });
        }
        // Anything else is a property or a general predicate: it does not filter matches.
    }
    return preds.toOwnedSlice(gpa);
}

fn eqlAny(s: []const u8, options: []const []const u8) bool {
    for (options) |o| if (std.mem.eql(u8, s, o)) return true;
    return false;
}

/// The text query predicates read nodes from.
pub const TextSource = union(enum) {
    rope: *const Rope,
    bytes: []const u8,

    /// The node's text: a slice of the source when it is contiguous there, else copied
    /// into `buf`.
    fn text(src: TextSource, gpa: Allocator, node: ts.Node, buf: *std.ArrayList(u8)) []const u8 {
        const start = node.startByte();
        const end = node.endByte();
        switch (src) {
            .bytes => |b| return b[start..end],
            .rope => |r| {
                var chunks = r.chunksInRange(start, end);
                const first = chunks.next() orelse return "";
                const second = chunks.next() orelse return first;
                buf.clearRetainingCapacity();
                buf.appendSlice(gpa, first) catch oom();
                buf.appendSlice(gpa, second) catch oom();
                while (chunks.next()) |c| buf.appendSlice(gpa, c) catch oom();
                return buf.items;
            },
        }
    }
};

/// Runs queries. Owns the buffers predicates copy node text into.
pub const QueryCursor = struct {
    ptr: *ts.QueryCursor,
    gpa: Allocator,
    buf1: std.ArrayList(u8) = .empty,
    buf2: std.ArrayList(u8) = .empty,
    scratch: regex_.Scratch,

    pub fn init(gpa: Allocator) QueryCursor {
        return .{ .ptr = ts.ts_query_cursor_new() orelse oom(), .gpa = gpa, .scratch = .init(gpa) };
    }

    pub fn deinit(c: *QueryCursor) void {
        c.scratch.deinit();
        c.buf1.deinit(c.gpa);
        c.buf2.deinit(c.gpa);
        ts.ts_query_cursor_delete(c.ptr);
    }

    /// Limits the matches to those that intersect `[start, end)`.
    pub fn setByteRange(c: *QueryCursor, start: usize, end: usize) void {
        _ = ts.ts_query_cursor_set_byte_range(c.ptr, @intCast(start), @intCast(end));
    }

    /// Iterates the captures of `query` under `node`, in the order they appear, skipping
    /// matches whose text predicates fail.
    pub fn captures(c: *QueryCursor, query: *const Query, node: ts.Node, source: TextSource) Captures {
        ts.ts_query_cursor_exec(c.ptr, query.ptr, node);
        return .{ .cursor = c, .query = query, .source = source };
    }

    /// Iterates the matches of `query` under `node`, skipping those whose text predicates
    /// fail (`QueryCursor::matches` in the Rust binding).
    pub fn matches(c: *QueryCursor, query: *const Query, node: ts.Node, source: TextSource) Matches {
        ts.ts_query_cursor_exec(c.ptr, query.ptr, node);
        return .{ .filter = .{ .cursor = c, .query = query, .source = source } };
    }
};

pub const Matches = struct {
    /// Holds the cursor, query and text the predicates read.
    filter: Captures,

    pub fn next(it: *Matches) ?ts.QueryMatch {
        var m: ts.QueryMatch = undefined;
        while (ts.ts_query_cursor_next_match(it.filter.cursor.ptr, &m)) {
            if (it.filter.satisfiesTextPredicates(&m)) return m;
        }
        return null;
    }
};

pub const Capture = struct {
    match: ts.QueryMatch,
    /// Which of `match`'s captures this is.
    index: u32,

    pub fn capture(c: *const Capture) ts.QueryCapture {
        return c.match.captures[c.index];
    }
};

pub const Captures = struct {
    cursor: *QueryCursor,
    query: *const Query,
    source: TextSource,

    pub fn next(it: *Captures) ?Capture {
        while (true) {
            var m: ts.QueryMatch = undefined;
            var index: u32 = 0;
            if (!ts.ts_query_cursor_next_capture(it.cursor.ptr, &m, &index)) return null;
            if (it.satisfiesTextPredicates(&m)) return .{ .match = m, .index = index };
            ts.ts_query_cursor_remove_match(it.cursor.ptr, m.id);
        }
    }

    /// The nodes `m` captured as `capture`, in order.
    const NodesFor = struct {
        items: []const ts.QueryCapture,
        capture: u32,
        i: usize = 0,

        fn next(n: *NodesFor) ?ts.Node {
            while (n.i < n.items.len) {
                const c = n.items[n.i];
                n.i += 1;
                if (c.index == n.capture) return c.node;
            }
            return null;
        }

        fn peekIsSome(n: *const NodesFor) bool {
            var copy = n.*;
            return copy.next() != null;
        }
    };

    fn satisfiesTextPredicates(it: *Captures, m: *const ts.QueryMatch) bool {
        const gpa = it.cursor.gpa;
        const items = m.items();
        for (it.query.text_predicates[m.pattern_index]) |pred| {
            const ok = switch (pred) {
                .eq_capture => |p| eq: {
                    var nodes1: NodesFor = .{ .items = items, .capture = p.a };
                    var nodes2: NodesFor = .{ .items = items, .capture = p.b };
                    while (nodes1.peekIsSome() and nodes2.peekIsSome()) {
                        const text1 = it.source.text(gpa, nodes1.next().?, &it.cursor.buf1);
                        const text2 = it.source.text(gpa, nodes2.next().?, &it.cursor.buf2);
                        const is_match = std.mem.eql(u8, text1, text2);
                        if (is_match != p.positive and p.match_all) break :eq false;
                        if (is_match == p.positive and !p.match_all) break :eq true;
                    }
                    break :eq nodes1.next() == null and nodes2.next() == null;
                },
                .eq_string => |p| it.anyOrAll(items, p.capture, p.positive, p.match_all, p.string, eqlText),
                .match => |p| it.anyOrAll(items, p.capture, p.positive, p.match_all, RegexOn{ .regex = &p.regex, .scratch = &it.cursor.scratch }, matchText),
                .any_string => |p| any: {
                    var nodes: NodesFor = .{ .items = items, .capture = p.capture };
                    while (nodes.next()) |node| {
                        const text = it.source.text(gpa, node, &it.cursor.buf1);
                        if (eqlAny(text, p.strings) != p.positive) break :any false;
                    }
                    break :any true;
                },
            };
            if (!ok) return false;
        }
        return true;
    }

    fn eqlText(want: []const u8, text: []const u8) bool {
        return std.mem.eql(u8, want, text);
    }

    const RegexOn = struct { regex: *const Regex, scratch: *regex_.Scratch };

    fn matchText(on: RegexOn, text: []const u8) bool {
        return on.regex.isMatch(on.scratch, text);
    }

    /// `#eq?`/`#match?` against a literal: every node must agree (`match_all`), or any one.
    fn anyOrAll(it: *Captures, items: []const ts.QueryCapture, capture: u32, positive: bool, match_all: bool, ctx: anytype, comptime test_fn: fn (@TypeOf(ctx), []const u8) bool) bool {
        var nodes: NodesFor = .{ .items = items, .capture = capture };
        while (nodes.next()) |node| {
            const is_match = test_fn(ctx, it.source.text(it.cursor.gpa, node, &it.cursor.buf1));
            if (is_match != positive and match_all) return false;
            if (is_match == positive and !match_all) return true;
        }
        return true;
    }
};

/// The keys of the pairs `source` matches in `json`, in order.
fn matchedKeys(source: []const u8, json: []const u8) ![]const u8 {
    const gpa = std.testing.allocator;
    var q = try Query.init(gpa, ts.tree_sitter_json(), source, null);
    defer q.deinit(gpa);
    const parser = ts.ts_parser_new().?;
    defer ts.ts_parser_delete(parser);
    try std.testing.expect(ts.ts_parser_set_language(parser, ts.tree_sitter_json()));
    var rope: Rope = .fromSlice(gpa, json);
    defer rope.deinit(gpa);
    const Input = struct {
        fn read(payload: ?*anyopaque, byte_index: u32, _: ts.Point, bytes_read: *u32) callconv(.c) [*]const u8 {
            const text: *const []const u8 = @ptrCast(@alignCast(payload.?));
            const rest = text.*[@min(byte_index, text.len)..];
            bytes_read.* = @intCast(rest.len);
            return rest.ptr;
        }
    };
    var text = json;
    const tree = ts.ts_parser_parse_with_options(parser, null, .{ .payload = @ptrCast(&text), .read = Input.read, .encoding = .utf8, .decode = null }, .{}).?;
    defer ts.ts_tree_delete(tree);

    var cursor: QueryCursor = .init(gpa);
    defer cursor.deinit();
    var keys: std.ArrayList(u8) = .empty;
    errdefer keys.deinit(gpa);
    var it = cursor.captures(&q, ts.ts_tree_root_node(tree), .{ .rope = &rope });
    while (it.next()) |c| {
        const cap = c.capture();
        if (!std.mem.eql(u8, q.capture_names[cap.index], "k")) continue;
        // Keys are one letter: the capture is the content inside the quotes.
        try keys.append(gpa, json[cap.node.startByte()]);
    }
    return keys.toOwnedSlice(gpa);
}

fn expectKeys(source: []const u8, want: []const u8) !void {
    const json =
        \\{"a": "a", "b": "x", "c": "c", "d": "y", "e": "eee"}
    ;
    const got = try matchedKeys(source, json);
    defer std.testing.allocator.free(got);
    std.testing.expectEqualStrings(want, got) catch |err| {
        std.debug.print("query {s}\n", .{source});
        return err;
    };
}

test "text predicates filter matches as the Rust binding does" {
    const pair = "(pair key: (string (string_content) @k) value: (string (string_content) @v) ";
    try expectKeys(pair ++ "(#eq? @k @v))", "ac");
    try expectKeys(pair ++ "(#not-eq? @k @v))", "bde");
    try expectKeys(pair ++ "(#eq? @v \"x\"))", "b");
    try expectKeys(pair ++ "(#not-eq? @v \"x\"))", "acde");
    try expectKeys(pair ++ "(#match? @v \"^[a-c]$\"))", "ac");
    try expectKeys(pair ++ "(#not-match? @v \"^[a-c]$\"))", "bde");
    try expectKeys(pair ++ "(#any-of? @v \"x\" \"y\"))", "bd");
    try expectKeys(pair ++ "(#not-any-of? @v \"x\" \"y\"))", "ace");
    try expectKeys(pair ++ "(#match? @v \"e\") (#eq? @k \"e\"))", "e");
    try expectKeys(pair ++ "(#set! priority 1))", "abcde"); // Not a filter.
}

test "queries with bad predicates or regexes do not compile" {
    const gpa = std.testing.allocator;
    const lang = ts.tree_sitter_json();
    for ([_][]const u8{
        "((string) @s (#eq? @s))",
        "((string) @s (#eq? \"x\" @s))",
        "((string) @s (#match? @s @s))",
        "((string) @s (#match? @s \"a(\"))",
        "((string) @s (#match? @s \"\\\\p{L}\"))", // Unsupported by the port.
        "((string) @s (#any-of? @s @s))",
    }) |source| {
        try std.testing.expectError(error.Predicate, Query.init(gpa, lang, source, null));
    }
    var diag: Diagnostic = .{};
    try std.testing.expectError(error.NodeType, Query.init(gpa, lang, "(nope) @x", &diag));
    try std.testing.expectEqual(1, diag.offset);
    try std.testing.expectError(error.Syntax, Query.init(gpa, lang, "((string) @s", &diag));
}
