//! Ported from zed-industries/zed@344bcda06a42124147911e689684d48a8853ef6b,
//! `crates/sum_tree/src/sum_tree.rs` (vendored here as `crates/sum_tree`). Apache-2.0.
//!
//! A B+ tree whose nodes cache the summary of their subtree, so that it can be searched
//! along any dimension the summary measures (bytes, lines, …) in logarithmic time. Trees are
//! persistent: nodes are shared between trees by reference count, and a tree changes a node
//! in place only when no other tree holds it (copy on write).
//!
//! # Interfaces (comptime duck typing in place of the Rust traits)
//!
//! An item type `T` declares `pub const Summary` and `summary`, as `summary(self)`,
//! `summary(self, cx)` or `summary(self, gpa, cx)`.
//!
//! A summary type `S` declares `zero()` or `zero(cx)` and `addSummary`, as
//! `addSummary(self, other)`, `addSummary(self, other, cx)` or
//! `addSummary(self, gpa, other, cx)`. It may declare `pub const Context` (the `cx` passed
//! around; `void` when absent).
//!
//! A dimension `D` is either a type with the summary's own interface (`zero` and
//! `addSummary(self, s: *const S, ...)`), or a descriptor that declares `pub const Value` and
//! `zero` / `add(value, s, ...)` with the same arities, for value types that cannot carry
//! methods (a `usize` of bytes, say). `Dim(D)` is the value type either way. A summary type
//! is a dimension of itself.
//!
//! A seek target is a pointer to either a value of the dimension's type, compared by its
//! natural order, or a type declaring `cmpSeek(self, location)` or `cmpSeek(self, location,
//! cx)`. A target of `D1`'s type also seeks a `Dimensions(D1, D2, D3)` by its first part.
//!
//! Any of these values that owns memory declares `clone(self, gpa)` and `deinit(self, gpa)`;
//! the tree calls them where Rust would clone or drop. Running out of memory panics, as it
//! aborts in Rust: rolling back a half-changed persistent tree is not worth its cost here.
//!
//! Not ported: `from_par_iter` and `par_extend` (`fromSlice` builds the same tree on one
//! thread; parallel construction can come back if the benchmarks call for it), `Debug`
//! output, and the proptest strategies.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Order = std.math.Order;

pub const Cursor = @import("cursor.zig").Cursor;
pub const FilterCursor = @import("cursor.zig").FilterCursor;
pub const Iter = @import("cursor.zig").Iter;
pub const cursorNextItem = @import("cursor.zig").cursorNextItem;

/// Half a node's capacity. Small in tests, as upstream, so that they build deep trees; full
/// size in the shipping build and the tests that compare with Rust (see `build.zig`).
pub const tree_base: usize = if (builtin.is_test and @import("build_options").small_sizes) 2 else 6;
pub const node_capacity = 2 * tree_base;

pub fn oom() noreturn {
    @panic("out of memory");
}

fn isContainer(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => true,
        else => false,
    };
}

pub fn hasDecl(comptime T: type, comptime name: []const u8) bool {
    return isContainer(T) and @hasDecl(T, name);
}

fn arity(comptime f: anytype) usize {
    return @typeInfo(@TypeOf(f)).@"fn".param_types.len;
}

/// A copy of `v` that owns its own memory.
pub fn cloneValue(comptime V: type, gpa: Allocator, v: *const V) V {
    if (comptime hasDecl(V, "clone")) {
        const copy = v.clone(gpa);
        return if (@typeInfo(@TypeOf(copy)) == .error_union) copy catch oom() else copy;
    }
    return v.*;
}

pub fn deinitValue(comptime V: type, gpa: Allocator, v: *V) void {
    if (comptime hasDecl(V, "deinit")) v.deinit(gpa);
}

/// Frees `dst`'s old value and moves `src` into it.
pub fn assign(comptime V: type, gpa: Allocator, dst: *V, src: V) void {
    deinitValue(V, gpa, dst);
    dst.* = src;
}

/// The context type summaries of type `S` are computed with.
pub fn Context(comptime S: type) type {
    return if (hasDecl(S, "Context")) S.Context else void;
}

/// The value type of dimension `D`.
pub fn Dim(comptime D: type) type {
    return if (hasDecl(D, "Value")) D.Value else D;
}

pub fn dimZero(comptime D: type, cx: anytype) Dim(D) {
    return if (comptime arity(D.zero) == 0) D.zero() else D.zero(cx);
}

/// Adds summary `s` to dimension value `v`.
pub fn dimAdd(comptime D: type, v: *Dim(D), gpa: Allocator, s: anytype, cx: anytype) void {
    if (comptime hasDecl(D, "Value")) {
        switch (comptime arity(D.add)) {
            2 => D.add(v, s),
            3 => D.add(v, s, cx),
            4 => D.add(v, gpa, s, cx),
            else => @compileError(@typeName(D) ++ ".add takes (value, s), (value, s, cx) or (value, gpa, s, cx)"),
        }
    } else switch (comptime arity(D.addSummary)) {
        2 => v.addSummary(s),
        3 => v.addSummary(s, cx),
        4 => v.addSummary(gpa, s, cx),
        else => @compileError(@typeName(D) ++ ".addSummary takes (self, s), (self, s, cx) or (self, gpa, s, cx)"),
    }
}

pub fn dimFromSummary(comptime D: type, gpa: Allocator, s: anytype, cx: anytype) Dim(D) {
    var v = dimZero(D, cx);
    dimAdd(D, &v, gpa, s, cx);
    return v;
}

/// The summary of an item.
pub fn itemSummary(comptime T: type, gpa: Allocator, item: *const T, cx: Context(T.Summary)) T.Summary {
    return switch (comptime arity(T.summary)) {
        1 => item.summary(),
        2 => item.summary(cx),
        3 => item.summary(gpa, cx),
        else => @compileError(@typeName(T) ++ ".summary takes (self), (self, cx) or (self, gpa, cx)"),
    };
}

/// The natural order of two values of a dimension (or key).
pub fn order(comptime V: type, a: *const V, b: *const V) Order {
    return switch (@typeInfo(V)) {
        .int, .float, .comptime_int => std.math.order(a.*, b.*),
        .bool => std.math.order(@intFromBool(a.*), @intFromBool(b.*)),
        .void => .eq,
        .pointer => |p| if (p.size == .slice)
            std.mem.order(p.child, a.*, b.*)
        else
            @compileError(@typeName(V) ++ " has no order"),
        else => if (comptime hasDecl(V, "order"))
            V.order(a.*, b.*)
        else
            @compileError(@typeName(V) ++ " has no order"),
    };
}

const orderOf = order;

/// How a seek target compares with a cursor location of type `V`.
pub fn cmpTarget(comptime V: type, target: anytype, location: *const V, cx: anytype) Order {
    const Target = @typeInfo(@TypeOf(target)).pointer.child;
    if (comptime hasDecl(Target, "cmpSeek")) {
        return if (comptime arity(Target.cmpSeek) == 2) target.cmpSeek(location) else target.cmpSeek(location, cx);
    }
    if (comptime Target == V) return order(V, target, location);
    if (comptime hasDecl(V, "is_dimensions")) return cmpTarget(@TypeOf(location.@"0"), target, &location.@"0", cx);
    @compileError("cannot seek " ++ @typeName(V) ++ " with a " ++ @typeName(Target));
}

/// A dimension that measures nothing (Rust's `()`).
pub const Unit = struct {
    pub const Value = void;
    pub fn zero() void {}
    pub fn add(_: *void, _: anytype) void {}
};

/// Three dimensions measured at once (Rust's `Dimensions`); pass `Unit` for fewer.
pub fn Dimensions(comptime D1: type, comptime D2: type, comptime D3: type) type {
    return struct {
        pub const Value = struct {
            @"0": Dim(D1),
            @"1": Dim(D2),
            @"2": Dim(D3),

            pub const is_dimensions = {};

            pub fn clone(v: *const Value, gpa: Allocator) Value {
                return .{
                    .@"0" = cloneValue(Dim(D1), gpa, &v.@"0"),
                    .@"1" = cloneValue(Dim(D2), gpa, &v.@"1"),
                    .@"2" = cloneValue(Dim(D3), gpa, &v.@"2"),
                };
            }

            pub fn deinit(v: *Value, gpa: Allocator) void {
                deinitValue(Dim(D1), gpa, &v.@"0");
                deinitValue(Dim(D2), gpa, &v.@"1");
                deinitValue(Dim(D3), gpa, &v.@"2");
            }

            /// Lexicographic, as the derived `Ord`.
            pub fn order(a: Value, b: Value) Order {
                inline for (.{ "0", "1", "2" }) |f| {
                    const o = orderOf(@TypeOf(@field(a, f)), &@field(a, f), &@field(b, f));
                    if (o != .eq) return o;
                }
                return .eq;
            }
        };

        pub fn zero(cx: anytype) Value {
            return .{ .@"0" = dimZero(D1, cx), .@"1" = dimZero(D2, cx), .@"2" = dimZero(D3, cx) };
        }

        pub fn add(v: *Value, gpa: Allocator, s: anytype, cx: anytype) void {
            dimAdd(D1, &v.@"0", gpa, s, cx);
            dimAdd(D2, &v.@"1", gpa, s, cx);
            dimAdd(D3, &v.@"2", gpa, s, cx);
        }
    };
}

/// Which side of a position something attaches to.
///
/// Given the buffer `AˇBCD`, the cursor is at offset 1: `.left` attaches it to `A`,
/// `.right` to `B`. In `A«BCˇ»D`, a selection from 1 to 3, the left end is biased right
/// (attached to `B`) and the right end left (attached to `C`).
pub const Bias = enum {
    left,
    right,

    pub fn invert(b: Bias) Bias {
        return switch (b) {
            .left => .right,
            .right => .left,
        };
    }
};

/// A target past every position: seeking it with `.right` reaches the end.
pub const End = struct {
    pub fn cmpSeek(_: End, _: anytype) Order {
        return .gt;
    }
};

/// The sizes of the fewest nodes that hold `count` children, spread evenly so that none
/// underflows.
const NodeSizesIter = struct {
    count: usize,
    node_count: usize,
    index: usize = 0,

    fn init(count: usize) NodeSizesIter {
        return .{ .count = count, .node_count = std.math.divCeil(usize, count, node_capacity) catch unreachable };
    }

    fn next(it: *NodeSizesIter) ?usize {
        if (it.index == it.node_count) return null;
        defer it.index += 1;
        return it.count / it.node_count + @intFromBool(it.index < it.count % it.node_count);
    }
};

/// A B+ tree in which each leaf holds up to `node_capacity` items with their summaries,
/// and each internal node the summary of its subtree.
///
/// A `SumTree` value is a handle to its root: copying the handle does not share the tree
/// (`clone` does), and every handle is released with `deinit`.
pub fn SumTree(comptime T: type) type {
    return struct {
        node: *Node,

        const Self = @This();
        pub const Item = T;
        pub const Summary = T.Summary;
        pub const Cx = Context(Summary);

        pub const Kind = enum { leaf, internal };

        pub const Node = struct {
            ref_count: std.atomic.Value(usize) = .init(1),
            /// 0 for leaves.
            height: u8 = 0,
            len: u8 = 0,
            summary: Summary,
            /// The summaries of `children`, item by item or subtree by subtree.
            child_summaries: [node_capacity]Summary = undefined,
            children: union(Kind) {
                leaf: [node_capacity]T,
                internal: [node_capacity]Self,
            },

            pub fn isLeaf(n: *const Node) bool {
                return n.children == .leaf;
            }

            pub fn summaries(n: *const Node) []const Summary {
                return n.child_summaries[0..n.len];
            }

            pub fn items(n: *const Node) []const T {
                return n.children.leaf[0..n.len];
            }

            pub fn trees(n: *const Node) []const Self {
                return n.children.internal[0..n.len];
            }

            fn isUnderflowing(n: *const Node) bool {
                return n.len < tree_base;
            }

            fn Child(comptime kind: Kind) type {
                return switch (kind) {
                    .leaf => T,
                    .internal => Self,
                };
            }

            fn array(n: *Node, comptime kind: Kind) *[node_capacity]Child(kind) {
                return &@field(n.children, @tagName(kind));
            }

            fn constArray(n: *const Node, comptime kind: Kind) *const [node_capacity]Child(kind) {
                return &@field(n.children, @tagName(kind));
            }

            /// Appends a child and its summary, both moved in.
            fn push(n: *Node, comptime kind: Kind, child: Child(kind), child_summary: Summary) void {
                std.debug.assert(n.len < node_capacity);
                n.array(kind)[n.len] = child;
                n.child_summaries[n.len] = child_summary;
                n.len += 1;
            }
        };

        fn cloneChild(comptime kind: Kind, gpa: Allocator, c: *const Node.Child(kind)) Node.Child(kind) {
            return switch (kind) {
                .leaf => cloneValue(T, gpa, c),
                .internal => c.clone(gpa),
            };
        }

        fn deinitChild(comptime kind: Kind, gpa: Allocator, c: *Node.Child(kind)) void {
            switch (kind) {
                .leaf => deinitValue(T, gpa, c),
                .internal => c.deinit(gpa),
            }
        }

        fn newNode(gpa: Allocator, comptime kind: Kind, height: u8, node_summary: Summary) Self {
            const n = gpa.create(Node) catch oom();
            n.* = .{
                .height = height,
                .summary = node_summary,
                .children = @unionInit(@FieldType(Node, "children"), @tagName(kind), undefined),
            };
            return .{ .node = n };
        }

        fn release(gpa: Allocator, n: *Node) void {
            if (n.ref_count.fetchSub(1, .acq_rel) != 1) return;
            for (n.child_summaries[0..n.len]) |*s| deinitValue(Summary, gpa, s);
            switch (n.children) {
                inline else => |*children, kind| for (children[0..n.len]) |*c| deinitChild(kind, gpa, c),
            }
            deinitValue(Summary, gpa, &n.summary);
            gpa.destroy(n);
        }

        /// The root node, copied first if another tree shares it (Rust's `Arc::make_mut`).
        fn makeMut(t: *Self, gpa: Allocator) *Node {
            if (t.node.ref_count.load(.acquire) == 1) return t.node;
            const old = t.node;
            const n = gpa.create(Node) catch oom();
            n.* = .{
                .height = old.height,
                .len = old.len,
                .summary = cloneValue(Summary, gpa, &old.summary),
                .children = undefined,
            };
            for (n.child_summaries[0..n.len], old.child_summaries[0..n.len]) |*d, *s| d.* = cloneValue(Summary, gpa, s);
            switch (old.children) {
                inline else => |*children, kind| {
                    n.children = @unionInit(@FieldType(Node, "children"), @tagName(kind), undefined);
                    for (n.array(kind)[0..n.len], children[0..n.len]) |*d, *s| d.* = cloneChild(kind, gpa, s);
                },
            }
            release(gpa, old);
            t.node = n;
            return n;
        }

        pub fn init(gpa: Allocator, cx: Cx) Self {
            return newNode(gpa, .leaf, 0, dimZero(Summary, cx));
        }

        /// An empty tree with the given summary: for summaries whose zero needs a context the
        /// caller does not have.
        pub fn fromSummary(gpa: Allocator, s: Summary) Self {
            return newNode(gpa, .leaf, 0, s);
        }

        /// A tree of one item, moved in.
        pub fn fromItem(gpa: Allocator, item: T, cx: Cx) Self {
            var t = init(gpa, cx);
            t.push(gpa, item, cx);
            return t;
        }

        /// A tree of `items`, moved in: the caller no longer owns them.
        pub fn fromSlice(gpa: Allocator, items_: []const T, cx: Cx) Self {
            var it = SliceIter{ .items = items_ };
            return fromIter(gpa, &it, cx);
        }

        const SliceIter = struct {
            items: []const T,
            i: usize = 0,
            pub fn next(it: *SliceIter) ?T {
                if (it.i == it.items.len) return null;
                defer it.i += 1;
                return it.items[it.i];
            }
        };

        /// A tree of the items `iter.next()` returns (moved in) until it returns null.
        pub fn fromIter(gpa: Allocator, source: anytype, cx: Cx) Self {
            var nodes: std.ArrayList(Self) = .empty;
            defer nodes.deinit(gpa);
            var exhausted = false;
            while (!exhausted) {
                var leaf: ?Self = null;
                while (leaf == null or leaf.?.node.len < node_capacity) {
                    const item = source.next() orelse {
                        exhausted = true;
                        break;
                    };
                    const s = itemSummary(T, gpa, &item, cx);
                    if (leaf) |*l| {
                        dimAdd(Summary, &l.node.summary, gpa, &s, cx);
                    } else {
                        leaf = newNode(gpa, .leaf, 0, cloneValue(Summary, gpa, &s));
                    }
                    leaf.?.node.push(.leaf, item, s);
                }
                if (leaf) |l| nodes.append(gpa, l) catch oom();
            }

            var parents: std.ArrayList(Self) = .empty;
            defer parents.deinit(gpa);
            var height: u8 = 0;
            while (nodes.items.len > 1) {
                height += 1;
                var current: ?Self = null;
                for (nodes.items) |child| {
                    const parent = if (current) |*p| p else blk: {
                        current = newNode(gpa, .internal, height, dimZero(Summary, cx));
                        break :blk &current.?;
                    };
                    dimAdd(Summary, &parent.node.summary, gpa, child.summary(), cx);
                    parent.node.push(.internal, child, cloneValue(Summary, gpa, child.summary()));
                    if (parent.node.len == node_capacity) {
                        parents.append(gpa, parent.*) catch oom();
                        current = null;
                    }
                }
                if (current) |p| parents.append(gpa, p) catch oom();
                nodes.clearRetainingCapacity();
                std.mem.swap(std.ArrayList(Self), &nodes, &parents);
            }
            if (nodes.items.len == 0) return init(gpa, cx);
            return nodes.items[0];
        }

        pub fn deinit(t: *Self, gpa: Allocator) void {
            release(gpa, t.node);
            t.* = undefined;
        }

        /// Another handle to the same tree. Cheap: nodes are shared until one side changes.
        pub fn clone(t: *const Self, gpa: Allocator) Self {
            _ = gpa;
            _ = t.node.ref_count.fetchAdd(1, .monotonic);
            return t.*;
        }

        /// Copies of all the items, in order. The caller owns the slice and the items.
        pub fn items(t: *const Self, gpa: Allocator) []T {
            var out: std.ArrayList(T) = .empty;
            var it = t.iter();
            while (it.next()) |item| out.append(gpa, cloneValue(T, gpa, item)) catch oom();
            return out.toOwnedSlice(gpa) catch oom();
        }

        pub fn iter(t: *const Self) Iter(T) {
            return .init(t);
        }

        pub fn cursor(t: *const Self, comptime D: type, gpa: Allocator, cx: Cx) Cursor(T, D) {
            return .init(t, gpa, cx);
        }

        /// A cursor that only stops at items under nodes whose summary `filter.matches`.
        pub fn filter(t: *const Self, comptime D: type, gpa: Allocator, cx: Cx, f: anytype) FilterCursor(T, D, @TypeOf(f)) {
            return .init(t, gpa, cx, f);
        }

        /// Where a search ended: the dimension at the start and end of `item`.
        pub fn Found(comptime D: type) type {
            return struct {
                start: Dim(D),
                end: Dim(D),
                item: ?*const T,

                pub fn deinit(f: *@This(), gpa: Allocator) void {
                    deinitValue(Dim(D), gpa, &f.start);
                    deinitValue(Dim(D), gpa, &f.end);
                }
            };
        }

        /// The item at `target`, as `cursor` + `seek` + `item` would find it, but faster.
        pub fn find(t: *const Self, comptime D: type, gpa: Allocator, cx: Cx, target: anytype, bias: Bias) Found(D) {
            return t.findImpl(D, false, gpa, cx, target, bias);
        }

        /// As `find`, but only an item that ends exactly at `target`.
        pub fn findExact(t: *const Self, comptime D: type, gpa: Allocator, cx: Cx, target: anytype, bias: Bias) Found(D) {
            return t.findImpl(D, true, gpa, cx, target, bias);
        }

        fn findImpl(t: *const Self, comptime D: type, comptime exact: bool, gpa: Allocator, cx: Cx, target: anytype, bias: Bias) Found(D) {
            const V = Dim(D);
            var tree_end = dimFromSummary(D, gpa, t.summary(), cx);
            const comparison = cmpTarget(V, target, &tree_end, cx);
            if (comparison == .gt or (comparison == .eq and bias == .right)) {
                return .{ .start = cloneValue(V, gpa, &tree_end), .end = tree_end, .item = null };
            }
            deinitValue(V, gpa, &tree_end);

            var pos = dimZero(D, cx);
            var this = t;
            descend: while (true) {
                const n = this.node;
                switch (n.children) {
                    .internal => |*trees_| {
                        for (trees_[0..n.len], n.summaries()) |*child, *child_summary| {
                            var child_end = cloneValue(V, gpa, &pos);
                            dimAdd(D, &child_end, gpa, child_summary, cx);
                            const c = cmpTarget(V, target, &child_end, cx);
                            if (c == .lt or (c == .eq and bias == .left)) {
                                deinitValue(V, gpa, &child_end);
                                this = child;
                                continue :descend;
                            }
                            assign(V, gpa, &pos, child_end);
                        }
                    },
                    .leaf => |*items_| {
                        for (items_[0..n.len], n.summaries()) |*item, *item_summary| {
                            var child_end = cloneValue(V, gpa, &pos);
                            dimAdd(D, &child_end, gpa, item_summary, cx);
                            const c = cmpTarget(V, target, &child_end, cx);
                            const found = if (exact) c == .eq else c == .lt or (c == .eq and bias == .left);
                            if (found) return .{ .start = pos, .end = child_end, .item = item };
                            assign(V, gpa, &pos, child_end);
                        }
                    },
                }
                break;
            }
            return .{ .start = cloneValue(V, gpa, &pos), .end = pos, .item = null };
        }

        pub fn FoundWithPrev(comptime D: type) type {
            return struct {
                start: Dim(D),
                end: Dim(D),
                /// The item found and the one before it.
                item: ?struct { prev: ?*const T, item: *const T },

                pub fn deinit(f: *@This(), gpa: Allocator) void {
                    deinitValue(Dim(D), gpa, &f.start);
                    deinitValue(Dim(D), gpa, &f.end);
                }
            };
        }

        /// As `find`, also returning the item before the one found.
        pub fn findWithPrev(t: *const Self, comptime D: type, gpa: Allocator, cx: Cx, target: anytype, bias: Bias) FoundWithPrev(D) {
            const V = Dim(D);
            var tree_end = dimFromSummary(D, gpa, t.summary(), cx);
            const comparison = cmpTarget(V, target, &tree_end, cx);
            if (comparison == .gt or (comparison == .eq and bias == .right)) {
                return .{ .start = cloneValue(V, gpa, &tree_end), .end = tree_end, .item = null };
            }
            deinitValue(V, gpa, &tree_end);

            var pos = dimZero(D, cx);
            var prev: ?*const T = null;
            var this = t;
            descend: while (true) {
                const n = this.node;
                switch (n.children) {
                    .internal => |*trees_| {
                        for (trees_[0..n.len], n.summaries()) |*child, *child_summary| {
                            var child_end = cloneValue(V, gpa, &pos);
                            dimAdd(D, &child_end, gpa, child_summary, cx);
                            const c = cmpTarget(V, target, &child_end, cx);
                            if (c == .lt or (c == .eq and bias == .left)) {
                                deinitValue(V, gpa, &child_end);
                                this = child;
                                continue :descend;
                            }
                            prev = child.last();
                            assign(V, gpa, &pos, child_end);
                        }
                    },
                    .leaf => |*items_| {
                        for (items_[0..n.len], n.summaries()) |*item, *item_summary| {
                            var child_end = cloneValue(V, gpa, &pos);
                            dimAdd(D, &child_end, gpa, item_summary, cx);
                            const c = cmpTarget(V, target, &child_end, cx);
                            if (c == .lt or (c == .eq and bias == .left)) {
                                return .{ .start = pos, .end = child_end, .item = .{ .prev = prev, .item = item } };
                            }
                            prev = item;
                            assign(V, gpa, &pos, child_end);
                        }
                    },
                }
                break;
            }
            return .{ .start = cloneValue(V, gpa, &pos), .end = pos, .item = null };
        }

        pub fn first(t: *const Self) ?*const T {
            const leaf = t.leftmostLeaf();
            return if (leaf.node.len > 0) &leaf.node.children.leaf[0] else null;
        }

        pub fn last(t: *const Self) ?*const T {
            const leaf = t.rightmostLeaf();
            return if (leaf.node.len > 0) &leaf.node.children.leaf[leaf.node.len - 1] else null;
        }

        pub fn lastSummary(t: *const Self) ?*const Summary {
            const leaf = t.rightmostLeaf();
            return if (leaf.node.len > 0) &leaf.node.child_summaries[leaf.node.len - 1] else null;
        }

        /// Calls `f(context, item)` on the last item, then updates the summaries above it.
        pub fn updateLast(t: *Self, gpa: Allocator, cx: Cx, context: anytype, comptime f: fn (@TypeOf(context), *T) void) void {
            var s = t.updateEnd(.last, gpa, cx, context, f);
            if (s) |*x| deinitValue(Summary, gpa, x);
        }

        /// Calls `f(context, item)` on the first item, then updates the summaries above it.
        pub fn updateFirst(t: *Self, gpa: Allocator, cx: Cx, context: anytype, comptime f: fn (@TypeOf(context), *T) void) void {
            var s = t.updateEnd(.first, gpa, cx, context, f);
            if (s) |*x| deinitValue(Summary, gpa, x);
        }

        fn updateEnd(t: *Self, comptime end: enum { first, last }, gpa: Allocator, cx: Cx, context: anytype, comptime f: fn (@TypeOf(context), *T) void) ?Summary {
            const n = t.makeMut(gpa);
            if (n.len == 0) return null;
            const i: usize = if (end == .first) 0 else n.len - 1;
            switch (n.children) {
                .internal => |*trees_| {
                    const s = trees_[i].updateEnd(end, gpa, cx, context, f).?;
                    assign(Summary, gpa, &n.child_summaries[i], s);
                },
                .leaf => |*items_| {
                    f(context, &items_[i]);
                    assign(Summary, gpa, &n.child_summaries[i], itemSummary(T, gpa, &items_[i], cx));
                },
            }
            assign(Summary, gpa, &n.summary, sum(gpa, n.summaries(), cx));
            return cloneValue(Summary, gpa, &n.summary);
        }

        /// The whole tree measured in dimension `D`.
        pub fn extent(t: *const Self, comptime D: type, gpa: Allocator, cx: Cx) Dim(D) {
            return dimFromSummary(D, gpa, t.summary(), cx);
        }

        pub fn summary(t: *const Self) *const Summary {
            return &t.node.summary;
        }

        pub fn isEmpty(t: *const Self) bool {
            return t.node.isLeaf() and t.node.len == 0;
        }

        /// Appends the items `iter.next()` returns, moved in.
        pub fn extend(t: *Self, gpa: Allocator, source: anytype, cx: Cx) void {
            t.append(gpa, fromIter(gpa, source, cx), cx);
        }

        /// Appends `items`, moved in.
        pub fn extendSlice(t: *Self, gpa: Allocator, items_: []const T, cx: Cx) void {
            t.append(gpa, fromSlice(gpa, items_, cx), cx);
        }

        /// Appends one item, moved in.
        pub fn push(t: *Self, gpa: Allocator, item: T, cx: Cx) void {
            const s = itemSummary(T, gpa, &item, cx);
            var leaf = newNode(gpa, .leaf, 0, cloneValue(Summary, gpa, &s));
            leaf.node.push(.leaf, item, s);
            t.append(gpa, leaf, cx);
        }

        /// Appends the tree `other`, moved in.
        pub fn append(t: *Self, gpa: Allocator, other_in: Self, cx: Cx) void {
            var other = other_in;
            if (t.isEmpty()) {
                t.deinit(gpa);
                t.* = other;
            } else if (!other.node.isLeaf() or other.node.len > 0) {
                if (t.node.height < other.node.height) {
                    if (appendLarge(gpa, t.*, &other, cx)) |tree| {
                        t.* = fromChildTrees(gpa, tree, other, cx);
                    } else {
                        t.* = other;
                    }
                } else if (t.pushTreeRecursive(gpa, other, cx)) |split| {
                    t.* = fromChildTrees(gpa, t.*, split, cx);
                }
            } else {
                other.deinit(gpa);
            }
        }

        /// Appends `other` (moved in) to this tree, at least as tall. Returns the right half
        /// of this node when it had to split.
        fn pushTreeRecursive(t: *Self, gpa: Allocator, other_in: Self, cx: Cx) ?Self {
            var other = other_in;
            const n = t.makeMut(gpa);
            switch (n.children) {
                .internal => {
                    const other_node = other.node;
                    dimAdd(Summary, &n.summary, gpa, &other_node.summary, cx);

                    const height_delta = n.height - other_node.height;
                    var summaries_to_append: [node_capacity]Summary = undefined;
                    var trees_to_append: [node_capacity]Self = undefined;
                    var append_len: usize = 0;
                    if (height_delta == 0) {
                        for (other_node.summaries(), other_node.trees()) |*s, *child| {
                            summaries_to_append[append_len] = cloneValue(Summary, gpa, s);
                            trees_to_append[append_len] = child.clone(gpa);
                            append_len += 1;
                        }
                        other.deinit(gpa);
                    } else if (height_delta == 1 and !other_node.isUnderflowing()) {
                        summaries_to_append[0] = cloneValue(Summary, gpa, &other_node.summary);
                        trees_to_append[0] = other;
                        append_len = 1;
                    } else {
                        const last_child = &n.children.internal[n.len - 1];
                        const tree_to_append = last_child.pushTreeRecursive(gpa, other, cx);
                        assign(Summary, gpa, &n.child_summaries[n.len - 1], cloneValue(Summary, gpa, last_child.summary()));
                        if (tree_to_append) |split| {
                            summaries_to_append[0] = cloneValue(Summary, gpa, split.summary());
                            trees_to_append[0] = split;
                            append_len = 1;
                        }
                    }
                    return splitOrExtend(gpa, n, .internal, summaries_to_append[0..append_len], trees_to_append[0..append_len], cx);
                },
                .leaf => {
                    const other_node = other.node;
                    var summaries_to_append: [node_capacity]Summary = undefined;
                    var items_to_append: [node_capacity]T = undefined;
                    for (other_node.summaries(), other_node.items(), 0..) |*s, *item, i| {
                        summaries_to_append[i] = cloneValue(Summary, gpa, s);
                        items_to_append[i] = cloneValue(T, gpa, item);
                    }
                    const len = other_node.len;
                    if (n.len + len <= node_capacity) dimAdd(Summary, &n.summary, gpa, &other_node.summary, cx);
                    other.deinit(gpa);
                    return splitOrExtend(gpa, n, .leaf, summaries_to_append[0..len], items_to_append[0..len], cx);
                },
            }
        }

        /// Appends the children (moved in) to node `n`, or, when they do not fit, keeps the
        /// first half of all of them in `n` and returns a node with the second half.
        fn splitOrExtend(
            gpa: Allocator,
            n: *Node,
            comptime kind: Kind,
            new_summaries: []Summary,
            new_children: []Node.Child(kind),
            cx: Cx,
        ) ?Self {
            const child_count = n.len + new_children.len;
            if (child_count <= node_capacity) {
                for (new_summaries, new_children) |s, c| n.push(kind, c, s);
                return null;
            }
            const midpoint = (child_count + child_count % 2) / 2;
            var right = newNode(gpa, kind, n.height, undefined);
            const old_len = n.len;
            // Children `midpoint..old_len` of `n`, then the new ones, go right.
            for (midpoint..child_count) |i| {
                const s, const c = if (i < old_len)
                    .{ n.child_summaries[i], n.array(kind)[i] }
                else
                    .{ new_summaries[i - old_len], new_children[i - old_len] };
                right.node.push(kind, c, s);
            }
            n.len = @intCast(@min(old_len, midpoint));
            if (midpoint > old_len) {
                for (old_len..midpoint) |i| n.push(kind, new_children[i - old_len], new_summaries[i - old_len]);
            }
            assign(Summary, gpa, &n.summary, sum(gpa, n.summaries(), cx));
            right.node.summary = sum(gpa, right.node.summaries(), cx);
            return right;
        }

        /// Appends `large` to `small` (moved in), no taller. Returns a tree to put before
        /// `large`, of the same height, when the two do not merge into `large`.
        fn appendLarge(gpa: Allocator, small: Self, large: *Self, cx: Cx) ?Self {
            if (small.node.height == large.node.height) {
                if (!small.node.isUnderflowing()) return small;
                return mergeIntoRight(gpa, small, large, cx);
            }
            std.debug.assert(small.node.height < large.node.height);
            const n = large.makeMut(gpa);
            var full_summary = cloneValue(Summary, gpa, small.summary());
            dimAdd(Summary, &full_summary, gpa, &n.summary, cx);
            assign(Summary, gpa, &n.summary, full_summary);

            const first_child = &n.children.internal[0];
            const res = appendLarge(gpa, small, first_child, cx);
            assign(Summary, gpa, &n.child_summaries[0], cloneValue(Summary, gpa, first_child.summary()));
            const tree = res orelse return null;
            if (n.len < node_capacity) {
                insertFront(n, .internal, &.{cloneValue(Summary, gpa, tree.summary())}, &.{tree});
                return null;
            }
            var left = newNode(gpa, .internal, n.height, undefined);
            left.node.push(.internal, tree, cloneValue(Summary, gpa, tree.summary()));
            for (0..tree_base) |i| left.node.push(.internal, n.children.internal[i], n.child_summaries[i]);
            removeFront(n, .internal, tree_base);
            left.node.summary = sum(gpa, left.node.summaries(), cx);
            assign(Summary, gpa, &n.summary, sum(gpa, n.summaries(), cx));
            return left;
        }

        /// Moves `children` (with their summaries) to the front of node `n`.
        fn insertFront(n: *Node, comptime kind: Kind, new_summaries: []const Summary, children: []const Node.Child(kind)) void {
            const k = children.len;
            std.debug.assert(n.len + k <= node_capacity);
            const arr = n.array(kind);
            std.mem.copyBackwards(Node.Child(kind), arr[k .. n.len + k], arr[0..n.len]);
            std.mem.copyBackwards(Summary, n.child_summaries[k .. n.len + k], n.child_summaries[0..n.len]);
            @memcpy(arr[0..k], children);
            @memcpy(n.child_summaries[0..k], new_summaries);
            n.len += @intCast(k);
        }

        /// Forgets the first `k` children of `n` (moved elsewhere by the caller).
        fn removeFront(n: *Node, comptime kind: Kind, k: usize) void {
            const arr = n.array(kind);
            std.mem.copyForwards(Node.Child(kind), arr[0 .. n.len - k], arr[k..n.len]);
            std.mem.copyForwards(Summary, n.child_summaries[0 .. n.len - k], n.child_summaries[k..n.len]);
            n.len -= @intCast(k);
        }

        /// Merges `small` (moved in, underflowing, as tall) into the front of `large`. When
        /// they do not fit in one node, returns a node with the first half and leaves the
        /// second half in `large`.
        fn mergeIntoRight(gpa: Allocator, small_in: Self, large: *Self, cx: Cx) ?Self {
            var small = small_in;
            defer small.deinit(gpa);
            std.debug.assert(small.node.height == large.node.height);
            const n = large.makeMut(gpa);
            switch (n.children) {
                inline else => |_, kind| {
                    const sn = small.node;
                    var small_summaries: [node_capacity]Summary = undefined;
                    var small_children: [node_capacity]Node.Child(kind) = undefined;
                    for (0..sn.len) |i| {
                        small_summaries[i] = cloneValue(Summary, gpa, &sn.child_summaries[i]);
                        small_children[i] = cloneChild(kind, gpa, &sn.constArray(kind)[i]);
                    }
                    const total = n.len + sn.len;
                    if (total <= node_capacity) {
                        insertFront(n, kind, small_summaries[0..sn.len], small_children[0..sn.len]);
                        var full_summary = cloneValue(Summary, gpa, &sn.summary);
                        dimAdd(Summary, &full_summary, gpa, &n.summary, cx);
                        assign(Summary, gpa, &n.summary, full_summary);
                        return null;
                    }
                    const midpoint = std.math.divCeil(usize, total, 2) catch unreachable;
                    var left = newNode(gpa, kind, n.height, undefined);
                    for (0..midpoint) |i| {
                        if (i < sn.len) {
                            left.node.push(kind, small_children[i], small_summaries[i]);
                        } else {
                            left.node.push(kind, n.array(kind)[i - sn.len], n.child_summaries[i - sn.len]);
                        }
                    }
                    // `small` underflows, so all of it went left, with the first of `large`.
                    std.debug.assert(sn.len <= midpoint);
                    removeFront(n, kind, midpoint - sn.len);
                    assign(Summary, gpa, &n.summary, sum(gpa, n.summaries(), cx));
                    left.node.summary = sum(gpa, left.node.summaries(), cx);
                    return left;
                },
            }
        }

        fn fromChildTrees(gpa: Allocator, left: Self, right: Self, cx: Cx) Self {
            var t = newNode(gpa, .internal, left.node.height + 1, undefined);
            t.node.push(.internal, left, cloneValue(Summary, gpa, left.summary()));
            t.node.push(.internal, right, cloneValue(Summary, gpa, right.summary()));
            t.node.summary = sum(gpa, t.node.summaries(), cx);
            return t;
        }

        pub fn leftmostLeaf(t: *const Self) *const Self {
            var this = t;
            while (!this.node.isLeaf()) this = &this.node.children.internal[0];
            return this;
        }

        pub fn rightmostLeaf(t: *const Self) *const Self {
            var this = t;
            while (!this.node.isLeaf()) this = &this.node.children.internal[this.node.len - 1];
            return this;
        }

        // Operations on trees of keyed items: `T` declares `pub const Key` (a dimension) and
        // `sortKey(self) Dim(Key)` (Rust's `KeyedItem::key`), and the tree is sorted by it.

        pub const KeyValue = Dim(T.Key);

        pub const Edit = union(enum) {
            insert: T,
            remove: KeyValue,

            fn key(e: *const Edit, gpa: Allocator) KeyValue {
                return switch (e.*) {
                    .insert => |*item| item.sortKey(),
                    .remove => |*k| cloneValue(KeyValue, gpa, k),
                };
            }
        };

        fn keyOrder(a: *const KeyValue, b: *const KeyValue) Order {
            return order(KeyValue, a, b);
        }

        /// Inserts `item` (moved in), replacing and returning the item with its key, if any.
        pub fn insertOrReplace(t: *Self, gpa: Allocator, item: T, cx: Cx) ?T {
            var entries = [_]KeyedEntry{.{ .key = item.sortKey(), .item = item }};
            var pending: Pending = .{ .entries = &entries };
            const removed = t.insertSorted(gpa, &pending, cx);
            defer gpa.free(removed);
            std.debug.assert(removed.len <= 1);
            return if (removed.len == 1) removed[0] else null;
        }

        /// Removes and returns the item with key `key`, if any.
        pub fn remove(t: *Self, gpa: Allocator, key: *const KeyValue, cx: Cx) ?T {
            var removed: ?T = null;
            var c = t.cursor(T.Key, gpa, cx);
            var new_tree = c.slice(key, .left);
            if (c.item()) |item| {
                var item_key = item.sortKey();
                defer deinitValue(KeyValue, gpa, &item_key);
                if (keyOrder(&item_key, key) == .eq) {
                    removed = cloneValue(T, gpa, item);
                    c.next();
                }
            }
            new_tree.append(gpa, c.suffix(), cx);
            c.deinit();
            t.deinit(gpa);
            t.* = new_tree;
            return removed;
        }

        /// Applies `edits` (moved in) in key order and returns the items they replaced or
        /// removed, which the caller owns.
        pub fn edit(t: *Self, gpa: Allocator, edits: []Edit, cx: Cx) []T {
            if (edits.len == 0) return &.{};
            var removed: std.ArrayList(T) = .empty;

            // Stable, so that edits of one key keep their order (Rust's unstable sort keeps it
            // too for slices this short, and is unspecified otherwise).
            std.mem.sort(Edit, edits, gpa, struct {
                fn lessThan(g: Allocator, a: Edit, b: Edit) bool {
                    var ka = a.key(g);
                    defer deinitValue(KeyValue, g, &ka);
                    var kb = b.key(g);
                    defer deinitValue(KeyValue, g, &kb);
                    return keyOrder(&ka, &kb) == .lt;
                }
            }.lessThan);

            if (t.isEmpty()) {
                var inserts = InsertsIter{ .edits = edits };
                const tree = fromIter(gpa, &inserts, cx);
                t.deinit(gpa);
                t.* = tree;
                for (edits) |*e| if (e.* == .remove) deinitValue(KeyValue, gpa, &e.remove);
                return &.{};
            }

            // A repeated key can replace items in more than one leaf, which only the slicing
            // below handles.
            const sorted_inserts = for (edits, 0..) |*e, i| {
                if (e.* != .insert) break false;
                if (i > 0) {
                    var prev = edits[i - 1].key(gpa);
                    defer deinitValue(KeyValue, gpa, &prev);
                    var cur = e.key(gpa);
                    defer deinitValue(KeyValue, gpa, &cur);
                    if (keyOrder(&prev, &cur) != .lt) break false;
                }
            } else true;
            if (sorted_inserts) {
                const entries = gpa.alloc(KeyedEntry, edits.len) catch oom();
                defer gpa.free(entries);
                for (entries, edits) |*entry, e| entry.* = .{ .key = e.insert.sortKey(), .item = e.insert };
                var pending: Pending = .{ .entries = entries };
                return t.insertSorted(gpa, &pending, cx);
            }

            var c = t.cursor(T.Key, gpa, cx);
            var new_tree = init(gpa, cx);
            var buffered: std.ArrayList(T) = .empty;
            defer buffered.deinit(gpa);

            var zero_key = dimZero(T.Key, cx);
            _ = c.seek(&zero_key, .left);
            deinitValue(KeyValue, gpa, &zero_key);
            for (edits) |*e| {
                var new_key = e.key(gpa);
                defer deinitValue(KeyValue, gpa, &new_key);
                var old_item = c.item();
                if (old_item) |old| {
                    var old_key = old.sortKey();
                    defer deinitValue(KeyValue, gpa, &old_key);
                    if (keyOrder(&old_key, &new_key) == .lt) {
                        new_tree.extendSlice(gpa, buffered.items, cx);
                        buffered.clearRetainingCapacity();
                        new_tree.append(gpa, c.slice(&new_key, .left), cx);
                        old_item = c.item();
                    }
                }
                if (old_item) |old| {
                    var old_key = old.sortKey();
                    defer deinitValue(KeyValue, gpa, &old_key);
                    if (keyOrder(&old_key, &new_key) == .eq) {
                        removed.append(gpa, cloneValue(T, gpa, old)) catch oom();
                        c.next();
                    }
                }
                switch (e.*) {
                    .insert => |item| buffered.append(gpa, item) catch oom(),
                    .remove => |*k| deinitValue(KeyValue, gpa, k),
                }
            }
            new_tree.extendSlice(gpa, buffered.items, cx);
            new_tree.append(gpa, c.suffix(), cx);
            c.deinit();
            t.deinit(gpa);
            t.* = new_tree;
            return removed.toOwnedSlice(gpa) catch oom();
        }

        const InsertsIter = struct {
            edits: []Edit,
            i: usize = 0,
            pub fn next(it: *InsertsIter) ?T {
                while (it.i < it.edits.len) {
                    defer it.i += 1;
                    if (it.edits[it.i] == .insert) return it.edits[it.i].insert;
                }
                return null;
            }
        };

        const KeyedEntry = struct { key: KeyValue, item: T };

        /// Items to insert, in key order, consumed from the front.
        const Pending = struct {
            entries: []KeyedEntry,
            i: usize = 0,

            fn peek(p: *const Pending) ?*const KeyedEntry {
                return if (p.i < p.entries.len) &p.entries[p.i] else null;
            }
        };

        /// Inserts the pending items, which are in key order with distinct keys, and returns
        /// the items they replace. Changes the tree in place, cloning only the nodes that
        /// other trees share.
        fn insertSorted(t: *Self, gpa: Allocator, pending: *Pending, cx: Cx) []T {
            var removed: std.ArrayList(T) = .empty;
            var siblings = t.insertRecursive(gpa, pending, dimZero(T.Key, cx), null, &removed, cx);
            defer siblings.deinit(gpa);
            if (siblings.items.len > 0) {
                var height = t.node.height;
                var nodes: std.ArrayList(Self) = .empty;
                defer nodes.deinit(gpa);
                nodes.append(gpa, t.*) catch oom();
                nodes.appendSlice(gpa, siblings.items) catch oom();
                while (nodes.items.len > 1) {
                    height += 1;
                    const parents = groupChildren(gpa, nodes.items, height, cx);
                    nodes.deinit(gpa);
                    nodes = parents;
                }
                t.* = nodes.items[0];
            }
            return removed.toOwnedSlice(gpa) catch oom();
        }

        /// Inserts the leading pending items with keys up to `bound` into this subtree, which
        /// starts at `position` (moved in). Returns the siblings the subtree splits off, in
        /// order.
        fn insertRecursive(
            t: *Self,
            gpa: Allocator,
            pending: *Pending,
            position_in: KeyValue,
            bound: ?*const KeyValue,
            removed: *std.ArrayList(T),
            cx: Cx,
        ) std.ArrayList(Self) {
            var position = position_in;
            const n = t.makeMut(gpa);
            switch (n.children) {
                .internal => |*children| {
                    const Split = struct { index: usize, siblings: std.ArrayList(Self) };
                    var splits: std.ArrayList(Split) = .empty;
                    defer splits.deinit(gpa);
                    const child_count = n.len;
                    for (0..child_count) |index| {
                        const next = pending.peek() orelse break;
                        var child_end = cloneValue(KeyValue, gpa, &position);
                        dimAdd(T.Key, &child_end, gpa, &n.child_summaries[index], cx);
                        // Keys past the end of the tree go to the last child.
                        const child_bound: ?*const KeyValue = if (index + 1 == child_count) bound else &child_end;
                        if (child_bound == null or keyOrder(&next.key, child_bound.?) != .gt) {
                            var siblings = children[index].insertRecursive(gpa, pending, position, child_bound, removed, cx);
                            assign(Summary, gpa, &n.child_summaries[index], cloneValue(Summary, gpa, children[index].summary()));
                            if (siblings.items.len > 0) {
                                splits.append(gpa, .{ .index = index, .siblings = siblings }) catch oom();
                            } else siblings.deinit(gpa);
                        } else {
                            deinitValue(KeyValue, gpa, &position);
                        }
                        position = child_end;
                    }
                    deinitValue(KeyValue, gpa, &position);
                    if (splits.items.len == 0) {
                        assign(Summary, gpa, &n.summary, sum(gpa, n.summaries(), cx));
                        return .empty;
                    }

                    var all: std.ArrayList(Self) = .empty;
                    defer all.deinit(gpa);
                    var next_split: usize = 0;
                    for (children[0..n.len], 0..) |child, index| {
                        all.append(gpa, child) catch oom();
                        if (next_split < splits.items.len and splits.items[next_split].index == index) {
                            var siblings = &splits.items[next_split].siblings;
                            all.appendSlice(gpa, siblings.items) catch oom();
                            siblings.deinit(gpa);
                            next_split += 1;
                        }
                    }
                    const height = n.height;
                    // The children moved to `all`: empty this node before dropping it.
                    for (n.child_summaries[0..n.len]) |*s| deinitValue(Summary, gpa, s);
                    n.len = 0;
                    var parents = groupChildren(gpa, all.items, height, cx);
                    t.deinit(gpa);
                    t.* = parents.orderedRemove(0);
                    return parents;
                },
                .leaf => |*old_items| {
                    var merged: std.ArrayList(T) = .empty;
                    defer merged.deinit(gpa);
                    const old_len = n.len;
                    var old_i: usize = 0;
                    var old_key: ?KeyValue = if (old_len > 0) old_items[0].sortKey() else null;
                    while (pending.peek()) |next| {
                        if (bound) |b| if (keyOrder(&next.key, b) == .gt) break;
                        var entry = next.*;
                        pending.i += 1;
                        while (old_key != null and keyOrder(&old_key.?, &entry.key) == .lt) {
                            merged.append(gpa, old_items[old_i]) catch oom();
                            old_i += 1;
                            nextKey(gpa, &old_key, old_items[0..old_len], old_i);
                        }
                        if (old_key != null and keyOrder(&old_key.?, &entry.key) == .eq) {
                            removed.append(gpa, old_items[old_i]) catch oom();
                            old_i += 1;
                            nextKey(gpa, &old_key, old_items[0..old_len], old_i);
                        }
                        merged.append(gpa, entry.item) catch oom();
                        deinitValue(KeyValue, gpa, &entry.key);
                    }
                    merged.appendSlice(gpa, old_items[old_i..old_len]) catch oom();
                    if (old_key) |*k| deinitValue(KeyValue, gpa, k);

                    // Refill this leaf with the first group, and make leaves of the others.
                    for (n.child_summaries[0..n.len]) |*s| deinitValue(Summary, gpa, s);
                    n.len = 0;
                    var siblings: std.ArrayList(Self) = .empty;
                    var sizes: NodeSizesIter = .init(merged.items.len);
                    var start: usize = 0;
                    while (sizes.next()) |size| {
                        const group = merged.items[start..][0..size];
                        start += size;
                        const leaf = if (start == size) n else blk: {
                            const l = newNode(gpa, .leaf, 0, undefined);
                            siblings.append(gpa, l) catch oom();
                            break :blk l.node;
                        };
                        for (group) |item| leaf.push(.leaf, item, itemSummary(T, gpa, &item, cx));
                        const s = sum(gpa, leaf.summaries(), cx);
                        if (leaf == n) assign(Summary, gpa, &n.summary, s) else leaf.summary = s;
                    }
                    return siblings;
                },
            }
        }

        fn nextKey(gpa: Allocator, key: *?KeyValue, items_: []const T, i: usize) void {
            if (key.*) |*k| deinitValue(KeyValue, gpa, k);
            key.* = if (i < items_.len) items_[i].sortKey() else null;
        }

        /// Groups `children` (moved in), all of one height, under the fewest parents of the
        /// given height.
        fn groupChildren(gpa: Allocator, children: []const Self, height: u8, cx: Cx) std.ArrayList(Self) {
            var parents: std.ArrayList(Self) = .empty;
            var sizes: NodeSizesIter = .init(children.len);
            var start: usize = 0;
            while (sizes.next()) |size| {
                var parent = newNode(gpa, .internal, height, undefined);
                for (children[start..][0..size]) |child| parent.node.push(.internal, child, cloneValue(Summary, gpa, child.summary()));
                start += size;
                parent.node.summary = sum(gpa, parent.node.summaries(), cx);
                parents.append(gpa, parent) catch oom();
            }
            return parents;
        }

        /// The item with key `key`.
        pub fn get(t: *const Self, gpa: Allocator, key: *const KeyValue, cx: Cx) ?*const T {
            var found = t.findExact(T.Key, gpa, cx, key, .left);
            defer found.deinit(gpa);
            return found.item;
        }

        pub fn sum(gpa: Allocator, summaries: []const Summary, cx: Cx) Summary {
            var total = dimZero(Summary, cx);
            for (summaries) |*s| dimAdd(Summary, &total, gpa, s, cx);
            return total;
        }
    };
}
