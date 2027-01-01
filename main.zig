//! `pb`: the terminal client and, with `--server`, the workspace server. The client attaches
//! to the server on the workspace's socket, starting this binary as `pb --server` (unless
//! `--server-exe` names another) when none is running.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const posix = std.posix;
const pb = @import("pilobolus");
const protocol = pb.protocol;
const paths = pb.app.paths;
const terminal = pb.tui.terminal;
const TuiClient = pb.tui.client.TuiClient;
const connectOrSpawn = pb.app.connect.connectOrSpawn;

const usage =
    \\pb — the Pilobolus editor
    \\
    \\USAGE:
    \\    pb [--socket <path>] [--config <path>] [--server-exe <pb>] [file]
    \\    pb --server [--socket <path>]
    \\    pb --beside <view> | --float-of <view> | --image-of <view> | --document <id>   (used by plugins that open windows)
    \\    pb --log-path [--socket <path>]
    \\    pb query [--json] <command> [args] (see pb query --help)
    \\    pb run [--socket <path>] [--config <path>] -- <cmd> [args]
    \\    pb shell [--socket <path>] [--config <path>]
    \\    pb plugin <list|install|remove> [args]
    \\    pb proxy   (the server on stdin and stdout, for plugins that reconnect the client)
    \\    pb update [--check] [<tag>]   (see pb update --help)
    \\    pb --version
    \\
    \\Attaches to the workspace's server, starting `pb --server` when none is running.
    \\--server-exe names the server to start (default: this binary, or $PB_SERVER_EXE).
    \\
    \\`proxy` relays the workspace's server over stdin and stdout, for a client that reaches
    \\it through a command such as `docker exec -i <container> pb proxy` (editor.reconnect).
    \\
    \\`run` runs one command under a pseudo-terminal and records it in the editor's
    \\*capture* buffer (see :output); `shell` runs your shell the same way.
    \\
    \\`update` replaces this binary with the latest release. Running servers keep their
    \\version until they restart: `pb server stop`, then `pb`.
    \\
    \\The server reads init.lua (--config, PB_CONFIG, or the file under
    \\XDG_CONFIG_HOME), applying its theme, keymap and settings. It logs to stderr.
    \\PB_SOCKET names the workspace's socket when --socket is not given.
    \\
    \\KEYBINDINGS:
    \\    Ctrl+S   Save current file
    \\    Ctrl+Q   Detach and exit
    \\
;

const Args = struct {
    socket: ?[]const u8 = null,
    config: ?[]const u8 = null,
    server_exe: ?[]const u8 = null,
    file: ?[]const u8 = null,
    /// Print where a started server logs, as `pb --log-path` does, and exit.
    log_path: bool = false,
    /// Run the server instead of the client.
    server: bool = false,
    /// The view to split from, the view whose picker or popup to show, the view whose
    /// image to show, or an open document id to attach to. For programs that open windows
    /// for the editor (plugins), which get the ids from it.
    beside: ?protocol.view.ViewId = null,
    float_of: ?protocol.view.ViewId = null,
    image_of: ?protocol.view.ViewId = null,
    document_id: ?protocol.view.DocumentId = null,

    /// How many of `--beside`, `--float-of`, `--image-of` and `--document` were given.
    fn windowFlags(a: Args) u8 {
        return @as(u8, @intFromBool(a.beside != null)) + @intFromBool(a.float_of != null) + @intFromBool(a.image_of != null) + @intFromBool(a.document_id != null);
    }
};

/// Why the arguments were refused, for the caller to print.
const ArgError = struct { message: []const u8, arg: []const u8 = "" };

fn parseArgs(argv: []const [:0]const u8, why: *ArgError) error{InvalidArgs}!?Args {
    var a: Args = .{};
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) return null;
        if (std.mem.eql(u8, arg, "--log-path")) {
            a.log_path = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--server")) {
            a.server = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--document")) {
            i += 1;
            const id = std.fmt.parseInt(u64, if (i < argv.len) argv[i] else "", 10) catch {
                why.* = .{ .message = "option requires a document id", .arg = arg };
                return error.InvalidArgs;
            };
            a.document_id = @fromBackingInt(id);
            continue;
        }
        const window: ?*?protocol.view.ViewId = if (std.mem.eql(u8, arg, "--beside"))
            &a.beside
        else if (std.mem.eql(u8, arg, "--float-of"))
            &a.float_of
        else if (std.mem.eql(u8, arg, "--image-of"))
            &a.image_of
        else
            null;
        if (window) |dst| {
            i += 1;
            const id = std.fmt.parseInt(u64, if (i < argv.len) argv[i] else "", 10) catch {
                why.* = .{ .message = "option requires a view id", .arg = arg };
                return error.InvalidArgs;
            };
            dst.* = @fromBackingInt(id);
            continue;
        }
        const value: *?[]const u8 = if (std.mem.eql(u8, arg, "--socket"))
            &a.socket
        else if (std.mem.eql(u8, arg, "--config"))
            &a.config
        else if (std.mem.eql(u8, arg, "--server-exe"))
            &a.server_exe
        else if (std.mem.startsWith(u8, arg, "-")) {
            why.* = .{ .message = "unknown option", .arg = arg };
            return error.InvalidArgs;
        } else {
            if (a.file != null) {
                why.* = .{ .message = "unexpected extra argument", .arg = arg };
                return error.InvalidArgs;
            }
            a.file = arg;
            continue;
        };
        i += 1;
        if (i == argv.len) {
            why.* = .{ .message = "option requires a path argument", .arg = arg };
            return error.InvalidArgs;
        }
        value.* = argv[i];
    }
    if (a.server and a.log_path) {
        why.* = .{ .message = "--server and --log-path cannot be combined" };
        return error.InvalidArgs;
    }
    if ((a.server or a.log_path) and a.file != null) {
        why.* = .{ .message = "--server and --log-path take no file, got", .arg = a.file.? };
        return error.InvalidArgs;
    }
    if (a.windowFlags() > 1) {
        why.* = .{ .message = "--beside, --float-of, --image-of and --document cannot be combined" };
        return error.InvalidArgs;
    }
    if ((a.server or a.log_path) and a.windowFlags() > 0) {
        why.* = .{ .message = "--server and --log-path cannot be combined with --beside, --float-of, --image-of or --document" };
        return error.InvalidArgs;
    }
    if ((a.float_of != null or a.image_of != null or a.document_id != null) and a.file != null) {
        why.* = .{ .message = "--float-of, --image-of and --document take no file, got", .arg = a.file.? };
        return error.InvalidArgs;
    }
    return a;
}

/// A non-empty environment variable, or null.
fn envValue(env: *const std.process.Environ.Map, name: []const u8) ?[]const u8 {
    const value = env.get(name) orelse return null;
    return if (value.len > 0) value else null;
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    if (argv.len > 1 and std.mem.eql(u8, argv[1], "query")) return queryMain(init, argv[2..]);
    if (argv.len > 1 and std.mem.eql(u8, argv[1], "server")) return serverMain(init, argv[2..]);
    if (argv.len > 1 and std.mem.eql(u8, argv[1], "run")) return captureMain(init, argv[2..], .run);
    if (argv.len > 1 and std.mem.eql(u8, argv[1], "shell")) return captureMain(init, argv[2..], .shell);
    if (argv.len > 1 and std.mem.eql(u8, argv[1], "plugin")) return pb.app.plugin_cli.main(gpa, io, init.environ_map, argv[2..]);
    if (argv.len > 1 and std.mem.eql(u8, argv[1], "update")) return updateMain(init, argv[2..]);
    if (argv.len > 1 and std.mem.eql(u8, argv[1], "proxy")) return proxyMain(init);
    if (argv.len == 2 and (std.mem.eql(u8, argv[1], "--version") or std.mem.eql(u8, argv[1], "-V"))) {
        var out = Io.File.stdout().writerStreaming(io, &.{});
        try out.interface.print("pb {s}\n", .{pb.app.update.current_version});
        return 0;
    }
    var why: ArgError = undefined;
    const parsed = parseArgs(argv, &why) catch {
        std.log.err("{s}: {s}", .{ why.message, why.arg });
        return 2;
    };
    const args = parsed orelse {
        try Io.File.stdout().writeStreamingAll(io, usage);
        return 0;
    };

    const cwd = try Io.Dir.cwd().realPathFileAlloc(io, ".", gpa);
    defer gpa.free(cwd);
    const root = try paths.detectWorkspaceRoot(gpa, io, cwd);
    defer gpa.free(root);
    const socket = if (args.socket orelse envValue(init.environ_map, "PB_SOCKET")) |s|
        try gpa.dupe(u8, s)
    else
        try paths.defaultSocketPath(gpa, io, root, init.environ_map.get("XDG_RUNTIME_DIR"));
    defer gpa.free(socket);
    const config = args.config orelse envValue(init.environ_map, "PB_CONFIG");
    if (args.server) {
        // Leave the terminal of the client that started it: closing that window must not take
        // the server, its unsaved buffers and the other clients along. Fails, harmlessly, for
        // a server run by hand from a shell.
        _ = std.c.setsid();
        return runServer(gpa, io, socket, root, config, init.environ_map);
    }
    if (args.log_path) {
        const log = try paths.serverLogPath(gpa, socket);
        defer gpa.free(log);
        var out = Io.File.stdout().writerStreaming(io, &.{});
        try out.interface.print("{s}\n", .{log});
        return 0;
    }
    const self_exe = try std.process.executablePathAlloc(io, gpa);
    defer gpa.free(self_exe);
    const server_exe = args.server_exe orelse init.environ_map.get("PB_SERVER_EXE") orelse self_exe;

    // Ask about an unreviewed project config while the terminal is still in cooked mode.
    // A window opened from a running editor has nothing to ask about.
    if (args.windowFlags() == 0) try reviewProjectConfig(gpa, io, config, init.environ_map, root, socket);

    const file = if (args.file) |f| try std.fs.path.resolve(gpa, &.{ cwd, f }) else null;
    defer if (file) |f| gpa.free(f);

    // Connect before raw mode, so startup errors print normally.
    const stream = connectOrSpawn(gpa, io, socket, config, server_exe) catch |err| {
        std.log.err("cannot reach a server at {s}: {t}", .{ socket, err });
        return 1;
    };

    var client_session: Session = undefined;
    client_session.init(gpa, io, stream) catch |err| {
        stream.close(io);
        return err;
    };
    defer client_session.deinit();
    client_session.client.beside = args.beside;
    client_session.client.float_of = args.float_of;
    client_session.client.image_of = args.image_of;
    client_session.client.document_id = args.document_id;
    client_session.client.env = init.environ_map;
    if (builtin.mode == .debug) client_session.client.notice = pb.tui.client.debug_build_notice;

    // tmux and screen draw no images; the query would only set their title.
    const multiplexed = terminal.multiplexed(init.environ_map);
    if (multiplexed) client_session.client.graphics = false;
    const raw = terminal.RawTerminal.enter(!multiplexed) catch |err| {
        std.log.err("stdin is not a terminal: {t}", .{err});
        return 1;
    };
    const result = client_session.run(file);
    client_session.client.dropImage(&client_session.stdout.interface);
    raw.leave();
    result catch |err| {
        if (err == error.ReconnectFailed) {
            client_session.drainStderr();
            std.log.err("the reconnect command ended before reaching a server", .{});
        }
        // Read while the editor was up: it would have drawn over the screen.
        const tail = client_session.err_tail[0..client_session.err_len];
        if (tail.len > 0) std.log.err("the reconnect command wrote:\n{s}", .{std.mem.trimEnd(u8, tail, "\n")});
        if (client_session.client.fatal_message) |m| {
            std.log.err("server error: {s}", .{m});
            // After `pb update`, the server started before it is the old version.
            if (std.mem.startsWith(u8, m, "protocol version mismatch"))
                std.log.err("the running server is another version of pb; restart it with `pb server stop`, then run pb again", .{});
        }
        return err;
    };
    return 0;
}

/// `pb proxy`: relays stdio to the workspace's server, starting one when none runs.
fn proxyMain(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const cwd = try Io.Dir.cwd().realPathFileAlloc(io, ".", gpa);
    defer gpa.free(cwd);
    const root = try paths.detectWorkspaceRoot(gpa, io, cwd);
    defer gpa.free(root);
    const socket = if (envValue(init.environ_map, "PB_SOCKET")) |s|
        try gpa.dupe(u8, s)
    else
        try paths.defaultSocketPath(gpa, io, root, init.environ_map.get("XDG_RUNTIME_DIR"));
    defer gpa.free(socket);
    const self_exe = try std.process.executablePathAlloc(io, gpa);
    defer gpa.free(self_exe);
    pb.app.proxy.proxy(gpa, io, socket, envValue(init.environ_map, "PB_CONFIG"), self_exe) catch |err| {
        std.log.err("pb proxy: {t}", .{err});
        return 1;
    };
    return 0;
}

/// Asks whether to trust the workspace's `.pilobolus/init.lua` when it is new or changed and
/// `project_config` is on; only on a terminal, since nobody could answer otherwise (the
/// server then leaves it out and logs why).
fn reviewProjectConfig(gpa: Allocator, io: Io, config: ?[]const u8, env: *const std.process.Environ.Map, root: []const u8, socket: []const u8) !void {
    const stdin = Io.File.stdin();
    const stderr = Io.File.stderr();
    if (!(stdin.isTty(io) catch false) or !(stderr.isTty(io) catch false)) return;
    var in_buf: [256]u8 = undefined;
    var in = stdin.readerStreaming(io, &in_buf);
    var out_buf: [4096]u8 = undefined;
    var out = stderr.writerStreaming(io, &out_buf);
    const outcome = try pb.app.project_trust_prompt.review(gpa, io, config, env, root, &in.interface, &out.interface);
    if (outcome != .trusted and outcome != .denied) return;
    // A server already running read its config when it started.
    const addr: Io.net.UnixAddress = Io.net.UnixAddress.init(socket) catch return;
    const running = addr.connect(io) catch return;
    running.close(io);
    try out.interface.writeAll("pb: the server already running here keeps its configuration; run `pb server stop` and start pb again to use the new one\n");
    try out.interface.flush();
}

/// `pb query …`: exits 0 with results, 1 without, 2 on errors.
fn queryMain(init: std.process.Init, args: []const [:0]const u8) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const plain = try arena.alloc([]const u8, args.len);
    for (plain, args) |*p, a| p.* = a;
    const cwd = Io.Dir.cwd().realPathFileAlloc(io, ".", arena) catch ".";
    const cache_base = try pb.index.paths.cacheBase(arena, init.environ_map);
    var out_buf: [64 * 1024]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(io, &out_buf);
    var err = Io.File.stderr().writerStreaming(io, &.{});
    return pb.app.query_cli.exec(arena, init.gpa, io, plain, cwd, .{
        .cache_base = cache_base,
        .xdg_runtime_dir = init.environ_map.get("XDG_RUNTIME_DIR"),
        .socket = envValue(init.environ_map, "PB_SOCKET"),
    }, &out.interface, &err.interface);
}

/// `pb update [--check] [<tag>]`: replaces this binary with a release; servers already
/// running keep theirs until they restart.
fn updateMain(init: std.process.Init, args: []const [:0]const u8) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const plain = try arena.alloc([]const u8, args.len);
    for (plain, args) |*p, a| p.* = a;
    var out_buf: [4096]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(io, &out_buf);
    defer out.interface.flush() catch {};
    var err = Io.File.stderr().writerStreaming(io, &.{});
    var why: []const u8 = "";
    var opts = pb.app.update.parseArgs(plain, &why) catch {
        try err.interface.print("pb update: unexpected argument {s}\n{s}", .{ why, pb.app.update.usage });
        return 2;
    } orelse {
        try out.interface.writeAll(pb.app.update.usage);
        return 0;
    };
    if (init.environ_map.get("PB_REPO")) |repo| opts.repo = repo;
    const exe = try std.process.executablePathAlloc(io, arena);
    return pb.app.update.exec(arena, io, exe, opts, &out.interface, &err.interface);
}

/// `pb server stop|status`: shuts the workspace's server down through the socket, or
/// says whether one is listening there.
fn serverMain(init: std.process.Init, args: []const [:0]const u8) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    var action: enum { stop, status } = .stop;
    var socket_arg: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "stop")) {
            action = .stop;
        } else if (std.mem.eql(u8, a, "status")) {
            action = .status;
        } else if (std.mem.eql(u8, a, "--socket")) {
            i += 1;
            if (i == args.len) {
                std.log.err("--socket requires a path", .{});
                return 2;
            }
            socket_arg = args[i];
        } else {
            std.log.err("unknown action {s} (expected stop or status)", .{a});
            return 2;
        }
    }
    if (args.len == 0) {
        std.log.err("usage: pb server <stop|status> [--socket <path>]", .{});
        return 2;
    }
    const cwd = try Io.Dir.cwd().realPathFileAlloc(io, ".", gpa);
    defer gpa.free(cwd);
    const root = try paths.detectWorkspaceRoot(gpa, io, cwd);
    defer gpa.free(root);
    const socket = if (socket_arg orelse envValue(init.environ_map, "PB_SOCKET")) |s|
        try gpa.dupe(u8, s)
    else
        try paths.defaultSocketPath(gpa, io, root, init.environ_map.get("XDG_RUNTIME_DIR"));
    defer gpa.free(socket);
    var out = Io.File.stdout().writerStreaming(io, &.{});

    const addr: Io.net.UnixAddress = try .init(socket);
    const stream = addr.connect(io) catch {
        try out.interface.print("no server listening on {s}\n", .{socket});
        return 1;
    };
    defer stream.close(io);
    if (action == .status) {
        try out.interface.print("running at {s}\n", .{socket});
        return 0;
    }
    var wbuf: [4096]u8 = undefined;
    var writer = stream.writer(io, &wbuf);
    var enc: protocol.codec.Encoder = .init(gpa);
    defer enc.deinit();
    const shutdown: protocol.ClientMessage = .shutdown;
    try enc.writeFrame(&writer.interface, shutdown);
    try writer.interface.flush();

    var rbuf: [4096]u8 = undefined;
    var reader = stream.reader(io, &rbuf);
    var fds = [_]std.posix.pollfd{.{ .fd = stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    while (true) {
        if (try std.posix.poll(&fds, 5000) == 0) {
            std.log.err("the server at {s} did not answer", .{socket});
            return 1;
        }
        const msg = protocol.codec.readMessage(protocol.ServerMessage, &reader.interface, gpa) catch {
            std.log.err("the server at {s} closed the connection without an acknowledgement", .{socket});
            return 1;
        } orelse {
            std.log.err("the server at {s} closed the connection without an acknowledgement", .{socket});
            return 1;
        };
        defer msg.deinit();
        if (msg.value == .shutdown_ack) break;
    }
    try out.interface.print("stopped {s}\n", .{socket});
    return 0;
}

/// Says in the server log what became of the workspace's project config.
fn logProjectConfig(p: *const pb.server.config.Project) void {
    const trust = pb.server.project_trust;
    // The path and the error can carry text from the workspace; keep it off the log reader's
    // terminal.
    const path = trust.printable(p.path orelse return);
    switch (p.status) {
        .none => {},
        .disabled => std.log.info("ignoring {f}: `project_config` is not on in your config", .{path}),
        .applied => std.log.info("project configuration from {f}", .{path}),
        .untrusted => std.log.warn("ignoring {f}: it has not been trusted; run pb in the workspace to review it", .{path}),
        .changed => std.log.warn("ignoring {f}: it changed since it was trusted; run pb in the workspace to review it", .{path}),
        .denied => std.log.info("ignoring {f}: you declined it", .{path}),
        .failed => std.log.err("ignoring {f}: {f}", .{ path, trust.printable(p.err orelse "failed") }),
        .no_state_dir => std.log.warn("ignoring {f}: no state directory (set HOME or XDG_STATE_HOME) to record trust in", .{path}),
    }
}

/// Serves the workspace at `root` on `socket` until a client shuts the server down.
fn runServer(gpa: Allocator, io: Io, socket: []const u8, root: []const u8, config_arg: ?[]const u8, env: *const std.process.Environ.Map) !u8 {
    var why: []const u8 = "";
    var loaded = pb.server.config.load(gpa, io, config_arg, env, root, &why) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Config => {
            defer gpa.free(why);
            std.log.err("{s}", .{why});
            return 1;
        },
    };
    defer loaded.deinit(gpa);
    const c = &loaded.config;
    if (loaded.from_file) {
        std.log.info("configuration from {s}", .{loaded.path});
    } else if (config_arg != null) {
        std.log.warn("no configuration at {s}; using the defaults", .{loaded.path});
    }
    logProjectConfig(&loaded.project);
    for (c.warnings.items) |w| std.log.warn("{s}", .{w});

    var registry: pb.index.lang.LanguageRegistry = .builtin(gpa);
    defer registry.deinit();
    const cache_base = try pb.index.paths.cacheBase(gpa, env);
    defer gpa.free(cache_base);
    const global_gitignore = pb.index.ignore.gitconfigExcludesPath(gpa, io, env);
    defer if (global_gitignore) |g| gpa.free(g);
    // Declared before the socket server, so it outlives it: the server's threads use it.
    var services: pb.server.services.Services = .init(gpa, io, root, &registry);
    defer services.deinit();
    services.cache_base = cache_base;
    services.global_gitignore = global_gitignore;
    var server: pb.server.Server = .init(gpa, io);
    server.setWorkspaceRoot(root);
    const resolved_lsp = pb.server.config.resolveLsp(c);
    // Borrows the language names from `c`, which outlives the server.
    const languages = try gpa.alloc(pb.server.editor_settings.LanguageOverride, c.languages.count());
    defer gpa.free(languages);
    for (languages, c.languages.keys(), c.languages.values()) |*l, name, o| l.* = .{ .language = name, .override = o };
    server.config = .{
        .dialect = c.dialect,
        .editor = c.editorSettings(),
        .languages = languages,
        .editorconfig = c.editorconfig,
        .scrolloff = c.scrolloff,
        .mouse = c.mouse,
        .path_line = c.path_line,
        .wrap_indicator = c.wrap_indicator,
        .whitespace = c.whitespace,
        .clipboard = c.clipboard,
        .clipboard_provider = if (c.clipboard == .auto) pb.server.clipboard.detect(io, env) else null,
        .syntax = .{ .enabled = c.syntax_enabled, .highlight = c.syntax_highlight, .selection = c.syntax_selection },
        .line_numbers = c.line_numbers,
        .relative_line_numbers = c.relative_line_numbers,
        .picker_preview = c.picker_preview,
        .picker_rows = c.picker_rows,
        .key_hints = c.key_hints,
        .statusline = c.statusline,
        .tab_bar = c.tab_bar,
        .breadcrumb = c.breadcrumb,
        .icon_theme = c.icon_theme,
        .syntax_colors = c.theme.syntax_colors,
        .theme = c.theme.styles,
        .theme_mode = c.theme.mode,
        .theme_light = c.theme.light,
        .theme_dark = c.theme.dark,
        .watch = c.watch,
        .debounce_ms = c.debounce_ms,
        .index_enabled = c.index_enabled,
        .index_exclude = c.index_exclude,
        .index_threads = c.index_threads,
        .lsp_specs = resolved_lsp.servers,
        .lsp_server_refs = resolved_lsp.server_refs,
        .lsp_tools = resolved_lsp.tools,
        .lsp_timeout_ms = c.lsp_timeout_ms,
        .lsp_max_restarts = c.lsp_max_restarts,
        .capture_enabled = c.capture_enabled,
        .capture_max_records = c.capture_max_records,
        .capture_max_bytes = c.capture_max_bytes,
        .keymap = c.keymap,
    };
    // The server owns the keymap from here.
    c.keymap = .{};
    const s = pb.server.ipc.SocketServer.bind(gpa, io, socket, server, &services) catch |e| {
        server.deinit();
        switch (e) {
            error.AlreadyListening => std.log.err("an active editor server is already listening on {s}", .{socket}),
            else => std.log.err("cannot serve on {s}: {t}", .{ socket, e }),
        }
        return 1;
    };
    defer s.destroy();
    if (c.plugins_enabled) loadConfiguredPlugins(gpa, io, env, c, s);
    try s.run();
    return 0;
}

/// Loads installed plugins from `$XDG_DATA_HOME/pilobolus/plugins` plus any explicit
/// `plugins.<id>.path` entries from `init.lua`. Individual load errors are logged and
/// skipped so a broken plugin never prevents the server from starting.
fn loadConfiguredPlugins(
    gpa: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    c: *const pb.server.config.Config,
    s: *pb.server.ipc.SocketServer,
) void {
    const loader = pb.plugin.loader;
    var loaded_ids: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = loaded_ids.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        loaded_ids.deinit(gpa);
    }

    // 1. Explicit path overrides in `init.lua`.
    var spec_it = c.plugins.iterator();
    while (spec_it.next()) |entry| {
        const id = entry.key_ptr.*;
        const spec = entry.value_ptr.*;
        if (!spec.enabled) continue;
        const p = spec.path orelse continue;
        if (loadOnePlugin(gpa, io, s, id, p, spec.settings)) |manifest_id| {
            const gop = loaded_ids.getOrPut(gpa, manifest_id) catch {
                gpa.free(manifest_id);
                continue;
            };
            if (gop.found_existing) gpa.free(manifest_id);
        }
    }

    // 2. Auto-discovered plugins from `$XDG_DATA_HOME/pilobolus/plugins`.
    const plugin_dir = (loader.defaultPluginDir(gpa, env) catch return) orelse return;
    defer gpa.free(plugin_dir);
    const installed = loader.discoverInstalled(gpa, io, plugin_dir) catch return;
    defer {
        for (installed) |*item| item.deinit(gpa);
        gpa.free(installed);
    }
    for (installed) |item| {
        if (loaded_ids.contains(item.manifest.id)) continue;
        var settings: ?std.json.Value = null;
        if (c.plugins.get(item.manifest.id)) |spec| {
            if (!spec.enabled) continue;
            settings = spec.settings;
        }
        if (loadOnePlugin(gpa, io, s, item.manifest.id, item.dir_path, settings)) |mid| {
            gpa.free(mid);
        }
    }
}

fn loadOnePlugin(
    gpa: Allocator,
    io: Io,
    s: *pb.server.ipc.SocketServer,
    id: []const u8,
    path: []const u8,
    settings: ?std.json.Value,
) ?[]u8 {
    var art = pb.plugin.loader.loadFromPath(gpa, io, path, id) catch |e| {
        std.log.warn("failed to read plugin '{s}' from {s}: {t}", .{ id, path, e });
        return null;
    };
    defer art.deinit(gpa);

    const cfg_json = if (settings) |v|
        std.json.Stringify.valueAlloc(gpa, v, .{}) catch return null
    else
        gpa.dupe(u8, "{}") catch return null;
    defer gpa.free(cfg_json);

    s.loadPlugin(art.manifest, art.wasm_bytes, cfg_json) catch |e| {
        std.log.warn("failed to initialize plugin '{s}': {t}", .{ art.manifest.id, e });
        return null;
    };
    std.log.info("loaded plugin '{s}' ({s})", .{ art.manifest.id, art.manifest.version });
    return gpa.dupe(u8, art.manifest.id) catch null;
}

const CaptureMode = enum { run, shell };

/// `pb run [--socket p] [--config p] [--server-exe pb] [--] cmd…` and
/// `pb shell [--socket p] [--config p]`: runs the command (or the user's shell) under a
/// pseudo-terminal, recording it through the workspace server, and exits with its code.
fn captureMain(init: std.process.Init, args: []const [:0]const u8, mode: CaptureMode) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const help_text = if (mode == .run) run_usage else shell_usage;
    const mode_name = if (mode == .run) "run" else "shell";
    var socket_arg: ?[]const u8 = null;
    var config: ?[]const u8 = null;
    var server_exe_arg: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--")) {
            i += 1;
            break;
        }
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            try Io.File.stdout().writeStreamingAll(io, help_text);
            return 0;
        }
        const value: *?[]const u8 = if (std.mem.eql(u8, a, "--socket"))
            &socket_arg
        else if (std.mem.eql(u8, a, "--config"))
            &config
        else if (std.mem.eql(u8, a, "--server-exe"))
            &server_exe_arg
        else if (std.mem.startsWith(u8, a, "-")) {
            std.log.err("{s}: unknown option {s}", .{ mode_name, a });
            return 2;
        } else break;
        i += 1;
        if (i == args.len) {
            std.log.err("{s}: {s} requires a value", .{ mode_name, a });
            return 2;
        }
        value.* = args[i];
    }
    const command = args[i..];
    if (mode == .run and command.len == 0) {
        try Io.File.stderr().writeStreamingAll(io, run_usage);
        return 2;
    }
    if (mode == .shell and command.len != 0) {
        std.log.err("shell: unexpected argument {s}", .{command[0]});
        return 2;
    }
    const cwd = try Io.Dir.cwd().realPathFileAlloc(io, ".", gpa);
    defer gpa.free(cwd);
    const root = try paths.detectWorkspaceRoot(gpa, io, cwd);
    defer gpa.free(root);
    const socket = if (socket_arg orelse envValue(init.environ_map, "PB_SOCKET")) |s|
        try gpa.dupe(u8, s)
    else
        try paths.defaultSocketPath(gpa, io, root, init.environ_map.get("XDG_RUNTIME_DIR"));
    defer gpa.free(socket);
    const server_config = config orelse envValue(init.environ_map, "PB_CONFIG");
    const self_exe = try std.process.executablePathAlloc(io, gpa);
    defer gpa.free(self_exe);
    const server_exe = server_exe_arg orelse init.environ_map.get("PB_SERVER_EXE") orelse self_exe;
    var sink = pb.shell.sink.Sink.connect(gpa, io, socket, server_config, server_exe);
    defer sink.close();
    if (mode == .run) return pb.shell.run.run(gpa, io, command, &sink);
    const runtime_dir = try std.fs.path.resolve(gpa, &.{ cwd, std.fs.path.dirname(socket) orelse "/tmp" });
    defer gpa.free(runtime_dir);
    return pb.shell.run.shell(gpa, io, &sink, runtime_dir, init.environ_map);
}

const run_usage =
    \\usage: pb run [--socket <path>] [--config <path>] [--server-exe <pb>] -- <command> [args]
    \\
;

const shell_usage =
    \\usage: pb shell [--socket <path>] [--config <path>] [--server-exe <pb>]
    \\
;

/// Writes `command` as a shell would read it back: arguments that need it in single
/// quotes, and arguments with control or invisible format characters (which would draw over
/// the question, or show other text than the bytes that run) in `$'...'` with each such
/// character escaped, so what the user approves is what runs.
fn writeCommand(w: *Io.Writer, command: []const []const u8) Io.Writer.Error!void {
    for (command, 0..) |a, i| {
        if (i > 0) try w.writeByte(' ');
        if (hidesText(a)) {
            try w.writeAll("$'");
            var rest = a;
            while (rest.len > 0) {
                const n = std.unicode.utf8ByteSequenceLength(rest[0]) catch 0;
                const cp = if (n > 0 and n <= rest.len) std.unicode.utf8Decode(rest[0..n]) catch null else null;
                const c = cp orelse {
                    try w.print("\\x{x:0>2}", .{rest[0]});
                    rest = rest[1..];
                    continue;
                };
                switch (c) {
                    '\n' => try w.writeAll("\\n"),
                    '\t' => try w.writeAll("\\t"),
                    '\r' => try w.writeAll("\\r"),
                    '\\' => try w.writeAll("\\\\"),
                    '\'' => try w.writeAll("\\'"),
                    0...8, 0xb...0xc, 0xe...0x1f, 0x7f => try w.print("\\x{x:0>2}", .{c}),
                    else => if (!isFormat(c))
                        try w.writeAll(rest[0..n])
                    else if (c > 0xffff)
                        try w.print("\\U{X:0>8}", .{c})
                    else
                        try w.print("\\u{X:0>4}", .{c}),
                }
                rest = rest[n..];
            }
            try w.writeByte('\'');
            continue;
        }
        const quote = a.len == 0 or std.mem.indexOfAny(u8, a, " \t'\"\\$`;&|<>()*?[]{}~#!") != null;
        if (quote) try w.writeByte('\'');
        for (a) |b| if (b == '\'') try w.writeAll("'\\''") else try w.writeByte(b);
        if (quote) try w.writeByte('\'');
    }
}

/// Whether `a` has bytes a terminal would not show as themselves: control characters,
/// invalid UTF-8, or format characters that reorder or hide text.
fn hidesText(a: []const u8) bool {
    var it = (std.unicode.Utf8View.init(a) catch return true).iterator();
    while (it.nextCodepoint()) |c| if (c < 0x20 or c == 0x7f or isFormat(c)) return true;
    return false;
}

/// Bidi controls, zero-width characters and the like (most of Unicode's Cf category, and C1 controls).
fn isFormat(c: u21) bool {
    return switch (c) {
        0x80...0x9f, 0xad, 0x61c, 0x180e, 0x200b...0x200f, 0x202a...0x202e, 0x2060...0x206f, 0xfeff, 0xfff9...0xfffb, 0xe0000...0xe007f => true,
        else => false,
    };
}

test writeCommand {
    var out: Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeCommand(&out.writer, &.{ "docker", "exec", "-e", "HOME=/h", "c1", "sh", "-c", "it's", "", "/ワーク/a.zig" });
    try std.testing.expectEqualStrings("docker exec -e HOME=/h c1 sh -c 'it'\\''s' '' /ワーク/a.zig", out.written());
    out.clearRetainingCapacity();
    try writeCommand(&out.writer, &.{ "sh", "-c", "echo safe\necho pwned", "it's \x1b[2J\t\\", "a\u{202e}b\u{200b}\u{e0001}", "\xff" });
    try std.testing.expectEqualStrings("sh -c $'echo safe\\necho pwned' $'it\\'s \\x1b[2J\\t\\\\' $'a\\u202Eb\\u200B\\U000E0001' $'\\xff'", out.written());
}

const ask_header = "! The server asks to run this command here, to reconnect through it:";
const ask_footer = "Type yes and Enter to run it; anything else and Enter stays here.";

/// Whether the reconnect question, with a command `command_len` bytes long as `writeCommand`
/// writes it, fits on a `size` screen. Counts bytes as columns: never fewer than a
/// terminal shows, so it never says yes to a question that does not fit.
fn askFits(size: protocol.view.ViewportSize, command_len: usize, answer_len: usize) bool {
    if (size.width == 0) return false;
    const w: usize = size.width;
    const rows = struct {
        fn of(len: usize, width: usize) usize {
            return @max(1, std.math.divCeil(usize, len, width) catch unreachable);
        }
    }.of;
    // The header, a blank line, the command, a blank line, the footer and the answer.
    const total = rows(ask_header.len, w) + 1 + rows(command_len, w) + 1 + rows(ask_footer.len, w) + rows(2 + answer_len, w);
    return total <= size.height;
}

test askFits {
    // 6 rows when nothing wraps.
    try std.testing.expect(askFits(.{ .width = 80, .height = 6 }, 79, 3));
    try std.testing.expect(!askFits(.{ .width = 80, .height = 5 }, 79, 3));
    // A long command wraps: 1000 bytes take 13 rows of 80.
    try std.testing.expect(askFits(.{ .width = 80, .height = 18 }, 1000, 0));
    try std.testing.expect(!askFits(.{ .width = 80, .height = 17 }, 1000, 0));
    try std.testing.expect(!askFits(.{ .width = 0, .height = 100 }, 1, 0));
}

/// The client, its connection (which it owns) and the terminal, driven by one `poll` loop.
const Session = struct {
    gpa: Allocator,
    io: Io,
    stream: Io.net.Stream,
    /// The command the stream goes through, after a reconnect.
    child: ?std.process.Child = null,
    /// A reconnect the server asked for: it runs a command here, so it waits for the user
    /// to type `yes` and Enter. Meanwhile the server is not read, so nothing draws over it.
    asked: ?pb.tui.client.Reconnect = null,
    /// What the user typed at that question so far.
    answer_buf: [8]u8 = undefined,
    answer_len: usize = 0,
    /// The end of what the command wrote to its standard error, shown once the editor ends.
    err_tail: [4096]u8 = undefined,
    err_len: usize = 0,
    notice_buf: [512]u8 = undefined,
    to_server_buf: [4096]u8,
    to_server: Io.net.Stream.Writer,
    stdout_buf: [16 * 1024]u8,
    stdout: Io.File.Writer,
    /// Bytes read from the server, not yet a whole frame.
    inbox: std.ArrayList(u8),
    client: TuiClient,

    fn init(s: *Session, gpa: Allocator, io: Io, stream: Io.net.Stream) !void {
        s.* = .{
            .gpa = gpa,
            .io = io,
            .stream = stream,
            .to_server_buf = undefined,
            .to_server = undefined,
            .stdout_buf = undefined,
            .stdout = undefined,
            .inbox = .empty,
            .client = undefined,
        };
        s.to_server = stream.writer(io, &s.to_server_buf);
        s.stdout = Io.File.stdout().writerStreaming(io, &s.stdout_buf);
        s.client = .init(gpa, &s.to_server.interface);
    }

    fn deinit(s: *Session) void {
        if (s.asked) |*r| r.deinit(s.gpa);
        s.client.deinit();
        s.inbox.deinit(s.gpa);
        s.closeStream();
    }

    /// Closes the connection, and waits for the command it went through to see that and end.
    fn closeStream(s: *Session) void {
        s.stream.close(s.io);
        // Or it can block writing to a full pipe, and never end.
        s.drainStderr();
        if (s.child) |*c| _ = c.wait(s.io) catch {};
        s.child = null;
    }

    /// The command's standard error, while there is one to read.
    fn stderrFd(s: *const Session) posix.fd_t {
        const c = s.child orelse return -1;
        return if (c.stderr) |f| f.handle else -1;
    }

    /// Keeps the last `err_tail.len` bytes of what the command wrote to its standard error.
    /// False once it has closed it.
    fn readStderr(s: *Session) bool {
        var buf: [4096]u8 = undefined;
        const n = posix.read(s.stderrFd(), &buf) catch 0;
        if (n == 0) return false;
        const keep = @min(s.err_len, s.err_tail.len - n);
        std.mem.copyForwards(u8, s.err_tail[0..keep], s.err_tail[s.err_len - keep .. s.err_len]);
        @memcpy(s.err_tail[keep..][0..n], buf[0..n]);
        s.err_len = keep + n;
        return true;
    }

    /// Reads the command's standard error until it closes it, or is quiet for half a second.
    fn drainStderr(s: *Session) void {
        var fd = [_]posix.pollfd{.{ .fd = s.stderrFd(), .events = posix.POLL.IN, .revents = 0 }};
        if (fd[0].fd < 0) return;
        while ((posix.poll(&fd, 500) catch 0) > 0 and s.readStderr()) {}
    }

    /// Leaves this server for the one `r.command` reaches (`editor.reconnect`), attaching
    /// to `r.document` there. The terminal stays as it is; the new client redraws it all.
    /// When the command cannot start, stays and says why.
    fn reconnect(s: *Session, r: pb.tui.client.Reconnect, size: protocol.view.ViewportSize) !void {
        const through = pb.app.connect.throughCommand(s.io, r.command) catch |err| {
            s.client.notice = std.fmt.bufPrint(&s.notice_buf, "! cannot run {s} to reconnect: {t}", .{ r.command[0], err }) catch "! cannot reconnect";
            s.client.sendRequestFullSync() catch {}; // to show it
            return;
        };
        s.client.sendDetach() catch {};
        s.client.dropImage(&s.stdout.interface);
        // The next server sets the mouse again if its config wants it.
        if (s.client.display.mouse) {
            s.stdout.interface.writeAll(pb.tui.client.mouse_off) catch {};
            s.stdout.interface.flush() catch {};
        }
        const env = s.client.env;
        // The terminal answered the graphics query once, when it was entered.
        const graphics = s.client.graphics;
        s.client.deinit();
        s.closeStream();
        s.inbox.clearRetainingCapacity();
        s.stream = through.stream;
        s.child = through.child;
        const stream = through.stream;
        s.to_server = stream.writer(s.io, &s.to_server_buf);
        s.client = .init(s.gpa, &s.to_server.interface);
        s.client.env = env;
        s.client.graphics = graphics;
        s.client.cell_px = terminal.cellPixels();
        // The command can end before the server answers (a stopped container, say).
        s.client.startSession("pb", r.document, size) catch |err| switch (err) {
            error.WriteFailed => return error.ReconnectFailed,
            else => |e| return e,
        };
    }

    fn run(s: *Session, file: ?[]const u8) !void {
        var size = terminal.currentSize() orelse protocol.view.ViewportSize{ .width = 80, .height = 24 };
        s.client.cell_px = terminal.cellPixels();
        try s.client.startSession("pb", file, size);

        var fds = [_]posix.pollfd{
            .{ .fd = 0, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = s.stream.socket.handle, .events = posix.POLL.IN, .revents = 0 },
            // The reconnect command's standard error.
            .{ .fd = -1, .events = posix.POLL.IN, .revents = 0 },
        };
        var buf: [64 * 1024]u8 = undefined;
        while (true) {
            // Wake every 50 ms to notice a resize, as the Rust client does, and to flush an
            // ambiguous escape prefix that no later byte arrived to complete.
            const ready = try posix.poll(&fds, 50);

            if (fds[0].revents != 0) {
                const n = posix.read(0, &buf) catch 0;
                if (n == 0) return s.client.sendDetach() catch {};
                if (s.asked != null) {
                    // The server cannot run commands here by itself: the user says yes first.
                    if (try s.onAnswer(buf[0..n], size)) |answered| {
                        // Not polled while asking, so its revents are 0 this round: the new
                        // stream is not read before poll says it has data.
                        fds[1].fd = answered;
                        fds[2].fd = s.stderrFd();
                    }
                } else {
                    if (try s.client.onStdin(buf[0..n]) == .quit) return;
                    try s.client.flush(&s.stdout.interface);
                }
            }
            if (fds[2].revents != 0 and !s.readStderr()) fds[2].fd = -1;
            if (fds[1].revents != 0) {
                const n = posix.read(s.stream.socket.handle, &buf) catch 0;
                if (n == 0) {
                    // The server went away; after a reconnect, maybe before there was one.
                    if (s.child != null and s.client.view_state == null) return error.ReconnectFailed;
                    return;
                }
                try s.inbox.appendSlice(s.gpa, buf[0..n]);
                switch (try s.handleFrames()) {
                    .quit => return,
                    .reconnect => {
                        s.asked = s.client.reconnect_to.?;
                        s.client.reconnect_to = null;
                        s.answer_len = 0;
                        // Keys typed before the question was shown do not answer it.
                        var pending = [_]posix.pollfd{.{ .fd = 0, .events = posix.POLL.IN, .revents = 0 }};
                        while ((posix.poll(&pending, 0) catch 0) > 0) {
                            if ((posix.read(0, &buf) catch 0) == 0) break;
                        }
                        fds[1].fd = if (s.drawAsk(size)) -1 else s.refuseAsk();
                    },
                    .@"continue", .rendered => {},
                }
            }
            // Not while asking: it can draw the editor over the question.
            if (ready == 0 and s.asked == null) {
                if (try s.client.onStdinTimeout() == .quit) return;
                try s.client.flush(&s.stdout.interface);
            }

            if (terminal.currentSize()) |now| if (!std.meta.eql(now, size)) {
                size = now;
                s.client.cell_px = terminal.cellPixels();
                try s.client.onResize(size);
                if (s.asked != null and !s.drawAsk(size)) fds[1].fd = s.refuseAsk();
            };
        }
    }

    /// Draws the reconnect question over the whole screen: the server's statusline could
    /// hide it or cut the command short. False, drawing nothing, when it does not fit: the
    /// user must see all of the command, and what scrolls off the screen is gone.
    fn drawAsk(s: *Session, size: protocol.view.ViewportSize) bool {
        const answer = s.answer_buf[0..s.answer_len];
        // `writeCommand` never writes an argument shorter than it is: a command too long
        // as it is need not be escaped (a server can send megabytes) to be refused.
        var raw_len: usize = 0;
        for (s.asked.?.command) |a| raw_len += a.len + 1;
        if (!askFits(size, raw_len -| 1, answer.len)) return false;
        var command: Io.Writer.Allocating = .init(s.gpa);
        defer command.deinit();
        writeCommand(&command.writer, s.asked.?.command) catch return false;
        if (!askFits(size, command.written().len, answer.len)) return false;
        const w = &s.stdout.interface;
        w.print("\x1b[0m\x1b[2J\x1b[H{s}\r\n\r\n{s}\r\n\r\n{s}\r\n> {s}\x1b[?25h", .{ ask_header, command.written(), ask_footer, answer }) catch {};
        w.flush() catch {};
        return true;
    }

    /// Drops the reconnect question that cannot be shown, and says so. Returns the socket
    /// to poll again.
    fn refuseAsk(s: *Session) posix.fd_t {
        var r = s.asked.?;
        s.asked = null;
        r.deinit(s.gpa);
        s.client.renderer.invalidate();
        s.client.notice = "! reconnect refused: its command does not fit in the terminal";
        s.client.sendRequestFullSync() catch {};
        return s.stream.socket.handle;
    }

    /// Takes terminal input while the reconnect question is up. Once it is answered,
    /// returns the socket to poll from then on.
    fn onAnswer(s: *Session, bytes: []const u8, size: protocol.view.ViewportSize) !?posix.fd_t {
        // Escape sequences (keys, mouse, pastes) do not answer it.
        if (std.mem.indexOfScalar(u8, bytes, 0x1b) != null) return null;
        for (bytes) |b| switch (b) {
            '\r', '\n' => {
                var r = s.asked.?;
                s.asked = null;
                defer r.deinit(s.gpa);
                const yes = std.mem.eql(u8, s.answer_buf[0..s.answer_len], "yes");
                s.client.renderer.invalidate();
                if (yes) {
                    try s.reconnect(r, size);
                } else {
                    s.client.notice = "reconnect declined";
                    s.client.sendRequestFullSync() catch {};
                }
                return s.stream.socket.handle;
            },
            0x7f, 0x08 => s.answer_len -|= 1,
            else => if (s.answer_len < s.answer_buf.len and b >= 0x20) {
                s.answer_buf[s.answer_len] = b;
                s.answer_len += 1;
            },
        };
        return if (s.drawAsk(size)) null else s.refuseAsk();
    }

    /// Handles every whole frame in `inbox`.
    fn handleFrames(s: *Session) !pb.tui.client.Action {
        var pos: usize = 0;
        defer {
            if (pos > 0) {
                const rest = s.inbox.items[pos..];
                std.mem.copyForwards(u8, s.inbox.items[0..rest.len], rest);
                s.inbox.shrinkRetainingCapacity(rest.len);
            }
        }
        while (s.inbox.items.len - pos >= 4) {
            const len = std.mem.readInt(u32, s.inbox.items[pos..][0..4], .little);
            if (len > protocol.codec.max_frame_bytes) return error.FrameTooLarge;
            if (s.inbox.items.len - pos - 4 < len) break;
            const payload = s.inbox.items[pos + 4 ..][0..len];
            pos += 4 + len;
            const msg = try protocol.serde.parse(protocol.ServerMessage, s.gpa, payload);
            defer msg.deinit();
            switch (try s.client.onServer(msg.value, false, &s.stdout.interface)) {
                .quit, .reconnect => |a| return a,
                .@"continue", .rendered => {},
            }
        }
        return .@"continue";
    }
};

test "arguments" {
    const t = std.testing;
    var why: ArgError = undefined;
    const a = (try parseArgs(&.{ "pb", "--socket", "/s", "--server-exe", "/bin/pb", "notes.txt" }, &why)).?;
    try t.expectEqualStrings("/s", a.socket.?);
    try t.expectEqualStrings("/bin/pb", a.server_exe.?);
    try t.expectEqualStrings("notes.txt", a.file.?);
    try t.expectEqual(null, try parseArgs(&.{ "pb", "-h" }, &why));
    try t.expectError(error.InvalidArgs, parseArgs(&.{ "pb", "a", "b" }, &why));
    try t.expectEqualStrings("b", why.arg);
    try t.expectError(error.InvalidArgs, parseArgs(&.{ "pb", "--socket" }, &why));
    try t.expectEqualStrings("--socket", why.arg);
    try t.expect((try parseArgs(&.{ "pb", "--server", "--socket", "/s" }, &why)).?.server);
    try t.expectEqual(@as(?protocol.view.ViewId, @fromBackingInt(7)), (try parseArgs(&.{ "pb", "--float-of", "7" }, &why)).?.float_of);
    try t.expectError(error.InvalidArgs, parseArgs(&.{ "pb", "--beside", "x" }, &why));
    try t.expectError(error.InvalidArgs, parseArgs(&.{ "pb", "--beside", "1", "--float-of", "2" }, &why));
    try t.expectError(error.InvalidArgs, parseArgs(&.{ "pb", "--float-of", "2", "notes.txt" }, &why));
    try t.expectEqual(@as(?protocol.view.ViewId, @fromBackingInt(3)), (try parseArgs(&.{ "pb", "--image-of", "3" }, &why)).?.image_of);
    try t.expectEqual(@as(?protocol.view.DocumentId, @fromBackingInt(5)), (try parseArgs(&.{ "pb", "--document", "5" }, &why)).?.document_id);
    try t.expectError(error.InvalidArgs, parseArgs(&.{ "pb", "--document" }, &why));
    try t.expectError(error.InvalidArgs, parseArgs(&.{ "pb", "--document", "x" }, &why));
    try t.expectError(error.InvalidArgs, parseArgs(&.{ "pb", "--document", "5", "notes.txt" }, &why));
    try t.expectError(error.InvalidArgs, parseArgs(&.{ "pb", "--beside", "1", "--document", "5" }, &why));
    try t.expectError(error.InvalidArgs, parseArgs(&.{ "pb", "--server", "--document", "5" }, &why));
    try t.expectError(error.InvalidArgs, parseArgs(&.{ "pb", "--image-of", "2", "--float-of", "2" }, &why));
    try t.expectError(error.InvalidArgs, parseArgs(&.{ "pb", "--image-of", "2", "notes.txt" }, &why));
    try t.expectError(error.InvalidArgs, parseArgs(&.{ "pb", "--server", "--beside", "1" }, &why));
    try t.expectError(error.InvalidArgs, parseArgs(&.{ "pb", "--server", "--log-path" }, &why));
    try t.expectError(error.InvalidArgs, parseArgs(&.{ "pb", "--server", "notes.txt" }, &why));
}
