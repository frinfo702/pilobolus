//! The plumbing between the client and a language server process: answers to requests that
//! callers wait for with a timeout, the queue of commands a supervisor runs in order, and the
//! process itself with the thread that reads what it says. Ported from the parts of
//! `crates/editor_lsp/src/manager.rs` that are channels, `Child` and threads in Rust.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const wire = @import("wire.zig");

const log = std.log.scoped(.lsp);

/// What a request got back.
pub const Answer = union(enum) {
    /// The `result` (`null` when absent), valid until the reply is released.
    ok: Value,
    /// Why there is no result: the server's error message, or the client's.
    err: []const u8,
    timeout,
};

/// The answer to one request, set once and waited for by whoever sent it. Two holders share
/// it: the sender, and whichever table or thread will answer. A sender that gives up after
/// its timeout releases its part while the answer may still arrive.
pub const Reply = struct {
    gpa: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    refs: std.atomic.Value(u32) = .init(2),
    answer: ?union(enum) { ok: std.json.Parsed(Value), err: []u8 } = null,

    /// A reply with two holders.
    pub fn create(gpa: Allocator, io: Io) *Reply {
        const r = gpa.create(Reply) catch oom();
        r.* = .{ .gpa = gpa, .io = io };
        return r;
    }

    pub fn release(r: *Reply) void {
        if (r.refs.fetchSub(1, .acq_rel) != 1) return;
        if (r.answer) |*a| switch (a.*) {
            .ok => |*p| p.deinit(),
            .err => |e| r.gpa.free(e),
        };
        r.gpa.destroy(r);
    }

    /// Answers with `msg`'s result (or its error), taking `msg`; a second answer is dropped.
    pub fn resolve(r: *Reply, msg: std.json.Parsed(Value)) void {
        var m = msg;
        if (field(m.value, "error")) |e| {
            const text = if (field(e, "message")) |x| (if (x == .string) x.string else "error") else "error";
            r.fail("{s}", .{text});
            m.deinit();
            return;
        }
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        if (r.answer != null) {
            m.deinit();
            return;
        }
        r.answer = .{ .ok = m };
        r.cond.broadcast(r.io);
    }

    /// Answers with an error message; a second answer is dropped.
    pub fn fail(r: *Reply, comptime fmt: []const u8, args: anytype) void {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        if (r.answer != null) return;
        r.answer = .{ .err = std.fmt.allocPrint(r.gpa, fmt, args) catch oom() };
        r.cond.broadcast(r.io);
    }

    /// Waits up to `timeout_ms` (forever when null).
    pub fn wait(r: *Reply, timeout_ms: ?u64) Answer {
        const deadline: Io.Timeout = if (timeout_ms) |ms| .{ .deadline = deadlineIn(r.io, ms) } else .none;
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        while (r.answer == null) {
            r.cond.waitTimeout(r.io, &r.mutex, deadline) catch return .timeout;
        }
        return switch (r.answer.?) {
            .ok => |p| .{ .ok = field(p.value, "result") orelse .null },
            .err => |e| .{ .err = e },
        };
    }
};

pub fn deadlineIn(io: Io, ms: u64) Io.Clock.Timestamp {
    return Io.Clock.Timestamp.now(io, .awake).addDuration(.{ .raw = .fromMilliseconds(@intCast(ms)), .clock = .awake });
}

pub fn field(v: Value, name: []const u8) ?Value {
    return if (v == .object) v.object.get(name) else null;
}

/// Requests sent to a server and not yet answered, by id. Holds one reference to each reply.
pub const Pending = struct {
    gpa: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    map: std.AutoHashMapUnmanaged(i64, *Reply) = .empty,

    pub fn insert(p: *Pending, id: i64, reply: *Reply) void {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        const old = p.map.fetchPut(p.gpa, id, reply) catch oom();
        if (old) |kv| {
            kv.value.fail("request {d} was sent again", .{id});
            kv.value.release();
        }
    }

    /// The reply waiting for `id`, now the caller's to answer and release.
    pub fn take(p: *Pending, id: i64) ?*Reply {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        return if (p.map.fetchRemove(id)) |kv| kv.value else null;
    }

    /// Fails every waiting request with `text`.
    pub fn failAll(p: *Pending, text: []const u8) void {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        var it = p.map.valueIterator();
        while (it.next()) |r| {
            r.*.fail("{s}", .{text});
            r.*.release();
        }
        p.map.clearRetainingCapacity();
    }

    pub fn deinit(p: *Pending) void {
        p.failAll("the client stopped");
        p.map.deinit(p.gpa);
    }
};

/// A queue of `T`, taken in order by one thread.
pub fn Queue(comptime T: type) type {
    return struct {
        gpa: Allocator,
        io: Io,
        mutex: Io.Mutex = .init,
        cond: Io.Condition = .init,
        items: std.ArrayList(T) = .empty,
        head: usize = 0,

        const Self = @This();

        pub fn push(q: *Self, item: T) void {
            q.mutex.lockUncancelable(q.io);
            defer q.mutex.unlock(q.io);
            q.items.append(q.gpa, item) catch oom();
            q.cond.signal(q.io);
        }

        /// The next item, waiting for one until `deadline` (forever when null); null when the
        /// deadline passes first.
        pub fn pop(q: *Self, deadline: ?Io.Clock.Timestamp) ?T {
            q.mutex.lockUncancelable(q.io);
            defer q.mutex.unlock(q.io);
            while (q.head == q.items.items.len) {
                const timeout: Io.Timeout = if (deadline) |d| .{ .deadline = d } else .none;
                q.cond.waitTimeout(q.io, &q.mutex, timeout) catch return null;
            }
            const item = q.items.items[q.head];
            q.head += 1;
            if (q.head == q.items.items.len) {
                q.items.clearRetainingCapacity();
                q.head = 0;
            }
            return item;
        }

        /// The items not taken; the queue is left empty.
        pub fn drain(q: *Self) []T {
            q.mutex.lockUncancelable(q.io);
            defer q.mutex.unlock(q.io);
            const out = q.gpa.dupe(T, q.items.items[q.head..]) catch oom();
            q.items.clearRetainingCapacity();
            q.head = 0;
            return out;
        }

        pub fn deinit(q: *Self) void {
            q.items.deinit(q.gpa);
        }
    };
}

/// Where a server's reader thread sends what is not an answer: the server's own requests
/// and notifications, and its end. `generation` tells a restarted server's messages from
/// those of the one before it.
pub const Sink = struct {
    ctx: *anyopaque,
    /// Takes `msg`.
    incoming: *const fn (ctx: *anyopaque, generation: u64, msg: std.json.Parsed(Value)) void,
    /// `err` is borrowed.
    exited: *const fn (ctx: *anyopaque, generation: u64, err: ?[]const u8) void,
};

/// How a process ended, as Rust's `ExitStatus` shows it.
pub const Term = union(enum) {
    exited: u8,
    signal: u8,

    pub fn format(term: Term, w: *Io.Writer) Io.Writer.Error!void {
        switch (term) {
            .exited => |code| try w.print("exit status: {d}", .{code}),
            .signal => |sig| {
                try w.print("signal: {d}", .{sig});
                if (signalName(sig)) |name| try w.print(" (SIG{s})", .{name});
            },
        }
    }

    fn fromWaitStatus(status: c_int) ?Term {
        const s: u32 = @bitCast(status);
        const sig: u8 = @intCast(s & 0x7f);
        if (sig == 0) return .{ .exited = @intCast((s >> 8) & 0xff) };
        if (sig == 0x7f) return null; // Stopped, not ended.
        return .{ .signal = sig };
    }
};

fn signalName(sig: u8) ?[]const u8 {
    return switch (sig) {
        1 => "HUP",
        2 => "INT",
        3 => "QUIT",
        6 => "ABRT",
        9 => "KILL",
        11 => "SEGV",
        13 => "PIPE",
        15 => "TERM",
        else => null,
    };
}

/// A running language server: its pipes, its requests waiting for answers, and the threads
/// reading its output and its errors. `destroy` kills it if it still runs, reaps it, and
/// joins the threads, on every path.
///
/// The server leads its own process group, and `destroy` kills the group: a child it started
/// (a build, a proc-macro server) may hold its stdout, and the reader would never see the end
/// of it. Rust detaches its readers instead; here they borrow the `Proc`, so they must end
/// before it is freed. A descendant that leaves the group (a daemon) can still block that.
pub const Proc = struct {
    gpa: Allocator,
    io: Io,
    pid: std.posix.pid_t,
    /// Set once reaped.
    term: ?Term = null,
    reaped: bool = false,
    stdin: Io.File,
    input_open: bool = true,
    stdout: Io.File,
    stderr: Io.File,
    writer: Io.File.Writer,
    write_buf: [8192]u8 = undefined,
    pending: Pending,
    reader: ?std.Thread = null,
    errors: ?std.Thread = null,
    sink: Sink,
    generation: u64,
    label: []u8,

    pub const SpawnError = std.process.SpawnError || std.Thread.SpawnError;

    /// Starts `argv` in `cwd` with piped standard streams. `label` names the server in logs.
    pub fn spawn(gpa: Allocator, io: Io, argv: []const []const u8, cwd: []const u8, label: []const u8, sink: Sink, generation: u64) SpawnError!*Proc {
        const child = try std.process.spawn(io, .{
            .argv = argv,
            .cwd = .{ .path = cwd },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = 0,
        });
        const p = gpa.create(Proc) catch oom();
        p.* = .{
            .gpa = gpa,
            .io = io,
            .pid = child.id.?,
            .stdin = child.stdin.?,
            .stdout = child.stdout.?,
            .stderr = child.stderr.?,
            .writer = undefined,
            .pending = .{ .gpa = gpa, .io = io },
            .sink = sink,
            .generation = generation,
            .label = gpa.dupe(u8, label) catch oom(),
        };
        p.writer = p.stdin.writerStreaming(io, &p.write_buf);
        errdefer p.destroy();
        p.reader = try std.Thread.spawn(.{}, readLoop, .{p});
        p.errors = try std.Thread.spawn(.{}, errorLoop, .{p});
        return p;
    }

    /// Writes one message to the server. `send` and `request` are for one thread at a time
    /// (the supervisor's): they share the write buffer.
    pub fn send(p: *Proc, msg: anytype) Io.Writer.Error!void {
        try wire.writeMessage(&p.writer.interface, p.gpa, msg);
    }

    /// Sends a request whose answer goes to `reply` (which takes one reference). On a write
    /// error the reply is failed instead. `params` of `null` are left out.
    pub fn request(p: *Proc, id: i64, method: []const u8, params: anytype, reply: *Reply) void {
        p.pending.insert(id, reply);
        const sent = if (@TypeOf(params) == @TypeOf(null))
            p.send(.{ .jsonrpc = "2.0", .id = id, .method = method })
        else
            p.send(.{ .jsonrpc = "2.0", .id = id, .method = method, .params = params });
        sent catch |e| {
            if (p.pending.take(id)) |r| {
                r.fail("cannot write to {s}: {t}", .{ p.label, e });
                r.release();
            }
        };
    }

    /// Reaps the process if it has ended, without waiting.
    pub fn tryWait(p: *Proc) ?Term {
        if (!p.reaped) {
            var status: c_int = 0;
            if (std.c.waitpid(p.pid, &status, std.c.W.NOHANG) == p.pid) {
                p.reaped = true;
                p.term = Term.fromWaitStatus(status);
            }
        }
        return p.term;
    }

    /// Closes the server's input (a server exits at the end of it).
    pub fn closeInput(p: *Proc) void {
        if (!p.input_open) return;
        p.stdin.close(p.io);
        p.input_open = false;
    }

    pub fn destroy(p: *Proc) void {
        // A group's id is not reused while any member is left. Once all are gone it could be,
        // in the moment between a caller's `tryWait` reaping the leader and this call.
        _ = std.c.kill(-p.pid, .KILL);
        if (p.tryWait() == null and !p.reaped) {
            var status: c_int = 0;
            _ = std.c.waitpid(p.pid, &status, 0);
            p.reaped = true;
            p.term = Term.fromWaitStatus(status);
        }
        // The pipes' other ends are closed now: the threads see the end of their streams.
        if (p.reader) |th| th.join();
        if (p.errors) |th| th.join();
        p.closeInput();
        p.stdout.close(p.io);
        p.stderr.close(p.io);
        p.pending.deinit();
        p.gpa.free(p.label);
        p.gpa.destroy(p);
    }

    /// Hands answers to their replies and everything else to the sink; at the end, fails
    /// what is still waiting and reports the exit.
    fn readLoop(p: *Proc) void {
        var buf: [64 << 10]u8 = undefined;
        var r = p.stdout.readerStreaming(p.io, &buf);
        const err: ?wire.ReadError = while (true) {
            var msg = (wire.readMessage(&r.interface, p.gpa) catch |e| break e) orelse break null;
            if (field(msg.value, "method") != null) {
                p.sink.incoming(p.sink.ctx, p.generation, msg);
                continue;
            }
            const id = field(msg.value, "id") orelse {
                msg.deinit();
                continue;
            };
            const reply = if (id == .integer) p.pending.take(id.integer) else null;
            if (reply) |rp| {
                rp.resolve(msg);
                rp.release();
            } else msg.deinit();
        };
        // Nobody will answer these now (initialize included).
        p.pending.failAll("the server exited");
        const text: ?[]const u8 = if (err) |e| wire.describe(e) else null;
        p.sink.exited(p.sink.ctx, p.generation, text);
    }

    /// Logs what the server writes to its standard error, line by line.
    fn errorLoop(p: *Proc) void {
        var buf: [4096]u8 = undefined;
        var r = p.stderr.readerStreaming(p.io, &buf);
        while (true) {
            const line = r.interface.takeDelimiter('\n') catch |e| switch (e) {
                // A line longer than the buffer: log it in pieces.
                error.StreamTooLong => {
                    const piece = r.interface.buffered();
                    log.debug("{s} stderr: {s}", .{ p.label, piece });
                    r.interface.toss(piece.len);
                    continue;
                },
                else => return,
            } orelse return;
            log.debug("{s} stderr: {s}", .{ p.label, std.mem.trimEnd(u8, line, "\r") });
        }
    }
};

const t = std.testing;
const fake_path = @import("build_options").fake_lsp;

/// Records what a sink receives.
const Recorder = struct {
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    methods: std.ArrayList([]u8) = .empty,
    exits: usize = 0,
    exit_error: ?[]u8 = null,

    fn sink(r: *Recorder) Sink {
        return .{ .ctx = r, .incoming = incoming, .exited = exited };
    }

    fn incoming(ctx: *anyopaque, _: u64, msg: std.json.Parsed(Value)) void {
        const r: *Recorder = @ptrCast(@alignCast(ctx));
        var m = msg;
        defer m.deinit();
        r.mutex.lockUncancelable(t.io);
        defer r.mutex.unlock(t.io);
        r.methods.append(t.allocator, t.allocator.dupe(u8, field(m.value, "method").?.string) catch oom()) catch oom();
        r.cond.broadcast(t.io);
    }

    fn exited(ctx: *anyopaque, _: u64, err: ?[]const u8) void {
        const r: *Recorder = @ptrCast(@alignCast(ctx));
        r.mutex.lockUncancelable(t.io);
        defer r.mutex.unlock(t.io);
        r.exits += 1;
        if (err) |e| r.exit_error = t.allocator.dupe(u8, e) catch oom();
        r.cond.broadcast(t.io);
    }

    fn waitExit(r: *Recorder) !void {
        r.mutex.lockUncancelable(t.io);
        defer r.mutex.unlock(t.io);
        const deadline = deadlineIn(t.io, 5000);
        while (r.exits == 0) r.cond.waitTimeout(t.io, &r.mutex, .{ .deadline = deadline }) catch return error.Timeout;
    }

    fn deinit(r: *Recorder) void {
        for (r.methods.items) |m| t.allocator.free(m);
        r.methods.deinit(t.allocator);
        if (r.exit_error) |e| t.allocator.free(e);
    }
};

test "requests are answered, and the rest goes to the sink" {
    var rec: Recorder = .{};
    defer rec.deinit();
    const p = try Proc.spawn(t.allocator, t.io, &.{fake_path}, ".", "fake", rec.sink(), 1);
    defer p.destroy();
    const init = Reply.create(t.allocator, t.io);
    defer init.release();
    p.request(-1, "initialize", .{ .capabilities = .{} }, init);
    const caps = switch (init.wait(5000)) {
        .ok => |v| v,
        else => return error.TestUnexpectedResult,
    };
    try t.expectEqualStrings("utf-16", field(field(caps, "capabilities").?, "positionEncoding").?.string);
    try p.send(.{ .jsonrpc = "2.0", .method = "initialized", .params = .{} });
    // A request the server never gets an answer to.
    const unknown = Reply.create(t.allocator, t.io);
    defer unknown.release();
    p.request(2, "unknown/method", .{}, unknown);
    try t.expectEqual(Value.null, unknown.wait(5000).ok);
    const never = Reply.create(t.allocator, t.io);
    try t.expectEqual(Answer.timeout, never.wait(1));
    never.release();
    never.release();
    // Shut down: the reader reports the end, once.
    const shut = Reply.create(t.allocator, t.io);
    defer shut.release();
    p.request(3, "shutdown", null, shut);
    try t.expectEqual(Value.null, shut.wait(5000).ok);
    try p.send(.{ .jsonrpc = "2.0", .method = "exit" });
    try rec.waitExit();
    try t.expectEqual(1, rec.exits);
    try t.expectEqual(null, rec.exit_error);
    // A notification, and the server's own request, in order.
    try t.expectEqual(2, rec.methods.items.len);
    try t.expectEqualStrings("window/logMessage", rec.methods.items[0]);
    try t.expectEqualStrings("workspace/configuration", rec.methods.items[1]);
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("exit status: 0", try std.fmt.bufPrint(&buf, "{f}", .{try waitTerm(p)}));
}

fn waitTerm(p: *Proc) !Term {
    for (0..1000) |_| {
        if (p.tryWait()) |term| return term;
        try Io.Clock.Duration.sleep(.{ .raw = .fromMilliseconds(5), .clock = .awake }, t.io);
    }
    return error.Timeout;
}

test "waiting requests fail when the server dies, and errors are messages" {
    {
        var rec: Recorder = .{};
        defer rec.deinit();
        const p = try Proc.spawn(t.allocator, t.io, &.{ fake_path, "--reject-init" }, ".", "fake", rec.sink(), 1);
        defer p.destroy();
        const init = Reply.create(t.allocator, t.io);
        defer init.release();
        p.request(-1, "initialize", .{}, init);
        try t.expectEqualStrings("bad root", init.wait(5000).err);
    }
    var rec: Recorder = .{};
    defer rec.deinit();
    const p = try Proc.spawn(t.allocator, t.io, &.{fake_path}, ".", "fake", rec.sink(), 7);
    defer p.destroy();
    const init = Reply.create(t.allocator, t.io);
    defer init.release();
    p.request(-1, "initialize", .{ .initializationOptions = .{ .crash_on = "boom", .hang_on = "wait" } }, init);
    try t.expect(init.wait(5000) == .ok);
    try p.send(.{ .jsonrpc = "2.0", .method = "textDocument/didOpen", .params = .{ .textDocument = .{ .uri = "file:///w/a.rs", .version = 1, .text = "wait boom" } } });
    const hung = Reply.create(t.allocator, t.io);
    defer hung.release();
    p.request(2, "textDocument/definition", .{ .textDocument = .{ .uri = "file:///w/a.rs" }, .position = .{ .line = 0, .character = 1 } }, hung);
    try t.expectEqual(Answer.timeout, hung.wait(100));
    const crash = Reply.create(t.allocator, t.io);
    defer crash.release();
    p.request(3, "textDocument/definition", .{ .textDocument = .{ .uri = "file:///w/a.rs" }, .position = .{ .line = 0, .character = 6 } }, crash);
    try t.expectEqualStrings("the server exited", crash.wait(5000).err);
    try t.expectEqualStrings("the server exited", hung.wait(5000).err);
    try rec.waitExit();
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("exit status: 3", try std.fmt.bufPrint(&buf, "{f}", .{try waitTerm(p)}));
    // Writing to a dead server fails the request at once.
    const late = Reply.create(t.allocator, t.io);
    defer late.release();
    p.request(4, "shutdown", null, late);
    try t.expect(std.mem.startsWith(u8, late.wait(5000).err, "cannot write to fake: "));
    try t.expectEqualStrings("signal: 9 (SIGKILL)", try std.fmt.bufPrint(&buf, "{f}", .{Term{ .signal = 9 }}));
    try t.expectEqual(Term{ .signal = 15 }, Term.fromWaitStatus(15).?);
}

test "destroying a server ends the children holding its output" {
    var rec: Recorder = .{};
    defer rec.deinit();
    // `sleep` inherits the pipes, and outlives the server unless the group is killed.
    const p = try Proc.spawn(t.allocator, t.io, &.{ "/bin/sh", "-c", "sleep 30 & exec \"$0\"", fake_path }, ".", "fake", rec.sink(), 1);
    const init = Reply.create(t.allocator, t.io);
    defer init.release();
    p.request(-1, "initialize", .{}, init);
    try t.expect(init.wait(5000) == .ok);
    const start = Io.Clock.Timestamp.now(t.io, .awake);
    p.destroy();
    try t.expect(start.durationTo(.now(t.io, .awake)).raw.toMilliseconds() < 5000);
    try t.expectEqual(1, rec.exits);
}

test "a broken stream ends the server with the reason" {
    var rec: Recorder = .{};
    defer rec.deinit();
    const p = try Proc.spawn(t.allocator, t.io, &.{ "/bin/sh", "-c", "printf 'no colon\\r\\n\\r\\n'; sleep 30" }, ".", "bad", rec.sink(), 1);
    defer p.destroy();
    try rec.waitExit();
    try t.expectEqualStrings("malformed header", rec.exit_error.?);
}

test "a reply keeps its first answer" {
    const r = Reply.create(t.allocator, t.io);
    r.fail("first {d}", .{1});
    r.fail("second", .{});
    try t.expectEqualStrings("first 1", r.wait(0).err);
    r.release();
    r.release();
}

test "the queue hands items over in order and times out" {
    var q: Queue(u32) = .{ .gpa = t.allocator, .io = t.io };
    defer q.deinit();
    q.push(1);
    q.push(2);
    try t.expectEqual(1, q.pop(null));
    q.push(3);
    try t.expectEqual(2, q.pop(null));
    try t.expectEqual(3, q.pop(deadlineIn(t.io, 0)));
    try t.expectEqual(null, q.pop(deadlineIn(t.io, 10)));
    q.push(4);
    const rest = q.drain();
    defer t.allocator.free(rest);
    try t.expectEqualSlices(u32, &.{4}, rest);
    try t.expectEqual(null, q.pop(deadlineIn(t.io, 0)));
}
