//! `pb-bench`: the rope benchmarks, written as JSON on stdout.

const std = @import("std");
const rope_bench = @import("rope_bench.zig");

pub fn main(init: std.process.Init) !void {
    var out_buf: [64 * 1024]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    try rope_bench.run(init.gpa, init.io, &out.interface);
    try out.interface.flush();
}
