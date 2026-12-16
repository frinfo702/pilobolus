//! All configured language servers: routes document changes and requests to the server of
//! each file's language, and reads answers into byte points. Port of `LspManager` in
//! `crates/editor_lsp/src/manager.rs`; the servers themselves are in `supervisor.zig`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const rope_mod = @import("../rope/rope.zig");
const query_types = @import("../protocol/query.zig");
const wire = @import("wire.zig");
const protocol = @import("protocol.zig");
const sup = @import("supervisor.zig");

const Rope = rope_mod.Rope;
const Point = rope_mod.Point;
const field = @import("proc.zig").field;

/// Maps a path to the language of the server that covers it. The name it returns must live
/// as long as the manager.
pub const LanguageOf = struct {
    ctx: ?*anyopaque = null,
    func: *const fn (ctx: ?*anyopaque, path: []const u8) ?[]const u8,
};

pub const Config = struct {
    /// The workspace root; server roots are found between a file and it.
    root: []const u8,
    timeout_ms: u64,
    max_restarts: u32,
    /// Borrowed: they must outlive the manager.
    servers: []const sup.ServerSpec,
    language_of: LanguageOf,
};

/// A location in byte points.
pub const Location = struct {
    path: []const u8,
    start: Point,
    end: Point,
};

pub const Symbol = struct {
    name: []const u8,
    /// Kind named as the index names kinds (`function`, `class`, …).
    kind: []const u8,
    location: Location,
    container: ?[]const u8 = null,
};

/// A single text edit returned by `textDocument/formatting`, in byte points.
pub const TextEdit = struct {
    start: Point,
    end: Point,
    new_text: []const u8,
};

/// One completion entry, as `textDocument/completion` described it.
pub const CompletionItem = protocol.CompletionItem;

/// An answer, or why there is none.
pub fn Result(comptime T: type) type {
    return union(enum) { ok: T, err: []const u8 };
}

pub const Manager = struct {
    gpa: Allocator,
    shared: sup.Shared,
    slots: []sup.Slot,
    language_of: LanguageOf,
    doc_lock: Io.Mutex = .init,
    /// The slot each open document was sent to.
    doc_slot: std.AutoHashMapUnmanaged(sup.DocKey, usize) = .empty,

    /// On the heap: the slots point at its shared state.
    pub fn create(gpa: Allocator, io: Io, config: Config, events: sup.Events) *Manager {
        const m = gpa.create(Manager) catch oom();
        m.* = .{
            .gpa = gpa,
            .shared = .{
                .gpa = gpa,
                .io = io,
                .root = config.root,
                .timeout_ms = config.timeout_ms,
                .max_restarts = config.max_restarts,
                .events = events,
            },
            .slots = gpa.alloc(sup.Slot, config.servers.len) catch oom(),
            .language_of = config.language_of,
        };
        for (m.slots, config.servers) |*s, spec| s.* = .init(spec, &m.shared);
        return m;
    }

    /// Stops every server and frees the manager.
    pub fn destroy(m: *Manager) void {
        m.shutdown();
        for (m.slots) |*s| s.deinit();
        m.gpa.free(m.slots);
        m.doc_slot.deinit(m.gpa);
        m.shared.deinit();
        m.gpa.destroy(m);
    }

    /// The last server of `language`, as Rust's map from languages keeps the last insert.
    fn slotOfLanguage(m: *Manager, language: []const u8) ?usize {
        var i = m.slots.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, m.slots[i].spec.language, language)) return i;
        }
        return null;
    }

    pub fn hasLanguage(m: *Manager, language: []const u8) bool {
        return m.slotOfLanguage(language) != null;
    }

    /// Forwards document changes to the servers of their languages (starting them lazily),
    /// taking `events`. Only queue pushes: cheap enough for the input path.
    pub fn sync(m: *Manager, events: []sup.DocSync) void {
        m.doc_lock.lockUncancelable(m.shared.io);
        defer m.doc_lock.unlock(m.shared.io);
        for (events) |*ev| {
            const slot: ?usize = switch (ev.*) {
                .open => |o| blk: {
                    const i = m.slotOfLanguage(o.language) orelse break :blk null;
                    m.doc_slot.put(m.gpa, o.doc, i) catch oom();
                    break :blk i;
                },
                .change => |c| m.doc_slot.get(c.doc),
                .save => |doc| m.doc_slot.get(doc),
                .close => |doc| if (m.doc_slot.fetchRemove(doc)) |kv| kv.value else null,
            };
            if (slot) |i| m.slots[i].sync(ev.*) else ev.deinit(m.gpa);
        }
    }

    fn slotForPath(m: *Manager, path: []const u8) ?usize {
        const language = m.language_of.func(m.language_of.ctx, path) orelse return null;
        return m.slotOfLanguage(language);
    }

    /// Sends a request to the server of `slot` and waits for its answer, which `read` turns
    /// into a `T` in `arena`.
    fn ask(m: *Manager, comptime T: type, arena: Allocator, slot: usize, method: []const u8, params: sup.Params, read: anytype) Result(T) {
        const o = m.slots[slot].request(arena, method, params);
        defer o.deinit();
        return switch (o.result) {
            .ok => |v| .{ .ok = read.of(m, arena, slot, v) },
            .err => |e| .{ .err = arena.dupe(u8, e) catch oom() },
        };
    }

    /// A request about `path` passed through as is, its answer copied into `arena`;
    /// null when no server covers it.
    pub fn rawRequest(m: *Manager, arena: Allocator, path: []const u8, method: []const u8, params: Value) ?Result(Value) {
        const slot = m.slotForPath(path) orelse return null;
        return m.ask(Value, arena, slot, method, .{ .raw = params }, struct {
            fn of(_: *Manager, a: Allocator, _: usize, v: Value) Value {
                return sup.cloneValue(a, v);
            }
        });
    }

    /// The position encoding of the server covering `path` (for raw requests).
    pub fn encodingFor(m: *Manager, path: []const u8) ?wire.Encoding {
        const slot = m.slotForPath(path) orelse return null;
        return m.slots[slot].encoding();
    }

    /// `textDocument/definition`, `typeDefinition`, `implementation` or `references` at a
    /// byte point.
    pub fn locations(m: *Manager, arena: Allocator, method: []const u8, path: []const u8, point: Point) ?Result([]Location) {
        const slot = m.slotForPath(path) orelse return null;
        const extra: Value = if (std.mem.eql(u8, method, "textDocument/references"))
            (std.json.parseFromSliceLeaky(Value, arena, "{\"context\":{\"includeDeclaration\":false}}", .{}) catch oom())
        else
            .null;
        return m.ask([]Location, arena, slot, method, .{ .at = .{ .path = path, .point = point, .extra = extra } }, struct {
            fn of(mm: *Manager, a: Allocator, s: usize, v: Value) []Location {
                var texts: Texts = .{ .shared = &mm.shared };
                defer texts.deinit();
                return parseLocations(a, mm.slots[s].encoding(), &texts, v);
            }
        });
    }

    pub fn documentSymbols(m: *Manager, arena: Allocator, path: []const u8) ?Result([]Symbol) {
        const slot = m.slotForPath(path) orelse return null;
        const o = m.slots[slot].request(arena, "textDocument/documentSymbol", .{ .doc = .{ .path = path } });
        defer o.deinit();
        return switch (o.result) {
            .ok => |v| blk: {
                var texts: Texts = .{ .shared = &m.shared };
                defer texts.deinit();
                break :blk .{ .ok = parseSymbols(arena, m.slots[slot].encoding(), &texts, v, path) };
            },
            .err => |e| .{ .err = arena.dupe(u8, e) catch oom() },
        };
    }

    pub fn hover(m: *Manager, arena: Allocator, path: []const u8, point: Point) ?Result([]const []const u8) {
        const slot = m.slotForPath(path) orelse return null;
        return m.ask([]const []const u8, arena, slot, "textDocument/hover", .{ .at = .{ .path = path, .point = point } }, struct {
            fn of(_: *Manager, a: Allocator, _: usize, v: Value) []const []const u8 {
                const lines = protocol.hoverLines(a, v);
                // The lines point into the answer, which is released after this.
                const out = a.alloc([]const u8, lines.len) catch oom();
                for (out, lines) |*o, l| o.* = a.dupe(u8, l) catch oom();
                return out;
            }
        });
    }

    /// `textDocument/completion` at a byte point, in `arena`.
    pub fn completion(m: *Manager, arena: Allocator, path: []const u8, point: Point) ?Result([]CompletionItem) {
        const slot = m.slotForPath(path) orelse return null;
        var context: std.json.ObjectMap = .empty;
        context.put(arena, "triggerKind", .{ .integer = 1 }) catch oom();
        var extra: std.json.ObjectMap = .empty;
        extra.put(arena, "context", .{ .object = context }) catch oom();
        return m.ask([]protocol.CompletionItem, arena, slot, "textDocument/completion", .{ .at = .{
            .path = path,
            .point = point,
            .extra = .{ .object = extra },
        } }, struct {
            fn of(_: *Manager, a: Allocator, _: usize, v: Value) []protocol.CompletionItem {
                return protocol.completionItems(a, v);
            }
        });
    }

    /// `textDocument/formatting` for `path`, returning byte-point edits in `arena`.
    pub fn format(m: *Manager, arena: Allocator, path: []const u8, tab_size: u32, insert_spaces: bool) ?Result([]TextEdit) {
        const slot = m.slotForPath(path) orelse return null;
        const uri = wire.pathToUri(arena, path) catch oom();
        var td: std.json.ObjectMap = .empty;
        td.put(arena, "uri", .{ .string = uri }) catch oom();
        var opts: std.json.ObjectMap = .empty;
        opts.put(arena, "tabSize", .{ .integer = @intCast(tab_size) }) catch oom();
        opts.put(arena, "insertSpaces", .{ .bool = insert_spaces }) catch oom();
        var params: std.json.ObjectMap = .empty;
        params.put(arena, "textDocument", .{ .object = td }) catch oom();
        params.put(arena, "options", .{ .object = opts }) catch oom();
        const o = m.slots[slot].request(arena, "textDocument/formatting", .{ .raw = .{ .object = params } });
        defer o.deinit();
        return switch (o.result) {
            .ok => |v| blk: {
                var texts: Texts = .{ .shared = &m.shared };
                defer texts.deinit();
                break :blk .{ .ok = parseTextEdits(arena, m.slots[slot].encoding(), &texts, path, v) };
            },
            .err => |e| .{ .err = arena.dupe(u8, e) catch oom() },
        };
    }

    /// `workspace/symbol` from every running server; null when none runs.
    pub fn workspaceSymbols(m: *Manager, arena: Allocator, query: []const u8) ?Result([]Symbol) {
        var out: std.ArrayList(Symbol) = .empty;
        var last_err: ?[]const u8 = null;
        var any = false;
        for (m.slots, 0..) |*s, i| {
            if (s.state() != .running) continue;
            any = true;
            var params: std.json.ObjectMap = .empty;
            params.put(arena, "query", .{ .string = query }) catch oom();
            switch (m.ask([]Symbol, arena, i, "workspace/symbol", .{ .raw = .{ .object = params } }, struct {
                fn of(mm: *Manager, a: Allocator, si: usize, v: Value) []Symbol {
                    var texts: Texts = .{ .shared = &mm.shared };
                    defer texts.deinit();
                    return parseSymbols(a, mm.slots[si].encoding(), &texts, v, null);
                }
            })) {
                .ok => |syms| out.appendSlice(arena, syms) catch oom(),
                .err => |e| last_err = e,
            }
        }
        if (!any) return null;
        if (last_err) |e| if (out.items.len == 0) return .{ .err = e };
        return .{ .ok = out.items };
    }

    /// Every server's status, in configuration order.
    pub fn status(m: *Manager, arena: Allocator) []query_types.LspStatusReport {
        const out = arena.alloc(query_types.LspStatusReport, m.slots.len) catch oom();
        for (out, m.slots) |*o, *s| o.* = s.report(arena);
        return out;
    }

    /// Stops every server (politely, then by force) and waits for the supervisors.
    pub fn shutdown(m: *Manager) void {
        for (m.slots) |*s| s.shutdown();
    }
};

/// Texts to convert a path's positions with: the open document's, else the file's, each
/// read once per answer.
const Texts = struct {
    shared: *sup.Shared,
    ropes: std.StringHashMapUnmanaged(?Rope) = .empty,

    fn get(x: *Texts, path: []const u8) ?*const Rope {
        const gpa = x.shared.gpa;
        const e = x.ropes.getOrPut(gpa, path) catch oom();
        if (!e.found_existing) {
            e.key_ptr.* = gpa.dupe(u8, path) catch oom();
            e.value_ptr.* = x.shared.openText(path) orelse readRope(gpa, x.shared.io, path);
        }
        return if (e.value_ptr.*) |*r| r else null;
    }

    fn deinit(x: *Texts) void {
        const gpa = x.shared.gpa;
        var it = x.ropes.iterator();
        while (it.next()) |kv| {
            gpa.free(kv.key_ptr.*);
            if (kv.value_ptr.*) |*r| r.deinit(gpa);
        }
        x.ropes.deinit(gpa);
    }
};

fn readRope(gpa: Allocator, io: Io, path: []const u8) ?Rope {
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited) catch return null;
    defer gpa.free(bytes);
    // As `read_to_string`, which fails on text that is not UTF-8.
    if (!std.unicode.utf8ValidateSlice(bytes)) return null;
    return Rope.fromSlice(gpa, bytes);
}

/// The location of `range` in `uri`, in byte points; the range's positions taken as is when
/// the file cannot be read.
fn locationOf(a: Allocator, enc: wire.Encoding, texts: *Texts, uri: []const u8, range: Value) ?Location {
    const path = (wire.uriToPath(a, uri) catch oom()) orelse return null;
    const rope = texts.get(path);
    const P = struct {
        fn at(e: wire.Encoding, r: ?*const Rope, pos: ?Value) ?Point {
            const p = pos orelse return null;
            if (r) |x| return e.fromLsp(x, p);
            return .init(u32Of(field(p, "line")) orelse return null, u32Of(field(p, "character")) orelse return null);
        }
    };
    return .{
        .path = path,
        .start = P.at(enc, rope, field(range, "start")) orelse return null,
        .end = P.at(enc, rope, field(range, "end")) orelse return null,
    };
}

fn u32Of(v: ?Value) ?u32 {
    const x = v orelse return null;
    if (x != .integer) return null;
    return std.math.cast(u32, x.integer);
}

fn stringOf(v: ?Value) ?[]const u8 {
    const x = v orelse return null;
    return if (x == .string) x.string else null;
}

/// `TextEdit[]` returned by `textDocument/formatting`, converted to byte points in `path`.
fn parseTextEdits(a: Allocator, enc: wire.Encoding, texts: *Texts, path: []const u8, v: Value) []TextEdit {
    var out: std.ArrayList(TextEdit) = .empty;
    if (v != .array) return out.items;
    const rope = texts.get(path);
    const P = struct {
        fn at(e: wire.Encoding, r: ?*const Rope, pos: ?Value) ?Point {
            const p = pos orelse return null;
            if (r) |x| return e.fromLsp(x, p);
            return .init(u32Of(field(p, "line")) orelse return null, u32Of(field(p, "character")) orelse return null);
        }
    };
    for (v.array.items) |item| {
        const range = field(item, "range") orelse continue;
        const new_text = stringOf(field(item, "newText")) orelse continue;
        const start = P.at(enc, rope, field(range, "start")) orelse continue;
        const end = P.at(enc, rope, field(range, "end")) orelse continue;
        out.append(a, .{
            .start = start,
            .end = end,
            .new_text = a.dupe(u8, new_text) catch oom(),
        }) catch oom();
    }
    return out.items;
}

/// `Location`s and `LocationLink`s (their selection range when they have one), as a list or
/// one alone.
fn parseLocations(a: Allocator, enc: wire.Encoding, texts: *Texts, v: Value) []Location {
    const items: []const Value = switch (v) {
        .array => |arr| arr.items,
        .object => (&v)[0..1],
        else => &.{},
    };
    var out: std.ArrayList(Location) = .empty;
    for (items) |item| {
        const loc = if (stringOf(field(item, "targetUri"))) |uri| blk: {
            const range = field(item, "targetSelectionRange") orelse field(item, "targetRange") orelse continue;
            break :blk locationOf(a, enc, texts, uri, range);
        } else blk: {
            const uri = stringOf(field(item, "uri")) orelse continue;
            break :blk locationOf(a, enc, texts, uri, field(item, "range") orelse continue);
        };
        if (loc) |l| out.append(a, l) catch oom();
    }
    return out.items;
}

/// `SymbolInformation`s and `WorkspaceSymbol`s (whose range may be missing), or
/// `DocumentSymbol`s of `doc` with their children, named in their parent.
fn parseSymbols(a: Allocator, enc: wire.Encoding, texts: *Texts, v: Value, doc: ?[]const u8) []Symbol {
    var out: std.ArrayList(Symbol) = .empty;
    if (v != .array) return out.items;
    const Walk = struct {
        a: Allocator,
        enc: wire.Encoding,
        texts: *Texts,
        doc: ?[]const u8,
        out: *std.ArrayList(Symbol),

        fn walk(w: @This(), item: Value, container: ?[]const u8) void {
            const name = stringOf(field(item, "name")) orelse return;
            const kind_code: u64 = if (field(item, "kind")) |k| (if (k == .integer and k.integer >= 0) @intCast(k.integer) else 0) else 0;
            const location = if (field(item, "location")) |loc| blk: {
                const uri = stringOf(field(loc, "uri")) orelse "";
                const zero: Value = std.json.parseFromSliceLeaky(Value, w.a, "{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":0}}", .{}) catch oom();
                break :blk locationOf(w.a, w.enc, w.texts, uri, field(loc, "range") orelse zero);
            } else blk: {
                const range = field(item, "selectionRange") orelse field(item, "range") orelse break :blk null;
                const d = w.doc orelse break :blk null;
                break :blk locationOf(w.a, w.enc, w.texts, wire.pathToUri(w.a, d) catch oom(), range);
            };
            if (location) |l| w.out.append(w.a, .{
                .name = w.a.dupe(u8, name) catch oom(),
                .kind = protocol.symbolKind(kind_code),
                .location = l,
                .container = if (stringOf(field(item, "containerName")) orelse container) |c| w.a.dupe(u8, c) catch oom() else null,
            }) catch oom();
            if (field(item, "children")) |children| if (children == .array) for (children.array.items) |c| w.walk(c, name);
        }
    };
    const w: Walk = .{ .a = a, .enc = enc, .texts = texts, .doc = doc, .out = &out };
    for (v.array.items) |item| w.walk(item, null);
    return out.items;
}

const t = std.testing;

fn noEvents() sup.Events {
    const S = struct {
        fn diagnostics(_: *anyopaque, _: []const u8, _: sup.FileDiagnostics) void {}
        fn message(_: *anyopaque, _: sup.MessageLevel, _: []const u8, _: []const u8, _: bool) void {}
        var ctx: u8 = 0;
    };
    return .{ .ctx = &S.ctx, .diagnostics = S.diagnostics, .message = S.message };
}

/// A text cache over a file holding `é😀x` and one that does not exist, for answers to parse.
const ParseFixture = struct {
    tmp: t.TmpDir,
    arena: std.heap.ArenaAllocator,
    shared: sup.Shared,
    texts: Texts,
    /// `file:///…/a.rs`, holding `é😀x`, and `file:///…/gone.rs`, missing.
    uri: []const u8,
    gone: []const u8,

    fn create() !*ParseFixture {
        const f = try t.allocator.create(ParseFixture);
        f.* = .{ .tmp = t.tmpDir(.{}), .arena = .init(t.allocator), .shared = undefined, .texts = undefined, .uri = undefined, .gone = undefined };
        const a = f.arena.allocator();
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = "a.rs", .data = "é😀x\n" });
        const root = try f.tmp.dir.realPathFileAlloc(t.io, ".", a);
        f.shared = .{ .gpa = t.allocator, .io = t.io, .root = root, .timeout_ms = 0, .max_restarts = 0, .events = noEvents() };
        f.texts = .{ .shared = &f.shared };
        f.uri = try wire.pathToUri(a, try std.fs.path.join(a, &.{ root, "a.rs" }));
        f.gone = try wire.pathToUri(a, try std.fs.path.join(a, &.{ root, "gone.rs" }));
        return f;
    }

    /// `template` with `A` replaced by the existing file's URI and `G` by the missing one's.
    fn json(f: *ParseFixture, template: []const u8) !Value {
        const a = f.arena.allocator();
        const with_a = try std.mem.replaceOwned(u8, a, template, "\"A\"", try std.fmt.allocPrint(a, "\"{s}\"", .{f.uri}));
        const with_g = try std.mem.replaceOwned(u8, a, with_a, "\"G\"", try std.fmt.allocPrint(a, "\"{s}\"", .{f.gone}));
        return std.json.parseFromSliceLeaky(Value, a, with_g, .{});
    }

    fn destroy(f: *ParseFixture) void {
        f.texts.deinit();
        f.shared.deinit();
        f.arena.deinit();
        f.tmp.cleanup();
        t.allocator.destroy(f);
    }
};

test "locations and links come in byte points" {
    const f = try ParseFixture.create();
    defer f.destroy();
    const a = f.arena.allocator();
    // UTF-16 column 3 is after `é😀` (1 + 2 units), byte 6; in a missing file, as is.
    const v = try f.json(
        \\[{"uri":"A","range":{"start":{"line":0,"character":1},"end":{"line":0,"character":3}}},
        \\ {"targetUri":"A","targetRange":{"start":{"line":0,"character":0},"end":{"line":1,"character":0}},
        \\  "targetSelectionRange":{"start":{"line":0,"character":3},"end":{"line":0,"character":4}}},
        \\ {"targetUri":"G","targetRange":{"start":{"line":2,"character":5},"end":{"line":2,"character":6}}},
        \\ {"uri":"A"}, {"range":{}}, 7]
    );
    const locs = parseLocations(a, .utf16, &f.texts, v);
    try t.expectEqual(3, locs.len);
    try t.expectEqual(Point.init(0, 2), locs[0].start);
    try t.expectEqual(Point.init(0, 6), locs[0].end);
    try t.expectEqual(Point.init(0, 6), locs[1].start);
    try t.expectEqual(Point.init(0, 7), locs[1].end);
    try t.expect(std.mem.endsWith(u8, locs[2].path, "/gone.rs"));
    try t.expectEqual(Point.init(2, 5), locs[2].start);
    // One location alone, in UTF-8 columns.
    const one = parseLocations(a, .utf8, &f.texts, try f.json(
        \\{"uri":"A","range":{"start":{"line":0,"character":2},"end":{"line":0,"character":6}}}
    ));
    try t.expectEqual(1, one.len);
    try t.expectEqual(Point.init(0, 6), one[0].end);
    try t.expectEqual(0, parseLocations(a, .utf8, &f.texts, .null).len);
}

test "symbols nest in their parents and default to the start of their file" {
    const f = try ParseFixture.create();
    defer f.destroy();
    const a = f.arena.allocator();
    const doc = (try wire.uriToPath(a, f.uri)).?;
    const nested = parseSymbols(a, .utf16, &f.texts, try f.json(
        \\[{"name":"Outer","kind":5,"range":{"start":{"line":0,"character":0},"end":{"line":1,"character":0}},
        \\  "selectionRange":{"start":{"line":0,"character":3},"end":{"line":0,"character":4}},
        \\  "children":[{"name":"inner","kind":6,"range":{"start":{"line":0,"character":1},"end":{"line":0,"character":3}}},
        \\              {"name":"named","kind":12,"containerName":"Elsewhere","range":{"start":{"line":0,"character":0},"end":{"line":0,"character":0}}}]},
        \\ {"kind":12}]
    ), doc);
    try t.expectEqual(3, nested.len);
    try t.expectEqualStrings("Outer", nested[0].name);
    try t.expectEqualStrings("class", nested[0].kind);
    try t.expectEqual(null, nested[0].container);
    // The selection range rather than the whole range.
    try t.expectEqual(Point.init(0, 6), nested[0].location.start);
    try t.expectEqualStrings("inner", nested[1].name);
    try t.expectEqualStrings("method", nested[1].kind);
    try t.expectEqualStrings("Outer", nested[1].container.?);
    try t.expectEqual(Point.init(0, 2), nested[1].location.start);
    try t.expectEqualStrings("Elsewhere", nested[2].container.?);
    // Without a document, document symbols have no location.
    try t.expectEqual(0, parseSymbols(a, .utf16, &f.texts, try f.json(
        \\[{"name":"x","kind":12,"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":0}}}]
    ), null).len);
    // Workspace symbols: a missing range is the start of the file.
    const ws = parseSymbols(a, .utf16, &f.texts, try f.json(
        \\[{"name":"w","kind":13,"location":{"uri":"A"}},
        \\ {"name":"v","kind":99,"location":{"uri":"G","range":{"start":{"line":4,"character":2},"end":{"line":4,"character":3}}}}]
    ), null);
    try t.expectEqual(2, ws.len);
    try t.expectEqualStrings("constant", ws[0].kind);
    try t.expectEqual(Point.init(0, 0), ws[0].location.start);
    try t.expectEqualStrings("other", ws[1].kind);
    try t.expectEqual(Point.init(4, 2), ws[1].location.start);
}
