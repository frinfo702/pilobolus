//! Core Wasm Plugin ABI v1 contract shared between the host (`plugin/runtime.zig`) and
//! Wasm plugins.
//!
//! All payloads are UTF-8 JSON passed through the guest's linear memory as packed slices
//! `(ptr << 32) | len`. Keeping the import surface to a single `pb.pb_host_call(op, req)`
//! dispatch function lets the host add new UI/backend operations without breaking binary
//! compatibility with existing `.wasm` plugins.

const std = @import("std");

/// The ABI version plugins must report from `pb_abi_version()`.
pub const version: u32 = 1;

/// Maximum single payload size exchanged across the Wasm boundary (4 MiB).
/// Prevents a buggy or hostile plugin from forcing unbounded host allocations.
pub const max_payload_bytes: u32 = 4 * 1024 * 1024;

/// A `(ptr, len)` pair inside a Wasm32 module's linear memory.
pub const GuestSlice = struct {
    ptr: u32,
    len: u32,

    pub fn pack(s: GuestSlice) u64 {
        return (@as(u64, s.ptr) << 32) | @as(u64, s.len);
    }

    pub fn unpack(v: u64) GuestSlice {
        return .{
            .ptr = @truncate(v >> 32),
            .len = @truncate(v & 0xFFFF_FFFF),
        };
    }

    pub fn empty() GuestSlice {
        return .{ .ptr = 0, .len = 0 };
    }
};

/// Exported Wasm symbol names defined by ABI v1.
pub const exports = struct {
    pub const abi_version: [:0]const u8 = "pb_abi_version";
    pub const alloc: [:0]const u8 = "pb_alloc";
    pub const dealloc: [:0]const u8 = "pb_dealloc";
    pub const init: [:0]const u8 = "pb_init";
    pub const handle: [:0]const u8 = "pb_handle";
};

/// Host import module and function names.
pub const imports = struct {
    pub const module_name: [:0]const u8 = "pb";
    pub const host_call: [:0]const u8 = "pb_host_call";
    /// WAMR signature: 6 x i32 args (op_ptr, op_len, req_ptr, req_len, out_ptr, out_cap) -> i32.
    /// Returns:
    /// - `>= 0`: response bytes written to `out_ptr[0..out_cap]`.
    /// - `-1`: host call error (invalid pointers/args or payload > `max_payload_bytes`).
    /// - `<= -2`: host call succeeded, but the response exceeded `out_cap`. `-ret` is the
    ///   required buffer capacity in bytes; the response is held by the host and can be
    ///   retrieved without re-running the call via `pb_host_take(out_ptr, out_cap)`.
    pub const host_call_sig: [:0]const u8 = "(iiiiii)i";

    pub const host_take: [:0]const u8 = "pb_host_take";
    /// WAMR signature: 2 x i32 args (out_ptr, out_cap) -> i32.
    /// Copies the stashed oversized response from the last `pb_host_call` into
    /// `out_ptr[0..out_cap]` and clears it. Returns bytes written (`>= 0`), `-1` if no
    /// stashed response is pending or pointers are invalid, or `<= -2` (`-needed`) if
    /// `out_cap` is still too small.
    pub const host_take_sig: [:0]const u8 = "(ii)i";
};

const testing = std.testing;

test "GuestSlice: pack and unpack roundtrip" {
    const s: GuestSlice = .{ .ptr = 0x0010_2030, .len = 4096 };
    const packed_val = s.pack();
    const unpacked = GuestSlice.unpack(packed_val);
    try testing.expectEqual(s.ptr, unpacked.ptr);
    try testing.expectEqual(s.len, unpacked.len);
}
