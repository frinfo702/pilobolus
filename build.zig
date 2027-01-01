//! Build for Pilobolus: the editor client, the workspace server, the tests and the
//! benchmarks.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // One module for the whole project. Its root is `root.zig`, so files under `testdata/`
    // are reachable from `@embedFile`.
    const mod = b.addModule("pilobolus", .{
        .root_source_file = b.path("root.zig"),
        .target = target,
        .optimize = optimize,
        // The terminal, sockets and the C dependencies (tree-sitter, SQLite, later Lua) go
        // through libc.
        .link_libc = true,
    });
    mod.addOptions("build_options", buildOptions(b, true));
    // Compiling the grammars' queries takes unoptimized tree-sitter seconds, at every server
    // start and in many tests; plugins run in WAMR's interpreter. Debug builds get both fast.
    const vendored: std.builtin.OptimizeMode = if (optimize == .debug) .ReleaseFast else optimize;
    const tree_sitter = treeSitter(b, target, vendored);
    tree_sitter.addTo(mod);
    const sqlite = sqlite3(b, target, optimize);
    mod.linkLibrary(sqlite);
    const lua_lib = lua(b, target, optimize);
    mod.linkLibrary(lua_lib);
    const wamr_lib = wamr(b, target, vendored);
    mod.linkLibrary(wamr_lib);

    // `pb`: the client, and with `--server` the workspace server.
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "pilobolus", .module = mod }},
    });
    const exe = b.addExecutable(.{ .name = "pb", .root_module = exe_mod });
    b.installArtifact(exe);
    const run_exe = b.addRunArtifact(exe);
    run_exe.addPassthruArgs();
    const run_step = b.step("run", "Run pb");
    run_step.dependOn(&run_exe.step);

    // The rope benchmarks. Build in release (`-Doptimize=ReleaseFast`) for numbers that
    // compare with criterion's.
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("bench/run.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "pilobolus", .module = mod }},
    });
    const bench_exe = b.addExecutable(.{ .name = "pb-bench", .root_module = bench_mod });
    const run_bench = b.addRunArtifact(bench_exe);
    const bench_step = b.step("bench", "Run the benchmarks (use -Doptimize=ReleaseFast)");
    bench_step.dependOn(&run_bench.step);

    const test_step = b.step("test", "Run the tests");
    const test_filter = b.option([]const u8, "test-filter", "Run only the tests whose names contain this");
    const filters: []const []const u8 = if (test_filter) |f| b.dupeStrings(&.{f}) else &.{};

    // The language server the LSP tests drive. It does not import the port's module, so its
    // path can reach the tests through their options; the tests build a copy of the module
    // for that, leaving `pb` without the fake.
    // The indexing child the SIGKILL test spawns. It must be a process of its own: the test
    // used to fork itself, and forking the test runner after its threads exist made the run
    // fail now and then.
    const index_child_mod = b.createModule(.{
        .root_source_file = b.path("index/sigkill_child.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "pilobolus", .module = mod }},
    });
    const index_child = b.addExecutable(.{ .name = "pb-index-child", .root_module = index_child_mod });

    const fake_lsp_mod = b.createModule(.{
        .root_source_file = b.path("fake_lsp_main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    fake_lsp_mod.addOptions("build_options", buildOptions(b, false));
    const fake_lsp = b.addExecutable(.{ .name = "pb-fake-lsp", .root_module = fake_lsp_mod });
    const test_plugin_wasm = buildTestPlugin(b, "testdata/plugins/test_plugin.zig", "test_plugin");
    const test_options = buildOptions(b, true);
    test_options.addOptionPath("fake_lsp", fake_lsp.getEmittedBin());
    test_options.addOptionPath("index_child", index_child.getEmittedBin());
    test_options.addOptionPath("test_plugin_wasm", test_plugin_wasm.getEmittedBin());
    test_options.addOptionPath("notebook_wasm", buildTestPlugin(b, "official-plugins/notebook/plugin.zig", "notebook").getEmittedBin());
    test_options.addOptionPath("typst_preview_wasm", buildTestPlugin(b, "official-plugins/typst-preview/plugin.zig", "typst-preview").getEmittedBin());
    test_options.addOptionPath("icons_wasm", buildTestPlugin(b, "official-plugins/icons/plugin.zig", "icons").getEmittedBin());
    const test_mod = b.createModule(.{
        .root_source_file = b.path("root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    test_mod.addOptions("build_options", test_options);
    tree_sitter.addTo(test_mod);
    test_mod.linkLibrary(sqlite);
    test_mod.linkLibrary(lua_lib);
    test_mod.linkLibrary(wamr_lib);
    for ([_]*std.Build.Module{ test_mod, exe_mod }) |m| {
        const tests = b.addTest(.{ .root_module = m, .filters = filters });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }
    // The notebook bridge's own check needs no Jupyter, only a Python to run it.
    if (test_filter == null) {
        const bridge = b.addSystemCommand(&.{ "python3", "-I" });
        bridge.addFileArg(b.path("official-plugins/notebook/bridge.py"));
        bridge.addArg("--check");
        bridge.expectStdOutEqual("ok\n");
        test_step.dependOn(&bridge.step);
    }

    // The same module with the sizes the shipping build uses, for the tests that compare
    // with what the Rust code returned at those sizes (the rope's chunks, say).
    const full_size = b.createModule(.{
        .root_source_file = b.path("root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    full_size.addOptions("build_options", buildOptions(b, false));
    tree_sitter.addTo(full_size);
    full_size.linkLibrary(sqlite);
    full_size.linkLibrary(lua_lib);
    full_size.linkLibrary(wamr_lib);
    // Filters match any of them, so a narrower one replaces "at full size" only when it
    // names full-size tests itself.
    const full_size_filter = test_filter orelse "at full size";
    if (std.mem.indexOf(u8, full_size_filter, "at full size") != null) {
        const full_size_tests = b.addTest(.{ .root_module = full_size, .filters = b.dupeStrings(&.{full_size_filter}) });
        test_step.dependOn(&b.addRunArtifact(full_size_tests).step);
    }
}

/// `small_sizes`: in tests, shrink the rope's chunks as upstream's tests do, so that short
/// texts span many of them.
fn buildOptions(b: *std.Build, small_sizes: bool) *std.Build.Step.Options {
    const options = b.addOptions();
    options.addOption(bool, "small_sizes", small_sizes);
    options.addOption([]const u8, "version", @import("build.zig.zon").version);
    // The language-neutral E2E scenarios, read by the tests at run time: they sit outside the
    // module's root, where `@embedFile` cannot reach.
    options.addOption([]const u8, "snap_dir", b.root.joinString(b.allocator, "testdata/snap") catch @panic("out of memory"));
    return options;
}

const ExtraQuery = struct { suffix: []const u8, path: []const u8 };

/// The grammars `editor_core` parses with: their `build.zig.zon` dependency, whether they
/// have an external scanner, and the queries the port embeds.
const Grammar = struct {
    name: []const u8,
    dep: []const u8,
    scanner: bool,
    tags: bool,
    /// The grammar's highlight query.
    highlights: []const u8 = "queries/highlights.scm",
    /// A tags query from this repository, for grammars that ship none.
    tags_path: ?[]const u8 = null,
    /// An imports query from this repository.
    imports_path: ?[]const u8 = null,
    src: []const u8 = "src",
    extra_queries: []const ExtraQuery = &.{},
    /// `tree-sitter-kotlin`'s scanner calls `memcpy` with a null source and zero length on
    /// an empty stack, which UBSan rejects on Linux.
    no_sanitize: bool = false,
};

const grammars = [_]Grammar{
    .{ .name = "rust", .dep = "tree_sitter_rust", .scanner = true, .tags = true },
    .{ .name = "lua", .dep = "tree_sitter_lua", .scanner = true, .tags = true },
    .{ .name = "toml", .dep = "tree_sitter_toml_ng", .scanner = true, .tags = false, .tags_path = "queries/tags/toml.scm" },
    .{ .name = "json", .dep = "tree_sitter_json", .scanner = false, .tags = false, .tags_path = "queries/tags/json.scm" },
    .{ .name = "python", .dep = "tree_sitter_python", .scanner = true, .tags = true },
    .{ .name = "zig", .dep = "tree_sitter_zig", .scanner = false, .tags = false, .tags_path = "queries/tags/zig.scm", .imports_path = "queries/imports/zig.scm" },
    .{
        .name = "javascript",
        .dep = "tree_sitter_javascript",
        .scanner = true,
        .tags = true,
        .imports_path = "queries/imports/javascript.scm",
        .extra_queries = &.{
            .{ .suffix = "highlights_jsx", .path = "queries/highlights-jsx.scm" },
            .{ .suffix = "highlights_params", .path = "queries/highlights-params.scm" },
        },
    },
    .{ .name = "typescript", .dep = "tree_sitter_typescript", .scanner = true, .tags = true, .src = "typescript/src", .imports_path = "queries/imports/javascript.scm" },
    .{ .name = "tsx", .dep = "tree_sitter_typescript", .scanner = true, .tags = true, .src = "tsx/src", .imports_path = "queries/imports/javascript.scm" },
    .{ .name = "go", .dep = "tree_sitter_go", .scanner = false, .tags = true, .imports_path = "queries/imports/go.scm" },
    .{ .name = "c", .dep = "tree_sitter_c", .scanner = false, .tags = true, .imports_path = "queries/imports/c.scm" },
    .{ .name = "cpp", .dep = "tree_sitter_cpp", .scanner = true, .tags = true, .imports_path = "queries/imports/cpp.scm" },
    .{ .name = "java", .dep = "tree_sitter_java", .scanner = false, .tags = true, .imports_path = "queries/imports/java.scm" },
    .{ .name = "bash", .dep = "tree_sitter_bash", .scanner = true, .tags = false, .tags_path = "queries/tags/bash.scm", .imports_path = "queries/imports/bash.scm" },
    .{ .name = "html", .dep = "tree_sitter_html", .scanner = true, .tags = false, .tags_path = "queries/tags/html.scm", .imports_path = "queries/imports/html.scm" },
    .{ .name = "css", .dep = "tree_sitter_css", .scanner = true, .tags = false, .tags_path = "queries/tags/css.scm", .imports_path = "queries/imports/css.scm" },
    .{ .name = "yaml", .dep = "tree_sitter_yaml", .scanner = true, .tags = false, .tags_path = "queries/tags/yaml.scm" },
    .{ .name = "ruby", .dep = "tree_sitter_ruby", .scanner = true, .tags = false, .tags_path = "queries/tags/ruby.scm", .imports_path = "queries/imports/ruby.scm" },
    .{ .name = "c_sharp", .dep = "tree_sitter_c_sharp", .scanner = true, .tags = true, .imports_path = "queries/imports/csharp.scm" },
    .{ .name = "kotlin", .dep = "tree_sitter_kotlin", .scanner = true, .tags = false, .no_sanitize = true, .tags_path = "queries/tags/kotlin.scm", .imports_path = "queries/imports/kotlin.scm" },
    .{ .name = "swift", .dep = "tree_sitter_swift", .scanner = true, .tags = true, .imports_path = "queries/imports/swift.scm" },
    .{ .name = "php", .dep = "tree_sitter_php", .scanner = true, .tags = true, .src = "php/src", .imports_path = "queries/imports/php.scm" },
    .{ .name = "nix", .dep = "tree_sitter_nix", .scanner = true, .tags = true, .imports_path = "queries/imports/nix.scm" },
    .{ .name = "scala", .dep = "tree_sitter_scala", .scanner = true, .tags = true, .imports_path = "queries/imports/scala.scm" },
    .{ .name = "dart", .dep = "tree_sitter_dart", .scanner = true, .tags = true, .imports_path = "queries/imports/dart.scm" },
    .{ .name = "r", .dep = "tree_sitter_r", .scanner = true, .tags = true, .imports_path = "queries/imports/r.scm" },
    .{ .name = "haskell", .dep = "tree_sitter_haskell", .scanner = true, .tags = false, .tags_path = "queries/tags/haskell.scm", .imports_path = "queries/imports/haskell.scm" },
    .{ .name = "elixir", .dep = "tree_sitter_elixir", .scanner = true, .tags = true, .imports_path = "queries/imports/elixir.scm" },
    .{ .name = "markdown", .dep = "tree_sitter_markdown", .scanner = true, .tags = false, .src = "tree-sitter-markdown/src", .highlights = "tree-sitter-markdown/queries/highlights.scm" },
    .{ .name = "typst", .dep = "tree_sitter_typst", .scanner = true, .tags = false, .highlights = "queries/typst/highlights.scm" },
    .{ .name = "containerfile", .dep = "tree_sitter_containerfile", .scanner = true, .tags = false },
    // Upstream's OCaml tags query takes ~0.9 s to compile per grammar, so it is left out.
    .{ .name = "ocaml", .dep = "tree_sitter_ocaml", .scanner = true, .tags = false, .src = "grammars/ocaml/src" },
    .{ .name = "ocaml_interface", .dep = "tree_sitter_ocaml", .scanner = true, .tags = false, .src = "grammars/interface/src" },
    .{ .name = "clojure_orchard", .dep = "tree_sitter_clojure", .scanner = false, .tags = false },
    .{ .name = "cmake", .dep = "tree_sitter_cmake", .scanner = true, .tags = false },
    .{ .name = "svelte", .dep = "tree_sitter_svelte", .scanner = true, .tags = false },
    .{ .name = "proto", .dep = "tree_sitter_proto", .scanner = false, .tags = true },
};

const TreeSitter = struct {
    libs: []const *std.Build.Step.Compile,
    /// `tree_sitter_queries`: `<name>_highlights` and `<name>_tags`, the grammars' query
    /// sources.
    queries: *std.Build.Module,

    fn addTo(ts: TreeSitter, m: *std.Build.Module) void {
        for (ts.libs) |lib| m.linkLibrary(lib);
        m.addImport("tree_sitter_queries", ts.queries);
    }
};

/// tree-sitter and its grammars, built from the crates.io sources the Rust build compiles
/// (the versions `build.zig.zon` pins), with the flags their `build.rs` files pass. Each
/// grammar is its own static library so its private `tree_sitter/` headers never shadow
/// another grammar's.
fn treeSitter(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) TreeSitter {
    var libs: std.ArrayList(*std.Build.Step.Compile) = .empty;

    const lib = b.addLibrary(.{
        .name = "tree-sitter",
        .linkage = .static,
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    libs.append(b.allocator, lib) catch @panic("OOM");
    const m = lib.root_module;
    const core = b.dependency("tree_sitter", .{});
    m.addIncludePath(core.path("src"));
    m.addIncludePath(core.path("include"));
    m.addCMacro("_POSIX_C_SOURCE", "200112L");
    m.addCMacro("_DEFAULT_SOURCE", "");
    m.addCMacro("_DARWIN_C_SOURCE", "");
    m.addCSourceFile(.{
        .file = core.path("src/lib.c"),
        .flags = &.{ "-std=c11", "-fvisibility=hidden", "-Wno-unused-parameter", "-Wno-incompatible-pointer-types" },
    });

    const queries = b.addWriteFiles();
    var source: std.ArrayList(u8) = .empty;
    for (grammars) |g| {
        const dep = b.dependency(g.dep, .{});
        const glib = b.addLibrary(.{
            .name = b.fmt("tree-sitter-{s}", .{g.name}),
            .linkage = .static,
            .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
        });
        const gm = glib.root_module;
        gm.addIncludePath(dep.path(g.src));
        gm.addCSourceFiles(.{
            .root = dep.path(g.src),
            .files = if (g.scanner) &.{ "parser.c", "scanner.c" } else &.{"parser.c"},
            .flags = if (g.no_sanitize) &.{ "-std=c11", "-fno-sanitize=undefined" } else &.{"-std=c11"},
        });
        libs.append(b.allocator, glib) catch @panic("OOM");
        for ([_][]const u8{ "highlights", "tags" }) |kind| {
            if (std.mem.eql(u8, kind, "tags") and !g.tags) continue;
            const file = b.fmt("{s}/{s}.scm", .{ g.name, kind });
            if (std.mem.eql(u8, kind, "highlights")) {
                _ = queries.addCopyFile(dep.path(g.highlights), file);
            } else {
                _ = queries.addCopyFile(dep.path("queries/tags.scm"), file);
            }
            source.appendSlice(b.allocator, b.fmt("pub const {s}_{s} = @embedFile(\"{s}\");\n", .{ g.name, kind, file })) catch @panic("OOM");
        }
        if (g.tags_path) |path| {
            const file = b.fmt("{s}/tags.scm", .{g.name});
            _ = queries.addCopyFile(b.path(path), file);
            source.appendSlice(b.allocator, b.fmt("pub const {s}_tags = @embedFile(\"{s}\");\n", .{ g.name, file })) catch @panic("OOM");
        }
        if (g.imports_path) |path| {
            const file = b.fmt("{s}/imports.scm", .{g.name});
            _ = queries.addCopyFile(b.path(path), file);
            source.appendSlice(b.allocator, b.fmt("pub const {s}_imports = @embedFile(\"{s}\");\n", .{ g.name, file })) catch @panic("OOM");
        }
        for (g.extra_queries) |q| {
            const file = b.fmt("{s}/{s}.scm", .{ g.name, q.suffix });
            _ = queries.addCopyFile(dep.path(q.path), file);
            source.appendSlice(b.allocator, b.fmt("pub const {s}_{s} = @embedFile(\"{s}\");\n", .{ g.name, q.suffix, file })) catch @panic("OOM");
        }
    }
    const root = queries.add("queries.zig", source.items);
    return .{ .libs = libs.items, .queries = b.createModule(.{ .root_source_file = root }) };
}

/// Lua 5.4, from the sources the `lua-src` crate the Rust build's mlua vendors (Lua 5.4.8),
/// with the definitions `lua-src`'s build script passes for the platform.
fn lua(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const lib = b.addLibrary(.{
        .name = "lua",
        .linkage = .static,
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    const dep = b.dependency("lua_src", .{});
    const m = lib.root_module;
    m.addIncludePath(dep.path("lua-5.4.8"));
    var flags: std.ArrayList([]const u8) = .empty;
    flags.append(b.allocator, "-DLUA_COMPAT_5_3") catch @panic("OOM");
    switch (target.result.os.tag) {
        .macos, .ios, .tvos, .watchos, .visionos => flags.append(b.allocator, "-DLUA_USE_MACOSX") catch @panic("OOM"),
        else => flags.append(b.allocator, "-DLUA_USE_LINUX") catch @panic("OOM"),
    }
    if (optimize == .debug) flags.append(b.allocator, "-DLUA_USE_APICHECK") catch @panic("OOM");
    m.addCSourceFiles(.{
        .root = dep.path("lua-5.4.8"),
        .files = &lua_sources,
        .flags = flags.items,
    });
    // The math and loadable-package helpers need libm and dl; the index never loads C
    // modules, but the symbols are in the library all the same.
    lib.root_module.linkSystemLibrary("m", .{});
    if (target.result.os.tag == .linux) lib.root_module.linkSystemLibrary("dl", .{});
    return lib;
}

/// Every Lua source except the standalone interpreter (`lua.c`) and compiler (`luac.c`),
/// which the crate does not ship.
const lua_sources = [_][]const u8{
    "lapi.c",    "lauxlib.c",  "lbaselib.c", "lcode.c",    "lcorolib.c", "lctype.c",
    "ldblib.c",  "ldebug.c",   "ldo.c",      "ldump.c",    "lfunc.c",    "lgc.c",
    "linit.c",   "liolib.c",   "llex.c",     "lmathlib.c", "lmem.c",     "loadlib.c",
    "lobject.c", "lopcodes.c", "loslib.c",   "lparser.c",  "lstate.c",   "lstring.c",
    "lstrlib.c", "ltable.c",   "ltablib.c",  "ltm.c",      "lundump.c",  "lutf8lib.c",
    "lvm.c",     "lzio.c",
};

/// SQLite, from the amalgamation `libsqlite3-sys` bundles (the version `build.zig.zon` pins), with
/// the flags its `build.rs` passes for rusqlite's `bundled` feature, but without loadable
/// extensions, which the index never loads.
fn sqlite3(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const lib = b.addLibrary(.{
        .name = "sqlite3",
        .linkage = .static,
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    const dep = b.dependency("libsqlite3_sys", .{});
    lib.root_module.addCSourceFile(.{
        .file = dep.path("sqlite3/sqlite3.c"),
        .flags = &.{
            "-DSQLITE_CORE",
            "-DSQLITE_DEFAULT_FOREIGN_KEYS=1",
            "-DSQLITE_ENABLE_API_ARMOR",
            "-DSQLITE_ENABLE_COLUMN_METADATA",
            "-DSQLITE_ENABLE_DBSTAT_VTAB",
            "-DSQLITE_ENABLE_FTS3",
            "-DSQLITE_ENABLE_FTS3_PARENTHESIS",
            "-DSQLITE_ENABLE_FTS5",
            "-DSQLITE_ENABLE_JSON1",
            "-DSQLITE_OMIT_LOAD_EXTENSION",
            "-DSQLITE_ENABLE_MEMORY_MANAGEMENT",
            "-DSQLITE_ENABLE_RTREE",
            "-DSQLITE_ENABLE_STAT4",
            "-DSQLITE_SOUNDEX",
            "-DSQLITE_THREADSAFE=1",
            "-DSQLITE_USE_URI",
            "-DHAVE_USLEEP=1",
            "-DHAVE_ISNAN",
            "-DHAVE_LOCALTIME_R",
            "-D_POSIX_THREAD_SAFE_FUNCTIONS",
        },
    });
    return lib;
}

/// Builds a standalone Wasm32 plugin fixture from Zig source for the test suite.
fn buildTestPlugin(b: *std.Build, source: []const u8, name: []const u8) *std.Build.Step.Compile {
    const wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
    });
    const exe = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(source),
            .target = wasm_target,
            .optimize = .ReleaseSmall,
        }),
    });
    exe.entry = .disabled;
    exe.rdynamic = true;
    return exe;
}

/// WebAssembly Micro Runtime (WAMR), compiled from the release tarball `build.zig.zon` pins
/// in Fast Interpreter mode without hardware-signal bounds checks (so it never installs
/// SIGSEGV handlers inside the workspace server).
fn wamr(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const lib = b.addLibrary(.{
        .name = "wamr",
        .linkage = .static,
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    const dep = b.dependency("wasm_micro_runtime", .{});
    const m = lib.root_module;

    const is_darwin = switch (target.result.os.tag) {
        .macos, .ios, .tvos, .watchos, .visionos => true,
        else => false,
    };
    const platform_dir = if (is_darwin) "core/shared/platform/darwin" else "core/shared/platform/linux";

    m.addIncludePath(dep.path("core/iwasm/include"));
    m.addIncludePath(dep.path("core/iwasm/common"));
    m.addIncludePath(dep.path("core/iwasm/interpreter"));
    m.addIncludePath(dep.path("core/iwasm/libraries/thread-mgr"));
    m.addIncludePath(dep.path("core/shared/include"));
    m.addIncludePath(dep.path("core/shared/utils"));
    m.addIncludePath(dep.path("core/shared/mem-alloc"));
    m.addIncludePath(dep.path("core/shared/platform/include"));
    m.addIncludePath(dep.path("core/shared/platform/common/libc-util"));
    m.addIncludePath(dep.path(platform_dir));
    // WAMR's darwin/platform_internal.h includes the obsolete <sys/timeb.h> without using it;
    // Zig's macOS SDK headers omit it, so provide an empty shim header.
    if (is_darwin) {
        const shim = b.addWriteFiles();
        _ = shim.add("sys/timeb.h", "/* obsolete header shim for WAMR */\n");
        m.addIncludePath(shim.getDirectory());
    }

    var flags: std.ArrayList([]const u8) = .empty;
    const base_flags = [_][]const u8{
        "-std=gnu99",
        "-DWASM_ENABLE_INTERP=1",
        "-DWASM_ENABLE_FAST_INTERP=1",
        "-DWASM_ENABLE_AOT=0",
        "-DWASM_ENABLE_JIT=0",
        "-DWASM_ENABLE_FAST_JIT=0",
        "-DWASM_ENABLE_LIBC_BUILTIN=0",
        "-DWASM_ENABLE_LIBC_WASI=0",
        "-DWASM_ENABLE_MULTI_MODULE=0",
        "-DWASM_ENABLE_BULK_MEMORY=1",
        "-DWASM_ENABLE_REF_TYPES=1",
        "-DWASM_ENABLE_THREAD_MGR=1",
        "-DWASM_ENABLE_SIMD=0",
        "-DWASM_DISABLE_HW_BOUND_CHECK=1",
        "-DWASM_DISABLE_WAKEUP_BLOCKING_OP=1",
        "-DBH_MALLOC=wasm_runtime_malloc",
        "-DBH_FREE=wasm_runtime_free",
        "-Wno-unused-parameter",
        "-Wno-sign-compare",
        "-Wno-implicit-fallthrough",
        "-fno-sanitize=undefined",
    };
    for (base_flags) |f| flags.append(b.allocator, f) catch @panic("OOM");

    if (is_darwin) {
        flags.append(b.allocator, "-DBH_PLATFORM_DARWIN") catch @panic("OOM");
    } else {
        flags.append(b.allocator, "-DBH_PLATFORM_LINUX") catch @panic("OOM");
        flags.append(b.allocator, "-D_GNU_SOURCE") catch @panic("OOM");
    }

    switch (target.result.cpu.arch) {
        .aarch64 => flags.append(b.allocator, "-DBUILD_TARGET_AARCH64") catch @panic("OOM"),
        .x86_64 => flags.append(b.allocator, "-DBUILD_TARGET_X86_64") catch @panic("OOM"),
        else => {},
    }

    m.addCSourceFiles(.{
        .root = dep.path("."),
        .files = &.{
            // Platform
            if (is_darwin) "core/shared/platform/darwin/platform_init.c" else "core/shared/platform/linux/platform_init.c",
            "core/shared/platform/common/posix/posix_malloc.c",
            "core/shared/platform/common/posix/posix_memmap.c",
            "core/shared/platform/common/posix/posix_thread.c",
            "core/shared/platform/common/posix/posix_time.c",
            "core/shared/platform/common/posix/posix_clock.c",
            "core/shared/platform/common/posix/posix_sleep.c",
            "core/shared/platform/common/libc-util/libc_errno.c",
            "core/shared/platform/common/memory/mremap.c",
            // Shared utils & allocator
            "core/shared/mem-alloc/mem_alloc.c",
            "core/shared/mem-alloc/ems/ems_alloc.c",
            "core/shared/mem-alloc/ems/ems_hmu.c",
            "core/shared/mem-alloc/ems/ems_kfc.c",
            "core/shared/utils/bh_assert.c",
            "core/shared/utils/bh_bitmap.c",
            "core/shared/utils/bh_common.c",
            "core/shared/utils/bh_hashmap.c",
            "core/shared/utils/bh_leb128.c",
            "core/shared/utils/bh_list.c",
            "core/shared/utils/bh_log.c",
            "core/shared/utils/bh_queue.c",
            "core/shared/utils/bh_vector.c",
            "core/shared/utils/runtime_timer.c",
            // IWASM common
            "core/iwasm/common/wasm_application.c",
            "core/iwasm/common/wasm_blocking_op.c",
            "core/iwasm/common/wasm_c_api.c",
            "core/iwasm/common/wasm_exec_env.c",
            "core/iwasm/common/wasm_loader_common.c",
            "core/iwasm/common/wasm_memory.c",
            "core/iwasm/common/wasm_native.c",
            "core/iwasm/common/wasm_runtime_common.c",
            // Interpreter (fast) & thread manager (enables cooperative termination)
            "core/iwasm/interpreter/wasm_interp_fast.c",
            "core/iwasm/interpreter/wasm_loader.c",
            "core/iwasm/interpreter/wasm_runtime.c",
            "core/iwasm/libraries/thread-mgr/thread_manager.c",
        },
        .flags = flags.items,
    });

    const invoke_native = switch (target.result.cpu.arch) {
        .aarch64 => "core/iwasm/common/arch/invokeNative_aarch64.s",
        .x86_64 => "core/iwasm/common/arch/invokeNative_em64.s",
        else => "core/iwasm/common/arch/invokeNative_general.c",
    };
    if (target.result.cpu.arch == .aarch64 or target.result.cpu.arch == .x86_64) {
        var asm_flags: std.ArrayList([]const u8) = .empty;
        asm_flags.append(b.allocator, "-x") catch @panic("OOM");
        asm_flags.append(b.allocator, "assembler-with-cpp") catch @panic("OOM");
        if (is_darwin) asm_flags.append(b.allocator, "-DBH_PLATFORM_DARWIN") catch @panic("OOM");
        m.addCSourceFile(.{
            .file = dep.path(invoke_native),
            .flags = asm_flags.items,
        });
    } else {
        m.addCSourceFile(.{
            .file = dep.path(invoke_native),
            .flags = flags.items,
        });
    }

    m.linkSystemLibrary("m", .{});
    if (target.result.os.tag == .linux) {
        m.linkSystemLibrary("pthread", .{});
        m.linkSystemLibrary("dl", .{});
    }
    return lib;
}
