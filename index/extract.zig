//! Turning one file's bytes into what the stores record: content hash, size tier, tags,
//! imports with their lookup keys, and trigrams. Port of `crates/editor_index/src/extract.rs`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const chars = @import("../unicode/chars.zig");
const lang = @import("lang.zig");
const syntax = @import("../core/syntax/syntax.zig");
const trigram = @import("trigram.zig");

/// Files up to this size get tags, imports and trigrams.
pub const max_full_bytes: u64 = 10 * 1024 * 1024;
/// Files up to this size get trigrams only; larger ones are not indexed.
pub const max_trigram_bytes: u64 = 100 * 1024 * 1024;

/// How much of a file is indexed (size tiers).
pub const Tier = enum {
    /// Up to 10 MB: tags, imports and trigrams.
    full,
    /// 10–100 MB: trigrams only.
    trigram_only,
};

/// Size limits of the tiers (configurable for tests).
pub const Limits = struct {
    max_full_bytes: u64 = max_full_bytes,
    max_trigram_bytes: u64 = max_trigram_bytes,

    pub fn tier(l: Limits, size: u64) ?Tier {
        if (size <= l.max_full_bytes) return .full;
        if (size <= l.max_trigram_bytes) return .trigram_only;
        return null;
    }
};

pub fn contentHash(bytes: []const u8) u64 {
    return std.hash.XxHash3.hash(0, bytes);
}

/// Whether `bytes` looks binary (a NUL in the first 8 KiB, as git and ripgrep decide).
pub fn isBinary(bytes: []const u8) bool {
    return std.mem.indexOfScalar(u8, bytes[0..@min(bytes.len, 8192)], 0) != null;
}

/// An import with its lookup key: the module as written, its dotted key, and for one that
/// names a file next to the importer, that file's module stem (see `relativeStem`).
pub const ImportKey = struct {
    module: []const u8,
    key: []const u8,
    stem: ?[]const u8,
    line: u32,
};

/// Everything recorded about one version of a file. Owns its memory; strings may point
/// into the text it was extracted from and `lang` into the registry, which must outlive it.
pub const FileData = struct {
    arena: std.heap.ArenaAllocator,
    hash: u64 = 0,
    size: u64 = 0,
    tier: ?Tier = null,
    lang: ?[]const u8 = null,
    module: ?[]const u8 = null,
    tags: lang.Extracted = .{},
    imports: []const ImportKey = &.{},
    trigrams: []const trigram.Trigram = &.{},

    pub fn deinit(d: *FileData) void {
        d.arena.deinit();
        d.* = undefined;
    }
};

/// Per-thread state for `extractFile`.
pub const Scratch = struct {
    tags: lang.Scratch,
    trigrams: trigram.Scratch,

    pub fn init(gpa: Allocator) Scratch {
        return .{ .tags = .init(gpa), .trigrams = .init(gpa) };
    }

    pub fn deinit(s: *Scratch) void {
        s.tags.deinit();
        s.trigrams.deinit();
    }
};

/// Extracts what the index records for `bytes`, the content of `rel`. Binary content yields
/// `tier: null` (not indexed). Depends on nothing but its arguments, so an incremental update
/// and a full rebuild record the same thing.
pub fn extractFile(gpa: Allocator, scratch: *Scratch, registry: *const lang.LanguageRegistry, limits: Limits, rel: []const u8, bytes: []const u8) FileData {
    var data: FileData = .{
        .arena = .init(gpa),
        .hash = contentHash(bytes),
        .size = bytes.len,
        .tier = limits.tier(bytes.len),
    };
    if (data.tier == null or isBinary(bytes)) {
        data.tier = null;
        return data;
    }
    const arena = data.arena.allocator();
    data.trigrams = arena.dupe(trigram.Trigram, scratch.trigrams.extract(bytes)) catch oom();
    if (data.tier != .full) return data;
    data.module = moduleName(rel);
    const l = registry.forPath(rel) orelse return data;
    data.lang = l.name;
    data.tags = l.extract(arena, &scratch.tags, bytes);
    var imports: std.ArrayList(ImportKey) = .empty;
    imports.ensureTotalCapacity(arena, data.tags.imports.len) catch oom();
    for (data.tags.imports) |imp| {
        const stem = relativeStem(arena, rel, l.name, imp.module, imp.relative);
        for (importKeys(arena, l.name, imp.module)) |key| imports.append(arena, .{
            .module = imp.module,
            .key = key,
            .stem = stem,
            .line = imp.line,
        }) catch oom();
    }
    data.imports = imports.items;
    return data;
}

fn isPackageEntry(stem: []const u8) bool {
    return std.mem.eql(u8, stem, "mod") or std.mem.eql(u8, stem, "__init__") or std.mem.eql(u8, stem, "init");
}

/// The name other files import `rel` by: its stem, or its directory's name for a package
/// entry file (`mod.rs`, `__init__.py`, `init.lua`). A slice of `rel`.
pub fn moduleName(rel: []const u8) ?[]const u8 {
    const stem = lang.fileStem(rel) orelse return null;
    if (!isPackageEntry(stem)) return stem;
    return lang.fileName(lang.parent(rel) orelse return null);
}

const entry_suffixes = [_][]const u8{ "/mod", "/__init__", "/init" };

fn stripEntrySuffix(s: []const u8) []const u8 {
    for (entry_suffixes) |suffix| if (std.mem.endsWith(u8, s, suffix)) return s[0 .. s.len - suffix.len];
    return s;
}

/// `rel` as a dotted module path (`src/a/b.rs` -> `src.a.b`, `pkg/__init__.py` -> `pkg`).
pub fn dottedPath(gpa: Allocator, rel: []const u8) []u8 {
    const no_ext = if (std.mem.lastIndexOfScalar(u8, rel, '.')) |dot| rel[0..dot] else rel;
    const out = gpa.dupe(u8, stripEntrySuffix(no_ext)) catch oom();
    std.mem.replaceScalar(u8, out, '/', '.');
    return out;
}

/// Normalizes an import as written into a dotted key: `crate::a::b::{C, D}` -> `a.b`,
/// `pkg.mod` stays, a Lua `pkg/mod` -> `pkg.mod`, a Python `..x` -> `x`, a path such as
/// `../lib/util.js` -> `lib.util`.
pub fn importKey(gpa: Allocator, language: []const u8, module: []const u8) []u8 {
    const m = chars.trimWhitespace(module);
    const id = syntax.LanguageId.fromName(language) orelse return dotted(gpa, trimPathPrefix(m));
    return switch (id) {
        .rust => rustImportKey(gpa, m),
        .python => gpa.dupe(u8, std.mem.trimStart(u8, m, ".")) catch oom(),
        .lua => dotted(gpa, m),
        .scala => scalaImportKey(gpa, m),
        .elixir => elixirImportKey(gpa, m),
        .javascript, .typescript, .tsx => dotted(gpa, trimPathPrefix(stripSuffix(m, &js_extensions))),
        .zig => dotted(gpa, trimPathPrefix(stripSuffix(m, &.{ ".zig", ".zon" }))),
        .c, .cpp => dotted(gpa, trimPathPrefix(stripPathExtension(
            if (m.len >= 2 and m[0] == '<' and m[m.len - 1] == '>') m[1 .. m.len - 1] else m,
        ))),
        .dart => dotted(gpa, trimPathPrefix(stripPathExtension(
            if (std.mem.startsWith(u8, m, "package:")) m["package:".len..] else m,
        ))),
        .css, .html, .bash, .php, .nix, .r, .ruby => dotted(gpa, trimPathPrefix(stripPathExtension(m))),
        else => dotted(gpa, trimPathPrefix(m)),
    };
}

/// Not every dotted name ends in an extension (`lodash.debounce`), so only these are cut.
const js_extensions = [_][]const u8{ ".js", ".jsx", ".mjs", ".cjs", ".ts", ".tsx", ".mts", ".cts" };

fn rustImportKey(gpa: Allocator, m: []const u8) []u8 {
    var rest = m[0 .. std.mem.indexOf(u8, m, " as ") orelse m.len];
    rest = rest[0 .. std.mem.indexOf(u8, rest, "::{") orelse rest.len];
    while (std.mem.endsWith(u8, rest, "::*")) rest = rest[0 .. rest.len - 3];
    while (std.mem.startsWith(u8, rest, "::")) rest = rest[2..];
    outer: while (true) {
        for ([_][]const u8{ "crate::", "self::", "super::" }) |prefix| {
            if (std.mem.startsWith(u8, rest, prefix)) {
                rest = rest[prefix.len..];
                continue :outer;
            }
        }
        break;
    }
    return std.mem.replaceOwned(u8, gpa, rest, "::", ".") catch oom();
}

/// The keys of an import as written, allocated in `gpa`: one, except for a Scala import
/// naming several modules (`import a.b.{C, D}` -> `a.b.C`, `a.b.D`).
pub fn importKeys(gpa: Allocator, language: []const u8, module: []const u8) []const []const u8 {
    if (syntax.LanguageId.fromName(language)) |id| if (id == .scala) return scalaImportKeys(gpa, module);
    const one = gpa.alloc([]const u8, 1) catch oom();
    one[0] = importKey(gpa, language, module);
    return one;
}

/// One path of a Scala import: `a.b.C`, `a.b._` -> `a.b`, `a.b.C as D` -> `a.b.C`. A
/// whole declaration (the query captures it) gives its first path, selectors aside.
fn scalaImportKey(gpa: Allocator, m: []const u8) []u8 {
    var rest = if (std.mem.startsWith(u8, m, "import")) chars.trimWhitespace(m["import".len..]) else chars.trimWhitespace(m);
    if (std.mem.indexOfAny(u8, rest, "{, \t\r\n")) |i| rest = rest[0..i];
    while (rest.len > 0) {
        if (rest[rest.len - 1] == '.') {
            rest = rest[0 .. rest.len - 1];
            continue;
        }
        const dot = std.mem.lastIndexOfScalar(u8, rest, '.') orelse break;
        if (!isScalaWildcard(rest[dot + 1 ..])) break;
        rest = rest[0..dot];
    }
    return gpa.dupe(u8, rest) catch oom();
}

/// Selectors that import a package's members rather than a module of it.
fn isScalaWildcard(name: []const u8) bool {
    return std.mem.eql(u8, name, "_") or std.mem.eql(u8, name, "*") or std.mem.eql(u8, name, "given");
}

/// Every module a Scala import declaration names, as `resolveImport` matches them against
/// files: `import a.b.{C, D => E, _}, x.Y` -> `a.b.C`, `a.b.D`, `a.b`, `x.Y`.
fn scalaImportKeys(gpa: Allocator, m: []const u8) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const decl = if (std.mem.startsWith(u8, m, "import")) m["import".len..] else m;
    // Paths are separated by the commas outside braces.
    var paths: ScalaCommaIterator = .{ .s = decl };
    while (paths.next()) |path| scalaPathKeys(gpa, &out, path);
    return out.toOwnedSlice(gpa) catch oom();
}

/// The parts of `s` between its commas outside `{}`, `[]` and `()`, so that
/// `given Conversion[Int, String]` stays one selector.
const ScalaCommaIterator = struct {
    s: []const u8,
    start: usize = 0,
    done: bool = false,

    fn next(it: *ScalaCommaIterator) ?[]const u8 {
        if (it.done) return null;
        var depth: usize = 0;
        for (it.s[it.start..], it.start..) |ch, i| switch (ch) {
            '{', '[', '(' => depth += 1,
            '}', ']', ')' => depth -|= 1,
            ',' => if (depth == 0) {
                const part = it.s[it.start..i];
                it.start = i + 1;
                return part;
            },
            else => {},
        };
        it.done = true;
        return it.s[it.start..];
    }
};

/// The keys of one path of a Scala import, appended to `out` unless already there:
/// `a.b.{C, D => E, given}` -> `a.b.C`, `a.b.D`, `a.b`.
fn scalaPathKeys(gpa: Allocator, out: *std.ArrayList([]const u8), path: []const u8) void {
    const p = chars.trimWhitespace(path);
    const open = std.mem.indexOfScalar(u8, p, '{') orelse return appendKey(gpa, out, scalaImportKey(gpa, p));
    const prefix = std.mem.trimEnd(u8, chars.trimWhitespace(p[0..open]), ".");
    const close = std.mem.lastIndexOfScalar(u8, p, '}') orelse p.len;
    var selectors: ScalaCommaIterator = .{ .s = p[open + 1 .. @max(close, open + 1)] };
    while (selectors.next()) |raw| {
        const sel = chars.trimWhitespace(raw);
        // `C => D`, `C as D` and `given Ord[Int]` are named by their first word.
        const name_end = std.mem.indexOfAny(u8, sel, " \t\r\n=") orelse sel.len;
        const name = sel[0..name_end];
        if (name.len == 0) continue;
        // `C => _` and `C as _` leave `C` out of the import.
        if (isScalaExclusion(sel[name_end..])) continue;
        const key = if (isScalaWildcard(name))
            gpa.dupe(u8, prefix) catch oom()
        else if (prefix.len == 0)
            gpa.dupe(u8, name) catch oom()
        else
            std.fmt.allocPrint(gpa, "{s}.{s}", .{ prefix, name }) catch oom();
        appendKey(gpa, out, key);
    }
}

/// Whether what follows a selector's name renames it to `_`: ` => _` or ` as _`.
fn isScalaExclusion(rest: []const u8) bool {
    const r = chars.trimWhitespace(rest);
    const target = if (std.mem.startsWith(u8, r, "=>"))
        r[2..]
    else if (std.mem.startsWith(u8, r, "as") and r.len > 2 and std.ascii.isWhitespace(r[2]))
        r[2..]
    else
        return false;
    return std.mem.eql(u8, chars.trimWhitespace(target), "_");
}

/// Appends `key` (owned) to `out` unless it is empty or already there.
fn appendKey(gpa: Allocator, out: *std.ArrayList([]const u8), key: []u8) void {
    const dup = for (out.items) |k| {
        if (std.mem.eql(u8, k, key)) break true;
    } else false;
    if (dup or key.len == 0) return gpa.free(key);
    out.append(gpa, key) catch oom();
}

/// Module names as file names: `MyApp.HTTPClient` -> `my_app.http_client`, as Elixir's
/// `Macro.underscore` does.
fn elixirImportKey(gpa: Allocator, m: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    for (m, 0..) |c, i| {
        if (std.ascii.isUpper(c)) {
            const boundary = i > 0 and m[i - 1] != '.' and
                (!std.ascii.isUpper(m[i - 1]) or (i + 1 < m.len and std.ascii.isLower(m[i + 1])));
            if (boundary) out.append(gpa, '_') catch oom();
            out.append(gpa, std.ascii.toLower(c)) catch oom();
        } else out.append(gpa, c) catch oom();
    }
    return out.toOwnedSlice(gpa) catch oom();
}

/// `s` with `/` and `\` turned into `.`.
fn dotted(gpa: Allocator, s: []const u8) []u8 {
    const out = gpa.dupe(u8, s) catch oom();
    std.mem.replaceScalar(u8, out, '/', '.');
    std.mem.replaceScalar(u8, out, '\\', '.');
    return out;
}

/// A path without its leading `./`, `../` and `/`: the key is matched against the end of
/// a file's dotted path.
fn trimPathPrefix(s: []const u8) []const u8 {
    return std.mem.trimStart(u8, s, "./\\");
}

fn stripSuffix(s: []const u8, suffixes: []const []const u8) []const u8 {
    for (suffixes) |suffix| if (std.mem.endsWith(u8, s, suffix)) return s[0 .. s.len - suffix.len];
    return s;
}

/// `s` without the extension of its last path part; a dotfile such as `.env` has none.
fn stripPathExtension(s: []const u8) []const u8 {
    const base = if (std.mem.lastIndexOfScalar(u8, s, '/')) |i| i + 1 else 0;
    const dot = std.mem.lastIndexOfScalar(u8, s, '.') orelse return s;
    if (dot <= base or dot + 1 == s.len) return s;
    return s[0..dot];
}

/// For an import that names a file next to the importer (Rust `mod x;`, Python
/// `from .x import y`), the path of that module without extension (`src/geo/x`); it is
/// matched against `moduleStem` of the indexed files when the import is resolved.
pub fn relativeStem(gpa: Allocator, rel: []const u8, language: []const u8, module: []const u8, relative: bool) ?[]u8 {
    const dir = lang.parent(rel) orelse "";
    if (std.mem.eql(u8, language, "rust") and relative) {
        const stem = lang.fileStem(rel) orelse return null;
        if (std.mem.eql(u8, stem, "mod") or std.mem.eql(u8, stem, "lib") or std.mem.eql(u8, stem, "main"))
            return joinModule(gpa, dir, module);
        const base = if (dir.len == 0) gpa.dupe(u8, stem) catch oom() else std.fs.path.join(gpa, &.{ dir, stem }) catch oom();
        defer gpa.free(base);
        return joinModule(gpa, base, module);
    }
    if (std.mem.eql(u8, language, "python") and std.mem.startsWith(u8, module, ".")) {
        const dots = std.mem.indexOfNone(u8, module, ".") orelse module.len;
        var base = dir;
        for (1..dots) |_| base = lang.parent(base) orelse return null;
        const out = joinModule(gpa, base, module[dots..]);
        if (out.len == 0) {
            gpa.free(out);
            return null;
        }
        return out;
    }
    if (!relative) return null;
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(gpa);
    var base = std.mem.tokenizeScalar(u8, dir, '/');
    while (base.next()) |part| parts.append(gpa, part) catch oom();
    var it = std.mem.tokenizeScalar(u8, module, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (parts.items.len == 0) return null;
            _ = parts.pop();
        } else parts.append(gpa, part) catch oom();
    }
    if (parts.items.len == 0) return null;
    const last = &parts.items[parts.items.len - 1];
    last.* = stripPathExtension(last.*);
    return std.mem.join(gpa, "/", parts.items) catch oom();
}

/// The stem a JS/TS import of a directory also names (`./components` ->
/// `components/index`), or null for other importers.
pub fn indexStem(gpa: Allocator, importer: []const u8, stem: []const u8) ?[]u8 {
    const id = syntax.LanguageId.fromPath(importer) orelse return null;
    if (id != .javascript and id != .typescript and id != .tsx) return null;
    return std.mem.concat(gpa, u8, &.{ stem, "/index" }) catch oom();
}

/// `base` followed by the non-empty `.`/`/`-separated parts of `tail`, joined by `/`.
fn joinModule(gpa: Allocator, base: []const u8, tail: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(gpa, base) catch oom();
    var parts = std.mem.tokenizeAny(u8, tail, "./");
    while (parts.next()) |part| {
        if (out.items.len > 0) out.append(gpa, '/') catch oom();
        out.appendSlice(gpa, part) catch oom();
    }
    return out.toOwnedSlice(gpa) catch oom();
}

/// `rel` without its extension, and without a package entry file name (`src/geo/mod.rs`,
/// `src/geo.rs` -> `src/geo`; `pkg/__init__.py` -> `pkg`). A slice of `rel`.
/// The extension is cut as `relativeStem` cuts it, so the two match: a dotfile keeps its
/// name (`a/x/.hidden`).
pub fn moduleStem(rel: []const u8) []const u8 {
    return stripEntrySuffix(stripPathExtension(rel));
}

const t = std.testing;

test "import keys for the other languages" {
    const gpa = t.allocator;
    const cases = [_][3][]const u8{
        .{ "scala", "import scala.util.{Try, Success}", "scala.util" },
        .{ "scala", "import com.foo._", "com.foo" },
        .{ "php", "Foo\\Bar", "Foo.Bar" },
        .{ "c", "<stdio.h>", "stdio" },
        .{ "cpp", "local/foo.hpp", "local.foo" },
        .{ "dart", "package:foo/bar.dart", "foo.bar" },
        .{ "zig", "sub/bar.zig", "sub.bar" },
        .{ "javascript", "pkg/sub", "pkg.sub" },
        .{ "javascript", "../bar/baz.js", "bar.baz" },
        .{ "css", "./base/reset.css", "base.reset" },
        .{ "elixir", "Foo.Bar", "foo.bar" },
        .{ "elixir", "GenServer", "gen_server" },
        .{ "elixir", "MyApp.HTTPClient", "my_app.http_client" },
        .{ "zig", "std", "std" },
        .{ "zig", "../build.zig.zon", "build.zig" },
        .{ "shellscript", "./lib/util.sh", "lib.util" },
        .{ "typescriptreact", "./App.tsx", "App" },
        .{ "ruby", "./helper.rb", "helper" },
        .{ "haskell", "Data.List", "Data.List" },
    };
    for (cases) |c| {
        const k = importKey(gpa, c[0], c[1]);
        defer gpa.free(k);
        try t.expectEqualStrings(c[2], k);
    }
}

test "a Scala import has a key per module it names" {
    const gpa = t.allocator;
    const Case = struct { []const u8, []const []const u8 };
    const cases = [_]Case{
        .{ "import a.b.{C, D}", &.{ "a.b.C", "a.b.D" } },
        .{ "import a.b.{C => X, D as Y, _}", &.{ "a.b.C", "a.b.D", "a.b" } },
        .{ "import a.b.{\n  C,\n  given Ordering[Int],\n  C\n}", &.{ "a.b.C", "a.b" } },
        .{ "import a.b.C, x.y.{Z, *}", &.{ "a.b.C", "x.y.Z", "x.y" } },
        .{ "import a.b.C as D", &.{"a.b.C"} },
        .{ "import com.foo._", &.{"com.foo"} },
        .{ "import com.foo.given", &.{"com.foo"} },
        .{ "import a.b.{given Conversion[Int, String]}", &.{"a.b"} },
        .{ "import a.b.{C, given Conversion[Int, (String, Long)], D}", &.{ "a.b.C", "a.b", "a.b.D" } },
        .{ "import a.b.{C => _, D as _, E => F, _}", &.{ "a.b.E", "a.b" } },
        .{ "import a.b.{C=>_}", &.{} },
    };
    for (cases) |c| {
        const keys = importKeys(gpa, "scala", c[0]);
        defer {
            for (keys) |k| gpa.free(k);
            gpa.free(keys);
        }
        try t.expectEqual(c[1].len, keys.len);
        for (c[1], keys) |want, got| try t.expectEqualStrings(want, got);
    }
    const one = importKeys(gpa, "rust", "crate::geo::shape::{Circle, Square}");
    defer {
        for (one) |k| gpa.free(k);
        gpa.free(one);
    }
    try t.expectEqual(1, one.len);
    try t.expectEqualStrings("geo.shape", one[0]);
}

test "relative imports resolve against the importer directory" {
    const gpa = t.allocator;
    const cases = [_][4][]const u8{
        .{ "javascript", "src/a/main.js", "./util.js", "src/a/util" },
        .{ "javascript", "src/a/main.js", "../lib/x", "src/lib/x" },
        .{ "css", "styles/app.css", "theme.css", "styles/theme" },
        .{ "c", "src/main.c", "local/foo.h", "src/local/foo" },
        .{ "php", "src/index.php", "./lib/util.php", "src/lib/util" },
        .{ "nix", "a/main.nix", "./util.nix", "a/util" },
        .{ "dart", "lib/a/main.dart", "../shared/x.dart", "lib/shared/x" },
        .{ "bash", "scripts/run.sh", "./lib.sh", "scripts/lib" },
        .{ "zig", "src/main.zig", "../build.zig", "build" },
        .{ "css", "a/b.css", "x/.hidden", "a/x/.hidden" },
    };
    for (cases) |c| {
        const got = relativeStem(gpa, c[1], c[0], c[2], true) orelse {
            std.debug.print("{s} {s}: no stem\n", .{ c[0], c[2] });
            return error.TestUnexpectedResult;
        };
        defer gpa.free(got);
        try t.expectEqualStrings(c[3], got);
    }
    try t.expectEqual(null, relativeStem(gpa, "a/main.js", "javascript", "../../out", true));
}

test "keys and module paths" {
    const gpa = t.allocator;
    const cases = [_][3][]const u8{
        .{ "rust", "crate::geo::shape::{Circle, Square}", "geo.shape" },
        .{ "rust", "super::super::util::*", "util" },
        .{ "rust", "std::io::Write as _", "std.io.Write" },
        .{ "python", "..pkg.mod", "pkg.mod" },
        .{ "lua", "pb/util", "pb.util" },
    };
    for (cases) |c| {
        const k = importKey(gpa, c[0], c[1]);
        defer gpa.free(k);
        try t.expectEqualStrings(c[2], k);
    }
    for ([_][2][]const u8{
        .{ "src/geo/shape.rs", "src.geo.shape" },
        .{ "pkg/sub/__init__.py", "pkg.sub" },
        .{ "lua/pb/init.lua", "lua.pb" },
    }) |c| {
        const d = dottedPath(gpa, c[0]);
        defer gpa.free(d);
        try t.expectEqualStrings(c[1], d);
    }
    try t.expectEqualStrings("sub", moduleName("pkg/sub/__init__.py").?);
    try t.expectEqualStrings("geo", moduleName("src/geo/mod.rs").?);
    try t.expectEqual(null, moduleName("mod.rs"));
    try t.expectEqualStrings("src/geo", moduleStem("src/geo/mod.rs"));
    try t.expectEqualStrings("pkg", moduleStem("pkg/__init__.py"));
    try t.expectEqualStrings("a.d/b", moduleStem("a.d/b"));
    try t.expectEqualStrings("a/x/.hidden", moduleStem("a/x/.hidden"));
    try t.expectEqualStrings("a/x/.env", moduleStem("a/x/.env.sh"));
}
