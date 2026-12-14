//! Pilobolus Wasm plugin subsystem: WAMR runtime wrapper, Core Wasm ABI v1, and manifests.

pub const wamr = @import("wamr.zig");
pub const abi = @import("abi.zig");
pub const manifest = @import("manifest.zig");
pub const runtime = @import("runtime.zig");
pub const host = @import("host.zig");
pub const loader = @import("loader.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
