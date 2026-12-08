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
        // The terminal, sockets and later the C dependencies (SQLite, Lua, tree-sitter)
        // go through libc.
        .link_libc = true,
    });
    mod.addOptions("build_options", buildOptions(b, true));

    // `pb-zig`, the client, until it replaces `pb` at the cutover.
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("zig/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "pilobolus", .module = mod }},
    });
    const exe = b.addExecutable(.{ .name = "pb-zig", .root_module = exe_mod });
    b.installArtifact(exe);
    const run_exe = b.addRunArtifact(exe);
    run_exe.addPassthruArgs();
    const run_step = b.step("run", "Run pb-zig");
    run_step.dependOn(&run_exe.step);

    const test_step = b.step("test", "Run the Zig port's tests");
    for ([_]*std.Build.Module{ mod, exe_mod }) |m| {
        const tests = b.addTest(.{ .root_module = m });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }

    // The same module with the sizes the shipping build uses, for the tests that compare
    // with what the Rust code returned at those sizes (the rope's chunks, say).
    const full_size = b.createModule(.{
        .root_source_file = b.path("zig/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    full_size.addOptions("build_options", buildOptions(b, false));
    const full_size_tests = b.addTest(.{ .root_module = full_size, .filters = &.{"at full size"} });
    test_step.dependOn(&b.addRunArtifact(full_size_tests).step);
}

/// `small_sizes`: in tests, shrink the rope's chunks as upstream's tests do, so that short
/// texts span many of them.
fn buildOptions(b: *std.Build, small_sizes: bool) *std.Build.Step.Options {
    const options = b.addOptions();
    options.addOption(bool, "small_sizes", small_sizes);
    return options;
}
