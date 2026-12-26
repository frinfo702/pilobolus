//! Background services the server uses without holding its lock: the workspace index, the
//! language servers, the query engine on top of them, and the message history. Port of
//! `crates/editor_server/src/services.rs`.
//!
//! The server (under its lock) only snapshots what a query needs — the open documents and
//! their versions — into a `QueryContext`; `Services.runQuery` then runs on another thread,
//! so a slow query never delays input.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const clock = @import("../clock/clock.zig");
const rope_mod = @import("../rope/rope.zig");
const chars = @import("../unicode/chars.zig");
const protocol = @import("../protocol/root.zig");
const index_mod = @import("../index/index.zig");
const iq = @import("../index/query.zig");
const lang = @import("../index/lang.zig");
const store = @import("../index/store.zig");
const scan = @import("../index/scan.zig");
const names = @import("../index/names.zig");
const sup = @import("../lsp/supervisor.zig");
const lsp_manager = @import("../lsp/manager.zig");
const LanguageId = @import("../core/syntax/syntax.zig").LanguageId;

const Rope = rope_mod.Rope;
const Q = protocol.query;
const DocumentId = protocol.view.DocumentId;
const MessageLevel = Q.MessageLevel;
const EditorMessage = Q.EditorMessage;
const Hit = iq.Hit;
const Overlay = iq.Overlay;
const SymbolKind = lang.SymbolKind;
const IndexHandle = index_mod.Handle;

const log = std.log.scoped(.server);

/// Where new messages and other events go besides the history (subscribed clients).
pub const EventSink = struct {
    ctx: *anyopaque,
    /// The event is borrowed for the call.
    func: *const fn (ctx: *anyopaque, event: protocol.events.Event) void,
};

/// The server's message history (API-08), with an optional sink for subscribers.
pub const MessageLog = struct {
    gpa: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    next_seq: u64 = 1,
    /// The newest messages, oldest first from `head`, wrapping around.
    ring: []EditorMessage,
    head: usize = 0,
    len: usize = 0,
    sink_lock: Io.RwLock = .init,
    sink: ?EventSink = null,

    /// A log keeping the `cap` newest messages.
    pub fn init(gpa: Allocator, io: Io, cap: usize) MessageLog {
        return .{ .gpa = gpa, .io = io, .ring = gpa.alloc(EditorMessage, @max(cap, 1)) catch oom() };
    }

    pub fn deinit(l: *MessageLog) void {
        for (0..l.len) |i| l.freeEntry(&l.ring[(l.head + i) % l.ring.len]);
        l.gpa.free(l.ring);
    }

    fn freeEntry(l: *MessageLog, m: *EditorMessage) void {
        l.gpa.free(m.source);
        l.gpa.free(m.text);
    }

    pub fn setSink(l: *MessageLog, sink: EventSink) void {
        l.sink_lock.lockUncancelable(l.io);
        defer l.sink_lock.unlock(l.io);
        l.sink = sink;
    }

    /// Stops passing messages on, waiting out a delivery in progress (the sink's owner is
    /// about to go away).
    pub fn clearSink(l: *MessageLog) void {
        l.sink_lock.lockUncancelable(l.io);
        defer l.sink_lock.unlock(l.io);
        l.sink = null;
    }

    /// Passes an event other than a message (a capture record) to the sink.
    pub fn emit(l: *MessageLog, event: protocol.events.Event) void {
        l.sink_lock.lockSharedUncancelable(l.io);
        defer l.sink_lock.unlockShared(l.io);
        if (l.sink) |s| s.func(s.ctx, event);
    }

    /// Records a message, logs it, and passes it to the sink. Returns its sequence number.
    pub fn post(l: *MessageLog, level: MessageLevel, source: []const u8, text: []const u8, show: bool) u64 {
        switch (level) {
            .@"error" => log.err("[{s}] {s}", .{ source, text }),
            .warning => log.warn("[{s}] {s}", .{ source, text }),
            .info => log.info("[{s}] {s}", .{ source, text }),
            .log => log.debug("[{s}] {s}", .{ source, text }),
        }
        var msg: EditorMessage = .{
            .seq = 0,
            .level = level,
            .source = l.gpa.dupe(u8, source) catch oom(),
            .text = l.gpa.dupe(u8, text) catch oom(),
            .timestamp_ms = nowMs(l.io),
            .show = show,
        };
        {
            l.mutex.lockUncancelable(l.io);
            defer l.mutex.unlock(l.io);
            msg.seq = l.next_seq;
            l.next_seq += 1;
            if (l.len == l.ring.len) {
                l.freeEntry(&l.ring[l.head]);
                l.ring[l.head] = msg;
                l.head = (l.head + 1) % l.ring.len;
            } else {
                l.ring[(l.head + l.len) % l.ring.len] = msg;
                l.len += 1;
            }
        }
        // The caller's strings, not the log's: another post may evict the entry meanwhile.
        var shown = msg;
        shown.source = source;
        shown.text = text;
        l.emit(.{ .message = shown });
        return msg.seq;
    }

    /// Messages after `after_seq`, at `min_level` or more severe, oldest first, at most the
    /// `limit` newest; copied into `arena`.
    pub fn query(l: *MessageLog, arena: Allocator, after_seq: ?u64, min_level: ?MessageLevel, limit: usize) []EditorMessage {
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        var out: std.ArrayList(EditorMessage) = .empty;
        for (0..l.len) |i| {
            const m = l.ring[(l.head + i) % l.ring.len];
            if (after_seq) |a| if (m.seq <= a) continue;
            if (min_level) |lv| if (@backingInt(m.level) > @backingInt(lv)) continue;
            var copy = m;
            copy.source = arena.dupe(u8, m.source) catch oom();
            copy.text = arena.dupe(u8, m.text) catch oom();
            out.append(arena, copy) catch oom();
        }
        const items = out.items;
        return if (items.len > limit) items[items.len - limit ..] else items;
    }
};

pub fn nowMs(io: Io) u64 {
    return @intCast(@max(0, Io.Timestamp.now(io, .real).toMilliseconds()));
}

/// An open document as a query sees it. Owned by whoever built the context.
pub const OpenDoc = struct {
    id: DocumentId,
    path: []const u8,
    version: clock.Global,
    rope: Rope,
    dirty: bool,
};

/// What a query needs from the server's state, taken under its lock.
pub const QueryContext = struct {
    /// Open documents that have a path.
    docs: []const OpenDoc = &.{},
    capture: ?Q.CaptureStatusReport = null,

    fn docAt(ctx: *const QueryContext, path: []const u8) ?*const OpenDoc {
        for (ctx.docs) |*d| if (std.mem.eql(u8, d.path, path)) return d;
        return null;
    }
};

/// Configuration of the index service.
pub const IndexSettings = struct {
    exclude: []const []const u8 = &.{},
    /// 0 for the default.
    threads: usize = 0,
    /// Where index directories live (see `index/paths.zig`).
    cache_base: []const u8,
    /// The user's global gitignore, if any.
    global_gitignore: ?[]const u8 = null,
};

/// A query's answer, or why there is none; allocated in the caller's arena.
pub const Answer = union(enum) { reply: Q.QueryReply, err: []const u8 };

/// A raw request's answer: the language server's JSON, or why there is none.
pub const RawAnswer = union(enum) { value: std.json.Value, err: []const u8 };

/// A position-based question a language server can answer.
pub const NavKind = enum { definition, type_definition, implementation, references };

/// What a view asked for (Rust's `ViewRequest`): a query, or hover text at a position.
pub const ViewRequest = union(enum) {
    query: Q.Query,
    hover: struct { path: []const u8, line: u32, col: u32 },
    completion: struct { path: []const u8, line: u32, col: u32 },
    /// The workspace's files, for the file picker.
    files,
    /// `textDocument/formatting` for a document.
    format: struct { path: []const u8, tab_size: u32, insert_spaces: bool },
};

/// Completion entries from `textDocument/completion`, or why there are none.
pub const CompletionAnswer = union(enum) {
    items: []const lsp_manager.CompletionItem,
    err: []const u8,
};

/// The answer to a `ViewRequest`. A query's reply or a hover's lines, or why there is none;
/// all of it lives in the caller's arena.
pub const HoverAnswer = union(enum) {
    lines: []const []const u8,
    err: []const u8,
};

/// The workspace's files relative to its root, sorted; or why there are none.
pub const FilesAnswer = union(enum) {
    paths: []const []const u8,
    err: []const u8,
};

/// Edits from `textDocument/formatting`, or why formatting failed.
pub const FormatAnswer = union(enum) {
    edits: []const lsp_manager.TextEdit,
    err: []const u8,
};

pub const ViewAnswer = union(enum) {
    reply: Answer,
    hover: HoverAnswer,
    completion: CompletionAnswer,
    files: FilesAnswer,
    format: FormatAnswer,
};

/// The index and the message log, shared by every thread of the server.
pub const Services = struct {
    gpa: Allocator,
    io: Io,
    root: ?[]const u8,
    registry: *const lang.LanguageRegistry,
    messages: MessageLog,
    /// Where index directories live (`index/paths.zig`), and the user's global gitignore,
    /// for a server that opens the index itself; borrowed.
    cache_base: ?[]const u8 = null,
    global_gitignore: ?[]const u8 = null,
    /// Queries wait for an index that is still opening rather than report it off.
    index_enabled: bool = false,
    /// Held shared by every query and exclusively by `shutdown`: the index lives while a
    /// query uses it (Rust's handles keep it alive instead).
    life: Io.RwLock = .init,
    /// Guards the fields below it; `settled` is signaled on `settled_cond`.
    state_lock: Io.Mutex = .init,
    settled_cond: Io.Condition = .init,
    index: ?IndexHandle = null,
    /// The index `startIndex` opened, closed by `shutdown`.
    owner: ?*index_mod.Index = null,
    index_error: ?[]u8 = null,
    /// The language servers; `shutdown` stops and frees them.
    lsp: ?*lsp_manager.Manager = null,
    /// Set once `startIndex` has finished, opened or failed.
    settled: bool = false,
    overlay_lock: Io.Mutex = .init,
    /// Unsaved documents converted for queries, by version.
    overlay_cache: std.AutoHashMapUnmanaged(DocumentId, Cached) = .empty,

    const Cached = struct { version: clock.Global, file: *iq.OverlayFile };

    /// Services with nothing running. `root` and `registry` are borrowed.
    pub fn init(gpa: Allocator, io: Io, root: ?[]const u8, registry: *const lang.LanguageRegistry) Services {
        return .{ .gpa = gpa, .io = io, .root = root, .registry = registry, .messages = .init(gpa, io, 2000) };
    }

    pub fn deinit(s: *Services) void {
        s.shutdown();
        var it = s.overlay_cache.valueIterator();
        while (it.next()) |c| {
            c.version.deinit(s.gpa);
            c.file.release();
        }
        s.overlay_cache.deinit(s.gpa);
        if (s.index_error) |e| s.gpa.free(e);
        s.messages.deinit();
    }

    /// Opens the index for the root (call off the input thread: it reads the previous run's
    /// state and starts the background scan). Failures are recorded, not returned, so the
    /// editor keeps working without an index.
    pub fn startIndex(s: *Services, settings: IndexSettings) void {
        defer {
            s.state_lock.lockUncancelable(s.io);
            s.settled = true;
            s.settled_cond.broadcast(s.io);
            s.state_lock.unlock(s.io);
        }
        const root = s.root orelse return;
        const paths = @import("../index/paths.zig");
        const dir = paths.indexDir(s.gpa, s.io, settings.cache_base, root) catch oom();
        defer s.gpa.free(dir);
        const opened = index_mod.Index.open(s.gpa, s.io, .{
            .root = root,
            .dir = dir,
            .exclude = settings.exclude,
            .global_gitignore = settings.global_gitignore,
            .threads = settings.threads,
            .registry = s.registry,
        });
        const index = opened catch |e| {
            const text = std.fmt.allocPrint(s.gpa, "index unavailable: {t}", .{e}) catch oom();
            {
                s.state_lock.lockUncancelable(s.io);
                defer s.state_lock.unlock(s.io);
                if (s.index_error) |old| s.gpa.free(old);
                s.index_error = text;
            }
            // Not under `state_lock`: the sink may take the server's lock, under which the
            // server reads the index.
            _ = s.messages.post(.warning, "editor", text, false);
            return;
        };
        s.state_lock.lockUncancelable(s.io);
        defer s.state_lock.unlock(s.io);
        s.owner = index;
        s.index = index.handle();
    }

    /// Records that no index will open after all (its thread could not start), so queries
    /// stop waiting for one.
    pub fn giveUpIndex(s: *Services) void {
        s.state_lock.lockUncancelable(s.io);
        defer s.state_lock.unlock(s.io);
        s.index_enabled = false;
        s.settled = true;
        s.settled_cond.broadcast(s.io);
    }

    /// Uses an already open index (read-only for `pb query`, harnesses, tests); the caller
    /// closes it after `shutdown`.
    pub fn setIndex(s: *Services, handle: IndexHandle) void {
        s.state_lock.lockUncancelable(s.io);
        defer s.state_lock.unlock(s.io);
        s.index = handle;
    }

    /// Hands the services the language servers; `shutdown` stops them.
    pub fn setLsp(s: *Services, manager: *lsp_manager.Manager) void {
        s.state_lock.lockUncancelable(s.io);
        defer s.state_lock.unlock(s.io);
        s.lsp = manager;
    }

    /// The manager, when language servers run.
    pub fn lspManager(s: *Services) ?*lsp_manager.Manager {
        s.state_lock.lockUncancelable(s.io);
        defer s.state_lock.unlock(s.io);
        return s.lsp;
    }

    pub fn currentIndex(s: *Services) ?IndexHandle {
        s.state_lock.lockUncancelable(s.io);
        defer s.state_lock.unlock(s.io);
        return s.index;
    }

    /// Stops the index (flushing it) and the language servers, once the queries using them
    /// are done.
    pub fn shutdown(s: *Services) void {
        s.life.lockUncancelable(s.io);
        defer s.life.unlock(s.io);
        const owners = blk: {
            s.state_lock.lockUncancelable(s.io);
            defer s.state_lock.unlock(s.io);
            s.index = null;
            const o = s.owner;
            s.owner = null;
            const l = s.lsp;
            s.lsp = null;
            break :blk .{ o, l };
        };
        if (owners.@"0") |o| o.close();
        if (owners.@"1") |m| m.destroy();
    }

    /// Paths changed on disk (from the file watcher).
    pub fn notifyPaths(s: *Services, paths: []const []const u8) void {
        s.life.lockSharedUncancelable(s.io);
        defer s.life.unlockShared(s.io);
        if (s.currentIndex()) |i| i.notifyPaths(paths);
    }

    /// A request passed through to the language server covering `path`, its answer copied
    /// into `arena`. The raw request of `lsp_raw`.
    pub fn lspRaw(s: *Services, arena: Allocator, path: []const u8, method: []const u8, params: std.json.Value) RawAnswer {
        s.life.lockSharedUncancelable(s.io);
        defer s.life.unlockShared(s.io);
        const manager = s.lspManager() orelse return .{ .err = "no language servers are enabled" };
        const r = manager.rawRequest(arena, path, method, params) orelse
            return .{ .err = std.fmt.allocPrint(arena, "no language server covers {s}", .{path}) catch oom() };
        return switch (r) {
            .ok => |v| .{ .value = v },
            .err => |e| .{ .err = e },
        };
    }

    /// Runs `q` (off the server lock).
    pub fn runQuery(s: *Services, arena: Allocator, q: Q.Query, ctx: *const QueryContext) Answer {
        s.life.lockSharedUncancelable(s.io);
        defer s.life.unlockShared(s.io);
        var c: Call = .{ .s = s, .a = arena, .ctx = ctx, .index = s.currentIndex() };
        defer c.deinit();
        const reply = c.run(q) catch return .{ .err = c.why };
        return .{ .reply = reply };
    }

    /// Runs a view's request (off the server lock).
    pub fn runViewRequest(s: *Services, arena: Allocator, request: *const ViewRequest, ctx: *const QueryContext) ViewAnswer {
        s.life.lockSharedUncancelable(s.io);
        defer s.life.unlockShared(s.io);
        var c: Call = .{ .s = s, .a = arena, .ctx = ctx, .index = s.currentIndex() };
        defer c.deinit();
        switch (request.*) {
            .query => |q| {
                const reply = c.run(q) catch return .{ .reply = .{ .err = c.why } };
                return .{ .reply = .{ .reply = reply } };
            },
            .hover => |h| {
                const lines = c.hover(h.path, h.line, h.col) catch return .{ .hover = .{ .err = c.why } };
                return .{ .hover = .{ .lines = lines } };
            },
            .completion => |comp| {
                const items = c.completion(comp.path, comp.line, comp.col) catch return .{ .completion = .{ .err = c.why } };
                return .{ .completion = .{ .items = items } };
            },
            .files => {
                const paths = c.files() catch return .{ .files = .{ .err = c.why } };
                return .{ .files = .{ .paths = paths } };
            },
            .format => |f| {
                const edits = c.format(f.path, f.tab_size, f.insert_spaces) catch return .{ .format = .{ .err = c.why } };
                return .{ .format = .{ .edits = edits } };
            },
        }
    }

    pub fn status(s: *Services, arena: Allocator, ctx: *const QueryContext) Q.StatusReport {
        s.life.lockSharedUncancelable(s.io);
        defer s.life.unlockShared(s.io);
        return s.statusLocked(arena, ctx);
    }

    fn statusLocked(s: *Services, arena: Allocator, ctx: *const QueryContext) Q.StatusReport {
        var report: ?Q.IndexStatusReport = null;
        if (s.currentIndex()) |i| {
            const st = i.status(arena);
            report = .{
                .state = @tagName(st.state),
                .done = st.done,
                .total = st.total,
                .files = st.files,
                .definitions = st.definitions,
                .edges = st.edges,
                .generation = st.generation,
                .disk_bytes = st.db_bytes,
                .last_error = st.last_error,
            };
        } else {
            s.state_lock.lockUncancelable(s.io);
            defer s.state_lock.unlock(s.io);
            if (s.index_error) |e| {
                report = emptyIndexStatus("failed");
                report.?.last_error = arena.dupe(u8, e) catch oom();
            } else if (s.index_enabled) {
                report = emptyIndexStatus("starting");
            }
        }
        return .{
            .root = s.root,
            .index = report,
            .lsp = if (s.lspManager()) |m| m.status(arena) else &.{},
            .capture = ctx.capture,
        };
    }

    /// Statusline indicators: index progress while it works or after it failed, and each
    /// language server that is starting or has failed (running ones stay quiet).
    pub fn indicators(s: *Services, arena: Allocator) []protocol.view.StatusIndicator {
        var out: std.ArrayList(protocol.view.StatusIndicator) = .empty;
        const st = s.status(arena, &QueryContext{});
        if (st.index) |idx| {
            if (std.mem.eql(u8, idx.state, "failed")) {
                out.append(arena, .{ .text = "index", .level = .@"error" }) catch oom();
            } else if (!std.mem.eql(u8, idx.state, "idle")) {
                const text = if (idx.total > 0)
                    std.fmt.allocPrint(arena, "index {d}%", .{idx.done * 100 / @max(idx.total, 1)}) catch oom()
                else
                    std.fmt.allocPrint(arena, "index {s}", .{idx.state}) catch oom();
                out.append(arena, .{ .text = text, .level = .busy }) catch oom();
            }
        }
        for (st.lsp) |lsp| {
            const level: protocol.view.IndicatorLevel = if (std.mem.eql(u8, lsp.state, "running") or std.mem.eql(u8, lsp.state, "stopped"))
                continue
            else if (std.mem.eql(u8, lsp.state, "failed"))
                .@"error"
            else
                .busy;
            const name = if (std.mem.lastIndexOfScalar(u8, lsp.command, '/')) |i| lsp.command[i + 1 ..] else lsp.command;
            out.append(arena, .{ .text = name, .level = level }) catch oom();
        }
        return out.items;
    }

    /// Unsaved documents inside the root, keyed by relative path; converted once per version.
    fn overlayFor(s: *Services, arena: Allocator, ctx: *const QueryContext) Overlay {
        s.overlay_lock.lockUncancelable(s.io);
        defer s.overlay_lock.unlock(s.io);
        // Forget documents no longer open and dirty.
        var stale: std.ArrayList(DocumentId) = .empty;
        var keys = s.overlay_cache.keyIterator();
        while (keys.next()) |id| {
            const live = for (ctx.docs) |d| {
                if (d.dirty and d.id == id.*) break true;
            } else false;
            if (!live) stale.append(arena, id.*) catch oom();
        }
        for (stale.items) |id| {
            var kv = s.overlay_cache.fetchRemove(id).?;
            kv.value.version.deinit(s.gpa);
            kv.value.file.release();
        }
        var overlay: Overlay = .empty;
        for (ctx.docs) |*d| {
            if (!d.dirty) continue;
            const rel = s.relOf(arena, d.path) orelse continue;
            const e = s.overlay_cache.getOrPut(s.gpa, d.id) catch oom();
            if (!e.found_existing or !e.value_ptr.version.eql(&d.version)) {
                if (e.found_existing) {
                    e.value_ptr.version.deinit(s.gpa);
                    e.value_ptr.file.release();
                }
                const bytes = d.rope.toOwnedSlice(s.gpa);
                defer s.gpa.free(bytes);
                e.value_ptr.* = .{ .version = d.version.clone(s.gpa) catch oom(), .file = .create(s.gpa, bytes) };
            }
            overlay.put(arena, rel, e.value_ptr.file.retain()) catch oom();
        }
        return overlay;
    }

    fn relOf(s: *const Services, arena: Allocator, path: []const u8) ?[]const u8 {
        return scan.relPath(arena, s.root orelse return null, path);
    }

    /// `rel` (relative to the root, or already absolute) as an absolute path.
    fn absOf(s: *const Services, arena: Allocator, rel_path: []const u8) []const u8 {
        const root = s.root orelse return rel_path;
        if (std.fs.path.isAbsolute(rel_path)) return rel_path;
        return std.fs.path.join(arena, &.{ root, rel_path }) catch oom();
    }

    /// A path from a query, made absolute against the root and canonical when it exists.
    fn absolute(s: *const Services, arena: Allocator, path: []const u8) []const u8 {
        const joined = if (std.fs.path.isAbsolute(path) or s.root == null) path else std.fs.path.join(arena, &.{ s.root.?, path }) catch oom();
        return Io.Dir.cwd().realPathFileAlloc(s.io, joined, arena) catch joined;
    }
};

fn emptyIndexStatus(state: []const u8) Q.IndexStatusReport {
    return .{ .state = state, .done = 0, .total = 0, .files = 0, .definitions = 0, .edges = 0, .generation = 0, .disk_bytes = 0, .last_error = null };
}

/// One query's state: the arena its answer lives in, the overlay it reads, and why it failed.
const Call = struct {
    s: *Services,
    a: Allocator,
    ctx: *const QueryContext,
    /// The index when the query started (it may open later; see `needIndex`).
    index: ?IndexHandle,
    overlay: ?Overlay = null,
    why: []const u8 = "",

    const Error = error{Failed};

    fn fail(c: *Call, comptime fmt: []const u8, args: anytype) Error {
        c.why = std.fmt.allocPrint(c.a, fmt, args) catch oom();
        return error.Failed;
    }

    fn deinit(c: *Call) void {
        if (c.overlay) |o| for (o.values()) |f| f.release();
    }

    fn overlayNow(c: *Call) *const Overlay {
        if (c.overlay == null) c.overlay = c.s.overlayFor(c.a, c.ctx);
        return &c.overlay.?;
    }

    /// The index, waiting a little for one that is still opening.
    fn needIndex(c: *Call) Error!IndexHandle {
        if (c.index) |i| return i;
        const s = c.s;
        s.state_lock.lockUncancelable(s.io);
        defer s.state_lock.unlock(s.io);
        if (s.index_enabled) {
            // Opening reads only the previous run's state, so this wait is short; it runs on
            // a query thread, never the input path.
            const deadline = Io.Clock.Timestamp.now(s.io, .awake).addDuration(.{ .raw = .fromMilliseconds(5000), .clock = .awake });
            while (!s.settled) s.settled_cond.waitTimeout(s.io, &s.state_lock, .{ .deadline = deadline }) catch break;
        }
        if (s.index) |i| {
            c.index = i;
            return i;
        }
        if (s.index_error) |e| return c.fail("{s}", .{e});
        if (s.index_enabled) return c.fail("the index is still opening", .{});
        return c.fail("the index is disabled (index.enabled = false)", .{});
    }

    /// The workspace's files: the index's list when an index is open, else a walk of the
    /// root that honors the same ignore files. Never waits for an index that is still
    /// opening: the file picker opens at once and fills in when this returns.
    fn files(c: *Call) Error![]const []const u8 {
        const s = c.s;
        const root = s.root orelse return c.fail("no workspace root", .{});
        if (c.index) |index| {
            const paths = iq.filePaths(index, c.a) catch &.{};
            if (paths.len > 0) return paths;
        }
        const found = scan.walk(s.gpa, s.io, root, &.{}, s.global_gitignore) catch |e| return c.fail("cannot list {s}: {t}", .{ root, e });
        defer scan.freeFound(s.gpa, found);
        const out = c.a.alloc([]const u8, found.len) catch oom();
        for (out, found) |*o, f| o.* = c.a.dupe(u8, f.rel) catch oom();
        return out;
    }

    /// An index error as the answer's failure.
    fn indexFailed(c: *Call, e: anyerror) Error {
        return c.fail("{t}", .{e});
    }

    fn run(c: *Call, q: Q.Query) Error!Q.QueryReply {
        const s = c.s;
        switch (q) {
            .status => return .{ .status = s.statusLocked(c.a, c.ctx) },
            .messages => |m| return .{ .messages = s.messages.query(c.a, m.after_seq, m.min_level, @max(m.limit, 1)) },
            .symbol => |m| {
                const index = try c.needIndex();
                const kinds = try c.parseKinds(m.kinds);
                const hits = iq.symbols(index, c.a, m.query, matchMode(m.mode), kinds, @max(m.limit, 1), c.overlayNow()) catch |e| return c.indexFailed(e);
                return .{ .hits = c.finishHits(hits) };
            },
            .grep => |m| {
                const index = try c.needIndex();
                const hits = iq.grep(index, c.a, .{
                    .pattern = m.pattern,
                    .regex = m.regex,
                    .case_insensitive = m.case_insensitive,
                    .limit = @max(m.limit, 1),
                }, c.overlayNow()) catch |e| return switch (e) {
                    // Rust's text, without regex-syntax's caret diagram.
                    error.InvalidPattern => c.fail("invalid pattern {f}: regex parse error", .{debugStr(m.pattern)}),
                    error.Unsupported => c.fail("invalid pattern {f}: not supported here (Unicode properties, (?-u) and (?R) are not)", .{debugStr(m.pattern)}),
                    else => c.indexFailed(e),
                };
                return .{ .hits = c.finishHits(hits) };
            },
            .deps => |m| {
                const index = try c.needIndex();
                const rel = s.relOf(c.a, s.absolute(c.a, m.path)) orelse return c.fail("{s} is outside the workspace", .{m.path});
                const direction: iq.DepDirection = switch (m.direction) {
                    .imports => .imports,
                    .importers => .importers,
                };
                const deps = iq.deps(index, c.a, rel, direction, c.overlayNow()) catch |e| return c.indexFailed(e);
                const out = c.a.alloc(Q.DepRecord, deps.len) catch oom();
                for (out, deps) |*o, d| {
                    const targets = c.a.alloc([]const u8, d.to.len) catch oom();
                    for (targets, d.to) |*x, to| x.* = s.absOf(c.a, to);
                    o.* = .{ .path = s.absOf(c.a, d.from), .line = d.line, .module = d.module, .targets = targets, .generation = d.generation };
                }
                return .{ .deps = out };
            },
            .document_symbols => |m| {
                const abs = s.absolute(c.a, m.path);
                if (s.lspManager()) |manager| {
                    if (manager.documentSymbols(c.a, abs)) |result| switch (result) {
                        .ok => |syms| {
                            const generation = if (c.index) |i| i.generation() else 0;
                            const hits = c.a.alloc(Hit, syms.len) catch oom();
                            for (hits, syms) |*h, sym| {
                                h.* = .{
                                    .path = s.relOf(c.a, sym.location.path) orelse sym.location.path,
                                    .span = .{
                                        .line = sym.location.start.row,
                                        .col = sym.location.start.column,
                                        .end_line = sym.location.end.row,
                                        .end_col = sym.location.end.column,
                                    },
                                    .name = c.a.dupe(u8, sym.name) catch oom(),
                                    .kind = SymbolKind.fromName(sym.kind),
                                    .source = .lsp,
                                    .generation = generation,
                                };
                            }
                            return .{ .hits = c.finishHits(hits) };
                        },
                        // An answer the server failed to give falls through to the index,
                        // as Rust's does.
                        .err => {},
                    };
                }
                const index = try c.needIndex();
                const rel = s.relOf(c.a, s.absolute(c.a, m.path)) orelse return c.fail("{s} is outside the workspace", .{m.path});
                const hits = iq.fileSymbols(index, c.a, rel, c.overlayNow()) catch |e| return c.indexFailed(e);
                return .{ .hits = c.finishHits(hits) };
            },
            .definition => |m| return c.navigate(.definition, m.target, try c.parseKinds(m.kinds), 1000),
            .type_definition => |m| return c.navigate(.type_definition, m.target, &.{}, 1000),
            .implementation => |m| return c.navigate(.implementation, m.target, &.{}, 1000),
            .references => |m| return c.navigate(.references, m.target, &.{}, @max(m.limit, 1)),
        }
    }

    fn parseKinds(c: *Call, kinds: []const []const u8) Error![]const SymbolKind {
        const out = c.a.alloc(SymbolKind, kinds.len) catch oom();
        for (out, kinds) |*o, k| o.* = SymbolKind.fromName(k) orelse return c.fail("unknown symbol kind {f}", .{debugStr(k)});
        return out;
    }

    /// Definitions, references and the like from stored edges and tags, merged by trust
    /// (LSP-10).
    fn navigate(c: *Call, kind: NavKind, target: Q.QueryTarget, kinds: []const SymbolKind, limit: usize) Error!Q.QueryReply {
        const s = c.s;
        const a = c.a;
        const index = c.index;
        const overlay = c.overlayNow();
        const generation = if (index) |i| i.generation() else 0;
        var groups: std.ArrayList([]const Hit) = .empty;
        var live_error: ?[]const u8 = null;
        const name = switch (target) {
            .name => |n| n,
            .position => |p| blk: {
                const abs_path = s.absolute(a, p.path);
                if (s.lspManager()) |manager| {
                    if (manager.locations(a, navMethod(kind), abs_path, .{ .row = p.line, .column = p.col })) |result| {
                        switch (result) {
                            .ok => |locs| {
                                const hits = c.liveHits(locs, generation);
                                if (index) |i| if (s.relOf(a, abs_path)) |rel| {
                                    c.recordEdges(i, kind, rel, p.line, p.col, hits, overlay, abs_path);
                                };
                                groups.append(a, hits) catch oom();
                            },
                            .err => |e| live_error = e,
                        }
                    }
                }
                if (index) |i| if (s.relOf(a, abs_path)) |rel| {
                    groups.append(a, try c.edgesAt(i, kind, rel, p.line, p.col, abs_path)) catch oom();
                };
                break :blk c.wordAt(abs_path, p.line, p.col) orelse
                    return c.navHits(iq.merge(a, groups.items), live_error, null);
            },
        };
        // With nothing else to go on, wait for an index that is still opening and answer from
        // it: the read at the start may predate its opening. A language server's error is the
        // answer when the index is not there to fall back on.
        var answering: ?IndexHandle = index;
        if (answering == null and groups.items.len == 0) {
            if (live_error) |e| return c.fail("{s}", .{e});
            answering = try c.needIndex();
        }
        if (answering) |i| {
            const from_tags: []const Hit = switch (kind) {
                .definition => iq.definitions(i, a, name, kinds, overlay) catch |e| return c.indexFailed(e),
                .references => iq.tagReferences(i, a, name, limit, overlay) catch |e| return c.indexFailed(e),
                .implementation => impls: {
                    var keep: std.ArrayList(Hit) = .empty;
                    const all = iq.tagReferences(i, a, name, limit, overlay) catch |e| return c.indexFailed(e);
                    for (all) |h| if (h.kind == .implementation) keep.append(a, h) catch oom();
                    break :impls keep.items;
                },
                .type_definition => &.{},
            };
            groups.append(a, from_tags) catch oom();
        }
        return c.navHits(iq.merge(a, groups.items), live_error, limit);
    }

    /// A navigation answer from `hits`: an error the language servers gave when the index
    /// found nothing either, and at most `limit` results (all of them when null).
    fn navHits(c: *Call, hits: []Hit, live_error: ?[]const u8, limit: ?usize) Error!Q.QueryReply {
        const kept = if (limit) |n| hits[0..@min(hits.len, n)] else hits;
        if (kept.len == 0) if (live_error) |e| return c.fail("{s}", .{e});
        return .{ .hits = c.finishHits(kept) };
    }

    /// Locations a language server answered, as hits relative to the root.
    fn liveHits(c: *Call, locs: []const lsp_manager.Location, generation: u64) []Hit {
        const out = c.a.alloc(Hit, locs.len) catch oom();
        for (out, locs) |*h, l| {
            h.* = .{
                .path = c.s.relOf(c.a, l.path) orelse l.path,
                .span = .{ .line = l.start.row, .col = l.start.column, .end_line = l.end.row, .end_col = l.end.column },
                .source = .lsp,
                .generation = generation,
            };
        }
        return out;
    }

    /// Stores a live answer as edges stamped with both files' content hashes (LSP-07).
    fn recordEdges(c: *Call, i: IndexHandle, kind: NavKind, rel: []const u8, line: u32, col: u32, hits: []const Hit, overlay: *const Overlay, abs_path: []const u8) void {
        const a = c.a;
        const name = c.wordAt(abs_path, line, col) orelse return;
        const site_hash = iq.hashOf(i, a, rel, overlay) orelse return;
        const query_site: store.Site = .{
            .path = rel,
            .span = .{ .line = line, .col = col, .end_line = line, .end_col = col + @as(u32, @intCast(name.len)) },
            .hash = site_hash,
        };
        const ek = edgeKind(kind);
        var edges: std.ArrayList(store.Edge) = .empty;
        var replace: std.ArrayList(store.Replace) = .empty;
        switch (kind) {
            .definition, .type_definition => {
                replace.append(a, .{ .kind = ek, .site = query_site }) catch oom();
                for (hits) |h| {
                    const hash = iq.hashOf(i, a, h.path, overlay) orelse continue;
                    edges.append(a, .{
                        .kind = ek,
                        .name = name,
                        .def = .{ .path = h.path, .span = h.span, .hash = hash },
                        .site = query_site,
                    }) catch oom();
                }
            },
            .references, .implementation => {
                // The symbol is identified by its definition; without one, store nothing.
                const defs = iq.edgesFromSite(i, a, rel, line, col, .definition, overlay) catch return;
                const def = for (defs) |d| {
                    if (!d.stale) break d;
                } else return;
                const def_hash = iq.hashOf(i, a, def.path, overlay) orelse return;
                const def_site: store.Site = .{ .path = def.path, .span = def.span, .hash = def_hash };
                replace.append(a, .{ .kind = ek, .site = def_site }) catch oom();
                for (hits) |h| {
                    const hash = iq.hashOf(i, a, h.path, overlay) orelse continue;
                    edges.append(a, .{
                        .kind = ek,
                        .name = name,
                        .def = def_site,
                        .site = .{ .path = h.path, .span = h.span, .hash = hash },
                    }) catch oom();
                }
            },
        }
        i.recordEdges(edges.items, replace.items);
    }

    /// Stored edges at a position: for definitions, those from the site; for references and
    /// implementations, those hanging off the definition (found first) or off the cursor
    /// when it is on the definition itself.
    fn edgesAt(c: *Call, i: IndexHandle, kind: NavKind, rel: []const u8, line: u32, col: u32, abs_path: []const u8) Error![]const Hit {
        const a = c.a;
        const overlay = c.overlayNow();
        switch (kind) {
            .definition, .type_definition => return iq.edgesFromSite(i, a, rel, line, col, edgeKind(kind), overlay) catch |e| return c.indexFailed(e),
            .references, .implementation => {
                const Site = struct { path: []const u8, line: u32, col: u32 };
                var sites: std.ArrayList(Site) = .empty;
                const defs = iq.edgesFromSite(i, a, rel, line, col, .definition, overlay) catch |e| return c.indexFailed(e);
                for (defs) |d| sites.append(a, .{ .path = d.path, .line = d.span.line, .col = d.span.col }) catch oom();
                sites.append(a, .{ .path = rel, .line = line, .col = col }) catch oom();
                if (c.wordAt(abs_path, line, col)) |word| {
                    const named = iq.definitions(i, a, word, &.{}, overlay) catch |e| return c.indexFailed(e);
                    for (named) |d| {
                        if (std.mem.eql(u8, d.path, rel) and d.span.line == line and d.span.col <= col and col <= d.span.end_col)
                            sites.append(a, .{ .path = d.path, .line = d.span.line, .col = d.span.col }) catch oom();
                    }
                }
                var out: std.ArrayList(Hit) = .empty;
                for (sites.items, 0..) |site, n| {
                    // As Rust's `Vec::dedup`: repeats next to each other only.
                    if (n > 0) {
                        const prev = sites.items[n - 1];
                        if (std.mem.eql(u8, prev.path, site.path) and prev.line == site.line and prev.col == site.col) continue;
                    }
                    const hits = iq.edgesFromDef(i, a, site.path, site.line, site.col, edgeKind(kind), overlay) catch |e| return c.indexFailed(e);
                    out.appendSlice(a, hits) catch oom();
                }
                return out.items;
            },
        }
    }

    /// The identifier at a position, from the open buffer or the file on disk.
    fn wordAt(c: *Call, path: []const u8, line: u32, col: u32) ?[]const u8 {
        const text = if (c.ctx.docAt(path)) |d|
            lineOfRope(c.a, &d.rope, line)
        else blk: {
            const bytes = Io.Dir.cwd().readFileAlloc(c.s.io, path, c.a, .unlimited) catch return null;
            break :blk iq.lineText(c.a, bytes, line);
        };
        return wordAtCol(text, col);
    }

    /// Formatting edits for `path` from its language server.
    fn format(c: *Call, path: []const u8, tab_size: u32, insert_spaces: bool) Error![]const lsp_manager.TextEdit {
        const abs = c.s.absolute(c.a, path);
        const manager = c.s.lspManager() orelse return c.fail("no language server configured", .{});
        const res = manager.format(c.a, abs, tab_size, insert_spaces) orelse
            return c.fail("no language server for {s}", .{path});
        return switch (res) {
            .ok => |edits| edits,
            .err => |e| c.fail("{s}", .{e}),
        };
    }

    /// Completion entries at a position from the language server.
    fn completion(c: *Call, path: []const u8, line: u32, col: u32) Error![]const lsp_manager.CompletionItem {
        const abs = c.s.absolute(c.a, path);
        const manager = c.s.lspManager() orelse return c.fail("no language server configured", .{});
        const res = manager.completion(c.a, abs, .{ .row = line, .column = col }) orelse
            return c.fail("no language server for {s}", .{path});
        return switch (res) {
            .ok => |items| items,
            .err => |e| c.fail("{s}", .{e}),
        };
    }

    /// Hover text for the word at a position: what the language server says, else the
    /// definitions the index knows.
    fn hover(c: *Call, path: []const u8, line: u32, col: u32) Error![]const []const u8 {
        const abs = c.s.absolute(c.a, path);
        var live_error: ?[]const u8 = null;
        if (c.s.lspManager()) |manager| {
            if (manager.hover(c.a, abs, .{ .row = line, .column = col })) |result| switch (result) {
                .ok => |lines| if (lines.len > 0) return lines,
                .err => |e| live_error = e,
            };
        }
        const word = c.wordAt(abs, line, col) orelse
            return c.fail("{s}", .{live_error orelse "nothing under the cursor"});
        const index = c.index orelse return c.fail("{s}", .{live_error orelse
            std.fmt.allocPrint(c.a, "no information for {s}", .{word}) catch oom()});
        const overlay = c.overlayNow();
        const defs = iq.definitions(index, c.a, word, &.{}, overlay) catch |e| return c.indexFailed(e);
        const few = defs[0..@min(defs.len, 5)];
        iq.fillText(index, c.a, few, overlay);
        if (few.len == 0) return c.fail("{s}", .{live_error orelse
            std.fmt.allocPrint(c.a, "no definition of {s} in the index", .{word}) catch oom()});
        var lines: std.ArrayList([]const u8) = .empty;
        for (few) |d| {
            lines.append(c.a, std.fmt.allocPrint(c.a, "{s} {s} — {s}:{d}", .{
                if (d.kind) |k| k.name() else "symbol",
                word,
                d.path,
                d.span.line + 1,
            }) catch oom()) catch oom();
            // Markdown, as a language server's: the popup highlights the fenced code in the
            // language of the definition's file, or the document's when it has none.
            const fence = if (LanguageId.fromPath(d.path)) |l| std.fmt.allocPrint(c.a, "```{s}", .{l.name()}) catch oom() else "```";
            lines.appendSlice(c.a, &.{ fence, chars.trimWhitespace(d.text), "```" }) catch oom();
        }
        return lines.items;
    }

    /// Fills hit texts (open documents from their buffers) and makes the paths absolute.
    fn finishHits(c: *Call, hits: []Hit) []Q.QueryHit {
        const s = c.s;
        for (hits) |*h| {
            if (h.text.len != 0) continue;
            if (c.ctx.docAt(s.absOf(c.a, h.path))) |d| h.text = lineOfRope(c.a, &d.rope, h.span.line);
        }
        if (c.index orelse s.currentIndex()) |i| {
            iq.fillText(i, c.a, hits, c.overlayNow());
        } else for (hits) |*h| {
            if (h.text.len != 0) continue;
            const bytes = Io.Dir.cwd().readFileAlloc(s.io, s.absOf(c.a, h.path), c.a, .unlimited) catch continue;
            h.text = iq.lineText(c.a, bytes, h.span.line);
        }
        const out = c.a.alloc(Q.QueryHit, hits.len) catch oom();
        for (out, hits) |*o, h| o.* = .{
            .path = s.absOf(c.a, h.path),
            .line = h.span.line,
            .col = h.span.col,
            .end_line = h.span.end_line,
            .end_col = h.span.end_col,
            .text = h.text,
            .name = h.name,
            .symbol_kind = if (h.kind) |k| k.name() else null,
            .source = switch (h.source) {
                .lsp => .lsp,
                .edge => .edge,
                .tags => .tags,
                .trigram => .trigram,
            },
            .stale = h.stale,
            .generation = h.generation,
        };
        return out;
    }
};

/// `s` quoted and escaped as Rust's `{:?}` writes a string, so messages read the same.
pub fn debugStr(s: []const u8) DebugStr {
    return .{ .s = s };
}

pub const DebugStr = struct {
    s: []const u8,

    pub fn format(d: DebugStr, w: *Io.Writer) Io.Writer.Error!void {
        try w.writeByte('"');
        for (d.s) |c| switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0 => try w.writeAll("\\0"),
            1...8, 0x0b, 0x0c, 0x0e...0x1f, 0x7f => try w.print("\\u{{{x}}}", .{c}),
            else => try w.writeByte(c),
        };
        try w.writeByte('"');
    }
};

fn edgeKind(kind: NavKind) store.EdgeKind {
    return switch (kind) {
        .definition => .definition,
        .type_definition => .type_definition,
        .implementation => .implementation,
        .references => .reference,
    };
}

/// The LSP method a navigation kind asks.
fn navMethod(kind: NavKind) []const u8 {
    return switch (kind) {
        .definition => "textDocument/definition",
        .type_definition => "textDocument/typeDefinition",
        .implementation => "textDocument/implementation",
        .references => "textDocument/references",
    };
}

fn matchMode(m: Q.NameMatch) names.MatchMode {
    return switch (m) {
        .exact => .exact,
        .prefix => .prefix,
        .fuzzy => .fuzzy,
    };
}

/// Line `n` of `rope` without its line ending; an exact-size slice the caller owns.
pub fn lineOfRope(gpa: Allocator, rope: *const Rope, n: u32) []const u8 {
    if (n > rope.maxPoint().row) return "";
    const start = rope.pointToOffset(.init(n, 0));
    const end = rope.pointToOffset(.init(n, rope.lineLen(n)));
    var out: std.ArrayList(u8) = .empty;
    var it = rope.chunksInRange(start, end);
    while (it.next()) |chunk| out.appendSlice(gpa, chunk) catch oom();
    return out.toOwnedSlice(gpa) catch oom();
}

fn isWord(c: u21) bool {
    return chars.isAlphanumeric(c) or c == '_';
}

/// The identifier (letters, digits and `_`, in any script) touching byte column `col` of
/// `line`; null between words or inside a character.
pub fn wordAtCol(line: []const u8, col_in: usize) ?[]const u8 {
    const col = @min(col_in, line.len);
    if (col < line.len and line[col] & 0xC0 == 0x80) return null;
    var start = col;
    while (start > 0) {
        var prev = start - 1;
        while (prev > 0 and line[prev] & 0xC0 == 0x80) prev -= 1;
        const cp = std.unicode.utf8Decode(line[prev..start]) catch break;
        if (!isWord(cp)) break;
        start = prev;
    }
    var end = col;
    while (end < line.len) {
        const n = std.unicode.utf8ByteSequenceLength(line[end]) catch break;
        if (end + n > line.len) break;
        const cp = std.unicode.utf8Decode(line[end .. end + n]) catch break;
        if (!isWord(cp)) break;
        end += n;
    }
    return if (start < end) line[start..end] else null;
}

const t = std.testing;

test "strings quoted as Rust's Debug does" {
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("\"a\\\\b\\\"c\\n\\u{1b}é\"", try std.fmt.bufPrint(&buf, "{f}", .{debugStr("a\\b\"c\n\x1bé")}));
}

test "words at columns" {
    try t.expectEqualStrings("foo_bar", wordAtCol("let foo_bar = baz;", 5).?);
    try t.expectEqualStrings("foo_bar", wordAtCol("let foo_bar = baz;", 4).?);
    try t.expectEqualStrings("foo_bar", wordAtCol("let foo_bar = baz;", 11).?);
    try t.expectEqual(null, wordAtCol("let foo_bar = baz;", 12));
    try t.expectEqualStrings("x", wordAtCol("x", 1).?);
    try t.expectEqual(null, wordAtCol("", 0));
    // Words in any script; never from inside a character.
    try t.expectEqualStrings("éa日", wordAtCol("(éa日)", 3).?);
    try t.expectEqual(null, wordAtCol("(éa)", 2));
}

test "the message log keeps the newest and filters" {
    var l: MessageLog = .init(t.allocator, t.io, 3);
    defer l.deinit();
    for (0..5) |i| {
        var buf: [4]u8 = undefined;
        // Warnings, not errors: the test runner fails a test that logs an error.
        _ = l.post(if (i % 2 == 0) .warning else .log, "editor", try std.fmt.bufPrint(&buf, "m{d}", .{i}), false);
    }
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const all = l.query(a, null, null, 10);
    try t.expectEqual(3, all.len);
    for (all, [_][]const u8{ "m2", "m3", "m4" }) |m, want| try t.expectEqualStrings(want, m.text);
    const warnings = l.query(a, null, .warning, 10);
    try t.expectEqual(2, warnings.len);
    try t.expectEqual(3, warnings[0].seq);
    try t.expectEqual(5, warnings[1].seq);
    try t.expectEqual(0, l.query(a, null, .@"error", 10).len);
    try t.expectEqual(1, l.query(a, 4, null, 10).len);
    try t.expectEqualStrings("m4", l.query(a, null, null, 1)[0].text);
}
