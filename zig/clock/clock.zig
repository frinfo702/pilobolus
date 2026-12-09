//! Ported from zed-industries/zed@344bcda06a42124147911e689684d48a8853ef6b,
//! `crates/clock/src/clock.rs` (vendored here as `crates/clock`). GPL-3.0-or-later.
//!
//! Lamport timestamps and version vectors for the CRDT buffer. `SystemClock` from the same
//! crate is not ported: nothing in Pilobolus reads it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// A unique identifier for each distributed node.
pub const ReplicaId = enum(u16) {
    /// The local replica.
    local = 0,
    /// The remote replica of the connected remote server.
    remote_server = 1,
    /// The agent's unique identifier.
    agent = 2,
    /// A local branch.
    local_branch = 3,
    /// Outside edits other than disk writes (plugins, captures), which reach the live buffer
    /// but not its disk branch. Kept apart from `agent`, whose disk writes reach both, so
    /// that the branch never holds an `agent` operation without those before it.
    external_edits = 4,
    /// The first collaborative replica ID; any replica equal or greater is a collaborative one.
    first_collab = 8,
    _,

    pub fn init(id: u16) ReplicaId {
        return @fromBackingInt(@intCast(id));
    }

    pub fn int(r: ReplicaId) u16 {
        return @backingInt(r);
    }

    pub fn isRemote(r: ReplicaId) bool {
        return r == .remote_server or r.int() >= ReplicaId.first_collab.int();
    }

    /// As Rust's `Debug`: `<local>`, `<remote>`, `<agent>`, `<branch>`, `<external>`, or the
    /// number.
    pub fn format(r: ReplicaId, w: *Writer) Writer.Error!void {
        switch (r) {
            .local => try w.writeAll("<local>"),
            .remote_server => try w.writeAll("<remote>"),
            .agent => try w.writeAll("<agent>"),
            .local_branch => try w.writeAll("<branch>"),
            .external_edits => try w.writeAll("<external>"),
            else => try w.print("{d}", .{r.int()}),
        }
    }
};

/// A [Lamport sequence number](https://en.wikipedia.org/wiki/Lamport_timestamp).
pub const Seq = u32;

/// A [Lamport timestamp](https://en.wikipedia.org/wiki/Lamport_timestamp), used to
/// order events in the editor.
pub const Lamport = struct {
    value: Seq,
    replica_id: ReplicaId,

    pub const min: Lamport = .{ .replica_id = .init(0), .value = 0 };
    pub const max: Lamport = .{ .replica_id = .init(std.math.maxInt(u16)), .value = std.math.maxInt(Seq) };

    pub fn init(replica_id: ReplicaId) Lamport {
        return .{ .value = 1, .replica_id = replica_id };
    }

    /// By value, ties between concurrent events broken by replica id.
    pub fn order(a: Lamport, b: Lamport) std.math.Order {
        return switch (std.math.order(a.value, b.value)) {
            .eq => std.math.order(a.replica_id.int(), b.replica_id.int()),
            else => |o| o,
        };
    }

    pub fn lessThan(a: Lamport, b: Lamport) bool {
        return a.order(b) == .lt;
    }

    pub fn eql(a: Lamport, b: Lamport) bool {
        return a.value == b.value and a.replica_id == b.replica_id;
    }

    pub fn asU64(l: Lamport) u64 {
        return @as(u64, l.value) << 32 | l.replica_id.int();
    }

    /// Returns the current timestamp and advances past it.
    pub fn tick(l: *Lamport) Lamport {
        const timestamp = l.*;
        l.value += 1;
        return timestamp;
    }

    pub fn observe(l: *Lamport, timestamp: Lamport) void {
        l.value = @max(l.value, timestamp.value) + 1;
    }

    /// As Rust's `Debug`: `Lamport {MAX}`, `Lamport {MIN}` or `Lamport {<replica>: <value>}`.
    pub fn format(l: Lamport, w: *Writer) Writer.Error!void {
        if (l.eql(max)) return w.writeAll("Lamport {MAX}");
        if (l.eql(min)) return w.writeAll("Lamport {MIN}");
        try w.print("Lamport {{{f}: {d}}}", .{ l.replica_id, l.value });
    }
};

/// A [version vector](https://en.wikipedia.org/wiki/Version_vector): the highest sequence
/// number seen from each replica, indexed by replica id.
///
/// Up to `inline_len` replicas are stored inline (enough for every non-collaborative replica
/// id), so most versions never allocate. Functions that can grow it take the allocator, and a
/// `Global` that has grown must be freed with `deinit`.
pub const Global = struct {
    len: u32 = 0,
    small: [inline_len]u32 = @splat(0),
    /// All the values once there are more than `inline_len`; its length is the capacity.
    big: []u32 = &.{},

    const inline_len = 4;

    pub const empty: Global = .{};

    pub fn deinit(g: *Global, gpa: Allocator) void {
        gpa.free(g.big);
        g.* = undefined;
    }

    pub fn clone(g: *const Global, gpa: Allocator) Allocator.Error!Global {
        var copy: Global = .{};
        try copy.resize(gpa, g.len);
        @memcpy(copy.values(), g.constValues());
        return copy;
    }

    /// Makes `g` equal to `source`, reusing its memory where it can.
    pub fn cloneFrom(g: *Global, gpa: Allocator, source: *const Global) Allocator.Error!void {
        g.len = 0;
        try g.resize(gpa, source.len);
        @memcpy(g.values(), source.constValues());
    }

    fn values(g: *Global) []u32 {
        return if (g.big.len > 0) g.big[0..g.len] else g.small[0..g.len];
    }

    fn constValues(g: *const Global) []const u32 {
        return if (g.big.len > 0) g.big[0..g.len] else g.small[0..g.len];
    }

    /// Grows to `new_len` with zeros (never shrinks).
    fn resize(g: *Global, gpa: Allocator, new_len: u32) Allocator.Error!void {
        if (new_len <= g.len) return;
        const cap = if (g.big.len > 0) g.big.len else inline_len;
        if (new_len > cap) {
            const big = try gpa.alloc(u32, @max(new_len, 2 * cap));
            @memcpy(big[0..g.len], g.constValues());
            gpa.free(g.big);
            g.big = big;
        }
        const old = g.len;
        g.len = new_len;
        @memset(g.values()[old..], 0);
    }

    /// The sequence number seen from `replica_id`.
    pub fn get(g: *const Global, replica_id: ReplicaId) Seq {
        const vs = g.constValues();
        return if (replica_id.int() < vs.len) vs[replica_id.int()] else 0;
    }

    /// Raises the replica's sequence number to the timestamp's, if lower.
    pub fn observe(g: *Global, gpa: Allocator, timestamp: Lamport) Allocator.Error!void {
        std.debug.assert(timestamp.replica_id != Lamport.max.replica_id);
        if (timestamp.value == 0) return;
        try g.resize(gpa, @as(u32, timestamp.replica_id.int()) + 1);
        const entry = &g.values()[timestamp.replica_id.int()];
        entry.* = @max(entry.*, timestamp.value);
    }

    /// Observes every timestamp of `other` (also called synchronize).
    pub fn join(g: *Global, gpa: Allocator, other: *const Global) Allocator.Error!void {
        try g.resize(gpa, other.len);
        for (g.values()[0..other.len], other.constValues()) |*left, right| left.* = @max(left.*, right);
    }

    /// Sets each replica this version has not observed to `other`'s sequence number, and each
    /// one it has to the lower of the two (ignoring replicas `other` has not observed).
    pub fn meet(g: *Global, gpa: Allocator, other: *const Global) Allocator.Error!void {
        try g.resize(gpa, other.len);
        var new_len: u32 = 0;
        for (g.values()[0..other.len], other.constValues(), 0..) |*left, right, ix| {
            if (left.* == 0) {
                left.* = right;
            } else if (right != 0) {
                left.* = @min(left.*, right);
            }
            if (left.* != 0) new_len = @intCast(ix + 1);
        }
        // Only trim when `other` was as long: otherwise the tail past it is unprocessed and
        // holds observed replicas.
        if (other.len == g.len) g.len = @min(g.len, new_len);
    }

    pub fn observed(g: *const Global, timestamp: Lamport) bool {
        return g.get(timestamp.replica_id) >= timestamp.value;
    }

    /// Whether this version has seen some replica's latest event in `other`.
    pub fn observedAny(g: *const Global, other: *const Global) bool {
        const n = @min(g.len, other.len);
        for (g.constValues()[0..n], other.constValues()[0..n]) |left, right| {
            if (right > 0 and left >= right) return true;
        }
        return false;
    }

    /// Whether this version has seen everything `other` has.
    pub fn observedAll(g: *const Global, other: *const Global) bool {
        if (g.len < other.len) return false;
        for (g.constValues()[0..other.len], other.constValues()) |left, right| {
            if (left < right) return false;
        }
        return true;
    }

    pub fn changedSince(g: *const Global, other: *const Global) bool {
        if (g.len > other.len) return true;
        for (g.constValues(), other.constValues()[0..g.len]) |left, right| {
            if (left > right) return true;
        }
        return false;
    }

    /// The timestamp with the highest value; ties go to the highest replica, as Rust's
    /// `max_by_key` returns the last maximum.
    pub fn mostRecent(g: *const Global) ?Lamport {
        var best: ?Lamport = null;
        var it = g.iterator();
        while (it.next()) |t| {
            if (best == null or t.value >= best.?.value) best = t;
        }
        return best;
    }

    /// Equal as Rust's derived `PartialEq`: the same values, trailing zeros included.
    pub fn eql(a: *const Global, b: *const Global) bool {
        return std.mem.eql(u32, a.constValues(), b.constValues());
    }

    pub fn fromLamports(gpa: Allocator, timestamps: []const Lamport) Allocator.Error!Global {
        var g: Global = .{};
        errdefer g.deinit(gpa);
        for (timestamps) |t| try g.observe(gpa, t);
        return g;
    }

    /// Every replica up to the highest observed one, observed or not.
    pub fn iterator(g: *const Global) Iterator {
        return .{ .values = g.constValues() };
    }

    pub const Iterator = struct {
        values: []const u32,
        i: usize = 0,

        pub fn next(it: *Iterator) ?Lamport {
            if (it.i == it.values.len) return null;
            defer it.i += 1;
            return .{ .replica_id = .init(@intCast(it.i)), .value = it.values[it.i] };
        }
    };

    /// As Rust's `Debug`: `Global {<replica>: <value>, ...}` over observed replicas.
    pub fn format(g: *const Global, w: *Writer) Writer.Error!void {
        try w.writeAll("Global {");
        var it = g.iterator();
        while (it.next()) |t| {
            if (t.value == 0) continue;
            // Upstream separates on the replica id, not on whether one was written.
            if (t.replica_id.int() > 0) try w.writeAll(", ");
            try w.print("{f}: {d}", .{ t.replica_id, t.value });
        }
        try w.writeAll("}");
    }
};

const testing = std.testing;

test "debug formatting matches upstream" {
    const gpa = testing.allocator;
    var g = try Global.fromLamports(gpa, &.{ .{ .replica_id = .agent, .value = 3 }, .{ .replica_id = .init(9), .value = 1 } });
    defer g.deinit(gpa);
    try testing.expectFmt("Global {, <agent>: 3, 9: 1}", "{f}", .{&g});
    try testing.expectFmt("Lamport {MAX}", "{f}", .{Lamport.max});
    try testing.expectFmt("Lamport {<local>: 4}", "{f}", .{Lamport{ .replica_id = .local, .value = 4 }});
}

test "growing past the inline storage keeps values" {
    const gpa = testing.allocator;
    var g: Global = .empty;
    defer g.deinit(gpa);
    try g.observe(gpa, .{ .replica_id = .init(1), .value = 5 });
    try g.observe(gpa, .{ .replica_id = .init(20), .value = 2 });
    try testing.expectEqual(21, g.len);
    try testing.expectEqual(5, g.get(.init(1)));
    try testing.expectEqual(2, g.get(.init(20)));
    var c = try g.clone(gpa);
    defer c.deinit(gpa);
    try testing.expect(c.eql(&g));
    var small: Global = .empty;
    defer small.deinit(gpa);
    try small.cloneFrom(gpa, &g);
    try testing.expect(small.eql(&g));
}
