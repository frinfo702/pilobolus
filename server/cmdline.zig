//! What the `:` prompt can complete to: the command names `executeCommandPrompt` runs, each
//! with a line saying what it does.

const std = @import("std");
const Allocator = std.mem.Allocator;
const oom = @import("../sum_tree/sum_tree.zig").oom;
const view = @import("../protocol/view.zig");

pub const Command = struct {
    name: []const u8,
    detail: []const u8,
};

/// The commands, most used first: completion keeps this order. Aliases (`x`, `bprev`, …) run
/// too but are not offered.
pub const commands = [_]Command{
    .{ .name = "write", .detail = "save the buffer, or save it as a path" },
    .{ .name = "quit", .detail = "close the view (! drops changes)" },
    .{ .name = "wq", .detail = "save and close the view" },
    .{ .name = "edit", .detail = "open a file (:e! reverts the buffer)" },
    .{ .name = "files", .detail = "pick a file in the workspace" },
    .{ .name = "buffer", .detail = "switch to a buffer, or pick one" },
    .{ .name = "buffers", .detail = "pick an open buffer" },
    .{ .name = "bnext", .detail = "next buffer" },
    .{ .name = "bprevious", .detail = "previous buffer" },
    .{ .name = "bdelete", .detail = "close the buffer (! drops changes)" },
    .{ .name = "wall", .detail = "save every buffer" },
    .{ .name = "wqall", .detail = "save every buffer and quit" },
    .{ .name = "qall", .detail = "quit (! drops changes)" },
    .{ .name = "output", .detail = "show *capture*" },
    .{ .name = "ext", .detail = "undo or redo an outside write" },
    .{ .name = "dialect", .detail = "switch keys: helix or vim" },
    .{ .name = "reload", .detail = "reload init.lua" },
};

/// The word `input` completes, or null when it is not a bare command name being typed: empty,
/// past the first word, or after a range.
pub fn stem(input: []const u8) ?[]const u8 {
    if (input.len == 0) return null;
    for (input) |c| if (!std.ascii.isAlphabetic(c)) return null;
    return input;
}

/// The commands whose names start with `word`, allocated in `arena`. One that is exactly
/// `word` and the only match offers nothing: there is nothing left to complete.
pub fn complete(arena: Allocator, word: []const u8) []const view.PickerItem {
    var out: std.ArrayList(view.PickerItem) = .empty;
    for (commands) |c| {
        if (!std.mem.startsWith(u8, c.name, word)) continue;
        out.append(arena, .{ .label = c.name, .detail = c.detail }) catch oom();
    }
    if (out.items.len == 1 and std.mem.eql(u8, out.items[0].label, word)) return &.{};
    return out.items;
}

const testing = std.testing;

test "a prefix completes to the commands it starts, in table order" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const items = complete(arena.allocator(), "b");
    try testing.expectEqual(5, items.len);
    try testing.expectEqualStrings("buffer", items[0].label);
    try testing.expectEqualStrings("bdelete", items[4].label);
    try testing.expectEqual(0, complete(arena.allocator(), "files").len);
    try testing.expectEqual(0, complete(arena.allocator(), "zz").len);
}

test "only a bare first word is completed" {
    try testing.expectEqualStrings("bn", stem("bn").?);
    try testing.expectEqual(null, stem(""));
    try testing.expectEqual(null, stem("e src/"));
    try testing.expectEqual(null, stem("'<,'>s"));
    try testing.expectEqual(null, stem("q!"));
}
