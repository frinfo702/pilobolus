//! EditorConfig (https://spec.editorconfig.org) file parsing and resolution: matching
//! `.editorconfig` sections with EditorConfig globs, and merging the settings from the
//! file's directory up to the filesystem root or a `root = true` file.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const IndentStyle = enum { space, tab };
pub const EndOfLine = enum { lf, crlf, cr };
pub const Charset = enum { latin1, utf_8, utf_8_bom, utf_16be, utf_16le };

/// The resolved `.editorconfig` properties for one file.
pub const Settings = struct {
    indent_style: ?IndentStyle = null,
    indent_size: ?u8 = null,
    tab_width: ?u8 = null,
    end_of_line: ?EndOfLine = null,
    charset: ?Charset = null,
    trim_trailing_whitespace: ?bool = null,
    insert_final_newline: ?bool = null,
    max_line_length: ?u16 = null,

    // Internal merge state kept between `applyFile` calls so the indentation rules can be
    // resolved after every file is merged. `resolve` clears it on the returned settings.
    raw_active: bool = false,
    raw_indent_size: ?u8 = null,
    raw_tab_width: ?u8 = null,
    indent_size_source: enum { unset, number, tab } = .unset,
};

/// Parses one `.editorconfig` file's text and applies the sections matching `rel_path` (a
/// path relative to the directory holding the file, using `/`) onto `out`; later sections
/// win. Returns whether the file declared `root = true` in its preamble.
pub fn applyFile(source: []const u8, rel_path: []const u8, out: *Settings) bool {
    const root = parseSource(source, rel_path, out);
    resolveIndent(out);
    return root;
}

/// Walks from the directory holding the file at `path` (absolute) up to the filesystem root
/// or the first `.editorconfig` with `root = true`, applies those files farthest first so
/// nearer files win, and resolves the indentation defaults.
pub fn resolve(gpa: Allocator, io: Io, path: []const u8) Settings {
    var out: Settings = .{};
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const dir0 = std.fs.path.dirname(path) orelse return out;
    var dir: []const u8 = dir0;
    var rel: []const u8 = std.fs.path.basename(path);

    const Entry = struct { source: []const u8, rel: []const u8 };
    var entries: std.ArrayList(Entry) = .empty;

    while (true) {
        const candidate = std.fs.path.join(arena, &.{ dir, ".editorconfig" }) catch break;
        const source: ?[]u8 = Io.Dir.cwd().readFileAlloc(io, candidate, arena, .limited(1 << 20)) catch null;
        if (source) |src| {
            entries.append(arena, .{ .source = src, .rel = rel }) catch break;
            if (parseSource(src, "", null)) break;
        }
        if (std.mem.eql(u8, dir, "/")) break;
        const parent = std.fs.path.dirname(dir) orelse break;
        if (std.mem.eql(u8, parent, dir)) break;
        const base = std.fs.path.basename(dir);
        rel = std.mem.concat(arena, u8, &.{ base, "/", rel }) catch break;
        dir = parent;
    }

    var i = entries.items.len;
    while (i > 0) {
        i -= 1;
        _ = applyFile(entries.items[i].source, entries.items[i].rel, &out);
    }
    resolveIndent(&out);
    clearRaw(&out);
    return out;
}

fn parseSource(source: []const u8, rel_path: []const u8, out: ?*Settings) bool {
    var root = false;
    var in_section = false;
    var matching = false;
    var text = source;
    if (std.mem.startsWith(u8, text, "\xef\xbb\xbf")) text = text[3..];

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r\x0b\x0c");
        if (line.len == 0) continue;
        if (line[0] == '#' or line[0] == ';') continue;
        if (line.len >= 2 and line[0] == '[' and line[line.len - 1] == ']') {
            in_section = true;
            const pattern = line[1 .. line.len - 1];
            matching = if (out != null) glob(pattern, rel_path) else false;
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t\r");
        const value = std.mem.trim(u8, line[eq + 1 ..], " \t\r");
        if (!in_section) {
            if (std.ascii.eqlIgnoreCase(key, "root"))
                root = std.ascii.eqlIgnoreCase(value, "true");
            continue;
        }
        if (out) |o| {
            if (matching) applyPair(o, key, value);
        }
    }
    return root;
}

fn applyPair(o: *Settings, key: []const u8, value: []const u8) void {
    const unset = std.ascii.eqlIgnoreCase(value, "unset");
    if (std.ascii.eqlIgnoreCase(key, "indent_style")) {
        if (unset) {
            ensureRaw(o);
            o.indent_style = null;
        } else if (std.ascii.eqlIgnoreCase(value, "space")) {
            ensureRaw(o);
            o.indent_style = .space;
        } else if (std.ascii.eqlIgnoreCase(value, "tab")) {
            ensureRaw(o);
            o.indent_style = .tab;
        }
    } else if (std.ascii.eqlIgnoreCase(key, "indent_size")) {
        if (unset) {
            ensureRaw(o);
            o.indent_size_source = .unset;
            o.raw_indent_size = null;
        } else if (std.ascii.eqlIgnoreCase(value, "tab")) {
            ensureRaw(o);
            o.indent_size_source = .tab;
            o.raw_indent_size = null;
        } else if (parseSize(value)) |n| {
            ensureRaw(o);
            o.indent_size_source = .number;
            o.raw_indent_size = n;
        }
    } else if (std.ascii.eqlIgnoreCase(key, "tab_width")) {
        if (unset) {
            ensureRaw(o);
            o.raw_tab_width = null;
        } else if (parseSize(value)) |n| {
            ensureRaw(o);
            o.raw_tab_width = n;
        }
    } else if (std.ascii.eqlIgnoreCase(key, "end_of_line")) {
        if (unset) {
            o.end_of_line = null;
        } else if (std.ascii.eqlIgnoreCase(value, "lf")) {
            o.end_of_line = .lf;
        } else if (std.ascii.eqlIgnoreCase(value, "crlf")) {
            o.end_of_line = .crlf;
        } else if (std.ascii.eqlIgnoreCase(value, "cr")) {
            o.end_of_line = .cr;
        }
    } else if (std.ascii.eqlIgnoreCase(key, "charset")) {
        if (unset) {
            o.charset = null;
        } else if (std.ascii.eqlIgnoreCase(value, "latin1")) {
            o.charset = .latin1;
        } else if (std.ascii.eqlIgnoreCase(value, "utf-8")) {
            o.charset = .utf_8;
        } else if (std.ascii.eqlIgnoreCase(value, "utf-8-bom")) {
            o.charset = .utf_8_bom;
        } else if (std.ascii.eqlIgnoreCase(value, "utf-16be")) {
            o.charset = .utf_16be;
        } else if (std.ascii.eqlIgnoreCase(value, "utf-16le")) {
            o.charset = .utf_16le;
        }
    } else if (std.ascii.eqlIgnoreCase(key, "trim_trailing_whitespace")) {
        if (unset) {
            o.trim_trailing_whitespace = null;
        } else if (std.ascii.eqlIgnoreCase(value, "true")) {
            o.trim_trailing_whitespace = true;
        } else if (std.ascii.eqlIgnoreCase(value, "false")) {
            o.trim_trailing_whitespace = false;
        }
    } else if (std.ascii.eqlIgnoreCase(key, "insert_final_newline")) {
        if (unset) {
            o.insert_final_newline = null;
        } else if (std.ascii.eqlIgnoreCase(value, "true")) {
            o.insert_final_newline = true;
        } else if (std.ascii.eqlIgnoreCase(value, "false")) {
            o.insert_final_newline = false;
        }
    } else if (std.ascii.eqlIgnoreCase(key, "max_line_length")) {
        if (unset or std.ascii.eqlIgnoreCase(value, "off")) {
            o.max_line_length = null;
        } else if (parseMaxLineLength(value)) |n| {
            o.max_line_length = n;
        }
    }
}

fn parseSize(v: []const u8) ?u8 {
    if (v.len == 0) return null;
    for (v) |c| if (!std.ascii.isDigit(c)) return null;
    const n = std.fmt.parseInt(u8, v, 10) catch return null;
    if (n < 1 or n > 16) return null;
    return n;
}

fn parseMaxLineLength(v: []const u8) ?u16 {
    if (v.len == 0) return null;
    for (v) |c| if (!std.ascii.isDigit(c)) return null;
    const n = std.fmt.parseInt(u16, v, 10) catch return null;
    if (n == 0) return null;
    return n;
}

fn ensureRaw(o: *Settings) void {
    if (o.raw_active) return;
    o.raw_active = true;
    o.raw_indent_size = o.indent_size;
    o.indent_size_source = if (o.indent_size != null) .number else .unset;
    o.raw_tab_width = o.tab_width;
}

fn resolveIndent(o: *Settings) void {
    if (!o.raw_active) return;
    const width = o.raw_tab_width;
    const size: ?u8 = switch (o.indent_size_source) {
        .number => o.raw_indent_size,
        .tab => width,
        .unset => if (o.indent_style == .tab) width else null,
    };
    o.indent_size = size;
    o.tab_width = width orelse size;
}

fn clearRaw(o: *Settings) void {
    o.raw_active = false;
    o.raw_indent_size = null;
    o.raw_tab_width = null;
    o.indent_size_source = .unset;
}

const max_match_steps: usize = 1_000_000;

const Cont = struct {
    pat: []const u8,
    next: ?*const Cont,
};

/// Whether `pattern` matches `path` under EditorConfig glob rules. A pattern without a path
/// separator matches the file name at any depth; a pattern with one is relative to the
/// directory holding the `.editorconfig` (a leading `/` is stripped).
pub fn glob(pattern: []const u8, path: []const u8) bool {
    var budget: usize = max_match_steps;
    if (pattern.len == 0) return path.len == 0;
    if (!hasPathSeparator(pattern)) return matchAnyLevel(pattern, path, &budget);
    var pat = pattern;
    if (pat[0] == '/') pat = pat[1..];
    if (std.mem.startsWith(u8, pat, "**/")) return matchAnyLevel(pat[3..], path, &budget);
    return matchPat(pat, null, path, 0, &budget);
}

fn matchAnyLevel(pat: []const u8, path: []const u8, budget: *usize) bool {
    if (matchPat(pat, null, path, 0, budget)) return true;
    for (path, 0..) |c, i| {
        if (c == '/' and matchPat(pat, null, path, i + 1, budget)) return true;
    }
    return false;
}

fn hasPathSeparator(pat: []const u8) bool {
    var i: usize = 0;
    while (i < pat.len) {
        switch (pat[i]) {
            '\\' => {
                if (i + 1 < pat.len and pat[i + 1] == '/') return true;
                i += @min(@as(usize, 2), pat.len - i);
            },
            '[' => {
                if (findClass(pat, i)) |cls| {
                    i = cls.close + 1;
                } else {
                    i += 1;
                }
            },
            '/' => return true,
            else => i += 1,
        }
    }
    return false;
}

const Class = struct {
    inner: []const u8,
    close: usize,
};

/// The class starting at `pat[open] == '['`, or null when it is unclosed or contains an
/// unescaped `/` (which EditorConfig treats as a literal bracket instead).
fn findClass(pat: []const u8, open: usize) ?Class {
    var i = open + 1;
    while (i < pat.len) {
        switch (pat[i]) {
            '\\' => {
                if (i + 1 >= pat.len) return null;
                i += 2;
            },
            '/' => return null,
            ']' => return .{ .inner = pat[open + 1 .. i], .close = i },
            else => i += 1,
        }
    }
    return null;
}

const Codepoint = struct {
    cp: u21,
    next: usize,
};

fn readCodepoint(s: []const u8, i: usize) Codepoint {
    const b = s[i];
    if (b < 0x80) return .{ .cp = b, .next = i + 1 };
    const len = std.unicode.utf8ByteSequenceLength(b) catch return .{ .cp = b, .next = i + 1 };
    if (i + len > s.len) return .{ .cp = b, .next = i + 1 };
    const cp = std.unicode.utf8Decode(s[i..][0..len]) catch return .{ .cp = b, .next = i + 1 };
    return .{ .cp = cp, .next = i + len };
}

const ClassChar = struct {
    cp: u21,
    next: usize,
};

fn readClassChar(s: []const u8, i: usize) ClassChar {
    if (s[i] == '\\' and i + 1 < s.len) {
        const r = readCodepoint(s, i + 1);
        return .{ .cp = r.cp, .next = r.next };
    }
    const r = readCodepoint(s, i);
    return .{ .cp = r.cp, .next = r.next };
}

fn classMatches(inner: []const u8, cp: u21) bool {
    var i: usize = 0;
    var negated = false;
    if (inner.len > 0 and (inner[0] == '!' or inner[0] == '^')) {
        negated = true;
        i = 1;
    }
    var matched = false;
    while (i < inner.len) {
        const first = readClassChar(inner, i);
        i = first.next;
        if (i < inner.len and inner[i] == '-' and i + 1 < inner.len) {
            const second = readClassChar(inner, i + 1);
            if (first.cp <= cp and cp <= second.cp) matched = true;
            i = second.next;
            continue;
        }
        if (first.cp == cp) matched = true;
    }
    return if (negated) !matched else matched;
}

const Brace = struct {
    close: usize,
    has_comma: bool,
};

fn findBrace(pat: []const u8) ?Brace {
    var depth: usize = 1;
    var i: usize = 1;
    var has_comma = false;
    while (i < pat.len) {
        switch (pat[i]) {
            '\\' => {
                if (i + 1 >= pat.len) return null;
                i += 2;
            },
            '[' => {
                if (findClass(pat, i)) |cls| {
                    i = cls.close + 1;
                } else {
                    i += 1;
                }
            },
            '{' => {
                depth += 1;
                i += 1;
            },
            '}' => {
                depth -= 1;
                if (depth == 0) return .{ .close = i, .has_comma = has_comma };
                i += 1;
            },
            ',' => {
                if (depth == 1) has_comma = true;
                i += 1;
            },
            else => i += 1,
        }
    }
    return null;
}

fn findTopLevelComma(s: []const u8, start: usize) ?usize {
    var depth: usize = 0;
    var i = start;
    while (i < s.len) {
        switch (s[i]) {
            '\\' => {
                i += if (i + 1 < s.len) 2 else 1;
            },
            '[' => {
                if (findClass(s, i)) |cls| {
                    i = cls.close + 1;
                } else {
                    i += 1;
                }
            },
            '{' => {
                depth += 1;
                i += 1;
            },
            '}' => {
                if (depth > 0) depth -= 1;
                i += 1;
            },
            ',' => {
                if (depth == 0) return i;
                i += 1;
            },
            else => i += 1,
        }
    }
    return null;
}

const Range = struct {
    lo: i64,
    hi: i64,
};

fn isInteger(s: []const u8) bool {
    if (s.len == 0) return false;
    var i: usize = 0;
    if (s[0] == '+' or s[0] == '-') i = 1;
    if (i >= s.len) return false;
    while (i < s.len) : (i += 1) {
        if (!std.ascii.isDigit(s[i])) return false;
    }
    return true;
}

fn parseRange(content: []const u8) ?Range {
    const dots = std.mem.indexOf(u8, content, "..") orelse return null;
    const a = content[0..dots];
    const b = content[dots + 2 ..];
    if (!isInteger(a) or !isInteger(b)) return null;
    const lo = std.fmt.parseInt(i64, a, 10) catch return null;
    const hi = std.fmt.parseInt(i64, b, 10) catch return null;
    return .{ .lo = lo, .hi = hi };
}

fn matchRange(
    lo: i64,
    hi: i64,
    rest: []const u8,
    cont: ?*const Cont,
    path: []const u8,
    pos: usize,
    budget: *usize,
) bool {
    var i = pos;
    var negative = false;
    if (i < path.len and (path[i] == '-' or path[i] == '+')) {
        negative = path[i] == '-';
        i += 1;
    }
    const digits_start = i;
    while (i < path.len and std.ascii.isDigit(path[i])) : (i += 1) {
        const len = i - digits_start + 1;
        if (len > 1 and path[digits_start] == '0') break;
        const mag = std.fmt.parseInt(i128, path[digits_start .. i + 1], 10) catch break;
        const val: i128 = if (negative) -mag else mag;
        if (val < @as(i128, lo) or val > @as(i128, hi)) continue;
        if (matchPat(rest, cont, path, i + 1, budget)) return true;
    }
    return false;
}

fn matchPat(pat: []const u8, cont: ?*const Cont, path: []const u8, pos: usize, budget: *usize) bool {
    if (budget.* == 0) return false;
    budget.* -= 1;
    if (pat.len == 0) {
        if (cont) |c| return matchPat(c.pat, c.next, path, pos, budget);
        return pos == path.len;
    }
    switch (pat[0]) {
        '\\' => {
            if (pat.len == 1) {
                if (pos < path.len and path[pos] == '\\')
                    return matchPat(pat[1..], cont, path, pos + 1, budget);
                return false;
            }
            if (pos < path.len and path[pos] == pat[1])
                return matchPat(pat[2..], cont, path, pos + 1, budget);
            return false;
        },
        '*' => {
            var n: usize = 1;
            while (n < pat.len and pat[n] == '*') n += 1;
            const rest = pat[n..];
            if (n >= 2) {
                var k = pos;
                while (true) {
                    if (matchPat(rest, cont, path, k, budget)) return true;
                    if (k == path.len) break;
                    k += 1;
                }
                return false;
            }
            var k = pos;
            while (true) {
                if (matchPat(rest, cont, path, k, budget)) return true;
                if (k == path.len or path[k] == '/') break;
                k += 1;
            }
            return false;
        },
        '?' => {
            if (pos >= path.len) return false;
            const cp = readCodepoint(path, pos);
            if (cp.cp == '/') return false;
            return matchPat(pat[1..], cont, path, cp.next, budget);
        },
        '[' => {
            if (findClass(pat, 0)) |cls| {
                if (pos >= path.len) return false;
                const cp = readCodepoint(path, pos);
                if (cp.cp != '/' and classMatches(cls.inner, cp.cp))
                    return matchPat(pat[cls.close + 1 ..], cont, path, cp.next, budget);
                return false;
            }
            if (pos < path.len and path[pos] == '[')
                return matchPat(pat[1..], cont, path, pos + 1, budget);
            return false;
        },
        '{' => {
            if (findBrace(pat)) |b| {
                const inner = pat[1..b.close];
                const rest = pat[b.close + 1 ..];
                if (b.has_comma) {
                    const branch_cont: Cont = .{ .pat = rest, .next = cont };
                    var start: usize = 0;
                    while (true) {
                        const comma = findTopLevelComma(inner, start);
                        const end = comma orelse inner.len;
                        if (matchPat(inner[start..end], &branch_cont, path, pos, budget)) return true;
                        if (comma) |k| {
                            start = k + 1;
                        } else break;
                    }
                    return false;
                }
                if (parseRange(inner)) |r| return matchRange(r.lo, r.hi, rest, cont, path, pos, budget);
                if (pos < path.len and path[pos] == '{')
                    return matchPat(pat[1..], cont, path, pos + 1, budget);
                return false;
            }
            if (pos < path.len and path[pos] == '{')
                return matchPat(pat[1..], cont, path, pos + 1, budget);
            return false;
        },
        '/' => {
            if (pat.len >= 4 and pat[1] == '*' and pat[2] == '*' and pat[3] == '/') {
                if (pos >= path.len or path[pos] != '/') return false;
                const rest = pat[4..];
                if (matchPat(rest, cont, path, pos + 1, budget)) return true;
                var k = pos + 1;
                while (k < path.len) : (k += 1) {
                    if (path[k] == '/' and matchPat(rest, cont, path, k + 1, budget)) return true;
                }
                return false;
            }
            if (pos < path.len and path[pos] == '/')
                return matchPat(pat[1..], cont, path, pos + 1, budget);
            return false;
        },
        else => {
            if (pos < path.len and path[pos] == pat[0])
                return matchPat(pat[1..], cont, path, pos + 1, budget);
            return false;
        },
    }
}

const t = std.testing;

fn expectGlob(pattern: []const u8, path: []const u8, want: bool) !void {
    try t.expectEqual(want, glob(pattern, path));
}

test "glob star, double star, and question mark" {
    try expectGlob("*.c", "a.c", true);
    try expectGlob("*.c", "dir/a.c", true);
    try expectGlob("*.c", "dir/sub/a.c", true);
    try expectGlob("a*e.c", "ae.c", true);
    try expectGlob("a*e.c", "abcde.c", true);
    try expectGlob("*.c", "dir/a/e.c", true);
    try expectGlob("dir/*.c", "dir/a.c", true);
    try expectGlob("dir/*.c", "dir/sub/a.c", false);
    try expectGlob("dir/*.c", "dir/a/e.c", false);
    try expectGlob("/dir/*.c", "dir/a.c", true);
    try expectGlob("a**z.c", "a/z.c", true);
    try expectGlob("a**z.c", "amnz.c", true);
    try expectGlob("a**z.c", "a/mn/z.c", true);
    try expectGlob("d/**/z.c", "d/z.c", true);
    try expectGlob("d/**/z.c", "d/mn/z.c", true);
    try expectGlob("d/**/z.c", "d/mn/q/z.c", true);
    try expectGlob("d/**/z.c", "d/z.c", true);
    try expectGlob("d/**/z.c", "dx/z.c", false);
    try expectGlob("**/foo.c", "foo.c", true);
    try expectGlob("**/foo.c", "a/b/foo.c", true);
    try expectGlob("som?.c", "some.c", true);
    try expectGlob("som?.c", "som.c", false);
    try expectGlob("som?.c", "something.c", false);
    try expectGlob("som?.c", "som/.c", false);
    try expectGlob("?.c", "é.c", true);
}

test "glob brackets and escapes" {
    try expectGlob("[ab].c", "a.c", true);
    try expectGlob("[ab].c", "c.c", false);
    try expectGlob("[!ab].c", "c.c", true);
    try expectGlob("[!ab].c", "a.c", false);
    try expectGlob("[d-g].c", "f.c", true);
    try expectGlob("[d-g].c", "h.c", false);
    try expectGlob("[!d-g].c", "h.c", true);
    try expectGlob("[!d-g].c", "f.c", false);
    try expectGlob("[-ab].c", "-.c", true);
    try expectGlob("[[\\]ab].c", "].c", true);
    try expectGlob("[[ab]].c", "b].c", true);
    try expectGlob("\\*.c", "*.c", true);
    try expectGlob("\\*.c", "a.c", false);
    try expectGlob("\\{a\\}.c", "{a}.c", true);
    try expectGlob("a\\,b.c", "a,b.c", true);
    try expectGlob("ab[cd", "ab[cd", true);
    try expectGlob("中文.txt", "中文.txt", true);
    try expectGlob("中文?.txt", "中文x.txt", true);
}

test "glob braces and numeric ranges" {
    try expectGlob("*.{py,js,html}", "test.py", true);
    try expectGlob("*.{py,js,html}", "test.js", true);
    try expectGlob("*.{py,js,html}", "test.pyc", false);
    try expectGlob("{single}.b", "{single}.b", true);
    try expectGlob("{single}.b", ".b", false);
    try expectGlob("{}.c", "{}.c", true);
    try expectGlob("a{b,c,}.d", "a.d", true);
    try expectGlob("a{b,c,}.d", "ab.d", true);
    try expectGlob("a{b,c,}.d", "ac.d", true);
    try expectGlob("a{b,c,}.d", "a,.d", false);
    try expectGlob("{word,{also},this}.g", "word.g", true);
    try expectGlob("{word,{also},this}.g", "this.g", true);
    try expectGlob("{word,{also},this}.g", "{also}.g", true);
    try expectGlob("{word,{also},this}.g", "also.g", false);
    try expectGlob("{{a,b},c}.k", "a.k", true);
    try expectGlob("{{a,b},c}.k", "b.k", true);
    try expectGlob("{{a,b},c}.k", "c.k", true);
    try expectGlob("{{a,b},c}.k", "{a,b}.k", false);
    try expectGlob("{a,{b,c}}.l", "b.l", true);
    try expectGlob("{a,{b,c}}.l", "c.l", true);
    try expectGlob("{a,{b,c}}.l", "a.l", true);
    try expectGlob("{{,b,c{d}.i", "{{,b,c{d}.i", true);
    try expectGlob("{{,b,c{d}.i", "{.i", false);
    try expectGlob("{a\\,b,cd}.txt", "a,b.txt", true);
    try expectGlob("{a\\,b,cd}.txt", "cd.txt", true);
    try expectGlob("{a\\,b,cd}.txt", "a.txt", false);
    try expectGlob("{e,\\},f}.txt", "}.txt", true);
    try expectGlob("{e,\\},f}.txt", "e.txt", true);
    try expectGlob("{g,\\\\,i}.txt", "\\.txt", true);
    try expectGlob("{some,a{*c,b}[ef]}.j", "some.j", true);
    try expectGlob("{some,a{*c,b}[ef]}.j", "abe.j", true);
    try expectGlob("{some,a{*c,b}[ef]}.j", "abf.j", true);
    try expectGlob("{some,a{*c,b}[ef]}.j", "abg.j", false);
    try expectGlob("a{3..120}.txt", "a3.txt", true);
    try expectGlob("a{3..120}.txt", "a60.txt", true);
    try expectGlob("a{3..120}.txt", "a120.txt", true);
    try expectGlob("a{3..120}.txt", "a1.txt", false);
    try expectGlob("a{3..120}.txt", "a121.txt", false);
    try expectGlob("a{3..120}.txt", "a060.txt", false);
    try expectGlob("a{3..120}.txt", "a5a.txt", false);
    try expectGlob("a{-2..3}.txt", "a-1.txt", true);
    try expectGlob("a{-2..3}.txt", "a+2.txt", true);
    try expectGlob("{aardvark..antelope}.txt", "{aardvark..antelope}.txt", true);
    try expectGlob("{aardvark..antelope}.txt", "aardvark.txt", false);
}

test "applyFile parses properties, comments, and section precedence" {
    var s: Settings = .{};
    const root = applyFile(
        \\# comment
        \\; another comment
        \\root = TRUE
        \\
        \\[*]
        \\indent_style = SPACE
        \\indent_size = 2
        \\end_of_line = CRLF
        \\charset = utf-8
        \\trim_trailing_whitespace = true
        \\insert_final_newline = TRUE
        \\max_line_length = 100
        \\unknown_key = ignored
        \\not a pair
        \\
        \\[*.rs]
        \\indent_size = 4
        \\unknown_key = still ignored
        \\
        \\[*.rs]
        \\indent_style = tab
        \\tab_width = 8
        \\
    , "src/main.rs", &s);
    try t.expect(root);
    try t.expectEqual(IndentStyle.tab, s.indent_style.?);
    try t.expectEqual(@as(?u8, 4), s.indent_size);
    try t.expectEqual(@as(?u8, 8), s.tab_width);
    try t.expectEqual(EndOfLine.crlf, s.end_of_line.?);
    try t.expectEqual(Charset.utf_8, s.charset.?);
    try t.expect(s.trim_trailing_whitespace.?);
    try t.expect(s.insert_final_newline.?);
    try t.expectEqual(@as(?u16, 100), s.max_line_length);

    // A section with a slash is relative to the .editorconfig directory.
    var odd: Settings = .{};
    _ = applyFile("[src/*.rs]\nend_of_line = lf\n", "src/main.rs", &odd);
    try t.expectEqual(EndOfLine.lf, odd.end_of_line.?);
    var other: Settings = .{};
    _ = applyFile("[src/*.rs]\nend_of_line = lf\n", "lib/main.rs", &other);
    try t.expectEqual(@as(?EndOfLine, null), other.end_of_line);
    var nested: Settings = .{};
    _ = applyFile("[x/*.rs]\nend_of_line = lf\n", "a/x/main.rs", &nested);
    try t.expectEqual(@as(?EndOfLine, null), nested.end_of_line);
}

test "applyFile handles unset, invalid values, BOM, and blank values" {
    var s: Settings = .{};
    _ = applyFile(
        "\xef\xbb\xbf[*]\nindent_style = space\nindent_size = 2\ntab_width = 4\ncharset = utf-8-bom\nmax_line_length = 80\n",
        "a.txt",
        &s,
    );
    try t.expectEqual(IndentStyle.space, s.indent_style.?);
    try t.expectEqual(@as(?u8, 2), s.indent_size);
    try t.expectEqual(@as(?u8, 4), s.tab_width);
    try t.expectEqual(Charset.utf_8_bom, s.charset.?);
    try t.expectEqual(@as(?u16, 80), s.max_line_length);

    _ = applyFile(
        "[*]\nindent_size = unset\ntab_width = UNSET\ncharset = unset\nmax_line_length = unset\ntrim_trailing_whitespace = maybe\nindent_style = invalid\n",
        "a.txt",
        &s,
    );
    try t.expectEqual(@as(?u8, null), s.indent_size);
    try t.expectEqual(@as(?u8, null), s.tab_width);
    try t.expectEqual(@as(?Charset, null), s.charset);
    try t.expectEqual(@as(?u16, null), s.max_line_length);
    try t.expectEqual(@as(?bool, null), s.trim_trailing_whitespace);
    // Invalid values leave the earlier valid value alone.
    try t.expectEqual(IndentStyle.space, s.indent_style.?);

    var off: Settings = .{};
    _ = applyFile("[*]\nmax_line_length = 100\n[*]\nmax_line_length = off\n", "a.txt", &off);
    try t.expectEqual(@as(?u16, null), off.max_line_length);

    // Invalid or out-of-range sizes are ignored.
    var sizes: Settings = .{};
    _ = applyFile("[*]\nindent_size = 02\ntab_width = 0\n", "a.txt", &sizes);
    try t.expectEqual(@as(?u8, 2), sizes.indent_size);
    try t.expectEqual(@as(?u8, 2), sizes.tab_width);
    var too_big: Settings = .{};
    _ = applyFile("[*]\nindent_size = 17\ntab_width = 99\n", "a.txt", &too_big);
    try t.expectEqual(@as(?u8, null), too_big.indent_size);
    try t.expectEqual(@as(?u8, null), too_big.tab_width);
}

test "indentation properties resolve per the spec" {
    // indent_size = tab uses tab_width.
    var tab: Settings = .{};
    _ = applyFile("[*]\nindent_size = tab\ntab_width = 8\n", "a.rs", &tab);
    try t.expectEqual(@as(?u8, 8), tab.indent_size);
    try t.expectEqual(@as(?u8, 8), tab.tab_width);

    // indent_style = tab with indent_size unset uses tab_width.
    var style_only: Settings = .{};
    _ = applyFile("[*]\nindent_style = tab\ntab_width = 4\n", "a.rs", &style_only);
    try t.expectEqual(@as(?u8, 4), style_only.indent_size);
    try t.expectEqual(@as(?u8, 4), style_only.tab_width);

    // indent_size set with tab_width unset gives tab_width = indent_size.
    var size_only: Settings = .{};
    _ = applyFile("[*]\nindent_size = 3\n", "a.rs", &size_only);
    try t.expectEqual(@as(?u8, 3), size_only.indent_size);
    try t.expectEqual(@as(?u8, 3), size_only.tab_width);

    // Nearer files and later sections re-resolve against the earlier raw values.
    var near: Settings = .{};
    _ = applyFile("[*]\nindent_size = 2\n", "a.rs", &near);
    _ = applyFile("[*]\nindent_size = 4\n", "a.rs", &near);
    try t.expectEqual(@as(?u8, 4), near.indent_size);
    try t.expectEqual(@as(?u8, 4), near.tab_width);
    _ = applyFile("[*]\ntab_width = 6\n", "a.rs", &near);
    try t.expectEqual(@as(?u8, 4), near.indent_size);
    try t.expectEqual(@as(?u8, 6), near.tab_width);
    _ = applyFile("[*]\nindent_size = tab\n", "a.rs", &near);
    try t.expectEqual(@as(?u8, 6), near.indent_size);
    try t.expectEqual(@as(?u8, 6), near.tab_width);
    _ = applyFile("[*]\nindent_size = unset\nindent_style = unset\ntab_width = unset\n", "a.rs", &near);
    try t.expectEqual(@as(?u8, null), near.indent_size);
    try t.expectEqual(@as(?u8, null), near.tab_width);
}

fn writeFile(dir: Io.Dir, io: Io, sub_path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(sub_path)) |d| try dir.createDirPath(io, d);
    try dir.writeFile(io, .{ .sub_path = sub_path, .data = data });
}

test "resolve walks parent directories, nearer wins, and root stops the walk" {
    const gpa = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", gpa);
    defer gpa.free(base);

    try writeFile(tmp.dir, t.io, ".editorconfig",
        \\root = true
        \\[*]
        \\end_of_line = lf
        \\indent_style = space
        \\tab_width = 4
        \\max_line_length = 80
        \\
    );
    try writeFile(tmp.dir, t.io, "proj/.editorconfig",
        \\[*.rs]
        \\end_of_line = crlf
        \\indent_size = 2
        \\trim_trailing_whitespace = true
        \\max_line_length = unset
        \\
    );
    try writeFile(tmp.dir, t.io, "proj/sub/.editorconfig",
        \\[*.rs]
        \\indent_size = 4
        \\insert_final_newline = true
        \\
    );
    try writeFile(tmp.dir, t.io, "proj/sub/main.rs", "fn main() {}\n");

    const rs_path = try std.fs.path.join(gpa, &.{ base, "proj", "sub", "main.rs" });
    defer gpa.free(rs_path);
    const rs = resolve(gpa, t.io, rs_path);
    try t.expectEqual(EndOfLine.crlf, rs.end_of_line.?);
    try t.expectEqual(IndentStyle.space, rs.indent_style.?);
    try t.expectEqual(@as(?u8, 4), rs.indent_size);
    try t.expectEqual(@as(?u8, 4), rs.tab_width);
    try t.expect(rs.trim_trailing_whitespace.?);
    try t.expect(rs.insert_final_newline.?);
    try t.expectEqual(@as(?u16, null), rs.max_line_length);

    // The unresolved internals are cleared on the returned value.
    try t.expect(!rs.raw_active);

    // A file that matches no inner section still sees the outer settings.
    const py_path = try std.fs.path.join(gpa, &.{ base, "proj", "sub", "main.py" });
    defer gpa.free(py_path);
    const py = resolve(gpa, t.io, py_path);
    try t.expectEqual(EndOfLine.lf, py.end_of_line.?);
    try t.expectEqual(@as(?u8, null), py.indent_size);
    try t.expectEqual(@as(?u8, 4), py.tab_width);
    try t.expectEqual(IndentStyle.space, py.indent_style.?);

    // root = true in a middle directory stops the walk before the parent above it.
    try writeFile(tmp.dir, t.io, "proj2/.editorconfig",
        \\root = true
        \\[*]
        \\trim_trailing_whitespace = true
        \\
    );
    try writeFile(tmp.dir, t.io, "proj2/a.txt", "x\n");
    const root2_path = try std.fs.path.join(gpa, &.{ base, "proj2", "a.txt" });
    defer gpa.free(root2_path);
    const stopped = resolve(gpa, t.io, root2_path);
    // The outer `.editorconfig` had max_line_length = 80 and end_of_line = lf.
    try t.expectEqual(@as(?u16, null), stopped.max_line_length);
    try t.expectEqual(@as(?EndOfLine, null), stopped.end_of_line);
    try t.expect(stopped.trim_trailing_whitespace.?);

    // A directory with no .editorconfig of its own still uses its parents'.
    try writeFile(tmp.dir, t.io, "proj/nested/a.rs", "fn a() {}\n");
    const nested_path = try std.fs.path.join(gpa, &.{ base, "proj", "nested", "a.rs" });
    defer gpa.free(nested_path);
    const nested = resolve(gpa, t.io, nested_path);
    try t.expectEqual(EndOfLine.crlf, nested.end_of_line.?);
    try t.expectEqual(@as(?u8, 2), nested.indent_size);
    try t.expectEqual(@as(?u8, 4), nested.tab_width);
    try t.expectEqual(@as(?u16, null), nested.max_line_length);
}
