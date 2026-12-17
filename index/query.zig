//! Queries over the index: symbols, definitions and references by name, grep, file
//! dependencies, and stored LSP edges, with unsaved buffers overlaid on what is on disk. Port
//! of `crates/editor_index/src/query.rs`.
//!
//! Every query runs on the calling thread against pooled read connections and the shared
//! trigram store; none of them waits for the writer. Results are allocated in the arena the
//! caller passes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const extract = @import("extract.zig");
const index = @import("index.zig");
const lang = @import("lang.zig");
const names_mod = @import("names.zig");
const store = @import("store.zig");
const trigram = @import("trigram.zig");
const IdSet = @import("idset.zig").IdSet;
const regex = @import("../regex/regex.zig");
const syntax = @import("../regex/syntax.zig");

const Handle = index.Handle;
const Span = lang.Span;
const SymbolKind = lang.SymbolKind;
const MatchMode = names_mod.MatchMode;
const NameHit = names_mod.NameHit;

/// Where a result came from, in decreasing order of trust.
pub const Source = enum {
    /// A language server answered just now.
    lsp,
    /// A language server answered earlier (stored edge).
    edge,
    /// Tree-sitter tags.
    tags,
    /// A trigram search, verified against the text.
    trigram,
};

/// One result. Positions are 0-based; columns count UTF-8 bytes.
pub const Hit = struct {
    /// Relative to the workspace root, `/`-separated.
    path: []const u8,
    span: Span,
    /// The symbol's name, for symbol results.
    name: ?[]const u8 = null,
    kind: ?SymbolKind = null,
    /// The line the result is on (filled by `fillText`).
    text: []const u8 = "",
    source: Source,
    /// The file changed since the result was recorded.
    stale: bool = false,
    /// Index generation the result was read at.
    generation: u64,

    fn rank(h: Hit) u8 {
        return switch (h.source) {
            .lsp => 0,
            .edge => if (h.stale) 2 else 1,
            .tags => 3,
            .trigram => 4,
        };
    }
};

/// Merges result lists, keeping for each position the most trusted result (live LSP, fresh
/// edge, stale edge, tags, trigram), in the order of first appearance by rank.
pub fn merge(arena: Allocator, groups: []const []const Hit) []Hit {
    var all: std.ArrayList(Hit) = .empty;
    for (groups) |g| all.appendSlice(arena, g) catch oom();
    std.mem.sort(Hit, all.items, {}, struct {
        fn lessThan(_: void, a: Hit, b: Hit) bool {
            return a.rank() < b.rank();
        }
    }.lessThan);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var n: usize = 0;
    for (all.items) |h| {
        const key = std.fmt.allocPrint(arena, "{d}:{d}:{s}", .{ h.span.line, h.span.col, h.path }) catch oom();
        if ((seen.getOrPut(arena, key) catch oom()).found_existing) continue;
        all.items[n] = h;
        n += 1;
    }
    return all.items[0..n];
}

/// An unsaved buffer's content, shown to queries in place of the file on disk. Its
/// extraction is cached: keep it across queries. Reference-counted, as Rust shares it in an
/// `Arc`: concurrent queries hold it while the server's cache moves on.
pub const OverlayFile = struct {
    gpa: Allocator,
    bytes: []u8,
    hash: u64,
    refs: std.atomic.Value(u32) = .init(1),
    mutex: Io.Mutex = .init,
    data: ?extract.FileData = null,
    /// The path the data was extracted for (its module name points into it).
    data_rel: ?[]u8 = null,

    /// A copy of `bytes`, with one reference.
    pub fn create(gpa: Allocator, bytes: []const u8) *OverlayFile {
        const o = gpa.create(OverlayFile) catch oom();
        o.* = .{ .gpa = gpa, .bytes = gpa.dupe(u8, bytes) catch oom(), .hash = extract.contentHash(bytes) };
        return o;
    }

    pub fn retain(o: *OverlayFile) *OverlayFile {
        _ = o.refs.fetchAdd(1, .monotonic);
        return o;
    }

    /// Drops a reference, freeing the file with the last one.
    pub fn release(o: *OverlayFile) void {
        if (o.refs.fetchSub(1, .acq_rel) != 1) return;
        if (o.data) |*d| d.deinit();
        if (o.data_rel) |r| o.gpa.free(r);
        o.gpa.free(o.bytes);
        o.gpa.destroy(o);
    }

    fn dataFor(o: *OverlayFile, s: *index.Shared, rel: []const u8) *const extract.FileData {
        o.mutex.lockUncancelable(s.io);
        defer o.mutex.unlock(s.io);
        if (o.data == null) {
            var scratch: extract.Scratch = .init(o.gpa);
            defer scratch.deinit();
            o.data_rel = o.gpa.dupe(u8, rel) catch oom();
            o.data = extract.extractFile(o.gpa, &scratch, s.registry, s.limits, o.data_rel.?, o.bytes);
        }
        return &o.data.?;
    }
};

/// Unsaved buffers by relative path.
pub const Overlay = std.StringArrayHashMapUnmanaged(*OverlayFile);

/// The `n`th line of `bytes` as results show it (see `displayText`).
pub fn lineText(arena: Allocator, bytes: []const u8, n: u32) []const u8 {
    var it = std.mem.splitScalar(u8, bytes, '\n');
    var i: u32 = 0;
    while (it.next()) |line| : (i += 1) {
        if (i == n) return displayText(arena, line);
    }
    return "";
}

/// A line as results show it: without a `\r` ending, cut to 512 bytes, with invalid UTF-8
/// replaced as `String::from_utf8_lossy` does, without the remains of a character the cut
/// splits.
fn displayText(arena: Allocator, raw: []const u8) []const u8 {
    const line = if (std.mem.endsWith(u8, raw, "\r")) raw[0 .. raw.len - 1] else raw;
    var out: std.Io.Writer.Allocating = .init(arena);
    out.writer.print("{f}", .{std.unicode.fmtUtf8(line[0..@min(line.len, 512)])}) catch oom();
    var text = out.written();
    if (line.len > 512) {
        while (std.mem.endsWith(u8, text, "\u{FFFD}")) text = text[0 .. text.len - "\u{FFFD}".len];
    }
    return text;
}

/// What to look for with `grep`.
pub const GrepQuery = struct {
    pattern: []const u8,
    /// `pattern` is a regex rather than a literal.
    regex: bool = false,
    case_insensitive: bool = false,
    limit: usize,
};

/// Which way `deps` follows imports.
pub const DepDirection = enum {
    /// What the file imports.
    imports,
    /// What imports the file.
    importers,
};

/// A file dependency: `from` imports `module` (resolved to `to`, when found) on `line`.
pub const Dep = struct {
    from: []const u8,
    line: u32,
    module: []const u8,
    to: []const []const u8,
    generation: u64,
};

/// A pooled reader, given back by `release`.
const Reading = struct {
    s: *index.Shared,
    r: store.Reader,
    epoch: u64,

    fn get(h: Handle) !Reading {
        const lease = try h.shared.acquireReader();
        return .{ .s = h.shared, .r = lease.reader, .epoch = lease.epoch };
    }

    fn release(rd: Reading) void {
        rd.s.releaseReader(.{ .reader = rd.r, .epoch = rd.epoch });
    }
};

/// The current content hash of `rel`: the overlay's, else the indexed file's.
fn currentHash(r: *const store.Reader, arena: Allocator, rel: []const u8, overlay: *const Overlay) ?u64 {
    if (overlay.get(rel)) |o| return o.hash;
    const f = (r.file(arena, rel) catch return null) orelse return null;
    return f.hash;
}

fn lowerAscii(arena: Allocator, s: []const u8) []u8 {
    const out = arena.alloc(u8, s.len) catch oom();
    for (s, out) |c, *o| o.* = std.ascii.toLower(c);
    return out;
}

fn byScoreThenName(_: void, a: NameHit, b: NameHit) bool {
    if (a.score != b.score) return a.score > b.score;
    return std.mem.lessThan(u8, a.name, b.name);
}

/// Names matching `query`, best first.
pub fn searchNames(h: Handle, arena: Allocator, query: []const u8, mode: MatchMode, case_sensitive: bool, limit: usize) ![]NameHit {
    const s = h.shared;
    if (s.names_loaded.load(.acquire)) {
        s.names_lock.lockSharedUncancelable(s.io);
        defer s.names_lock.unlockShared(s.io);
        const hits = s.names.search(arena, query, mode, case_sensitive, limit);
        // The names point into the table: copy them before letting go of it.
        for (hits) |*hit| hit.name = arena.dupe(u8, hit.name) catch oom();
        return hits;
    }
    // The table is still loading (or this is a read-only handle): ask SQLite.
    const rd = try Reading.get(h);
    defer rd.release();
    var hits: std.ArrayList(NameHit) = .empty;
    switch (mode) {
        .exact, .prefix => for (try rd.r.namesLike(arena, query, mode == .prefix, limit *| 4)) |row| {
            hits.append(arena, .{ .id = row.id, .name = row.name, .score = 1000 - (@as(i64, @intCast(row.name.len)) - @as(i64, @intCast(query.len))) }) catch oom();
        },
        .fuzzy => {
            const Ctx = struct { arena: Allocator, q: []const u8, out: *std.ArrayList(NameHit) };
            try rd.r.allNames(Ctx{ .arena = arena, .q = lowerAscii(arena, query), .out = &hits }, struct {
                fn each(c: Ctx, id: u32, n: []const u8) void {
                    const score = names_mod.fuzzyScore(n, c.q) orelse return;
                    c.out.append(c.arena, .{ .id = id, .name = c.arena.dupe(u8, n) catch oom(), .score = score }) catch oom();
                }
            }.each);
        },
    }
    if (case_sensitive) {
        var n: usize = 0;
        for (hits.items) |hit| {
            const keep = switch (mode) {
                .exact => std.mem.eql(u8, hit.name, query),
                .prefix => std.mem.startsWith(u8, hit.name, query),
                .fuzzy => true,
            };
            if (!keep) continue;
            hits.items[n] = hit;
            n += 1;
        }
        hits.shrinkRetainingCapacity(n);
    }
    std.mem.sort(NameHit, hits.items, {}, byScoreThenName);
    return hits.items[0..@min(hits.items.len, limit)];
}

const Scored = struct { score: i64, hit: Hit };

/// Definitions whose names match `query`, best name first (`pb query symbol`, the symbol
/// picker). `kinds` filters by kind when not empty.
pub fn symbols(h: Handle, arena: Allocator, query: []const u8, mode: MatchMode, kinds: []const SymbolKind, limit: usize, overlay: *const Overlay) ![]Hit {
    const generation = h.generation();
    const case_sensitive = mode != .fuzzy and for (query) |c| {
        if (std.ascii.isUpper(c)) break true;
    } else false;
    // Some names are only referenced, never defined: ask for more than `limit`.
    const names = try searchNames(h, arena, query, mode, case_sensitive, @max(limit *| 4, 64));
    var score: std.StringHashMapUnmanaged(i64) = .empty;
    for (names) |n| score.put(arena, n.name, n.score) catch oom();
    const ids = arena.alloc(u32, names.len) catch oom();
    for (names, ids) |n, *id| id.* = n.id;
    const rows = blk: {
        const rd = try Reading.get(h);
        defer rd.release();
        break :blk try rd.r.defsForNames(arena, ids, kinds, limit *| 4);
    };
    var hits: std.ArrayList(Scored) = .empty;
    for (rows) |d| {
        if (overlay.contains(d.path)) continue;
        hits.append(arena, .{ .score = score.get(d.name) orelse 0, .hit = defHit(d, generation) }) catch oom();
    }
    const q_lower = lowerAscii(arena, query);
    for (overlay.keys(), overlay.values()) |rel, file| {
        for (file.dataFor(h.shared, rel).tags.defs) |tag| {
            if (kinds.len > 0 and std.mem.indexOfScalar(SymbolKind, kinds, tag.kind) == null) continue;
            const s = matchName(tag.name, query, q_lower, mode, case_sensitive) orelse continue;
            hits.append(arena, .{ .score = s, .hit = tagHit(arena, rel, tag, generation) }) catch oom();
        }
    }
    std.mem.sort(Scored, hits.items, {}, struct {
        fn lessThan(_: void, a: Scored, b: Scored) bool {
            if (a.score != b.score) return a.score > b.score;
            switch (std.mem.order(u8, a.hit.path, b.hit.path)) {
                .lt => return true,
                .gt => return false,
                .eq => return a.hit.span.line < b.hit.span.line,
            }
        }
    }.lessThan);
    const out = arena.alloc(Hit, @min(hits.items.len, limit)) catch oom();
    for (out, hits.items[0..out.len]) |*o, x| o.* = x.hit;
    return out;
}

fn byPosition(_: void, a: Hit, b: Hit) bool {
    switch (std.mem.order(u8, a.path, b.path)) {
        .lt => return true,
        .gt => return false,
        .eq => return a.span.line < b.span.line or (a.span.line == b.span.line and a.span.col < b.span.col),
    }
}

/// Definitions of exactly `name` from tags (`pb query def NAME`).
pub fn definitions(h: Handle, arena: Allocator, name: []const u8, kinds: []const SymbolKind, overlay: *const Overlay) ![]Hit {
    const all = try symbols(h, arena, name, .exact, kinds, 1000, overlay);
    var n: usize = 0;
    for (all) |hit| {
        if (!std.mem.eql(u8, hit.name.?, name)) continue;
        all[n] = hit;
        n += 1;
    }
    std.mem.sort(Hit, all[0..n], {}, byPosition);
    return all[0..n];
}

/// The definitions in one file, in order (a document-symbol fallback).
pub fn fileSymbols(h: Handle, arena: Allocator, rel: []const u8, overlay: *const Overlay) ![]Hit {
    const generation = h.generation();
    if (overlay.get(rel)) |file| {
        const defs = file.dataFor(h.shared, rel).tags.defs;
        const out = arena.alloc(Hit, defs.len) catch oom();
        for (defs, out) |tag, *o| o.* = tagHit(arena, rel, tag, generation);
        return out;
    }
    const rd = try Reading.get(h);
    defer rd.release();
    const rows = try rd.r.defsInFile(arena, rel);
    const out = arena.alloc(Hit, rows.len) catch oom();
    for (rows, out) |d, *o| o.* = defHit(d, generation);
    return out;
}

/// The indexed files among `candidates`, but those the overlay replaces, in path order: a
/// query that stops at its limit then keeps the first results by path, whatever the file ids
/// (which follow the order files were indexed in).
fn candidatePaths(r: *const store.Reader, arena: Allocator, candidates: *const IdSet, overlay: *const Overlay) ![]const struct { u32, []const u8 } {
    const Entry = struct { u32, []const u8 };
    var files: std.ArrayList(Entry) = .empty;
    for (candidates.ids.items) |id| {
        const f = (try r.fileById(arena, id)) orelse continue;
        if (overlay.contains(f.path)) continue;
        files.append(arena, .{ id, f.path }) catch oom();
    }
    std.mem.sort(Entry, files.items, {}, struct {
        fn lessThan(_: void, a: Entry, b: Entry) bool {
            return std.mem.lessThan(u8, a[1], b[1]);
        }
    }.lessThan);
    return files.items;
}

/// References to `name` from tags, found through the trigram index (`pb query refs NAME`).
pub fn tagReferences(h: Handle, arena: Allocator, name: []const u8, limit: usize, overlay: *const Overlay) ![]Hit {
    const s = h.shared;
    const generation = h.generation();
    var hits: std.ArrayList(Hit) = .empty;
    const found = try searchNames(h, arena, name, .exact, true, 1);
    if (found.len > 0) {
        const name_id = found[0].id;
        var candidates = try s.text.candidates(s.gpa, &trigram.Query.literal(arena, name));
        defer candidates.deinit(s.gpa);
        const rd = try Reading.get(h);
        defer rd.release();
        for (try candidatePaths(&rd.r, arena, &candidates, overlay)) |entry| {
            if (hits.items.len >= limit) break;
            for (try rd.r.refsOfFile(arena, entry[0])) |e| {
                if (e.name_id != name_id) continue;
                hits.append(arena, .{
                    .path = entry[1],
                    .span = .{ .line = e.line, .col = e.col, .end_line = e.line, .end_col = e.col + @as(u32, @intCast(name.len)) },
                    .name = name,
                    .kind = e.kind,
                    .source = .tags,
                    .generation = generation,
                }) catch oom();
            }
        }
    }
    for (overlay.keys(), overlay.values()) |rel, file| {
        for (file.dataFor(s, rel).tags.refs) |tag| {
            if (tag.role != .reference or !std.mem.eql(u8, tag.name, name)) continue;
            hits.append(arena, tagHit(arena, rel, tag, generation)) catch oom();
        }
    }
    std.mem.sort(Hit, hits.items, {}, byPosition);
    return hits.items[0..@min(hits.items.len, limit)];
}

/// Stored LSP edges of `kind` for the symbol defined at `rel:line:col` (references and
/// implementations).
pub fn edgesFromDef(h: Handle, arena: Allocator, rel: []const u8, line: u32, col: u32, kind: store.EdgeKind, overlay: *const Overlay) ![]Hit {
    const rd = try Reading.get(h);
    defer rd.release();
    const edges = try rd.r.edgesForDef(arena, rel, line, col, kind);
    return edgeHits(&rd.r, arena, edges, false, overlay, h.generation());
}

/// Stored LSP edges of `kind` from a use at `rel:line:col` (definitions, type definitions).
pub fn edgesFromSite(h: Handle, arena: Allocator, rel: []const u8, line: u32, col: u32, kind: store.EdgeKind, overlay: *const Overlay) ![]Hit {
    const rd = try Reading.get(h);
    defer rd.release();
    const edges = try rd.r.edgesAtSite(arena, rel, line, col, kind);
    return edgeHits(&rd.r, arena, edges, true, overlay, h.generation());
}

fn edgeHits(r: *const store.Reader, arena: Allocator, edges: []const store.Edge, to_def: bool, overlay: *const Overlay, generation: u64) []Hit {
    const out = arena.alloc(Hit, edges.len) catch oom();
    for (edges, out) |e, *o| {
        const def_fresh = currentHash(r, arena, e.def.path, overlay) == e.def.hash;
        const site_fresh = currentHash(r, arena, e.site.path, overlay) == e.site.hash;
        const at = if (to_def) e.def else e.site;
        o.* = .{
            .path = at.path,
            .span = at.span,
            .name = e.name,
            .source = .edge,
            .stale = !(def_fresh and site_fresh),
            .generation = generation,
        };
    }
    return out;
}

/// The content hash queries see for `rel` (for stamping edges).
pub fn hashOf(h: Handle, arena: Allocator, rel: []const u8, overlay: *const Overlay) ?u64 {
    if (overlay.get(rel)) |o| return o.hash;
    const rd = Reading.get(h) catch return null;
    defer rd.release();
    return currentHash(&rd.r, arena, rel, overlay);
}

/// Every file the index holds, relative to the root and sorted, in `arena`.
pub fn filePaths(h: Handle, arena: Allocator) ![]const []const u8 {
    const rd = try Reading.get(h);
    defer rd.release();
    return rd.r.filePaths(arena);
}

/// `pattern` with the regex syntax characters escaped (`regex::escape`).
pub fn escape(arena: Allocator, pattern: []const u8) []const u8 {
    return regex.escape(arena, pattern);
}

/// The verifying regex and the trigram query for a grep. The regex is the caller's to free.
pub fn compileGrep(gpa: Allocator, arena: Allocator, q: GrepQuery) !struct { regex.Regex, trigram.Query } {
    const pattern = if (q.regex) q.pattern else escape(arena, q.pattern);
    const opts: syntax.Options = .{ .case_insensitive = q.case_insensitive, .multi_line = true };
    const re = try regex.Regex.compile(gpa, pattern, opts);
    const tq = if (q.regex)
        trigram.regexQuery(arena, try syntax.parse(arena, pattern, opts))
    else
        trigram.Query.literal(arena, q.pattern);
    return .{ re, tq };
}

pub const GrepLine = struct { span: Span, text: []const u8 };

/// The first match on each matching line of `bytes`, up to `max` lines.
pub fn grepBytes(arena: Allocator, re: *const regex.Regex, scratch: *regex.Scratch, bytes: []const u8, max: usize) []GrepLine {
    var out: std.ArrayList(GrepLine) = .empty;
    var line: u32 = 0;
    var line_start: usize = 0;
    var scanned: usize = 0;
    var last_line: u32 = std.math.maxInt(u32);
    var it = re.findIter(scratch, bytes);
    while (it.next()) |m| {
        for (bytes[scanned..m.start], scanned..) |b, i| {
            if (b == '\n') {
                line += 1;
                line_start = i + 1;
            }
        }
        scanned = m.start;
        if (line == last_line) continue;
        last_line = line;
        const line_end = std.mem.indexOfScalarPos(u8, bytes, line_start, '\n') orelse bytes.len;
        const end = @min(m.end, line_end);
        out.append(arena, .{
            .span = .{ .line = line, .col = @intCast(m.start - line_start), .end_line = line, .end_col = @intCast(end - line_start) },
            .text = displayText(arena, bytes[line_start..line_end]),
        }) catch oom();
        if (out.items.len >= max) break;
    }
    return out.items;
}

/// Lines matching `q`, narrowed by the trigram index and verified against the text
/// (`pb query grep`). One hit per line, ordered by path and line.
pub fn grep(h: Handle, arena: Allocator, q: GrepQuery, overlay: *const Overlay) ![]Hit {
    const s = h.shared;
    const generation = h.generation();
    var re, const tq = try compileGrep(s.gpa, arena, q);
    defer re.deinit();
    var scratch: regex.Scratch = .init(s.gpa);
    defer scratch.deinit();
    var candidates = try s.text.candidates(s.gpa, &tq);
    defer candidates.deinit(s.gpa);
    const files = blk: {
        const rd = try Reading.get(h);
        defer rd.release();
        break :blk try candidatePaths(&rd.r, arena, &candidates, overlay);
    };
    var hits: std.ArrayList(Hit) = .empty;
    for (files) |entry| {
        if (hits.items.len >= q.limit) break;
        const abs = std.fs.path.join(s.gpa, &.{ s.root, entry[1] }) catch oom();
        defer s.gpa.free(abs);
        const bytes = Io.Dir.cwd().readFileAlloc(s.io, abs, s.gpa, .unlimited) catch continue;
        defer s.gpa.free(bytes);
        for (grepBytes(arena, &re, &scratch, bytes, q.limit)) |g| {
            hits.append(arena, .{ .path = entry[1], .span = g.span, .text = g.text, .source = .trigram, .generation = generation }) catch oom();
        }
    }
    for (overlay.keys(), overlay.values()) |rel, file| {
        for (grepBytes(arena, &re, &scratch, file.bytes, q.limit)) |g| {
            hits.append(arena, .{ .path = arena.dupe(u8, rel) catch oom(), .span = g.span, .text = g.text, .source = .trigram, .generation = generation }) catch oom();
        }
    }
    std.mem.sort(Hit, hits.items, {}, struct {
        fn lessThan(_: void, a: Hit, b: Hit) bool {
            return switch (std.mem.order(u8, a.path, b.path)) {
                .lt => true,
                .gt => false,
                .eq => a.span.line < b.span.line,
            };
        }
    }.lessThan);
    return hits.items[0..@min(hits.items.len, q.limit)];
}

fn importRow(arena: Allocator, rel: []const u8, imp: extract.ImportKey) store.ImportRow {
    return .{
        .file_id = 0,
        .path = arena.dupe(u8, rel) catch oom(),
        .module = arena.dupe(u8, imp.module) catch oom(),
        .key = arena.dupe(u8, imp.key) catch oom(),
        .target = if (imp.stem) |st| arena.dupe(u8, st) catch oom() else null,
        .line = imp.line,
    };
}

fn contains(xs: []const []const u8, x: []const u8) bool {
    for (xs) |y| if (std.mem.eql(u8, x, y)) return true;
    return false;
}

/// Files `rel` imports, or files importing `rel`.
pub fn deps(h: Handle, arena: Allocator, rel: []const u8, direction: DepDirection, overlay: *const Overlay) ![]Dep {
    const generation = h.generation();
    const rd = try Reading.get(h);
    defer rd.release();
    const r = &rd.r;
    var out: std.ArrayList(Dep) = .empty;
    switch (direction) {
        .imports => {
            const rows: []const store.ImportRow = if (overlay.get(rel)) |file| rows: {
                const imports = file.dataFor(h.shared, rel).imports;
                const rows = arena.alloc(store.ImportRow, imports.len) catch oom();
                for (imports, rows) |imp, *row| row.* = importRow(arena, rel, imp);
                break :rows rows;
            } else try r.importsOf(arena, rel);
            for (rows) |row| out.append(arena, .{ .to = try resolveImport(r, arena, row), .from = row.path, .line = row.line, .module = row.module, .generation = generation }) catch oom();
        },
        .importers => {
            const dotted = extract.dottedPath(arena, rel);
            var parts: std.ArrayList([]const u8) = .empty;
            var it = std.mem.splitScalar(u8, dotted, '.');
            while (it.next()) |p| parts.append(arena, p) catch oom();
            const keys = arena.alloc([]const u8, parts.items.len) catch oom();
            for (keys, 0..) |*k, i| k.* = std.mem.join(arena, ".", parts.items[i..]) catch oom();
            const stem = extract.moduleStem(rel);
            var rows: std.ArrayList(store.ImportRow) = .empty;
            rows.appendSlice(arena, try r.importers(arena, keys, stem)) catch oom();
            // A JS/TS import of `./dir` names `dir/index.*`; `resolveImport` decides which.
            if (std.mem.endsWith(u8, stem, "/index"))
                rows.appendSlice(arena, try r.importers(arena, &.{}, stem[0 .. stem.len - "/index".len])) catch oom();
            for (rows.items) |row| {
                if (overlay.contains(row.path)) continue;
                const to = try resolveImport(r, arena, row);
                if (contains(to, rel)) out.append(arena, .{ .from = row.path, .line = row.line, .module = row.module, .to = to, .generation = generation }) catch oom();
            }
            for (overlay.keys(), overlay.values()) |orel, file| {
                for (file.dataFor(h.shared, orel).imports) |imp| {
                    const row = importRow(arena, orel, imp);
                    const to = try resolveImport(r, arena, row);
                    if (contains(to, rel)) out.append(arena, .{ .from = row.path, .line = row.line, .module = row.module, .to = to, .generation = generation }) catch oom();
                }
            }
            std.mem.sort(Dep, out.items, {}, struct {
                fn lessThan(_: void, a: Dep, b: Dep) bool {
                    return switch (std.mem.order(u8, a.from, b.from)) {
                        .lt => true,
                        .gt => false,
                        .eq => a.line < b.line,
                    };
                }
            }.lessThan);
        },
    }
    return out.items;
}

fn sortPaths(xs: [][]const u8) void {
    std.mem.sort([]const u8, xs, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
}

/// Files other than `importer` whose module stem is `stem`.
fn appendWithStem(r: *const store.Reader, arena: Allocator, found: *std.ArrayList([]const u8), stem: []const u8, importer: []const u8) !void {
    const last = stem[if (std.mem.lastIndexOfScalar(u8, stem, '/')) |i| i + 1 else 0..];
    for (try r.filesWithModule(arena, last)) |p| {
        if (std.mem.eql(u8, extract.moduleStem(p), stem) and !std.mem.eql(u8, p, importer)) found.append(arena, p) catch oom();
    }
}

/// Files an import resolves to: for a relative import, the files whose module stem is the one
/// recorded (or, from JS/TS, that stem's `index` file when there is none); else files whose
/// dotted path ends with the longest prefix of its key that names a file.
fn resolveImport(r: *const store.Reader, arena: Allocator, row: store.ImportRow) ![]const []const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    if (row.target) |stem| {
        try appendWithStem(r, arena, &found, stem, row.path);
        if (found.items.len == 0) if (extract.indexStem(arena, row.path, stem)) |index_stem|
            try appendWithStem(r, arena, &found, index_stem, row.path);
        sortPaths(found.items);
        return found.items;
    }
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, row.key, '.');
    while (it.next()) |p| if (p.len > 0) parts.append(arena, p) catch oom();
    var len = parts.items.len;
    while (len >= 1) : (len -= 1) {
        const want = parts.items[0..len];
        for (try r.filesWithModule(arena, want[len - 1])) |p| {
            if (std.mem.eql(u8, p, row.path)) continue;
            var have: std.ArrayList([]const u8) = .empty;
            var hit = std.mem.splitScalar(u8, extract.dottedPath(arena, p), '.');
            while (hit.next()) |x| have.append(arena, x) catch oom();
            if (have.items.len < want.len) continue;
            const tail = have.items[have.items.len - want.len ..];
            const same = for (tail, want) |a, b| {
                if (!std.mem.eql(u8, a, b)) break false;
            } else true;
            if (same) found.append(arena, p) catch oom();
        }
        if (found.items.len > 0) {
            sortPaths(found.items);
            return found.items;
        }
    }
    return &.{};
}

/// Fills each hit's `text` with its line, from the overlay or the file on disk.
pub fn fillText(h: Handle, arena: Allocator, hits: []Hit, overlay: *const Overlay) void {
    const s = h.shared;
    var cache: std.StringHashMapUnmanaged(?[]const u8) = .empty;
    for (hits) |*hit| {
        if (hit.text.len > 0) continue;
        const slot = cache.getOrPut(arena, hit.path) catch oom();
        if (!slot.found_existing) {
            slot.value_ptr.* = if (overlay.get(hit.path)) |o| o.bytes else blk: {
                const abs = std.fs.path.join(arena, &.{ s.root, hit.path }) catch oom();
                break :blk Io.Dir.cwd().readFileAlloc(s.io, abs, arena, .unlimited) catch null;
            };
        }
        if (slot.value_ptr.*) |bytes| hit.text = lineText(arena, bytes, hit.span.line);
    }
}

fn defHit(d: store.DefRow, generation: u64) Hit {
    return .{ .path = d.path, .span = d.span, .name = d.name, .kind = d.kind, .source = .tags, .generation = generation };
}

/// A hit for an overlay's tag, copied out of the overlay's data.
fn tagHit(arena: Allocator, rel: []const u8, tag: lang.Tag, generation: u64) Hit {
    return .{
        .path = arena.dupe(u8, rel) catch oom(),
        .span = tag.span,
        .name = arena.dupe(u8, tag.name) catch oom(),
        .kind = tag.kind,
        .source = .tags,
        .generation = generation,
    };
}

fn matchName(name: []const u8, query: []const u8, q_lower: []const u8, mode: MatchMode, case_sensitive: bool) ?i64 {
    const len_penalty = @max(@as(i64, @intCast(name.len)) - @as(i64, @intCast(query.len)), 0);
    return switch (mode) {
        .exact => if (if (case_sensitive) std.mem.eql(u8, name, query) else std.ascii.eqlIgnoreCase(name, query)) 1000 - len_penalty else null,
        .prefix => if (if (case_sensitive) std.mem.startsWith(u8, name, query) else std.ascii.startsWithIgnoreCase(name, query)) 1000 - len_penalty else null,
        .fuzzy => names_mod.fuzzyScore(name, q_lower),
    };
}

/// The stored index as sorted lines without ids, plus a check that the trigram store holds
/// exactly the indexed files (for tests).
pub fn dump(h: Handle, arena: Allocator) ![]const []const u8 {
    const s = h.shared;
    var live = s.text.liveFiles(s.gpa);
    defer live.deinit(s.gpa);
    const rd = try Reading.get(h);
    defer rd.release();
    var lines: std.ArrayList([]const u8) = .empty;
    lines.appendSlice(arena, try rd.r.dump(arena)) catch oom();
    const ids = try rd.r.fileIds(arena);
    std.mem.sortUnstable(u32, ids, {}, std.sort.asc(u32));
    if (!std.mem.eql(u32, ids, live.ids.items)) {
        lines.append(arena, std.fmt.allocPrint(arena, "trigram files differ: index {any} trigram {any}", .{ ids, live.ids.items }) catch oom()) catch oom();
    }
    return lines.items;
}

const t = std.testing;

test "grep reports each line once" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var re = try regex.Regex.compile(t.allocator, "ab", .{});
    defer re.deinit();
    var scratch: regex.Scratch = .init(t.allocator);
    defer scratch.deinit();
    const got = grepBytes(arena, &re, &scratch, "xx ab ab\nno\r\n ab\r\n", 10);
    try t.expectEqual(2, got.len);
    try t.expectEqual(Span{ .line = 0, .col = 3, .end_line = 0, .end_col = 5 }, got[0].span);
    try t.expectEqualStrings("xx ab ab", got[0].text);
    try t.expectEqual(Span{ .line = 2, .col = 1, .end_line = 2, .end_col = 3 }, got[1].span);
    try t.expectEqualStrings(" ab", got[1].text);
}

test "a line cut inside a character drops its remains" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const xs = arena.alloc(u8, 511) catch oom();
    @memset(xs, 'x');
    const line = std.mem.concat(arena, u8, &.{ xs, "é tail" }) catch oom();
    // The cut at 512 falls after the first byte of `é`.
    try t.expectEqualStrings(xs, displayText(arena, line));
    try t.expectEqualStrings("a\u{FFFD}b", displayText(arena, "a\xffb\r"));
    try t.expectEqualStrings("two", lineText(arena, "one\r\ntwo\r\n", 1));
    try t.expectEqualStrings("", lineText(arena, "one", 5));
}

test "merge prefers trusted sources" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const hit = struct {
        fn f(source: Source, stale: bool, line: u32) Hit {
            return .{ .path = "a.rs", .span = .{ .line = line, .end_line = line, .end_col = 1 }, .source = source, .stale = stale, .generation = 0 };
        }
    }.f;
    const merged = merge(arena_state.allocator(), &.{
        &.{ hit(.tags, false, 1), hit(.tags, false, 2) },
        &.{ hit(.edge, true, 1), hit(.edge, false, 3) },
        &.{hit(.lsp, false, 3)},
    });
    try t.expectEqual(3, merged.len);
    try t.expect(merged[0].source == .lsp and merged[0].span.line == 3);
    try t.expect(merged[1].source == .edge and merged[1].span.line == 1);
    try t.expect(merged[2].source == .tags and merged[2].span.line == 2);
}

test "literal patterns are escaped as regex::escape does" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    try t.expectEqualStrings("fn area_of\\(\\) \\-> \\{\\}", escape(arena_state.allocator(), "fn area_of() -> {}"));
}
