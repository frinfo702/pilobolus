//! `pb-bench`: the rope, editor-core, server and socket benches, written as JSON on stdout.

const std = @import("std");
const harness = @import("harness.zig");
const core_bench = @import("core_bench.zig");
const rope_bench = @import("rope_bench.zig");
const server_bench = @import("server_bench.zig");
const socket_bench = @import("socket_bench.zig");

const note =
    "The benches, compared with the recorded Rust baseline in bench/baseline.json. " ++
    "The rope text comes from Zig's PRNG rather than rand, so those inputs differ; the core inputs are the same.";

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.c_allocator;
    var results: harness.Results = .init(gpa);
    defer results.deinit();
    try rope_bench.run(gpa, init.io, &results);
    try core_bench.run(gpa, init.io, &results);
    try server_bench.run(gpa, init.io, &results);
    try socket_bench.run(gpa, init.io, &results);

    var out_buf: [64 * 1024]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    try results.write(&out.interface, note);
    try out.interface.flush();
}
