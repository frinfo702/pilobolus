//! A slot against the fake server: text sync in both encodings, diagnostics, messages,
//! crashes, hangs, backoff, giving up and shutdown. Port of `crates/editor_lsp/tests/lsp.rs`
//! but for navigation, which needs the manager.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const text_mod = @import("../text/root.zig");
const Point = @import("../rope/rope.zig").Point;
const wire = @import("wire.zig");
const lsp_proc = @import("proc.zig");
const sup = @import("supervisor.zig");
const fake_path = @import("build_options").fake_lsp;

const t = std.testing;
const gpa = t.allocator;

const Message = struct { level: sup.MessageLevel, source: []u8, text: []u8, show: bool };
const Diagnostics = struct { path: []u8, basis: ?text_mod.BufferSnapshot, items: []sup.Diagnostic };

/// Records what the slot reports, and waits (on events, not by sleeping) for some of it.
const Recorder = struct {
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    arena: std.heap.ArenaAllocator = .init(gpa),
    messages: std.ArrayList(Message) = .empty,
    diagnostics: std.ArrayList(Diagnostics) = .empty,

    fn events(r: *Recorder) sup.Events {
        return .{ .ctx = r, .diagnostics = onDiagnostics, .message = onMessage };
    }

    fn onDiagnostics(ctx: *anyopaque, _: []const u8, d: sup.FileDiagnostics) void {
        const r: *Recorder = @ptrCast(@alignCast(ctx));
        r.mutex.lockUncancelable(t.io);
        defer r.mutex.unlock(t.io);
        const a = r.arena.allocator();
        const items = a.dupe(sup.Diagnostic, d.items) catch oom();
        for (items) |*i| i.message = a.dupe(u8, i.message) catch oom();
        r.diagnostics.append(a, .{
            .path = a.dupe(u8, d.path) catch oom(),
            .basis = if (d.basis) |b| b.clone(gpa) else null,
            .items = items,
        }) catch oom();
        r.cond.broadcast(t.io);
    }

    fn onMessage(ctx: *anyopaque, level: sup.MessageLevel, source: []const u8, text: []const u8, show: bool) void {
        const r: *Recorder = @ptrCast(@alignCast(ctx));
        r.mutex.lockUncancelable(t.io);
        defer r.mutex.unlock(t.io);
        const a = r.arena.allocator();
        r.messages.append(a, .{ .level = level, .source = a.dupe(u8, source) catch oom(), .text = a.dupe(u8, text) catch oom(), .show = show }) catch oom();
        r.cond.broadcast(t.io);
    }

    /// Waits until `pred(r)` holds; fails after 10 s.
    fn wait(r: *Recorder, what: []const u8, pred: *const fn (r: *Recorder) bool) !void {
        r.mutex.lockUncancelable(t.io);
        defer r.mutex.unlock(t.io);
        const deadline = lsp_proc.deadlineIn(t.io, 10_000);
        while (!pred(r)) {
            r.cond.waitTimeout(t.io, &r.mutex, .{ .deadline = deadline }) catch {
                std.debug.print("timed out waiting for {s}\n", .{what});
                return error.Timeout;
            };
        }
    }

    fn hasMessage(r: *Recorder, needle: []const u8) bool {
        for (r.messages.items) |m| if (std.mem.indexOf(u8, m.text, needle) != null) return true;
        return false;
    }

    fn deinit(r: *Recorder) void {
        for (r.diagnostics.items) |*d| if (d.basis) |*b| b.deinit(gpa);
        r.arena.deinit();
    }
};

const Fixture = struct {
    tmp: t.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []u8,
    rec: Recorder = .{},
    shared: sup.Shared,
    slot: sup.Slot,

    /// `init` is the fake's `initializationOptions`, as JSON.
    fn create(init: []const u8, args: []const []const u8, timeout_ms: u64, max_restarts: u32) !*Fixture {
        const fx = try gpa.create(Fixture);
        fx.* = .{ .tmp = t.tmpDir(.{}), .arena = .init(gpa), .root = undefined, .shared = undefined, .slot = undefined };
        const a = fx.arena.allocator();
        fx.root = try fx.tmp.dir.realPathFileAlloc(t.io, ".", a);
        fx.shared = .{ .gpa = gpa, .io = t.io, .root = fx.root, .timeout_ms = timeout_ms, .max_restarts = max_restarts, .events = fx.rec.events() };
        fx.slot = .init(.{
            .language = "fake",
            // Absolute: the server runs in the root.
            .command = try Io.Dir.cwd().realPathFileAlloc(t.io, fake_path, a),
            .args = args,
            .root_markers = &.{".git"},
            .init_options = try std.json.parseFromSliceLeaky(Value, a, init, .{}),
            .settings = try std.json.parseFromSliceLeaky(Value, a, "{\"fake\":{\"inner\":{\"x\":1}}}", .{}),
        }, &fx.shared);
        return fx;
    }

    fn destroy(fx: *Fixture) void {
        fx.slot.deinit();
        fx.shared.deinit();
        fx.rec.deinit();
        fx.arena.deinit();
        fx.tmp.cleanup();
        gpa.destroy(fx);
    }

    fn open(fx: *Fixture, doc: sup.DocKey, rel: []const u8, buf: *const text_mod.Buffer) ![]const u8 {
        const path = try std.fs.path.join(fx.arena.allocator(), &.{ fx.root, rel });
        const text = buf.snapshot.text(gpa);
        defer gpa.free(text);
        try fx.tmp.dir.writeFile(t.io, .{ .sub_path = rel, .data = text });
        fx.slot.sync(.opened(gpa, doc, path, "fake", &buf.snapshot));
        return path;
    }

    fn change(fx: *Fixture, doc: sup.DocKey, buf: *const text_mod.Buffer) void {
        fx.slot.sync(.changed(gpa, doc, &buf.snapshot));
    }

    /// The text the fake has for `path`.
    fn serverText(fx: *Fixture, path: []const u8) ![]u8 {
        const a = fx.arena.allocator();
        const uri = try wire.pathToUri(a, path);
        const params = try std.json.parseFromSliceLeaky(Value, a, try std.fmt.allocPrint(a, "{{\"uri\":\"{s}\"}}", .{uri}), .{});
        const o = fx.slot.request(a, "fake/text", .{ .raw = params });
        defer o.deinit();
        return a.dupe(u8, (try ok(o)).string);
    }
};

fn ok(o: sup.Outcome) !Value {
    return switch (o.result) {
        .ok => |v| v,
        .err => |e| {
            std.debug.print("request failed: {s}\n", .{e});
            return error.TestUnexpectedResult;
        },
    };
}

fn errText(o: sup.Outcome) ![]const u8 {
    return switch (o.result) {
        .ok => error.TestUnexpectedResult,
        .err => |e| e,
    };
}

fn newBuffer(text: []const u8) !text_mod.Buffer {
    return .init(gpa, .local, try .init(1), text);
}

test "incremental sync matches the buffer in both encodings" {
    const pieces = [_][]const u8{ "x", "é", "😀", "\n", "ab\ncd", "", "ẞ\u{301}" };
    for ([_][]const u8{ "utf-16", "utf-8" }) |encoding| {
        var init_buf: [64]u8 = undefined;
        const fx = try Fixture.create(try std.fmt.bufPrint(&init_buf, "{{\"encoding\":\"{s}\"}}", .{encoding}), &.{}, 5000, 3);
        defer fx.destroy();
        try t.expectEqual(sup.State.stopped, fx.slot.state());
        var buf = try newBuffer("fn main() {\n    let é😀 = 1;\n}\n");
        defer buf.deinit(gpa);
        const path = try fx.open(1, "a.rs", &buf);
        var prng: std.Random.DefaultPrng = .init(7);
        const r = prng.random();
        for (0..300) |step| {
            const now = buf.snapshot.text(gpa);
            defer gpa.free(now);
            var bounds: std.ArrayList(usize) = .empty;
            defer bounds.deinit(gpa);
            for (0..now.len + 1) |i| if (i == now.len or now[i] & 0xC0 != 0x80) bounds.append(gpa, i) catch oom();
            const a = bounds.items[r.uintLessThan(usize, bounds.items.len)];
            const b = bounds.items[r.uintLessThan(usize, bounds.items.len)];
            const s = @min(a, b);
            // At most 6 bytes, cut back to a character boundary.
            var e = @min(@max(a, b), s + 6);
            while (e < now.len and now[e] & 0xC0 == 0x80) e -= 1;
            switch (r.uintLessThan(usize, 10)) {
                0 => if (buf.undo(gpa)) |u| {
                    var op = u.op;
                    op.deinit(gpa);
                },
                1 => {
                    // Several edits in one transaction (like a multi-cursor insert).
                    const mid = bounds.items[r.uintLessThan(usize, bounds.items.len)];
                    const x = @min(s, mid);
                    const y = @max(s, mid);
                    if (x < y) {
                        var op = buf.edit(gpa, &.{ .{ .start = x, .end = x, .text = "<" }, .{ .start = y, .end = y, .text = ">" } });
                        op.deinit(gpa);
                    }
                },
                else => {
                    var op = buf.edit(gpa, &.{.{ .start = s, .end = e, .text = pieces[r.uintLessThan(usize, pieces.len)] }});
                    op.deinit(gpa);
                },
            }
            // Sync only sometimes: changes accumulate between syncs.
            if (step % 3 == 0) fx.change(1, &buf);
        }
        fx.change(1, &buf);
        const want = buf.snapshot.text(gpa);
        defer gpa.free(want);
        t.expectEqualStrings(want, try fx.serverText(path)) catch |err| {
            std.debug.print("{s}\n", .{encoding});
            return err;
        };
        try t.expectEqual(sup.State.running, fx.slot.state());
        try t.expectEqual(wire.Encoding.fromName(encoding), fx.slot.encoding());
    }
}

fn hasDiagnostics(n: usize) *const fn (r: *Recorder) bool {
    return switch (n) {
        1 => struct {
            fn f(r: *Recorder) bool {
                return r.diagnostics.items.len >= 1;
            }
        }.f,
        else => struct {
            fn f(r: *Recorder) bool {
                return r.diagnostics.items.len >= 2;
            }
        }.f,
    };
}

test "diagnostics come in byte points of the version they describe" {
    const fx = try Fixture.create("{}", &.{}, 5000, 3);
    defer fx.destroy();
    var buf = try newBuffer("let 😀 = ERR;\n");
    defer buf.deinit(gpa);
    const path = try fx.open(1, "a.rs", &buf);
    try fx.rec.wait("diagnostics", hasDiagnostics(1));
    const first = fx.rec.diagnostics.items[0];
    try t.expectEqualStrings(path, first.path);
    try t.expectEqual(1, first.items.len);
    try t.expectEqual(Point.init(0, 11), first.items[0].start);
    try t.expectEqual(Point.init(0, 14), first.items[0].end);
    try t.expectEqual(sup.Severity.@"error", first.items[0].severity);
    try t.expect(first.basis.?.version.eql(&buf.snapshot.version));
    var op = buf.edit(gpa, &.{.{ .start = 0, .end = 0, .text = "WARN\n" }});
    op.deinit(gpa);
    fx.change(1, &buf);
    try fx.rec.wait("new diagnostics", hasDiagnostics(2));
    const second = fx.rec.diagnostics.items[1];
    try t.expectEqual(2, second.items.len);
    const sorted = second.items;
    std.mem.sort(sup.Diagnostic, sorted, {}, struct {
        fn lt(_: void, x: sup.Diagnostic, y: sup.Diagnostic) bool {
            return x.start.row < y.start.row or (x.start.row == y.start.row and x.start.column < y.start.column);
        }
    }.lt);
    try t.expectEqual(Point.init(0, 0), sorted[0].start);
    try t.expectEqual(sup.Severity.warning, sorted[0].severity);
    try t.expectEqual(Point.init(1, 11), sorted[1].start);
    try t.expectEqual(sup.Severity.@"error", sorted[1].severity);
    try t.expect(second.basis.?.version.eql(&buf.snapshot.version));
}

test "messages and configuration" {
    const fx = try Fixture.create("{}", &.{"--show-message"}, 5000, 3);
    defer fx.destroy();
    var buf = try newBuffer("fn a() {}\n");
    defer buf.deinit(gpa);
    const path = try fx.open(1, "a.rs", &buf);
    try fx.rec.wait("messages", struct {
        fn f(r: *Recorder) bool {
            return r.messages.items.len >= 2;
        }
    }.f);
    var ready = false;
    var hi = false;
    for (fx.rec.messages.items) |m| {
        try t.expectEqualStrings("lsp:fake", m.source);
        if (std.mem.eql(u8, m.text, "fake ready")) ready = m.level == .info and !m.show;
        if (std.mem.eql(u8, m.text, "fake says hi")) hi = m.level == .warning and m.show;
    }
    try t.expect(ready and hi);
    // `workspace/configuration` answered from settings, by dotted section.
    const a = fx.arena.allocator();
    for (0..1000) |_| {
        const o = fx.slot.request(a, "fake/config", .{ .raw = .{ .object = .empty } });
        defer o.deinit();
        const v = try ok(o);
        if (v == .null) continue;
        try t.expectEqualStrings("[{\"x\":1}]", try std.json.Stringify.valueAlloc(a, v, .{}));
        break;
    } else return error.Timeout;
    // Closing forgets the text, here and in the server.
    fx.slot.sync(.{ .close = 1 });
    const uri = try wire.pathToUri(a, path);
    var params: std.json.ObjectMap = .empty;
    try params.put(a, "uri", .{ .string = uri });
    const o = fx.slot.request(a, "fake/text", .{ .raw = .{ .object = params } });
    defer o.deinit();
    try t.expectEqual(Value.null, try ok(o));
    try t.expectEqual(null, fx.shared.openText(path));
}

test "a crash restarts the server and reopens documents" {
    const fx = try Fixture.create("{\"crash_on\":\"boom\"}", &.{}, 5000, 3);
    defer fx.destroy();
    var buf = try newBuffer("fn boom() {}\nboom();\n");
    defer buf.deinit(gpa);
    const path = try fx.open(1, "a.rs", &buf);
    const a = fx.arena.allocator();
    {
        const o = fx.slot.request(a, "textDocument/definition", .{ .at = .{ .path = path, .point = .init(1, 1) } });
        defer o.deinit();
        try t.expect(std.mem.indexOf(u8, try errText(o), "exited") != null);
    }
    try fx.rec.wait("the exit", struct {
        fn f(r: *Recorder) bool {
            return r.hasMessage("restarting in");
        }
    }.f);
    // The first backoff.
    try t.expect(fx.rec.hasMessage("; restarting in 250 ms"));
    try t.expectEqual(1, fx.slot.report(a).restarts);
    // Edits made while it is down reach the new process.
    var op = buf.edit(gpa, &.{.{ .start = 0, .end = 0, .text = "// edited\n" }});
    op.deinit(gpa);
    fx.change(1, &buf);
    try fx.rec.wait("restart", struct {
        fn f(r: *Recorder) bool {
            for (r.messages.items) |m| if (std.mem.endsWith(u8, m.text, "restarted")) return true;
            return false;
        }
    }.f);
    try t.expectEqual(sup.State.running, fx.slot.state());
    const want = buf.snapshot.text(a);
    try t.expectEqualStrings(want, try fx.serverText(path));
    try t.expect(fx.rec.hasMessage("exited"));
}

test "a hung request times out and the server keeps working" {
    // Generous, so that the answered request below cannot miss it on a loaded machine: what
    // this checks is that the hung one times out, not how fast the other answers.
    const budget_ms = 2000;
    const fx = try Fixture.create("{\"hang_on\":\"slow\"}", &.{}, budget_ms, 3);
    defer fx.destroy();
    var buf = try newBuffer("fn slow() {}\nfn fast() {}\nslow(); fast();\n");
    defer buf.deinit(gpa);
    const path = try fx.open(1, "a.rs", &buf);
    const a = fx.arena.allocator();
    const started = Io.Clock.Timestamp.now(t.io, .awake);
    {
        const o = fx.slot.request(a, "textDocument/definition", .{ .at = .{ .path = path, .point = .init(2, 1) } });
        defer o.deinit();
        try t.expect(std.mem.indexOf(u8, try errText(o), "within 2000 ms") != null);
    }
    try t.expect(elapsedMs(started) < 10_000);
    // Sync never waits on the server. Only the syncs are timed: editing is slow in a Debug
    // build, and races the supervisor for the processor.
    var syncing_ns: i96 = 0;
    for (0..100) |_| {
        var op = buf.edit(gpa, &.{.{ .start = 0, .end = 0, .text = "x" }});
        op.deinit(gpa);
        const syncing = Io.Clock.Timestamp.now(t.io, .awake);
        fx.change(1, &buf);
        syncing_ns += syncing.durationTo(.now(t.io, .awake)).raw.nanoseconds;
    }
    try t.expect(syncing_ns < 500 * std.time.ns_per_ms);
    // A request the server answers comes back well inside the budget, not near it.
    const asking = Io.Clock.Timestamp.now(t.io, .awake);
    const o = fx.slot.request(a, "textDocument/definition", .{ .at = .{ .path = path, .point = .init(2, 9) } });
    defer o.deinit();
    try t.expect(elapsedMs(asking) < budget_ms / 4);
    try t.expectEqual(1, (try ok(o)).array.items.len);
    try t.expectEqual(0, fx.slot.report(a).pending_requests);
}

fn elapsedMs(since: Io.Clock.Timestamp) i64 {
    return since.durationTo(.now(t.io, .awake)).raw.toMilliseconds();
}

fn gaveUp(r: *Recorder) bool {
    for (r.messages.items) |m| if (m.level == .@"error") return true;
    return false;
}

test "a server that keeps failing is stopped and reported" {
    const fx = try Fixture.create("{}", &.{"--exit-at-start"}, 5000, 2);
    defer fx.destroy();
    var buf = try newBuffer("fn a() {}\n");
    defer buf.deinit(gpa);
    const path = try fx.open(1, "a.rs", &buf);
    try fx.rec.wait("giving up", gaveUp);
    const a = fx.arena.allocator();
    const status = fx.slot.report(a);
    try t.expectEqualStrings("failed", status.state);
    try t.expectEqual(2, status.restarts);
    try t.expect(std.mem.indexOf(u8, status.last_error.?, "stopped after 2 restarts") != null);
    const o = fx.slot.request(a, "textDocument/hover", .{ .at = .{ .path = path, .point = .init(0, 3) } });
    defer o.deinit();
    try t.expect(std.mem.indexOf(u8, try errText(o), "has stopped") != null);
}

// A server that answers `initialize` with an error is killed and reaped on each try: none is
// left running, and none is left a zombie.
test "servers that fail to initialize are killed and reaped" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const pid_file = try tmp.dir.realPathFileAlloc(t.io, ".", gpa);
    defer gpa.free(pid_file);
    const pids_path = try std.fs.path.join(gpa, &.{ pid_file, "pids" });
    defer gpa.free(pids_path);
    const fx = try Fixture.create("{}", &.{ "--reject-init", "--pid-file", pids_path }, 5000, 2);
    defer fx.destroy();
    var buf = try newBuffer("fn a() {}\n");
    defer buf.deinit(gpa);
    _ = try fx.open(1, "a.rs", &buf);
    try fx.rec.wait("giving up", gaveUp);
    try t.expectEqual(sup.State.failed, fx.slot.state());
    const pids = try tmp.dir.readFileAlloc(t.io, "pids", gpa, .unlimited);
    defer gpa.free(pids);
    var n: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, pids, '\n');
    while (lines.next()) |line| : (n += 1) {
        const pid = try std.fmt.parseInt(std.posix.pid_t, line, 10);
        // Signal 0 reaches a zombie as well as a running process; a reaped one is gone.
        try t.expectEqual(-1, std.c.kill(pid, @fromBackingInt(@intCast(0))));
    }
    try t.expectEqual(3, n); // The first start and two restarts.
}

test "a missing command fails at once" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", gpa);
    defer gpa.free(root);
    var rec: Recorder = .{};
    defer rec.deinit();
    var shared: sup.Shared = .{ .gpa = gpa, .io = t.io, .root = root, .timeout_ms = 500, .max_restarts = 5, .events = rec.events() };
    defer shared.deinit();
    var slot: sup.Slot = .init(.{ .language = "fake", .command = "pb-no-such-language-server" }, &shared);
    defer slot.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const path = try std.fs.path.join(a, &.{ root, "a.rs" });
    const o = slot.request(a, "textDocument/hover", .{ .at = .{ .path = path, .point = .init(0, 0) } });
    defer o.deinit();
    try t.expect(std.mem.indexOf(u8, try errText(o), "not installed") != null);
    const status = slot.report(a);
    try t.expectEqualStrings("failed", status.state);
    try t.expectEqual(0, status.restarts);
}

test "shutdown stops the process" {
    const fx = try Fixture.create("{}", &.{}, 5000, 3);
    defer fx.destroy();
    var buf = try newBuffer("fn a() {}\n");
    defer buf.deinit(gpa);
    _ = try fx.open(1, "a.rs", &buf);
    try fx.rec.wait("start", hasDiagnostics(1));
    fx.slot.shutdown();
    try t.expectEqual(sup.State.stopped, fx.slot.state());
    // Nothing starts it again.
    const o = fx.slot.request(fx.arena.allocator(), "fake/text", .{ .raw = .null });
    defer o.deinit();
    try t.expect(std.mem.endsWith(u8, try errText(o), "is not running"));
}
