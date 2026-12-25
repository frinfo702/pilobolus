//! One configured language server: a supervisor thread that starts it lazily, keeps the open
//! documents in sync with it, forwards requests, answers the server's own requests, and
//! restarts it with exponential backoff, stopping for good after too many failures. Port of
//! `Supervisor` in `crates/editor_lsp/src/manager.rs`, with what `LspManager` keeps per server
//! (`Slot`) and shares between them (`Shared`).
//!
//! Every message to a server goes through its supervisor's queue, so a request always follows
//! the `didChange` notifications sent before it. Callers wait for answers on their own threads
//! with a timeout, so a crashed or hung server never blocks anyone for longer.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const text_mod = @import("../text/root.zig");
const rope_mod = @import("../rope/rope.zig");
const query_types = @import("../protocol/query.zig");
const wire = @import("wire.zig");
const protocol = @import("protocol.zig");
const lsp_proc = @import("proc.zig");
const build_options = @import("build_options");

const BufferSnapshot = text_mod.BufferSnapshot;
const Rope = rope_mod.Rope;
const Point = rope_mod.Point;
const Reply = lsp_proc.Reply;
const field = lsp_proc.field;
pub const MessageLevel = query_types.MessageLevel;
pub const Severity = @import("../protocol/events.zig").Severity;

const log = std.log.scoped(.lsp);

/// Restarts allowed in a row; a server that ran this long counts as healthy again.
const healthy_run_ms = 60_000;
/// Versions of a document kept, to read diagnostics computed for one of them.
const history_len = 16;

/// One configured language server. Borrowed: it must outlive the slot.
pub const ServerSpec = struct {
    /// Language name (`rust`, `lua`, `python`), also sent as the LSP `languageId`.
    language: []const u8,
    command: []const u8,
    args: []const []const u8 = &.{},
    /// Files or directories marking a project root (`Cargo.toml`, `.git`).
    root_markers: []const []const u8 = &.{},
    init_options: ?Value = null,
    /// Answers to `workspace/configuration`.
    settings: ?Value = null,
};

/// Returns `markers`, appending `.git` in `arena` when it is missing.
pub fn withGitRootMarker(arena: Allocator, markers: []const []const u8) []const []const u8 {
    for (markers) |m| if (std.mem.eql(u8, m, ".git")) return markers;
    const list = arena.alloc([]const u8, markers.len + 1) catch oom();
    @memcpy(list[0..markers.len], markers);
    list[markers.len] = ".git";
    return list;
}

/// Key of an open document (the server's document id).
pub const DocKey = u64;

/// A change to open documents. It owns what it carries.
pub const DocSync = union(enum) {
    open: Open,
    change: Change,
    save: DocKey,
    close: DocKey,

    pub const Open = struct { doc: DocKey, path: []u8, language: []u8, snapshot: BufferSnapshot, masked: ?[]u8 = null };
    /// `masked` is what the server gets instead of the snapshot's text: the same lines, of
    /// the same lengths, some made comments.
    pub const Change = struct { doc: DocKey, snapshot: BufferSnapshot, masked: ?[]u8 = null };

    /// Opening `path` in `language`, with a copy of `snapshot`.
    pub fn opened(gpa: Allocator, doc: DocKey, path: []const u8, language: []const u8, snapshot: *const BufferSnapshot) DocSync {
        return .{ .open = .{
            .doc = doc,
            .path = gpa.dupe(u8, path) catch oom(),
            .language = gpa.dupe(u8, language) catch oom(),
            .snapshot = snapshot.clone(gpa),
        } };
    }

    /// A new text of `doc`: a copy of `snapshot`.
    pub fn changed(gpa: Allocator, doc: DocKey, snapshot: *const BufferSnapshot) DocSync {
        return .{ .change = .{ .doc = doc, .snapshot = snapshot.clone(gpa) } };
    }

    pub fn deinit(ev: *DocSync, gpa: Allocator) void {
        switch (ev.*) {
            .open => |*o| {
                gpa.free(o.path);
                gpa.free(o.language);
                o.snapshot.deinit(gpa);
                if (o.masked) |m| gpa.free(m);
            },
            .change => |*c| {
                c.snapshot.deinit(gpa);
                if (c.masked) |m| gpa.free(m);
            },
            .save, .close => {},
        }
    }
};

/// A diagnostic, in byte points of the text it was computed for.
pub const Diagnostic = struct {
    start: Point,
    end: Point,
    severity: Severity,
    message: []const u8,
    source: ?[]const u8 = null,
    code: ?[]const u8 = null,
};

/// A server's diagnostics for one file, replacing any earlier ones. Borrowed for the call.
pub const FileDiagnostics = struct {
    path: []const u8,
    /// The text the points refer to, for an open document (anchor them in it); null for a
    /// file that is not open (the points are in its text on disk).
    basis: ?*const BufferSnapshot,
    items: []const Diagnostic,
};

/// What servers report outside answers to requests. Called from supervisor threads.
pub const Events = struct {
    ctx: *anyopaque,
    diagnostics: *const fn (ctx: *anyopaque, language: []const u8, diagnostics: FileDiagnostics) void,
    /// `window/showMessage` (`show` set) and `window/logMessage`, and the client's own notes
    /// about servers (failures, restarts).
    message: *const fn (ctx: *anyopaque, level: MessageLevel, source: []const u8, text: []const u8, show: bool) void,
};

/// Parameters of a request, filled in by the supervisor that owns the document texts.
pub const Params = union(enum) {
    raw: Value,
    /// `textDocument` and `position` for a byte point of `path`, plus the fields of `extra`.
    at: struct { path: []const u8, point: Point, extra: Value = .null },
    /// `textDocument` for `path`, plus the fields of `extra`.
    doc: struct { path: []const u8, extra: Value = .null },
};

/// A request on its way to the supervisor, owning a copy of its parameters: its sender may
/// time out and return before it is sent.
const Request = struct {
    arena: std.heap.ArenaAllocator,
    id: i64,
    method: []const u8,
    params: Params,
    /// The queue's reference to the reply: handed on to the server, or answered and released.
    reply: *Reply,

    fn create(gpa: Allocator, id: i64, method: []const u8, params: Params, reply: *Reply) *Request {
        const r = gpa.create(Request) catch oom();
        r.* = .{ .arena = .init(gpa), .id = id, .method = undefined, .params = undefined, .reply = reply };
        const a = r.arena.allocator();
        r.method = a.dupe(u8, method) catch oom();
        r.params = switch (params) {
            .raw => |v| .{ .raw = cloneValue(a, v) },
            .at => |p| .{ .at = .{ .path = a.dupe(u8, p.path) catch oom(), .point = p.point, .extra = cloneValue(a, p.extra) } },
            .doc => |p| .{ .doc = .{ .path = a.dupe(u8, p.path) catch oom(), .extra = cloneValue(a, p.extra) } },
        };
        return r;
    }

    /// Answers with `why` (formatted) and frees the request.
    fn fail(r: *Request, gpa: Allocator, comptime fmt: []const u8, args: anytype) void {
        r.reply.fail(fmt, args);
        r.reply.release();
        r.destroy(gpa);
    }

    fn destroy(r: *Request, gpa: Allocator) void {
        r.arena.deinit();
        gpa.destroy(r);
    }
};

pub fn cloneValue(arena: Allocator, v: Value) Value {
    return switch (v) {
        .null, .bool, .integer, .float => v,
        .number_string => |s| .{ .number_string = arena.dupe(u8, s) catch oom() },
        .string => |s| .{ .string = arena.dupe(u8, s) catch oom() },
        .array => |a| blk: {
            var out: std.json.Array = .init(arena);
            for (a.items) |x| out.append(cloneValue(arena, x)) catch oom();
            break :blk .{ .array = out };
        },
        .object => |o| blk: {
            var out: std.json.ObjectMap = .empty;
            var it = o.iterator();
            while (it.next()) |kv| out.put(arena, arena.dupe(u8, kv.key_ptr.*) catch oom(), cloneValue(arena, kv.value_ptr.*)) catch oom();
            break :blk .{ .object = out };
        },
    };
}

const Cmd = union(enum) {
    sync: DocSync,
    request: *Request,
    cancel: i64,
    incoming: struct { generation: u64, msg: std.json.Parsed(Value) },
    exited: struct { generation: u64, err: ?[]u8 },
    shutdown,
};

pub const State = enum { stopped, starting, running, restarting, failed };

pub const Status = struct {
    state: State = .stopped,
    restarts: u32 = 0,
    last_error: ?[]u8 = null,
    encoding: wire.Encoding = .utf16,
};

/// What all servers share.
pub const Shared = struct {
    gpa: Allocator,
    io: Io,
    /// The workspace root; server roots are found between a file and it.
    root: []const u8,
    timeout_ms: u64,
    max_restarts: u32,
    events: Events,
    texts_lock: Io.RwLock = .init,
    /// Last synced text of each open document, to convert positions in answers.
    texts: std.StringHashMapUnmanaged(Rope) = .empty,

    /// A copy of the last synced text of `path`, if it is open.
    pub fn openText(s: *Shared, path: []const u8) ?Rope {
        s.texts_lock.lockSharedUncancelable(s.io);
        defer s.texts_lock.unlockShared(s.io);
        const r = s.texts.getPtr(path) orelse return null;
        return r.clone(s.gpa);
    }

    fn setText(s: *Shared, path: []const u8, rope: *const Rope) void {
        const copy = rope.clone(s.gpa);
        s.texts_lock.lockUncancelable(s.io);
        defer s.texts_lock.unlock(s.io);
        const e = s.texts.getOrPut(s.gpa, path) catch oom();
        if (e.found_existing) {
            e.value_ptr.deinit(s.gpa);
        } else {
            e.key_ptr.* = s.gpa.dupe(u8, path) catch oom();
        }
        e.value_ptr.* = copy;
    }

    fn removeText(s: *Shared, path: []const u8) void {
        s.texts_lock.lockUncancelable(s.io);
        defer s.texts_lock.unlock(s.io);
        var kv = s.texts.fetchRemove(path) orelse return;
        s.gpa.free(kv.key);
        kv.value.deinit(s.gpa);
    }

    pub fn deinit(s: *Shared) void {
        var it = s.texts.iterator();
        while (it.next()) |kv| {
            s.gpa.free(kv.key_ptr.*);
            kv.value_ptr.deinit(s.gpa);
        }
        s.texts.deinit(s.gpa);
    }
};

/// What a request got back.
pub const Outcome = struct {
    /// Holds the answer; released by `deinit`.
    reply: ?*Reply,
    result: union(enum) { ok: Value, err: []const u8 },

    pub fn deinit(o: Outcome) void {
        if (o.reply) |r| r.release();
    }
};

/// One configured server: its supervisor (started by the first command), the queue it reads,
/// and its status.
pub const Slot = struct {
    spec: ServerSpec,
    shared: *Shared,
    queue: lsp_proc.Queue(Cmd),
    /// Guards `thread` and `closed`.
    start_lock: Io.Mutex = .init,
    thread: ?std.Thread = null,
    /// Set by `shutdown`: no supervisor starts again.
    closed: bool = false,
    status_lock: Io.Mutex = .init,
    status: Status = .{},
    pending: std.atomic.Value(u32) = .init(0),
    next_id: std.atomic.Value(i64) = .init(1),

    pub fn init(spec: ServerSpec, shared: *Shared) Slot {
        return .{ .spec = spec, .shared = shared, .queue = .{ .gpa = shared.gpa, .io = shared.io } };
    }

    /// Queues `cmd`, starting the supervisor first if need be. Without one (the slot is shut
    /// down, or its thread cannot start), `cmd` is dropped, failing a request, and the result
    /// is false.
    pub fn send(s: *Slot, cmd: Cmd) bool {
        var c = cmd;
        s.start_lock.lockUncancelable(s.shared.io);
        defer s.start_lock.unlock(s.shared.io);
        if (!s.closed and s.thread == null) {
            s.thread = std.Thread.spawn(.{}, Supervisor.run, .{s}) catch |e| blk: {
                log.err("cannot start the {s} server thread: {t}", .{ s.spec.language, e });
                break :blk null;
            };
        }
        if (s.thread == null) {
            s.drop(&c);
            return false;
        }
        s.queue.push(c);
        return true;
    }

    pub fn sync(s: *Slot, ev: DocSync) void {
        _ = s.send(.{ .sync = ev });
    }

    /// Sends a request to the server and waits for the answer, at most the configured
    /// timeout. Texts of the client's own errors are allocated in `arena`.
    pub fn request(s: *Slot, arena: Allocator, method: []const u8, params: Params) Outcome {
        const gpa = s.shared.gpa;
        const id = s.next_id.fetchAdd(1, .monotonic);
        const reply = Reply.create(gpa, s.shared.io);
        _ = s.pending.fetchAdd(1, .monotonic);
        _ = s.send(.{ .request = Request.create(gpa, id, method, params, reply) });
        const answer = reply.wait(s.shared.timeout_ms);
        _ = s.pending.fetchSub(1, .monotonic);
        switch (answer) {
            .ok => |v| return .{ .reply = reply, .result = .{ .ok = v } },
            .err => |e| return .{ .reply = reply, .result = .{ .err = e } },
            .timeout => {
                reply.release();
                _ = s.send(.{ .cancel = id });
                const why = std.fmt.allocPrint(arena, "{s} did not answer {s} within {d} ms", .{ s.spec.command, method, s.shared.timeout_ms }) catch oom();
                return .{ .reply = null, .result = .{ .err = why } };
            },
        }
    }

    /// The status, with `last_error` copied into `arena`.
    pub fn report(s: *Slot, arena: Allocator) query_types.LspStatusReport {
        s.status_lock.lockUncancelable(s.shared.io);
        defer s.status_lock.unlock(s.shared.io);
        return .{
            .language = s.spec.language,
            .command = s.spec.command,
            .state = @tagName(s.status.state),
            .restarts = s.status.restarts,
            .pending_requests = s.pending.load(.monotonic),
            .last_error = if (s.status.last_error) |e| arena.dupe(u8, e) catch oom() else null,
        };
    }

    pub fn state(s: *Slot) State {
        s.status_lock.lockUncancelable(s.shared.io);
        defer s.status_lock.unlock(s.shared.io);
        return s.status.state;
    }

    /// The position encoding the server uses (UTF-16 until it says otherwise).
    pub fn encoding(s: *Slot) wire.Encoding {
        s.status_lock.lockUncancelable(s.shared.io);
        defer s.status_lock.unlock(s.shared.io);
        return s.status.encoding;
    }

    /// Stops the server (politely, then by force) and waits for the supervisor. Commands sent
    /// later are dropped.
    pub fn shutdown(s: *Slot) void {
        s.start_lock.lockUncancelable(s.shared.io);
        const th = s.thread;
        s.thread = null;
        s.closed = true;
        if (th != null) s.queue.push(.shutdown);
        s.start_lock.unlock(s.shared.io);
        if (th) |x| x.join();
        // What came in after `shutdown`, or from a server's threads as it was stopped.
        const rest = s.queue.drain();
        defer s.shared.gpa.free(rest);
        for (rest) |*c| s.drop(c);
    }

    pub fn deinit(s: *Slot) void {
        s.shutdown();
        s.queue.deinit();
        if (s.status.last_error) |e| s.shared.gpa.free(e);
    }

    fn drop(s: *Slot, cmd: *Cmd) void {
        const gpa = s.shared.gpa;
        switch (cmd.*) {
            .sync => |*ev| ev.deinit(gpa),
            .request => |r| r.fail(gpa, "{s} is not running", .{s.spec.command}),
            .incoming => |*m| m.msg.deinit(),
            .exited => |e| if (e.err) |x| gpa.free(x),
            .cancel, .shutdown => {},
        }
    }

    fn setState(s: *Slot, st: State, err: ?[]const u8) void {
        s.status_lock.lockUncancelable(s.shared.io);
        defer s.status_lock.unlock(s.shared.io);
        s.status.state = st;
        if (err) |e| {
            if (s.status.last_error) |old| s.shared.gpa.free(old);
            s.status.last_error = s.shared.gpa.dupe(u8, e) catch oom();
        }
    }

    /// Where a server's reader thread sends the server's own messages and its end.
    fn sink(s: *Slot) lsp_proc.Sink {
        return .{ .ctx = s, .incoming = sinkIncoming, .exited = sinkExited };
    }

    fn sinkIncoming(ctx: *anyopaque, generation: u64, msg: std.json.Parsed(Value)) void {
        const s: *Slot = @ptrCast(@alignCast(ctx));
        s.queue.push(.{ .incoming = .{ .generation = generation, .msg = msg } });
    }

    fn sinkExited(ctx: *anyopaque, generation: u64, err: ?[]const u8) void {
        const s: *Slot = @ptrCast(@alignCast(ctx));
        const copy = if (err) |e| s.shared.gpa.dupe(u8, e) catch oom() else null;
        s.queue.push(.{ .exited = .{ .generation = generation, .err = copy } });
    }
};

/// A document as the server has it.
const ServerDoc = struct {
    path: []u8,
    language: []u8,
    snapshot: BufferSnapshot,
    masked: ?[]u8 = null,
    version: i32 = 0,
    /// Recent versions, oldest first.
    history: std.ArrayList(Version) = .empty,

    const Version = struct { version: i32, snapshot: BufferSnapshot };

    /// What the server is to see.
    fn text(d: *const ServerDoc, arena: Allocator) []const u8 {
        return d.masked orelse d.snapshot.text(arena);
    }

    /// Records the current snapshot as `version`, forgetting the oldest past `history_len`.
    fn record(d: *ServerDoc, gpa: Allocator) void {
        d.history.append(gpa, .{ .version = d.version, .snapshot = d.snapshot.clone(gpa) }) catch oom();
        while (d.history.items.len > history_len) {
            var old = d.history.orderedRemove(0);
            old.snapshot.deinit(gpa);
        }
    }

    fn clearHistory(d: *ServerDoc, gpa: Allocator) void {
        for (d.history.items) |*v| v.snapshot.deinit(gpa);
        d.history.clearRetainingCapacity();
    }

    /// The text of `version` if it is still known, else the latest.
    fn snapshotOf(d: *const ServerDoc, version: ?i64) *const BufferSnapshot {
        if (version) |v| for (d.history.items) |*h| {
            if (h.version == v) return &h.snapshot;
        };
        return &d.snapshot;
    }

    fn deinit(d: *ServerDoc, gpa: Allocator) void {
        d.clearHistory(gpa);
        d.history.deinit(gpa);
        d.snapshot.deinit(gpa);
        if (d.masked) |m| gpa.free(m);
        gpa.free(d.path);
        gpa.free(d.language);
    }
};

/// A started server.
const Server = struct {
    proc: *lsp_proc.Proc,
    caps: protocol.Caps,
    started: Io.Clock.Timestamp,
    root: []u8,

    fn deinit(s: *Server, gpa: Allocator) void {
        s.proc.destroy();
        gpa.free(s.root);
    }
};

/// An empty JSON object (`.{}` would be an empty tuple, written as `[]`).
const Empty = struct {};

const Supervisor = struct {
    gpa: Allocator,
    io: Io,
    slot: *Slot,
    shared: *Shared,
    /// `lsp:<language>`, the source of messages.
    source: []u8,
    docs: std.AutoArrayHashMapUnmanaged(DocKey, ServerDoc) = .empty,
    server: ?Server = null,
    generation: u64 = 0,
    failures: u32 = 0,
    restart_at: ?Io.Clock.Timestamp = null,
    failed: bool = false,
    /// Ids of our own requests (`initialize`, `shutdown`), apart from callers' positive ones.
    own_id: i64 = -1,

    fn run(slot: *Slot) void {
        const shared = slot.shared;
        var sv: Supervisor = .{
            .gpa = shared.gpa,
            .io = shared.io,
            .slot = slot,
            .shared = shared,
            .source = std.fmt.allocPrint(shared.gpa, "lsp:{s}", .{slot.spec.language}) catch oom(),
        };
        defer sv.deinit();
        sv.loop();
        sv.stop();
    }

    fn deinit(sv: *Supervisor) void {
        for (sv.docs.values()) |*d| d.deinit(sv.gpa);
        sv.docs.deinit(sv.gpa);
        sv.gpa.free(sv.source);
    }

    fn command(sv: *const Supervisor) []const u8 {
        return sv.slot.spec.command;
    }

    fn loop(sv: *Supervisor) void {
        while (true) {
            const cmd = sv.slot.queue.pop(sv.restart_at) orelse {
                // The backoff is over.
                sv.restart_at = null;
                if (sv.docs.count() != 0) sv.start() else sv.slot.setState(.stopped, null);
                continue;
            };
            switch (cmd) {
                .shutdown => return,
                .sync => |ev| sv.onSync(ev),
                .request => |r| sv.onRequest(r),
                .cancel => |id| if (sv.server) |s| {
                    // The caller gave up: forget the request and tell the server.
                    if (s.proc.pending.take(id)) |r| {
                        r.release();
                        s.proc.send(.{ .jsonrpc = "2.0", .method = "$/cancelRequest", .params = .{ .id = id } }) catch {};
                    }
                },
                .incoming => |m| {
                    var msg = m.msg;
                    defer msg.deinit();
                    if (m.generation == sv.generation) sv.onIncoming(msg.value);
                },
                .exited => |e| {
                    defer if (e.err) |x| sv.gpa.free(x);
                    // A safeguard only: an old server's reader is joined before it is freed,
                    // so its exit is queued, and handled, before the next server starts (Rust
                    // detaches its readers, whose exits may come later).
                    if (e.generation == sv.generation and sv.server != null) sv.onExit(e.err);
                },
            }
        }
    }

    fn mayStart(sv: *const Supervisor) bool {
        return sv.server == null and !sv.failed and sv.restart_at == null;
    }

    /// Takes `ev`.
    fn onSync(sv: *Supervisor, ev: DocSync) void {
        switch (ev) {
            .open => |o| {
                sv.shared.setText(o.path, o.snapshot.asRope());
                const e = sv.docs.getOrPut(sv.gpa, o.doc) catch oom();
                if (e.found_existing) e.value_ptr.deinit(sv.gpa);
                e.value_ptr.* = .{ .path = o.path, .language = o.language, .snapshot = o.snapshot, .masked = o.masked };
                if (sv.mayStart()) {
                    sv.start();
                } else if (sv.server != null) {
                    sv.sendOpen(o.doc);
                }
            },
            .change => |c| {
                var snapshot = c.snapshot;
                const d = sv.docs.getPtr(c.doc) orelse {
                    if (c.masked) |m| sv.gpa.free(m);
                    return snapshot.deinit(sv.gpa);
                };
                if (d.masked) |m| sv.gpa.free(m);
                d.masked = c.masked;
                sv.shared.setText(d.path, snapshot.asRope());
                if (sv.server != null) {
                    sv.sendChange(c.doc, snapshot);
                } else {
                    d.snapshot.deinit(sv.gpa);
                    d.snapshot = snapshot;
                }
            },
            .save => |doc| {
                const s = sv.server orelse return;
                const include_text = s.caps.save orelse return;
                const d = sv.docs.getPtr(doc) orelse return;
                var arena_state: std.heap.ArenaAllocator = .init(sv.gpa);
                defer arena_state.deinit();
                const a = arena_state.allocator();
                const document = .{ .uri = uriOf(a, d.path) };
                if (include_text) {
                    sv.notify("textDocument/didSave", .{ .textDocument = document, .text = d.text(a) });
                } else {
                    sv.notify("textDocument/didSave", .{ .textDocument = document });
                }
            },
            .close => |doc| {
                var kv = sv.docs.fetchSwapRemove(doc) orelse return;
                defer kv.value.deinit(sv.gpa);
                sv.shared.removeText(kv.value.path);
                const s = sv.server orelse return;
                if (!s.caps.open_close) return;
                var arena_state: std.heap.ArenaAllocator = .init(sv.gpa);
                defer arena_state.deinit();
                sv.notify("textDocument/didClose", .{ .textDocument = .{ .uri = uriOf(arena_state.allocator(), kv.value.path) } });
            },
        }
    }

    fn sendOpen(sv: *Supervisor, doc: DocKey) void {
        const s = sv.server orelse return;
        const d = sv.docs.getPtr(doc) orelse return;
        d.version += 1;
        d.clearHistory(sv.gpa);
        d.record(sv.gpa);
        if (!s.caps.open_close) return;
        var arena_state: std.heap.ArenaAllocator = .init(sv.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        sv.notify("textDocument/didOpen", .{ .textDocument = .{
            .uri = uriOf(a, d.path),
            .languageId = d.language,
            .version = d.version,
            .text = d.text(a),
        } });
    }

    /// Sends what changed since the server's copy, taking `snapshot`.
    fn sendChange(sv: *Supervisor, doc: DocKey, snapshot: BufferSnapshot) void {
        const s = sv.server.?;
        const d = sv.docs.getPtr(doc).?;
        var old = d.snapshot;
        defer old.deinit(sv.gpa);
        d.snapshot = snapshot;
        if (old.version.eql(&d.snapshot.version) or s.caps.change == .none) return;
        var arena_state: std.heap.ArenaAllocator = .init(sv.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const changes: []const protocol.Change = if (d.masked) |m|
            &.{.{ .text = m }}
        else
            protocol.contentChanges(a, &old, &d.snapshot, s.caps.encoding, s.caps.change == .full);
        d.version += 1;
        d.record(sv.gpa);
        sv.notify("textDocument/didChange", .{
            .textDocument = .{ .uri = uriOf(a, d.path), .version = d.version },
            .contentChanges = changes,
        });
    }

    /// Takes `r`.
    fn onRequest(sv: *Supervisor, r: *Request) void {
        if (sv.mayStart()) sv.start();
        if (sv.failed) {
            sv.slot.status_lock.lockUncancelable(sv.io);
            defer sv.slot.status_lock.unlock(sv.io);
            const err = sv.slot.status.last_error;
            return r.fail(sv.gpa, "{s} has stopped{s}{s}", .{ sv.command(), if (err != null) ": " else "", err orelse "" });
        }
        const s = sv.server orelse return r.fail(sv.gpa, "{s} is restarting", .{sv.command()});
        defer r.destroy(sv.gpa);
        const a = r.arena.allocator();
        const params: Value = switch (r.params) {
            .raw => |v| v,
            .doc => |p| merged(a, objectOf(a, &.{.{ "textDocument", documentOf(a, p.path) }}), p.extra),
            .at => |p| blk: {
                const position = sv.positionIn(a, p.path, p.point, s.caps.encoding);
                break :blk merged(a, objectOf(a, &.{ .{ "textDocument", documentOf(a, p.path) }, .{ "position", position } }), p.extra);
            },
        };
        s.proc.request(r.id, r.method, params, r.reply);
    }

    /// `point` of `path` as an LSP position: in the open document's text, else the file's;
    /// as is when neither can be read.
    fn positionIn(sv: *Supervisor, a: Allocator, path: []const u8, point: Point, enc: wire.Encoding) Value {
        var disk: ?Rope = null;
        defer if (disk) |*d| d.deinit(sv.gpa);
        const rope: ?*const Rope = if (sv.docByPath(path)) |d| d.snapshot.asRope() else blk: {
            disk = sv.readRope(path) orelse break :blk null;
            break :blk &disk.?;
        };
        const pos: wire.Position = if (rope) |r| enc.toLsp(r, point) else .{ .line = point.row, .character = point.column };
        return objectOf(a, &.{ .{ "line", .{ .integer = pos.line } }, .{ "character", .{ .integer = pos.character } } });
    }

    fn docByPath(sv: *Supervisor, path: []const u8) ?*ServerDoc {
        for (sv.docs.values()) |*d| if (std.mem.eql(u8, d.path, path)) return d;
        return null;
    }

    fn readRope(sv: *Supervisor, path: []const u8) ?Rope {
        const bytes = Io.Dir.cwd().readFileAlloc(sv.io, path, sv.gpa, .unlimited) catch return null;
        defer sv.gpa.free(bytes);
        // As `read_to_string`, which fails on text that is not UTF-8.
        if (!std.unicode.utf8ValidateSlice(bytes)) return null;
        return Rope.fromSlice(sv.gpa, bytes);
    }

    /// Requests and notifications from the server.
    fn onIncoming(sv: *Supervisor, msg: Value) void {
        const m = field(msg, "method") orelse return;
        if (m != .string) return;
        const method = m.string;
        const params = field(msg, "params") orelse Value.null;
        if (field(msg, "id")) |id| {
            var arena_state: std.heap.ArenaAllocator = .init(sv.gpa);
            defer arena_state.deinit();
            const a = arena_state.allocator();
            const eql = std.mem.eql;
            if (eql(u8, method, "workspace/configuration")) {
                var out: std.json.Array = .init(a);
                if (field(params, "items")) |items| if (items == .array) for (items.array.items) |i| {
                    out.append(settingAt(sv.slot.spec.settings, field(i, "section"))) catch oom();
                };
                sv.respond(id, Value{ .array = out });
            } else if (eql(u8, method, "workspace/workspaceFolders")) {
                const root = if (sv.server) |s| s.root else sv.shared.root;
                sv.respond(id, .{.{ .uri = uriOf(a, root), .name = std.fs.path.basename(root) }});
            } else if (eql(u8, method, "window/workDoneProgress/create") or
                eql(u8, method, "client/registerCapability") or
                eql(u8, method, "client/unregisterCapability") or
                eql(u8, method, "workspace/diagnostic/refresh") or
                eql(u8, method, "workspace/semanticTokens/refresh") or
                eql(u8, method, "workspace/inlayHint/refresh") or
                eql(u8, method, "workspace/codeLens/refresh"))
            {
                sv.respond(id, null);
            } else if (eql(u8, method, "window/showMessageRequest")) {
                sv.messageFrom(params, true);
                sv.respond(id, null);
            } else if (eql(u8, method, "workspace/applyEdit")) {
                // Edits from servers are not applied by the core.
                sv.respond(id, .{ .applied = false, .failureReason = "pilobolus core does not apply server edits" });
            } else {
                const why = std.fmt.allocPrint(a, "{s} is not supported", .{method}) catch oom();
                sv.send(.{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = -32601, .message = why } });
            }
            return;
        }
        if (std.mem.eql(u8, method, "textDocument/publishDiagnostics")) {
            sv.onDiagnostics(params);
        } else if (std.mem.eql(u8, method, "window/showMessage")) {
            sv.messageFrom(params, true);
        } else if (std.mem.eql(u8, method, "window/logMessage")) {
            sv.messageFrom(params, false);
        }
    }

    fn messageFrom(sv: *Supervisor, params: Value, show: bool) void {
        const level: MessageLevel = if (field(params, "type")) |x| switch (x) {
            .integer => |n| switch (n) {
                1 => .@"error",
                2 => .warning,
                3 => .info,
                else => .log,
            },
            else => .log,
        } else .log;
        const text = if (field(params, "message")) |x| (if (x == .string) x.string else "") else "";
        sv.message(level, text, show);
    }

    fn message(sv: *Supervisor, level: MessageLevel, text: []const u8, show: bool) void {
        const ev = sv.shared.events;
        ev.message(ev.ctx, level, sv.source, text, show);
    }

    fn onDiagnostics(sv: *Supervisor, params: Value) void {
        var arena_state: std.heap.ArenaAllocator = .init(sv.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const uri = field(params, "uri") orelse return;
        if (uri != .string) return;
        const path = (wire.uriToPath(a, uri.string) catch oom()) orelse return;
        const enc: wire.Encoding = if (sv.server) |s| s.caps.encoding else .utf16;
        const version: ?i64 = if (field(params, "version")) |v| (if (v == .integer) v.integer else null) else null;
        const basis: ?*const BufferSnapshot = if (sv.docByPath(path)) |d| d.snapshotOf(version) else null;
        var disk: ?Rope = null;
        defer if (disk) |*d| d.deinit(sv.gpa);
        const rope: *const Rope = if (basis) |b| b.asRope() else blk: {
            disk = sv.readRope(path) orelse Rope.init(sv.gpa);
            break :blk &disk.?;
        };
        var items: std.ArrayList(Diagnostic) = .empty;
        if (field(params, "diagnostics")) |ds| if (ds == .array) for (ds.array.items) |d| {
            const range = field(d, "range") orelse continue;
            const from = enc.fromLsp(rope, field(range, "start") orelse continue) orelse continue;
            const to = enc.fromLsp(rope, field(range, "end") orelse continue) orelse continue;
            const severity: Severity = if (field(d, "severity")) |x| switch (x) {
                .integer => |n| switch (n) {
                    2 => .warning,
                    3 => .info,
                    4 => .hint,
                    else => .@"error",
                },
                else => .@"error",
            } else .@"error";
            items.append(a, .{
                .start = from,
                .end = to,
                .severity = severity,
                .message = if (field(d, "message")) |x| (if (x == .string) x.string else "") else "",
                .source = if (field(d, "source")) |x| (if (x == .string) x.string else null) else null,
                // A number (or anything else) as JSON, as Rust's `Value::to_string`.
                .code = if (field(d, "code")) |x| (if (x == .string) x.string else std.json.Stringify.valueAlloc(a, x, .{}) catch oom()) else null,
            }) catch oom();
        };
        const ev = sv.shared.events;
        ev.diagnostics(ev.ctx, sv.slot.spec.language, .{ .path = path, .basis = basis, .items = items.items });
    }

    /// The root of the server, found from the first open file (by path).
    fn findRoot(sv: *Supervisor) []const u8 {
        var first: ?[]const u8 = null;
        for (sv.docs.values()) |d| {
            if (first == null or pathLess(d.path, first.?)) first = d.path;
        }
        return rootFor(sv.gpa, sv.io, sv.shared.root, sv.slot.spec.root_markers, first);
    }

    fn start(sv: *Supervisor) void {
        sv.generation += 1;
        sv.slot.setState(.starting, null);
        switch (sv.spawn()) {
            .ok => |s| {
                sv.server = s;
                for (sv.docs.keys()) |k| sv.sendOpen(k);
                sv.slot.setState(.running, null);
                if (sv.failures > 0) {
                    const text = std.fmt.allocPrint(sv.gpa, "{s} restarted", .{sv.command()}) catch oom();
                    defer sv.gpa.free(text);
                    sv.message(.info, text, false);
                }
            },
            .not_found => {
                const text = std.fmt.allocPrint(sv.gpa, "{s} is not installed (not found in PATH)", .{sv.command()}) catch oom();
                defer sv.gpa.free(text);
                sv.giveUp(text);
            },
            .failed => |why| {
                defer sv.gpa.free(why);
                const text = std.fmt.allocPrint(sv.gpa, "{s}: {s}", .{ sv.command(), why }) catch oom();
                defer sv.gpa.free(text);
                sv.failedOnce(text);
            },
        }
    }

    const Spawned = union(enum) { ok: Server, not_found, failed: []u8 };

    fn spawn(sv: *Supervisor) Spawned {
        const spec = sv.slot.spec;
        const root = sv.gpa.dupe(u8, sv.findRoot()) catch oom();
        const argv = std.mem.concat(sv.gpa, []const u8, &.{ &.{spec.command}, spec.args }) catch oom();
        defer sv.gpa.free(argv);
        const p = lsp_proc.Proc.spawn(sv.gpa, sv.io, argv, root, spec.command, sv.slot.sink(), sv.generation) catch |e| {
            sv.gpa.free(root);
            if (e == error.FileNotFound) return .not_found;
            return .{ .failed = sv.gpa.dupe(u8, @errorName(e)) catch oom() };
        };
        var s: Server = .{ .proc = p, .caps = .{}, .started = .now(sv.io, .awake), .root = root };
        // Every failure below kills and reaps the server.
        const why = sv.initialize(&s) orelse return .{ .ok = s };
        s.deinit(sv.gpa);
        return .{ .failed = why };
    }

    /// Sends `initialize`, waiting here (commands queue meanwhile, and callers time out on
    /// their own), then `initialized`. Null when the server is ready, else why not.
    fn initialize(sv: *Supervisor, s: *Server) ?[]u8 {
        const spec = sv.slot.spec;
        var arena_state: std.heap.ArenaAllocator = .init(sv.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const root_uri = uriOf(a, s.root);
        const reply = Reply.create(sv.gpa, sv.io);
        defer reply.release();
        const id = sv.own_id;
        sv.own_id -= 1;
        s.proc.request(id, "initialize", .{
            .processId = std.c.getpid(),
            .clientInfo = .{ .name = "pilobolus", .version = build_options.version },
            .rootUri = root_uri,
            .rootPath = s.root,
            .workspaceFolders = .{.{ .uri = root_uri, .name = std.fs.path.basename(s.root) }},
            .initializationOptions = spec.init_options orelse Value.null,
            .capabilities = protocol.client_capabilities,
        }, reply);
        const timeout_ms = @max(sv.shared.timeout_ms, 10_000);
        const result = switch (reply.wait(timeout_ms)) {
            .ok => |v| v,
            .err => |e| return sv.gpa.dupe(u8, e) catch oom(),
            .timeout => return std.fmt.allocPrint(sv.gpa, "no answer to initialize within {d} s", .{timeout_ms / 1000}) catch oom(),
        };
        s.caps = protocol.parseCaps(field(result, "capabilities") orelse .null);
        {
            sv.slot.status_lock.lockUncancelable(sv.io);
            defer sv.slot.status_lock.unlock(sv.io);
            sv.slot.status.encoding = s.caps.encoding;
        }
        s.proc.send(.{ .jsonrpc = "2.0", .method = "initialized", .params = Empty{} }) catch |e|
            return sv.gpa.dupe(u8, @errorName(e)) catch oom();
        log.info("{s} started {s} in {s} ({any})", .{ sv.source, spec.command, s.root, s.caps });
        return null;
    }

    fn onExit(sv: *Supervisor, err: ?[]const u8) void {
        var s = sv.server orelse return;
        sv.server = null;
        const term = s.proc.tryWait();
        {
            const why = std.fmt.allocPrint(sv.gpa, "{s} exited", .{sv.command()}) catch oom();
            defer sv.gpa.free(why);
            s.proc.pending.failAll(why);
        }
        if (s.started.durationTo(.now(sv.io, .awake)).raw.toMilliseconds() >= healthy_run_ms) sv.failures = 0;
        // Kills it if it still runs, and reaps it, before any restart.
        s.deinit(sv.gpa);
        var text: Io.Writer.Allocating = .init(sv.gpa);
        defer text.deinit();
        text.writer.print("{s} exited", .{sv.command()}) catch oom();
        if (term) |x| text.writer.print(" ({f})", .{x}) catch oom();
        if (err) |e| text.writer.print(": {s}", .{e}) catch oom();
        sv.failedOnce(text.written());
    }

    /// Records a failure and schedules a restart, or gives up after `max_restarts`.
    fn failedOnce(sv: *Supervisor, text: []const u8) void {
        sv.failures += 1;
        const max = sv.shared.max_restarts;
        if (sv.failures > max) {
            const final = std.fmt.allocPrint(sv.gpa, "{s}; stopped after {d} restarts", .{ text, max }) catch oom();
            defer sv.gpa.free(final);
            return sv.giveUp(final);
        }
        {
            sv.slot.status_lock.lockUncancelable(sv.io);
            defer sv.slot.status_lock.unlock(sv.io);
            sv.slot.status.restarts += 1;
        }
        const backoff_ms = @min(@as(u64, 250) << @intCast(@min(sv.failures - 1, 7)), 30_000);
        sv.restart_at = lsp_proc.deadlineIn(sv.io, backoff_ms);
        sv.slot.setState(.restarting, text);
        const note = std.fmt.allocPrint(sv.gpa, "{s}; restarting in {d} ms", .{ text, backoff_ms }) catch oom();
        defer sv.gpa.free(note);
        sv.message(.warning, note, false);
    }

    fn giveUp(sv: *Supervisor, text: []const u8) void {
        sv.failed = true;
        sv.restart_at = null;
        sv.slot.setState(.failed, text);
        sv.message(.@"error", text, true);
    }

    /// Asks the server to shut down and exit, waits a little, then kills it.
    fn stop(sv: *Supervisor) void {
        var s = sv.server orelse return sv.slot.setState(.stopped, null);
        sv.server = null;
        const reply = Reply.create(sv.gpa, sv.io);
        s.proc.request(sv.own_id, "shutdown", null, reply);
        _ = reply.wait(500);
        reply.release();
        s.proc.send(.{ .jsonrpc = "2.0", .method = "exit" }) catch {};
        s.proc.closeInput();
        const deadline = lsp_proc.deadlineIn(sv.io, 500);
        while (s.proc.tryWait() == null and deadline.untilNow(sv.io).raw.nanoseconds < 0) {
            Io.Clock.Duration.sleep(.{ .raw = .fromMilliseconds(5), .clock = .awake }, sv.io) catch break;
        }
        const why = std.fmt.allocPrint(sv.gpa, "{s} stopped", .{sv.command()}) catch oom();
        defer sv.gpa.free(why);
        s.proc.pending.failAll(why);
        // Past the deadline, this kills it.
        s.deinit(sv.gpa);
        sv.slot.setState(.stopped, null);
    }

    fn send(sv: *Supervisor, msg: anytype) void {
        const s = sv.server orelse return;
        s.proc.send(msg) catch {};
    }

    fn notify(sv: *Supervisor, method: []const u8, params: anytype) void {
        sv.send(.{ .jsonrpc = "2.0", .method = method, .params = params });
    }

    fn respond(sv: *Supervisor, id: Value, result: anytype) void {
        sv.send(.{ .jsonrpc = "2.0", .id = id, .result = result });
    }
};

/// The settings at a dotted `section` (all of them for none); failing that, the setting named
/// by the whole section.
fn settingAt(settings: ?Value, section: ?Value) Value {
    const all = settings orelse return .null;
    const name = if (section) |x| (if (x == .string) x.string else "") else "";
    if (name.len == 0) return all;
    var v = all;
    var parts = std.mem.splitScalar(u8, name, '.');
    while (parts.next()) |part| {
        v = field(v, part) orelse return field(all, name) orelse .null;
    }
    return v;
}

/// The nearest ancestor of `file` holding one of `markers`, not above the workspace `ws`;
/// else `ws`.
fn rootFor(gpa: Allocator, io: Io, ws: []const u8, markers: []const []const u8, file: ?[]const u8) []const u8 {
    var dir = std.fs.path.dirname(file orelse return ws);
    while (dir) |d| : (dir = std.fs.path.dirname(d)) {
        if (!pathStartsWith(d, ws)) break;
        for (markers) |m| {
            const marker = std.fs.path.join(gpa, &.{ d, m }) catch oom();
            defer gpa.free(marker);
            if (Io.Dir.cwd().statFile(io, marker, .{})) |_| return d else |_| {}
        }
    }
    return ws;
}

fn uriOf(a: Allocator, path: []const u8) []const u8 {
    return wire.pathToUri(a, path) catch oom();
}

fn documentOf(a: Allocator, path: []const u8) Value {
    return objectOf(a, &.{.{ "uri", .{ .string = uriOf(a, path) } }});
}

fn objectOf(a: Allocator, fields: []const struct { []const u8, Value }) Value {
    var o: std.json.ObjectMap = .empty;
    for (fields) |f| o.put(a, f[0], f[1]) catch oom();
    return .{ .object = o };
}

/// `into` with the fields of `extra` added (replacing any of the same name).
fn merged(a: Allocator, into: Value, extra: Value) Value {
    var out = into;
    if (extra == .object) {
        var it = extra.object.iterator();
        while (it.next()) |kv| out.object.put(a, kv.key_ptr.*, kv.value_ptr.*) catch oom();
    }
    return out;
}

/// Whether `a` sorts before `b` as Rust orders paths: by component, so `a/b` comes before
/// `a-b` (byte order would put it after).
fn pathLess(a: []const u8, b: []const u8) bool {
    var ia = std.mem.tokenizeScalar(u8, a, '/');
    var ib = std.mem.tokenizeScalar(u8, b, '/');
    while (true) {
        const x = ia.next() orelse return ib.next() != null;
        const y = ib.next() orelse return false;
        switch (std.mem.order(u8, x, y)) {
            .lt => return true,
            .gt => return false,
            .eq => {},
        }
    }
}

/// Whether `path` is `base` or under it, by component (`/w/ab` is not under `/w/a`).
fn pathStartsWith(path: []const u8, base: []const u8) bool {
    if (!std.mem.startsWith(u8, path, base)) return false;
    return path.len == base.len or std.mem.endsWith(u8, base, "/") or path[base.len] == '/';
}

const t = std.testing;

test "paths order and nest by component" {
    try t.expect(pathLess("/w/a/b", "/w/a-b"));
    try t.expect(!pathLess("/w/a-b", "/w/a/b"));
    try t.expect(pathLess("/w/a", "/w/a/b"));
    try t.expect(!pathLess("/w/a", "/w/a"));
    try t.expect(pathStartsWith("/w/a/b", "/w/a"));
    try t.expect(pathStartsWith("/w/a", "/w/a"));
    try t.expect(!pathStartsWith("/w/ab", "/w/a"));
    try t.expect(pathStartsWith("/w", "/"));
}

test "settings are found by dotted section, else by the whole name" {
    const a = t.allocator;
    const parsed = try std.json.parseFromSlice(Value, a, "{\"a\":{\"b\":1},\"x.y\":2}", .{});
    defer parsed.deinit();
    const all = parsed.value;
    try t.expectEqual(1, settingAt(all, .{ .string = "a.b" }).integer);
    try t.expectEqual(2, settingAt(all, .{ .string = "x.y" }).integer);
    try t.expectEqual(Value.null, settingAt(all, .{ .string = "a.c" }));
    try t.expectEqual(2, settingAt(all, null).object.count());
    try t.expectEqual(2, settingAt(all, .{ .string = "" }).object.count());
    try t.expectEqual(Value.null, settingAt(null, null));
}

test "the root is the nearest marked directory inside the workspace" {
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "ws/sub/.git/x");
    try tmp.dir.createDirPath(t.io, "ws/sub/x");
    try tmp.dir.createDirPath(t.io, "ws/other");
    // A marker above the workspace does not count.
    try tmp.dir.createDirPath(t.io, ".git");
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(base);
    const ws = try std.fs.path.join(a, &.{ base, "ws" });
    defer a.free(ws);
    const file = try std.fs.path.join(a, &.{ ws, "sub/x/a.rs" });
    defer a.free(file);
    const other = try std.fs.path.join(a, &.{ ws, "other/a.rs" });
    defer a.free(other);
    const markers: []const []const u8 = &.{ "Cargo.toml", ".git" };
    const sub = try std.fs.path.join(a, &.{ ws, "sub" });
    defer a.free(sub);
    try t.expectEqualStrings(sub, rootFor(a, t.io, ws, markers, file));
    try t.expectEqualStrings(ws, rootFor(a, t.io, ws, markers, other));
    try t.expectEqualStrings(ws, rootFor(a, t.io, ws, markers, null));
    try t.expectEqualStrings(ws, rootFor(a, t.io, ws, &.{}, file));
}

test "a document remembers its recent versions" {
    const a = t.allocator;
    var buf: text_mod.Buffer = .init(a, .local, try .init(1), "v1");
    defer buf.deinit(a);
    var d: ServerDoc = .{ .path = try a.dupe(u8, "/a"), .language = try a.dupe(u8, "x"), .snapshot = buf.snapshot.clone(a) };
    defer d.deinit(a);
    d.version = 1;
    d.record(a);
    for (2..21) |v| {
        var num: [8]u8 = undefined;
        var op = buf.edit(a, &.{.{ .start = 1, .end = buf.snapshot.len(), .text = try std.fmt.bufPrint(&num, "{d}", .{v}) }});
        op.deinit(a);
        d.snapshot.deinit(a);
        d.snapshot = buf.snapshot.clone(a);
        d.version = @intCast(v);
        d.record(a);
    }
    try t.expectEqual(history_len, d.history.items.len);
    try t.expectEqual(5, d.history.items[0].version);
    var arena_state: std.heap.ArenaAllocator = .init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try t.expectEqualStrings("v7", d.snapshotOf(7).text(arena));
    // Forgotten or unknown: the latest.
    try t.expectEqualStrings("v20", d.snapshotOf(4).text(arena));
    try t.expectEqualStrings("v20", d.snapshotOf(null).text(arena));
}
