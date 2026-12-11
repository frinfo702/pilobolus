//! A persistent B+ tree with cached summaries. Port of `crates/sum_tree` (from Zed).

const sum_tree = @import("sum_tree.zig");
pub const SumTree = sum_tree.SumTree;
pub const Bias = sum_tree.Bias;
pub const Dim = sum_tree.Dim;
pub const Unit = sum_tree.Unit;
pub const Dimensions = sum_tree.Dimensions;
pub const End = sum_tree.End;
pub const Cursor = sum_tree.Cursor;
pub const FilterCursor = sum_tree.FilterCursor;
pub const Iter = sum_tree.Iter;
pub const cursorNextItem = sum_tree.cursorNextItem;
pub const TreeMap = @import("tree_map.zig").TreeMap;
pub const TreeSet = @import("tree_map.zig").TreeSet;
pub const tree_base = sum_tree.tree_base;
pub const cloneValue = sum_tree.cloneValue;
pub const deinitValue = sum_tree.deinitValue;
pub const oom = sum_tree.oom;

test {
    _ = @import("sum_tree_test.zig");
    _ = @import("tree_map.zig");
}
