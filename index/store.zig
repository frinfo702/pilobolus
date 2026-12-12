//! Symbols, references, imports, file metadata and LSP edges in SQLite (WAL). Port of
//! `crates/editor_index/src/store.rs`, with the same schema and statements.
//!
//! Paths are stored relative to the workspace root with `/` separators. A file's row is
//! replaced (with a fresh id) whenever its content changes, so a file id names one version of
//! a file, and the trigram store can key postings on it.
//!
//! References are packed per file into one blob: there are several times more of them than
//! definitions, and they are looked up by name only after the trigram index has narrowed the
//! files down, so a row each (and an index) would cost far more disk than it saves time.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const chars = @import("../unicode/chars.zig");
const sqlite = @import("sqlite.zig");
const lang = @import("lang.zig");
const SymbolKind = lang.SymbolKind;
const Span = lang.Span;
pub const Tier = @import("extract.zig").Tier;

const log = std.log.scoped(.index);

/// Bumped whenever the schema changes; a mismatch rebuilds the index from scratch.
pub const schema_version: i64 = 1;

pub const Error = sqlite.Error;

fn tierCode(tier: Tier) i64 {
    return switch (tier) {
        .full => 0,
        .trigram_only => 1,
    };
}

fn tierFromCode(code: i64) Tier {
    return if (code == 1) .trigram_only else .full;
}

/// A file as the index last saw it.
pub const FileState = struct {
    id: u32,
    path: []const u8,
    mtime_ns: i64,
    size: u64,
    hash: u64,
    tier: Tier,
    lang: ?[]const u8,
};

/// A definition row.
pub const DefRow = struct {
    file_id: u32,
    path: []const u8,
    name: []const u8,
    kind: SymbolKind,
    span: Span,
};

/// One reference decoded from a file's reference blob.
pub const RefEntry = struct {
    name_id: u32,
    kind: SymbolKind,
    line: u32,
    col: u32,
};

/// An import recorded for a file.
pub const ImportRow = struct {
    file_id: u32,
    path: []const u8,
    module: []const u8,
    key: []const u8,
    target: ?[]const u8,
    line: u32,
};

/// What an LSP edge connects. The order is the stored code.
pub const EdgeKind = enum(u8) {
    definition,
    reference,
    type_definition,
    implementation,

    fn code(k: EdgeKind) i64 {
        return @backingInt(k);
    }

    fn fromCode(c: i64) EdgeKind {
        return switch (c) {
            1 => .reference,
            2 => .type_definition,
            3 => .implementation,
            else => .definition,
        };
    }
};

/// A position in a file of known content.
pub const Site = struct {
    path: []const u8,
    span: Span,
    /// Content hash of the file when the LSP resolved the edge.
    hash: u64,
};

/// An LSP-resolved edge between the symbol defined at `def` and a `site` that uses it (or,
/// for `.definition`, the site the request was made from). See `store.rs` for why a symbol
/// is its definition's location, name and file hash.
pub const Edge = struct {
    kind: EdgeKind,
    name: []const u8,
    def: Site,
    site: Site,
};

/// The SCIP-compatible symbol string for `name` defined in `path`.
pub fn scipSymbol(gpa: Allocator, path: []const u8, name: []const u8) []u8 {
    var s: std.ArrayList(u8) = .empty;
    s.appendSlice(gpa, "pilobolus . . . ") catch oom();
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| {
        pushScipName(gpa, &s, part);
        s.append(gpa, '/') catch oom();
    }
    pushScipName(gpa, &s, name);
    s.append(gpa, '.') catch oom();
    return s.toOwnedSlice(gpa) catch oom();
}

fn pushScipName(gpa: Allocator, out: *std.ArrayList(u8), name: []const u8) void {
    // Names come from file contents, which need not be UTF-8: anything undecodable is quoted.
    const simple = name.len > 0 and simple: {
        const view = std.unicode.Utf8View.init(name) catch break :simple false;
        var it = view.iterator();
        while (it.nextCodepoint()) |c| {
            if (!chars.isAlphanumeric(c) and c != '_' and c != '+' and c != '-' and c != '$') break :simple false;
        }
        break :simple true;
    };
    if (simple) return out.appendSlice(gpa, name) catch oom();
    out.append(gpa, '`') catch oom();
    for (name) |b| {
        if (b == '`') out.append(gpa, '`') catch oom();
        out.append(gpa, b) catch oom();
    }
    out.append(gpa, '`') catch oom();
}

/// One file's worth of writes.
pub const FileWrite = struct {
    path: []const u8,
    mtime_ns: i64 = 0,
    size: u64 = 0,
    hash: u64 = 0,
    tier: ?Tier = null,
    lang: ?[]const u8 = null,
    module: ?[]const u8 = null,
    defs: []const Def = &.{},
    refs: []const RefEntry = &.{},
    imports: []const Import = &.{},

    pub const Def = struct { name_id: u32, kind: SymbolKind, span: Span };
    /// The module as written, its lookup key, and the file it resolved to.
    pub const Import = struct { module: []const u8, key: []const u8, target: ?[]const u8, line: u32 };
};

/// One batch of changes, committed in one transaction.
pub const WriteBatch = struct {
    /// New names to intern, with the ids already assigned to them.
    names: []const Name = &.{},
    /// Files whose content changed or that are new; any old version is removed.
    upserts: []const FileWrite = &.{},
    /// Files whose content is unchanged but whose mtime moved.
    touches: []const Touch = &.{},
    removes: []const []const u8 = &.{},

    pub const Name = struct { id: u32, name: []const u8 };
    pub const Touch = struct { path: []const u8, mtime_ns: i64 };
};

/// What a commit did, for the trigram store and the caller's path map.
pub const CommitOutcome = struct {
    generation: u64 = 0,
    /// `(path, new file id)` per upsert, in order.
    inserted: []const Inserted = &.{},
    /// Ids of file versions that are gone.
    removed: []const u32 = &.{},

    pub const Inserted = struct { path: []const u8, id: u32 };
};

/// A query whose fresh answer replaces the edges recorded for it: those from `site` for
/// definition-like kinds, those to the definition at `site` for reference-like ones.
pub const Replace = struct { kind: EdgeKind, site: Site };

pub const StoreStats = struct { files: u64 = 0, defs: u64 = 0, edges: u64 = 0 };

const schema =
    \\CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value INTEGER NOT NULL) WITHOUT ROWID;
    \\CREATE TABLE IF NOT EXISTS files(
    \\    id INTEGER PRIMARY KEY AUTOINCREMENT,
    \\    path TEXT NOT NULL UNIQUE,
    \\    mtime_ns INTEGER NOT NULL,
    \\    size INTEGER NOT NULL,
    \\    hash INTEGER NOT NULL,
    \\    tier INTEGER NOT NULL,
    \\    lang TEXT,
    \\    module TEXT
    \\);
    \\CREATE INDEX IF NOT EXISTS files_module ON files(module);
    \\CREATE TABLE IF NOT EXISTS names(id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE);
    \\CREATE INDEX IF NOT EXISTS names_nocase ON names(name COLLATE NOCASE);
    \\CREATE TABLE IF NOT EXISTS defs(
    \\    file_id INTEGER NOT NULL,
    \\    name_id INTEGER NOT NULL,
    \\    kind INTEGER NOT NULL,
    \\    line INTEGER NOT NULL,
    \\    col INTEGER NOT NULL,
    \\    end_line INTEGER NOT NULL,
    \\    end_col INTEGER NOT NULL
    \\);
    \\CREATE INDEX IF NOT EXISTS defs_name ON defs(name_id);
    \\CREATE INDEX IF NOT EXISTS defs_file ON defs(file_id);
    \\CREATE TABLE IF NOT EXISTS refs(file_id INTEGER PRIMARY KEY, data BLOB NOT NULL);
    \\CREATE TABLE IF NOT EXISTS imports(
    \\    file_id INTEGER NOT NULL,
    \\    module TEXT NOT NULL,
    \\    key TEXT NOT NULL,
    \\    target TEXT,
    \\    line INTEGER NOT NULL
    \\);
    \\CREATE INDEX IF NOT EXISTS imports_file ON imports(file_id);
    \\CREATE INDEX IF NOT EXISTS imports_key ON imports(key);
    \\CREATE INDEX IF NOT EXISTS imports_target ON imports(target);
    \\CREATE TABLE IF NOT EXISTS edges(
    \\    kind INTEGER NOT NULL,
    \\    symbol TEXT NOT NULL,
    \\    name TEXT NOT NULL,
    \\    def_path TEXT NOT NULL, def_line INTEGER NOT NULL, def_col INTEGER NOT NULL,
    \\    def_end_line INTEGER NOT NULL, def_end_col INTEGER NOT NULL, def_hash INTEGER NOT NULL,
    \\    site_path TEXT NOT NULL, site_line INTEGER NOT NULL, site_col INTEGER NOT NULL,
    \\    site_end_line INTEGER NOT NULL, site_end_col INTEGER NOT NULL, site_hash INTEGER NOT NULL,
    \\    UNIQUE(kind, def_path, def_line, def_col, site_path, site_line, site_col)
    \\);
    \\CREATE INDEX IF NOT EXISTS edges_def ON edges(def_path, def_line, def_col, kind);
    \\CREATE INDEX IF NOT EXISTS edges_site ON edges(site_path, site_line, kind);
;

const file_cols = "id, path, mtime_ns, size, hash, tier, lang";
const edge_cols = "kind, name, def_path, def_line, def_col, def_end_line, def_end_col, def_hash, " ++
    "site_path, site_line, site_col, site_end_line, site_end_col, site_hash";

fn configure(conn: sqlite.Conn) Error!void {
    try conn.exec(
        \\PRAGMA journal_mode=WAL;
        \\PRAGMA synchronous=NORMAL;
        \\PRAGMA temp_store=MEMORY;
        \\PRAGMA mmap_size=268435456;
        \\PRAGMA cache_size=-16000;
        \\PRAGMA busy_timeout=5000;
    );
}

fn hashToSql(h: u64) i64 {
    return @bitCast(h);
}

fn hashFromSql(h: i64) u64 {
    return @bitCast(h);
}

fn u32Of(v: i64) u32 {
    return @truncate(@as(u64, @bitCast(v)));
}

/// One integer from `sql`; null when there is no row.
fn queryInt(conn: sqlite.Conn, sql: []const u8, args: []const sqlite.Value) Error!?i64 {
    const st = try conn.prepare(sql);
    defer st.deinit();
    try st.bind(args);
    return if (try st.step()) st.int(0) else null;
}

/// Opens the database file at `path` for writing, creating it (mode 0600) if needed. Null
/// when the file is not a database or holds another schema version: the caller deletes it
/// and starts over.
pub fn openWriter(io: Io, path: []const u8) (Error || Io.File.OpenError)!?Store {
    if (Io.Dir.cwd().createFile(io, path, .{ .exclusive = true, .permissions = .fromMode(0o600) })) |f| {
        f.close(io);
    } else |e| switch (e) {
        error.PathAlreadyExists => {},
        else => return e,
    }
    const conn = sqlite.Conn.open(path, sqlite.OPEN_READWRITE | sqlite.OPEN_CREATE | sqlite.OPEN_URI | sqlite.OPEN_NOMUTEX) catch {
        log.warn("index database {s} does not open; rebuilding", .{path});
        return null;
    };
    errdefer conn.close();
    // Only the header here: opening must not read the whole database (see `quickCheck`).
    const healthy = if (configure(conn)) |_| (queryInt(conn, "PRAGMA schema_version", &.{}) catch null) != null else |_| false;
    if (!healthy) {
        log.warn("index database {s} failed its check; rebuilding", .{path});
        conn.close();
        return null;
    }
    const version = if (conn.exec(schema)) |_|
        queryInt(conn, "SELECT value FROM meta WHERE key='schema_version'", &.{})
    else |e|
        e;
    if (version) |v| {
        if (v) |found| {
            if (found != schema_version) {
                log.info("index schema {d} != {d}; rebuilding", .{ found, schema_version });
                conn.close();
                return null;
            }
        } else {
            const st = try conn.prepare("INSERT INTO meta(key, value) VALUES('schema_version', ?1), ('generation', 0)");
            defer st.deinit();
            try st.run(&.{.{ .int = schema_version }});
        }
    } else |_| {
        log.warn("index database {s} is damaged; rebuilding", .{path});
        conn.close();
        return null;
    }
    return .{ .conn = conn };
}

/// Opens a reader on an existing database. `read_only` also refuses writes at the SQLite
/// level (for `pb query` without a server).
pub fn openReader(path: []const u8, read_only: bool) (Error || error{SchemaMismatch})!Reader {
    const flags = @as(c_int, if (read_only) sqlite.OPEN_READONLY else sqlite.OPEN_READWRITE) | sqlite.OPEN_NOMUTEX;
    const conn = try sqlite.Conn.open(path, flags);
    errdefer conn.close();
    try conn.exec("PRAGMA mmap_size=268435456; PRAGMA cache_size=-8000; PRAGMA busy_timeout=5000;");
    const version = try queryInt(conn, "SELECT value FROM meta WHERE key='schema_version'", &.{}) orelse return error.SchemaMismatch;
    if (version != schema_version) return error.SchemaMismatch;
    return .{ .conn = conn };
}

/// Appends a LEB128 varint.
fn putVarint(gpa: Allocator, out: *std.ArrayList(u8), value: u64) void {
    var v = value;
    while (v >= 0x80) : (v >>= 7) out.append(gpa, @as(u8, @truncate(v)) | 0x80) catch oom();
    out.append(gpa, @truncate(v)) catch oom();
}

fn getVarint(data: []const u8, pos: *usize) ?u64 {
    var v: u64 = 0;
    var shift: u7 = 0;
    while (true) {
        if (pos.* >= data.len) return null;
        const b = data[pos.*];
        pos.* += 1;
        v |= @as(u64, b & 0x7F) << @intCast(shift);
        if (b < 0x80) return v;
        shift += 7;
        if (shift > 63) return null;
    }
}

/// Packs references (sorted by position) into the blob format.
pub fn encodeRefs(gpa: Allocator, refs: []const RefEntry) []u8 {
    var out: std.ArrayList(u8) = .empty;
    putVarint(gpa, &out, refs.len);
    var prev_line: u32 = 0;
    for (refs) |r| {
        putVarint(gpa, &out, r.name_id);
        putVarint(gpa, &out, r.line -| prev_line);
        putVarint(gpa, &out, r.col);
        out.append(gpa, @backingInt(r.kind)) catch oom();
        prev_line = r.line;
    }
    return out.toOwnedSlice(gpa) catch oom();
}

pub fn decodeRefs(gpa: Allocator, data: []const u8) []RefEntry {
    var pos: usize = 0;
    const n = getVarint(data, &pos) orelse return &.{};
    var out: std.ArrayList(RefEntry) = .empty;
    var line: u32 = 0;
    var i: u64 = 0;
    while (i < n) : (i += 1) {
        const name_id = getVarint(data, &pos) orelse break;
        const dl = getVarint(data, &pos) orelse break;
        const col = getVarint(data, &pos) orelse break;
        if (pos >= data.len) break;
        const kind = data[pos];
        pos += 1;
        line +%= @truncate(dl);
        out.append(gpa, .{ .name_id = @truncate(name_id), .kind = .fromCode(kind), .line = line, .col = @truncate(col) }) catch oom();
    }
    return out.toOwnedSlice(gpa) catch oom();
}

fn readFile(st: sqlite.Stmt, gpa: Allocator) FileState {
    return .{
        .id = u32Of(st.int(0)),
        .path = st.textAlloc(gpa, 1),
        .mtime_ns = st.int(2),
        .size = @bitCast(st.int(3)),
        .hash = hashFromSql(st.int(4)),
        .tier = tierFromCode(st.int(5)),
        .lang = st.optTextAlloc(gpa, 6),
    };
}

fn readSpan(st: sqlite.Stmt, base: c_int) Span {
    return .{
        .line = u32Of(st.int(base)),
        .col = u32Of(st.int(base + 1)),
        .end_line = u32Of(st.int(base + 2)),
        .end_col = u32Of(st.int(base + 3)),
    };
}

fn readDef(st: sqlite.Stmt, gpa: Allocator) DefRow {
    return .{
        .file_id = u32Of(st.int(0)),
        .path = st.textAlloc(gpa, 1),
        .name = st.textAlloc(gpa, 2),
        .kind = .fromCode(st.int(3)),
        .span = readSpan(st, 4),
    };
}

fn readEdge(st: sqlite.Stmt, gpa: Allocator) Edge {
    return .{
        .kind = .fromCode(st.int(0)),
        .name = st.textAlloc(gpa, 1),
        .def = .{ .path = st.textAlloc(gpa, 2), .span = readSpan(st, 3), .hash = hashFromSql(st.int(7)) },
        .site = .{ .path = st.textAlloc(gpa, 8), .span = readSpan(st, 9), .hash = hashFromSql(st.int(13)) },
    };
}

fn readImport(st: sqlite.Stmt, gpa: Allocator) ImportRow {
    return .{
        .file_id = u32Of(st.int(0)),
        .path = st.textAlloc(gpa, 1),
        .module = st.textAlloc(gpa, 2),
        .key = st.textAlloc(gpa, 3),
        .target = st.optTextAlloc(gpa, 4),
        .line = u32Of(st.int(5)),
    };
}

/// Every row of `sql` with `args`, read by `read` into `gpa`.
fn collect(comptime T: type, conn: sqlite.Conn, gpa: Allocator, sql: []const u8, args: []const sqlite.Value, comptime read: fn (sqlite.Stmt, Allocator) T) Error![]T {
    const st = try conn.prepare(sql);
    defer st.deinit();
    try st.bind(args);
    var out: std.ArrayList(T) = .empty;
    while (try st.step()) out.append(gpa, read(st, gpa)) catch oom();
    return out.toOwnedSlice(gpa) catch oom();
}

fn generationOf(conn: sqlite.Conn) Error!u64 {
    return @bitCast(try queryInt(conn, "SELECT value FROM meta WHERE key='generation'", &.{}) orelse 0);
}

/// The write side of the symbol store.
pub const Store = struct {
    conn: sqlite.Conn,

    pub fn deinit(s: *Store) void {
        s.conn.close();
    }

    /// SQLite's `quick_check`: reads every page, so it runs off the open path.
    pub fn quickCheck(s: *const Store) bool {
        const st = s.conn.prepare("PRAGMA quick_check(1)") catch return false;
        defer st.deinit();
        return (st.step() catch false) and std.mem.eql(u8, st.text(0), "ok");
    }

    pub fn generation(s: *const Store) Error!u64 {
        return generationOf(s.conn);
    }

    /// Every file, in no particular order, allocated in `gpa`.
    pub fn fileStates(s: *const Store, gpa: Allocator) Error![]FileState {
        return collect(FileState, s.conn, gpa, "SELECT " ++ file_cols ++ " FROM files", &.{}, readFile);
    }

    /// Calls `f(ctx, id, name)` for every name, in no particular order.
    pub fn forEachName(s: *const Store, ctx: anytype, comptime f: fn (@TypeOf(ctx), u32, []const u8) void) Error!void {
        return eachName(s.conn, ctx, f);
    }

    fn bumpGeneration(s: *Store) Error!u64 {
        const st = try s.conn.prepare("UPDATE meta SET value = value + 1 WHERE key='generation'");
        defer st.deinit();
        try st.run(&.{});
        return generationOf(s.conn);
    }

    fn inTransaction(s: *Store, comptime body: anytype, args: anytype) Error!@typeInfo(@typeInfo(@TypeOf(body)).@"fn".return_type.?).error_union.payload {
        try s.conn.exec("BEGIN");
        const result = @call(.auto, body, args) catch |e| {
            s.conn.exec("ROLLBACK") catch {};
            return e;
        };
        s.conn.exec("COMMIT") catch |e| {
            s.conn.exec("ROLLBACK") catch {};
            return e;
        };
        return result;
    }

    /// Applies `batch` in one transaction; the outcome is allocated in `gpa`.
    pub fn commit(s: *Store, gpa: Allocator, batch: *const WriteBatch) Error!CommitOutcome {
        return s.inTransaction(commitInner, .{ s, gpa, batch });
    }

    const Statements = struct {
        find: sqlite.Stmt,
        del_file: sqlite.Stmt,
        del_defs: sqlite.Stmt,
        del_refs: sqlite.Stmt,
        del_imports: sqlite.Stmt,

        fn remove(st: *const Statements, path: []const u8, removed: *std.ArrayList(u32), gpa: Allocator) Error!void {
            try st.find.bind(&.{.{ .text = path }});
            if (!try st.find.step()) return;
            const id = st.find.int(0);
            st.find.reset();
            for ([_]sqlite.Stmt{ st.del_file, st.del_defs, st.del_refs, st.del_imports }) |d| try d.run(&.{.{ .int = id }});
            removed.append(gpa, u32Of(id)) catch oom();
        }
    };

    fn commitInner(s: *Store, gpa: Allocator, batch: *const WriteBatch) Error!CommitOutcome {
        const c = s.conn;
        const ins_name = try c.prepare("INSERT OR IGNORE INTO names(id, name) VALUES(?1, ?2)");
        defer ins_name.deinit();
        for (batch.names) |n| try ins_name.run(&.{ .{ .int = n.id }, .{ .text = n.name } });

        const st: Statements = .{
            .find = try c.prepare("SELECT id FROM files WHERE path = ?1"),
            .del_file = try c.prepare("DELETE FROM files WHERE id = ?1"),
            .del_defs = try c.prepare("DELETE FROM defs WHERE file_id = ?1"),
            .del_refs = try c.prepare("DELETE FROM refs WHERE file_id = ?1"),
            .del_imports = try c.prepare("DELETE FROM imports WHERE file_id = ?1"),
        };
        defer for ([_]sqlite.Stmt{ st.find, st.del_file, st.del_defs, st.del_refs, st.del_imports }) |x| x.deinit();
        var removed: std.ArrayList(u32) = .empty;
        var inserted: std.ArrayList(CommitOutcome.Inserted) = .empty;
        for (batch.removes) |path| try st.remove(path, &removed, gpa);

        const ins_file = try c.prepare("INSERT INTO files(path, mtime_ns, size, hash, tier, lang, module) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7)");
        defer ins_file.deinit();
        const ins_def = try c.prepare("INSERT INTO defs(file_id, name_id, kind, line, col, end_line, end_col) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7)");
        defer ins_def.deinit();
        const ins_refs = try c.prepare("INSERT INTO refs(file_id, data) VALUES(?1, ?2)");
        defer ins_refs.deinit();
        const ins_import = try c.prepare("INSERT INTO imports(file_id, module, key, target, line) VALUES(?1, ?2, ?3, ?4, ?5)");
        defer ins_import.deinit();
        for (batch.upserts) |w| {
            try st.remove(w.path, &removed, gpa);
            const tier = w.tier orelse continue;
            try ins_file.run(&.{
                .{ .text = w.path },
                .{ .int = w.mtime_ns },
                .{ .int = @bitCast(w.size) },
                .{ .int = hashToSql(w.hash) },
                .{ .int = tierCode(tier) },
                .optText(w.lang),
                .optText(w.module),
            });
            const id = c.lastInsertRowid();
            for (w.defs) |d| try ins_def.run(&.{
                .{ .int = id },             .{ .int = d.name_id },  .{ .int = @backingInt(d.kind) },
                .{ .int = d.span.line },    .{ .int = d.span.col }, .{ .int = d.span.end_line },
                .{ .int = d.span.end_col },
            });
            if (w.refs.len > 0) {
                const blob = encodeRefs(gpa, w.refs);
                defer gpa.free(blob);
                try ins_refs.run(&.{ .{ .int = id }, .{ .blob = blob } });
            }
            for (w.imports) |imp| try ins_import.run(&.{
                .{ .int = id },       .{ .text = imp.module }, .{ .text = imp.key },
                .optText(imp.target), .{ .int = imp.line },
            });
            inserted.append(gpa, .{ .path = gpa.dupe(u8, w.path) catch oom(), .id = u32Of(id) }) catch oom();
        }
        const touch = try c.prepare("UPDATE files SET mtime_ns = ?2 WHERE path = ?1");
        defer touch.deinit();
        for (batch.touches) |tc| try touch.run(&.{ .{ .text = tc.path }, .{ .int = tc.mtime_ns } });

        return .{
            .generation = try s.bumpGeneration(),
            .inserted = inserted.toOwnedSlice(gpa) catch oom(),
            .removed = removed.toOwnedSlice(gpa) catch oom(),
        };
    }

    /// Records `edges`; a fresh answer for a query (`replace_from`) replaces the previous one.
    pub fn writeEdges(s: *Store, gpa: Allocator, edges: []const Edge, replace_from: []const Replace) Error!void {
        _ = try s.inTransaction(writeEdgesInner, .{ s, gpa, edges, replace_from });
    }

    fn writeEdgesInner(s: *Store, gpa: Allocator, edges: []const Edge, replace_from: []const Replace) Error!void {
        const c = s.conn;
        const del_def = try c.prepare("DELETE FROM edges WHERE kind = ?1 AND def_path = ?2 AND def_line = ?3 AND def_col = ?4");
        defer del_def.deinit();
        const del_site = try c.prepare("DELETE FROM edges WHERE kind = ?1 AND site_path = ?2 AND site_line = ?3 AND site_col = ?4");
        defer del_site.deinit();
        for (replace_from) |r| {
            const args = [_]sqlite.Value{ .{ .int = r.kind.code() }, .{ .text = r.site.path }, .{ .int = r.site.span.line }, .{ .int = r.site.span.col } };
            switch (r.kind) {
                .reference, .implementation => try del_def.run(&args),
                .definition, .type_definition => try del_site.run(&args),
            }
        }
        const ins = try c.prepare("INSERT OR REPLACE INTO edges(symbol, " ++ edge_cols ++ ") VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15)");
        defer ins.deinit();
        for (edges) |e| {
            const symbol = scipSymbol(gpa, e.def.path, e.name);
            defer gpa.free(symbol);
            try ins.run(&.{
                .{ .text = symbol },              .{ .int = e.kind.code() },       .{ .text = e.name },
                .{ .text = e.def.path },          .{ .int = e.def.span.line },     .{ .int = e.def.span.col },
                .{ .int = e.def.span.end_line },  .{ .int = e.def.span.end_col },  .{ .int = hashToSql(e.def.hash) },
                .{ .text = e.site.path },         .{ .int = e.site.span.line },    .{ .int = e.site.span.col },
                .{ .int = e.site.span.end_line }, .{ .int = e.site.span.end_col }, .{ .int = hashToSql(e.site.hash) },
            });
        }
        _ = try s.bumpGeneration();
    }

    pub fn clear(s: *Store) Error!void {
        try s.conn.exec("DELETE FROM files; DELETE FROM names; DELETE FROM defs; DELETE FROM refs; DELETE FROM imports; DELETE FROM edges;");
    }
};

fn eachName(conn: sqlite.Conn, ctx: anytype, comptime f: fn (@TypeOf(ctx), u32, []const u8) void) Error!void {
    const st = try conn.prepare("SELECT id, name FROM names");
    defer st.deinit();
    try st.bind(&.{});
    while (try st.step()) f(ctx, u32Of(st.int(0)), st.text(1));
}

/// The read side of the symbol store; one per querying thread. Results are allocated in the
/// allocator given (an arena, typically).
pub const Reader = struct {
    conn: sqlite.Conn,

    pub fn deinit(r: *Reader) void {
        r.conn.close();
    }

    pub fn generation(r: *const Reader) Error!u64 {
        return generationOf(r.conn);
    }

    /// The definitions of the names `name_ids` (of `kinds`, or any), at most `limit`.
    pub fn defsForNames(r: *const Reader, gpa: Allocator, name_ids: []const u32, kinds: []const SymbolKind, limit: usize) Error![]DefRow {
        const st = try r.conn.prepare(
            \\SELECT d.file_id, f.path, n.name, d.kind, d.line, d.col, d.end_line, d.end_col
            \\             FROM defs d JOIN files f ON f.id = d.file_id JOIN names n ON n.id = d.name_id
            \\             WHERE d.name_id = ?1
        );
        defer st.deinit();
        var out: std.ArrayList(DefRow) = .empty;
        for (name_ids) |id| {
            try st.bind(&.{.{ .int = id }});
            while (try st.step()) {
                const kind: SymbolKind = .fromCode(st.int(3));
                if (kinds.len > 0 and std.mem.indexOfScalar(SymbolKind, kinds, kind) == null) continue;
                out.append(gpa, readDef(st, gpa)) catch oom();
                if (out.items.len >= limit) return out.toOwnedSlice(gpa) catch oom();
            }
        }
        return out.toOwnedSlice(gpa) catch oom();
    }

    pub fn defsInFile(r: *const Reader, gpa: Allocator, path: []const u8) Error![]DefRow {
        return collect(DefRow, r.conn, gpa,
            \\SELECT d.file_id, f.path, n.name, d.kind, d.line, d.col, d.end_line, d.end_col
            \\             FROM files f JOIN defs d ON d.file_id = f.id JOIN names n ON n.id = d.name_id
            \\             WHERE f.path = ?1 ORDER BY d.line, d.col
        , &.{.{ .text = path }}, readDef);
    }

    pub fn refsOfFile(r: *const Reader, gpa: Allocator, file_id: u32) Error![]RefEntry {
        const st = try r.conn.prepare("SELECT data FROM refs WHERE file_id = ?1");
        defer st.deinit();
        try st.bind(&.{.{ .int = file_id }});
        if (!try st.step()) return &.{};
        return decodeRefs(gpa, st.blob(0));
    }

    pub fn file(r: *const Reader, gpa: Allocator, path: []const u8) Error!?FileState {
        const rows = try collect(FileState, r.conn, gpa, "SELECT " ++ file_cols ++ " FROM files WHERE path = ?1", &.{.{ .text = path }}, readFile);
        return if (rows.len > 0) rows[0] else null;
    }

    pub fn fileById(r: *const Reader, gpa: Allocator, id: u32) Error!?FileState {
        const rows = try collect(FileState, r.conn, gpa, "SELECT " ++ file_cols ++ " FROM files WHERE id = ?1", &.{.{ .int = id }}, readFile);
        return if (rows.len > 0) rows[0] else null;
    }

    pub fn filesWithModule(r: *const Reader, gpa: Allocator, module: []const u8) Error![][]const u8 {
        return collect([]const u8, r.conn, gpa, "SELECT path FROM files WHERE module = ?1", &.{.{ .text = module }}, readFirstText);
    }

    fn readFirstText(st: sqlite.Stmt, gpa: Allocator) []const u8 {
        return st.textAlloc(gpa, 0);
    }

    pub fn importsOf(r: *const Reader, gpa: Allocator, path: []const u8) Error![]ImportRow {
        return collect(ImportRow, r.conn, gpa,
            \\SELECT i.file_id, f.path, i.module, i.key, i.target, i.line FROM files f
            \\             JOIN imports i ON i.file_id = f.id WHERE f.path = ?1 ORDER BY i.line
        , &.{.{ .text = path }}, readImport);
    }

    /// The imports naming `target` as their resolved file, and the unresolved ones whose key
    /// is one of `keys` or below it (`key.` or `key/` followed by more).
    pub fn importers(r: *const Reader, gpa: Allocator, keys: []const []const u8, target: []const u8) Error![]ImportRow {
        var out: std.ArrayList(ImportRow) = .empty;
        out.appendSlice(gpa, try collect(ImportRow, r.conn, gpa,
            \\SELECT i.file_id, f.path, i.module, i.key, i.target, i.line FROM imports i
            \\             JOIN files f ON f.id = i.file_id WHERE i.target = ?1
        , &.{.{ .text = target }}, readImport)) catch oom();
        for (keys) |key| out.appendSlice(gpa, try collect(ImportRow, r.conn, gpa,
            \\SELECT i.file_id, f.path, i.module, i.key, i.target, i.line FROM imports i
            \\             JOIN files f ON f.id = i.file_id
            \\             WHERE i.target IS NULL AND (i.key = ?1 OR (i.key > ?1 || '.' AND i.key < ?1 || '/'))
        , &.{.{ .text = key }}, readImport)) catch oom();
        std.mem.sort(ImportRow, out.items, {}, struct {
            fn lessThan(_: void, a: ImportRow, b: ImportRow) bool {
                return switch (std.mem.order(u8, a.path, b.path)) {
                    .lt => true,
                    .gt => false,
                    .eq => a.line < b.line,
                };
            }
        }.lessThan);
        var n: usize = 0;
        for (out.items) |row| {
            if (n > 0 and std.mem.eql(u8, out.items[n - 1].path, row.path) and out.items[n - 1].line == row.line) continue;
            out.items[n] = row;
            n += 1;
        }
        out.shrinkRetainingCapacity(n);
        return out.toOwnedSlice(gpa) catch oom();
    }

    pub fn edgesForDef(r: *const Reader, gpa: Allocator, path: []const u8, line: u32, col: u32, kind: EdgeKind) Error![]Edge {
        return collect(Edge, r.conn, gpa, "SELECT " ++ edge_cols ++
            \\ FROM edges WHERE def_path = ?1 AND def_line = ?2 AND def_col = ?3 AND kind = ?4
            \\             ORDER BY site_path, site_line, site_col
        , &.{ .{ .text = path }, .{ .int = line }, .{ .int = col }, .{ .int = kind.code() } }, readEdge);
    }

    pub fn edgesAtSite(r: *const Reader, gpa: Allocator, path: []const u8, line: u32, col: u32, kind: EdgeKind) Error![]Edge {
        return collect(Edge, r.conn, gpa, "SELECT " ++ edge_cols ++
            \\ FROM edges WHERE site_path = ?1 AND site_line = ?2 AND kind = ?4
            \\             AND site_col <= ?3 AND (site_end_line > ?2 OR site_end_col >= ?3)
        , &.{ .{ .text = path }, .{ .int = line }, .{ .int = col }, .{ .int = kind.code() } }, readEdge);
    }

    pub fn nameId(r: *const Reader, name: []const u8) Error!?u32 {
        const v = try queryInt(r.conn, "SELECT id FROM names WHERE name = ?1", &.{.{ .text = name }}) orelse return null;
        return u32Of(v);
    }

    pub const NameRow = struct { id: u32, name: []const u8 };

    fn readNameRow(st: sqlite.Stmt, gpa: Allocator) NameRow {
        return .{ .id = u32Of(st.int(0)), .name = st.textAlloc(gpa, 1) };
    }

    /// Names equal to (`prefix` false) or starting with `query`, ignoring ASCII case; for
    /// when the in-memory name table is not loaded.
    pub fn namesLike(r: *const Reader, gpa: Allocator, query: []const u8, prefix: bool, limit: usize) Error![]NameRow {
        const lim: i64 = @intCast(@min(limit, std.math.maxInt(i64)));
        if (!prefix) return collect(NameRow, r.conn, gpa, "SELECT id, name FROM names WHERE name = ?1 COLLATE NOCASE LIMIT ?2", &.{ .{ .text = query }, .{ .int = lim } }, readNameRow);
        var pattern: std.ArrayList(u8) = .empty;
        defer pattern.deinit(gpa);
        for (query) |b| {
            if (b == '\\' or b == '%' or b == '_') pattern.append(gpa, '\\') catch oom();
            pattern.append(gpa, b) catch oom();
        }
        pattern.append(gpa, '%') catch oom();
        return collect(NameRow, r.conn, gpa, "SELECT id, name FROM names WHERE name LIKE ?1 ESCAPE '\\' ORDER BY length(name) LIMIT ?2", &.{ .{ .text = pattern.items }, .{ .int = lim } }, readNameRow);
    }

    /// Calls `f(ctx, id, name)` for every name, in id order.
    pub fn allNames(r: *const Reader, ctx: anytype, comptime f: fn (@TypeOf(ctx), u32, []const u8) void) Error!void {
        return eachName(r.conn, ctx, f);
    }

    pub fn stats(r: *const Reader) Error!StoreStats {
        return .{
            .files = @bitCast(try queryInt(r.conn, "SELECT count(*) FROM files", &.{}) orelse 0),
            .defs = @bitCast(queryInt(r.conn, "SELECT max(rowid) FROM defs", &.{}) catch null orelse 0),
            .edges = @bitCast(try queryInt(r.conn, "SELECT count(*) FROM edges", &.{}) orelse 0),
        };
    }

    /// Everything stored about the files, as sorted lines with ids left out (tests compare an
    /// incrementally updated index with a rebuilt one). Allocated in `arena`.
    pub fn dump(r: *const Reader, arena: Allocator) Error![]const []const u8 {
        var names: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
        const Ctx = struct { names: *std.AutoHashMapUnmanaged(u32, []const u8), arena: Allocator };
        try r.allNames(Ctx{ .names = &names, .arena = arena }, struct {
            fn put(c: Ctx, id: u32, n: []const u8) void {
                c.names.put(c.arena, id, c.arena.dupe(u8, n) catch oom()) catch oom();
            }
        }.put);
        const DumpFile = struct { id: u32, path: []const u8, size: i64, hash: u64, tier: i64, lang: ?[]const u8, module: ?[]const u8 };
        const files = try collect(DumpFile, r.conn, arena, "SELECT id, path, size, hash, tier, lang, module FROM files", &.{}, struct {
            fn read(st: sqlite.Stmt, a: Allocator) DumpFile {
                return .{
                    .id = u32Of(st.int(0)),
                    .path = st.textAlloc(a, 1),
                    .size = st.int(2),
                    .hash = hashFromSql(st.int(3)),
                    .tier = st.int(4),
                    .lang = st.optTextAlloc(a, 5),
                    .module = st.optTextAlloc(a, 6),
                };
            }
        }.read);
        var out: std.ArrayList([]const u8) = .empty;
        const print = struct {
            fn line(a: Allocator, o: *std.ArrayList([]const u8), comptime fmt: []const u8, args: anytype) void {
                o.append(a, std.fmt.allocPrint(a, fmt, args) catch oom()) catch oom();
            }
        }.line;
        for (files) |f| {
            print(arena, &out, "file {s} {d} {x} {d} {?s} {?s}", .{ f.path, f.size, f.hash, f.tier, f.lang, f.module });
            for (try r.defsInFile(arena, f.path)) |d|
                print(arena, &out, "def {s} {s} {t} {d}:{d}-{d}:{d}", .{ f.path, d.name, d.kind, d.span.line, d.span.col, d.span.end_line, d.span.end_col });
            for (try r.refsOfFile(arena, f.id)) |e|
                print(arena, &out, "ref {s} {s} {t} {d}:{d}", .{ f.path, names.get(e.name_id) orelse "?", e.kind, e.line, e.col });
            for (try r.importsOf(arena, f.path)) |i|
                print(arena, &out, "import {s} {s} {s} {?s} {d}", .{ f.path, i.module, i.key, i.target, i.line });
        }
        std.mem.sort([]const u8, out.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);
        return out.items;
    }

    /// Every indexed file's path (relative to the root), sorted.
    pub fn filePaths(r: *const Reader, gpa: Allocator) Error![]const []const u8 {
        return collect([]const u8, r.conn, gpa, "SELECT path FROM files ORDER BY path", &.{}, struct {
            fn read(st: sqlite.Stmt, a: Allocator) []const u8 {
                return a.dupe(u8, st.text(0)) catch oom();
            }
        }.read);
    }

    /// Every file id.
    pub fn fileIds(r: *const Reader, gpa: Allocator) Error![]u32 {
        return collect(u32, r.conn, gpa, "SELECT id FROM files", &.{}, struct {
            fn read(st: sqlite.Stmt, _: Allocator) u32 {
                return u32Of(st.int(0));
            }
        }.read);
    }
};

const t = std.testing;

test "the refs blob round-trips" {
    const refs = [_]RefEntry{
        .{ .name_id = 7, .kind = .call, .line = 3, .col = 4 },
        .{ .name_id = 300, .kind = .implementation, .line = 3, .col = 90 },
        .{ .name_id = 1, .kind = .call, .line = 1000, .col = 0 },
    };
    const blob = encodeRefs(t.allocator, &refs);
    defer t.allocator.free(blob);
    const back = decodeRefs(t.allocator, blob);
    defer t.allocator.free(back);
    try t.expectEqualSlices(RefEntry, &refs, back);
}

test "scip symbols escape odd names" {
    const a = scipSymbol(t.allocator, "src/lib.rs", "parse");
    defer t.allocator.free(a);
    try t.expectEqualStrings("pilobolus . . . src/`lib.rs`/parse.", a);
    const b = scipSymbol(t.allocator, "a b/x.py", "f`g");
    defer t.allocator.free(b);
    try t.expectEqualStrings("pilobolus . . . `a b`/`x.py`/`f``g`.", b);
}
