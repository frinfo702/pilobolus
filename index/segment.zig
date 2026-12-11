//! The trigram store: immutable segment files, an in-memory delta, and tombstones. Port of
//! `crates/editor_index/src/segment.rs`, behavior for behavior, on a file format of its own
//! (the Rust one is an `fst` map and roaring bitmaps; see below).
//!
//! A segment maps each trigram to the set of file ids that contain it. Files are never
//! rewritten: new and changed files go into the in-memory delta, which is written out as a
//! new segment once it grows; a removed file's id goes into the tombstone set. A
//! low-priority thread merges small segments into larger ones and drops the tombstoned ids
//! they held.
//!
//! The `MANIFEST` lists the live segments and the tombstone file, and is replaced by an
//! atomic rename. Nothing here is fsynced: a killed process loses at most the delta, which
//! the index rebuilds from the files table on the next start, and a damaged segment fails its
//! checksum and makes the index rebuild.
//!
//! A segment file is the posting lists (`IdSet` encodings, in trigram order), then the
//! trigram table (16 bytes a trigram: the trigram, its list's length, and its offset, little
//! endian), then the covered files' set, then a 40-byte footer: the magic, the three
//! sections' lengths and the XXH3 of everything before the footer. Postings are read with
//! positional reads; the table and the covered set live on the heap.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const IdSet = @import("idset.zig").IdSet;
const trigram = @import("trigram.zig");
const Trigram = trigram.Trigram;
const Query = trigram.Query;
const paths = @import("paths.zig");

const log = std.log.scoped(.index);

pub const Stats = struct {
    segments: usize = 0,
    disk_bytes: u64 = 0,
    delta_files: u64 = 0,
    tombstones: u64 = 0,
};

/// Version 2: version 1 is the Rust format, which this port does not read.
const manifest_version = 2;
const magic = "PBTRI\x00\x00\x02";
const footer_len = 40;
const table_entry_len = 16;
const manifest_name = "MANIFEST";
/// Write the delta out once it holds this much source text or this many files.
pub const flush_bytes: u64 = 32 << 20;
pub const default_flush_files: u64 = 8192;
/// Merge once there are more segments than this.
pub const max_segments = 8;
/// How many of the smallest segments one merge step combines.
const merge_fan_in = 4;

pub const Error = error{ Corrupt, ManifestVersion } || Io.File.OpenError || Io.File.ReadPositionalError ||
    Io.File.StatError || Io.Dir.RenameError || Io.File.Writer.Error || Io.Dir.ReadFileAllocError ||
    Io.Dir.Iterator.Error || Io.Cancelable || error{ WriteFailed, NotADirectory, WrongOwner, NotPrivate, StatFailed };

const ManifestSegment = struct { name: []const u8, len: u64, checksum: u64 };

const Manifest = struct {
    version: u32,
    next_segment: u64 = 0,
    segments: []const ManifestSegment = &.{},
    tombstones: ?[]const u8 = null,
};

const TableEntry = struct { tri: Trigram, len: u32, offset: u64 };

/// A segment file, open for positional reads. Shared by the states that list it, counted.
const DiskSegment = struct {
    refs: std.atomic.Value(u32) = .init(1),
    name: []u8,
    len: u64,
    checksum: u64,
    file: Io.File,
    /// Sorted by trigram.
    table: []TableEntry,
    covered: IdSet,

    fn open(gpa: Allocator, io: Io, dir: Io.Dir, listed: ManifestSegment) Error!*DiskSegment {
        const file = try dir.openFile(io, listed.name, .{});
        errdefer file.close(io);
        const len = (try file.stat(io)).size;
        if (len != listed.len or len < footer_len) {
            log.warn("{s} is {d} bytes, manifest says {d}", .{ listed.name, len, listed.len });
            return error.Corrupt;
        }
        var footer: [footer_len]u8 = undefined;
        if (try file.readPositionalAll(io, &footer, len - footer_len) != footer_len) return error.Corrupt;
        if (!std.mem.eql(u8, footer[0..8], magic)) return error.Corrupt;
        const word = struct {
            fn at(f: *const [footer_len]u8, i: usize) u64 {
                return std.mem.readInt(u64, f[8 + i * 8 ..][0..8], .little);
            }
        }.at;
        const postings_len = word(&footer, 0);
        const table_len = word(&footer, 1);
        const covered_len = word(&footer, 2);
        const checksum = word(&footer, 3);
        if (postings_len +| table_len +| covered_len +| footer_len != len or table_len % table_entry_len != 0) return error.Corrupt;
        if (checksum != listed.checksum) return error.Corrupt;

        const raw = gpa.alloc(u8, @intCast(table_len + covered_len)) catch oom();
        defer gpa.free(raw);
        if (try file.readPositionalAll(io, raw, postings_len) != raw.len) return error.Corrupt;
        const table = gpa.alloc(TableEntry, @intCast(table_len / table_entry_len)) catch oom();
        errdefer gpa.free(table);
        for (table, 0..) |*e, i| {
            const b = raw[i * table_entry_len ..][0..table_entry_len];
            e.* = .{
                .tri = std.mem.readInt(u32, b[0..4], .little),
                .len = std.mem.readInt(u32, b[4..8], .little),
                .offset = std.mem.readInt(u64, b[8..16], .little),
            };
            if (e.offset +| e.len > postings_len) return error.Corrupt;
            if (i > 0 and table[i - 1].tri >= e.tri) return error.Corrupt;
        }
        const covered = try IdSet.decode(gpa, raw[@intCast(table_len)..]);
        const seg = gpa.create(DiskSegment) catch oom();
        seg.* = .{
            .name = gpa.dupe(u8, listed.name) catch oom(),
            .len = len,
            .checksum = checksum,
            .file = file,
            .table = table,
            .covered = covered,
        };
        return seg;
    }

    fn meta(s: *const DiskSegment) ManifestSegment {
        return .{ .name = s.name, .len = s.len, .checksum = s.checksum };
    }

    fn ref(s: *DiskSegment) *DiskSegment {
        _ = s.refs.fetchAdd(1, .monotonic);
        return s;
    }

    fn unref(s: *DiskSegment, gpa: Allocator, io: Io) void {
        if (s.refs.fetchSub(1, .acq_rel) != 1) return;
        s.file.close(io);
        gpa.free(s.name);
        gpa.free(s.table);
        s.covered.deinit(gpa);
        gpa.destroy(s);
    }

    fn find(s: *const DiskSegment, tri: Trigram) ?TableEntry {
        const i = std.sort.lowerBound(TableEntry, s.table, tri, struct {
            fn order(key: Trigram, e: TableEntry) std.math.Order {
                return std.math.order(key, e.tri);
            }
        }.order);
        return if (i < s.table.len and s.table[i].tri == tri) s.table[i] else null;
    }

    fn postings(s: *const DiskSegment, gpa: Allocator, io: Io, tri: Trigram) EvalError!IdSet {
        const e = s.find(tri) orelse return .empty;
        const buf = gpa.alloc(u8, e.len) catch oom();
        defer gpa.free(buf);
        if (try s.file.readPositionalAll(io, buf, e.offset) != buf.len) return error.Corrupt;
        return IdSet.decode(gpa, buf);
    }

    fn eval(s: *const DiskSegment, gpa: Allocator, io: Io, q: *const Query) EvalError!IdSet {
        const Ctx = struct {
            s: *const DiskSegment,
            io: Io,
            fn get(c: @This(), a: Allocator, tri: Trigram) EvalError!IdSet {
                return c.s.postings(a, c.io, tri);
            }
        };
        return evalQuery(gpa, q, &s.covered, Ctx{ .s = s, .io = io });
    }

    fn verify(s: *const DiskSegment, gpa: Allocator, io: Io) Error!void {
        const len = s.len - footer_len;
        var hasher: std.hash.XxHash3 = .init(0);
        const buf = gpa.alloc(u8, 1 << 20) catch oom();
        defer gpa.free(buf);
        var pos: u64 = 0;
        while (pos < len) {
            const n: usize = @intCast(@min(len - pos, buf.len));
            if (try s.file.readPositionalAll(io, buf[0..n], pos) != n) return error.Corrupt;
            hasher.update(buf[0..n]);
            pos += n;
        }
        if (hasher.final() != s.checksum) {
            log.warn("{s} checksum mismatch", .{s.name});
            return error.Corrupt;
        }
    }
};

const EvalError = IdSet.DecodeError || Io.File.ReadPositionalError;

/// The files of `all` that `q` lets through, `postings` giving each trigram's files.
fn evalQuery(gpa: Allocator, q: *const Query, all: *const IdSet, ctx: anytype) EvalError!IdSet {
    switch (q.*) {
        .all => return all.clone(gpa),
        .tri => |tri| return ctx.get(gpa, tri),
        .@"and" => |parts| {
            var acc: ?IdSet = null;
            errdefer if (acc) |*a| a.deinit(gpa);
            for (parts) |*p| {
                var b = try evalQuery(gpa, p, all, ctx);
                if (acc) |*a| {
                    a.intersectWith(&b);
                    b.deinit(gpa);
                } else acc = b;
                if (acc.?.isEmpty()) break;
            }
            return acc orelse all.clone(gpa);
        },
        .@"or" => |parts| {
            var acc: IdSet = .empty;
            errdefer acc.deinit(gpa);
            for (parts) |*p| {
                var b = try evalQuery(gpa, p, all, ctx);
                defer b.deinit(gpa);
                acc.unionWith(gpa, &b);
            }
            return acc;
        },
    }
}

const MemSegment = struct {
    postings: std.AutoHashMapUnmanaged(Trigram, IdSet) = .empty,
    /// Live files held here; a removed one leaves its postings until the next flush.
    covered: IdSet = .empty,
    bytes: u64 = 0,

    fn deinit(m: *MemSegment, gpa: Allocator) void {
        var it = m.postings.valueIterator();
        while (it.next()) |v| v.deinit(gpa);
        m.postings.deinit(gpa);
        m.covered.deinit(gpa);
        m.* = .{};
    }
};

/// The listed segments and tombstones: replaced as a whole (clone, edit, publish), and
/// shared, counted, with the readers that took it.
const DiskState = struct {
    refs: std.atomic.Value(u32) = .init(1),
    segments: std.ArrayList(*DiskSegment) = .empty,
    tombstones: IdSet = .empty,
    next_segment: u64 = 0,
    tombstone_file: ?[]u8 = null,
    /// Bumped by every `clear`; a merge that started before one must not commit its result
    /// into the cleared state. Not persisted: it only orders work within a run.
    clear_epoch: u64 = 0,

    fn clone(s: *const DiskState, gpa: Allocator) *DiskState {
        const c = gpa.create(DiskState) catch oom();
        c.* = .{
            .segments = s.segments.clone(gpa) catch oom(),
            .tombstones = s.tombstones.clone(gpa),
            .next_segment = s.next_segment,
            .tombstone_file = if (s.tombstone_file) |f| gpa.dupe(u8, f) catch oom() else null,
            .clear_epoch = s.clear_epoch,
        };
        for (c.segments.items) |seg| _ = seg.ref();
        return c;
    }

    fn unref(s: *DiskState, gpa: Allocator, io: Io) void {
        if (s.refs.fetchSub(1, .acq_rel) != 1) return;
        for (s.segments.items) |seg| seg.unref(gpa, io);
        s.segments.deinit(gpa);
        s.tombstones.deinit(gpa);
        if (s.tombstone_file) |f| gpa.free(f);
        gpa.destroy(s);
    }
};

/// A merged segment written to disk but not yet listed: what `mergeStep` computes outside
/// the writer lock before committing it.
const PendingMerge = struct {
    clear_epoch: u64,
    picked: []*DiskSegment,
    dead: IdSet,
    segment: *DiskSegment,

    fn deinit(p: *PendingMerge, gpa: Allocator, io: Io) void {
        for (p.picked) |s| s.unref(gpa, io);
        gpa.free(p.picked);
        p.dead.deinit(gpa);
        p.segment.unref(gpa, io);
    }
};

/// The file-backed trigram index.
pub const SegmentStore = struct {
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    disk_lock: Io.RwLock = .init,
    disk: *DiskState,
    mem_lock: Io.RwLock = .init,
    mem: MemSegment = .{},
    /// Held for every change to `disk` (flushes, merges, removals, clears), each of which
    /// clones the current state, edits it and publishes it.
    writer: Io.Mutex = .init,
    flush_files: u64 = default_flush_files,

    /// Opens the store in `dir_path` (absolute), creating it if needed. Fails if a listed
    /// segment is missing or malformed; the caller then clears and rebuilds.
    pub fn open(gpa: Allocator, io: Io, dir_path: []const u8) Error!*SegmentStore {
        try paths.createPrivateDir(gpa, io, dir_path);
        return openWith(gpa, io, dir_path, true);
    }

    /// Opens an existing store without changing anything on disk (`pb query` with no server
    /// running). Flushes and merges on it are not meant to be called.
    pub fn openReadOnly(gpa: Allocator, io: Io, dir_path: []const u8) Error!*SegmentStore {
        return openWith(gpa, io, dir_path, false);
    }

    /// Writes the delta out after this many files (default 8192) instead.
    pub fn setFlushFiles(s: *SegmentStore, files: u64) void {
        s.flush_files = @max(files, 1);
    }

    fn openWith(gpa: Allocator, io: Io, dir_path: []const u8, writable: bool) Error!*SegmentStore {
        const dir = try Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = writable });
        errdefer dir.close(io);
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const manifest: Manifest = if (dir.readFileAlloc(io, manifest_name, arena, .unlimited)) |bytes|
            std.json.parseFromSliceLeaky(Manifest, arena, bytes, .{}) catch return error.Corrupt
        else |e| switch (e) {
            error.FileNotFound => .{ .version = manifest_version },
            else => return e,
        };
        if (manifest.version != manifest_version) return error.ManifestVersion;

        const state = gpa.create(DiskState) catch oom();
        state.* = .{ .next_segment = manifest.next_segment };
        errdefer state.unref(gpa, io);
        for (manifest.segments) |meta| {
            const seg = try DiskSegment.open(gpa, io, dir, meta);
            state.segments.append(gpa, seg) catch oom();
        }
        if (manifest.tombstones) |name| {
            const bytes = try dir.readFileAlloc(io, name, arena, .unlimited);
            state.tombstones = try IdSet.decode(gpa, bytes);
            state.tombstone_file = gpa.dupe(u8, name) catch oom();
        }
        // Leftovers of a write that never made it into the manifest.
        if (writable) {
            var stale: std.ArrayList([]const u8) = .empty;
            var it = dir.iterate();
            while (try it.next(io)) |entry| {
                if (std.mem.eql(u8, entry.name, manifest_name)) continue;
                if (manifest.tombstones) |tomb| if (std.mem.eql(u8, entry.name, tomb)) continue;
                const listed = for (manifest.segments) |m| {
                    if (std.mem.eql(u8, m.name, entry.name)) break true;
                } else false;
                if (!listed) stale.append(arena, arena.dupe(u8, entry.name) catch oom()) catch oom();
            }
            for (stale.items) |name| dir.deleteFile(io, name) catch {};
        }
        const s = gpa.create(SegmentStore) catch oom();
        s.* = .{ .gpa = gpa, .io = io, .dir = dir, .disk = state };
        return s;
    }

    pub fn deinit(s: *SegmentStore) void {
        const gpa = s.gpa;
        s.disk.unref(gpa, s.io);
        s.mem.deinit(gpa);
        s.dir.close(s.io);
        gpa.destroy(s);
    }

    /// The current state, counted: `unref` it when done.
    fn current(s: *SegmentStore) *DiskState {
        s.disk_lock.lockSharedUncancelable(s.io);
        defer s.disk_lock.unlockShared(s.io);
        _ = s.disk.refs.fetchAdd(1, .monotonic);
        return s.disk;
    }

    /// Replaces the state with `state` (whose count passes to the store).
    fn publish(s: *SegmentStore, state: *DiskState) void {
        s.disk_lock.lockUncancelable(s.io);
        const old = s.disk;
        s.disk = state;
        s.disk_lock.unlock(s.io);
        old.unref(s.gpa, s.io);
    }

    /// A private copy of the current state to edit; the caller holds `writer`.
    fn editable(s: *SegmentStore) *DiskState {
        const cur = s.current();
        defer cur.unref(s.gpa, s.io);
        return cur.clone(s.gpa);
    }

    /// Writes a segment from the entries `next(ctx)` yields (ascending trigrams, sets owned by
    /// the callee) into a new file `name`, and opens it.
    fn writeSegment(s: *SegmentStore, name: []const u8, ctx: anytype, covered: *const IdSet) Error!*DiskSegment {
        const gpa = s.gpa;
        const io = s.io;
        const tmp = std.fmt.allocPrint(gpa, "{s}.tmp", .{name}) catch oom();
        defer gpa.free(tmp);
        const file = try s.dir.createFile(io, tmp, .{ .permissions = .fromMode(0o600) });
        var file_open = true;
        defer if (file_open) file.close(io);
        var wbuf: [1 << 16]u8 = undefined;
        var fw = file.writer(io, &wbuf);
        const w = &fw.interface;
        var hasher: std.hash.XxHash3 = .init(0);
        var table: std.ArrayList(u8) = .empty;
        defer table.deinit(gpa);
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        var offset: u64 = 0;
        while (try ctx.next()) |entry| {
            var set = entry.set;
            defer set.deinit(gpa);
            if (set.isEmpty()) continue;
            buf.clearRetainingCapacity();
            set.encode(gpa, &buf);
            try w.writeAll(buf.items);
            hasher.update(buf.items);
            var e: [table_entry_len]u8 = undefined;
            std.mem.writeInt(u32, e[0..4], entry.tri, .little);
            std.mem.writeInt(u32, e[4..8], @intCast(buf.items.len), .little);
            std.mem.writeInt(u64, e[8..16], offset, .little);
            table.appendSlice(gpa, &e) catch oom();
            offset += buf.items.len;
        }
        try w.writeAll(table.items);
        hasher.update(table.items);
        buf.clearRetainingCapacity();
        covered.encode(gpa, &buf);
        try w.writeAll(buf.items);
        hasher.update(buf.items);
        const checksum = hasher.final();
        try w.writeAll(magic);
        for ([_]u64{ offset, table.items.len, buf.items.len, checksum }) |word| try w.writeInt(u64, word, .little);
        try w.flush();
        file.close(io);
        file_open = false;
        try s.dir.rename(tmp, s.dir, name, io);
        return DiskSegment.open(gpa, io, s.dir, .{
            .name = name,
            .len = offset + table.items.len + buf.items.len + footer_len,
            .checksum = checksum,
        });
    }

    fn writePrivate(s: *SegmentStore, name: []const u8, bytes: []const u8) Error!void {
        try s.dir.writeFile(s.io, .{ .sub_path = name, .data = bytes, .flags = .{ .permissions = .fromMode(0o600) } });
    }

    /// Persists `state`'s segment list and tombstones, then publishes it to readers.
    fn commit(s: *SegmentStore, state: *DiskState) Error!void {
        const gpa = s.gpa;
        errdefer state.unref(gpa, s.io);
        const old_tombstones = state.tombstone_file;
        state.tombstone_file = null;
        defer if (old_tombstones) |old| gpa.free(old);
        if (!state.tombstones.isEmpty()) {
            const name = std.fmt.allocPrint(gpa, "tomb-{d:0>8}.bin", .{state.next_segment}) catch oom();
            state.next_segment += 1;
            state.tombstone_file = name;
            var bytes: std.ArrayList(u8) = .empty;
            defer bytes.deinit(gpa);
            state.tombstones.encode(gpa, &bytes);
            try s.writePrivate(name, bytes.items);
        }
        const metas = gpa.alloc(ManifestSegment, state.segments.items.len) catch oom();
        defer gpa.free(metas);
        for (state.segments.items, metas) |seg, *m| m.* = seg.meta();
        const json = std.json.Stringify.valueAlloc(gpa, Manifest{
            .version = manifest_version,
            .next_segment = state.next_segment,
            .segments = metas,
            .tombstones = state.tombstone_file,
        }, .{}) catch oom();
        defer gpa.free(json);
        const tmp = manifest_name ++ ".tmp";
        try s.writePrivate(tmp, json);
        try s.dir.rename(tmp, s.dir, manifest_name, s.io);
        if (old_tombstones) |old| {
            if (state.tombstone_file == null or !std.mem.eql(u8, old, state.tombstone_file.?)) s.dir.deleteFile(s.io, old) catch {};
        }
        s.publish(state);
    }

    /// Records the trigrams of `file_id` (a new id: ids are never reused).
    pub fn insert(s: *SegmentStore, file_id: u32, trigrams: []const Trigram, source_bytes: u64) void {
        s.mem_lock.lockUncancelable(s.io);
        defer s.mem_lock.unlock(s.io);
        for (trigrams) |tri| {
            const slot = s.mem.postings.getOrPut(s.gpa, tri) catch oom();
            if (!slot.found_existing) slot.value_ptr.* = .empty;
            _ = slot.value_ptr.insert(s.gpa, file_id);
        }
        _ = s.mem.covered.insert(s.gpa, file_id);
        s.mem.bytes += source_bytes;
    }

    /// Forgets `file_id`.
    pub fn remove(s: *SegmentStore, file_id: u32) void {
        {
            s.mem_lock.lockUncancelable(s.io);
            defer s.mem_lock.unlock(s.io);
            if (s.mem.covered.remove(file_id)) return;
        }
        // Taken only after the `mem` lock is released: `flush` takes `mem` while it holds
        // `writer`, so the other order would deadlock against it. Every change to the disk
        // state is a clone, edit and publish under `writer`: without it, a merge committing
        // in between would be undone by this publish.
        s.writer.lockUncancelable(s.io);
        defer s.writer.unlock(s.io);
        const state = s.editable();
        const held = for (state.segments.items) |seg| {
            if (seg.covered.contains(file_id)) break true;
        } else false;
        if (held and state.tombstones.insert(s.gpa, file_id)) s.publish(state) else state.unref(s.gpa, s.io);
    }

    /// The live files that may match `query`, allocated in `gpa`.
    pub fn candidates(s: *SegmentStore, gpa: Allocator, query: *const Query) EvalError!IdSet {
        const disk = s.current();
        defer disk.unref(s.gpa, s.io);
        var out: IdSet = .empty;
        errdefer out.deinit(gpa);
        for (disk.segments.items) |seg| {
            var b = try seg.eval(gpa, s.io, query);
            defer b.deinit(gpa);
            out.unionWith(gpa, &b);
        }
        out.subtract(&disk.tombstones);
        s.mem_lock.lockSharedUncancelable(s.io);
        defer s.mem_lock.unlockShared(s.io);
        const Ctx = struct {
            m: *const MemSegment,
            fn get(c: @This(), a: Allocator, tri: Trigram) EvalError!IdSet {
                return if (c.m.postings.getPtr(tri)) |p| p.clone(a) else .empty;
            }
        };
        var from_mem = try evalQuery(gpa, query, &s.mem.covered, Ctx{ .m = &s.mem });
        defer from_mem.deinit(gpa);
        from_mem.intersectWith(&s.mem.covered);
        out.unionWith(gpa, &from_mem);
        return out;
    }

    /// Every live file id, allocated in `gpa`.
    pub fn liveFiles(s: *SegmentStore, gpa: Allocator) IdSet {
        const disk = s.current();
        defer disk.unref(s.gpa, s.io);
        var out: IdSet = .empty;
        for (disk.segments.items) |seg| out.unionWith(gpa, &seg.covered);
        out.subtract(&disk.tombstones);
        s.mem_lock.lockSharedUncancelable(s.io);
        defer s.mem_lock.unlockShared(s.io);
        out.unionWith(gpa, &s.mem.covered);
        return out;
    }

    /// Whether the in-memory delta is big enough to write out.
    pub fn shouldFlush(s: *SegmentStore) bool {
        s.mem_lock.lockSharedUncancelable(s.io);
        defer s.mem_lock.unlockShared(s.io);
        return s.mem.bytes >= flush_bytes or s.mem.covered.len() >= s.flush_files;
    }

    /// Writes the in-memory delta out as a segment and persists the tombstones.
    pub fn flush(s: *SegmentStore) Error!void {
        const gpa = s.gpa;
        s.writer.lockUncancelable(s.io);
        defer s.writer.unlock(s.io);
        const state = s.editable();
        var added = false;
        {
            errdefer state.unref(gpa, s.io);
            // Inserts come from the thread that flushes, so holding the shared lock only
            // keeps concurrent queries consistent.
            s.mem_lock.lockSharedUncancelable(s.io);
            defer s.mem_lock.unlockShared(s.io);
            if (!s.mem.covered.isEmpty()) {
                const keys = gpa.alloc(Trigram, s.mem.postings.count()) catch oom();
                defer gpa.free(keys);
                var it = s.mem.postings.keyIterator();
                for (keys) |*k| k.* = it.next().?.*;
                std.mem.sortUnstable(Trigram, keys, {}, std.sort.asc(Trigram));
                const name = std.fmt.allocPrint(gpa, "seg-{d:0>8}.tri", .{state.next_segment}) catch oom();
                defer gpa.free(name);
                state.next_segment += 1;
                var entries: MemEntries = .{ .gpa = gpa, .mem = &s.mem, .keys = keys };
                const seg = try s.writeSegment(name, &entries, &s.mem.covered);
                state.segments.append(gpa, seg) catch oom();
                added = true;
            }
        }
        try s.commit(state);
        if (added) {
            s.mem_lock.lockUncancelable(s.io);
            defer s.mem_lock.unlock(s.io);
            s.mem.deinit(gpa);
        }
    }

    const Entry = struct { tri: Trigram, set: IdSet };

    const MemEntries = struct {
        gpa: Allocator,
        mem: *const MemSegment,
        keys: []const Trigram,
        i: usize = 0,

        fn next(e: *MemEntries) Error!?Entry {
            if (e.i == e.keys.len) return null;
            const tri = e.keys[e.i];
            e.i += 1;
            var set = e.mem.postings.getPtr(tri).?.clone(e.gpa);
            set.intersectWith(&e.mem.covered);
            return .{ .tri = tri, .set = set };
        }
    };

    /// The union of the picked segments' postings, trigram by trigram, less `dead`.
    const MergeEntries = struct {
        gpa: Allocator,
        io: Io,
        picked: []const *DiskSegment,
        dead: *const IdSet,
        /// Where each picked segment's table is up to.
        at: []usize,

        fn next(e: *MergeEntries) Error!?Entry {
            var tri: ?Trigram = null;
            for (e.picked, e.at) |seg, i| {
                if (i < seg.table.len) tri = @min(tri orelse seg.table[i].tri, seg.table[i].tri);
            }
            const key = tri orelse return null;
            var set: IdSet = .empty;
            errdefer set.deinit(e.gpa);
            for (e.picked, e.at) |seg, *i| {
                if (i.* < seg.table.len and seg.table[i.*].tri == key) {
                    var b = try seg.postings(e.gpa, e.io, key);
                    defer b.deinit(e.gpa);
                    set.unionWith(e.gpa, &b);
                    i.* += 1;
                }
            }
            set.subtract(e.dead);
            return .{ .tri = key, .set = set };
        }
    };

    /// Picks segments to merge and writes their merge to a new file, outside the writer lock
    /// apart from naming it. Null when there is nothing worth merging.
    fn mergePrepare(s: *SegmentStore) Error!?PendingMerge {
        const gpa = s.gpa;
        const start = s.current();
        defer start.unref(gpa, s.io);
        var live = s.liveFiles(gpa);
        const live_len = live.len();
        live.deinit(gpa);
        if (start.segments.items.len <= max_segments and start.tombstones.len() * 4 < @max(live_len, 1)) return null;
        const sorted = gpa.dupe(*DiskSegment, start.segments.items) catch oom();
        defer gpa.free(sorted);
        std.sort.insertion(*DiskSegment, sorted, {}, struct {
            fn lessThan(_: void, a: *DiskSegment, b: *DiskSegment) bool {
                return a.len < b.len;
            }
        }.lessThan);
        const n = @min(sorted.len, merge_fan_in);
        if (n < 2 and start.tombstones.isEmpty()) return null;
        const picked = gpa.alloc(*DiskSegment, n) catch oom();
        for (picked, sorted[0..n]) |*p, seg| p.* = seg.ref();
        var dead = start.tombstones.clone(gpa);
        errdefer {
            for (picked) |p| p.unref(gpa, s.io);
            gpa.free(picked);
            dead.deinit(gpa);
        }
        var covered: IdSet = .empty;
        defer covered.deinit(gpa);
        for (picked) |p| covered.unionWith(gpa, &p.covered);
        covered.subtract(&dead);

        const name = name: {
            s.writer.lockUncancelable(s.io);
            defer s.writer.unlock(s.io);
            const state = s.editable();
            const name = std.fmt.allocPrint(gpa, "seg-{d:0>8}.tri", .{state.next_segment}) catch oom();
            state.next_segment += 1;
            s.publish(state);
            break :name name;
        };
        defer gpa.free(name);
        const at = gpa.alloc(usize, n) catch oom();
        defer gpa.free(at);
        @memset(at, 0);
        var entries: MergeEntries = .{ .gpa = gpa, .io = s.io, .picked = picked, .dead = &dead, .at = at };
        const segment = try s.writeSegment(name, &entries, &covered);
        return .{
            // `start`'s epoch, not the fresher read taken to name the file: `picked` comes
            // from `start`, so a clear between the two must still discard this merge.
            .clear_epoch = start.clear_epoch,
            .picked = picked,
            .dead = dead,
            .segment = segment,
        };
    }

    /// Lists a prepared merge in place of the segments it replaces. A `clear` since
    /// `mergePrepare` read the state discards it instead: committing it would bring back the
    /// files the clear dropped.
    fn mergeCommit(s: *SegmentStore, pending: *PendingMerge) Error!bool {
        const gpa = s.gpa;
        defer pending.deinit(gpa, s.io);
        s.writer.lockUncancelable(s.io);
        defer s.writer.unlock(s.io);
        const state = s.editable();
        if (state.clear_epoch != pending.clear_epoch) {
            state.unref(gpa, s.io);
            s.dir.deleteFile(s.io, pending.segment.name) catch {};
            return false;
        }
        var kept: usize = 0;
        for (state.segments.items) |seg| {
            const was_picked = for (pending.picked) |p| {
                if (std.mem.eql(u8, p.name, seg.name)) break true;
            } else false;
            if (was_picked) {
                seg.unref(gpa, s.io);
            } else {
                state.segments.items[kept] = seg;
                kept += 1;
            }
        }
        state.segments.shrinkRetainingCapacity(kept);
        state.segments.append(gpa, pending.segment.ref()) catch oom();
        var merged: IdSet = .empty;
        defer merged.deinit(gpa);
        for (pending.picked) |p| merged.unionWith(gpa, &p.covered);
        merged.intersectWith(&pending.dead);
        state.tombstones.subtract(&merged);
        try s.commit(state);
        for (pending.picked) |p| s.dir.deleteFile(s.io, p.name) catch {};
        return true;
    }

    /// Merges some small segments; returns whether the index changed.
    pub fn mergeStep(s: *SegmentStore) Error!bool {
        var pending = try s.mergePrepare() orelse return false;
        return s.mergeCommit(&pending);
    }

    /// Checks every segment's checksum.
    pub fn verify(s: *SegmentStore) Error!void {
        const disk = s.current();
        defer disk.unref(s.gpa, s.io);
        for (disk.segments.items) |seg| try seg.verify(s.gpa, s.io);
    }

    pub fn stats(s: *SegmentStore) Stats {
        const disk = s.current();
        defer disk.unref(s.gpa, s.io);
        s.mem_lock.lockSharedUncancelable(s.io);
        defer s.mem_lock.unlockShared(s.io);
        var bytes: u64 = 0;
        for (disk.segments.items) |seg| bytes += seg.len;
        return .{
            .segments = disk.segments.items.len,
            .disk_bytes = bytes,
            .delta_files = s.mem.covered.len(),
            .tombstones = disk.tombstones.len(),
        };
    }

    /// Drops everything (before a rebuild).
    pub fn clear(s: *SegmentStore) Error!void {
        const gpa = s.gpa;
        s.writer.lockUncancelable(s.io);
        defer s.writer.unlock(s.io);
        const old = s.current();
        defer old.unref(gpa, s.io);
        const state = gpa.create(DiskState) catch oom();
        state.* = .{
            .next_segment = old.next_segment,
            .clear_epoch = old.clear_epoch + 1,
            // So that `commit` unlinks the pre-clear tombstone file rather than leaving it to
            // the next open's sweep.
            .tombstone_file = if (old.tombstone_file) |f| gpa.dupe(u8, f) catch oom() else null,
        };
        try s.commit(state);
        for (old.segments.items) |seg| s.dir.deleteFile(s.io, seg.name) catch {};
        s.mem_lock.lockUncancelable(s.io);
        defer s.mem_lock.unlock(s.io);
        s.mem.deinit(gpa);
    }
};

const t = std.testing;

const TestStore = struct {
    tmp: t.TmpDir,
    root: [:0]u8,
    store: *SegmentStore,
    scratch: trigram.Scratch,
    arena: std.heap.ArenaAllocator,

    fn init() !TestStore {
        var tmp = t.tmpDir(.{});
        const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
        return .{
            .tmp = tmp,
            .root = root,
            .store = try SegmentStore.open(t.allocator, t.io, root),
            .scratch = .init(t.allocator),
            .arena = .init(t.allocator),
        };
    }

    fn deinit(ts: *TestStore) void {
        ts.store.deinit();
        ts.scratch.deinit();
        ts.arena.deinit();
        t.allocator.free(ts.root);
        ts.tmp.cleanup();
    }

    fn reopen(ts: *TestStore) !void {
        ts.store.deinit();
        ts.store = try SegmentStore.open(t.allocator, t.io, ts.root);
    }

    fn add(ts: *TestStore, id: u32, text: []const u8) void {
        ts.store.insert(id, ts.scratch.extract(text), text.len);
    }

    fn addFmt(ts: *TestStore, id: u32, comptime fmt: []const u8, args: anytype) void {
        var buf: [128]u8 = undefined;
        ts.add(id, std.fmt.bufPrint(&buf, fmt, args) catch unreachable);
    }

    fn query(ts: *TestStore, literal: []const u8) Query {
        return .literal(ts.arena.allocator(), literal);
    }

    fn expectCandidates(ts: *TestStore, q: Query, want: []const u32) !void {
        var got = try ts.store.candidates(t.allocator, &q);
        defer got.deinit(t.allocator);
        try t.expectEqualSlices(u32, want, got.ids.items);
    }

    fn exists(ts: *TestStore, name: []const u8) bool {
        ts.tmp.dir.access(t.io, name, .{}) catch return false;
        return true;
    }
};

test "delta, segments, tombstones and merges agree" {
    var ts = try TestStore.init();
    defer ts.deinit();
    const q = ts.query("parse_config");
    ts.add(1, "fn parse_config() {}");
    ts.add(2, "fn other() {}");
    try ts.expectCandidates(q, &.{1});
    try ts.store.flush();
    ts.add(3, "let x = parse_config();");
    try ts.expectCandidates(q, &.{ 1, 3 });
    ts.store.remove(1);
    ts.store.remove(3);
    try ts.expectCandidates(q, &.{});
    try ts.store.flush();
    var before: [20]u32 = undefined;
    for (10..30, &before) |id, *b| {
        ts.addFmt(@intCast(id), "call parse_config {d}", .{id});
        try ts.store.flush();
        b.* = @intCast(id);
    }
    try ts.expectCandidates(q, &before);
    while (try ts.store.mergeStep()) {}
    try t.expect(ts.store.stats().segments <= max_segments);
    try ts.expectCandidates(q, &before);
    try ts.store.verify();

    // Reopening sees the same state, and the merge dropped the dead id 1.
    try ts.reopen();
    try ts.expectCandidates(q, &before);
    var live = ts.store.liveFiles(t.allocator);
    defer live.deinit(t.allocator);
    try t.expect(!live.contains(1));
    try t.expectEqual(21, live.len());
}

// Removals on this thread while another commits merges: no removal may undo a merge (and
// send `next_segment` backwards), and no merge may lose a removal.
test "removals during merges lose nothing" {
    var ts = try TestStore.init();
    defer ts.deinit();
    var stop: std.atomic.Value(bool) = .init(false);
    const merger = try std.Thread.spawn(.{}, struct {
        fn run(store: *SegmentStore, flag: *std.atomic.Value(bool)) void {
            while (!flag.load(.monotonic)) _ = store.mergeStep() catch |e| std.debug.panic("merge: {}", .{e});
        }
    }.run, .{ ts.store, &stop });
    const q = ts.query("shared_text");
    var live: std.AutoArrayHashMapUnmanaged(u32, void) = .empty;
    defer live.deinit(t.allocator);
    for (0..400) |r| {
        const round: u32 = @intCast(r);
        for (0..3) |k| {
            const id = round * 3 + @as(u32, @intCast(k));
            ts.addFmt(id, "fn shared_text_{d}() {{}}", .{id});
            try live.put(t.allocator, id, {});
        }
        try ts.store.flush();
        // Remove a file that is on disk by now.
        if (round >= 2) {
            const gone = (round - 2) * 3 + round % 3;
            ts.store.remove(gone);
            _ = live.swapRemove(gone);
        }
    }
    stop.store(true, .monotonic);
    merger.join();
    try ts.store.flush();
    const want = try t.allocator.dupe(u32, live.keys());
    defer t.allocator.free(want);
    std.mem.sortUnstable(u32, want, {}, std.sort.asc(u32));
    try ts.expectCandidates(q, want);
    try ts.reopen();
    try ts.expectCandidates(q, want);
    try ts.store.verify();
}

// A merge prepared before a clear (the rebuild path) is dropped, not committed into the
// cleared state where it would bring back the files the clear forgot.
test "a merge started before a clear is discarded" {
    var ts = try TestStore.init();
    defer ts.deinit();
    for (0..max_segments + 1) |id| {
        ts.addFmt(@intCast(id), "fn before_clear_{d}() {{}}", .{id});
        try ts.store.flush();
    }
    var pending = (try ts.store.mergePrepare()).?;
    const name = try t.allocator.dupe(u8, pending.segment.name);
    defer t.allocator.free(name);
    try ts.store.clear();
    try t.expect(!try ts.store.mergeCommit(&pending));
    var live = ts.store.liveFiles(t.allocator);
    try t.expect(live.isEmpty());
    live.deinit(t.allocator);
    try t.expectEqual(0, ts.store.stats().segments);
    try t.expect(!ts.exists(name));
    try ts.reopen();
    live = ts.store.liveFiles(t.allocator);
    try t.expect(live.isEmpty());
    live.deinit(t.allocator);

    // The clear raised the epoch rather than resetting it: merges after it still commit.
    for (0..max_segments + 1) |id| {
        ts.addFmt(@intCast(id), "fn after_clear_{d}() {{}}", .{id});
        try ts.store.flush();
    }
    var again = (try ts.store.mergePrepare()).?;
    const name2 = try t.allocator.dupe(u8, again.segment.name);
    defer t.allocator.free(name2);
    try t.expect(try ts.store.mergeCommit(&again));
    const disk = ts.store.current();
    defer disk.unref(t.allocator, t.io);
    const listed = for (disk.segments.items) |seg| {
        if (std.mem.eql(u8, seg.name, name2)) break true;
    } else false;
    try t.expect(listed);
}

test "opening sweeps files the manifest does not list" {
    var ts = try TestStore.init();
    defer ts.deinit();
    ts.add(1, "kept text");
    try ts.store.flush();
    const kept = try t.allocator.dupe(u8, ts.store.disk.segments.items[0].name);
    defer t.allocator.free(kept);
    for ([_][]const u8{ "seg-00000099.tri", "seg-00000099.tri.tmp", "tomb-00000098.bin", "MANIFEST.tmp" }) |name| {
        try ts.tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = "left over" });
    }
    try ts.reopen();
    for ([_][]const u8{ "seg-00000099.tri", "seg-00000099.tri.tmp", "tomb-00000098.bin", "MANIFEST.tmp" }) |name| {
        try t.expect(!ts.exists(name));
    }
    try t.expect(ts.exists(kept));
    try t.expect(ts.exists("MANIFEST"));
    try ts.expectCandidates(ts.query("kept"), &.{1});
    // A read-only open sweeps nothing.
    try ts.tmp.dir.writeFile(t.io, .{ .sub_path = "stray", .data = "" });
    const ro = try SegmentStore.openReadOnly(t.allocator, t.io, ts.root);
    ro.deinit();
    try t.expect(ts.exists("stray"));
}

test "a clear unlinks the tombstone file" {
    var ts = try TestStore.init();
    defer ts.deinit();
    ts.add(1, "fn tombstoned() {}");
    try ts.store.flush();
    ts.store.remove(1);
    try ts.store.flush();
    const tomb = try t.allocator.dupe(u8, ts.store.disk.tombstone_file.?);
    defer t.allocator.free(tomb);
    try t.expect(ts.exists(tomb));
    try ts.store.clear();
    try t.expect(!ts.exists(tomb));
}

test "a damaged segment fails to open" {
    var ts = try TestStore.init();
    defer ts.deinit();
    ts.add(1, "hello world");
    try ts.store.flush();
    const name = try t.allocator.dupe(u8, ts.store.disk.segments.items[0].name);
    defer t.allocator.free(name);
    // Any flipped byte: in the postings (the checksum), the table, the covered set, or the
    // footer.
    const bytes = try ts.tmp.dir.readFileAlloc(t.io, name, t.allocator, .unlimited);
    defer t.allocator.free(bytes);
    ts.store.deinit();
    defer ts.store = SegmentStore.openReadOnly(t.allocator, t.io, ts.root) catch unreachable;
    for (0..bytes.len) |i| {
        bytes[i] ^= 0xFF;
        try ts.tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = bytes });
        bytes[i] ^= 0xFF;
        // Opening reads the footer, the table and the covered set; only the full check
        // reads the postings.
        if (SegmentStore.openReadOnly(t.allocator, t.io, ts.root)) |s| {
            defer s.deinit();
            try t.expectError(error.Corrupt, s.verify());
        } else |e| try t.expectEqual(error.Corrupt, e);
    }
    try ts.tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = bytes });
}
