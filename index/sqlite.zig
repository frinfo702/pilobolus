//! The part of SQLite's C API the index uses, and a thin statement wrapper over it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const oom = @import("../sum_tree/sum_tree.zig").oom;

const log = std.log.scoped(.sqlite);

pub const Db = opaque {};
pub const RawStmt = opaque {};

pub const OK = 0;
pub const ROW = 100;
pub const DONE = 101;
pub const NULL = 5;

pub const OPEN_READONLY = 0x00000001;
pub const OPEN_READWRITE = 0x00000002;
pub const OPEN_CREATE = 0x00000004;
pub const OPEN_URI = 0x00000040;
pub const OPEN_NOMUTEX = 0x00008000;
pub const OPEN_FULLMUTEX = 0x00010000;

/// `SQLITE_TRANSIENT` (`(sqlite3_destructor_type)-1`), declared as the integer it is: SQLite
/// copies bound text and blobs.
const transient: isize = -1;

extern fn sqlite3_open_v2(filename: [*:0]const u8, db: *?*Db, flags: c_int, vfs: ?[*:0]const u8) c_int;
extern fn sqlite3_close_v2(db: ?*Db) c_int;
extern fn sqlite3_exec(db: *Db, sql: [*:0]const u8, cb: ?*const anyopaque, arg: ?*anyopaque, errmsg: ?*?[*:0]u8) c_int;
extern fn sqlite3_errmsg(db: *Db) [*:0]const u8;
extern fn sqlite3_prepare_v2(db: *Db, sql: [*]const u8, n: c_int, stmt: *?*RawStmt, tail: ?*?[*]const u8) c_int;
extern fn sqlite3_step(stmt: *RawStmt) c_int;
extern fn sqlite3_reset(stmt: *RawStmt) c_int;
extern fn sqlite3_clear_bindings(stmt: *RawStmt) c_int;
extern fn sqlite3_finalize(stmt: ?*RawStmt) c_int;
extern fn sqlite3_bind_int64(stmt: *RawStmt, i: c_int, v: i64) c_int;
extern fn sqlite3_bind_text(stmt: *RawStmt, i: c_int, v: [*]const u8, n: c_int, d: isize) c_int;
extern fn sqlite3_bind_blob(stmt: *RawStmt, i: c_int, v: ?*const anyopaque, n: c_int, d: isize) c_int;
extern fn sqlite3_bind_null(stmt: *RawStmt, i: c_int) c_int;
extern fn sqlite3_column_int64(stmt: *RawStmt, i: c_int) i64;
extern fn sqlite3_column_text(stmt: *RawStmt, i: c_int) ?[*]const u8;
extern fn sqlite3_column_blob(stmt: *RawStmt, i: c_int) ?*const anyopaque;
extern fn sqlite3_column_bytes(stmt: *RawStmt, i: c_int) c_int;
extern fn sqlite3_column_type(stmt: *RawStmt, i: c_int) c_int;
extern fn sqlite3_last_insert_rowid(db: *Db) i64;

pub const Error = error{Sqlite};

/// A connection. Not shared between threads (opened `NOMUTEX`, or used by one at a time).
pub const Conn = struct {
    db: *Db,

    pub fn open(path: []const u8, flags: c_int) Error!Conn {
        var buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        if (path.len >= buf.len) return error.Sqlite;
        @memcpy(buf[0..path.len], path);
        buf[path.len] = 0;
        var db: ?*Db = null;
        const rc = sqlite3_open_v2(buf[0..path.len :0], &db, flags, null);
        if (rc != OK) {
            if (db) |d| {
                log.debug("open {s}: {s}", .{ path, sqlite3_errmsg(d) });
                _ = sqlite3_close_v2(d);
            }
            return error.Sqlite;
        }
        return .{ .db = db.? };
    }

    pub fn close(c: Conn) void {
        _ = sqlite3_close_v2(c.db);
    }

    /// Runs `sql` (one or more statements, no results).
    pub fn exec(c: Conn, sql: [:0]const u8) Error!void {
        if (sqlite3_exec(c.db, sql.ptr, null, null, null) != OK) return c.fail("exec");
    }

    pub fn prepare(c: Conn, sql: []const u8) Error!Stmt {
        var raw: ?*RawStmt = null;
        if (sqlite3_prepare_v2(c.db, sql.ptr, @intCast(sql.len), &raw, null) != OK) return c.fail("prepare");
        return .{ .raw = raw.?, .conn = c };
    }

    pub fn lastInsertRowid(c: Conn) i64 {
        return sqlite3_last_insert_rowid(c.db);
    }

    fn fail(c: Conn, what: []const u8) error{Sqlite} {
        log.debug("{s}: {s}", .{ what, sqlite3_errmsg(c.db) });
        return error.Sqlite;
    }
};

/// What a parameter binds: an integer, text, a blob or NULL.
pub const Value = union(enum) {
    int: i64,
    text: []const u8,
    blob: []const u8,
    null,

    pub fn optText(s: ?[]const u8) Value {
        return if (s) |t| .{ .text = t } else .null;
    }
};

pub const Stmt = struct {
    raw: *RawStmt,
    conn: Conn,

    pub fn deinit(s: Stmt) void {
        _ = sqlite3_finalize(s.raw);
    }

    /// Resets the statement and binds `args` to `?1`, `?2`, ...
    pub fn bind(s: Stmt, args: []const Value) Error!void {
        _ = sqlite3_reset(s.raw);
        _ = sqlite3_clear_bindings(s.raw);
        for (args, 1..) |a, i| {
            const idx: c_int = @intCast(i);
            const rc = switch (a) {
                .int => |v| sqlite3_bind_int64(s.raw, idx, v),
                .text => |v| sqlite3_bind_text(s.raw, idx, v.ptr, @intCast(v.len), transient),
                .blob => |v| sqlite3_bind_blob(s.raw, idx, v.ptr, @intCast(v.len), transient),
                .null => sqlite3_bind_null(s.raw, idx),
            };
            if (rc != OK) return s.conn.fail("bind");
        }
    }

    /// Ends a run early (a statement left mid-run keeps its read open).
    pub fn reset(s: Stmt) void {
        _ = sqlite3_reset(s.raw);
    }

    /// Steps once: true with a row to read, false when done.
    pub fn step(s: Stmt) Error!bool {
        return switch (sqlite3_step(s.raw)) {
            ROW => true,
            DONE => false,
            else => s.conn.fail("step"),
        };
    }

    /// Binds `args` and runs the statement to its end.
    pub fn run(s: Stmt, args: []const Value) Error!void {
        try s.bind(args);
        while (try s.step()) {}
    }

    pub fn int(s: Stmt, col: c_int) i64 {
        return sqlite3_column_int64(s.raw, col);
    }

    pub fn isNull(s: Stmt, col: c_int) bool {
        return sqlite3_column_type(s.raw, col) == NULL;
    }

    /// The column's text, valid until the next step.
    pub fn text(s: Stmt, col: c_int) []const u8 {
        const p = sqlite3_column_text(s.raw, col) orelse return "";
        return p[0..@intCast(sqlite3_column_bytes(s.raw, col))];
    }

    pub fn textAlloc(s: Stmt, gpa: Allocator, col: c_int) []u8 {
        return gpa.dupe(u8, s.text(col)) catch oom();
    }

    pub fn optTextAlloc(s: Stmt, gpa: Allocator, col: c_int) ?[]u8 {
        return if (s.isNull(col)) null else s.textAlloc(gpa, col);
    }

    pub fn blob(s: Stmt, col: c_int) []const u8 {
        const p: [*]const u8 = @ptrCast(sqlite3_column_blob(s.raw, col) orelse return "");
        return p[0..@intCast(sqlite3_column_bytes(s.raw, col))];
    }
};
