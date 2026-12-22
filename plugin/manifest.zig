//! Plugin manifest (`plugin.toml`) parser and permission model.
//!
//! A plugin directory contains `plugin.toml` alongside its `.wasm` binary (default
//! `plugin.wasm`). Permissions are deny-by-default: LSP registration, external command
//! execution, and filesystem reads outside the workspace require explicit declaration.

const std = @import("std");
const Allocator = std.mem.Allocator;
const abi = @import("abi.zig");

pub const Permissions = struct {
    /// Allows `backend.register_lsp`, `backend.register_lsp_tool`, and `backend.lsp_request`.
    lsp: bool = false,
    /// Whitelist of command basenames allowed for `backend.exec`. Empty denies all exec.
    exec: [][]u8 = &.{},
    /// Allows opening/reading files outside the workspace root (e.g. via `editor.open_file`).
    fs_read: bool = false,
    /// Environment variables of the attached client `editor.get_client_env` may read.
    client_env: [][]u8 = &.{},

    pub fn deinit(p: *Permissions, gpa: Allocator) void {
        for (p.exec) |cmd| gpa.free(cmd);
        gpa.free(p.exec);
        p.exec = &.{};
        for (p.client_env) |name| gpa.free(name);
        gpa.free(p.client_env);
        p.client_env = &.{};
    }

    /// Matches `command` against the `exec` whitelist.
    /// - `"*"` allows any command.
    /// - Commands containing a path separator (`/` or `\`) must match a whitelist entry
    ///   verbatim, so `exec = ["zls"]` does not allow `/tmp/evil/zls`.
    /// - Bare command names match an identical whitelist entry.
    pub fn allowsExec(p: *const Permissions, command: []const u8) bool {
        if (p.exec.len == 0 or command.len == 0) return false;
        for (p.exec) |allowed| {
            if (std.mem.eql(u8, allowed, "*") or std.mem.eql(u8, allowed, command)) {
                return true;
            }
        }
        return false;
    }

    pub fn clone(p: *const Permissions, gpa: Allocator) Allocator.Error!Permissions {
        var out: Permissions = .{ .lsp = p.lsp, .fs_read = p.fs_read };
        errdefer out.deinit(gpa);
        out.exec = try cloneList(gpa, p.exec);
        out.client_env = try cloneList(gpa, p.client_env);
        return out;
    }

    fn cloneList(gpa: Allocator, list: []const []const u8) Allocator.Error![][]u8 {
        const out = try gpa.alloc([]u8, list.len);
        var built: usize = 0;
        errdefer {
            for (out[0..built]) |s| gpa.free(s);
            gpa.free(out);
        }
        for (list, 0..) |item, i| {
            out[i] = try gpa.dupe(u8, item);
            built += 1;
        }
        return out;
    }
};

pub const Manifest = struct {
    id: []u8,
    name: []u8,
    version: []u8,
    abi_version: u32 = abi.version,
    entry: []u8,
    permissions: Permissions = .{},

    pub fn deinit(m: *Manifest, gpa: Allocator) void {
        gpa.free(m.id);
        gpa.free(m.name);
        gpa.free(m.version);
        gpa.free(m.entry);
        m.permissions.deinit(gpa);
    }

    pub fn clone(m: *const Manifest, gpa: Allocator) Allocator.Error!Manifest {
        const id = try gpa.dupe(u8, m.id);
        errdefer gpa.free(id);
        const name = try gpa.dupe(u8, m.name);
        errdefer gpa.free(name);
        const version = try gpa.dupe(u8, m.version);
        errdefer gpa.free(version);
        const entry = try gpa.dupe(u8, m.entry);
        errdefer gpa.free(entry);
        const permissions = try m.permissions.clone(gpa);
        return .{
            .id = id,
            .name = name,
            .version = version,
            .abi_version = m.abi_version,
            .entry = entry,
            .permissions = permissions,
        };
    }

    /// Creates a minimal manifest for a bare `.wasm` file loaded without `plugin.toml`.
    /// All privileged permissions remain denied unless overridden by `init.lua`.
    pub fn defaultForId(gpa: Allocator, id: []const u8, entry: []const u8) Allocator.Error!Manifest {
        const id_copy = try gpa.dupe(u8, id);
        errdefer gpa.free(id_copy);
        const name_copy = try gpa.dupe(u8, id);
        errdefer gpa.free(name_copy);
        const ver_copy = try gpa.dupe(u8, "0.0.0");
        errdefer gpa.free(ver_copy);
        const entry_copy = try gpa.dupe(u8, entry);
        return .{
            .id = id_copy,
            .name = name_copy,
            .version = ver_copy,
            .abi_version = abi.version,
            .entry = entry_copy,
            .permissions = .{},
        };
    }
};

pub const ParseError = error{
    MissingId,
    InvalidId,
    InvalidEntry,
    UnsupportedAbi,
    SyntaxError,
    UnknownKey,
    OutOfMemory,
};

/// Parses a `plugin.toml` document. Supports top-level keys (`id`, `name`, `version`,
/// `abi_version`, `entry`) and `[permissions]` (`lsp`, `exec`, `fs_read`, `client_env`).
pub fn parse(gpa: Allocator, text: []const u8) ParseError!Manifest {
    var id: ?[]u8 = null;
    var name: ?[]u8 = null;
    var version: ?[]u8 = null;
    var entry: ?[]u8 = null;
    var abi_version: u32 = abi.version;
    var permissions: Permissions = .{};
    errdefer {
        if (id) |s| gpa.free(s);
        if (name) |s| gpa.free(s);
        if (version) |s| gpa.free(s);
        if (entry) |s| gpa.free(s);
        permissions.deinit(gpa);
    }

    const Section = enum { root, permissions };
    var section: Section = .root;

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = stripComment(std.mem.trim(u8, raw_line, " \t\r"));
        if (line.len == 0) continue;

        if (line[0] == '[') {
            if (line[line.len - 1] != ']') return error.SyntaxError;
            const sec = std.mem.trim(u8, line[1 .. line.len - 1], " \t");
            if (std.mem.eql(u8, sec, "permissions")) {
                section = .permissions;
                continue;
            }
            return error.UnknownKey;
        }

        const eq = std.mem.indexOfScalar(u8, line, '=') orelse return error.SyntaxError;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const val = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (key.len == 0 or val.len == 0) return error.SyntaxError;

        switch (section) {
            .root => {
                if (std.mem.eql(u8, key, "id")) {
                    const s = try parseString(gpa, val);
                    if (id) |old| gpa.free(old);
                    id = s;
                } else if (std.mem.eql(u8, key, "name")) {
                    const s = try parseString(gpa, val);
                    if (name) |old| gpa.free(old);
                    name = s;
                } else if (std.mem.eql(u8, key, "version")) {
                    const s = try parseString(gpa, val);
                    if (version) |old| gpa.free(old);
                    version = s;
                } else if (std.mem.eql(u8, key, "entry")) {
                    const s = try parseString(gpa, val);
                    if (entry) |old| gpa.free(old);
                    entry = s;
                } else if (std.mem.eql(u8, key, "abi_version")) {
                    abi_version = std.fmt.parseInt(u32, val, 10) catch return error.SyntaxError;
                } else {
                    return error.UnknownKey;
                }
            },
            .permissions => {
                if (std.mem.eql(u8, key, "lsp")) {
                    permissions.lsp = try parseBool(val);
                } else if (std.mem.eql(u8, key, "fs_read")) {
                    permissions.fs_read = try parseBool(val);
                } else if (std.mem.eql(u8, key, "exec")) {
                    const list = try parseStringArray(gpa, val);
                    for (permissions.exec) |old| gpa.free(old);
                    gpa.free(permissions.exec);
                    permissions.exec = list;
                } else if (std.mem.eql(u8, key, "client_env")) {
                    const list = try parseStringArray(gpa, val);
                    for (permissions.client_env) |old| gpa.free(old);
                    gpa.free(permissions.client_env);
                    permissions.client_env = list;
                } else {
                    return error.UnknownKey;
                }
            },
        }
    }

    const final_id = id orelse return error.MissingId;
    if (!isValidId(final_id)) return error.InvalidId;
    if (abi_version != abi.version) return error.UnsupportedAbi;
    if (entry) |e| {
        if (!isValidEntry(e)) return error.InvalidEntry;
    }

    return .{
        .id = final_id,
        .name = name orelse try gpa.dupe(u8, final_id),
        .version = version orelse try gpa.dupe(u8, "0.0.0"),
        .abi_version = abi_version,
        .entry = entry orelse try gpa.dupe(u8, "plugin.wasm"),
        .permissions = permissions,
    };
}

/// Entry filenames must be a single relative filename with no directory separators or
/// traversal components (`"."`, `".."`), so installing a manifest can never write outside
/// the plugin's directory.
pub fn isValidEntry(entry: []const u8) bool {
    if (entry.len == 0 or entry.len > 128) return false;
    if (std.mem.eql(u8, entry, ".") or std.mem.eql(u8, entry, "..")) return false;
    for (entry) |c| {
        if (c == '/' or c == '\\' or c == 0) return false;
    }
    return true;
}

/// Plugin ids are lowercase ASCII alphanumerics, `-`, or `_`, non-empty.
pub fn isValidId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '-' or c == '_';
        if (!ok) return false;
    }
    return true;
}

fn stripComment(line: []const u8) []const u8 {
    var in_quotes = false;
    var escaped = false;
    for (line, 0..) |c, i| {
        if (escaped) {
            escaped = false;
            continue;
        }
        if (c == '\\' and in_quotes) {
            escaped = true;
            continue;
        }
        if (c == '"') {
            in_quotes = !in_quotes;
            continue;
        }
        if (c == '#' and !in_quotes) return std.mem.trimEnd(u8, line[0..i], " \t");
    }
    return line;
}

fn parseBool(val: []const u8) ParseError!bool {
    if (std.mem.eql(u8, val, "true")) return true;
    if (std.mem.eql(u8, val, "false")) return false;
    return error.SyntaxError;
}

fn parseString(gpa: Allocator, val: []const u8) ParseError![]u8 {
    if (val.len < 2 or val[0] != '"' or val[val.len - 1] != '"') return error.SyntaxError;
    const inner = val[1 .. val.len - 1];
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < inner.len) : (i += 1) {
        if (inner[i] == '\\') {
            i += 1;
            if (i >= inner.len) return error.SyntaxError;
            const ch: u8 = switch (inner[i]) {
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                '"' => '"',
                '\\' => '\\',
                else => return error.SyntaxError,
            };
            try out.append(gpa, ch);
        } else {
            try out.append(gpa, inner[i]);
        }
    }
    return out.toOwnedSlice(gpa);
}

fn parseStringArray(gpa: Allocator, val: []const u8) ParseError![][]u8 {
    if (val.len < 2 or val[0] != '[' or val[val.len - 1] != ']') return error.SyntaxError;
    const inner = std.mem.trim(u8, val[1 .. val.len - 1], " \t");
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |s| gpa.free(s);
        out.deinit(gpa);
    }
    if (inner.len == 0) return out.toOwnedSlice(gpa);

    var pos: usize = 0;
    while (pos < inner.len) {
        while (pos < inner.len and (inner[pos] == ' ' or inner[pos] == '\t' or inner[pos] == ',')) pos += 1;
        if (pos >= inner.len) break;
        if (inner[pos] != '"') return error.SyntaxError;
        const start = pos;
        pos += 1;
        var escaped = false;
        while (pos < inner.len) : (pos += 1) {
            if (escaped) {
                escaped = false;
                continue;
            }
            if (inner[pos] == '\\') {
                escaped = true;
                continue;
            }
            if (inner[pos] == '"') {
                pos += 1;
                break;
            }
        }
        const item = try parseString(gpa, inner[start..pos]);
        try out.append(gpa, item);
    }
    return out.toOwnedSlice(gpa);
}

const testing = std.testing;

test "Manifest: parses valid plugin.toml with permissions" {
    const src =
        \\# Zig language plugin
        \\id = "zig"
        \\name = "Zig Support"
        \\version = "0.1.0"
        \\abi_version = 1
        \\entry = "zig_plugin.wasm"
        \\
        \\[permissions]
        \\lsp = true
        \\exec = ["zls", "zig"] # formatters
        \\fs_read = false
    ;
    var m = try parse(testing.allocator, src);
    defer m.deinit(testing.allocator);

    try testing.expectEqualStrings("zig", m.id);
    try testing.expectEqualStrings("Zig Support", m.name);
    try testing.expectEqualStrings("0.1.0", m.version);
    try testing.expectEqual(@as(u32, 1), m.abi_version);
    try testing.expectEqualStrings("zig_plugin.wasm", m.entry);
    try testing.expect(m.permissions.lsp);
    try testing.expect(!m.permissions.fs_read);
    try testing.expect(m.permissions.allowsExec("zls"));
    try testing.expect(m.permissions.allowsExec("zig"));
    try testing.expect(!m.permissions.allowsExec("/tmp/evil/zig"));
    try testing.expect(!m.permissions.allowsExec("rm"));
}

test "Manifest: rejects missing id, unsupported abi, and traversal entry" {
    try testing.expectError(error.MissingId, parse(testing.allocator, "version = \"1.0.0\"\n"));
    try testing.expectError(error.InvalidId, parse(testing.allocator, "id = \"Bad/Id\"\n"));
    try testing.expectError(error.UnsupportedAbi, parse(testing.allocator, "id = \"ok\"\nabi_version = 99\n"));
    try testing.expectError(error.InvalidEntry, parse(testing.allocator, "id = \"ok\"\nentry = \"../../evil.wasm\"\n"));
    try testing.expectError(error.InvalidEntry, parse(testing.allocator, "id = \"ok\"\nentry = \"sub/plugin.wasm\"\n"));
    try testing.expectError(error.InvalidEntry, parse(testing.allocator, "id = \"ok\"\nentry = \"..\"\n"));
}
