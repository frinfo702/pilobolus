//! Ported from zed-industries/zed@344bcda06a42124147911e689684d48a8853ef6b,
//! `crates/sum_tree/src/cursor.rs` (vendored here as `crates/sum_tree`). Apache-2.0.
//!
//! Cursors walk a `SumTree` in order, keeping their position in a dimension, and seek to a
//! target in it. A cursor borrows its tree: the tree must outlive it and not change.

const std = @import("std");
const Allocator = std.mem.Allocator;
const st = @import("sum_tree.zig");
const SumTree = st.SumTree;
const Bias = st.Bias;
const Dim = st.Dim;
const cloneValue = st.cloneValue;
const deinitValue = st.deinitValue;
const assign = st.assign;

/// Deep enough for any tree: one entry per level, and a node has at least `tree_base`
/// children.
const max_depth = 16;

const AllNodes = struct {
    pub fn matches(_: AllNodes, _: anytype) bool {
        return true;
    }
};

pub fn Cursor(comptime T: type, comptime D: type) type {
    return struct {
        tree: *const Tree,
        gpa: Allocator,
        cx: Tree.Cx,
        stack: [max_depth]Entry = undefined,
        stack_len: u8 = 0,
        /// Where the cursor is: the dimension at the start of `item`.
        position: V,
        did_seek: bool = false,
        at_end: bool,

        const Self = @This();
        const Tree = SumTree(T);
        const Summary = T.Summary;
        pub const V = Dim(D);

        const Entry = struct {
            tree: *const Tree,
            index: u32,
            position: V,
        };

        pub fn init(tree: *const Tree, gpa: Allocator, cx: Tree.Cx) Self {
            return .{ .tree = tree, .gpa = gpa, .cx = cx, .position = st.dimZero(D, cx), .at_end = tree.isEmpty() };
        }

        pub fn deinit(c: *Self) void {
            c.clearStack();
            deinitValue(V, c.gpa, &c.position);
            c.* = undefined;
        }

        fn clearStack(c: *Self) void {
            for (c.stack[0..c.stack_len]) |*e| deinitValue(V, c.gpa, &e.position);
            c.stack_len = 0;
        }

        fn pushEntry(c: *Self, e: Entry) void {
            if (c.stack_len == max_depth) @panic("sum tree too deep");
            c.stack[c.stack_len] = e;
            c.stack_len += 1;
        }

        fn pop(c: *Self) void {
            c.stack_len -= 1;
            deinitValue(V, c.gpa, &c.stack[c.stack_len].position);
        }

        fn top(c: *Self) ?*Entry {
            return if (c.stack_len > 0) &c.stack[c.stack_len - 1] else null;
        }

        fn constTop(c: *const Self) ?*const Entry {
            return if (c.stack_len > 0) &c.stack[c.stack_len - 1] else null;
        }

        fn add(c: *const Self, v: *V, s: *const Summary) void {
            st.dimAdd(D, v, c.gpa, s, c.cx);
        }

        fn zero(c: *const Self) V {
            return st.dimZero(D, c.cx);
        }

        fn copy(c: *const Self, v: *const V) V {
            return cloneValue(V, c.gpa, v);
        }

        pub fn reset(c: *Self) void {
            c.did_seek = false;
            c.at_end = c.tree.isEmpty();
            c.clearStack();
            assign(V, c.gpa, &c.position, c.zero());
        }

        pub fn start(c: *const Self) *const V {
            return &c.position;
        }

        /// The dimension at the end of `item` (or the start, past the end). The caller owns it.
        pub fn end(c: *const Self) V {
            var e = c.copy(&c.position);
            if (c.itemSummary()) |s| c.add(&e, s);
            return e;
        }

        /// Null when the tree is empty or the cursor is before its start or past its end.
        pub fn item(c: *const Self) ?*const T {
            c.assertDidSeek();
            const entry = c.constTop() orelse return null;
            const n = entry.tree.node;
            std.debug.assert(n.isLeaf());
            return if (entry.index == n.len) null else &n.children.leaf[entry.index];
        }

        pub fn itemSummary(c: *const Self) ?*const Summary {
            c.assertDidSeek();
            const entry = c.constTop() orelse return null;
            const n = entry.tree.node;
            std.debug.assert(n.isLeaf());
            return if (entry.index == n.len) null else &n.child_summaries[entry.index];
        }

        pub fn nextItem(c: *const Self) ?*const T {
            c.assertDidSeek();
            if (c.constTop()) |entry| {
                const n = entry.tree.node;
                if (entry.index + 1 == n.len) {
                    const leaf = c.nextLeaf() orelse return null;
                    return &leaf.node.children.leaf[0];
                }
                return &n.children.leaf[entry.index + 1];
            }
            return if (c.at_end) null else c.tree.first();
        }

        fn nextLeaf(c: *const Self) ?*const Tree {
            if (c.stack_len < 2) return null;
            var i = c.stack_len - 1;
            while (i > 0) {
                i -= 1;
                const entry = &c.stack[i];
                if (entry.index + 1 < entry.tree.node.len) {
                    return entry.tree.node.children.internal[entry.index + 1].leftmostLeaf();
                }
            }
            return null;
        }

        pub fn prevItem(c: *const Self) ?*const T {
            c.assertDidSeek();
            if (c.constTop()) |entry| {
                if (entry.index == 0) {
                    const leaf = c.prevLeaf() orelse return null;
                    return &leaf.node.children.leaf[leaf.node.len - 1];
                }
                return &entry.tree.node.children.leaf[entry.index - 1];
            }
            return if (c.at_end) c.tree.last() else null;
        }

        fn prevLeaf(c: *const Self) ?*const Tree {
            if (c.stack_len < 2) return null;
            var i = c.stack_len - 1;
            while (i > 0) {
                i -= 1;
                const entry = &c.stack[i];
                if (entry.index != 0) {
                    return entry.tree.node.children.internal[entry.index - 1].rightmostLeaf();
                }
            }
            return null;
        }

        pub fn prev(c: *Self) void {
            c.searchBackward(AllNodes{});
        }

        /// Moves to the previous item under nodes whose summary `filter.matches`.
        pub fn searchBackward(c: *Self, filter: anytype) void {
            if (!c.did_seek) {
                c.did_seek = true;
                c.at_end = true;
            }

            if (c.at_end) {
                assign(V, c.gpa, &c.position, c.zero());
                c.at_end = c.tree.isEmpty();
                if (!c.tree.isEmpty()) {
                    c.pushEntry(.{
                        .tree = c.tree,
                        .index = c.tree.node.len,
                        .position = st.dimFromSummary(D, c.gpa, c.tree.summary(), c.cx),
                    });
                }
            }

            var descending = false;
            while (c.stack_len > 0) {
                const new_position = if (c.stack_len >= 2) c.copy(&c.stack[c.stack_len - 2].position) else c.zero();
                assign(V, c.gpa, &c.position, new_position);

                const entry = c.top().?;
                if (!descending) {
                    if (entry.index == 0) {
                        c.pop();
                        continue;
                    }
                    entry.index -= 1;
                }

                const n = entry.tree.node;
                for (n.summaries()[0..entry.index]) |*s| c.add(&c.position, s);
                assign(V, c.gpa, &entry.position, c.copy(&c.position));

                descending = filter.matches(&n.child_summaries[entry.index]);
                switch (n.children) {
                    .internal => |*trees| if (descending) {
                        const tree = &trees[entry.index];
                        c.pushEntry(.{ .tree = tree, .index = tree.node.len - 1, .position = c.zero() });
                    },
                    .leaf => if (descending) break,
                }
            }
        }

        pub fn next(c: *Self) void {
            c.searchForward(AllNodes{});
        }

        /// Moves to the next item under nodes whose summary `filter.matches`.
        pub fn searchForward(c: *Self, filter: anytype) void {
            var descend = false;

            if (c.stack_len == 0) {
                if (!c.at_end) {
                    c.pushEntry(.{ .tree = c.tree, .index = 0, .position = c.zero() });
                    descend = true;
                }
                c.did_seek = true;
            }

            while (c.stack_len > 0) {
                const entry = c.top().?;
                const n = entry.tree.node;
                const new_subtree: ?*const Tree = switch (n.children) {
                    .internal => |*trees| blk: {
                        if (!descend) {
                            entry.index += 1;
                            assign(V, c.gpa, &entry.position, c.copy(&c.position));
                        }
                        while (entry.index < n.len) {
                            const next_summary = &n.child_summaries[entry.index];
                            if (filter.matches(next_summary)) break;
                            entry.index += 1;
                            c.add(&entry.position, next_summary);
                            c.add(&c.position, next_summary);
                        }
                        break :blk if (entry.index < n.len) &trees[entry.index] else null;
                    },
                    .leaf => blk: {
                        if (!descend) {
                            const item_summary = &n.child_summaries[entry.index];
                            entry.index += 1;
                            c.add(&entry.position, item_summary);
                            c.add(&c.position, item_summary);
                        }
                        while (entry.index < n.len) {
                            const next_summary = &n.child_summaries[entry.index];
                            if (filter.matches(next_summary)) return;
                            entry.index += 1;
                            c.add(&entry.position, next_summary);
                            c.add(&c.position, next_summary);
                        }
                        break :blk null;
                    },
                };

                if (new_subtree) |subtree| {
                    descend = true;
                    c.pushEntry(.{ .tree = subtree, .index = 0, .position = c.copy(&c.position) });
                } else {
                    descend = false;
                    c.pop();
                }
            }

            c.at_end = c.stack_len == 0;
        }

        fn assertDidSeek(c: *const Self) void {
            if (!c.did_seek) @panic("must call `seek`, `next` or `prev` before calling this method");
        }

        pub fn didSeek(c: *const Self) bool {
            return c.did_seek;
        }

        /// Seeks from the start to `target`. Returns whether it found an item that ends there.
        pub fn seek(c: *Self, target: anytype, bias: Bias) bool {
            c.reset();
            var none: NoAggregate = .{};
            return c.seekInternal(target, bias, &none);
        }

        /// Seeks from where the cursor is (which must have sought before) to `target`.
        pub fn seekForward(c: *Self, target: anytype, bias: Bias) bool {
            var none: NoAggregate = .{};
            return c.seekInternal(target, bias, &none);
        }

        /// Advances to `end` and returns the items passed as a tree, which the caller owns.
        pub fn slice(c: *Self, target: anytype, bias: Bias) Tree {
            var agg: SliceAggregate = .{
                .tree = .init(c.gpa, c.cx),
                .leaf_summary = st.dimZero(Summary, c.cx),
            };
            _ = c.seekInternal(target, bias, &agg);
            deinitValue(Summary, c.gpa, &agg.leaf_summary);
            return agg.tree;
        }

        /// The rest of the tree, as a tree the caller owns.
        pub fn suffix(c: *Self) Tree {
            return c.slice(&st.End{}, .right);
        }

        /// Advances to `end` and returns the items passed measured in dimension `Out`.
        pub fn summary(c: *Self, comptime Out: type, target: anytype, bias: Bias) Dim(Out) {
            var agg: SummaryAggregate(Out) = .{ .value = st.dimZero(Out, c.cx) };
            _ = c.seekInternal(target, bias, &agg);
            return agg.value;
        }

        fn seekInternal(c: *Self, target: anytype, bias: Bias, agg: anytype) bool {
            if (st.cmpTarget(V, target, &c.position, c.cx) == .lt) @panic("cannot seek backward");

            if (!c.did_seek) {
                c.did_seek = true;
                c.pushEntry(.{ .tree = c.tree, .index = 0, .position = c.zero() });
            }

            var ascending = false;
            outer: while (c.top()) |entry| {
                const n = entry.tree.node;
                switch (n.children) {
                    .internal => |*trees| {
                        if (ascending) {
                            entry.index += 1;
                            assign(V, c.gpa, &entry.position, c.copy(&c.position));
                        }
                        while (entry.index < n.len) {
                            const child_summary = &n.child_summaries[entry.index];
                            var child_end = c.copy(&c.position);
                            c.add(&child_end, child_summary);
                            const comparison = st.cmpTarget(V, target, &child_end, c.cx);
                            if (comparison == .gt or (comparison == .eq and bias == .right)) {
                                assign(V, c.gpa, &c.position, child_end);
                                agg.pushTree(c, &trees[entry.index]);
                                entry.index += 1;
                                assign(V, c.gpa, &entry.position, c.copy(&c.position));
                            } else {
                                deinitValue(V, c.gpa, &child_end);
                                c.pushEntry(.{ .tree = &trees[entry.index], .index = 0, .position = c.copy(&c.position) });
                                ascending = false;
                                continue :outer;
                            }
                        }
                    },
                    .leaf => |*items| {
                        while (entry.index < n.len) {
                            const item_summary = &n.child_summaries[entry.index];
                            var child_end = c.copy(&c.position);
                            c.add(&child_end, item_summary);
                            const comparison = st.cmpTarget(V, target, &child_end, c.cx);
                            if (comparison == .gt or (comparison == .eq and bias == .right)) {
                                assign(V, c.gpa, &c.position, child_end);
                                agg.pushItem(c, &items[entry.index], item_summary);
                                entry.index += 1;
                            } else {
                                deinitValue(V, c.gpa, &child_end);
                                agg.endLeaf(c);
                                break :outer;
                            }
                        }
                        agg.endLeaf(c);
                    },
                }
                c.pop();
                ascending = true;
            }

            c.at_end = c.stack_len == 0;

            var end_pos = c.copy(&c.position);
            defer deinitValue(V, c.gpa, &end_pos);
            if (bias == .left) if (c.itemSummary()) |s| c.add(&end_pos, s);
            return st.cmpTarget(V, target, &end_pos, c.cx) == .eq;
        }

        const NoAggregate = struct {
            fn pushTree(_: *NoAggregate, _: *Self, _: *const Tree) void {}
            fn pushItem(_: *NoAggregate, _: *Self, _: *const T, _: *const Summary) void {}
            fn endLeaf(_: *NoAggregate, _: *Self) void {}
        };

        const SliceAggregate = struct {
            tree: Tree,
            leaf_items: [st.node_capacity]T = undefined,
            leaf_summaries: [st.node_capacity]Summary = undefined,
            leaf_len: u8 = 0,
            leaf_summary: Summary,

            fn pushTree(a: *SliceAggregate, c: *Self, tree: *const Tree) void {
                a.tree.append(c.gpa, tree.clone(c.gpa), c.cx);
            }

            fn pushItem(a: *SliceAggregate, c: *Self, it: *const T, s: *const Summary) void {
                a.leaf_items[a.leaf_len] = cloneValue(T, c.gpa, it);
                a.leaf_summaries[a.leaf_len] = cloneValue(Summary, c.gpa, s);
                a.leaf_len += 1;
                st.dimAdd(Summary, &a.leaf_summary, c.gpa, s, c.cx);
            }

            fn endLeaf(a: *SliceAggregate, c: *Self) void {
                var leaf = Tree.fromSummary(c.gpa, a.leaf_summary);
                a.leaf_summary = st.dimZero(Summary, c.cx);
                for (a.leaf_items[0..a.leaf_len], a.leaf_summaries[0..a.leaf_len]) |it, s| {
                    leaf.node.children.leaf[leaf.node.len] = it;
                    leaf.node.child_summaries[leaf.node.len] = s;
                    leaf.node.len += 1;
                }
                a.leaf_len = 0;
                a.tree.append(c.gpa, leaf, c.cx);
            }
        };

        fn SummaryAggregate(comptime Out: type) type {
            return struct {
                value: Dim(Out),

                fn pushTree(a: *@This(), c: *Self, tree: *const Tree) void {
                    st.dimAdd(Out, &a.value, c.gpa, tree.summary(), c.cx);
                }

                fn pushItem(a: *@This(), c: *Self, _: *const T, s: *const Summary) void {
                    st.dimAdd(Out, &a.value, c.gpa, s, c.cx);
                }

                fn endLeaf(_: *@This(), _: *Self) void {}
            };
        }
    };
}

/// A cursor that only stops at items under nodes whose summary `filter.matches`.
pub fn FilterCursor(comptime T: type, comptime D: type, comptime Filter: type) type {
    return struct {
        cursor: Cursor(T, D),
        filter: Filter,

        const Self = @This();

        pub fn init(tree: *const SumTree(T), gpa: Allocator, cx: SumTree(T).Cx, filter: Filter) Self {
            return .{ .cursor = .init(tree, gpa, cx), .filter = filter };
        }

        pub fn deinit(f: *Self) void {
            f.cursor.deinit();
        }

        pub fn start(f: *const Self) *const Dim(D) {
            return f.cursor.start();
        }

        pub fn end(f: *Self) Dim(D) {
            return f.cursor.end();
        }

        pub fn item(f: *const Self) ?*const T {
            return f.cursor.item();
        }

        pub fn itemSummary(f: *const Self) ?*const T.Summary {
            return f.cursor.itemSummary();
        }

        pub fn next(f: *Self) void {
            f.cursor.searchForward(f.filter);
        }

        pub fn prev(f: *Self) void {
            f.cursor.searchBackward(f.filter);
        }

        /// As Rust's `Iterator::next`: the current item, then moves past it.
        pub fn nextItem(f: *Self) ?*const T {
            if (!f.cursor.did_seek) f.next();
            const it = f.item() orelse return null;
            f.next();
            return it;
        }
    };
}

/// Iterates a tree's items in order, without tracking a position.
pub fn Iter(comptime T: type) type {
    return struct {
        tree: *const Tree,
        stack: [max_depth]Entry = undefined,
        stack_len: u8 = 0,

        const Self = @This();
        const Tree = SumTree(T);
        const Entry = struct { tree: *const Tree, index: u32 };

        pub fn init(tree: *const Tree) Self {
            return .{ .tree = tree };
        }

        pub fn next(it: *Self) ?*const T {
            var descend = false;
            if (it.stack_len == 0) {
                it.stack[0] = .{ .tree = it.tree, .index = 0 };
                it.stack_len = 1;
                descend = true;
            }
            while (it.stack_len > 0) {
                const entry = &it.stack[it.stack_len - 1];
                const n = entry.tree.node;
                if (!descend) entry.index += 1;
                switch (n.children) {
                    .internal => |*trees| if (entry.index < n.len) {
                        if (it.stack_len == max_depth) @panic("sum tree too deep");
                        it.stack[it.stack_len] = .{ .tree = &trees[entry.index], .index = 0 };
                        it.stack_len += 1;
                        descend = true;
                        continue;
                    },
                    .leaf => |*items| if (entry.index < n.len) return &items[entry.index],
                }
                descend = false;
                it.stack_len -= 1;
            }
            return null;
        }
    };
}

/// As Rust's `Iterator for Cursor`: the current item (seeking to the first if the cursor has
/// not moved yet), then moves past it.
pub fn cursorNextItem(c: anytype) ?*const @TypeOf(c.*).Tree.Item {
    if (!c.did_seek) c.next();
    const it = c.item() orelse return null;
    c.next();
    return it;
}
