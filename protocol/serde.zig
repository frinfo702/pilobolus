//! JSON the way `serde_json` and `#[derive(Serialize, Deserialize)]` write and read it, for
//! the protocol types. The Rust server is the other end of the socket, so this must produce
//! byte-for-byte what serde produces and accept what it accepts.
//!
//! Types describe themselves by reflection. What serde takes from attributes, a Zig type
//! declares as `pub const serde: serde.Options = .{ ... }`:
//!
//! | serde | Zig |
//! | --- | --- |
//! | struct fields, in order | struct fields, in order, same names |
//! | `Option<T>` | `?T`, `null` when missing |
//! | `#[serde(default)]` | a field default |
//! | `skip_serializing_if = "Option::is_none"` / `"Vec::is_empty"` | `.skip_if_empty` |
//! | enum, externally tagged (`"Unit"`, `{"Variant": payload}`) | `union(enum)`/`enum`, the default |
//! | `#[serde(tag = "kind")]` | `.tag = "kind"` |
//! | `#[serde(tag = "kind", content = "items")]` | `.tag`, `.content` |
//! | variant names as written (`PageUp`) | `.case = .pascal`, the default, from `page_up` |
//! | `rename_all = "snake_case"` / `"lowercase"` | `.case = .snake` / `.lower` |
//! | newtype id `struct ViewId(u64)` | `enum(u64) { _ }` |
//! | tuple variant `Rgb(u8, u8, u8)` | `[3]u8` payload |
//! | `serde_json::Value` | `std.json.Value` (numbers kept as written) |
//!
//! A type with other needs (`char`, bit flags) implements `serdeWrite` and `serdeRead`.

const std = @import("std");
const Value = std.json.Value;
const Writer = std.Io.Writer;
const Allocator = std.mem.Allocator;

pub const Case = enum { pascal, snake, lower };

pub const Options = struct {
    /// How enum and union variant names are spelled on the wire.
    case: Case = .pascal,
    /// Internally tagged: the variant name goes in this key, next to the payload's fields.
    tag: ?[]const u8 = null,
    /// Adjacently tagged (with `tag`): the payload goes in this key.
    content: ?[]const u8 = null,
    /// Fields left out when `null` or an empty slice.
    skip_if_empty: []const []const u8 = &.{},
    /// Every optional and slice field is left out when `null` or empty.
    skip_all_empty: bool = false,
};

fn optionsOf(comptime T: type) Options {
    return if (@hasDecl(T, "serde")) T.serde else .{};
}

/// The wire name of the Zig enum or union field `name`.
fn wireName(comptime name: []const u8, comptime case: Case) []const u8 {
    comptime {
        var out: []const u8 = "";
        var upper_next = case == .pascal;
        for (name) |c| {
            if (c == '_' and case != .snake) {
                upper_next = case == .pascal;
                continue;
            }
            out = out ++ [_]u8{if (upper_next) std.ascii.toUpper(c) else c};
            upper_next = false;
        }
        return out;
    }
}

fn isIdNewtype(comptime T: type) bool {
    const info = @typeInfo(T);
    return info == .@"enum" and info.@"enum".mode == .nonexhaustive and info.@"enum".field_names.len == 0;
}

fn skipped(comptime T: type, comptime field: []const u8, value: anytype) bool {
    const opts = comptime optionsOf(T);
    const listed = comptime blk: {
        for (opts.skip_if_empty) |name| {
            if (std.mem.eql(u8, name, field)) break :blk true;
        }
        break :blk false;
    };
    if (!listed and !opts.skip_all_empty) return false;
    return switch (@typeInfo(@TypeOf(value))) {
        .optional => value == null,
        .pointer => |p| p.size == .slice and value.len == 0,
        else => if (listed) @compileError(field ++ " cannot be skipped when empty") else false,
    };
}

// ----------------------------------------------------------------------------------------
// Writing

/// Writes `value` as compact JSON, exactly as `serde_json::to_writer` does.
pub fn write(w: *Writer, value: anytype) Writer.Error!void {
    const T = @TypeOf(value);
    if (T == Value) return writeValue(w, value);
    switch (@typeInfo(T)) {
        .bool => try w.writeAll(if (value) "true" else "false"),
        .int, .comptime_int => try w.print("{d}", .{value}),
        .optional => if (value) |v| try write(w, v) else try w.writeAll("null"),
        .pointer => |p| {
            if (p.size == .one) return write(w, value.*);
            if (p.size != .slice) @compileError("cannot serialize " ++ @typeName(T));
            if (p.child == u8) return writeString(w, value);
            try writeArray(w, value);
        },
        .array => try writeArray(w, &value),
        .@"struct" => {
            if (@hasDecl(T, "serdeWrite")) return value.serdeWrite(w);
            try w.writeByte('{');
            var first = true;
            try writeFields(w, value, &first);
            try w.writeByte('}');
        },
        .@"enum" => |e| {
            if (isIdNewtype(T)) return w.print("{d}", .{@backingInt(value)});
            inline for (e.field_names, e.field_values) |name, tag| {
                if (@backingInt(value) == tag) {
                    return writeString(w, comptime wireName(name, optionsOf(T).case));
                }
            }
            unreachable;
        },
        .@"union" => try writeUnion(w, value),
        else => @compileError("cannot serialize " ++ @typeName(T)),
    }
}

fn writeArray(w: *Writer, items: anytype) Writer.Error!void {
    try w.writeByte('[');
    for (items, 0..) |item, i| {
        if (i > 0) try w.writeByte(',');
        try write(w, item);
    }
    try w.writeByte(']');
}

/// Writes the fields of struct `value` as `"name":value` pairs, comma separated.
fn writeFields(w: *Writer, value: anytype, first: *bool) Writer.Error!void {
    const T = @TypeOf(value);
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        const v = @field(value, name);
        if (!skipped(T, name, v)) {
            if (!first.*) try w.writeByte(',');
            first.* = false;
            try writeString(w, name);
            try w.writeByte(':');
            try write(w, v);
        }
    }
}

fn writeUnion(w: *Writer, value: anytype) Writer.Error!void {
    const T = @TypeOf(value);
    const opts = comptime optionsOf(T);
    switch (value) {
        inline else => |payload, tag| {
            const name = comptime wireName(@tagName(tag), opts.case);
            const P = @TypeOf(payload);
            if (opts.tag) |tag_key| {
                try w.writeByte('{');
                try writeString(w, tag_key);
                try w.writeByte(':');
                try writeString(w, name);
                if (opts.content) |content_key| {
                    if (P != void) {
                        try w.writeByte(',');
                        try writeString(w, content_key);
                        try w.writeByte(':');
                        try write(w, payload);
                    }
                } else if (P != void) {
                    if (@typeInfo(P) != .@"struct") @compileError("an internally tagged variant needs a struct payload");
                    var first = false;
                    try writeFields(w, payload, &first);
                }
                try w.writeByte('}');
            } else if (P == void) {
                try writeString(w, name);
            } else {
                try w.writeByte('{');
                try writeString(w, name);
                try w.writeByte(':');
                try write(w, payload);
                try w.writeByte('}');
            }
        },
    }
}

/// Writes `s` as a JSON string, escaping like `serde_json`: `"`, `\`, the short escapes
/// `\b \f \n \r \t`, other C0 controls as lowercase `\u00xx`, nothing else.
pub fn writeString(w: *Writer, s: []const u8) Writer.Error!void {
    try w.writeByte('"');
    if (std.unicode.utf8ValidateSlice(s)) {
        try writeStringBody(w, s);
    } else {
        // File names are bytes on Unix. JSON is UTF-8, so replace what cannot be encoded
        // rather than writing a string the other side's parser rejects.
        var i: usize = 0;
        while (i < s.len) {
            const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
            const n: usize = @intCast(len);
            if (n > 0 and i + n <= s.len and std.unicode.utf8ValidateSlice(s[i..][0..n])) {
                try writeStringBody(w, s[i..][0..n]);
                i += n;
            } else {
                try w.writeAll("\\ufffd");
                i += 1;
            }
        }
    }
    try w.writeByte('"');
}

/// Escapes valid UTF-8 `s`; the quotes are the caller's.
fn writeStringBody(w: *Writer, s: []const u8) Writer.Error!void {
    var start: usize = 0;
    for (s, 0..) |c, i| {
        const esc: ?[]const u8 = switch (c) {
            '"' => "\\\"",
            '\\' => "\\\\",
            0x08 => "\\b",
            0x0C => "\\f",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            0x00...0x07, 0x0B, 0x0E...0x1F => "",
            else => null,
        };
        if (esc) |e| {
            try w.writeAll(s[start..i]);
            if (e.len > 0) {
                try w.writeAll(e);
            } else {
                try w.print("\\u00{x:0>2}", .{c});
            }
            start = i + 1;
        }
    }
    try w.writeAll(s[start..]);
}

/// Writes a dynamic value compactly, keys in the order they were parsed. Numbers parsed
/// with `parse_numbers = false` come back exactly as they were written. A `.float` built in
/// Zig is printed by Zig's `{d}`, which can differ from `serde_json` (`1e21`, `-0.0`).
fn writeValue(w: *Writer, v: Value) Writer.Error!void {
    switch (v) {
        .null => try w.writeAll("null"),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .integer => |i| try w.print("{d}", .{i}),
        .float => |f| try w.print("{d}", .{f}),
        .number_string => |s| try w.writeAll(s),
        .string => |s| try writeString(w, s),
        .array => |a| {
            try w.writeByte('[');
            for (a.items, 0..) |item, i| {
                if (i > 0) try w.writeByte(',');
                try writeValue(w, item);
            }
            try w.writeByte(']');
        },
        .object => |o| {
            try w.writeByte('{');
            var it = o.iterator();
            var first = true;
            while (it.next()) |e| {
                if (!first) try w.writeByte(',');
                first = false;
                try writeString(w, e.key_ptr.*);
                try w.writeByte(':');
                try writeValue(w, e.value_ptr.*);
            }
            try w.writeByte('}');
        },
    }
}

// ----------------------------------------------------------------------------------------
// Reading

pub const ReadError = error{
    OutOfMemory,
    UnexpectedType,
    MissingField,
    UnknownVariant,
    InvalidNumber,
    WrongLength,
};

/// A decoded value and the arena that holds everything it points to.
pub fn Parsed(comptime T: type) type {
    return struct {
        arena: *std.heap.ArenaAllocator,
        value: T,

        pub fn deinit(self: @This()) void {
            const gpa = self.arena.child_allocator;
            self.arena.deinit();
            gpa.destroy(self.arena);
        }
    };
}

/// Decodes JSON text into a `T`. Everything decoded lives in the returned arena.
pub fn parse(comptime T: type, gpa: Allocator, json: []const u8) (ReadError || std.json.ParseError(std.json.Scanner))!Parsed(T) {
    const arena = try gpa.create(std.heap.ArenaAllocator);
    errdefer gpa.destroy(arena);
    arena.* = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const tree = try std.json.parseFromSliceLeaky(Value, a, json, .{
        .parse_numbers = false,
        .duplicate_field_behavior = .@"error",
    });
    return .{ .arena = arena, .value = try read(T, a, tree) };
}

/// Converts a dynamic value into a `T`, allocating into `arena`.
pub fn read(comptime T: type, arena: Allocator, v: Value) ReadError!T {
    if (T == Value) return v;
    switch (@typeInfo(T)) {
        .bool => return switch (v) {
            .bool => |b| b,
            else => error.UnexpectedType,
        },
        .int => return readInt(T, v),
        .optional => |o| return if (v == .null) null else try read(o.child, arena, v),
        .pointer => |p| {
            if (p.size != .slice) @compileError("cannot deserialize " ++ @typeName(T));
            if (p.child == u8) return switch (v) {
                .string => |s| s,
                else => error.UnexpectedType,
            };
            const items = switch (v) {
                .array => |a| a.items,
                else => return error.UnexpectedType,
            };
            const out = try arena.alloc(p.child, items.len);
            for (items, out) |item, *o| o.* = try read(p.child, arena, item);
            return out;
        },
        .array => |a| {
            const items = switch (v) {
                .array => |arr| arr.items,
                else => return error.UnexpectedType,
            };
            if (items.len != a.len) return error.WrongLength;
            var out: T = undefined;
            for (items, &out) |item, *o| o.* = try read(a.child, arena, item);
            return out;
        },
        .@"struct" => {
            if (@hasDecl(T, "serdeRead")) return T.serdeRead(arena, v);
            const obj = switch (v) {
                .object => |o| o,
                else => return error.UnexpectedType,
            };
            return readFields(T, arena, obj);
        },
        .@"enum" => |e| {
            if (isIdNewtype(T)) return @fromBackingInt(@intCast(try readInt(e.tag_type, v)));
            const s = switch (v) {
                .string => |s| s,
                else => return error.UnexpectedType,
            };
            inline for (e.field_names) |name| {
                if (std.mem.eql(u8, s, comptime wireName(name, optionsOf(T).case))) return @field(T, name);
            }
            return error.UnknownVariant;
        },
        .@"union" => return readUnion(T, arena, v),
        else => @compileError("cannot deserialize " ++ @typeName(T)),
    }
}

fn readInt(comptime T: type, v: Value) ReadError!T {
    return switch (v) {
        .number_string => |s| std.fmt.parseInt(T, s, 10) catch error.InvalidNumber,
        .integer => |i| std.math.cast(T, i) orelse error.InvalidNumber,
        else => error.UnexpectedType,
    };
}

/// Reads the fields of `T` from `obj`, ignoring keys `T` does not have, as serde does.
fn readFields(comptime T: type, arena: Allocator, obj: std.json.ObjectMap) ReadError!T {
    const info = @typeInfo(T).@"struct";
    var out: T = undefined;
    inline for (info.field_names, info.field_types, info.field_attrs) |name, F, attrs| {
        if (obj.get(name)) |fv| {
            @field(out, name) = try read(F, arena, fv);
        } else if (attrs.defaultValue(F)) |d| {
            @field(out, name) = d;
        } else if (@typeInfo(F) == .optional) {
            @field(out, name) = null;
        } else {
            return error.MissingField;
        }
    }
    return out;
}

fn readUnion(comptime T: type, arena: Allocator, v: Value) ReadError!T {
    const opts = comptime optionsOf(T);
    const info = @typeInfo(T).@"union";

    // The variant name, and where its payload is (`null` for a unit variant).
    var name: []const u8 = undefined;
    var payload: ?Value = null;
    if (opts.tag) |tag_key| {
        const obj = switch (v) {
            .object => |o| o,
            else => return error.UnexpectedType,
        };
        name = switch (obj.get(tag_key) orelse return error.MissingField) {
            .string => |s| s,
            else => return error.UnexpectedType,
        };
        payload = if (opts.content) |content_key| obj.get(content_key) else v;
    } else switch (v) {
        .string => |s| name = s,
        .object => |o| {
            if (o.count() != 1) return error.UnexpectedType;
            name = o.keys()[0];
            payload = o.values()[0];
        },
        else => return error.UnexpectedType,
    }

    inline for (info.field_names, info.field_types) |field, F| {
        if (std.mem.eql(u8, name, comptime wireName(field, opts.case))) {
            if (F == void) return @unionInit(T, field, {});
            const p = payload orelse return error.MissingField;
            return @unionInit(T, field, try read(F, arena, p));
        }
    }
    return error.UnknownVariant;
}

test "names follow the declared case" {
    try std.testing.expectEqualStrings("PageUp", comptime wireName("page_up", .pascal));
    try std.testing.expectEqualStrings("Ansi256", comptime wireName("ansi256", .pascal));
    try std.testing.expectEqualStrings("type_definition", comptime wireName("type_definition", .snake));
    try std.testing.expectEqualStrings("pagedown", comptime wireName("page_down", .lower));
}

test "strings escape like serde_json" {
    var buf: [64]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try writeString(&w, "q\"\\/\n\x01\x1b\x7f é");
    try std.testing.expectEqualStrings("\"q\\\"\\\\/\\n\\u0001\\u001b\x7f é\"", w.buffered());
}

test "invalid UTF-8 becomes the replacement character" {
    var buf: [64]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try writeString(&w, "a\xff\xfeb");
    try std.testing.expectEqualStrings("\"a\\ufffd\\ufffdb\"", w.buffered());
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, w.buffered(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("a\u{fffd}\u{fffd}b", parsed.value.string);
}
