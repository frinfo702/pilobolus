//! Turning one file's bytes into what the stores record: content hash, size tier, tags,
//! imports with their lookup keys, and trigrams. Port of `crates/editor_index/src/extract.rs`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const chars = @import("../unicode/chars.zig");
const lang = @import("lang.zig");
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
    const imports = arena.alloc(ImportKey, data.tags.imports.len) catch oom();
    for (data.tags.imports, imports) |imp, *out| out.* = .{
        .module = imp.module,
        .key = importKey(arena, l.name, imp.module),
        .stem = relativeStem(arena, rel, l.name, imp.module, imp.relative),
        .line = imp.line,
    };
    data.imports = imports;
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
/// `pkg.mod` stays, a Lua `pkg/mod` -> `pkg.mod`, a Python `..x` -> `x`.
pub fn importKey(gpa: Allocator, language: []const u8, module: []const u8) []u8 {
    const m = chars.trimWhitespace(module);
    if (std.mem.eql(u8, language, "rust")) {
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
    if (std.mem.eql(u8, language, "python")) return gpa.dupe(u8, std.mem.trimStart(u8, m, ".")) catch oom();
    const out = gpa.dupe(u8, m) catch oom();
    std.mem.replaceScalar(u8, out, '/', '.');
    return out;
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
    return null;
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
pub fn moduleStem(rel: []const u8) []const u8 {
    const no_ext = if (std.mem.lastIndexOfScalar(u8, rel, '.')) |dot|
        (if (std.mem.indexOfScalar(u8, rel[dot + 1 ..], '/') == null) rel[0..dot] else rel)
    else
        rel;
    return stripEntrySuffix(no_ext);
}

const t = std.testing;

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
}
