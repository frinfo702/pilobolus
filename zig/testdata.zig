//! Fixtures the Rust implementation writes for the Zig port to check itself against.
//!
//! Files under `testdata/` are generated, never edited by hand:
//! - `protocol/{client,server}_messages.jsonl`, `protocol/key_notation.jsonl`:
//!   `crates/editor_protocol/tests/wire_fixtures.rs`
//! - `protocol/{width,layout}.jsonl`: `crates/editor_protocol/tests/layout_fixtures.rs`
//!
//!   (`UPDATE_FIXTURES=1 cargo test -p editor_protocol` rewrites both.)
//! - `tui/transcripts.jsonl`: `crates/pilobolus/tests/phase1_e2e.rs`
//!   (`UPDATE_FIXTURES=1 cargo test -p pilobolus --test phase1_e2e client_transcript_fixtures`)
//! - `capture/recorder.jsonl`: `crates/editor_capture/tests/zig_fixtures.rs`
//!   (`UPDATE_FIXTURES=1 cargo test -p editor_capture --test zig_fixtures`)
//! - `crdt/*.jsonl`: `crates/editor_core/tests/crdt_fixtures.rs`
//!   (`UPDATE_FIXTURES=1 cargo test -p editor_core --test crdt_fixtures`)
//! - `core/*.jsonl`, `unicode/chars.jsonl`: `crates/editor_core/tests/zig_fixtures.rs`
//!   (`UPDATE_FIXTURES=1 cargo test -p editor_core --test zig_fixtures`)
//! - `index/*.jsonl`: `crates/editor_index/tests/zig_fixtures.rs`
//!   (`UPDATE_FIXTURES=1 cargo test -p editor_index --test zig_fixtures`)
//! - `unicode/GraphemeBreakTest.txt`: copied unchanged from the Unicode Character Database,
//!   same version as `unicode/grapheme_tables.zig`

const std = @import("std");

pub const client_messages = @embedFile("testdata/protocol/client_messages.jsonl");
pub const server_messages = @embedFile("testdata/protocol/server_messages.jsonl");
pub const key_notation = @embedFile("testdata/protocol/key_notation.jsonl");
pub const width = @embedFile("testdata/protocol/width.jsonl");
pub const layout = @embedFile("testdata/protocol/layout.jsonl");
pub const tui_transcripts = @embedFile("testdata/tui/transcripts.jsonl");
pub const capture_recorder = @embedFile("testdata/capture/recorder.jsonl");
pub const crdt_clock = @embedFile("testdata/crdt/clock.jsonl");
pub const crdt_rope = @embedFile("testdata/crdt/rope.jsonl");
pub const crdt_text = @embedFile("testdata/crdt/text.jsonl");
pub const core_grapheme = @embedFile("testdata/core/grapheme.jsonl");
pub const core_dialects = @embedFile("testdata/core/dialects.jsonl");
pub const core_regex = @embedFile("testdata/core/regex.jsonl");
pub const core_syntax = @embedFile("testdata/core/syntax.jsonl");
pub const core_diff = @embedFile("testdata/core/diff.jsonl");
pub const core_document = @embedFile("testdata/core/document.jsonl");
pub const server_sessions = @embedFile("testdata/server/server.jsonl");
pub const index_extract = @embedFile("testdata/index/extract.jsonl");
pub const index_import_keys = @embedFile("testdata/index/import_keys.jsonl");
pub const index_gitignore = @embedFile("testdata/index/gitignore.jsonl");
pub const index_walk = @embedFile("testdata/index/walk.jsonl");
pub const index_store = @embedFile("testdata/index/store.jsonl");
pub const index_names = @embedFile("testdata/index/names.jsonl");
pub const index_segment = @embedFile("testdata/index/segment.jsonl");
pub const index_regex = @embedFile("testdata/index/regex.jsonl");
pub const grapheme_break_test = @embedFile("testdata/unicode/GraphemeBreakTest.txt");
pub const unicode_chars = @embedFile("testdata/unicode/chars.jsonl");

/// Iterates the non-empty lines of a JSON Lines fixture.
pub fn lines(jsonl: []const u8) std.mem.TokenIterator(u8, .scalar) {
    return std.mem.tokenizeScalar(u8, jsonl, '\n');
}

/// Whether two JSON values are equal, object keys in any order.
pub fn jsonEql(a: std.json.Value, b: std.json.Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .null => true,
        .bool => |x| x == b.bool,
        .integer => |x| x == b.integer,
        .float => |x| x == b.float,
        .number_string => |x| std.mem.eql(u8, x, b.number_string),
        .string => |x| std.mem.eql(u8, x, b.string),
        .array => |x| x.items.len == b.array.items.len and for (x.items, b.array.items) |p, q| {
            if (!jsonEql(p, q)) break false;
        } else true,
        .object => |x| x.count() == b.object.count() and for (x.keys(), x.values()) |k, p| {
            const q = b.object.get(k) orelse break false;
            if (!jsonEql(p, q)) break false;
        } else true,
    };
}

/// Returns the variant name of an externally tagged serde enum value: the string itself for
/// a unit variant, the single key of the object otherwise.
fn externalTag(value: std.json.Value) ?[]const u8 {
    return switch (value) {
        .string => |s| s,
        .object => |o| if (o.count() == 1) o.keys()[0] else null,
        else => null,
    };
}

fn expectAllTagged(jsonl: []const u8, variants: []const []const u8) !void {
    const gpa = std.testing.allocator;
    var seen = std.StringHashMap(void).init(gpa);
    defer seen.deinit();

    var it = lines(jsonl);
    var count: usize = 0;
    while (it.next()) |line| : (count += 1) {
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, line, .{});
        defer parsed.deinit();
        const tag = externalTag(parsed.value) orelse {
            std.debug.print("not an externally tagged enum: {s}\n", .{line});
            return error.TestUnexpectedResult;
        };
        // Key the map by the name from `variants`: the parsed `tag` is freed with `parsed`.
        for (variants) |v| {
            if (std.mem.eql(u8, v, tag)) {
                try seen.put(v, {});
                break;
            }
        } else {
            std.debug.print("unknown variant {s}\n", .{tag});
            return error.TestUnexpectedResult;
        }
    }
    try std.testing.expect(count > 0);
    try std.testing.expectEqual(variants.len, seen.count());
}

test "protocol fixtures parse and cover every message variant" {
    try expectAllTagged(client_messages, &.{
        "Hello",           "AttachView", "Input",       "Resize",
        "RequestFullSync", "Save",       "DetachView",  "Shutdown",
        "Query",           "Subscribe",  "PostMessage", "Capture",
        "LspRequest",      "ApplyEdits",
    });
    try expectAllTagged(server_messages, &.{
        "Welcome",      "ClientConfig", "ViewAttached", "ViewDetached",
        "ViewUpdate",   "Saved",        "Error",        "ShutdownAck",
        "QueryResult",  "QueryError",   "Event",        "LspResponse",
        "EditsApplied",
    });
}
