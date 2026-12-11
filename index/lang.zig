//! Languages the index understands, and the tag and import extraction they drive. Port of
//! `crates/editor_index/src/lang.rs`.
//!
//! A language is a Tree-sitter grammar plus a `tags.scm` query (`@definition.*` and
//! `@reference.*` captures around a `@name`) and, optionally, an imports query (`@import`
//! captures). Adding a language means registering one more `LanguageSpec`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const syntax = @import("../core/syntax/syntax.zig");
const ts = @import("../core/syntax/ts.zig");
const query_ = @import("../core/syntax/query.zig");
const Query = query_.Query;
const QueryCursor = query_.QueryCursor;

const log = std.log.scoped(.index);

/// What a tag names, from the suffix of its `@definition.<kind>` / `@reference.<kind>`
/// capture. The order is the stored code.
pub const SymbolKind = enum(u8) {
    function,
    method,
    class,
    interface,
    module,
    macro,
    constant,
    variant,
    call,
    implementation,
    other,

    /// Maps a capture suffix (`class` in `@definition.class`) to a kind.
    pub fn fromCaptureSuffix(suffix: []const u8) SymbolKind {
        const table = [_]struct { []const u8, SymbolKind }{
            .{ "function", .function },             .{ "method", .method },
            .{ "class", .class },                   .{ "struct", .class },
            .{ "enum", .class },                    .{ "type", .class },
            .{ "interface", .interface },           .{ "trait", .interface },
            .{ "module", .module },                 .{ "namespace", .module },
            .{ "macro", .macro },                   .{ "constant", .constant },
            .{ "variable", .constant },             .{ "static", .constant },
            .{ "variant", .variant },               .{ "call", .call },
            .{ "implementation", .implementation },
        };
        for (table) |e| if (std.mem.eql(u8, e[0], suffix)) return e[1];
        return .other;
    }

    /// The name used in query filters and output.
    pub fn name(k: SymbolKind) []const u8 {
        return @tagName(k);
    }

    /// Parses a kind name as `name` prints it.
    pub fn fromName(s: []const u8) ?SymbolKind {
        return std.meta.stringToEnum(SymbolKind, s);
    }

    pub fn fromCode(code: i64) SymbolKind {
        if (code < 0 or code > @backingInt(SymbolKind.other)) return .other;
        return @fromBackingInt(@intCast(code));
    }
};

/// Whether a tag defines its name or refers to it.
pub const TagRole = enum { definition, reference };

/// A 0-based `(line, byte column)` range of a tag's name.
pub const Span = struct {
    line: u32 = 0,
    col: u32 = 0,
    end_line: u32 = 0,
    end_col: u32 = 0,

    pub fn order(a: Span, b: Span) std.math.Order {
        inline for (.{ "line", "col", "end_line", "end_col" }) |f| {
            const o = std.math.order(@field(a, f), @field(b, f));
            if (o != .eq) return o;
        }
        return .eq;
    }
};

/// One `@name` capture of a tags query.
pub const Tag = struct {
    name: []const u8,
    kind: SymbolKind,
    role: TagRole,
    span: Span,

    fn spanLessThan(_: void, a: Tag, b: Tag) bool {
        return Span.order(a.span, b.span) == .lt;
    }
};

/// One `@import` capture: a module path as written, with its line.
pub const Import = struct {
    module: []const u8,
    line: u32,
    /// Captured as `@import.relative`: names a module next to the importing file.
    relative: bool,
};

/// Names longer than this are not indexed (minified code, generated tables).
pub const max_name_bytes = 256;

/// Tags and imports of one file. Its strings are slices of the text it was extracted from.
pub const Extracted = struct {
    defs: []Tag = &.{},
    refs: []Tag = &.{},
    imports: []Import = &.{},
};

/// What `LanguageRegistry.register` needs to add a language.
pub const LanguageSpec = struct {
    name: []const u8,
    extensions: []const []const u8,
    language: *const ts.Language,
    tags_query: []const u8,
    imports_query: ?[]const u8 = null,
};

/// Per-thread parsing state for `TagLanguage.extract`.
pub const Scratch = struct {
    parser: *ts.Parser,
    cursor: QueryCursor,

    pub fn init(gpa: Allocator) Scratch {
        return .{ .parser = ts.ts_parser_new() orelse oom(), .cursor = .init(gpa) };
    }

    pub fn deinit(s: *Scratch) void {
        s.cursor.deinit();
        ts.ts_parser_delete(s.parser);
    }
};

/// A registered language with its queries compiled. Immutable, so threads share it.
pub const TagLanguage = struct {
    name: []const u8,
    language: *const ts.Language,
    tags: Query,
    name_capture: u32,
    /// Per capture index: the role and kind of `@definition.*` / `@reference.*` captures.
    roles: []const ?struct { TagRole, SymbolKind },
    imports: ?Imports,

    const Imports = struct { query: Query, plain: ?u32, relative: ?u32 };

    pub const CompileError = error{ NoNameCapture, NoImportCapture } || query_.Error;

    fn compile(gpa: Allocator, spec: LanguageSpec) CompileError!TagLanguage {
        var tags = Query.init(gpa, spec.language, spec.tags_query, null) catch |e| {
            log.warn("{s} tags query does not compile: {t}", .{ spec.name, e });
            return e;
        };
        errdefer tags.deinit(gpa);
        const name_capture = captureIndex(&tags, "name") orelse return error.NoNameCapture;
        const roles = try gpa.alloc(?struct { TagRole, SymbolKind }, tags.capture_names.len);
        errdefer gpa.free(roles);
        for (tags.capture_names, roles) |cap, *r| {
            r.* = if (std.mem.startsWith(u8, cap, "definition."))
                .{ .definition, .fromCaptureSuffix(cap["definition.".len..]) }
            else if (std.mem.startsWith(u8, cap, "reference."))
                .{ .reference, .fromCaptureSuffix(cap["reference.".len..]) }
            else
                null;
        }
        var imports: ?Imports = null;
        if (spec.imports_query) |src| {
            var q = Query.init(gpa, spec.language, src, null) catch |e| {
                log.warn("{s} imports query does not compile: {t}", .{ spec.name, e });
                return e;
            };
            errdefer q.deinit(gpa);
            const plain = captureIndex(&q, "import");
            const relative = captureIndex(&q, "import.relative");
            if (plain == null and relative == null) return error.NoImportCapture;
            imports = .{ .query = q, .plain = plain, .relative = relative };
        }
        const name_copy = try gpa.dupe(u8, spec.name);
        return .{
            .name = name_copy,
            .language = spec.language,
            .tags = tags,
            .name_capture = name_capture,
            .roles = roles,
            .imports = imports,
        };
    }

    fn deinit(l: *TagLanguage, gpa: Allocator) void {
        gpa.free(l.name);
        l.tags.deinit(gpa);
        gpa.free(l.roles);
        if (l.imports) |*i| i.query.deinit(gpa);
    }

    fn captureIndex(q: *const Query, name: []const u8) ?u32 {
        for (q.capture_names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return @intCast(i);
        return null;
    }

    /// Parses `text` and returns its tags and imports, allocated in `arena`; names and
    /// modules are slices of `text`.
    ///
    /// A name captured by several patterns (Rust's methods match both the method and the
    /// function pattern) is kept once, with the kind of the first pattern in the query.
    pub fn extract(l: *const TagLanguage, arena: Allocator, scratch: *Scratch, text: []const u8) Extracted {
        if (!ts.ts_parser_set_language(scratch.parser, l.language)) return .{};
        const tree = ts.ts_parser_parse_string(scratch.parser, null, text.ptr, @intCast(text.len)) orelse return .{};
        defer ts.ts_tree_delete(tree);
        const root = ts.ts_tree_root_node(tree);

        var defs: std.ArrayList(Tag) = .empty;
        var refs: std.ArrayList(Tag) = .empty;
        const Key = struct { start: u32, end: u32, is_def: bool };
        // The pattern index and list position of the tag kept for a name node and role.
        var seen: std.AutoHashMapUnmanaged(Key, struct { pattern: u16, idx: usize }) = .empty;
        defer seen.deinit(arena);

        var matches = scratch.cursor.matches(&l.tags, root, .{ .bytes = text });
        while (matches.next()) |m| {
            var name_node: ?ts.Node = null;
            var role: ?struct { TagRole, SymbolKind } = null;
            for (m.items()) |cap| {
                if (cap.index == l.name_capture) {
                    name_node = cap.node;
                } else if (cap.index < l.roles.len) {
                    if (l.roles[cap.index]) |r| role = r;
                }
            }
            const node = name_node orelse continue;
            const r = role orelse continue;
            const name = text[node.startByte()..node.endByte()];
            if (!std.unicode.utf8ValidateSlice(name)) continue;
            if (name.len == 0 or name.len > max_name_bytes) continue;
            const start = node.startPoint();
            const end = node.endPoint();
            const tag: Tag = .{
                .name = name,
                .kind = r[1],
                .role = r[0],
                .span = .{ .line = start.row, .col = start.column, .end_line = end.row, .end_col = end.column },
            };
            const key: Key = .{ .start = node.startByte(), .end = node.endByte(), .is_def = r[0] == .definition };
            const list = if (r[0] == .definition) &defs else &refs;
            const gop = seen.getOrPut(arena, key) catch oom();
            if (gop.found_existing) {
                if (m.pattern_index < gop.value_ptr.pattern) {
                    list.items[gop.value_ptr.idx] = tag;
                    gop.value_ptr.pattern = m.pattern_index;
                }
            } else {
                gop.value_ptr.* = .{ .pattern = m.pattern_index, .idx = list.items.len };
                list.append(arena, tag) catch oom();
            }
        }

        var imports: std.ArrayList(Import) = .empty;
        if (l.imports) |*imp| {
            var im = scratch.cursor.matches(&imp.query, root, .{ .bytes = text });
            while (im.next()) |m| {
                for (m.items()) |cap| {
                    const is_relative = imp.relative != null and cap.index == imp.relative.?;
                    const is_plain = imp.plain != null and cap.index == imp.plain.?;
                    if (!is_plain and !is_relative) continue;
                    const module = text[cap.node.startByte()..cap.node.endByte()];
                    if (!std.unicode.utf8ValidateSlice(module)) continue;
                    imports.append(arena, .{ .module = module, .line = cap.node.startPoint().row, .relative = is_relative }) catch oom();
                }
            }
        }
        std.mem.sort(Tag, defs.items, {}, Tag.spanLessThan);
        std.mem.sort(Tag, refs.items, {}, Tag.spanLessThan);
        return .{ .defs = defs.items, .refs = refs.items, .imports = imports.items };
    }
};

/// The languages the index knows, by name and by file extension.
pub const LanguageRegistry = struct {
    gpa: Allocator,
    langs: std.ArrayList(*TagLanguage) = .empty,
    /// Lowercase extension -> index into `langs`; keys owned.
    by_ext: std.StringHashMapUnmanaged(usize) = .empty,

    pub fn init(gpa: Allocator) LanguageRegistry {
        return .{ .gpa = gpa };
    }

    /// Rust, Lua and Python: every built-in language that has a tags query.
    pub fn builtin(gpa: Allocator) LanguageRegistry {
        var reg: LanguageRegistry = .init(gpa);
        for (syntax.LanguageId.all) |id| {
            const tags_query = id.tagsQuery() orelse continue;
            const extensions: []const []const u8 = switch (id) {
                .rust => &.{"rs"},
                .lua => &.{"lua"},
                .python => &.{ "py", "pyi" },
                .toml, .json => continue,
            };
            // Built-in queries are checked by the syntax tests.
            reg.register(.{
                .name = id.name(),
                .extensions = extensions,
                .language = id.treeSitterLanguage(),
                .tags_query = tags_query,
                .imports_query = id.importsQuery(),
            }) catch |e| log.err("built-in language {s} failed to register: {t}", .{ id.name(), e });
        }
        return reg;
    }

    pub fn deinit(r: *LanguageRegistry) void {
        for (r.langs.items) |l| {
            l.deinit(r.gpa);
            r.gpa.destroy(l);
        }
        r.langs.deinit(r.gpa);
        var keys = r.by_ext.keyIterator();
        while (keys.next()) |k| r.gpa.free(k.*);
        r.by_ext.deinit(r.gpa);
        r.* = undefined;
    }

    /// Adds a language, or replaces (and frees) the one registered under the same name:
    /// register languages before handing any out.
    pub fn register(r: *LanguageRegistry, spec: LanguageSpec) TagLanguage.CompileError!void {
        const gpa = r.gpa;
        const lang = try gpa.create(TagLanguage);
        errdefer gpa.destroy(lang);
        lang.* = try TagLanguage.compile(gpa, spec);
        const idx = for (r.langs.items, 0..) |l, i| {
            if (std.mem.eql(u8, l.name, lang.name)) {
                l.deinit(gpa);
                gpa.destroy(l);
                r.langs.items[i] = lang;
                break i;
            }
        } else idx: {
            r.langs.append(gpa, lang) catch oom();
            break :idx r.langs.items.len - 1;
        };
        for (spec.extensions) |ext| {
            const lower = std.ascii.allocLowerString(gpa, ext) catch oom();
            const gop = r.by_ext.getOrPut(gpa, lower) catch oom();
            if (gop.found_existing) gpa.free(lower);
            gop.value_ptr.* = idx;
        }
    }

    /// The language of `path`, by its extension (exact, else lowercased).
    pub fn forPath(r: *const LanguageRegistry, path: []const u8) ?*const TagLanguage {
        const ext = extension(path) orelse return null;
        if (!std.unicode.utf8ValidateSlice(ext)) return null;
        const idx = r.by_ext.get(ext) orelse idx: {
            var buf: [64]u8 = undefined;
            if (ext.len > buf.len) return null;
            break :idx r.by_ext.get(std.ascii.lowerString(&buf, ext)) orelse return null;
        };
        return r.langs.items[idx];
    }

    pub fn byName(r: *const LanguageRegistry, name: []const u8) ?*const TagLanguage {
        for (r.langs.items) |l| if (std.mem.eql(u8, l.name, name)) return l;
        return null;
    }
};

/// The file name of `path` (`Path::file_name`): its last component, null for none or `..`.
pub fn fileName(path: []const u8) ?[]const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/");
    if (trimmed.len == 0) return null;
    const base = trimmed[if (std.mem.lastIndexOfScalar(u8, trimmed, '/')) |i| i + 1 else 0..];
    if (std.mem.eql(u8, base, "..") or std.mem.eql(u8, base, ".")) return null;
    return base;
}

/// `Path::extension`: what follows the last `.` of the file name, unless the name starts
/// with its only `.` (or is `..`).
pub fn extension(path: []const u8) ?[]const u8 {
    const name = fileName(path) orelse return null;
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return null;
    if (dot == 0) return null;
    return name[dot + 1 ..];
}

/// `Path::file_stem`: the file name without its extension.
pub fn fileStem(path: []const u8) ?[]const u8 {
    const name = fileName(path) orelse return null;
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return name;
    if (dot == 0) return name;
    return name[0..dot];
}

/// `Path::parent` of a relative path: what precedes the last component (`""` for a single
/// component), null for an empty path.
pub fn parent(path: []const u8) ?[]const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/");
    if (trimmed.len == 0) return null;
    const slash = std.mem.lastIndexOfScalar(u8, trimmed, '/') orelse return "";
    return std.mem.trimEnd(u8, trimmed[0..slash], "/");
}

const t = std.testing;

test "path pieces as std::path reads relative paths" {
    try t.expectEqualStrings("rs", extension("src/a.rs").?);
    try t.expectEqual(null, extension("src/.hidden"));
    try t.expectEqual(null, extension("Makefile"));
    try t.expectEqualStrings("gz", extension("a.tar.gz").?);
    try t.expectEqualStrings("a.tar", fileStem("x/a.tar.gz").?);
    try t.expectEqualStrings(".hidden", fileStem(".hidden").?);
    try t.expectEqualStrings("src/geo", parent("src/geo/mod.rs").?);
    try t.expectEqualStrings("", parent("mod.rs").?);
    try t.expectEqual(null, parent(""));
    try t.expectEqual(null, fileName(""));
    try t.expectEqualStrings("d.d", fileName("x/d.d/").?);
}

fn names(arena: Allocator, tags: []const Tag) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (tags) |tag| try out.print(arena, "{s}:{s} ", .{ tag.name, tag.kind.name() });
    return out.items;
}

test "rust tags keep methods once and include consts" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var reg: LanguageRegistry = .builtin(t.allocator);
    defer reg.deinit();
    var scratch: Scratch = .init(t.allocator);
    defer scratch.deinit();
    const rust = reg.forPath("a.rs").?;
    const src = "struct Point;\nimpl Point {\n    fn norm(&self) -> f64 { helper(1) }\n}\nfn helper(x: i32) -> i32 { x }\nconst LIMIT: usize = 3;\nuse crate::geo::Shape;\nmod util;\n";
    const out = rust.extract(arena.allocator(), &scratch, src);
    try t.expectEqualStrings("Point:class norm:method helper:function LIMIT:constant util:module ", try names(arena.allocator(), out.defs));
    try t.expectEqual(Span{ .line = 2, .col = 7, .end_line = 2, .end_col = 11 }, out.defs[1].span);
    try t.expectEqualStrings("Point:implementation helper:call ", try names(arena.allocator(), out.refs));
    try t.expectEqual(2, out.imports.len);
    try t.expectEqualStrings("crate::geo::Shape", out.imports[0].module);
    try t.expectEqualStrings("util", out.imports[1].module);
}

test "registering a language adds its extensions" {
    var reg: LanguageRegistry = .init(t.allocator);
    defer reg.deinit();
    try t.expectEqual(null, reg.forPath("x.py"));
    try reg.register(.{
        .name = "py2",
        .extensions = &.{"PY"},
        .language = syntax.LanguageId.python.treeSitterLanguage(),
        .tags_query = "(function_definition name: (identifier) @name) @definition.function",
    });
    try t.expectEqualStrings("py2", reg.forPath("x.py").?.name);
    try t.expectEqualStrings("py2", reg.forPath("x.Py").?.name);
    try t.expectError(error.NoNameCapture, reg.register(.{
        .name = "bad",
        .extensions = &.{},
        .language = syntax.LanguageId.python.treeSitterLanguage(),
        .tags_query = "(function_definition) @definition.function",
    }));
    try reg.register(.{
        .name = "py2",
        .extensions = &.{"pyw"},
        .language = syntax.LanguageId.python.treeSitterLanguage(),
        .tags_query = "(class_definition name: (identifier) @name) @definition.class",
    });
    try t.expectEqual(1, reg.langs.items.len);
    try t.expectEqualStrings("py2", reg.forPath("x.pyw").?.name);
}
