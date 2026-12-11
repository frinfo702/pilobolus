//! Deep copies of protocol values, for state that outlives the message it came in: a decoded
//! message lives in its arena (`serde.Parsed`), which is freed once the message is handled.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Copies `value` and every slice it reaches into memory from `gpa`. Free it with `free`.
pub fn clone(comptime T: type, gpa: Allocator, value: T) Allocator.Error!T {
    switch (@typeInfo(T)) {
        .void, .bool, .int, .float, .@"enum" => return value,
        .optional => |o| return if (value) |v| try clone(o.child, gpa, v) else null,
        .array => |a| {
            var out: T = undefined;
            for (&out, value, 0..) |*o, v, i| {
                errdefer for (out[0..i]) |done| free(a.child, gpa, done);
                o.* = try clone(a.child, gpa, v);
            }
            return out;
        },
        .pointer => |p| {
            if (p.size != .slice) @compileError("cannot clone " ++ @typeName(T));
            const out = try gpa.alloc(p.child, value.len);
            for (out, value, 0..) |*o, v, i| {
                errdefer {
                    for (out[0..i]) |done| free(p.child, gpa, done);
                    gpa.free(out);
                }
                o.* = try clone(p.child, gpa, v);
            }
            return out;
        },
        .@"struct" => |s| {
            if (s.layout == .@"packed") return value;
            var out: T = undefined;
            inline for (s.field_names, s.field_types, 0..) |name, F, i| {
                errdefer inline for (s.field_names[0..i], s.field_types[0..i]) |n, G| free(G, gpa, @field(out, n));
                @field(out, name) = try clone(F, gpa, @field(value, name));
            }
            return out;
        },
        .@"union" => |u| {
            inline for (u.field_names, u.field_types) |name, F| {
                if (value == @field(std.meta.Tag(T), name)) {
                    return @unionInit(T, name, try clone(F, gpa, @field(value, name)));
                }
            }
            unreachable;
        },
        else => @compileError("cannot clone " ++ @typeName(T)),
    }
}

/// Frees what `clone` allocated for `value`.
pub fn free(comptime T: type, gpa: Allocator, value: T) void {
    switch (@typeInfo(T)) {
        .void, .bool, .int, .float, .@"enum" => {},
        .optional => |o| if (value) |v| free(o.child, gpa, v),
        .array => |a| for (value) |v| free(a.child, gpa, v),
        .pointer => |p| {
            if (p.size != .slice) @compileError("cannot free " ++ @typeName(T));
            for (value) |v| free(p.child, gpa, v);
            gpa.free(value);
        },
        .@"struct" => |s| {
            if (s.layout == .@"packed") return;
            inline for (s.field_names, s.field_types) |name, F| free(F, gpa, @field(value, name));
        },
        .@"union" => |u| {
            inline for (u.field_names, u.field_types) |name, F| {
                if (value == @field(std.meta.Tag(T), name)) free(F, gpa, @field(value, name));
            }
        },
        else => @compileError("cannot free " ++ @typeName(T)),
    }
}

const testing = std.testing;
const view = @import("view.zig");

test "a cloned view diff outlives its message and frees cleanly" {
    const parsed = try @import("serde.zig").parse(view.ServerMessage, testing.allocator,
        \\{"ViewUpdate":{"view_id":1,"document_id":2,"revision":3,"ack_seq":4,"is_full":true,
        \\"viewport":{"top_line":0,"sub_line_row_offset":0,"total_lines":1,"size":{"width":8,"height":2}},
        \\"mode":"Normal","dirty":false,"title":"t","line_ops":[{"Splice":{"index":0,"delete_count":0,
        \\"insert":[{"text":"héllo","spans":[{"start_byte":0,"end_byte":1,"kind":"Keyword"}],
        \\"marks":[{"start_byte":0,"end_byte":2,"kind":{"diagnostic":"error"}}]}]}}],"selections":[],
        \\"popup":{"anchor":{"line":0,"column_byte":0},"lines":["a","b"]}}}
    );
    const copy = try clone(view.ViewDiff, testing.allocator, parsed.value.view_update);
    parsed.deinit();
    defer free(view.ViewDiff, testing.allocator, copy);
    try testing.expectEqualStrings("héllo", copy.line_ops[0].splice.insert[0].text);
    try testing.expectEqualStrings("b", copy.popup.?.lines[1]);
    try testing.expectEqual(.@"error", copy.line_ops[0].splice.insert[0].marks[0].kind.diagnostic);
}

test "a failed clone leaks nothing" {
    const lines: []const []const u8 = &.{ "one", "two", "three" };
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator, ls: []const []const u8) !void {
            free([]const []const u8, gpa, try clone([]const []const u8, gpa, ls));
        }
    }.run, .{lines});
}
