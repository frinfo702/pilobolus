//! `pb query`: asks the workspace's running server (never starting one), or, with no
//! server running, reads the Zig index on disk read-only. Port of
//! `crates/pilobolus/src/query_cli.rs`; the output format is `docs/pb-query.md`'s.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Writer = Io.Writer;
const protocol = @import("../protocol/root.zig");
const index_mod = @import("../index/index.zig");
const index_paths = @import("../index/paths.zig");
const lang = @import("../index/lang.zig");
const services = @import("../server/services.zig");
const debugStr = services.debugStr;

const Q = protocol.query;
const Query = Q.Query;
const QueryTarget = Q.QueryTarget;
const QueryReply = Q.QueryReply;

pub const usage =
    \\pb query — ask the workspace's server (or its index) about the code
    \\
    \\USAGE:
    \\    pb query [--json] [--socket <path>] <command> [args]
    \\
    \\COMMANDS:
    \\    symbol <name> [--exact|--prefix|--fuzzy] [--kind <k>]... [--limit <n>]
    \\    def <name | path:line[:col]> [--kind <k>]...
    \\    refs <name | path:line[:col]> [--limit <n>]
    \\    typedef <path:line[:col]>
    \\    impl <name | path:line[:col]>
    \\    outline <path>
    \\    grep <pattern> [-e|--regex] [-i] [--limit <n>]
    \\    deps <path> [--importers]
    \\    status
    \\    messages [--after <seq>] [--level error|warning|info|log] [--limit <n>]
    \\
    \\OUTPUT:
    \\    path:line:col: text, one result per line (1-based; columns count UTF-8 bytes).
    \\    --json prints JSON Lines instead (see docs/pb-query.md).
    \\    Exit status: 0 with results, 1 with none, 2 on errors.
    \\
    \\pb query never starts a server. With none running it reads the index left by the
    \\last server, read-only (live language-server answers and unsaved buffers need the
    \\server).
    \\
;

/// Why a step failed, in words for stderr; allocated in the caller's arena.
pub const Diag = struct {
    message: []const u8 = "",

    pub const Error = error{Failed};

    fn fail(d: *Diag, arena: Allocator, comptime fmt: []const u8, args: anytype) Error {
        d.message = std.fmt.allocPrint(arena, fmt, args) catch "out of memory";
        return error.Failed;
    }
};

/// A parsed `pb query` command line.
pub const Args = struct {
    query: Query,
    json: bool = false,
    socket: ?[]const u8 = null,
};

/// Parses the arguments after `query`, in `arena`. Relative paths resolve against `cwd`.
/// Returns null for `--help`.
pub fn parseArgs(arena: Allocator, io: Io, args: []const []const u8, cwd: []const u8, diag: *Diag) Diag.Error!?Args {
    var json = false;
    var socket: ?[]const u8 = null;
    var positional: std.ArrayList([]const u8) = .empty;
    var mode: ?Q.NameMatch = null;
    var kinds: std.ArrayList([]const u8) = .empty;
    var limit: ?u32 = null;
    var regex = false;
    var case_insensitive = false;
    var importers = false;
    var after: ?u64 = null;
    var level: ?Q.MessageLevel = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        const value = struct {
            fn next(xs: []const []const u8, at: *usize, a: Allocator, d: *Diag, name: []const u8) Diag.Error![]const u8 {
                at.* += 1;
                if (at.* >= xs.len) return d.fail(a, "{s} requires a value", .{name});
                return xs[at.*];
            }
        }.next;
        if (eql(arg, "-h") or eql(arg, "--help")) return null;
        if (eql(arg, "--json")) {
            json = true;
        } else if (eql(arg, "--socket")) {
            socket = try value(args, &i, arena, diag, "--socket");
        } else if (eql(arg, "--exact")) {
            mode = .exact;
        } else if (eql(arg, "--prefix")) {
            mode = .prefix;
        } else if (eql(arg, "--fuzzy")) {
            mode = .fuzzy;
        } else if (eql(arg, "--kind")) {
            kinds.append(arena, try value(args, &i, arena, diag, "--kind")) catch oom();
        } else if (eql(arg, "--limit")) {
            const v = try value(args, &i, arena, diag, "--limit");
            limit = try numberArg(u32, arena, diag, "--limit", v);
        } else if (eql(arg, "-e") or eql(arg, "--regex")) {
            regex = true;
        } else if (eql(arg, "-i") or eql(arg, "--ignore-case")) {
            case_insensitive = true;
        } else if (eql(arg, "--importers")) {
            importers = true;
        } else if (eql(arg, "--after")) {
            const v = try value(args, &i, arena, diag, "--after");
            after = try numberArg(u64, arena, diag, "--after", v);
        } else if (eql(arg, "--level")) {
            const v = try value(args, &i, arena, diag, "--level");
            level = if (eql(v, "error"))
                .@"error"
            else if (eql(v, "warning") or eql(v, "warn"))
                .warning
            else if (eql(v, "info"))
                .info
            else if (eql(v, "log"))
                .log
            else
                return diag.fail(arena, "unknown level {f}", .{debugStr(v)});
        } else if (eql(arg, "--")) {
            positional.appendSlice(arena, args[i + 1 ..]) catch oom();
            break;
        } else if (arg.len > 1 and arg[0] == '-' and positional.items.len < 2) {
            // After a command and its operand, a dash starts a word (the operand is taken).
            return diag.fail(arena, "unknown option: {s}", .{arg});
        } else {
            positional.append(arena, arg) catch oom();
        }
    }
    const pos = positional.items;
    if (pos.len == 0) return diag.fail(arena, "missing command (see pb query --help)", .{});
    const command = pos[0];
    const Operand = struct {
        pos: []const []const u8,
        a: Allocator,
        d: *Diag,
        fn get(o: @This(), what: []const u8) Diag.Error![]const u8 {
            if (o.pos.len < 2) return o.d.fail(o.a, "{s} needs {s}", .{ o.pos[0], what });
            return o.pos[1];
        }
    };
    const operand: Operand = .{ .pos = pos, .a = arena, .d = diag };
    const takes_operand = !(eql(command, "status") or eql(command, "messages"));
    const query: Query = if (eql(command, "symbol") or eql(command, "sym"))
        .{ .symbol = .{ .query = try operand.get("a name"), .mode = mode orelse .fuzzy, .kinds = kinds.items, .limit = limit orelse 50 } }
    else if (eql(command, "def") or eql(command, "definition"))
        .{ .definition = .{ .target = parseTarget(arena, io, try operand.get("a name or path:line:col"), cwd), .kinds = kinds.items } }
    else if (eql(command, "refs") or eql(command, "references"))
        .{ .references = .{ .target = parseTarget(arena, io, try operand.get("a name or path:line:col"), cwd), .limit = limit orelse 1000 } }
    else if (eql(command, "typedef"))
        .{ .type_definition = .{ .target = parseTarget(arena, io, try operand.get("path:line:col"), cwd) } }
    else if (eql(command, "impl") or eql(command, "implementation"))
        .{ .implementation = .{ .target = parseTarget(arena, io, try operand.get("a name or path:line:col"), cwd) } }
    else if (eql(command, "outline") or eql(command, "symbols"))
        .{ .document_symbols = .{ .path = absolute(arena, cwd, try operand.get("a path")) } }
    else if (eql(command, "grep"))
        .{ .grep = .{ .pattern = try operand.get("a pattern"), .regex = regex, .case_insensitive = case_insensitive, .limit = limit orelse 1000 } }
    else if (eql(command, "deps"))
        .{ .deps = .{ .path = absolute(arena, cwd, try operand.get("a path")), .direction = if (importers) .importers else .imports } }
    else if (eql(command, "status"))
        .status
    else if (eql(command, "messages"))
        .{ .messages = .{ .after_seq = after, .min_level = level, .limit = limit orelse 200 } }
    else
        return diag.fail(arena, "unknown query {f} (see pb query --help)", .{debugStr(command)});
    const used: usize = if (takes_operand) 2 else 1;
    if (pos.len > used) return diag.fail(arena, "unexpected argument {f}", .{debugStr(pos[used])});
    return .{ .query = query, .json = json, .socket = socket };
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn oom() noreturn {
    @panic("out of memory");
}

/// Why a number did not parse, worded as Rust's `ParseIntError`.
const BadNumber = enum {
    empty,
    invalid_digit,
    too_large,

    fn text(b: BadNumber) []const u8 {
        return switch (b) {
            .empty => "cannot parse integer from empty string",
            .invalid_digit => "invalid digit found in string",
            .too_large => "number too large to fit in target type",
        };
    }
};

fn NumberOr(comptime T: type) type {
    return union(enum) { ok: T, bad: BadNumber };
}

/// A decimal number as Rust's `str::parse` reads it: an optional `+`, then digits only.
fn parseNumber(comptime T: type, s: []const u8) NumberOr(T) {
    if (s.len == 0) return .{ .bad = .empty };
    const digits = if (s[0] == '+') s[1..] else s;
    if (digits.len == 0) return .{ .bad = .invalid_digit };
    var n: T = 0;
    for (digits) |c| {
        if (c < '0' or c > '9') return .{ .bad = .invalid_digit };
    }
    for (digits) |c| {
        n = std.math.mul(T, n, 10) catch return .{ .bad = .too_large };
        n = std.math.add(T, n, c - '0') catch return .{ .bad = .too_large };
    }
    return .{ .ok = n };
}

fn parseDecimal(comptime T: type, s: []const u8) ?T {
    return switch (parseNumber(T, s)) {
        .ok => |n| n,
        .bad => null,
    };
}

fn numberArg(comptime T: type, arena: Allocator, diag: *Diag, flag: []const u8, v: []const u8) Diag.Error!T {
    return switch (parseNumber(T, v)) {
        .ok => |n| n,
        .bad => |b| diag.fail(arena, "bad {s} {f}: {s}", .{ flag, debugStr(v), b.text() }),
    };
}

fn absolute(arena: Allocator, cwd: []const u8, p: []const u8) []const u8 {
    if (std.fs.path.isAbsolute(p)) return p;
    return std.fs.path.join(arena, &.{ cwd, p }) catch oom();
}

/// `path:line[:col]` (1-based) naming an existing file is a position; anything else a name.
pub fn parseTarget(arena: Allocator, io: Io, arg: []const u8, cwd: []const u8) QueryTarget {
    // Up to three parts, split at the last two colons.
    const last = std.mem.lastIndexOfScalar(u8, arg, ':');
    const second = if (last) |l| std.mem.lastIndexOfScalar(u8, arg[0..l], ':') else null;
    const found: ?QueryTarget = if (second) |s| blk: {
        const head = arg[0..s];
        const mid = arg[s + 1 .. last.?];
        const tail = arg[last.? + 1 ..];
        const l = parseDecimal(u32, mid);
        const c = parseDecimal(u32, tail);
        if (l != null and c != null) break :blk asPosition(arena, io, cwd, head, l.?, c.?);
        // `a:b:12`: the path holds a colon, and there is no column.
        if (c) |line| break :blk asPosition(arena, io, cwd, arg[0..last.?], line, 1);
        break :blk null;
    } else if (last) |l| blk: {
        const line = parseDecimal(u32, arg[l + 1 ..]) orelse break :blk null;
        break :blk asPosition(arena, io, cwd, arg[0..l], line, 1);
    } else null;
    return found orelse .{ .name = arg };
}

fn asPosition(arena: Allocator, io: Io, cwd: []const u8, path: []const u8, line: u32, col: u32) ?QueryTarget {
    const p = absolute(arena, cwd, path);
    const st = Io.Dir.cwd().statFile(io, p, .{}) catch return null;
    if (st.kind != .file) return null;
    return .{ .position = .{ .path = p, .line = line -| 1, .col = col -| 1 } };
}

/// Where an answer came from.
pub const Answerer = enum {
    server,
    /// The index on disk, read-only (no server running).
    index,
};

pub const Answered = struct { reply: QueryReply, from: Answerer };

/// Asks the server at `socket`; with none listening, the index of `root` (under
/// `cache_base`) read-only. The reply lives in `arena`.
pub fn run(arena: Allocator, gpa: Allocator, io: Io, socket: []const u8, root: []const u8, cache_base: []const u8, query: Query, diag: *Diag) Diag.Error!Answered {
    const addr = Io.net.UnixAddress.init(socket) catch return diag.fail(arena, "connect to {s}: the path is too long", .{socket});
    const stream = addr.connect(io) catch |e| switch (e) {
        error.FileNotFound, error.ConnectionRefused => return .{ .reply = try askIndex(arena, gpa, io, root, cache_base, query, diag), .from = .index },
        else => return diag.fail(arena, "connect to {s}: {t}", .{ socket, e }),
    };
    defer stream.close(io);
    return .{ .reply = try askServer(arena, io, stream, query, diag), .from = .server };
}

fn askServer(arena: Allocator, io: Io, stream: Io.net.Stream, query: Query, diag: *Diag) Diag.Error!QueryReply {
    // As Rust's read and write timeouts: a wedged server fails the query instead of hanging it.
    const timeout: std.posix.timeval = .{ .sec = 30, .usec = 0 };
    for ([_]u32{ std.posix.SO.RCVTIMEO, std.posix.SO.SNDTIMEO }) |opt| {
        std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, opt, std.mem.asBytes(&timeout)) catch {};
    }
    var out_buf: [4096]u8 = undefined;
    var writer = stream.writer(io, &out_buf);
    var encoder: protocol.codec.Encoder = .init(arena);
    const sent = blk: {
        encoder.writeFrame(&writer.interface, protocol.ClientMessage{ .hello = .{ .protocol_version = protocol.protocol_version, .client_name = "pb-query" } }) catch |e| break :blk e;
        encoder.writeFrame(&writer.interface, protocol.ClientMessage{ .query = .{ .id = 1, .query = query } }) catch |e| break :blk e;
    };
    sent catch |e| return diag.fail(arena, "send the query: {t}", .{writer.err orelse e});
    var in_buf: [64 * 1024]u8 = undefined;
    var reader = stream.reader(io, &in_buf);
    while (true) {
        const read = protocol.codec.readFrame(&reader.interface, arena) catch |e|
            return diag.fail(arena, "read the answer: {t}", .{reader.err orelse e});
        const frame = read orelse return diag.fail(arena, "the server closed the connection", .{});
        const msg = protocol.serde.parse(protocol.ServerMessage, arena, frame) catch |e|
            return diag.fail(arena, "a malformed answer: {t}", .{e});
        switch (msg.value) {
            .query_result => |r| if (r.id == 1) return r.reply,
            .query_error => |r| if (r.id == 1) return diag.fail(arena, "{s}", .{r.message}),
            .@"error" => |r| return diag.fail(arena, "{s}", .{r.message}),
            else => {},
        }
    }
}

fn askIndex(arena: Allocator, gpa: Allocator, io: Io, root: []const u8, cache_base: []const u8, query: Query, diag: *Diag) Diag.Error!QueryReply {
    if (query == .messages) return diag.fail(arena, "no server is running, and messages live only in a running server", .{});
    const dir = index_paths.indexDir(arena, io, cache_base, root) catch oom();
    var registry: lang.LanguageRegistry = .builtin(gpa);
    defer registry.deinit();
    const index = index_mod.ReadOnly.open(gpa, io, root, dir, &registry) catch |e| {
        const why = "no server is running for {s}, and it has no index yet (run pb --server there once)";
        if (e == error.NoIndex) return diag.fail(arena, why, .{root});
        return diag.fail(arena, why ++ ": {t}", .{ root, e });
    };
    defer index.close();
    var s: services.Services = .init(gpa, io, root, &registry);
    defer s.deinit();
    s.setIndex(index.handle());
    return switch (s.runQuery(arena, query, &.{})) {
        .reply => |r| r,
        .err => |e| diag.fail(arena, "{s}", .{e}),
    };
}

/// What `exec` takes from the environment.
pub const Env = struct {
    /// Where index directories live (`index/paths.zig`'s `cacheBase`).
    cache_base: []const u8,
    xdg_runtime_dir: ?[]const u8 = null,
    /// `PB_SOCKET`: the workspace socket when `--socket` is not given.
    socket: ?[]const u8 = null,
};

/// `pb query …` with `args` after `query`: prints to `out` (errors to `err`) and returns
/// the exit status: 0 with results, 1 without, 2 on errors.
pub fn exec(arena: Allocator, gpa: Allocator, io: Io, args: []const []const u8, cwd: []const u8, env: Env, out: *Writer, err: *Writer) u8 {
    var diag: Diag = .{};
    const n = execOrFail(arena, gpa, io, args, cwd, env, out, &diag) catch |e| {
        const why = switch (e) {
            error.Failed => diag.message,
            error.WriteFailed => "cannot write the answer",
        };
        err.print("pb query: {s}\n", .{why}) catch {};
        err.flush() catch {};
        return 2;
    };
    return if (n > 0) 0 else 1;
}

fn execOrFail(arena: Allocator, gpa: Allocator, io: Io, args: []const []const u8, cwd: []const u8, env: Env, out: *Writer, diag: *Diag) (Diag.Error || Writer.Error)!usize {
    const q = try parseArgs(arena, io, args, cwd, diag) orelse {
        try out.writeAll(usage);
        try out.flush();
        return 1; // One "result": help exits 0.
    };
    const app_paths = @import("paths.zig");
    const root = app_paths.detectWorkspaceRoot(arena, io, cwd) catch |e| return diag.fail(arena, "find the workspace of {s}: {t}", .{ cwd, e });
    const socket = q.socket orelse env.socket orelse (app_paths.defaultSocketPath(arena, io, root, env.xdg_runtime_dir) catch |e|
        return diag.fail(arena, "find the server's socket: {t}", .{e}));
    const answered = try run(arena, gpa, io, socket, root, env.cache_base, q.query, diag);
    const n = try writeReply(out, answered.reply, q.json, cwd);
    try out.flush();
    return n;
}

// ----------------------------------------------------------------------------------------
// Output

/// A path for output: relative to `cwd` when under it.
pub fn displayPath(path: []const u8, cwd: []const u8) []const u8 {
    const base = std.mem.trimEnd(u8, cwd, "/");
    if (!std.mem.startsWith(u8, path, base)) return path;
    const rest = path[base.len..];
    if (rest.len == 0) return "";
    if (rest[0] != '/') return path;
    return std.mem.trimStart(u8, rest, "/");
}

/// Writes `reply` as text or JSON Lines; returns how many results it had.
pub fn writeReply(w: *Writer, reply: QueryReply, json: bool, cwd: []const u8) Writer.Error!usize {
    switch (reply) {
        .hits => |hits| {
            for (hits) |h| try writeHit(w, h, json, cwd);
            return hits.len;
        },
        .deps => |deps| {
            for (deps) |d| try writeDep(w, d, json, cwd);
            return deps.len;
        },
        .status => |s| {
            try writeStatus(w, s, json);
            return 1;
        },
        .messages => |msgs| {
            for (msgs) |m| try writeMessage(w, m, json);
            return msgs.len;
        },
    }
}

/// One result in `--json` output.
const HitLine = struct {
    path: []const u8,
    line: u32,
    col: u32,
    end_line: u32,
    end_col: u32,
    text: []const u8,
    name: ?[]const u8,
    kind: ?[]const u8,
    source: Q.ResultSource,
    stale: bool,
    generation: u64,

    pub const serde: protocol.serde.Options = .{ .skip_if_empty = &.{ "name", "kind" } };
};

const DepLine = struct {
    path: []const u8,
    line: u32,
    module: []const u8,
    targets: []const []const u8,
    generation: u64,
};

const MessageLine = struct {
    seq: u64,
    level: Q.MessageLevel,
    source: []const u8,
    text: []const u8,
    timestamp_ms: u64,
};

fn writeHit(w: *Writer, h: Q.QueryHit, json: bool, cwd: []const u8) Writer.Error!void {
    const path = displayPath(h.path, cwd);
    if (json) {
        try protocol.serde.write(w, HitLine{
            .path = path,
            .line = h.line + 1,
            .col = h.col + 1,
            .end_line = h.end_line + 1,
            .end_col = h.end_col + 1,
            .text = h.text,
            .name = h.name,
            .kind = h.symbol_kind,
            .source = h.source,
            .stale = h.stale,
            .generation = h.generation,
        });
        try w.writeByte('\n');
    } else {
        try w.print("{s}:{d}:{d}: {s}\n", .{ path, h.line + 1, h.col + 1, h.text });
    }
}

fn writeDep(w: *Writer, d: Q.DepRecord, json: bool, cwd: []const u8) Writer.Error!void {
    const path = displayPath(d.path, cwd);
    if (json) {
        try w.writeAll("{\"path\":");
        try protocol.serde.write(w, path);
        try w.print(",\"line\":{d},\"module\":", .{d.line + 1});
        try protocol.serde.write(w, d.module);
        try w.writeAll(",\"targets\":[");
        for (d.targets, 0..) |target, i| {
            if (i > 0) try w.writeByte(',');
            try protocol.serde.write(w, displayPath(target, cwd));
        }
        try w.print("],\"generation\":{d}}}\n", .{d.generation});
        return;
    }
    try w.print("{s}:{d}:1: {s}", .{ path, d.line + 1, d.module });
    for (d.targets, 0..) |target, i| {
        try w.writeAll(if (i == 0) " -> " else ", ");
        try w.writeAll(displayPath(target, cwd));
    }
    try w.writeByte('\n');
}

fn writeStatus(w: *Writer, s: Q.StatusReport, json: bool) Writer.Error!void {
    if (json) {
        try protocol.serde.write(w, s);
        try w.writeByte('\n');
        return;
    }
    if (s.root) |root| try w.print("root: {s}\n", .{root});
    if (s.index) |i| {
        try w.print("index: {s}", .{i.state});
        if (i.total > 0 and !eql(i.state, "idle")) try w.print(" {d}/{d}", .{ i.done, i.total });
        try w.print(", {d} files, {d} definitions, {d} edges, generation {d}, {f} on disk\n", .{ i.files, i.definitions, i.edges, i.generation, HumanBytes{ .n = i.disk_bytes } });
        if (i.last_error) |e| try w.print("index error: {s}\n", .{e});
    } else {
        try w.writeAll("index: off\n");
    }
    if (s.lsp.len == 0) try w.writeAll("lsp: none running\n");
    for (s.lsp) |l| {
        try w.print("lsp {s}: {s} ({s})", .{ l.language, l.state, l.command });
        if (l.restarts > 0) try w.print(", {d} restarts", .{l.restarts});
        if (l.pending_requests > 0) try w.print(", {d} pending", .{l.pending_requests});
        try w.writeByte('\n');
        if (l.last_error) |e| try w.print("lsp {s} error: {s}\n", .{ l.language, e });
    }
    if (s.capture) |c| {
        try w.print("capture: {d} records, {f}\n", .{ c.records, HumanBytes{ .n = c.bytes } });
    } else {
        try w.writeAll("capture: off\n");
    }
}

fn writeMessage(w: *Writer, m: Q.EditorMessage, json: bool) Writer.Error!void {
    if (json) {
        try protocol.serde.write(w, MessageLine{ .seq = m.seq, .level = m.level, .source = m.source, .text = m.text, .timestamp_ms = m.timestamp_ms });
        try w.writeByte('\n');
    } else {
        try w.print("{d} {t} {s}: {s}\n", .{ m.seq, m.level, m.source, m.text });
    }
}

/// `123 B`, `1.5 KiB`, … up to GiB, one decimal past bytes.
const HumanBytes = struct {
    n: u64,

    pub fn format(h: HumanBytes, w: *Writer) Writer.Error!void {
        const units = [_][]const u8{ "B", "KiB", "MiB", "GiB" };
        var v: f64 = @floatFromInt(h.n);
        var unit: usize = 0;
        while (v >= 1024.0 and unit + 1 < units.len) {
            v /= 1024.0;
            unit += 1;
        }
        if (unit == 0) return w.print("{d} B", .{h.n});
        try w.print("{d:.1} {s}", .{ v, units[unit] });
    }
};

// ----------------------------------------------------------------------------------------
// Tests

const t = std.testing;

test "targets are positions only for existing files" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a.rs", .data = "fn a() {}\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "c:d", .data = "" });
    const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const abs = try std.fs.path.join(a, &.{ cwd, "a.rs" });
    try t.expectEqualDeep(QueryTarget{ .position = .{ .path = abs, .line = 0, .col = 3 } }, parseTarget(a, t.io, "a.rs:1:4", cwd));
    try t.expectEqualDeep(QueryTarget{ .position = .{ .path = abs, .line = 1, .col = 0 } }, parseTarget(a, t.io, "a.rs:2", cwd));
    // Line 0 is taken as the first.
    try t.expectEqualDeep(QueryTarget{ .position = .{ .path = abs, .line = 0, .col = 0 } }, parseTarget(a, t.io, "a.rs:0:0", cwd));
    // A path with a colon, and only a line.
    const colon = try std.fs.path.join(a, &.{ cwd, "c:d" });
    try t.expectEqualDeep(QueryTarget{ .position = .{ .path = colon, .line = 6, .col = 0 } }, parseTarget(a, t.io, "c:d:7", cwd));
    try t.expectEqualDeep(QueryTarget{ .name = "b.rs:1:1" }, parseTarget(a, t.io, "b.rs:1:1", cwd));
    try t.expectEqualDeep(QueryTarget{ .name = "Vec::new" }, parseTarget(a, t.io, "Vec::new", cwd));
    try t.expectEqualDeep(QueryTarget{ .name = "a.rs:x" }, parseTarget(a, t.io, "a.rs:x", cwd));
    // A directory is not a file.
    try t.expectEqualDeep(QueryTarget{ .name = ".:1" }, parseTarget(a, t.io, ".:1", cwd));
}

fn parseOk(a: Allocator, args: []const []const u8) !Args {
    var diag: Diag = .{};
    return (parseArgs(a, t.io, args, "/w", &diag) catch {
        std.debug.print("{s}\n", .{diag.message});
        return error.TestUnexpectedResult;
    }).?;
}

fn parseErr(a: Allocator, args: []const []const u8) ![]const u8 {
    var diag: Diag = .{};
    if (parseArgs(a, t.io, args, "/w", &diag)) |_| return error.TestUnexpectedResult else |_| return diag.message;
}

test "arguments build queries" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const sym = try parseOk(a, &.{ "--json", "symbol", "Circ", "--prefix", "--kind", "class" });
    try t.expect(sym.json);
    try t.expectEqualDeep(Query{ .symbol = .{ .query = "Circ", .mode = .prefix, .kinds = &.{"class"}, .limit = 50 } }, sym.query);
    try t.expectEqualDeep(Query{ .grep = .{ .pattern = "a.c", .regex = true, .case_insensitive = true, .limit = 3 } }, (try parseOk(a, &.{ "grep", "-i", "-e", "a.c", "--limit", "3" })).query);
    try t.expectEqualDeep(Query{ .deps = .{ .path = "/w/src/lib.rs", .direction = .importers } }, (try parseOk(a, &.{ "deps", "src/lib.rs", "--importers" })).query);
    try t.expectEqualDeep(Query{ .grep = .{ .pattern = "-x", .limit = 1000 } }, (try parseOk(a, &.{ "grep", "--", "-x" })).query);
    try t.expectEqualDeep(Query{ .messages = .{ .after_seq = 4, .min_level = .warning, .limit = 200 } }, (try parseOk(a, &.{ "messages", "--after", "4", "--level", "warn" })).query);
    try t.expectEqualDeep(Query{ .document_symbols = .{ .path = "/abs.rs" } }, (try parseOk(a, &.{ "outline", "/abs.rs" })).query);
    try t.expectEqualStrings("/s", (try parseOk(a, &.{ "--socket", "/s", "status" })).socket.?);
    try t.expectEqualStrings("unknown query \"frobnicate\" (see pb query --help)", try parseErr(a, &.{"frobnicate"}));
    try t.expectEqualStrings("def needs a name or path:line:col", try parseErr(a, &.{"def"}));
    try t.expectEqualStrings("missing command (see pb query --help)", try parseErr(a, &.{}));
    try t.expectEqualStrings("--limit requires a value", try parseErr(a, &.{ "grep", "x", "--limit" }));
    try t.expectEqualStrings("bad --limit \"-1\": invalid digit found in string", try parseErr(a, &.{ "grep", "x", "--limit", "-1" }));
    try t.expectEqualStrings("bad --limit \"\": cannot parse integer from empty string", try parseErr(a, &.{ "grep", "x", "--limit", "" }));
    try t.expectEqualStrings("bad --after \"18446744073709551616\": number too large to fit in target type", try parseErr(a, &.{ "messages", "--after", "18446744073709551616" }));
    try t.expectEqualStrings("unknown level \"loud\"", try parseErr(a, &.{ "messages", "--level", "loud" }));
    try t.expectEqualStrings("unknown option: -x", try parseErr(a, &.{ "grep", "-x" }));
    // After the command and its operand, a dash starts a word, not an option.
    try t.expectEqualStrings("unexpected argument \"-x\"", try parseErr(a, &.{ "grep", "a", "-x" }));
    try t.expectEqualStrings("unexpected argument \"more\"", try parseErr(a, &.{ "grep", "x", "more" }));
    try t.expectEqualStrings("unexpected argument \"x\"", try parseErr(a, &.{ "status", "x" }));
    var diag: Diag = .{};
    try t.expectEqual(null, try parseArgs(a, t.io, &.{"--help"}, "/w", &diag));
}

test "decimal numbers as Rust parses them" {
    try t.expectEqual(12, parseDecimal(u32, "12"));
    try t.expectEqual(12, parseDecimal(u32, "+12"));
    try t.expectEqual(null, parseDecimal(u32, "1_2"));
    try t.expectEqual(null, parseDecimal(u32, ""));
    try t.expectEqual(null, parseDecimal(u32, "+"));
    try t.expectEqual(null, parseDecimal(u32, "4294967296"));
    try t.expectEqual(4294967295, parseDecimal(u32, "4294967295"));
    try t.expectEqual(null, parseDecimal(u32, "99999999999"));
}

test "paths show relative to the working directory when under it" {
    try t.expectEqualStrings("src/a.rs", displayPath("/w/src/a.rs", "/w"));
    try t.expectEqualStrings("src/a.rs", displayPath("/w/src/a.rs", "/w/"));
    try t.expectEqualStrings("/wx/a.rs", displayPath("/wx/a.rs", "/w"));
    try t.expectEqualStrings("", displayPath("/w", "/w"));
    try t.expectEqualStrings("a.rs", displayPath("/a.rs", "/"));
}

test "status, deps and messages as text" {
    var out: Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    const w = &out.writer;
    _ = try writeReply(w, .{ .status = .{
        .root = "/w",
        .index = .{ .state = "scanning", .done = 3, .total = 10, .files = 3, .definitions = 7, .edges = 0, .generation = 2, .disk_bytes = 1536, .last_error = "boom" },
        .lsp = &.{.{ .language = "rust", .command = "rust-analyzer", .state = "running", .restarts = 1, .pending_requests = 2, .last_error = null }},
        .capture = .{ .records = 4, .bytes = 100 },
    } }, false, "/");
    _ = try writeReply(w, .{ .status = .{ .root = null, .index = null, .lsp = &.{}, .capture = null } }, false, "/");
    // No progress once idle.
    _ = try writeReply(w, .{ .status = .{ .root = null, .index = .{ .state = "idle", .done = 10, .total = 10, .files = 10, .definitions = 0, .edges = 0, .generation = 1, .disk_bytes = 3 << 30, .last_error = null }, .lsp = &.{}, .capture = null } }, false, "/");
    _ = try writeReply(w, .{ .deps = &.{
        .{ .path = "/w/a.lua", .line = 0, .module = "m", .targets = &.{ "/w/m.lua", "/w/m/init.lua" }, .generation = 1 },
        .{ .path = "/w/a.lua", .line = 1, .module = "os", .targets = &.{}, .generation = 1 },
    } }, false, "/w");
    _ = try writeReply(w, .{ .messages = &.{.{ .seq = 7, .level = .warning, .source = "editor", .text = "hi", .timestamp_ms = 1, .show = true }} }, false, "/");
    _ = try writeReply(w, .{ .messages = &.{.{ .seq = 7, .level = .warning, .source = "editor", .text = "hi", .timestamp_ms = 1, .show = true }} }, true, "/");
    try t.expectEqualStrings(
        \\root: /w
        \\index: scanning 3/10, 3 files, 7 definitions, 0 edges, generation 2, 1.5 KiB on disk
        \\index error: boom
        \\lsp rust: running (rust-analyzer), 1 restarts, 2 pending
        \\capture: 4 records, 100 B
        \\index: off
        \\lsp: none running
        \\capture: off
        \\index: idle, 10 files, 0 definitions, 0 edges, generation 1, 3.0 GiB on disk
        \\lsp: none running
        \\capture: off
        \\a.lua:1:1: m -> m.lua, m/init.lua
        \\a.lua:2:1: os
        \\7 warning editor: hi
        \\{"seq":7,"level":"warning","source":"editor","text":"hi","timestamp_ms":1}
        \\
    , out.written());
}
