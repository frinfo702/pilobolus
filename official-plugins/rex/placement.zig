//! Where a popup's floating Rex pane goes, so it sits where the editor would draw the popup.
//! Kept apart from `plugin.zig`, whose host calls only link in the wasm plugin, so it is tested
//! natively.

const std = @import("std");

/// Fractions of the Rex window: x, y, width, height.
pub const Bounds = [4]f64;

/// In cells of the editor's pane: the anchor, the pane's size and the popup's text.
pub const Placement = struct {
    anchor: struct { row: u16, col: u16 },
    view_size: Size,
    content: Size,

    pub const Size = struct { width: u16, height: u16 };
};

/// Rows and columns a Rex pane's frame takes from its terminal (measured on Rex 2026.12: a
/// floating layer of `h` rows of the window shows `h - 4` of them, and of `w` columns `w - 3`).
/// Tiled panes are taken to have the same frame.
const frame_rows = 4;
const frame_cols = 3;
/// Of them, the rows above the terminal.
const frame_top = 2;

/// Bounds for a popup where the editor would draw it: under the anchor's line, or over it
/// when it does not fit below, its text starting at the anchor's column. `fallback` when the
/// pane's size is unknown or there is no room either way.
pub fn atAnchor(p: Placement, pane_rect: Bounds, fallback: Bounds) Bounds {
    if (pane_rect[2] <= 0 or pane_rect[3] <= 0) return fallback;
    // The window in cells, from the pane's share of it.
    const win_w = (@as(f64, @floatFromInt(p.view_size.width)) + frame_cols) / pane_rect[2];
    const win_h = (@as(f64, @floatFromInt(p.view_size.height)) + frame_rows) / pane_rect[3];
    const pane_x = pane_rect[0] * win_w;
    const pane_y = pane_rect[1] * win_h;
    const row: f64 = @floatFromInt(p.anchor.row);
    const col: f64 = @floatFromInt(p.anchor.col);
    const w = @min(@as(f64, @floatFromInt(p.content.width)) + frame_cols, win_w);
    var h = @as(f64, @floatFromInt(@max(p.content.height, 1))) + frame_rows;
    // The anchor's row in the window, under the pane's frame.
    const anchor_y = pane_y + frame_top + row;
    // Below, the float's frame starts on the row under the anchor's; above, it ends on the
    // row over it. Either way the anchor's line stays in sight.
    const below_top = anchor_y + 1;
    const below_room = win_h - below_top;
    const above_room = anchor_y;
    var y: f64 = undefined;
    if (h <= below_room) {
        y = below_top;
    } else if (h <= above_room) {
        y = anchor_y - h;
    } else if (below_room >= above_room) {
        h = below_room;
        y = below_top;
    } else {
        h = above_room;
        y = 0;
    }
    if (h < frame_rows + 1) return fallback;
    // The float and the pane take the same `frame_cols`, so their left frames are equally
    // wide: the float's margin column sits left of the anchor and its text starts at the
    // anchor's column.
    const x = std.math.clamp(pane_x + col - 1, 0, win_w - w);
    // Rex refuses bounds past the window's edge, rounding included.
    const fx = x / win_w;
    const fy = y / win_h;
    return .{ fx, fy, @min(w / win_w, 1 - fx), @min(h / win_h, 1 - fy) };
}

const testing = std.testing;

const default_bounds: Bounds = .{ 0.5, 0.6, 0.48, 0.36 };
/// A pane that fills the window: 80x20 cells of text, so the window is 83x24.
const whole: Bounds = .{ 0, 0, 1, 1 };

fn at(row: u16, col: u16, width: u16, height: u16) Placement {
    return .{ .anchor = .{ .row = row, .col = col }, .view_size = .{ .width = 80, .height = 20 }, .content = .{ .width = width, .height = height } };
}

/// `b` in window cells (83x24).
fn expectCells(want: [4]f64, b: Bounds) !void {
    const scale = [4]f64{ 83, 24, 83, 24 };
    for (want, b, scale) |w, got, s| try testing.expectApproxEqAbs(w, got * s, 1e-9);
}

test "below, the float's frame starts under the anchor's row" {
    // The anchor's row 5 is the window's 7 (two frame rows above it): the float starts at 8,
    // and its margin column sits left of the anchor's column.
    try expectCells(.{ 9, 8, 23, 7 }, atAnchor(at(5, 10, 20, 3), whole, default_bounds));
}

test "above, when it does not fit below, the frame ends over the anchor's row" {
    // Row 18 is the window's 20; 7 rows end on 19.
    try expectCells(.{ 9, 13, 23, 7 }, atAnchor(at(18, 10, 20, 3), whole, default_bounds));
}

test "too tall either way, it shrinks to the larger side" {
    try expectCells(.{ 9, 8, 23, 16 }, atAnchor(at(5, 10, 20, 30), whole, default_bounds));
    try expectCells(.{ 9, 0, 23, 17 }, atAnchor(at(15, 10, 20, 30), whole, default_bounds));
}

test "no room, or an unknown pane, falls back" {
    var p = at(0, 0, 10, 1);
    p.view_size.height = 2;
    try testing.expectEqual(default_bounds, atAnchor(p, whole, default_bounds));
    try testing.expectEqual(default_bounds, atAnchor(at(5, 10, 20, 3), .{ 0, 0, 0, 1 }, default_bounds));
}
