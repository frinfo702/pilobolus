//! Build for the Zig port of Pilobolus. The Rust workspace (Cargo.toml) stays the shipping
//! build until the migration's cutover; see zig/README.md.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // One module for the whole port. Its root is `zig/root.zig`, so files under `zig/`
    // (including `zig/testdata/`) are reachable from `@embedFile`.
    const mod = b.addModule("pilobolus", .{
        .root_source_file = b.path("zig/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const tests = b.addTest(.{ .root_module = mod });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run the Zig port's tests");
    test_step.dependOn(&run_tests.step);
}
