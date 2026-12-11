//! Replays the sessions `crates/editor_server/tests/zig_fixtures.rs` drove through the Rust
//! server (`testdata/server/server.jsonl`): client messages, outside writes and outside
//! undos, each compared, as JSON, with what the Rust server replied and broadcast.

const std = @import("std");
const t = std.testing;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Writer = std.Io.Writer;
const build_options = @import("build_options");
const testdata = @import("../testdata.zig");
const protocol = @import("../protocol/root.zig");
const serde = protocol.serde;
const server_ = @import("server.zig");
const Server = server_.Server;
const Outcome = server_.Outcome;

test "the server answers as the Rust server did at full size" {
    // Outside writes racing human edits land by fragment boundaries, which the small
    // build's insertion splitting moves.
    if (build_options.small_sizes) return error.SkipZigTest;
    var cases = testdata.lines(testdata.server_sessions);
    var n: usize = 0;
    while (cases.next()) |line| : (n += 1) {
        replayCase(t.allocator, line) catch |e| {
            std.debug.print("case {d}\n", .{n});
            return e;
        };
    }
    try t.expectEqual(50, n);
}

fn replayCase(gpa: Allocator, line: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try std.json.parseFromSliceLeaky(Value, arena, line, .{ .parse_numbers = false });

    var s: Server = .init(gpa, t.io);
    defer s.deinit();
    const doc = s.openScratchDocument(root.object.get("text").?.string);
    if (root.object.get("rust").?.bool) s.setDocumentLanguage(doc, .rust);
    {
        var o: Outcome = .init(gpa);
        defer o.deinit();
        s.parseSyntaxNow(&o);
    }

    for (root.object.get("steps").?.array.items, 0..) |entry, step_ix| {
        const step = entry.object.get("step").?.object;
        const want = entry.object.get("out").?.array.items;
        var got_count: usize = 0;
        const check = struct {
            fn check(a: Allocator, o: *Outcome, w: []const Value, ix: *usize, step_n: usize) !void {
                if (ix.* >= w.len) return error.ExtraOutcome;
                try expectOutcome(a, o, w[ix.*], step_n);
                ix.* += 1;
            }
        }.check;
        if (step.get("messages")) |msgs| {
            for (msgs.array.items) |m| {
                const msg = try serde.read(protocol.view.ClientMessage, arena, m);
                var o = s.handle(msg);
                defer o.deinit();
                try check(arena, &o, want, &got_count, step_ix);
            }
        } else {
            var o: Outcome = .init(gpa);
            defer o.deinit();
            if (step.get("external")) |text| {
                s.applyExternalWrite(&o, doc, text.string);
            } else if (std.mem.eql(u8, step.get("ext").?.string, "undo")) {
                s.undoExternal(&o, doc);
            } else {
                s.redoExternal(&o, doc);
            }
            try check(arena, &o, want, &got_count, step_ix);
        }
        var o: Outcome = .init(gpa);
        defer o.deinit();
        s.parseSyntaxNow(&o);
        if (got_count + 1 != want.len) return error.MissingOutcome;
        try expectJson(arena, try broadcastsJson(arena, &o), want[got_count].object.get("syntax").?, step_ix, "syntax");
    }
}

fn broadcastsJson(arena: Allocator, o: *const Outcome) ![]const u8 {
    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeByte('[');
    for (o.broadcasts.items, 0..) |b, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("[{d},", .{@backingInt(b.view_id)});
        try serde.write(w, b.msg);
        try w.writeByte(']');
    }
    try w.writeByte(']');
    return out.written();
}

fn expectOutcome(arena: Allocator, o: *Outcome, want: Value, step_ix: usize) !void {
    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll("{\"replies\":");
    try serde.write(w, o.direct_replies.items);
    try w.print(",\"broadcasts\":{s},\"globals\":", .{try broadcastsJson(arena, o)});
    try serde.write(w, o.global_broadcasts.items);
    try w.writeAll(",\"attached\":");
    if (o.attached_view) |v| try w.print("{d}", .{@backingInt(v)}) else try w.writeAll("null");
    try w.writeAll(",\"detached\":");
    if (o.detached_view) |v| try w.print("{d}", .{@backingInt(v)}) else try w.writeAll("null");
    try w.print(",\"shutdown\":{}}}", .{o.should_shutdown});
    try expectJson(arena, out.written(), want, step_ix, "outcome");
}

fn expectJson(arena: Allocator, got_text: []const u8, want: Value, step_ix: usize, what: []const u8) !void {
    const got = try std.json.parseFromSliceLeaky(Value, arena, got_text, .{ .parse_numbers = false });
    if (testdata.jsonEql(got, want)) return;
    var want_text: Writer.Allocating = .init(arena);
    try std.json.Stringify.value(want, .{}, &want_text.writer);
    std.debug.print("step {d} {s}\n got {s}\nwant {s}\n", .{ step_ix, what, got_text, want_text.written() });
    return error.OutcomeMismatch;
}
