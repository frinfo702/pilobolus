//! The indexing child of `sigkill_test.zig`: opens the index for a workspace, says so on
//! stdout (`O`), syncs it (`S`), and waits to be killed. It is its own executable so the
//! test never forks the test runner (a forked child after threads exist is asking for
//! trouble).

const std = @import("std");
const Io = std.Io;
const posix = std.posix;
const pb = @import("pilobolus");

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len != 3) {
        std.log.err("usage: {s} <workspace root> <index dir>", .{argv[0]});
        return 2;
    }
    var registry: pb.index.lang.LanguageRegistry = .builtin(std.heap.c_allocator);
    defer registry.deinit();
    const index = pb.index.index.Index.open(std.heap.c_allocator, io, .{
        .root = argv[1],
        .dir = argv[2],
        .threads = 2,
        .registry = &registry,
        .segment_flush_files = 150,
    }) catch return 1;
    Io.File.stdout().writeStreamingAll(io, "O") catch return 1;
    index.handle().sync();
    Io.File.stdout().writeStreamingAll(io, "S") catch return 1;
    // The parent kills this process; a timeout here is only a lost parent.
    while (true) _ = posix.poll(&.{}, 60_000) catch {};
}
