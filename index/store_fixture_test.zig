//! Replays the store operations `crates/editor_index/tests/zig_fixtures.rs` ran against the
//! Rust SQLite store (`testdata/index/store.jsonl`), and checks every read after every step.

const std = @import("std");
const t = std.testing;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Stringify = std.json.Stringify;
const testdata = @import("../testdata.zig");
const lang = @import("lang.zig");
const store = @import("store.zig");

fn int(comptime T: type, v: Value) T {
    return @intCast(v.integer);
}

fn hashOf(v: Value) u64 {
    return std.fmt.parseInt(u64, v.string, 10) catch unreachable;
}

fn optString(v: Value) ?[]const u8 {
    return if (v == .null) null else v.string;
}

fn spanOf(v: Value) lang.Span {
    const a = v.array.items;
    return .{ .line = int(u32, a[0]), .col = int(u32, a[1]), .end_line = int(u32, a[2]), .end_col = int(u32, a[3]) };
}

fn siteOf(v: Value) store.Site {
    const a = v.array.items;
    return .{ .path = a[0].string, .span = spanOf(a[1]), .hash = hashOf(a[2]) };
}

fn kindOf(v: Value) lang.SymbolKind {
    return lang.SymbolKind.fromName(v.string).?;
}

fn edgeKindOf(v: Value) store.EdgeKind {
    return std.meta.stringToEnum(store.EdgeKind, v.string).?;
}

fn tierOf(v: Value) ?store.Tier {
    return if (v == .null) null else std.meta.stringToEnum(store.Tier, v.string).?;
}

fn edgeOf(v: Value) store.Edge {
    const a = v.array.items;
    return .{ .kind = edgeKindOf(a[0]), .name = a[1].string, .def = siteOf(a[2]), .site = siteOf(a[3]) };
}

fn writeSpan(w: *Stringify, s: lang.Span) !void {
    try w.write([_]u32{ s.line, s.col, s.end_line, s.end_col });
}

fn writeFile(w: *Stringify, f: ?store.FileState) !void {
    const s = f orelse return w.write(null);
    try w.beginArray();
    try w.write(s.id);
    try w.write(s.path);
    try w.write(s.mtime_ns);
    try w.write(s.size);
    try w.print("\"{d}\"", .{s.hash});
    try w.write(@tagName(s.tier));
    try w.write(s.lang);
    try w.endArray();
}

fn writeDefs(w: *Stringify, defs: []const store.DefRow) !void {
    try w.beginArray();
    for (defs) |d| {
        try w.beginArray();
        try w.write(d.file_id);
        try w.write(d.path);
        try w.write(d.name);
        try w.write(d.kind.name());
        try writeSpan(w, d.span);
        try w.endArray();
    }
    try w.endArray();
}

fn writeImports(w: *Stringify, rows: []const store.ImportRow) !void {
    try w.beginArray();
    for (rows) |i| {
        try w.beginArray();
        try w.write(i.file_id);
        try w.write(i.path);
        try w.write(i.module);
        try w.write(i.key);
        try w.write(i.target);
        try w.write(i.line);
        try w.endArray();
    }
    try w.endArray();
}

fn writeSite(w: *Stringify, s: store.Site) !void {
    try w.beginArray();
    try w.write(s.path);
    try writeSpan(w, s.span);
    try w.print("\"{d}\"", .{s.hash});
    try w.endArray();
}

fn writeEdges(w: *Stringify, edges: []const store.Edge) !void {
    try w.beginArray();
    for (edges) |e| {
        try w.beginArray();
        try w.write(@tagName(e.kind));
        try w.write(e.name);
        try writeSite(w, e.def);
        try writeSite(w, e.site);
        try w.endArray();
    }
    try w.endArray();
}

const NameList = struct {
    arena: Allocator,
    items: std.ArrayList(struct { u32, []const u8 }) = .empty,

    fn add(l: *NameList, id: u32, name: []const u8) void {
        l.items.append(l.arena, .{ id, l.arena.dupe(u8, name) catch unreachable }) catch unreachable;
    }

    fn write(l: *const NameList, w: *Stringify) !void {
        try w.beginArray();
        for (l.items.items) |n| {
            try w.beginArray();
            try w.write(n[0]);
            try w.write(n[1]);
            try w.endArray();
        }
        try w.endArray();
    }
};

fn fileLess(_: void, a: store.FileState, b: store.FileState) bool {
    return std.mem.order(u8, a.path, b.path) == .lt;
}

/// Answers the reads the generator recorded, with its arguments, as the generator writes them.
fn readsJson(arena: Allocator, out: *std.Io.Writer, s: *store.Store, r: *store.Reader, want: Value) !void {
    var w: Stringify = .{ .writer = out };
    const args = want.object;
    try w.beginObject();

    try w.objectField("generation");
    try w.write(try r.generation());

    try w.objectField("file_states");
    const states = try s.fileStates(arena);
    std.mem.sort(store.FileState, states, {}, fileLess);
    try w.beginArray();
    for (states) |f| try writeFile(&w, f);
    try w.endArray();

    var names: NameList = .{ .arena = arena };
    try s.forEachName(&names, NameList.add);
    try w.objectField("for_each_name");
    try names.write(&w);

    {
        const a = args.get("defs_for_names").?.array.items;
        var ids: std.ArrayList(u32) = .empty;
        for (a[0].array.items) |v| try ids.append(arena, int(u32, v));
        var kinds: std.ArrayList(lang.SymbolKind) = .empty;
        for (a[1].array.items) |v| try kinds.append(arena, kindOf(v));
        const limit = int(usize, a[2]);
        try w.objectField("defs_for_names");
        try w.beginArray();
        try w.write(ids.items);
        try w.write(a[1]);
        try w.write(limit);
        try writeDefs(&w, try r.defsForNames(arena, ids.items, kinds.items, limit));
        try w.endArray();
    }
    {
        const path = args.get("defs_in_file").?.array.items[0].string;
        try w.objectField("defs_in_file");
        try w.beginArray();
        try w.write(path);
        try writeDefs(&w, try r.defsInFile(arena, path));
        try w.endArray();
    }
    {
        const id = int(u32, args.get("refs_of_file").?.array.items[0]);
        try w.objectField("refs_of_file");
        try w.beginArray();
        try w.write(id);
        try w.beginArray();
        for (try r.refsOfFile(arena, id)) |e| {
            try w.beginArray();
            try w.write(e.name_id);
            try w.write(e.kind.name());
            try w.write(e.line);
            try w.write(e.col);
            try w.endArray();
        }
        try w.endArray();
        try w.endArray();
    }
    {
        const path = args.get("file").?.array.items[0].string;
        try w.objectField("file");
        try w.beginArray();
        try w.write(path);
        try writeFile(&w, try r.file(arena, path));
        try w.endArray();
    }
    {
        const id = int(u32, args.get("file_by_id").?.array.items[0]);
        try w.objectField("file_by_id");
        try w.beginArray();
        try w.write(id);
        try writeFile(&w, try r.fileById(arena, id));
        try w.endArray();
    }
    {
        const module = args.get("files_with_module").?.array.items[0].string;
        try w.objectField("files_with_module");
        try w.beginArray();
        try w.write(module);
        try w.write(try r.filesWithModule(arena, module));
        try w.endArray();
    }
    {
        const path = args.get("imports_of").?.array.items[0].string;
        try w.objectField("imports_of");
        try w.beginArray();
        try w.write(path);
        try writeImports(&w, try r.importsOf(arena, path));
        try w.endArray();
    }
    {
        const a = args.get("importers").?.array.items;
        var keys: std.ArrayList([]const u8) = .empty;
        for (a[0].array.items) |v| try keys.append(arena, v.string);
        try w.objectField("importers");
        try w.beginArray();
        try w.write(keys.items);
        try w.write(a[1].string);
        try writeImports(&w, try r.importers(arena, keys.items, a[1].string));
        try w.endArray();
    }
    inline for (.{ "edges_for_def", "edges_at_site" }) |field| {
        const a = args.get(field).?.array.items;
        const probe = siteOf(a[0]);
        const kind = edgeKindOf(a[1]);
        const f = if (comptime std.mem.eql(u8, field, "edges_for_def")) store.Reader.edgesForDef else store.Reader.edgesAtSite;
        try w.objectField(field);
        try w.beginArray();
        try writeSite(&w, probe);
        try w.write(@tagName(kind));
        try writeEdges(&w, try f(r, arena, probe.path, probe.span.line, probe.span.col, kind));
        try w.endArray();
    }
    {
        const name = args.get("name_id").?.array.items[0].string;
        try w.objectField("name_id");
        try w.beginArray();
        try w.write(name);
        try w.write(try r.nameId(name));
        try w.endArray();
    }
    {
        const a = args.get("names_like").?.array.items;
        const limit = int(usize, a[2]);
        try w.objectField("names_like");
        try w.beginArray();
        try w.write(a[0].string);
        try w.write(a[1].bool);
        try w.write(limit);
        try w.beginArray();
        for (try r.namesLike(arena, a[0].string, a[1].bool, limit)) |n| {
            try w.beginArray();
            try w.write(n.id);
            try w.write(n.name);
            try w.endArray();
        }
        try w.endArray();
        try w.endArray();
    }

    var all: NameList = .{ .arena = arena };
    try r.allNames(&all, NameList.add);
    try w.objectField("all_names");
    try all.write(&w);

    const stats = try r.stats();
    try w.objectField("stats");
    try w.write([_]u64{ stats.files, stats.defs, stats.edges });
    try w.endObject();
}

fn sameKey(a: store.Edge, b: store.Edge) bool {
    return a.kind == b.kind and std.mem.eql(u8, a.def.path, b.def.path) and a.def.span.line == b.def.span.line and
        a.def.span.col == b.def.span.col and std.mem.eql(u8, a.site.path, b.site.path) and
        a.site.span.line == b.site.span.line and a.site.span.col == b.site.span.col;
}

/// The SCIP symbols Rust computed for `edges`, and stored in the column no read returns.
fn expectSymbols(arena: Allocator, s: *store.Store, edges: []const store.Edge, symbols: []const Value) !void {
    try t.expectEqual(edges.len, symbols.len);
    const st = try s.conn.prepare("SELECT symbol FROM edges WHERE kind = ?1 AND def_path = ?2 AND def_line = ?3 AND def_col = ?4 AND site_path = ?5 AND site_line = ?6 AND site_col = ?7");
    defer st.deinit();
    for (edges, symbols, 0..) |edge, want, i| {
        try t.expectEqualStrings(want.string, store.scipSymbol(arena, edge.def.path, edge.name));
        // A later edge with the same key replaced this one.
        if (for (edges[i + 1 ..]) |later| {
            if (sameKey(edge, later)) break true;
        } else false) continue;
        try st.bind(&.{
            .{ .int = @backingInt(edge.kind) }, .{ .text = edge.def.path },  .{ .int = edge.def.span.line },
            .{ .int = edge.def.span.col },      .{ .text = edge.site.path }, .{ .int = edge.site.span.line },
            .{ .int = edge.site.span.col },
        });
        try t.expect(try st.step());
        try t.expectEqualStrings(want.string, st.text(0));
    }
}

/// Applies one recorded operation; for a commit, writes its outcome as the generator does.
fn apply(arena: Allocator, out: *std.Io.Writer, s: *store.Store, op: Value) !void {
    const o = op.object;
    if (o.get("clear")) |_| return s.clear();
    if (o.get("edges")) |e| {
        var edges: std.ArrayList(store.Edge) = .empty;
        for (e.object.get("edges").?.array.items) |v| try edges.append(arena, edgeOf(v));
        var replace: std.ArrayList(store.Replace) = .empty;
        for (e.object.get("replace").?.array.items) |v| try replace.append(arena, .{ .kind = edgeKindOf(v.array.items[0]), .site = siteOf(v.array.items[1]) });
        try s.writeEdges(arena, edges.items, replace.items);
        return expectSymbols(arena, s, edges.items, e.object.get("symbols").?.array.items);
    }
    const c = o.get("commit").?.object;
    const B = store.WriteBatch;
    var names: std.ArrayList(B.Name) = .empty;
    for (c.get("names").?.array.items) |v| try names.append(arena, .{ .id = int(u32, v.array.items[0]), .name = v.array.items[1].string });
    var upserts: std.ArrayList(store.FileWrite) = .empty;
    for (c.get("upserts").?.array.items) |v| {
        const u = v.object;
        var defs: std.ArrayList(store.FileWrite.Def) = .empty;
        for (u.get("defs").?.array.items) |d| try defs.append(arena, .{ .name_id = int(u32, d.array.items[0]), .kind = kindOf(d.array.items[1]), .span = spanOf(d.array.items[2]) });
        var refs: std.ArrayList(store.RefEntry) = .empty;
        for (u.get("refs").?.array.items) |d| try refs.append(arena, .{ .name_id = int(u32, d.array.items[0]), .kind = kindOf(d.array.items[1]), .line = int(u32, d.array.items[2]), .col = int(u32, d.array.items[3]) });
        var imports: std.ArrayList(store.FileWrite.Import) = .empty;
        for (u.get("imports").?.array.items) |d| try imports.append(arena, .{ .module = d.array.items[0].string, .key = d.array.items[1].string, .target = optString(d.array.items[2]), .line = int(u32, d.array.items[3]) });
        try upserts.append(arena, .{
            .path = u.get("path").?.string,
            .mtime_ns = int(i64, u.get("mtime_ns").?),
            .size = int(u64, u.get("size").?),
            .hash = hashOf(u.get("hash").?),
            .tier = tierOf(u.get("tier").?),
            .lang = optString(u.get("lang").?),
            .module = optString(u.get("module").?),
            .defs = defs.items,
            .refs = refs.items,
            .imports = imports.items,
        });
    }
    var touches: std.ArrayList(B.Touch) = .empty;
    for (c.get("touches").?.array.items) |v| try touches.append(arena, .{ .path = v.array.items[0].string, .mtime_ns = int(i64, v.array.items[1]) });
    var removes: std.ArrayList([]const u8) = .empty;
    for (c.get("removes").?.array.items) |v| try removes.append(arena, v.string);
    const batch: B = .{ .names = names.items, .upserts = upserts.items, .touches = touches.items, .removes = removes.items };
    const outcome = try s.commit(arena, &batch);

    var w: Stringify = .{ .writer = out };
    try w.beginObject();
    try w.objectField("generation");
    try w.write(outcome.generation);
    try w.objectField("inserted");
    try w.beginArray();
    for (outcome.inserted) |i| {
        try w.beginArray();
        try w.write(i.path);
        try w.write(i.id);
        try w.endArray();
    }
    try w.endArray();
    try w.objectField("removed");
    try w.write(outcome.removed);
    try w.endObject();
}

fn expectJson(arena: Allocator, got_text: []const u8, want: Value, case: usize, step: usize, what: []const u8) !void {
    const got = try std.json.parseFromSliceLeaky(Value, arena, got_text, .{});
    if (testdata.jsonEql(got, want)) return;
    var want_text: std.Io.Writer.Allocating = .init(arena);
    try Stringify.value(want, .{}, &want_text.writer);
    std.debug.print("case {d} step {d} {s}\n got {s}\nwant {s}\n", .{ case, step, what, got_text, want_text.written() });
    return error.StoreMismatch;
}

test "the SQLite store answers as the Rust one" {
    const gpa = t.allocator;
    var lines = testdata.lines(testdata.index_store);
    var n: usize = 0;
    var steps: usize = 0;
    while (lines.next()) |line| : (n += 1) {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const case = try std.json.parseFromSliceLeaky(Value, arena, line, .{});

        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try tmp.dir.realPathFileAlloc(t.io, ".", arena);
        const db = try std.fs.path.join(arena, &.{ dir, "index.db" });
        var s = (try store.openWriter(t.io, db)).?;
        defer s.deinit();
        var r = try store.openReader(db, false);
        defer r.deinit();

        for (case.object.get("steps").?.array.items, 0..) |step, i| {
            steps += 1;
            const op = step.object.get("op").?;
            var out: std.Io.Writer.Allocating = .init(arena);
            try apply(arena, &out.writer, &s, op);
            if (op.object.get("outcome")) |want| try expectJson(arena, out.written(), want, n, i, "outcome");

            var reads: std.Io.Writer.Allocating = .init(arena);
            const want = step.object.get("reads").?;
            try readsJson(arena, &reads.writer, &s, &r, want);
            try expectJson(arena, reads.written(), want, n, i, "reads");
        }
    }
    try t.expect(n >= 12 and steps >= 300);
}

test "openWriter creates the database private, and rejects another schema" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const gpa = t.allocator;
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", gpa);
    defer gpa.free(dir);
    const db = try std.fs.path.join(gpa, &.{ dir, "index.db" });
    defer gpa.free(db);
    {
        var s = (try store.openWriter(t.io, db)).?;
        defer s.deinit();
        try t.expect(s.quickCheck());
        try t.expectEqual(0, try s.generation());
    }
    const st = try tmp.dir.statFile(t.io, "index.db", .{});
    try t.expectEqual(0o600, st.permissions.toMode() & 0o777);
    // Reopening keeps it.
    {
        var s = (try store.openWriter(t.io, db)).?;
        s.deinit();
    }
    // Another schema version: the writer refuses it, and so does a reader.
    {
        var s = (try store.openWriter(t.io, db)).?;
        defer s.deinit();
        try s.conn.exec("UPDATE meta SET value = 99 WHERE key='schema_version'");
    }
    try t.expectEqual(null, try store.openWriter(t.io, db));
    try t.expectError(error.SchemaMismatch, store.openReader(db, true));

    // Not a database at all.
    try tmp.dir.writeFile(t.io, .{ .sub_path = "junk.db", .data = "SQLite format 3 is not what this file holds; it is plain text long enough to look like a header page and then some more text after it." });
    const junk = try std.fs.path.join(gpa, &.{ dir, "junk.db" });
    defer gpa.free(junk);
    try t.expectEqual(null, try store.openWriter(t.io, junk));
}
