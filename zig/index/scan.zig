//! Finding the files to index: a walk of the workspace that honors `.gitignore`, `.ignore`,
//! a repository's `info/exclude`, the global gitignore and `index.exclude`, and the same
//! rules for one path at a time when the file watcher reports a change. Port of
//! `crates/editor_index/src/scan.rs`, whose walk is the `ignore` crate's (see `ignore.zig`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const ignore = @import("ignore.zig");
const Gitignore = ignore.Gitignore;
const Match = ignore.Match;

/// A file found by `walk`. Owns its paths.
pub const Found = struct {
    abs: []u8,
    /// Relative to the root, `/`-separated.
    rel: []u8,
    mtime_ns: i64,
    size: u64,

    fn lessThan(_: void, a: Found, b: Found) bool {
        return std.mem.lessThan(u8, a.rel, b.rel);
    }
};

pub fn freeFound(gpa: Allocator, found: []Found) void {
    for (found) |f| {
        gpa.free(f.abs);
        gpa.free(f.rel);
    }
    gpa.free(found);
}

/// `path` relative to `root` with `/` separators, if it is inside `root` (by components)
/// and every component is a plain UTF-8 name.
pub fn relPath(gpa: Allocator, root: []const u8, path: []const u8) ?[]u8 {
    if (!startsWithPath(path, root)) return null;
    var out: std.ArrayList(u8) = .empty;
    var parts = std.mem.tokenizeScalar(u8, path[@min(root.len, path.len)..], '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..") or !std.unicode.utf8ValidateSlice(part)) {
            out.deinit(gpa);
            return null;
        }
        if (out.items.len > 0) out.append(gpa, '/') catch oom();
        out.appendSlice(gpa, part) catch oom();
    }
    if (out.items.len == 0) {
        out.deinit(gpa);
        return null;
    }
    return out.toOwnedSlice(gpa) catch oom();
}

/// Whether `path` is `prefix` or below it, by components (both absolute and clean).
fn startsWithPath(path: []const u8, prefix: []const u8) bool {
    const p = std.mem.trimEnd(u8, prefix, "/");
    if (p.len == 0) return std.mem.startsWith(u8, path, "/");
    return std.mem.startsWith(u8, path, p) and (path.len == p.len or path[p.len] == '/');
}

/// The directory above an absolute path; null for `/`.
fn absParent(path: []const u8) ?[]const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/");
    if (trimmed.len == 0) return null;
    const slash = std.mem.lastIndexOfScalar(u8, trimmed, '/') orelse return null;
    return if (slash == 0) "/" else trimmed[0..slash];
}

pub fn mtimeNs(st: Io.File.Stat) i64 {
    const ns = st.mtime.nanoseconds;
    if (ns < 0) return 0;
    return std.math.cast(i64, ns) orelse std.math.maxInt(i64);
}

pub const WalkError = ignore.Override.Error || error{CannotOpenRoot};

/// The ignore rules of one directory of the walk, and of those above it.
const DirRules = struct {
    ignore: Gitignore,
    gitignore: Gitignore,
    exclude: Gitignore,
    parent: ?*const DirRules,

    fn init(gpa: Allocator, io: Io, dir: []const u8, parent: ?*const DirRules) DirRules {
        return .{
            .ignore = fileRules(gpa, io, dir, &.{".ignore"}),
            .gitignore = fileRules(gpa, io, dir, &.{".gitignore"}),
            .exclude = excludeRules(gpa, io, dir),
            .parent = parent,
        };
    }

    fn deinit(r: *DirRules) void {
        r.ignore.deinit();
        r.gitignore.deinit();
        r.exclude.deinit();
    }
};

/// The rules of the files at `dir`/`names` (those that exist), rooted at `dir`.
fn fileRules(gpa: Allocator, io: Io, dir: []const u8, names: []const []const u8) Gitignore {
    var b: ignore.Builder = .init(gpa, dir);
    for (names) |name| {
        const path = std.fs.path.join(gpa, &.{ dir, name }) catch oom();
        defer gpa.free(path);
        _ = b.addFile(io, path);
    }
    return b.build();
}

/// `info/exclude` of the repository whose `.git` is in `dir` (`resolve_git_commondir`):
/// a `.git` file names the git directory (`gitdir: ...`), whose `commondir` names the one
/// holding `info/exclude`; without one there are no rules.
fn excludeRules(gpa: Allocator, io: Io, dir: []const u8) Gitignore {
    var b: ignore.Builder = .init(gpa, dir);
    const dot_git = std.fs.path.join(gpa, &.{ dir, ".git" }) catch oom();
    defer gpa.free(dot_git);
    const git_dir: ?[]u8 = if (Io.Dir.cwd().statFile(io, dot_git, .{})) |st| switch (st.kind) {
        .file => gitDirOfFile(gpa, io, dot_git),
        else => gpa.dupe(u8, dot_git) catch oom(),
    } else |_| null;
    if (git_dir) |g| {
        defer gpa.free(g);
        const exclude = std.fs.path.join(gpa, &.{ g, "info/exclude" }) catch oom();
        defer gpa.free(exclude);
        _ = b.addFile(io, exclude);
    }
    return b.build();
}

fn firstLine(gpa: Allocator, io: Io, path: []const u8) ?[]u8 {
    const text = Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited) catch return null;
    defer gpa.free(text);
    if (text.len == 0) return null;
    var line = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
    if (std.mem.endsWith(u8, line, "\r")) line = line[0 .. line.len - 1];
    if (!std.unicode.utf8ValidateSlice(line)) return null;
    return gpa.dupe(u8, line) catch oom();
}

fn gitDirOfFile(gpa: Allocator, io: Io, dot_git: []const u8) ?[]u8 {
    const line = firstLine(gpa, io, dot_git) orelse return null;
    defer gpa.free(line);
    if (!std.mem.startsWith(u8, line, "gitdir: ")) return null;
    const real = line["gitdir: ".len..];
    const commondir_file = std.fs.path.join(gpa, &.{ real, "commondir" }) catch oom();
    defer gpa.free(commondir_file);
    const common = firstLine(gpa, io, commondir_file) orelse return null;
    if (!std.mem.startsWith(u8, common, ".")) return common;
    defer gpa.free(common);
    return std.fs.path.join(gpa, &.{ real, common }) catch oom();
}

/// Every indexable file under `root` (absolute and clean), sorted by `rel`. `global` is
/// the global gitignore (see `ignore.gitconfigExcludesPath`), if any.
pub fn walk(gpa: Allocator, io: Io, root: []const u8, exclude: []const []const u8, global: ?[]const u8) WalkError![]Found {
    var w: Walker = try .init(gpa, io, root, exclude, global);
    defer w.deinit();
    try w.run();
    const out = w.found.toOwnedSlice(gpa) catch oom();
    std.mem.sort(Found, out, {}, Found.lessThan);
    return out;
}

const Walker = struct {
    gpa: Allocator,
    io: Io,
    root: []const u8,
    overrides: ignore.Override,
    global: Gitignore,
    /// Every directory's rules, freed at the end.
    rules: std.ArrayList(*DirRules) = .empty,
    found: std.ArrayList(Found) = .empty,

    fn init(gpa: Allocator, io: Io, root: []const u8, exclude: []const []const u8, global_path: ?[]const u8) WalkError!Walker {
        var overrides = try excludes(gpa, root, exclude);
        errdefer overrides.deinit();
        var b: ignore.Builder = .init(gpa, root);
        if (global_path) |g| _ = b.addFile(io, g);
        return .{ .gpa = gpa, .io = io, .root = root, .overrides = overrides, .global = b.build() };
    }

    fn deinit(w: *Walker) void {
        for (w.rules.items) |r| {
            r.deinit();
            w.gpa.destroy(r);
        }
        w.rules.deinit(w.gpa);
        for (w.found.items) |f| {
            w.gpa.free(f.abs);
            w.gpa.free(f.rel);
        }
        w.found.deinit(w.gpa);
        w.overrides.deinit();
        w.global.deinit();
    }

    fn addRules(w: *Walker, dir: []const u8, parent: ?*const DirRules) *const DirRules {
        const r = w.gpa.create(DirRules) catch oom();
        r.* = .init(w.gpa, w.io, dir, parent);
        w.rules.append(w.gpa, r) catch oom();
        return r;
    }

    fn run(w: *Walker) WalkError!void {
        const Pending = struct { path: []u8, rules: *const DirRules };
        var stack: std.ArrayList(Pending) = .empty;
        defer {
            for (stack.items) |p| w.gpa.free(p.path);
            stack.deinit(w.gpa);
        }
        var root_dir = Io.Dir.cwd().openDir(w.io, w.root, .{ .iterate = true }) catch return error.CannotOpenRoot;
        root_dir.close(w.io);
        stack.append(w.gpa, .{ .path = w.gpa.dupe(u8, w.root) catch oom(), .rules = w.addRules(w.root, null) }) catch oom();
        while (stack.pop()) |dir| {
            defer w.gpa.free(dir.path);
            var d = Io.Dir.cwd().openDir(w.io, dir.path, .{ .iterate = true }) catch continue;
            defer d.close(w.io);
            var it = d.iterate();
            while (it.next(w.io) catch null) |entry| {
                var kind = entry.kind;
                if (kind == .unknown) {
                    const st = d.statFile(w.io, entry.name, .{ .follow_symlinks = false }) catch continue;
                    kind = st.kind;
                }
                const path = std.fs.path.join(w.gpa, &.{ dir.path, entry.name }) catch oom();
                const is_dir = kind == .directory;
                if (w.skip(dir.rules, path, entry.name, is_dir)) {
                    w.gpa.free(path);
                    continue;
                }
                if (is_dir) {
                    stack.append(w.gpa, .{ .path = path, .rules = w.addRules(path, dir.rules) }) catch oom();
                    continue;
                }
                defer w.gpa.free(path);
                if (kind != .file) continue;
                const rel = relPath(w.gpa, w.root, path) orelse continue;
                const st = d.statFile(w.io, entry.name, .{ .follow_symlinks = false }) catch {
                    w.gpa.free(rel);
                    continue;
                };
                w.found.append(w.gpa, .{
                    .abs = w.gpa.dupe(u8, path) catch oom(),
                    .rel = rel,
                    .mtime_ns = mtimeNs(st),
                    .size = st.size,
                }) catch oom();
            }
        }
    }

    /// `Ignore::matched_dir_entry` with the walk's options: overrides first, then the
    /// directories' `.ignore`, `.gitignore` and `info/exclude` (the nearest that matches),
    /// then the global gitignore; a hidden entry nothing matched is skipped.
    fn skip(w: *const Walker, rules: *const DirRules, path: []const u8, name: []const u8, is_dir: bool) bool {
        const o = w.overrides.matched(path, is_dir);
        if (o != .none) return o == .ignore;
        var m_ignore: Match = .none;
        var m_gi: Match = .none;
        var m_exclude: Match = .none;
        var r: ?*const DirRules = rules;
        while (r) |dr| : (r = dr.parent) {
            if (m_ignore == .none) m_ignore = dr.ignore.matched(path, is_dir);
            if (m_gi == .none) m_gi = dr.gitignore.matched(path, is_dir);
            if (m_exclude == .none) m_exclude = dr.exclude.matched(path, is_dir);
        }
        const m = for ([_]Match{ m_ignore, m_gi, m_exclude }) |x| {
            if (x != .none) break x;
        } else w.global.matched(path, is_dir);
        return switch (m) {
            .ignore => true,
            .whitelist => false,
            .none => std.mem.startsWith(u8, name, "."),
        };
    }
};

fn excludes(gpa: Allocator, root: []const u8, patterns: []const []const u8) ignore.Override.Error!ignore.Override {
    const negated = gpa.alloc([]u8, patterns.len) catch oom();
    defer {
        for (negated) |n| gpa.free(n);
        gpa.free(negated);
    }
    for (patterns, negated) |p, *n| n.* = std.mem.concat(gpa, u8, &.{ "!", p }) catch oom();
    return ignore.Override.init(gpa, root, negated);
}

/// Decides whether one path is indexed, as `walk` would, for watcher events.
pub const IgnoreRules = struct {
    gpa: Allocator,
    io: Io,
    root: []u8,
    overrides: ignore.Override,
    global: Gitignore,
    /// Each directory's `.gitignore` and `.ignore`, read when first needed; keys owned.
    per_dir: std.StringHashMapUnmanaged(Gitignore) = .empty,

    /// `global` is the global gitignore (`ignore.xdgGitIgnore`), if any.
    pub fn init(gpa: Allocator, io: Io, root: []const u8, exclude: []const []const u8, global: ?[]const u8) ignore.Override.Error!IgnoreRules {
        var overrides = try excludes(gpa, root, exclude);
        errdefer overrides.deinit();
        var b: ignore.Builder = .init(gpa, root);
        if (global) |g| _ = b.addFile(io, g);
        const repo_exclude = std.fs.path.join(gpa, &.{ root, ".git/info/exclude" }) catch oom();
        defer gpa.free(repo_exclude);
        _ = b.addFile(io, repo_exclude);
        return .{
            .gpa = gpa,
            .io = io,
            .root = gpa.dupe(u8, root) catch oom(),
            .overrides = overrides,
            .global = b.build(),
        };
    }

    pub fn deinit(r: *IgnoreRules) void {
        r.reset();
        r.per_dir.deinit(r.gpa);
        r.overrides.deinit();
        r.global.deinit();
        r.gpa.free(r.root);
    }

    /// Forgets cached `.gitignore` files (one of them changed).
    pub fn reset(r: *IgnoreRules) void {
        var it = r.per_dir.iterator();
        while (it.next()) |e| {
            r.gpa.free(e.key_ptr.*);
            e.value_ptr.deinit();
        }
        r.per_dir.clearRetainingCapacity();
    }

    fn dirRules(r: *IgnoreRules, dir: []const u8) *const Gitignore {
        const gop = r.per_dir.getOrPut(r.gpa, dir) catch oom();
        if (!gop.found_existing) {
            gop.key_ptr.* = r.gpa.dupe(u8, dir) catch oom();
            gop.value_ptr.* = fileRules(r.gpa, r.io, dir, &.{ ".gitignore", ".ignore" });
        }
        return gop.value_ptr;
    }

    /// Whether `path` (absolute, inside the root) is excluded from the index.
    pub fn isIgnored(r: *IgnoreRules, path: []const u8, is_dir: bool) bool {
        if (!startsWithPath(path, r.root)) return true;
        var parts = std.mem.tokenizeScalar(u8, path[r.root.len..], '/');
        while (parts.next()) |part| {
            if (!std.mem.eql(u8, part, ".") and std.mem.startsWith(u8, part, ".")) return true;
        }
        // Excludes match the path or any directory above it, as they prune the walk.
        var probe: ?[]const u8 = path;
        var probe_dir = is_dir;
        while (probe) |p| : ({
            probe = absParent(p);
            probe_dir = true;
        }) {
            if (std.mem.eql(u8, std.mem.trimEnd(u8, p, "/"), std.mem.trimEnd(u8, r.root, "/"))) break;
            if (r.overrides.matched(p, probe_dir) == .ignore) return true;
        }
        // Deeper ignore files take precedence; within each, the path or any of its parents.
        var decided: ?bool = null;
        var dirs: std.ArrayList([]const u8) = .empty;
        defer dirs.deinit(r.gpa);
        var up = absParent(path);
        while (up) |d| : (up = absParent(d)) {
            if (!startsWithPath(d, r.root)) break;
            dirs.append(r.gpa, d) catch oom();
        }
        var i = dirs.items.len;
        while (i > 0) {
            i -= 1;
            switch (r.dirRules(dirs.items[i]).matchedPathOrAnyParents(path, is_dir)) {
                .ignore => decided = true,
                .whitelist => decided = false,
                .none => {},
            }
        }
        if (decided) |d| return d;
        return r.global.matchedPathOrAnyParents(path, is_dir) == .ignore;
    }
};

test relPath {
    const gpa = std.testing.allocator;
    const a = relPath(gpa, "/r", "/r/a//b/./c").?;
    defer gpa.free(a);
    try std.testing.expectEqualStrings("a/b/c", a);
    try std.testing.expectEqual(null, relPath(gpa, "/r", "/rx/a"));
    try std.testing.expectEqual(null, relPath(gpa, "/r", "/r"));
    try std.testing.expectEqual(null, relPath(gpa, "/r", "/r/../x"));
    try std.testing.expectEqualStrings("/", absParent("/r").?);
    try std.testing.expectEqual(null, absParent("/"));
}
