//! The index as a running service: a writer thread that scans and applies changes, a pool of
//! low-priority extraction threads, a merge thread for trigram segments, and `Handle`s that
//! query from any thread. Port of `crates/editor_index/src/index.rs`.
//!
//! Opening never waits for the scan: the database and the segments from the last run answer
//! queries at once, and the writer brings them up to date in the background, reindexing only
//! files whose path, mtime, size and content hash say they changed.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const extract = @import("extract.zig");
const lang = @import("lang.zig");
const names_mod = @import("names.zig");
const paths_mod = @import("paths.zig");
const scan = @import("scan.zig");
const segment = @import("segment.zig");
const store = @import("store.zig");
const trigram = @import("trigram.zig");
const IdSet = @import("idset.zig").IdSet;

const log = std.log.scoped(.index);

/// How to open an index.
pub const Options = struct {
    /// Workspace root (absolute and canonical).
    root: []const u8,
    /// Directory holding the index files (see `paths.indexDir`).
    dir: []const u8,
    /// `index.exclude` globs (gitignore syntax).
    exclude: []const []const u8 = &.{},
    /// The global gitignore (see `ignore.gitconfigExcludesPath`), if any.
    global_gitignore: ?[]const u8 = null,
    /// Extraction threads; 0 for `defaultThreads()`.
    threads: usize = 0,
    limits: extract.Limits = .{},
    registry: *const lang.LanguageRegistry,
    /// Write trigram segments after this many files (tests use small values to exercise
    /// segment writes and merges).
    segment_flush_files: ?u64 = null,
};

/// Logical cores minus one, at least one.
pub fn defaultThreads() usize {
    const n = std.Thread.getCpuCount() catch 1;
    return @max(n -| 1, 1);
}

/// What the writer is doing.
pub const State = enum { starting, scanning, indexing, idle, failed };

/// Progress and size of the index (`pb query status`, the statusline). The field names are
/// Rust's `IndexStatus`'s.
pub const Status = struct {
    state: State = .starting,
    /// Files processed / queued in the current pass.
    done: u64 = 0,
    total: u64 = 0,
    files: u64 = 0,
    definitions: u64 = 0,
    edges: u64 = 0,
    generation: u64 = 0,
    db_bytes: u64 = 0,
    trigram_segments: u64 = 0,
    last_error: ?[]const u8 = null,
    /// Milliseconds the last full pass took.
    last_pass_ms: u64 = 0,
};

/// What the index shares between the writer and the queries.
pub const Shared = struct {
    gpa: Allocator,
    io: Io,
    root: []u8,
    dir: []u8,
    db_path: []u8,
    registry: *const lang.LanguageRegistry,
    limits: extract.Limits,
    names_lock: Io.RwLock = .init,
    names: names_mod.NameTable,
    names_loaded: std.atomic.Value(bool) = .init(false),
    text: *segment.SegmentStore,
    readers_lock: Io.Mutex = .init,
    readers: std.ArrayList(ReaderLease) = .empty,
    /// Bumped when the database is replaced; a reader from before must not rejoin the pool.
    readers_epoch: u64 = 0,
    read_only: bool,
    status_lock: Io.Mutex = .init,
    /// `last_error` is owned.
    status: Status = .{},
    generation: std.atomic.Value(u64),

    fn create(gpa: Allocator, io: Io, root: []const u8, dir: []const u8, registry: *const lang.LanguageRegistry, limits: extract.Limits, text: *segment.SegmentStore, read_only: bool, generation: u64) *Shared {
        const s = gpa.create(Shared) catch oom();
        s.* = .{
            .gpa = gpa,
            .io = io,
            .root = gpa.dupe(u8, root) catch oom(),
            .dir = gpa.dupe(u8, dir) catch oom(),
            .db_path = std.fs.path.join(gpa, &.{ dir, "index.db" }) catch oom(),
            .registry = registry,
            .limits = limits,
            .names = .init(gpa),
            .text = text,
            .read_only = read_only,
            .status = .{ .generation = generation, .state = if (read_only) .idle else .starting },
            .generation = .init(generation),
        };
        return s;
    }

    fn destroy(s: *Shared) void {
        const gpa = s.gpa;
        s.names.deinit();
        s.text.deinit();
        for (s.readers.items) |*r| r.reader.deinit();
        s.readers.deinit(gpa);
        if (s.status.last_error) |e| gpa.free(e);
        gpa.free(s.root);
        gpa.free(s.dir);
        gpa.free(s.db_path);
        gpa.destroy(s);
    }

    pub const ReaderLease = struct { reader: store.Reader, epoch: u64 };

    /// A read connection from the pool (or a new one); give it back with `releaseReader`.
    pub fn acquireReader(s: *Shared) !ReaderLease {
        var epoch: u64 = 0;
        {
            s.readers_lock.lockUncancelable(s.io);
            defer s.readers_lock.unlock(s.io);
            epoch = s.readers_epoch;
            if (s.readers.pop()) |lease| {
                if (lease.epoch == epoch) return lease;
                // A reader opened before the database was replaced: its file is gone.
                var stale = lease;
                stale.reader.deinit();
            }
        }
        return .{ .reader = try store.openReader(s.db_path, s.read_only), .epoch = epoch };
    }

    pub fn releaseReader(s: *Shared, lease: ReaderLease) void {
        var l = lease;
        s.readers_lock.lockUncancelable(s.io);
        defer s.readers_lock.unlock(s.io);
        if (l.epoch == s.readers_epoch and s.readers.items.len < 8) {
            s.readers.append(s.gpa, l) catch oom();
        } else l.reader.deinit();
    }

    fn dropReaders(s: *Shared) void {
        s.readers_lock.lockUncancelable(s.io);
        defer s.readers_lock.unlock(s.io);
        s.readers_epoch += 1;
        for (s.readers.items) |*r| r.reader.deinit();
        s.readers.clearRetainingCapacity();
    }

    fn setState(s: *Shared, state: State) void {
        s.status_lock.lockUncancelable(s.io);
        defer s.status_lock.unlock(s.io);
        s.status.state = state;
    }

    fn setProgress(s: *Shared, done: u64, total: ?u64) void {
        s.status_lock.lockUncancelable(s.io);
        defer s.status_lock.unlock(s.io);
        s.status.done = done;
        if (total) |n| s.status.total = n;
    }

    pub fn generationNow(s: *const Shared) u64 {
        return s.generation.load(.acquire);
    }
};

/// A way to query the index and send it work, from any thread. Valid while its `Index` (or
/// `ReadOnly`) is open.
pub const Handle = struct {
    shared: *Shared,
    /// Null for a read-only index.
    queue: ?*Queue,

    pub fn root(h: Handle) []const u8 {
        return h.shared.root;
    }

    pub fn generation(h: Handle) u64 {
        return h.shared.generationNow();
    }

    /// Reindexes these paths (absolute: files or directories, created, changed or removed).
    pub fn notifyPaths(h: Handle, paths: []const []const u8) void {
        const q = h.queue orelse return;
        if (paths.len == 0) return;
        const gpa = h.shared.gpa;
        const owned = gpa.alloc([]u8, paths.len) catch oom();
        for (paths, owned) |p, *o| o.* = gpa.dupe(u8, p) catch oom();
        q.push(h.shared.io, .{ .paths = owned });
    }

    /// Walks the whole workspace again.
    pub fn rescan(h: Handle) void {
        if (h.queue) |q| q.push(h.shared.io, .rescan);
    }

    /// Drops the index and builds it again from the files.
    pub fn rebuild(h: Handle) void {
        if (h.queue) |q| q.push(h.shared.io, .rebuild);
    }

    /// Records LSP-resolved edges. `replace` names the queries they answer, whose earlier
    /// answers are dropped. Both are copied.
    pub fn recordEdges(h: Handle, edges: []const store.Edge, replace: []const store.Replace) void {
        const q = h.queue orelse return;
        var arena: std.heap.ArenaAllocator = .init(h.shared.gpa);
        const a = arena.allocator();
        const e = a.alloc(store.Edge, edges.len) catch oom();
        for (edges, e) |src, *dst| dst.* = .{
            .kind = src.kind,
            .name = a.dupe(u8, src.name) catch oom(),
            .def = copySite(a, src.def),
            .site = copySite(a, src.site),
        };
        const r = a.alloc(store.Replace, replace.len) catch oom();
        for (replace, r) |src, *dst| dst.* = .{ .kind = src.kind, .site = copySite(a, src.site) };
        q.push(h.shared.io, .{ .edges = .{ .arena = arena, .edges = e, .replace = r } });
    }

    /// Blocks until the writer has handled everything sent before this call.
    pub fn sync(h: Handle) void {
        const q = h.queue orelse return;
        const io = h.shared.io;
        var b: Barrier = .{};
        q.push(io, .{ .barrier = &b });
        b.mutex.lockUncancelable(io);
        defer b.mutex.unlock(io);
        while (!b.done) b.cond.waitUncancelable(io, &b.mutex);
    }

    /// The index's progress and size; `last_error` is allocated in `gpa`.
    pub fn status(h: Handle, gpa: Allocator) Status {
        const s = h.shared;
        var out: Status = blk: {
            s.status_lock.lockUncancelable(s.io);
            defer s.status_lock.unlock(s.io);
            var copy = s.status;
            if (copy.last_error) |e| copy.last_error = gpa.dupe(u8, e) catch oom();
            break :blk copy;
        };
        out.generation = h.generation();
        out.trigram_segments = s.text.stats().segments;
        out.db_bytes = dirSize(s.gpa, s.io, s.dir);
        if (s.acquireReader()) |lease| {
            defer s.releaseReader(lease);
            if (lease.reader.stats()) |st| {
                out.files = st.files;
                out.definitions = st.defs;
                out.edges = st.edges;
            } else |_| {}
        } else |_| {}
        return out;
    }
};

fn copySite(a: Allocator, s: store.Site) store.Site {
    return .{ .path = a.dupe(u8, s.path) catch oom(), .span = s.span, .hash = s.hash };
}

const Barrier = struct {
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    done: bool = false,

    fn signal(b: *Barrier, io: Io) void {
        b.mutex.lockUncancelable(io);
        defer b.mutex.unlock(io);
        b.done = true;
        b.cond.broadcast(io);
    }
};

const Cmd = union(enum) {
    rescan,
    /// Owned paths.
    paths: [][]u8,
    edges: struct { arena: std.heap.ArenaAllocator, edges: []store.Edge, replace: []store.Replace },
    rebuild,
    barrier: *Barrier,
    shutdown,

    fn deinit(c: *Cmd, gpa: Allocator, io: Io) void {
        switch (c.*) {
            .paths => |ps| freePaths(gpa, ps),
            .edges => |*e| e.arena.deinit(),
            // Nobody waits forever on a writer that is gone.
            .barrier => |b| b.signal(io),
            else => {},
        }
    }
};

fn freePaths(gpa: Allocator, ps: []const []u8) void {
    for (ps) |p| gpa.free(p);
    gpa.free(ps);
}

/// The writer's commands, in order.
const Queue = struct {
    gpa: Allocator,
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    items: std.ArrayList(Cmd) = .empty,

    fn push(q: *Queue, io: Io, cmd: Cmd) void {
        q.mutex.lockUncancelable(io);
        defer q.mutex.unlock(io);
        q.items.append(q.gpa, cmd) catch oom();
        q.cond.signal(io);
    }

    fn pop(q: *Queue, io: Io) Cmd {
        q.mutex.lockUncancelable(io);
        defer q.mutex.unlock(io);
        while (q.items.items.len == 0) q.cond.waitUncancelable(io, &q.mutex);
        return q.items.orderedRemove(0);
    }

    fn tryPop(q: *Queue, io: Io) ?Cmd {
        q.mutex.lockUncancelable(io);
        defer q.mutex.unlock(io);
        if (q.items.items.len == 0) return null;
        return q.items.orderedRemove(0);
    }

    /// Puts back a command `tryPop` took, ahead of everything sent after it.
    fn unpop(q: *Queue, io: Io, cmd: Cmd) void {
        q.mutex.lockUncancelable(io);
        defer q.mutex.unlock(io);
        q.items.insert(q.gpa, 0, cmd) catch oom();
    }

    fn deinit(q: *Queue, io: Io) void {
        for (q.items.items) |*c| c.deinit(q.gpa, io);
        q.items.deinit(q.gpa);
    }
};

/// Wakes the merge thread.
const Wake = struct {
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    pending: bool = false,
    closed: bool = false,

    fn signal(w: *Wake, io: Io) void {
        w.mutex.lockUncancelable(io);
        defer w.mutex.unlock(io);
        w.pending = true;
        w.cond.signal(io);
    }

    fn close(w: *Wake, io: Io) void {
        w.mutex.lockUncancelable(io);
        defer w.mutex.unlock(io);
        w.closed = true;
        w.cond.signal(io);
    }

    /// False once closed with nothing pending.
    fn wait(w: *Wake, io: Io) bool {
        w.mutex.lockUncancelable(io);
        defer w.mutex.unlock(io);
        while (!w.pending and !w.closed) w.cond.waitUncancelable(io, &w.mutex);
        if (!w.pending) return false;
        w.pending = false;
        return true;
    }
};

pub const OpenError = error{ InUse, Unusable } || Allocator.Error;

/// The running index. `close` stops the threads after flushing the trigram delta.
pub const Index = struct {
    shared: *Shared,
    queue: *Queue,
    wake: *Wake,
    writer: std.Thread,
    merger: std.Thread,
    lock: Io.File,

    /// Opens (or creates) the index for `opts.root` and starts bringing it up to date.
    ///
    /// A database of another schema version, or one that fails SQLite's check, and trigram
    /// segments that fail to load, are deleted and rebuilt.
    pub fn open(gpa: Allocator, io: Io, opts: Options) !*Index {
        const started = Io.Clock.awake.now(io);
        try paths_mod.createPrivateDir(gpa, io, opts.dir);
        const lock = try lockDir(gpa, io, opts.dir);
        errdefer lock.close(io);
        const db_path = try std.fs.path.join(gpa, &.{ opts.dir, "index.db" });
        defer gpa.free(db_path);
        const trigram_dir = try std.fs.path.join(gpa, &.{ opts.dir, "trigram" });
        defer gpa.free(trigram_dir);
        var db = (try store.openWriter(io, db_path)) orelse blk: {
            removeDb(gpa, io, db_path);
            Io.Dir.cwd().deleteTree(io, trigram_dir) catch {};
            break :blk (try store.openWriter(io, db_path)) orelse return error.Unusable;
        };
        errdefer db.deinit();
        const text = segment.SegmentStore.open(gpa, io, trigram_dir) catch |e| blk: {
            log.warn("trigram index unusable ({t}); rebuilding it", .{e});
            Io.Dir.cwd().deleteTree(io, trigram_dir) catch {};
            break :blk try segment.SegmentStore.open(gpa, io, trigram_dir);
        };
        if (opts.segment_flush_files) |n| text.setFlushFiles(n);
        const generation = db.generation() catch |e| {
            text.deinit();
            return e;
        };
        const shared = Shared.create(gpa, io, opts.root, opts.dir, opts.registry, opts.limits, text, false, generation);
        errdefer shared.destroy();
        var rules = try scan.IgnoreRules.init(gpa, io, opts.root, opts.exclude, opts.global_gitignore);
        errdefer rules.deinit();

        const self = try gpa.create(Index);
        errdefer gpa.destroy(self);
        const queue = try gpa.create(Queue);
        queue.* = .{ .gpa = gpa };
        const wake = try gpa.create(Wake);
        wake.* = .{};
        const writer = try gpa.create(Writer);
        writer.* = .{
            .shared = shared,
            .db = db,
            .rules = rules,
            .exclude = dupeAll(gpa, opts.exclude),
            .global = if (opts.global_gitignore) |g| gpa.dupe(u8, g) catch oom() else null,
            .threads = if (opts.threads == 0) defaultThreads() else opts.threads,
            .queue = queue,
            .wake = wake,
        };
        // The merger first: once the writer runs, it owns the database and the rules, which
        // the errdefers above would then free a second time.
        const merger_thread = std.Thread.spawn(.{}, runMerger, .{ shared, wake }) catch |e| {
            gpa.destroy(writer);
            gpa.destroy(queue);
            gpa.destroy(wake);
            return e;
        };
        const writer_thread = std.Thread.spawn(.{}, Writer.run, .{writer}) catch |e| {
            wake.close(io);
            merger_thread.join();
            gpa.destroy(writer);
            gpa.destroy(queue);
            gpa.destroy(wake);
            return e;
        };
        self.* = .{ .shared = shared, .queue = queue, .wake = wake, .writer = writer_thread, .merger = merger_thread, .lock = lock };
        const elapsed = started.durationTo(Io.Clock.awake.now(io));
        log.info("index open at {s} (generation {d}) in {d} ms", .{ opts.dir, generation, elapsed.toMilliseconds() });
        return self;
    }

    pub fn handle(i: *Index) Handle {
        return .{ .shared = i.shared, .queue = i.queue };
    }

    pub fn close(i: *Index) void {
        const io = i.shared.io;
        const gpa = i.shared.gpa;
        i.queue.push(io, .shutdown);
        i.writer.join();
        // The writer closed the merge wake on its way out, which ends the merger.
        i.merger.join();
        i.queue.deinit(io);
        gpa.destroy(i.queue);
        gpa.destroy(i.wake);
        i.shared.destroy();
        i.lock.close(io);
        gpa.destroy(i);
    }
};

/// An existing index opened for reading only, without a writer (`pb query` with no server).
pub const ReadOnly = struct {
    shared: *Shared,

    pub fn open(gpa: Allocator, io: Io, root: []const u8, dir: []const u8, registry: *const lang.LanguageRegistry) !ReadOnly {
        const db_path = try std.fs.path.join(gpa, &.{ dir, "index.db" });
        defer gpa.free(db_path);
        Io.Dir.cwd().access(io, db_path, .{}) catch return error.NoIndex;
        var reader = try store.openReader(db_path, true);
        errdefer reader.deinit();
        const generation = try reader.generation();
        const trigram_dir = try std.fs.path.join(gpa, &.{ dir, "trigram" });
        defer gpa.free(trigram_dir);
        const text = try segment.SegmentStore.openReadOnly(gpa, io, trigram_dir);
        const shared = Shared.create(gpa, io, root, dir, registry, .{}, text, true, generation);
        shared.readers.append(gpa, .{ .reader = reader, .epoch = shared.readers_epoch }) catch oom();
        return .{ .shared = shared };
    }

    pub fn handle(r: ReadOnly) Handle {
        return .{ .shared = r.shared, .queue = null };
    }

    pub fn close(r: ReadOnly) void {
        r.shared.destroy();
    }
};

fn dupeAll(gpa: Allocator, xs: []const []const u8) [][]u8 {
    const out = gpa.alloc([]u8, xs.len) catch oom();
    for (xs, out) |x, *o| o.* = gpa.dupe(u8, x) catch oom();
    return out;
}

fn lockDir(gpa: Allocator, io: Io, dir: []const u8) !Io.File {
    const path = try std.fs.path.join(gpa, &.{ dir, "lock" });
    defer gpa.free(path);
    const file = try Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .permissions = .fromMode(0o600) });
    errdefer file.close(io);
    if (!(try file.tryLock(io, .exclusive))) {
        log.warn("index at {s} is in use by another process", .{dir});
        return error.InUse;
    }
    return file;
}

fn removeDb(gpa: Allocator, io: Io, db: []const u8) void {
    for ([_][]const u8{ "", "-wal", "-shm" }) |suffix| {
        const p = std.mem.concat(gpa, u8, &.{ db, suffix }) catch oom();
        defer gpa.free(p);
        Io.Dir.cwd().deleteFile(io, p) catch {};
    }
}

/// The bytes of the files under `dir`.
fn dirSize(gpa: Allocator, io: Io, dir: []const u8) u64 {
    var total: u64 = 0;
    var stack: std.ArrayList([]u8) = .empty;
    defer stack.deinit(gpa);
    stack.append(gpa, gpa.dupe(u8, dir) catch oom()) catch oom();
    while (stack.pop()) |d| {
        defer gpa.free(d);
        var handle = Io.Dir.cwd().openDir(io, d, .{ .iterate = true }) catch continue;
        defer handle.close(io);
        var it = handle.iterate();
        while (it.next(io) catch null) |e| {
            const st = handle.statFile(io, e.name, .{ .follow_symlinks = false }) catch continue;
            if (st.kind == .directory) {
                stack.append(gpa, std.fs.path.join(gpa, &.{ d, e.name }) catch oom()) catch oom();
            } else total += st.size;
        }
    }
    return total;
}

/// Lowers the calling thread's scheduling priority, so indexing yields to the editor: nice 19
/// on Linux (per thread there), the lowest pthread priority on macOS.
fn lowerThreadPriority() void {
    switch (builtin.os.tag) {
        .linux => {
            const linux = std.os.linux;
            _ = linux.syscall3(.setpriority, 0, @as(usize, @bitCast(@as(isize, linux.gettid()))), 19);
        },
        .macos => {
            const c = struct {
                const sched_param = extern struct { sched_priority: c_int, opaque_: [4]u8 = @splat(0) };
                extern "c" fn pthread_getschedparam(thread: std.c.pthread_t, policy: *c_int, param: *sched_param) c_int;
                extern "c" fn pthread_setschedparam(thread: std.c.pthread_t, policy: c_int, param: *const sched_param) c_int;
                extern "c" fn sched_get_priority_min(policy: c_int) c_int;
            };
            var policy: c_int = 0;
            var param: c.sched_param = .{ .sched_priority = 0 };
            const self = std.c.pthread_self();
            if (c.pthread_getschedparam(self, &policy, &param) != 0) return;
            param.sched_priority = c.sched_get_priority_min(policy);
            _ = c.pthread_setschedparam(self, policy, &param);
        },
        else => {},
    }
}

fn runMerger(shared: *Shared, wake: *Wake) void {
    lowerThreadPriority();
    while (wake.wait(shared.io)) {
        while (true) {
            const more = shared.text.mergeStep() catch |e| {
                log.warn("trigram merge failed: {t}", .{e});
                break;
            };
            if (!more) break;
        }
    }
}

/// What the writer knows of an indexed file.
const Known = struct {
    id: u32,
    mtime_ns: i64,
    size: u64,
    hash: u64,
    tier: extract.Tier,
};

/// A file to look at, as the scan or an event found it. Owns its paths.
const Job = struct {
    abs: []u8,
    rel: []u8,
    known: ?Known,
};

const JobResult = union(enum) {
    unchanged,
    touch: struct { rel: []u8, mtime_ns: i64 },
    upsert: Batch.Upsert,
    remove: []u8,
};

/// Commit after this many files or this many bytes of source. Extracted data is about three
/// times its source (trigrams, references), so these and the extraction queue below bound the
/// writer's memory, whatever the size of the workspace.
const batch_files = 1000;
const batch_bytes: u64 = 12 << 20;
/// Files handed to an extraction thread at a time (the queue holds two chunks per thread).
const chunk_len = 32;

/// Results waiting to be committed; owns its paths and extracted data.
const Batch = struct {
    writes: std.ArrayList(Upsert) = .empty,
    touches: std.ArrayList(store.WriteBatch.Touch) = .empty,
    removes: std.ArrayList([]const u8) = .empty,
    bytes: u64 = 0,

    /// The extracted data, with the text and the path it points into.
    const Upsert = struct { rel: []u8, mtime_ns: i64, data: extract.FileData, bytes: []u8 };

    fn isEmpty(b: *const Batch) bool {
        return b.writes.items.len == 0 and b.touches.items.len == 0 and b.removes.items.len == 0;
    }

    /// Frees what it holds, keeping its lists for reuse.
    fn clear(b: *Batch, gpa: Allocator) void {
        for (b.writes.items) |*w| freeUpsert(gpa, w);
        for (b.touches.items) |x| gpa.free(x.path);
        for (b.removes.items) |x| gpa.free(x);
        b.writes.clearRetainingCapacity();
        b.touches.clearRetainingCapacity();
        b.removes.clearRetainingCapacity();
        b.bytes = 0;
    }

    fn deinit(b: *Batch, gpa: Allocator) void {
        b.clear(gpa);
        b.writes.deinit(gpa);
        b.touches.deinit(gpa);
        b.removes.deinit(gpa);
    }
};

const Writer = struct {
    shared: *Shared,
    db: store.Store,
    rules: scan.IgnoreRules,
    exclude: [][]u8,
    global: ?[]u8,
    threads: usize,
    /// Every indexed file by relative path (owned keys).
    files: std.StringHashMapUnmanaged(Known) = .empty,
    next_name_id: u32 = 0,
    queue: *Queue,
    wake: *Wake,

    fn deinit(w: *Writer) void {
        const gpa = w.shared.gpa;
        var it = w.files.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        w.files.deinit(gpa);
        w.rules.deinit();
        freePaths(gpa, w.exclude);
        if (w.global) |g| gpa.free(g);
        w.db.deinit();
        gpa.destroy(w);
    }

    fn run(w: *Writer) void {
        const io = w.shared.io;
        const gpa = w.shared.gpa;
        lowerThreadPriority();
        w.startup() catch |e| {
            log.err("index startup failed: {t}", .{e});
            w.fail(e);
        };
        loop: while (true) {
            var cmd = w.queue.pop(io);
            const result: anyerror!void = switch (cmd) {
                .shutdown => break :loop,
                .barrier => |b| {
                    b.signal(io);
                    continue;
                },
                .rescan => w.fullScan(),
                .rebuild => w.rebuild(),
                .edges => |e| w.writeEdges(e.edges, e.replace),
                .paths => |first| paths: {
                    // Coalesce a burst of events into one pass.
                    var all: std.ArrayList([]u8) = .empty;
                    defer {
                        for (all.items) |p| gpa.free(p);
                        all.deinit(gpa);
                    }
                    all.appendSlice(gpa, first) catch oom();
                    gpa.free(first);
                    cmd = .rescan; // Its paths now belong to `all`.
                    var barriers: std.ArrayList(*Barrier) = .empty;
                    defer barriers.deinit(gpa);
                    var stop = false;
                    while (w.queue.tryPop(io)) |next| switch (next) {
                        .paths => |more| {
                            all.appendSlice(gpa, more) catch oom();
                            gpa.free(more);
                        },
                        .barrier => |b| barriers.append(gpa, b) catch oom(),
                        .shutdown => {
                            stop = true;
                            break;
                        },
                        else => {
                            // Handled next, still ahead of whatever was sent after it.
                            w.queue.unpop(io, next);
                            break;
                        },
                    };
                    const r = w.applyPaths(all.items);
                    for (barriers.items) |b| b.signal(io);
                    if (stop) {
                        if (r) |_| {} else |e| w.fail(e);
                        break :loop;
                    }
                    break :paths r;
                },
            };
            cmd.deinit(gpa, io);
            result catch |e| {
                log.err("index update failed: {t}", .{e});
                w.fail(e);
            };
        }
        w.shared.text.flush() catch |e| log.warn("trigram flush at shutdown failed: {t}", .{e});
        w.wake.close(io);
        w.deinit();
    }

    fn fail(w: *Writer, e: anyerror) void {
        const s = w.shared;
        s.status_lock.lockUncancelable(s.io);
        defer s.status_lock.unlock(s.io);
        s.status.state = .failed;
        if (s.status.last_error) |old| s.gpa.free(old);
        s.status.last_error = s.gpa.dupe(u8, @errorName(e)) catch oom();
    }

    fn startup(w: *Writer) !void {
        const s = w.shared;
        const gpa = s.gpa;
        // A damaged segment that still loads is caught here, on the writer thread: queries are
        // already being answered meanwhile, and this pass reads the segments once.
        if (!w.db.quickCheck()) {
            log.warn("index database failed its check; rebuilding", .{});
            // Queries already opened readers on the damaged file.
            s.dropReaders();
            w.db.deinit();
            removeDb(gpa, s.io, s.db_path);
            w.db = (try store.openWriter(s.io, s.db_path)) orelse return error.Unusable;
            try s.text.clear();
        } else if (s.text.verify()) |_| {} else |e| {
            log.warn("trigram index failed verification ({t}); rebuilding", .{e});
            try s.text.clear();
            try w.db.clear();
        }
        var builder: names_mod.Builder = .init(gpa);
        try w.db.forEachName(&builder, struct {
            fn push(b: *names_mod.Builder, id: u32, n: []const u8) void {
                b.push(id, n);
            }
        }.push);
        const table = builder.finish();
        w.next_name_id = table.max_id + 1;
        {
            s.names_lock.lockUncancelable(s.io);
            defer s.names_lock.unlock(s.io);
            s.names.deinit();
            s.names = table;
        }
        s.names_loaded.store(true, .release);

        {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            for (try w.db.fileStates(arena.allocator())) |f| {
                w.files.put(gpa, gpa.dupe(u8, f.path) catch oom(), .{ .id = f.id, .mtime_ns = f.mtime_ns, .size = f.size, .hash = f.hash, .tier = f.tier }) catch oom();
            }
        }
        // Reconcile the trigram store with the files table: a killed process can leave either
        // ahead of the other.
        var live = s.text.liveFiles(gpa);
        defer live.deinit(gpa);
        const known_ids = gpa.alloc(u32, w.files.count()) catch oom();
        var missing: usize = 0;
        var it = w.files.valueIterator();
        var k: usize = 0;
        while (it.next()) |f| : (k += 1) {
            known_ids[k] = f.id;
            if (!live.contains(f.id)) {
                // Forgetting it makes the scan below treat it as changed.
                f.mtime_ns = std.math.minInt(i64);
                missing += 1;
            }
        }
        std.mem.sortUnstable(u32, known_ids, {}, std.sort.asc(u32));
        var known: IdSet = .fromOwned(known_ids);
        defer known.deinit(gpa);
        live.subtract(&known);
        for (live.ids.items) |id| s.text.remove(id);
        if (missing > 0) log.info("{d} file(s) missing from the trigram index; reindexing them", .{missing});
        try w.fullScan();
    }

    fn rebuild(w: *Writer) !void {
        const s = w.shared;
        try w.db.clear();
        try s.text.clear();
        var it = w.files.keyIterator();
        while (it.next()) |k| s.gpa.free(k.*);
        w.files.clearRetainingCapacity();
        {
            s.names_lock.lockUncancelable(s.io);
            defer s.names_lock.unlock(s.io);
            s.names.deinit();
            s.names = .init(s.gpa);
        }
        w.next_name_id = 1;
        try w.fullScan();
    }

    fn fullScan(w: *Writer) !void {
        const s = w.shared;
        const gpa = s.gpa;
        const started = Io.Clock.awake.now(s.io);
        {
            s.status_lock.lockUncancelable(s.io);
            defer s.status_lock.unlock(s.io);
            s.status.state = .scanning;
            s.status.done = 0;
            s.status.total = 0;
        }
        w.rules.reset();
        const found = try scan.walk(gpa, s.io, s.root, constSlices(w.exclude), w.global);
        defer scan.freeFound(gpa, found);
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(gpa);
        var jobs: std.ArrayList(Job) = .empty;
        defer jobs.deinit(gpa);
        for (found) |f| {
            seen.put(gpa, f.rel, {}) catch oom();
            const known = w.files.get(f.rel);
            if (known) |k| if (k.mtime_ns == f.mtime_ns and k.size == f.size and s.limits.tier(k.size) == k.tier) continue;
            jobs.append(gpa, .{ .abs = gpa.dupe(u8, f.abs) catch oom(), .rel = gpa.dupe(u8, f.rel) catch oom(), .known = known }) catch oom();
        }
        var removes: std.ArrayList([]const u8) = .empty;
        defer removes.deinit(gpa);
        var it = w.files.keyIterator();
        while (it.next()) |k| if (!seen.contains(k.*)) removes.append(gpa, gpa.dupe(u8, k.*) catch oom()) catch oom();
        log.info("index scan: {d} file(s) to check, {d} removed, of {d}", .{ jobs.items.len, removes.items.len, seen.count() });
        try w.process(jobs.items, removes.items);
        jobs.clearRetainingCapacity();
        removes.clearRetainingCapacity();
        const ms: u64 = @intCast(@max(0, started.durationTo(Io.Clock.awake.now(s.io)).toMilliseconds()));
        {
            s.status_lock.lockUncancelable(s.io);
            defer s.status_lock.unlock(s.io);
            s.status.state = .idle;
            s.status.last_pass_ms = ms;
        }
        log.info("index up to date in {d} ms", .{ms});
    }

    fn applyPaths(w: *Writer, paths: []const []u8) !void {
        const s = w.shared;
        const gpa = s.gpa;
        var jobs: std.ArrayList(Job) = .empty;
        defer jobs.deinit(gpa);
        var removes: std.ArrayList([]const u8) = .empty;
        defer removes.deinit(gpa);
        var rescan = false;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer {
            var keys = seen.keyIterator();
            while (keys.next()) |k| gpa.free(k.*);
            seen.deinit(gpa);
        }
        // Freed on every way out: what `process` did not take.
        defer {
            for (jobs.items) |j| {
                gpa.free(j.abs);
                gpa.free(j.rel);
            }
            for (removes.items) |r| gpa.free(r);
        }
        for (paths) |path| {
            const rel = scan.relPath(gpa, s.root, path) orelse continue;
            const slot = seen.getOrPut(gpa, rel) catch oom();
            if (slot.found_existing) {
                gpa.free(rel);
                continue;
            }
            const name = std.fs.path.basename(path);
            if (std.mem.eql(u8, name, ".gitignore") or std.mem.eql(u8, name, ".ignore")) {
                rescan = true;
                continue;
            }
            // As the full walk: a symlink is not read, so a repository cannot point the
            // index at a file outside the workspace through one.
            const st_or_err = Io.Dir.cwd().statFile(s.io, path, .{ .follow_symlinks = false });
            if (st_or_err) |st| switch (st.kind) {
                .directory => {
                    // A directory appeared or moved in: its files raise no events of their own.
                    if (!w.rules.isIgnored(path, true)) rescan = true;
                    continue;
                },
                .file => {
                    if (w.rules.isIgnored(path, false)) {
                        if (w.files.contains(rel)) removes.append(gpa, gpa.dupe(u8, rel) catch oom()) catch oom();
                        continue;
                    }
                    const known = w.files.get(rel);
                    if (known) |k| if (k.mtime_ns == scan.mtimeNs(st) and k.size == st.size and s.limits.tier(k.size) == k.tier) continue;
                    jobs.append(gpa, .{ .abs = gpa.dupe(u8, path) catch oom(), .rel = gpa.dupe(u8, rel) catch oom(), .known = known }) catch oom();
                    continue;
                },
                else => {},
            } else |_| {}
            // Gone: the file itself, or a directory with files under it.
            if (w.files.contains(rel)) removes.append(gpa, gpa.dupe(u8, rel) catch oom()) catch oom();
            var it = w.files.keyIterator();
            while (it.next()) |k| {
                if (k.len > rel.len and std.mem.startsWith(u8, k.*, rel) and k.*[rel.len] == '/')
                    removes.append(gpa, gpa.dupe(u8, k.*) catch oom()) catch oom();
            }
        }
        if (rescan) return w.fullScan();
        if (jobs.items.len == 0 and removes.items.len == 0) return;
        try w.process(jobs.items, removes.items);
        jobs.clearRetainingCapacity();
        removes.clearRetainingCapacity();
    }

    /// Runs `jobs` through the extraction threads and commits the results in batches. Takes
    /// the jobs and the removes (their paths are freed).
    fn process(w: *Writer, jobs: []const Job, removes: []const []const u8) !void {
        const s = w.shared;
        const gpa = s.gpa;
        const io = s.io;
        {
            s.status_lock.lockUncancelable(io);
            defer s.status_lock.unlock(io);
            s.status.state = .indexing;
            s.status.done = 0;
            s.status.total = jobs.len;
        }
        var batch: Batch = .{};
        defer batch.deinit(gpa);
        batch.removes.appendSlice(gpa, removes) catch oom();
        const n_chunks = std.math.divCeil(usize, jobs.len, chunk_len) catch unreachable;
        if (n_chunks == 0) return w.commit(&batch);

        // A bounded queue makes extraction wait for commits instead of piling up results.
        var pool: Pool = .{ .shared = s, .jobs = jobs, .n_chunks = n_chunks, .capacity = w.threads * 2 };
        defer pool.results.deinit(gpa);
        const n_threads = @min(w.threads, n_chunks);
        const threads = gpa.alloc(std.Thread, n_threads) catch oom();
        defer gpa.free(threads);
        var spawned: usize = 0;
        defer for (threads[0..spawned]) |th| th.join();
        for (threads) |*th| {
            th.* = std.Thread.spawn(.{}, Pool.work, .{&pool}) catch break;
            spawned += 1;
        }
        // Without a thread, the writer does the work itself, holding every result (nobody
        // else would take them while it works).
        if (spawned == 0) {
            pool.capacity = std.math.maxInt(usize);
            pool.work();
        }

        var err: ?anyerror = null;
        var done: u64 = 0;
        for (0..n_chunks) |_| {
            const results = pool.take(io);
            defer gpa.free(results);
            for (results) |r| {
                done += 1;
                if (err != null) {
                    freeResult(gpa, r);
                    continue;
                }
                switch (r) {
                    .unchanged => {},
                    .touch => |t| batch.touches.append(gpa, .{ .path = t.rel, .mtime_ns = t.mtime_ns }) catch oom(),
                    .remove => |rel| batch.removes.append(gpa, rel) catch oom(),
                    .upsert => |u| {
                        batch.bytes += u.data.size;
                        batch.writes.append(gpa, u) catch oom();
                    },
                }
            }
            s.setProgress(done, null);
            if (err == null and (batch.writes.items.len + batch.touches.items.len >= batch_files or batch.bytes >= batch_bytes)) {
                w.commit(&batch) catch |e| {
                    err = e;
                };
            }
        }
        if (err) |e| return e;
        return w.commit(&batch);
    }

    /// Interns names, commits `batch`, and applies the outcome to the trigram store and the
    /// in-memory maps. The batch is emptied either way.
    fn commit(w: *Writer, batch: *Batch) !void {
        if (batch.isEmpty()) return;
        const s = w.shared;
        const gpa = s.gpa;
        defer batch.clear(gpa);
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        // Names the table lacks, with the ids they get; keys point into the extracted data.
        var new_names: std.StringArrayHashMapUnmanaged(u32) = .empty;
        const upserts = arena.alloc(store.FileWrite, batch.writes.items.len) catch oom();
        var trigrams: std.StringHashMapUnmanaged(struct { tris: []const trigram.Trigram, size: u64 }) = .empty;
        {
            s.names_lock.lockSharedUncancelable(s.io);
            defer s.names_lock.unlockShared(s.io);
            for (batch.writes.items, upserts) |*u, *fw| {
                const d = &u.data;
                const defs = arena.alloc(store.FileWrite.Def, d.tags.defs.len) catch oom();
                for (d.tags.defs, defs) |tag, *def| def.* = .{ .name_id = w.intern(arena, &new_names, tag.name), .kind = tag.kind, .span = tag.span };
                const refs = arena.alloc(store.RefEntry, d.tags.refs.len) catch oom();
                for (d.tags.refs, refs) |tag, *ref| ref.* = .{ .name_id = w.intern(arena, &new_names, tag.name), .kind = tag.kind, .line = tag.span.line, .col = tag.span.col };
                std.sort.insertion(store.RefEntry, refs, {}, refBefore);
                const imports = arena.alloc(store.FileWrite.Import, d.imports.len) catch oom();
                for (d.imports, imports) |imp, *out| out.* = .{ .module = imp.module, .key = imp.key, .target = imp.stem, .line = imp.line };
                trigrams.put(arena, u.rel, .{ .tris = d.trigrams, .size = d.size }) catch oom();
                fw.* = .{
                    .path = u.rel,
                    .mtime_ns = u.mtime_ns,
                    .size = d.size,
                    .hash = d.hash,
                    .tier = d.tier,
                    .lang = d.lang,
                    .module = d.module,
                    .defs = defs,
                    .refs = refs,
                    .imports = imports,
                };
            }
        }
        const names = arena.alloc(store.WriteBatch.Name, new_names.count()) catch oom();
        for (new_names.keys(), new_names.values(), names) |n, id, *out| out.* = .{ .id = id, .name = n };
        const store_batch: store.WriteBatch = .{
            .names = names,
            .upserts = upserts,
            .touches = batch.touches.items,
            .removes = batch.removes.items,
        };
        const outcome = try w.db.commit(arena, &store_batch);

        for (outcome.removed) |id| s.text.remove(id);
        for (outcome.inserted) |ins| {
            if (trigrams.get(ins.path)) |tr| s.text.insert(ins.id, tr.tris, tr.size);
        }
        {
            s.names_lock.lockUncancelable(s.io);
            defer s.names_lock.unlock(s.io);
            // `intern` above only made ids for names the table lacked.
            for (new_names.keys(), new_names.values()) |n, id| std.debug.assert(s.names.insert(n, id) == id);
        }
        for (store_batch.removes) |rel| w.forget(rel);
        var inserted: std.StringHashMapUnmanaged(u32) = .empty;
        for (outcome.inserted) |ins| inserted.put(arena, ins.path, ins.id) catch oom();
        for (upserts) |u| {
            const tier = u.tier orelse {
                w.forget(u.path);
                continue;
            };
            const id = inserted.get(u.path) orelse {
                w.forget(u.path);
                continue;
            };
            const slot = w.files.getOrPut(gpa, u.path) catch oom();
            if (!slot.found_existing) slot.key_ptr.* = gpa.dupe(u8, u.path) catch oom();
            slot.value_ptr.* = .{ .id = id, .mtime_ns = u.mtime_ns, .size = u.size, .hash = u.hash, .tier = tier };
        }
        for (store_batch.touches) |t| {
            if (w.files.getPtr(t.path)) |f| f.mtime_ns = t.mtime_ns;
        }
        s.generation.store(outcome.generation, .release);
        if (s.text.shouldFlush()) {
            try s.text.flush();
            w.wake.signal(s.io);
        }
    }

    /// The id of `name`: the table's, else a new one, recorded in `new_names`.
    fn intern(w: *Writer, arena: Allocator, new_names: *std.StringArrayHashMapUnmanaged(u32), name: []const u8) u32 {
        if (w.shared.names.get(name)) |id| return id;
        const slot = new_names.getOrPut(arena, name) catch oom();
        if (!slot.found_existing) {
            slot.value_ptr.* = w.next_name_id;
            w.next_name_id += 1;
        }
        return slot.value_ptr.*;
    }

    fn forget(w: *Writer, rel: []const u8) void {
        if (w.files.fetchRemove(rel)) |kv| w.shared.gpa.free(kv.key);
    }

    fn writeEdges(w: *Writer, edges: []const store.Edge, replace: []const store.Replace) !void {
        try w.db.writeEdges(w.shared.gpa, edges, replace);
        w.shared.generation.store(try w.db.generation(), .release);
    }
};

fn refBefore(_: void, a: store.RefEntry, b: store.RefEntry) bool {
    return a.line < b.line or (a.line == b.line and a.col < b.col);
}

fn constSlices(xs: [][]u8) []const []const u8 {
    return @ptrCast(xs);
}

/// The extraction threads of one `process` call: they take chunks of jobs in turn and queue
/// each chunk's results, at most `capacity` chunks ahead of the writer.
const Pool = struct {
    shared: *Shared,
    jobs: []const Job,
    n_chunks: usize,
    next: std.atomic.Value(usize) = .init(0),
    mutex: Io.Mutex = .init,
    not_full: Io.Condition = .init,
    not_empty: Io.Condition = .init,
    results: std.ArrayList([]JobResult) = .empty,
    capacity: usize,

    fn work(p: *Pool) void {
        lowerThreadPriority();
        const s = p.shared;
        var scratch: extract.Scratch = .init(s.gpa);
        defer scratch.deinit();
        while (true) {
            const i = p.next.fetchAdd(1, .monotonic);
            if (i >= p.n_chunks) return;
            const chunk = p.jobs[i * chunk_len .. @min(p.jobs.len, (i + 1) * chunk_len)];
            const out = s.gpa.alloc(JobResult, chunk.len) catch oom();
            for (chunk, out) |job, *o| o.* = runJob(s, &scratch, job);
            p.mutex.lockUncancelable(s.io);
            defer p.mutex.unlock(s.io);
            while (p.results.items.len >= p.capacity) p.not_full.waitUncancelable(s.io, &p.mutex);
            p.results.append(s.gpa, out) catch oom();
            p.not_empty.signal(s.io);
        }
    }

    fn take(p: *Pool, io: Io) []JobResult {
        p.mutex.lockUncancelable(io);
        defer p.mutex.unlock(io);
        while (p.results.items.len == 0) p.not_empty.waitUncancelable(io, &p.mutex);
        const r = p.results.orderedRemove(0);
        p.not_full.signal(io);
        return r;
    }
};

fn freeUpsert(gpa: Allocator, u: *Batch.Upsert) void {
    u.data.deinit();
    gpa.free(u.bytes);
    gpa.free(u.rel);
}

fn freeResult(gpa: Allocator, r: JobResult) void {
    switch (r) {
        .unchanged => {},
        .touch => |t| gpa.free(t.rel),
        .remove => |rel| gpa.free(rel),
        .upsert => |u| {
            var copy = u;
            freeUpsert(gpa, &copy);
        },
    }
}

/// Reads and extracts one file. The job's paths are its own: `rel` moves into the result
/// (or is freed), `abs` is freed.
fn runJob(s: *Shared, scratch: *extract.Scratch, job: Job) JobResult {
    const gpa = s.gpa;
    defer gpa.free(job.abs);
    const bytes = Io.Dir.cwd().readFileAlloc(s.io, job.abs, gpa, .unlimited) catch {
        if (job.known != null) return .{ .remove = job.rel };
        gpa.free(job.rel);
        return .unchanged;
    };
    var keep = false;
    defer if (!keep) gpa.free(bytes);
    const mtime_ns = if (Io.Dir.cwd().statFile(s.io, job.abs, .{})) |st| scan.mtimeNs(st) else |_| 0;
    const hash = extract.contentHash(bytes);
    if (job.known) |k| {
        if (k.hash == hash and k.size == bytes.len and k.mtime_ns != std.math.minInt(i64) and s.limits.tier(k.size) == k.tier)
            return .{ .touch = .{ .rel = job.rel, .mtime_ns = mtime_ns } };
    }
    var data = extract.extractFile(gpa, scratch, s.registry, s.limits, job.rel, bytes);
    keep = data.tier != null;
    if (data.tier == null) {
        data.deinit();
        if (job.known != null) return .{ .remove = job.rel };
        gpa.free(job.rel);
        return .unchanged;
    }
    // The extracted strings point into `bytes` and `rel`: both go along with them.
    return .{ .upsert = .{ .rel = job.rel, .mtime_ns = mtime_ns, .data = data, .bytes = bytes } };
}
