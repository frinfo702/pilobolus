//! Lamport clocks and version vectors. Port of `crates/clock` (from Zed).

const clock = @import("clock.zig");
pub const ReplicaId = clock.ReplicaId;
pub const Seq = clock.Seq;
pub const Lamport = clock.Lamport;
pub const Global = clock.Global;

test {
    _ = @import("clock_test.zig");
    @import("std").testing.refAllDecls(@This());
    @import("std").testing.refAllDecls(clock);
}
