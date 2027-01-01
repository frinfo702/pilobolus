//! The Unix socket listener hosting a `Server`. Port of `crates/editor_server/src/ipc.rs`,
//! with Lua configuration.
//!
//! One thread accepts connections. Each connection has a thread reading its frames and one
//! writing its outbox, so a slow client stalls only itself. The server sits behind one lock;
//! replies and broadcasts are encoded and queued while it is held, so each view gets its
//! diffs in the order they were built (every diff is incremental on the one before). A
//! syntax worker parses stale documents off the lock and pushes the refreshed highlights.
//! Queries and language-server requests run on threads of their own against `Services`, so
//! a slow one holds up neither input nor other queries.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const protocol = @import("../protocol/root.zig");
const codec = protocol.codec;
const serde = protocol.serde;
const ViewId = protocol.view.ViewId;
const ServerMessage = protocol.view.ServerMessage;
const ClientMessage = protocol.view.ClientMessage;
const server_ = @import("server.zig");
const Server = server_.Server;
const Outcome = server_.Outcome;
const SyntaxJob = server_.SyntaxJob;
const watcher = @import("watcher.zig");
const config_mod = @import("config.zig");
const services_ = @import("services.zig");
const scan = @import("../index/scan.zig");
const Services = services_.Services;
const QueryJob = server_.QueryJob;
const events = protocol.events;
const sup = @import("../lsp/supervisor.zig");
const lsp_manager = @import("../lsp/manager.zig");
const syntax = @import("../core/syntax/syntax.zig");
const nav = @import("nav.zig");
const plugin_host = @import("../plugin/host.zig");
const blocks_ = @import("blocks.zig");
const plugin_keys = @import("plugin_keys.zig");

/// The language of the server covering `path`.
fn languageOf(_: ?*anyopaque, path: []const u8) ?[]const u8 {
    const lang = syntax.LanguageId.fromPath(path) orelse return null;
    return lang.name();
}

/// What the language servers report outside answers: messages for the log, diagnostics for
/// the views (the latter with the diagnostics port).
const LspBridge = struct {
    s: *SocketServer,

    fn events(bridge: *LspBridge) sup.Events {
        return .{ .ctx = bridge, .diagnostics = diagnostics, .message = message };
    }

    fn diagnostics(ctx: *anyopaque, language: []const u8, d: sup.FileDiagnostics) void {
        const bridge: *LspBridge = @ptrCast(@alignCast(ctx));
        const s = bridge.s;
        s.server_mutex.lockUncancelable(s.io);
        defer s.server_mutex.unlock(s.io);
        var o: Outcome = .init(s.gpa);
        defer o.deinit();
        const event = s.server.setDiagnostics(&o, language, d);
        s.deliver(&o);
        // To the subscribers' queues, like a message event.
        SocketServer.deliverEvent(s, event);
    }

    fn message(ctx: *anyopaque, level: sup.MessageLevel, source: []const u8, text: []const u8, show: bool) void {
        const bridge: *LspBridge = @ptrCast(@alignCast(ctx));
        const services = bridge.s.services orelse return;
        _ = services.messages.post(level, source, text, show);
    }
};

/// Bridges Wasm plugin host calls (`plugin/host.zig`) to `SocketServer` and `Server`.
/// Every callback runs off `server_mutex` and takes the lock only for the duration of the
/// single server mutation.
const PluginBridge = struct {
    s: *SocketServer,

    fn callbacks(b: *PluginBridge) plugin_host.HostCallbacks {
        return .{
            .ctx = b,
            .register_language = registerLanguage,
            .unregister_plugin = unregisterPlugin,
            .register_command = registerCommand,
            .set_status = setStatus,
            .post_message = postMessage,
            .set_indicator = setIndicator,
            .show_popup = showPopup,
            .close_popup = closePopup,
            .open_picker = openPicker,
            .set_diagnostics = setDiagnostics,
            .lsp_request = lspRequest,
            .get_active_view = getActiveView,
            .get_buffer_text = getBufferText,
            .apply_edits = applyEdits,
            .open_file = openFile,
            .open_virtual_buffer = openVirtualBuffer,
            .close_virtual_buffer = closeVirtualBuffer,
            .claim_surface = claimSurface,
            .client_env = clientEnv,
            .server_info = serverInfo,
            .reconnect = reconnect,
            .set_block = setBlock,
            .remove_blocks = removeBlocks,
            .get_blocks = getBlocks,
            .set_cursor = setCursor,
            .register_mode = registerMode,
            .register_keymap = registerKeymap,
            .register_icon_theme = registerIconTheme,
            .set_mode = setMode,
            .show_image = showImage,
        };
    }

    fn showImage(ctx: ?*anyopaque, plugin_id: []const u8, view_id: ?u64, png_base64: ?[]const u8, width_percent: u8) bool {
        const s = selfOf(ctx);
        s.server_mutex.lockUncancelable(s.io);
        defer s.server_mutex.unlock(s.io);
        var o: Outcome = .init(s.gpa);
        defer o.deinit();
        const ok = s.server.showImageForView(&o, plugin_id, if (view_id) |v| @fromBackingInt(v) else null, png_base64, width_percent);
        s.deliver(&o);
        return ok;
    }

    fn setBlock(ctx: ?*anyopaque, plugin_id: []const u8, doc_id: u64, id: ?u64, spec: blocks_.Spec) ?u64 {
        const s = selfOf(ctx);
        s.server_mutex.lockUncancelable(s.io);
        defer s.server_mutex.unlock(s.io);
        var o: Outcome = .init(s.gpa);
        defer o.deinit();
        const block = s.server.setBlock(&o, plugin_id, @fromBackingInt(doc_id), id, spec);
        s.deliver(&o);
        return block;
    }

    fn removeBlocks(ctx: ?*anyopaque, plugin_id: []const u8, doc_id: u64, id: ?u64) bool {
        const s = selfOf(ctx);
        s.server_mutex.lockUncancelable(s.io);
        defer s.server_mutex.unlock(s.io);
        var o: Outcome = .init(s.gpa);
        defer o.deinit();
        const ok = s.server.removeBlocks(&o, plugin_id, @fromBackingInt(doc_id), id);
        s.deliver(&o);
        return ok;
    }

    fn getBlocks(ctx: ?*anyopaque, arena: Allocator, plugin_id: []const u8, doc_id: u64) ?[]const blocks_.Info {
        const s = selfOf(ctx);
        s.server_mutex.lockUncancelable(s.io);
        defer s.server_mutex.unlock(s.io);
        return s.server.getBlocks(arena, plugin_id, @fromBackingInt(doc_id));
    }

    fn setCursor(ctx: ?*anyopaque, view_id: ?u64, doc_id: ?u64, line: u32, col: u32) bool {
        const s = selfOf(ctx);
        s.server_mutex.lockUncancelable(s.io);
        defer s.server_mutex.unlock(s.io);
        var o: Outcome = .init(s.gpa);
        defer o.deinit();
        const ok = s.server.setCursorForView(&o, if (view_id) |v| @fromBackingInt(v) else null, if (doc_id) |d| @fromBackingInt(d) else null, line, col);
        s.deliver(&o);
        return ok;
    }

    fn registerMode(ctx: ?*anyopaque, plugin_id: []const u8, spec: plugin_keys.ModeSpec) ?[]const u8 {
        const s = selfOf(ctx);
        s.server_mutex.lockUncancelable(s.io);
        defer s.server_mutex.unlock(s.io);
        return s.server.plugin_keys.addMode(plugin_id, spec);
    }

    fn registerKeymap(ctx: ?*anyopaque, plugin_id: []const u8, spec: plugin_keys.KeymapSpec) ?[]const u8 {
        const s = selfOf(ctx);
        s.server_mutex.lockUncancelable(s.io);
        defer s.server_mutex.unlock(s.io);
        return s.server.plugin_keys.addKeymap(plugin_id, spec);
    }

    fn registerIconTheme(ctx: ?*anyopaque, arena: Allocator, plugin_id: []const u8, value: std.json.Value) ?[]const u8 {
        const s = selfOf(ctx);
        s.server_mutex.lockUncancelable(s.io);
        defer s.server_mutex.unlock(s.io);
        return s.server.registerIconTheme(plugin_id, value, arena);
    }

    fn setMode(ctx: ?*anyopaque, plugin_id: []const u8, view_id: ?u64, name: []const u8) bool {
        const s = selfOf(ctx);
        s.server_mutex.lockUncancelable(s.io);
        defer s.server_mutex.unlock(s.io);
        var o: Outcome = .init(s.gpa);
        defer o.deinit();
        const ok = s.server.setModeForView(&o, plugin_id, if (view_id) |v| @fromBackingInt(v) else null, name);
        s.deliver(&o);
        return ok;
    }

    fn selfOf(ctx: ?*anyopaque) *SocketServer {
        const b: *PluginBridge = @ptrCast(@alignCast(ctx.?));
        return b.s;
    }

    fn registerLanguage(ctx: ?*anyopaque, plugin_id: []const u8, id: []const u8, extensions: []const []const u8, filenames: []const []const u8) void {
        const s = selfOf(ctx);
        s.server_mutex.lockUncancelable(s.io);
        defer s.server_mutex.unlock(s.io);
        s.server.registerLanguage(plugin_id, id, extensions, filenames);
    }

    fn unregisterPlugin(ctx: ?*anyopaque, plugin_id: []const u8) void {
        const s = selfOf(ctx);
        s.server_mutex.lockUncancelable(s.io);
        defer s.server_mutex.unlock(s.io);
        s.server.unregisterPlugin(plugin_id);
    }

    fn claimSurface(ctx: ?*anyopaque, plugin_id: []const u8, surface: server_.Surface) void {
        const s = selfOf(ctx);
        s.server_mutex.lockUncancelable(s.io);
        defer s.server_mutex.unlock(s.io);
        s.server.claimSurface(plugin_id, surface);
    }

    fn clientEnv(ctx: ?*anyopaque, arena: Allocator, view_id: ?u64) ?[]const protocol.view.EnvVar {
        const s = selfOf(ctx);
        s.server_mutex.lockUncancelable(s.io);
        defer s.server_mutex.unlock(s.io);
        return s.server.clientEnv(arena, if (view_id) |v| @fromBackingInt(v) else null);
    }

    fn serverInfo(ctx: ?*anyopaque, arena: Allocator) plugin_host.ServerInfo {
        const s = selfOf(ctx);
        return .{
            // A client started elsewhere has another working directory than this server.
            .socket = std.fs.path.resolve(arena, &.{ Io.Dir.cwd().realPathFileAlloc(s.io, ".", arena) catch "/", s.socket_path }) catch oom(),
            .executable = std.process.executablePathAlloc(s.io, arena) catch null,
            .workspace_root = s.server.workspace_root,
            .version = @import("build_options").version,
        };
    }

    fn reconnect(ctx: ?*anyopaque, view_id: ?u64, argv: []const []const u8, path: ?[]const u8) ?[]const u8 {
        const s = selfOf(ctx);
        s.server_mutex.lockUncancelable(s.io);
        defer s.server_mutex.unlock(s.io);
        var o: Outcome = .init(s.gpa);
        defer o.deinit();
        s.server.reconnectView(&o, if (view_id) |v| @fromBackingInt(v) else null, argv, path) catch |err| return switch (err) {
            error.NoView => "no active view",
            error.Unsaved => "the buffer has unsaved changes",
        };
        s.deliver(&o);
        return null;
    }

    fn registerCommand(ctx: ?*anyopaque, plugin_id: []const u8, name: []const u8, detail: []const u8, files: []const plugin_keys.Files) bool {
        const s = selfOf(ctx);
        s.server_mutex.lockUncancelable(s.io);
        defer s.server_mutex.unlock(s.io);
        return s.server.registerPluginCommand(plugin_id, name, detail, files);
    }

    fn setStatus(ctx: ?*anyopaque, view_id: ?u64, text: []const u8) bool {
        const s = selfOf(ctx);
        s.server_mutex.lockUncancelable(s.io);
        defer s.server_mutex.unlock(s.io);
        var o: Outcome = .init(s.gpa);
        defer o.deinit();
        const vid: ?ViewId = if (view_id) |v| @fromBackingInt(v) else null;
        const ok = s.server.setStatusForView(&o, vid, text);
        s.deliver(&o);
        return ok;
    }

    fn postMessage(ctx: ?*anyopaque, level: protocol.query.MessageLevel, source: []const u8, text: []const u8, show: bool) void {
        const s = selfOf(ctx);
        const services = s.services orelse return;
        _ = services.messages.post(level, source, text, show);
    }

    fn setIndicator(ctx: ?*anyopaque, plugin_id: []const u8, id: []const u8, text: ?[]const u8, level: protocol.view.IndicatorLevel, doc_id: ?u64) void {
        const s = selfOf(ctx);
        s.server_mutex.lockUncancelable(s.io);
        defer s.server_mutex.unlock(s.io);
        var o: Outcome = .init(s.gpa);
        defer o.deinit();
        s.server.setPluginIndicator(&o, plugin_id, id, text, level, if (doc_id) |d| @fromBackingInt(d) else null);
        s.deliver(&o);
    }

    fn showPopup(ctx: ?*anyopaque, view_id: ?u64, anchor: ?protocol.view.TextPoint, lines: []const []const u8) bool {
        const s = selfOf(ctx);
        s.server_mutex.lockUncancelable(s.io);
        defer s.server_mutex.unlock(s.io);
        var o: Outcome = .init(s.gpa);
        defer o.deinit();
        const vid: ?ViewId = if (view_id) |v| @fromBackingInt(v) else null;
        const ok = s.server.showPopupForView(&o, vid, anchor, lines);
        s.deliver(&o);
        return ok;
    }

    fn closePopup(ctx: ?*anyopaque, view_id: ?u64) bool {
        const s = selfOf(ctx);
        s.server_mutex.lockUncancelable(s.io);
        defer s.server_mutex.unlock(s.io);
        var o: Outcome = .init(s.gpa);
        defer o.deinit();
        const vid: ?ViewId = if (view_id) |v| @fromBackingInt(v) else null;
        const ok = s.server.closePopupForView(&o, vid);
        s.deliver(&o);
        return ok;
    }

    fn openPicker(ctx: ?*anyopaque, view_id: ?u64, plugin_id: []const u8, callback_id: u64, title: []const u8, items: []const plugin_host.PickerItemInput) bool {
        const s = selfOf(ctx);
        s.server_mutex.lockUncancelable(s.io);
        defer s.server_mutex.unlock(s.io);
        var o: Outcome = .init(s.gpa);
        defer o.deinit();
        const entries = o.arena().alloc(nav.PickerEntry, items.len) catch oom();
        for (entries, items) |*dst, src| {
            dst.* = .{
                .label = src.label,
                .detail = src.detail,
                .loc = .{ .path = "", .line = 0, .col = 0 },
                .item_id = src.id,
            };
        }
        const vid: ?ViewId = if (view_id) |v| @fromBackingInt(v) else null;
        const ok = s.server.openPluginPicker(&o, vid, plugin_id, callback_id, title, entries);
        s.deliver(&o);
        return ok;
    }

    fn setDiagnostics(ctx: ?*anyopaque, source: []const u8, path: []const u8, items: []const sup.Diagnostic) void {
        const s = selfOf(ctx);
        s.server_mutex.lockUncancelable(s.io);
        defer s.server_mutex.unlock(s.io);
        var o: Outcome = .init(s.gpa);
        defer o.deinit();
        const event = s.server.setDiagnostics(&o, source, .{
            .path = path,
            .basis = null,
            .items = items,
        });
        s.deliver(&o);
        SocketServer.deliverEvent(s, event);
    }

    fn lspRequest(ctx: ?*anyopaque, arena: Allocator, path: []const u8, method: []const u8, params: std.json.Value) ?[]const u8 {
        const s = selfOf(ctx);
        const services = s.services orelse return null;
        return switch (services.lspRaw(arena, path, method, params)) {
            .value => |v| std.json.Stringify.valueAlloc(arena, .{ .ok = true, .result = v }, .{}) catch null,
            .err => |e| std.json.Stringify.valueAlloc(arena, .{ .ok = false, .@"error" = e }, .{}) catch null,
        };
    }

    fn getActiveView(ctx: ?*anyopaque, arena: Allocator, view_id: ?u64) ?plugin_host.ActiveViewResult {
        const s = selfOf(ctx);
        s.server_mutex.lockUncancelable(s.io);
        defer s.server_mutex.unlock(s.io);
        const vid: ?ViewId = if (view_id) |v| @fromBackingInt(v) else null;
        const info = s.server.activeViewSnapshot(arena, vid) orelse return null;
        return .{
            .view_id = @backingInt(info.view_id),
            .document_id = @backingInt(info.document_id),
            .path = info.path,
            .language = info.language,
            .line = info.line,
            .column_byte = info.column_byte,
            .dirty = info.dirty,
        };
    }

    fn getBufferText(ctx: ?*anyopaque, arena: Allocator, doc_id: u64, start_line: ?u32, end_line: ?u32) ?[]const u8 {
        const s = selfOf(ctx);
        s.server_mutex.lockUncancelable(s.io);
        defer s.server_mutex.unlock(s.io);
        return s.server.documentText(arena, @fromBackingInt(doc_id), start_line, end_line);
    }

    fn applyEdits(ctx: ?*anyopaque, doc_id: u64, edits: []const lsp_manager.TextEdit) plugin_host.ApplyEditsResult {
        const s = selfOf(ctx);
        s.server_mutex.lockUncancelable(s.io);
        defer s.server_mutex.unlock(s.io);
        var o: Outcome = .init(s.gpa);
        defer o.deinit();
        const applied = s.server.applyTextEdits(&o, @fromBackingInt(doc_id), edits) catch |e| {
            return .{ .err = @errorName(e) };
        };
        s.deliver(&o);
        s.queueSyntaxJobs();
        s.syncDocumentsLocked();
        return .{ .ok = applied };
    }

    fn openFile(ctx: ?*anyopaque, view_id: ?u64, path: []const u8, line: ?u32, col: ?u32) bool {
        const s = selfOf(ctx);
        s.server_mutex.lockUncancelable(s.io);
        defer s.server_mutex.unlock(s.io);
        var o: Outcome = .init(s.gpa);
        defer o.deinit();
        const vid: ?ViewId = if (view_id) |v| @fromBackingInt(v) else null;
        const ok = s.server.openFileForView(&o, vid, path, line, col);
        s.deliver(&o);
        s.queueSyntaxJobs();
        s.syncDocumentsLocked();
        s.forwardWatchChanges();
        return ok;
    }

    fn openVirtualBuffer(ctx: ?*anyopaque, plugin_id: []const u8, view_id: ?u64, title: []const u8, text: []const u8, read_only: bool, split: bool, width_percent: u8, focus: bool, document_id: ?u64) plugin_host.OpenVirtualBufferResult {
        const s = selfOf(ctx);
        s.server_mutex.lockUncancelable(s.io);
        defer s.server_mutex.unlock(s.io);
        var o: Outcome = .init(s.gpa);
        defer o.deinit();
        const vid: ?ViewId = if (view_id) |v| @fromBackingInt(v) else null;
        const did: ?protocol.view.DocumentId = if (document_id) |d| @fromBackingInt(d) else null;
        const res = s.server.openVirtualBufferWith(&o, vid, title, text, .{
            .read_only = read_only,
            .split = split,
            .width_percent = width_percent,
            .focus = focus,
            .document_id = did,
            .owner_plugin = plugin_id,
        });
        return switch (res) {
            .ok => |doc_id| blk: {
                s.deliver(&o);
                s.queueSyntaxJobs();
                break :blk .{ .ok = @backingInt(doc_id) };
            },
            .no_view => .no_view,
            .invalid_document => .invalid_document,
        };
    }

    fn closeVirtualBuffer(ctx: ?*anyopaque, plugin_id: []const u8, doc_id: u64) bool {
        const s = selfOf(ctx);
        s.server_mutex.lockUncancelable(s.io);
        defer s.server_mutex.unlock(s.io);
        var o: Outcome = .init(s.gpa);
        defer o.deinit();
        const ok = s.server.closeVirtualBuffer(&o, @fromBackingInt(doc_id), plugin_id);
        s.deliver(&o);
        return ok;
    }
};

/// Longest a burst of file events can hold back ingesting, however long it keeps going.
const max_watch_batch_delay_ms = 250;

/// Most workspace directories the watcher follows for the index; the OS caps the watches
/// long before this, and `notify` (Rust) fails the same way.
const max_workspace_dirs = 8192;

/// Whether `path` is a directory (touching the filesystem; the caller is off the server
/// lock).
fn isDir(io: Io, path: []const u8) bool {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .directory;
}

const log = std.log.scoped(.server);

/// Frames waiting to be written to one connection.
const Outbox = struct {
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    frames: std.ArrayList(Frame) = .empty,
    closed: bool = false,

    const Frame = struct {
        bytes: []u8,
        /// The writer stops after it (`ShutdownAck`).
        last: bool = false,
    };

    /// Queues `bytes` (owned by the outbox from here); dropped once the outbox is closed.
    fn push(ob: *Outbox, gpa: Allocator, io: Io, frame: Frame) void {
        ob.mutex.lockUncancelable(io);
        defer ob.mutex.unlock(io);
        if (ob.closed) return gpa.free(frame.bytes);
        ob.frames.append(gpa, frame) catch oom();
        ob.cond.signal(io);
    }

    /// The next frame, waiting for one; null once closed and drained.
    fn pop(ob: *Outbox, io: Io) ?Frame {
        ob.mutex.lockUncancelable(io);
        defer ob.mutex.unlock(io);
        while (ob.frames.items.len == 0) {
            if (ob.closed) return null;
            ob.cond.waitUncancelable(io, &ob.mutex);
        }
        return ob.frames.orderedRemove(0);
    }

    fn close(ob: *Outbox, io: Io) void {
        ob.mutex.lockUncancelable(io);
        defer ob.mutex.unlock(io);
        ob.closed = true;
        ob.cond.broadcast(io);
    }

    fn deinit(ob: *Outbox, gpa: Allocator) void {
        for (ob.frames.items) |f| gpa.free(f.bytes);
        ob.frames.deinit(gpa);
    }
};

const Connection = struct {
    id: u64,
    stream: Io.net.Stream,
    outbox: Outbox = .{},
    /// The views this connection attached and has not detached; only its reader thread
    /// touches it.
    views: std.ArrayList(ViewId) = .empty,
    /// The event topics it subscribed to; under `peers_mutex`.
    topics: std.EnumSet(events.Topic) = .empty,
};

/// Reparses waiting for the syntax worker.
const SyntaxQueue = struct {
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    jobs: std.ArrayList(SyntaxJob) = .empty,
    closed: bool = false,
};

pub const BindError = error{ AlreadyListening, BindFailed };

/// A headless workspace server accepting view clients over a Unix domain socket.
pub const SocketServer = struct {
    gpa: Allocator,
    io: Io,
    socket_path: []u8,
    listener: Io.net.Server,
    /// Guards `server`. Taken before `peers_mutex`, which is taken before any outbox's.
    server_mutex: Io.Mutex = .init,
    server: Server,
    peers_mutex: Io.Mutex = .init,
    /// Every open connection, by id.
    connections: std.AutoArrayHashMapUnmanaged(u64, *Connection) = .empty,
    /// The connection each view belongs to.
    by_view: std.AutoHashMapUnmanaged(ViewId, *Connection) = .empty,
    next_connection: u64 = 1,
    syntax: SyntaxQueue = .{},
    shutting_down: std.atomic.Value(bool) = .init(false),
    /// The connection that sent `Shutdown` (0: none): its writer still owes the client the
    /// `ShutdownAck`, so only its reads are cut.
    shutdown_requester: std.atomic.Value(u64) = .init(0),
    /// Commands for the file watcher thread, when one runs.
    watch_inbox: ?watcher.Inbox = null,
    /// The server's `paths_generation` the watcher last heard about; under `server_mutex`.
    paths_seen: u64 = 0,
    /// Answers queries (borrowed); without it they fail.
    services: ?*Services,
    /// The language-server event bridge, when servers run.
    lsp_bridge: ?*LspBridge = null,
    /// Merged LSP server specs (plugin-registered + config) kept alive for `lsp.Manager`.
    merged_lsp_specs: []sup.ServerSpec = &.{},
    /// Owns the `root_markers` arrays built while resolving `lsp_server_refs`; kept for
    /// `lsp.Manager`. Command, args, init_options and settings are borrowed from the plugin
    /// manager and config, which outlive `merged_lsp_specs`.
    lsp_spec_arena: std.heap.ArenaAllocator,
    /// Wasm plugin manager and its host bridge (initialized lazily on first plugin load).
    plugin_bridge: ?*PluginBridge = null,
    plugins: ?*plugin_host.Manager = null,
    /// Query threads still running; `run` waits for them before returning.
    jobs_mutex: Io.Mutex = .init,
    jobs_done: Io.Condition = .init,
    jobs_running: usize = 0,

    /// Binds a socket at `socket_path`, removing a stale socket nothing listens on, and takes
    /// over `server`. `error.AlreadyListening` when another server is listening there (for
    /// the caller to report); other failures are logged. With `services`, the index opens in
    /// the background once `run` starts (when `index_enabled`), and queries are answered.
    pub fn bind(gpa: Allocator, io: Io, socket_path: []const u8, server: Server, services: ?*Services) (BindError || Allocator.Error)!*SocketServer {
        if (std.fs.path.dirname(socket_path)) |parent| if (parent.len > 0) {
            // An existing directory, or a link to one (macOS's `/tmp`), is used as it is:
            // `createDirPath` rejects a link on the way.
            if (Io.Dir.cwd().openDir(io, parent, .{})) |dir| {
                dir.close(io);
            } else |_| Io.Dir.cwd().createDirPath(io, parent) catch |e| {
                log.warn("failed to create socket directory {s}: {t}", .{ parent, e });
                return error.BindFailed;
            };
        };
        const addr = Io.net.UnixAddress.init(socket_path) catch return error.BindFailed;
        if (Io.Dir.cwd().statFile(io, socket_path, .{})) |st| {
            // Connecting to anything but a socket is a usage error to `connect`.
            if (st.kind == .unix_domain_socket) {
                if (addr.connect(io)) |stream| {
                    stream.close(io);
                    return error.AlreadyListening;
                } else |_| {}
            }
            Io.Dir.cwd().deleteFile(io, socket_path) catch {};
        } else |_| {}
        var listener = addr.listen(io, .{}) catch |e| {
            log.warn("failed to bind Unix socket {s}: {t}", .{ socket_path, e });
            return error.BindFailed;
        };
        // The mode of a bound socket follows the umask. The default runtime directory is
        // private already; a `--socket` elsewhere must not become group- or world-open.
        {
            const z = gpa.dupeSentinel(u8, socket_path, 0) catch {
                listener.deinit(io);
                return error.BindFailed;
            };
            defer gpa.free(z);
            if (std.c.chmod(z, 0o600) != 0) {
                log.warn("failed to restrict permissions on the socket {s}", .{socket_path});
                listener.deinit(io);
                return error.BindFailed;
            }
        }
        const s = try gpa.create(SocketServer);
        s.* = .{
            .gpa = gpa,
            .io = io,
            .socket_path = try gpa.dupe(u8, socket_path),
            .listener = listener,
            .server = server,
            .services = services,
            .lsp_spec_arena = .init(gpa),
        };
        if (services) |sv| {
            if (server.config.index_enabled and sv.root != null) sv.index_enabled = true;
            s.server.messages = &sv.messages;
        }
        return s;
    }

    /// Closes the listener, removes the socket file and frees everything, the server
    /// included. Call after `run` returned (or instead of it).
    pub fn destroy(s: *SocketServer) void {
        const gpa = s.gpa;
        // Stop LSP supervisor threads before freeing `merged_lsp_specs`, `plugins`, and
        // `lsp_bridge`, which those threads reference until `services.shutdown()` joins them.
        if (s.services) |sv| sv.shutdown();
        s.listener.deinit(s.io);
        Io.Dir.cwd().deleteFile(s.io, s.socket_path) catch {};
        gpa.free(s.socket_path);
        for (s.syntax.jobs.items) |j| s.server.cancelSyntaxJob(j.document_id, j.job);
        s.syntax.jobs.deinit(gpa);
        // Their readers call into the server (`set_block`).
        if (s.plugins) |pm| pm.endProcesses();
        s.server.deinit();
        if (s.merged_lsp_specs.len > 0) gpa.free(s.merged_lsp_specs);
        s.lsp_spec_arena.deinit();
        if (s.plugins) |pm| {
            pm.deinit();
            gpa.destroy(pm);
        }
        if (s.plugin_bridge) |pb| gpa.destroy(pb);
        if (s.lsp_bridge) |b| gpa.destroy(b);
        s.connections.deinit(gpa);
        s.by_view.deinit(gpa);
        gpa.destroy(s);
    }

    /// Accepts connections until a client sends `Shutdown` or `requestShutdown` is called,
    /// then closes every connection and waits for their threads.
    pub fn run(s: *SocketServer) !void {
        log.info("listening on {s}", .{s.socket_path});
        if (s.services) |sv| sv.messages.setSink(.{ .ctx = s, .func = deliverEvent });
        defer if (s.services) |sv| sv.messages.clearSink();
        s.startIndex();
        s.startLsp();
        // Terminate any in-flight Wasm calls before waiting for background jobs to exit.
        defer s.waitForJobs();
        defer if (s.plugins) |pm| pm.terminateAll();
        const syntax_worker = try std.Thread.spawn(.{}, runSyntaxWorker, .{s});
        const indicator_poller = s.startIndicatorPoller();
        const file_watcher = s.startWatcher();
        var threads: std.ArrayList(std.Thread) = .empty;
        defer threads.deinit(s.gpa);
        while (!s.shutting_down.load(.acquire)) {
            const stream = s.listener.accept(s.io) catch |e| switch (e) {
                error.ConnectionAborted => continue,
                else => {
                    log.err("accept failed: {t}", .{e});
                    break;
                },
            };
            if (s.shutting_down.load(.acquire)) {
                stream.close(s.io);
                break;
            }
            const conn = s.gpa.create(Connection) catch oom();
            s.peers_mutex.lockUncancelable(s.io);
            conn.* = .{ .id = s.next_connection, .stream = stream };
            s.next_connection += 1;
            s.connections.put(s.gpa, conn.id, conn) catch oom();
            s.peers_mutex.unlock(s.io);
            log.info("conn={d} connected", .{conn.id});
            const thread = std.Thread.spawn(.{}, handleConnection, .{ s, conn }) catch |e| {
                log.err("conn={d} cannot start its thread: {t}", .{ conn.id, e });
                s.removeConnection(conn);
                continue;
            };
            threads.append(s.gpa, thread) catch oom();
        }

        s.closeAllStreams();
        // A failed accept (EMFILE, say) leaves the loop without the shutdown flag set. The
        // indicator poller below stops only when it is, so without this `run` never returns.
        if (!s.shutting_down.load(.acquire)) s.requestShutdown();
        for (threads.items) |t| t.join();
        if (indicator_poller) |p| p.join();
        {
            s.syntax.mutex.lockUncancelable(s.io);
            defer s.syntax.mutex.unlock(s.io);
            s.syntax.closed = true;
            s.syntax.cond.broadcast(s.io);
        }
        syntax_worker.join();
        if (file_watcher) |w| {
            s.watch_inbox.?.send(s.gpa, s.io, .stop);
            w.join();
            s.watch_inbox.?.deinit(s.gpa);
            s.watch_inbox = null;
        }
        // Stops the language servers and the index while the server still stands: their
        // threads post messages through it as they wind down.
        if (s.services) |sv| sv.shutdown();
        log.info("shut down", .{});
    }

    /// Stops `run` from another thread (tests, signals).
    pub fn requestShutdown(s: *SocketServer) void {
        if (s.shutting_down.swap(true, .acq_rel)) return;
        if (s.plugins) |pm| pm.terminateAll();
        s.closeAllStreams();
        s.wakeAccept();
    }

    /// Ends every connection, so its threads wind down (a writer blocked on a client that
    /// stopped reading included); the shutdown requester keeps its writes.
    fn closeAllStreams(s: *SocketServer) void {
        const requester = s.shutdown_requester.load(.acquire);
        s.peers_mutex.lockUncancelable(s.io);
        defer s.peers_mutex.unlock(s.io);
        for (s.connections.values()) |c| {
            c.stream.shutdown(s.io, if (c.id == requester) .recv else .both) catch {};
        }
    }

    /// Unblocks `accept` by connecting to ourselves.
    fn wakeAccept(s: *SocketServer) void {
        const addr = Io.net.UnixAddress.init(s.socket_path) catch return;
        if (addr.connect(s.io)) |stream| stream.close(s.io) else |_| {}
    }

    fn removeConnection(s: *SocketServer, conn: *Connection) void {
        s.peers_mutex.lockUncancelable(s.io);
        _ = s.connections.orderedRemove(conn.id);
        s.peers_mutex.unlock(s.io);
        conn.stream.close(s.io);
        conn.outbox.deinit(s.gpa);
        conn.views.deinit(s.gpa);
        s.gpa.destroy(conn);
    }

    fn handleConnection(s: *SocketServer, conn: *Connection) void {
        const writer = std.Thread.spawn(.{}, runWriter, .{ s, conn }) catch |e| {
            log.err("conn={d} cannot start its writer: {t}", .{ conn.id, e });
            return s.removeConnection(conn);
        };
        s.readLoop(conn) catch |e| log.warn("conn={d} ended with error: {t}", .{ conn.id, e });

        log.info("conn={d} closed, releasing {d} view(s)", .{ conn.id, conn.views.items.len });
        {
            s.server_mutex.lockUncancelable(s.io);
            defer s.server_mutex.unlock(s.io);
            s.peers_mutex.lockUncancelable(s.io);
            for (conn.views.items) |v| _ = s.by_view.remove(v);
            s.peers_mutex.unlock(s.io);
            var o: Outcome = .init(s.gpa);
            defer o.deinit();
            for (conn.views.items) |v| _ = s.server.detachView(&o, v);
            s.deliver(&o);
        }
        conn.outbox.close(s.io);
        writer.join();
        s.removeConnection(conn);
    }

    fn readLoop(s: *SocketServer, conn: *Connection) !void {
        var buf: [16 * 1024]u8 = undefined;
        var reader = conn.stream.reader(s.io, &buf);
        while (try codec.readFrame(&reader.interface, s.gpa)) |payload| {
            defer s.gpa.free(payload);
            const msg = serde.parse(ClientMessage, s.gpa, payload) catch |e| {
                // The frame's length was whole, so the stream is still at a frame boundary:
                // a message this server cannot read (a newer protocol's variant, say) is
                // dropped and the connection keeps serving. Closing it here left clients
                // watching a socket that read end-of-stream without having asked for one.
                log.warn("conn={d}: dropping a message it cannot read: {t}", .{ conn.id, e });
                continue;
            };
            defer msg.deinit();
            if (s.process(conn, msg.value)) {
                s.shutdown_requester.store(conn.id, .release);
                s.shutting_down.store(true, .release);
                s.closeAllStreams();
                s.wakeAccept();
                return;
            }
        }
    }

    /// Applies one client message: replies to `conn`, broadcasts to the views' connections
    /// and queues reparses. True when the client asked the server to shut down.
    fn process(s: *SocketServer, conn: *Connection, msg: ClientMessage) bool {
        s.server_mutex.lockUncancelable(s.io);
        defer s.server_mutex.unlock(s.io);
        var o = s.server.handle(msg);
        defer o.deinit();
        {
            s.peers_mutex.lockUncancelable(s.io);
            defer s.peers_mutex.unlock(s.io);
            if (o.attached_view) |v| {
                if (std.mem.indexOfScalar(ViewId, conn.views.items, v) == null) conn.views.append(s.gpa, v) catch oom();
                s.by_view.put(s.gpa, v, conn) catch oom();
            }
            if (o.detached_view) |v| {
                if (std.mem.indexOfScalar(ViewId, conn.views.items, v)) |i| _ = conn.views.orderedRemove(i);
                _ = s.by_view.remove(v);
            }
            for (o.direct_replies.items) |reply| {
                conn.outbox.push(s.gpa, s.io, .{ .bytes = s.encode(reply), .last = reply == .shutdown_ack });
            }
            if (o.subscribe) |topics| {
                conn.topics = .initMany(topics);
            }
            s.deliverLocked(&o);
        }
        s.spawnJobs(conn.id, &o);
        s.queueSyntaxJobs();
        s.syncDocumentsLocked();
        s.forwardWatchChanges();
        return o.should_shutdown;
    }

    /// Ensures the plugin manager is initialized and loads a Wasm plugin before `run`.
    pub fn loadPlugin(
        s: *SocketServer,
        manifest: plugin_host.Manifest,
        wasm_bytes: []const u8,
        config_json: []const u8,
    ) !void {
        const pm = s.ensurePluginManager();
        try pm.loadPlugin(manifest, wasm_bytes, config_json);
        s.server_mutex.lockUncancelable(s.io);
        defer s.server_mutex.unlock(s.io);
        s.server.requestClientEnv(manifest.permissions.client_env);
    }

    fn ensurePluginManager(s: *SocketServer) *plugin_host.Manager {
        if (s.plugins) |pm| return pm;
        const bridge = s.gpa.create(PluginBridge) catch oom();
        bridge.* = .{ .s = s };
        s.plugin_bridge = bridge;
        const pm = s.gpa.create(plugin_host.Manager) catch oom();
        pm.* = plugin_host.Manager.init(s.gpa, s.io, s.server.workspace_root, bridge.callbacks());
        s.plugins = pm;
        s.server.formats = pm;
        return pm;
    }

    /// Runs the jobs of `o`, taking them over.
    fn spawnJobs(s: *SocketServer, conn_id: u64, o: *Outcome) void {
        for (o.jobs.items) |job| s.spawnJob(conn_id, job);
        o.jobs.clearRetainingCapacity();
    }

    /// Runs `job` on a thread of its own, taking it over.
    fn spawnJob(s: *SocketServer, conn_id: u64, job: server_.Job) void {
        if (job == .plugin) {
            if (s.plugins == null) return job.destroy(s.gpa);
            {
                s.jobs_mutex.lockUncancelable(s.io);
                defer s.jobs_mutex.unlock(s.io);
                s.jobs_running += 1;
            }
            const thread = std.Thread.spawn(.{}, runPluginJob, .{ s, job.plugin }) catch |e| {
                log.err("conn={d} cannot start a plugin thread: {t}", .{ conn_id, e });
                job.destroy(s.gpa);
                return s.jobDone();
            };
            thread.detach();
            return;
        }
        const services = s.services orelse {
            switch (job) {
                .query => |q| s.sendTo(conn_id, .{ .query_error = .{ .id = q.id, .message = "no services" } }),
                .lsp => |l| s.sendTo(conn_id, .{ .lsp_response = .{ .id = l.id, .@"error" = "no services" } }),
                .view, .plugin => {},
            }
            return job.destroy(s.gpa);
        };
        {
            s.jobs_mutex.lockUncancelable(s.io);
            defer s.jobs_mutex.unlock(s.io);
            s.jobs_running += 1;
        }
        const thread = std.Thread.spawn(.{}, runJob, .{ s, services, conn_id, job }) catch |e| {
            log.err("conn={d} cannot start a query thread: {t}", .{ conn_id, e });
            switch (job) {
                .query => |q| s.sendTo(conn_id, .{ .query_error = .{ .id = q.id, .message = "the server cannot start a thread for the query" } }),
                .lsp => |l| s.sendTo(conn_id, .{ .lsp_response = .{ .id = l.id, .@"error" = "the server cannot start a thread for the request" } }),
                .view, .plugin => {},
            }
            job.destroy(s.gpa);
            return s.jobDone();
        };
        thread.detach();
    }

    fn runPluginJob(s: *SocketServer, j: *server_.PluginJob) void {
        defer s.jobDone();
        if (j.kind == .surface_open) return s.openSurface(j);
        defer j.destroy(s.gpa);
        const pm = s.plugins orelse return;
        switch (j.kind) {
            .command => |c| pm.dispatchCommand(c.plugin_id, c.name, c.args, @backingInt(c.view_id), @backingInt(c.document_id)),
            .picker_select => |p| pm.dispatchPickerSelect(p.plugin_id, p.callback_id, p.item_id, @backingInt(p.view_id)),
            .image_closed => |c| pm.dispatchImageClosed(c.plugin_id, @backingInt(c.view_id)),
            .virtual_buffer_closed => |c| pm.dispatchVirtualBufferClosed(c.plugin_id, @backingInt(c.document_id)),
            .surface_open => unreachable,
        }
    }

    /// How long a claimed overlay may stay undrawn, counted from asking its plugin.
    const float_attach_timeout_ms = 3000;

    /// Asks a plugin for a window, taking `j` over, and has the view draw the overlay if none
    /// attached in time. The plugin is called on another thread: it may be busy or hang, and
    /// the overlay takes keys meanwhile.
    fn openSurface(s: *SocketServer, j: *server_.PluginJob) void {
        const started = Io.Clock.Timestamp.now(s.io, .awake);
        const view_id = j.kind.surface_open.view_id;
        const token = j.kind.surface_open.token;
        {
            s.jobs_mutex.lockUncancelable(s.io);
            defer s.jobs_mutex.unlock(s.io);
            s.jobs_running += 1;
        }
        const thread = std.Thread.spawn(.{}, askForWindow, .{ s, j }) catch |e| {
            log.err("cannot start a plugin thread: {t}", .{e});
            j.destroy(s.gpa);
            s.jobDone();
            return s.declineSurface(view_id, token);
        };
        thread.detach();
        while (started.untilNow(s.io).raw.toMilliseconds() < float_attach_timeout_ms) {
            if (s.shutting_down.load(.acquire)) return;
            {
                s.server_mutex.lockUncancelable(s.io);
                defer s.server_mutex.unlock(s.io);
                if (!s.server.surfaceWaiting(view_id, token)) return;
            }
            Io.sleep(s.io, .fromMilliseconds(50), .awake) catch break;
        }
        s.declineSurface(view_id, token);
    }

    fn askForWindow(s: *SocketServer, j: *server_.PluginJob) void {
        defer s.jobDone();
        defer j.destroy(s.gpa);
        const so = j.kind.surface_open;
        const pm = s.plugins orelse return s.declineSurface(so.view_id, so.token);
        if (!pm.dispatchSurfaceOpen(so.plugin_id, so.surface, so.title, @backingInt(so.view_id), so.width_percent, so.placement, if (so.document_id) |d| @backingInt(d) else null, so.focus))
            s.declineSurface(so.view_id, so.token);
    }

    fn declineSurface(s: *SocketServer, view_id: ViewId, token: u64) void {
        s.server_mutex.lockUncancelable(s.io);
        defer s.server_mutex.unlock(s.io);
        var o: Outcome = .init(s.gpa);
        defer o.deinit();
        s.server.declineSurface(&o, view_id, token);
        s.deliver(&o);
    }

    fn runJob(s: *SocketServer, services: *Services, conn_id: u64, job: server_.Job) void {
        defer s.jobDone();
        switch (job) {
            .query => |q| {
                defer q.destroy(s.gpa);
                var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
                defer arena_state.deinit();
                const started = Io.Clock.Timestamp.now(s.io, .awake);
                const msg: ServerMessage = switch (services.runQuery(arena_state.allocator(), q.query, &q.ctx)) {
                    .reply => |r| .{ .query_result = .{ .id = q.id, .reply = r } },
                    .err => |e| .{ .query_error = .{ .id = q.id, .message = e } },
                };
                log.debug("conn={d} -> {t} #{d} ({d} ms)", .{ conn_id, msg, q.id, started.untilNow(s.io).raw.toMilliseconds() });
                s.sendTo(conn_id, msg);
            },
            .lsp => |j| {
                defer j.destroy(s.gpa);
                var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
                defer arena_state.deinit();
                const started = Io.Clock.Timestamp.now(s.io, .awake);
                const msg: ServerMessage = switch (services.lspRaw(arena_state.allocator(), j.path, j.method, j.params)) {
                    .value => |v| .{ .lsp_response = .{ .id = j.id, .result = v } },
                    .err => |e| .{ .lsp_response = .{ .id = j.id, .@"error" = e } },
                };
                log.debug("conn={d} -> lsp #{d} {s} ({d} ms)", .{ conn_id, j.id, j.method, started.untilNow(s.io).raw.toMilliseconds() });
                s.sendTo(conn_id, msg);
            },
            .view => |j| {
                defer j.destroy(s.gpa);
                var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
                defer arena_state.deinit();
                const started = Io.Clock.Timestamp.now(s.io, .awake);
                const answer = services.runViewRequest(arena_state.allocator(), &j.request, &j.ctx);
                log.debug("view {d} query #{d} done ({d} ms)", .{ @backingInt(j.view), j.token, started.untilNow(s.io).raw.toMilliseconds() });
                // The answer reaches the view like any other edit: built under the server
                // lock, encoded and queued on the way out.
                s.server_mutex.lockUncancelable(s.io);
                defer s.server_mutex.unlock(s.io);
                var o: Outcome = .init(s.gpa);
                defer o.deinit();
                s.server.finishViewQuery(&o, j.view, j.token, answer);
                s.deliverAnswer(&o, j.view);
                s.queueSyntaxJobs();
                s.syncDocumentsLocked();
            },
            .plugin => unreachable,
        }
    }

    fn jobDone(s: *SocketServer) void {
        s.jobs_mutex.lockUncancelable(s.io);
        defer s.jobs_mutex.unlock(s.io);
        s.jobs_running -= 1;
        if (s.jobs_running == 0) s.jobs_done.broadcast(s.io);
    }

    fn waitForJobs(s: *SocketServer) void {
        s.jobs_mutex.lockUncancelable(s.io);
        defer s.jobs_mutex.unlock(s.io);
        while (s.jobs_running > 0) s.jobs_done.waitUncancelable(s.io, &s.jobs_mutex);
    }

    /// Queues `msg` for connection `id`, unless it has gone away.
    fn sendTo(s: *SocketServer, id: u64, msg: ServerMessage) void {
        const bytes = s.encode(msg);
        s.peers_mutex.lockUncancelable(s.io);
        defer s.peers_mutex.unlock(s.io);
        const conn = s.connections.get(id) orelse return s.gpa.free(bytes);
        conn.outbox.push(s.gpa, s.io, .{ .bytes = bytes });
    }

    /// Sends `event` to every connection subscribed to its topic (the message log's sink).
    fn deliverEvent(ctx: *anyopaque, event: events.Event) void {
        const s: *SocketServer = @ptrCast(@alignCast(ctx));
        const topic: events.Topic = switch (event) {
            .message => .messages,
            .diagnostics => .diagnostics,
            .capture => .capture,
        };
        s.peers_mutex.lockUncancelable(s.io);
        defer s.peers_mutex.unlock(s.io);
        var bytes: ?[]u8 = null;
        defer if (bytes) |b| s.gpa.free(b);
        for (s.connections.values()) |c| {
            if (!c.topics.contains(topic)) continue;
            if (bytes == null) bytes = s.encode(.{ .event = event });
            c.outbox.push(s.gpa, s.io, .{ .bytes = s.gpa.dupe(u8, bytes.?) catch oom() });
        }
    }

    /// Opens the index on its own thread when `index_enabled`: the previous run's index
    /// answers queries as soon as it is open, and the first frame never waits for it.
    fn startIndex(s: *SocketServer) void {
        const services = s.services orelse return;
        if (!services.index_enabled) return;
        const cache_base = services.cache_base orelse {
            log.warn("no cache directory for the index; running without one", .{});
            return;
        };
        const config = s.server.config;
        const settings: services_.IndexSettings = .{
            .exclude = config.index_exclude,
            .threads = config.index_threads,
            .cache_base = cache_base,
            .global_gitignore = services.global_gitignore,
        };
        {
            s.jobs_mutex.lockUncancelable(s.io);
            defer s.jobs_mutex.unlock(s.io);
            s.jobs_running += 1;
        }
        const thread = std.Thread.spawn(.{}, openIndex, .{ s, services, settings }) catch |e| {
            log.err("cannot start the index: {t}", .{e});
            services.giveUpIndex();
            return s.jobDone();
        };
        thread.detach();
    }

    fn openIndex(s: *SocketServer, services: *Services, settings: services_.IndexSettings) void {
        defer s.jobDone();
        services.startIndex(settings);
    }

    /// Starts the configured and plugin-registered language servers (none of them runs
    /// before a document of its language opens) and turns on change tracking for them.
    fn startLsp(s: *SocketServer) void {
        const services = s.services orelse return;
        const root = services.root orelse return;
        const config = s.server.config;

        // Merge plugin-registered specs first, then config specs, then language-to-tool
        // references (`lsp.Manager` lets the last entry for a language win, so user
        // `init.lua` overrides plugins).
        var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        var merged: std.ArrayList(sup.ServerSpec) = .empty;
        var tool_views: []plugin_host.LspToolView = &.{};
        if (s.plugins) |pm| {
            const plugin_specs = pm.collectLspSpecs(a);
            merged.appendSlice(s.gpa, plugin_specs) catch oom();
            tool_views = pm.collectLspTools(a);
        }
        merged.appendSlice(s.gpa, config.lsp_specs) catch oom();
        _ = s.lsp_spec_arena.reset(.retain_capacity);
        appendReferencedToolSpecs(&merged, s.gpa, s.lsp_spec_arena.allocator(), config.lsp_server_refs, config.lsp_tools, tool_views);
        if (merged.items.len == 0) {
            merged.deinit(s.gpa);
            return;
        }
        if (s.merged_lsp_specs.len > 0) s.gpa.free(s.merged_lsp_specs);
        s.merged_lsp_specs = merged.toOwnedSlice(s.gpa) catch oom();

        const bridge = s.gpa.create(LspBridge) catch oom();
        bridge.* = .{ .s = s };
        s.lsp_bridge = bridge;
        const manager = lsp_manager.Manager.create(s.gpa, s.io, .{
            .root = root,
            .timeout_ms = config.lsp_timeout_ms,
            .max_restarts = config.lsp_max_restarts,
            .servers = s.merged_lsp_specs,
            .language_of = s.server.lang_registry.asLanguageOf(),
        }, bridge.events());
        services.setLsp(manager);
        s.server_mutex.lockUncancelable(s.io);
        defer s.server_mutex.unlock(s.io);
        s.server.setLspTracking(true);
        s.syncLspLocked();
    }

    /// Hands the documents' changes to the language servers and to the plugins watching
    /// them. Hold `server_mutex`.
    fn syncDocumentsLocked(s: *SocketServer) void {
        s.syncLspLocked();
        const pm = s.plugins orelse return;
        var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena_state.deinit();
        const changes = s.server.takeDocumentEvents(arena_state.allocator());
        if (changes.len > 0) pm.queueDocumentEvents(changes);
    }

    /// Hands the documents' changes to the language servers. Hold `server_mutex`: the events
    /// are taken from under it, and only queued by the manager.
    fn syncLspLocked(s: *SocketServer) void {
        const services = s.services orelse return;
        const manager = services.lspManager() orelse return;
        const syncs = s.server.takeLspSync();
        defer s.server.gpa.free(syncs);
        manager.sync(syncs);
    }

    /// Keeps the statusline indicators (index progress, language servers) current: every
    /// 250 ms while something is busy, every 2 s otherwise. It takes the server lock only
    /// when an indicator changed, and does nothing with the index and LSP off.
    fn startIndicatorPoller(s: *SocketServer) ?std.Thread {
        const thread = std.Thread.spawn(.{}, pollIndicators, .{s}) catch |e| {
            log.err("cannot start the indicator poller: {t}", .{e});
            return null;
        };
        return thread;
    }

    fn pollIndicators(s: *SocketServer) void {
        const services = s.services orelse return;
        if (!services.index_enabled) return;
        var last: []const protocol.view.StatusIndicator = &.{};
        var last_texts: std.ArrayList([]const u8) = .empty;
        defer {
            for (last_texts.items) |str| s.gpa.free(str);
            last_texts.deinit(s.gpa);
            if (last.len > 0) s.gpa.free(@constCast(last));
        }
        // The 250 ms sleep doubles as the shutdown check; while nothing is busy the update
        // itself runs only every 2 s, but the transition out of busy is seen at once.
        var tick: usize = 0;
        var was_busy = false;
        while (!s.shutting_down.load(.acquire)) {
            tick += 1;
            var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
            defer arena_state.deinit();
            const list = services.indicators(arena_state.allocator());
            var busy = false;
            for (list) |i| if (i.level == .busy) {
                busy = true;
                break;
            };
            if (!busy and !was_busy and tick % 8 != 1) {
                Io.sleep(s.io, .fromMilliseconds(250), .awake) catch break;
                continue;
            }
            var same = list.len == last.len;
            if (same) for (list, last) |n, old| {
                if (n.level != old.level or !std.mem.eql(u8, n.text, old.text)) {
                    same = false;
                    break;
                }
            };
            if (!same) {
                for (last_texts.items) |str| s.gpa.free(str);
                last_texts.clearRetainingCapacity();
                if (last.len > 0) s.gpa.free(@constCast(last));
                const owned = s.gpa.alloc(protocol.view.StatusIndicator, list.len) catch oom();
                for (owned, list) |*dst, src| {
                    dst.* = .{ .text = s.gpa.dupe(u8, src.text) catch oom(), .level = src.level };
                    last_texts.append(s.gpa, dst.text) catch oom();
                }
                last = owned;
                s.server_mutex.lockUncancelable(s.io);
                var o: Outcome = .init(s.gpa);
                defer o.deinit();
                s.server.setIndicators(&o, list);
                s.deliver(&o);
                s.server_mutex.unlock(s.io);
            }
            was_busy = busy;
            Io.sleep(s.io, .fromMilliseconds(250), .awake) catch break;
        }
    }

    /// Queues `o`'s broadcasts and global messages. Hold `server_mutex` and `peers_mutex`.
    fn deliverLocked(s: *SocketServer, o: *const Outcome) void {
        for (o.global_broadcasts.items) |msg| {
            const bytes = s.encode(msg);
            defer s.gpa.free(bytes);
            for (s.connections.values()) |c| c.outbox.push(s.gpa, s.io, .{ .bytes = s.gpa.dupe(u8, bytes) catch oom() });
        }
        for (o.broadcasts.items) |b| {
            const c = s.by_view.get(b.view_id) orelse continue;
            c.outbox.push(s.gpa, s.io, .{ .bytes = s.encode(b.msg) });
        }
    }

    /// Delivers what a view's answer produced: its direct replies (a save that waited for
    /// formatting: `saved`, `view_detached`) go to the view's connection. Hold
    /// `server_mutex`.
    fn deliverAnswer(s: *SocketServer, o: *Outcome, view: ViewId) void {
        s.spawnJobs(0, o);
        s.peers_mutex.lockUncancelable(s.io);
        defer s.peers_mutex.unlock(s.io);
        if (s.by_view.get(view)) |conn| {
            for (o.direct_replies.items) |reply| conn.outbox.push(s.gpa, s.io, .{ .bytes = s.encode(reply) });
            if (o.detached_view) |v| {
                if (std.mem.indexOfScalar(ViewId, conn.views.items, v)) |i| _ = conn.views.orderedRemove(i);
                _ = s.by_view.remove(v);
            }
        }
        s.deliverLocked(o);
    }

    /// `deliverLocked`, taking `peers_mutex`, and starts the plugin calls `o` holds. Hold
    /// `server_mutex`.
    fn deliver(s: *SocketServer, o: *Outcome) void {
        s.spawnJobs(0, o);
        if (o.broadcasts.items.len == 0 and o.global_broadcasts.items.len == 0) return;
        s.peers_mutex.lockUncancelable(s.io);
        defer s.peers_mutex.unlock(s.io);
        s.deliverLocked(o);
    }

    /// One frame holding `msg`. A message over the frame limit is replaced by a small error
    /// naming it: a zero-length frame would make the client fail to parse and reconnect into
    /// the same oversized message.
    fn encode(s: *SocketServer, msg: ServerMessage) []u8 {
        return s.encodeOne(msg) catch |e| switch (e) {
            error.FrameTooLarge => {
                log.err("a message over {d} bytes; sending an error instead", .{codec.max_frame_bytes});
                return s.encodeOne(oversizeError(msg)) catch oom();
            },
            error.WriteFailed, error.TruncatedFrame => oom(),
        };
    }

    fn encodeOne(s: *SocketServer, msg: ServerMessage) (Io.Writer.Error || codec.FrameError)![]u8 {
        var out: Io.Writer.Allocating = .init(s.gpa);
        defer out.deinit();
        var enc: codec.Encoder = .init(s.gpa);
        defer enc.deinit();
        try enc.writeFrame(&out.writer, msg);
        return out.toOwnedSlice() catch oom();
    }

    fn oversizeError(msg: ServerMessage) ServerMessage {
        return switch (msg) {
            .view_update => |d| .{ .@"error" = .{ .view_id = d.view_id, .message = "the view is too large to send" } },
            .query_result => |r| .{ .query_error = .{ .id = r.id, .message = "the answer is too large to send" } },
            .lsp_response => |r| .{ .lsp_response = .{ .id = r.id, .@"error" = "the answer is too large to send" } },
            else => .{ .@"error" = .{ .view_id = null, .message = "the message is too large to send" } },
        };
    }

    /// Hands the server's stale syntax trees to the syntax worker. Hold `server_mutex`.
    fn queueSyntaxJobs(s: *SocketServer) void {
        s.syntax.mutex.lockUncancelable(s.io);
        defer s.syntax.mutex.unlock(s.io);
        if (s.syntax.closed) return;
        const before = s.syntax.jobs.items.len;
        s.server.takeSyntaxJobs(&s.syntax.jobs);
        if (s.syntax.jobs.items.len != before) s.syntax.cond.signal(s.io);
    }

    /// Passes the directories to start or stop watching on to the watcher (dropping them
    /// when none runs), and asks it to look at the open files again when they changed. Hold
    /// `server_mutex`.
    fn forwardWatchChanges(s: *SocketServer) void {
        const changes = s.server.takeWatchChanges();
        defer s.gpa.free(changes);
        const inbox = if (s.watch_inbox) |*ib| ib else {
            for (changes) |c| s.gpa.free(c.path());
            return;
        };
        for (changes) |c| inbox.send(s.gpa, s.io, switch (c) {
            .watch => |p| .{ .watch = p },
            .unwatch => |p| .{ .unwatch = p },
        });
        if (s.server.paths_generation != s.paths_seen) {
            s.paths_seen = s.server.paths_generation;
            inbox.send(s.gpa, s.io, .rescan);
        }
    }

    fn noWatcher(s: *SocketServer) ?std.Thread {
        s.forwardWatchChanges();
        return null;
    }

    /// Starts the file watcher if `external.watch` is on or the index follows the workspace,
    /// and hands it the directories of the documents already open.
    fn startWatcher(s: *SocketServer) ?std.Thread {
        s.server_mutex.lockUncancelable(s.io);
        defer s.server_mutex.unlock(s.io);
        const for_index = s.server.config.index_enabled and s.services != null and s.services.?.root != null;
        if (!s.server.config.watch and !for_index) return s.noWatcher();
        var backend = watcher.Backend.init() catch |e| {
            log.warn("file watcher unavailable, outside writes will not be merged: {t}", .{e});
            return s.noWatcher();
        };
        s.watch_inbox = watcher.Inbox.init() catch |e| {
            log.warn("file watcher unavailable, outside writes will not be merged: {t}", .{e});
            backend.deinit(s.gpa);
            return s.noWatcher();
        };
        const thread = std.Thread.spawn(.{}, runWatcher, .{ s, backend, s.server.config.debounce_ms, s.server.config.watch }) catch |e| {
            log.warn("file watcher unavailable, outside writes will not be merged: {t}", .{e});
            backend.deinit(s.gpa);
            s.watch_inbox.?.deinit(s.gpa);
            s.watch_inbox = null;
            return s.noWatcher();
        };
        s.forwardWatchChanges();
        return thread;
    }

    /// Watches the directories of open files and merges what other programs write into them.
    ///
    /// File events are batched until `debounce_ms` passes without a new one (but no longer
    /// than `max_watch_batch_delay_ms`), since an editor or an agent often writes a file in
    /// several steps. Each changed file is read off the server lock, then merged under it
    /// and its diffs delivered like any other edit.
    fn runWatcher(s: *SocketServer, backend_in: watcher.Backend, debounce_ms: u16, merge_open_files: bool) void {
        const gpa = s.gpa;
        var w: Watching = .{
            .s = s,
            .backend = backend_in,
            .merge_open_files = merge_open_files,
        };
        defer w.deinit();
        // The index follows the workspace only when it was enabled (and has a root).
        if (s.services) |sv| {
            if (sv.index_enabled) {
                w.workspace = sv.root;
                if (sv.root) |root| {
                    w.rules = scan.IgnoreRules.init(gpa, s.io, root, s.server.config.index_exclude, sv.global_gitignore) catch |e| blk: {
                        log.warn("cannot load workspace ignore rules for watching: {t}; only hidden directories are skipped", .{e});
                        break :blk null;
                    };
                }
            }
        }
        if (w.workspace) |root| w.followDirTree(root);
        const inbox = &s.watch_inbox.?;
        var changes: std.ArrayList(watcher.Change) = .empty;
        defer changes.deinit(gpa);
        while (true) {
            var timeout: i32 = -1;
            if (w.pending.count() > 0) {
                const budget = max_watch_batch_delay_ms - w.batch_started.untilNow(s.io, .awake).toMilliseconds();
                // A steady stream of events must not hold the batch forever.
                if (budget <= 0) {
                    w.flush();
                    continue;
                }
                timeout = @intCast(@min(debounce_ms, budget));
            }
            var fds = [_]std.posix.pollfd{
                .{ .fd = inbox.pipe[0], .events = std.posix.POLL.IN, .revents = 0 },
                .{ .fd = w.backend.fd(), .events = std.posix.POLL.IN, .revents = 0 },
            };
            const ready = std.posix.poll(&fds, timeout) catch continue;
            if (ready == 0) {
                w.flush();
                continue;
            }
            if (fds[0].revents != 0) {
                const commands = inbox.take(gpa, s.io);
                defer gpa.free(commands);
                for (commands, 0..) |cmd, i| switch (cmd) {
                    .stop => {
                        for (commands[i + 1 ..]) |rest| watcher.freeCommand(gpa, rest);
                        return;
                    },
                    .watch => |dir| w.watch(dir),
                    .unwatch => |dir| w.unwatch(dir),
                    .rescan => for (w.dirs.items) |dir| w.refresh(dir, false),
                };
            }
            if (fds[1].revents != 0) {
                w.backend.drain(gpa, &changes);
                for (changes.items) |ch| {
                    if (ch.whole_dir) {
                        w.refresh(ch.path, true);
                        // kqueue reports a new entry as "this directory changed", not by
                        // name: look for subdirectories the workspace does not follow yet.
                        w.followNewSubdirs(ch.path);
                        gpa.free(ch.path);
                    } else {
                        w.followWorkspaceDir(ch.path);
                        w.addPending(ch.path);
                    }
                }
                changes.clearRetainingCapacity();
            }
        }
    }

    fn runWriter(s: *SocketServer, conn: *Connection) void {
        var buf: [16 * 1024]u8 = undefined;
        var writer = conn.stream.writer(s.io, &buf);
        while (conn.outbox.pop(s.io)) |frame| {
            defer s.gpa.free(frame.bytes);
            writer.interface.writeAll(frame.bytes) catch break;
            // Flush once the queue is drained, batching what piled up meanwhile.
            if (frame.last or s.outboxEmpty(conn)) writer.interface.flush() catch break;
            if (frame.last) break;
        }
    }

    fn outboxEmpty(s: *SocketServer, conn: *Connection) bool {
        conn.outbox.mutex.lockUncancelable(s.io);
        defer conn.outbox.mutex.unlock(s.io);
        return conn.outbox.frames.items.len == 0;
    }

    /// Parses stale documents one job at a time, off the server lock, and pushes the
    /// refreshed highlights to every view showing the document.
    fn runSyntaxWorker(s: *SocketServer) void {
        var pending: std.ArrayList(SyntaxJob) = .empty;
        defer pending.deinit(s.gpa);
        while (true) {
            {
                s.syntax.mutex.lockUncancelable(s.io);
                defer s.syntax.mutex.unlock(s.io);
                while (s.syntax.jobs.items.len == 0 and !s.syntax.closed) s.syntax.cond.waitUncancelable(s.io, &s.syntax.mutex);
                if (s.syntax.closed) return;
                pending.appendSlice(s.gpa, s.syntax.jobs.items) catch oom();
                s.syntax.jobs.clearRetainingCapacity();
            }
            while (pending.pop()) |j| {
                const parsed = j.job.run(s.gpa);
                s.server_mutex.lockUncancelable(s.io);
                defer s.server_mutex.unlock(s.io);
                var o: Outcome = .init(s.gpa);
                defer o.deinit();
                s.server.finishSyntaxJob(&o, j.document_id, parsed);
                s.deliver(&o);
                // Edits that landed while parsing leave the tree stale again.
                s.server.takeSyntaxJobs(&pending);
            }
        }
    }
};

/// The file watcher thread's state.
const Watching = struct {
    s: *SocketServer,
    backend: watcher.Backend,
    /// The directories followed (owned).
    dirs: std.ArrayList([]u8) = .empty,
    /// Paths that may have changed since the last flush (owned keys).
    pending: std.StringArrayHashMapUnmanaged(void) = .empty,
    /// The workspace root the index is told about (`Services.root`), when the index follows
    /// it.
    workspace: ?[]const u8 = null,
    /// The workspace directories already watched (owned keys).
    watched_ws: std.StringHashMapUnmanaged(void) = .empty,
    /// Merge outside writes into open documents (`external.watch`); the workspace watch
    /// alone still tells the index.
    merge_open_files: bool = true,
    /// The index's ignore rules, so watching skips build/cache directories instead of
    /// following every directory under the workspace.
    rules: ?scan.IgnoreRules = null,
    batch_started: Io.Timestamp = undefined,

    fn deinit(w: *Watching) void {
        const gpa = w.s.gpa;
        if (w.rules) |*r| r.deinit();
        for (w.dirs.items) |d| gpa.free(d);
        w.dirs.deinit(gpa);
        for (w.pending.keys()) |p| gpa.free(p);
        w.pending.deinit(gpa);
        var ws = w.watched_ws.keyIterator();
        while (ws.next()) |k| gpa.free(k.*);
        w.watched_ws.deinit(gpa);
        w.backend.deinit(gpa);
    }

    /// Follows the directories under `start` that the index does not ignore, for the
    /// index; hidden/ignored directories and `.git` are skipped.
    fn followDirTree(w: *Watching, start: []const u8) void {
        const gpa = w.s.gpa;
        if (hasGitComponent(start)) return;
        var stack: std.ArrayList([]u8) = .empty;
        defer {
            for (stack.items) |p| gpa.free(p);
            stack.deinit(gpa);
        }
        stack.append(gpa, gpa.dupe(u8, start) catch oom()) catch oom();
        while (stack.pop()) |dir| {
            defer gpa.free(dir);
            if (w.watched_ws.count() >= max_workspace_dirs) return;
            w.watchWorkspaceDir(dir);
            var d = Io.Dir.openDirAbsolute(w.s.io, dir, .{ .iterate = true }) catch continue;
            defer d.close(w.s.io);
            var it = d.iterate();
            while (it.next(w.s.io) catch null) |entry| {
                if (entry.kind != .directory) continue;
                if (w.watched_ws.count() >= max_workspace_dirs) return;
                const full = std.fs.path.join(gpa, &.{ dir, entry.name }) catch oom();
                const ignored = if (w.rules) |*rules| rules.isIgnored(full, true) else entry.name[0] == '.';
                if (ignored or w.watched_ws.contains(full)) {
                    gpa.free(full);
                    continue;
                }
                stack.append(gpa, full) catch oom();
            }
        }
    }

    fn hasGitComponent(path: []const u8) bool {
        var it = std.mem.splitScalar(u8, path, '/');
        while (it.next()) |c| if (std.mem.eql(u8, c, ".git")) return true;
        return false;
    }

    /// Watches one more directory of the workspace (the backend ignores repeats).
    fn watchWorkspaceDir(w: *Watching, dir: []const u8) void {
        const gpa = w.s.gpa;
        const entry = w.watched_ws.getOrPut(gpa, dir) catch oom();
        if (entry.found_existing) return;
        const owned = gpa.dupe(u8, dir) catch oom();
        entry.key_ptr.* = owned;
        w.backend.addDir(gpa, dir) catch |e| {
            log.warn("cannot watch {s} for the index: {t}", .{ dir, e });
            _ = w.watched_ws.remove(owned);
            gpa.free(owned);
            return;
        };
        log.debug("watch {s} for the index", .{dir});
    }

    /// When `path` is a directory under the workspace that is not followed yet (a new
    /// subdirectory), starts following it, and queues the files already in it.
    fn followWorkspaceDir(w: *Watching, path: []const u8) void {
        const root = w.workspace orelse return;
        if (w.watched_ws.contains(path)) return;
        if (!std.mem.startsWith(u8, path, root)) return;
        if (path.len > root.len and path[root.len] != '/') return;
        if (w.rules) |*rules| if (rules.isIgnored(path, true)) return;
        if (!isDir(w.s.io, path)) return;
        w.followDirTree(path);
        w.queueTreeFiles(path);
    }

    /// Follows any subdirectory of `dir` that the workspace does not know yet, and queues
    /// the files in it: they changed while nothing had opened a watch on them yet.
    fn followNewSubdirs(w: *Watching, dir: []const u8) void {
        if (w.workspace == null) return;
        if (!w.watched_ws.contains(dir)) return;
        const gpa = w.s.gpa;
        var d = Io.Dir.openDirAbsolute(w.s.io, dir, .{ .iterate = true }) catch return;
        defer d.close(w.s.io);
        var it = d.iterate();
        while (it.next(w.s.io) catch null) |entry| {
            if (entry.kind != .directory) continue;
            const full = std.fs.path.join(gpa, &.{ dir, entry.name }) catch oom();
            defer gpa.free(full);
            if (w.watched_ws.contains(full)) continue;
            if (hasGitComponent(full)) continue;
            if (w.rules) |*rules| if (rules.isIgnored(full, true)) continue;
            w.followDirTree(full);
            // The files are there already; the watch on the directory is too late for them.
            w.queueTreeFiles(full);
        }
    }

    /// Queues every file under `dir` (owned paths, as `addPending` takes).
    fn queueTreeFiles(w: *Watching, dir: []const u8) void {
        const gpa = w.s.gpa;
        var d = Io.Dir.openDirAbsolute(w.s.io, dir, .{ .iterate = true }) catch return;
        defer d.close(w.s.io);
        var it = d.walk(gpa) catch return;
        defer it.deinit();
        while (it.next(w.s.io) catch null) |entry| {
            if (entry.kind != .file) continue;
            const full = std.fs.path.join(gpa, &.{ dir, entry.path }) catch oom();
            if (w.rules) |*rules| if (rules.isIgnored(full, false)) {
                gpa.free(full);
                continue;
            };
            w.addPending(full);
        }
    }

    /// Takes `path` over.
    fn addPending(w: *Watching, path: []u8) void {
        const gpa = w.s.gpa;
        if (w.pending.count() == 0) w.batch_started = .now(w.s.io, .awake);
        const entry = w.pending.getOrPut(gpa, path) catch oom();
        if (entry.found_existing) gpa.free(path);
    }

    /// Takes `dir` over.
    fn watch(w: *Watching, dir: []u8) void {
        const gpa = w.s.gpa;
        log.debug("watch {s}", .{dir});
        w.backend.addDir(gpa, dir) catch |e| {
            log.warn("cannot watch {s}: {t}", .{ dir, e });
            return gpa.free(dir);
        };
        w.dirs.append(gpa, dir) catch oom();
        // A write between opening a file and this watch taking effect raised no event, so
        // look at the directory's open files once more now.
        w.refresh(dir, true);
    }

    fn unwatch(w: *Watching, dir: []u8) void {
        const gpa = w.s.gpa;
        defer gpa.free(dir);
        // The index may follow the same directory; only the open files stop being followed.
        if (w.watched_ws.contains(dir)) w.backend.removeFiles(gpa, dir) else w.backend.removeDir(gpa, dir);
        for (w.dirs.items, 0..) |d, i| if (std.mem.eql(u8, d, dir)) {
            gpa.free(w.dirs.orderedRemove(i));
            break;
        };
    }

    /// Follows the open files of `dir` as they are now, and with `changed`, queues them.
    fn refresh(w: *Watching, dir: []const u8, changed: bool) void {
        const s = w.s;
        const gpa = s.gpa;
        const files = blk: {
            s.server_mutex.lockUncancelable(s.io);
            defer s.server_mutex.unlock(s.io);
            const borrowed = s.server.documentPathsIn(gpa, dir);
            defer gpa.free(borrowed);
            const owned = gpa.alloc([]u8, borrowed.len) catch oom();
            for (borrowed, owned) |b, *o| o.* = gpa.dupe(u8, b) catch oom();
            break :blk owned;
        };
        defer gpa.free(files);
        w.backend.setFiles(gpa, dir, files);
        for (files) |f| if (changed) w.addPending(f) else gpa.free(f);
    }

    /// Merges the current content of each pending path that belongs to an open document, and
    /// tells the index of every changed path under the workspace (`.git` excepted).
    fn flush(w: *Watching) void {
        const s = w.s;
        const gpa = s.gpa;
        if (w.workspace != null) {
            var changed: std.ArrayList([]const u8) = .empty;
            defer changed.deinit(gpa);
            for (w.pending.keys()) |path| {
                if (hasGitComponent(path)) continue;
                changed.append(gpa, path) catch oom();
            }
            if (changed.items.len > 0) {
                if (s.services) |sv| sv.notifyPaths(changed.items);
                log.debug("watch -> the index hears of {d} path(s)", .{changed.items.len});
            }
        }
        defer {
            for (w.pending.keys()) |p| gpa.free(p);
            w.pending.clearRetainingCapacity();
        }
        if (!w.merge_open_files) return;
        for (w.pending.keys()) |path| {
            // Canonicalizing and reading touch the filesystem, so they happen off the lock;
            // they use only the server's allocator and I/O.
            const key = s.server.canonicalizeOrNormalize(path);
            defer gpa.free(key);
            const target = blk: {
                s.server_mutex.lockUncancelable(s.io);
                defer s.server_mutex.unlock(s.io);
                break :blk s.server.diskWatchTargetOfKey(key);
            } orelse continue;
            // Gone or unreadable: keep the buffer as it is.
            const text = s.server.readDiskText(key) orelse continue;
            defer gpa.free(text);
            s.server_mutex.lockUncancelable(s.io);
            defer s.server_mutex.unlock(s.io);
            var o: Outcome = .init(gpa);
            defer o.deinit();
            s.server.ingestDiskChange(&o, target, text);
            if (o.broadcasts.items.len == 0) continue;
            log.debug("watch -> merged {s}", .{key});
            s.deliver(&o);
            s.queueSyntaxJobs();
            s.syncDocumentsLocked();
        }
    }
};

/// Resolves `lsp.servers.<language> = "<tool>"` references against plugin-registered
/// tools, applies `lsp.tools.<id>` overrides, and appends one spec per known tool.
/// Unknown tool names are logged and skipped; markers without `.git` get it appended.
fn appendReferencedToolSpecs(
    out: *std.ArrayList(sup.ServerSpec),
    gpa: Allocator,
    arena: Allocator,
    refs: []const config_mod.LspServerRef,
    overrides: []const config_mod.LspTool,
    tools: []const plugin_host.LspToolView,
) void {
    for (refs) |ref| {
        const tool: plugin_host.LspToolView = blk: {
            var i = tools.len;
            while (i > 0) {
                i -= 1;
                if (std.mem.eql(u8, tools[i].id, ref.tool)) break :blk tools[i];
            }
            log.warn("lsp: language '{s}' selects unknown tool '{s}'; install its plugin or configure lsp.servers.{s} directly", .{ ref.language, ref.tool, ref.language });
            continue;
        };
        const override: ?config_mod.LspTool = for (overrides) |t| {
            if (std.mem.eql(u8, t.id, ref.tool)) break t;
        } else null;
        const command = if (override) |ov| (ov.command orelse tool.command) else tool.command;
        var args: []const []const u8 = tool.args;
        if (override) |ov| if (ov.args) |a| {
            args = a;
        };
        var init_options = tool.init_options;
        var settings = tool.settings;
        if (override) |ov| {
            if (ov.init_options) |v| init_options = v;
            if (ov.settings) |v| settings = v;
        }
        const base_markers = if (override) |ov|
            (ov.root_markers orelse tool.root_markers)
        else
            tool.root_markers;
        const markers = sup.withGitRootMarker(arena, base_markers);
        out.append(gpa, .{
            .language = ref.language,
            .command = command,
            .args = args,
            .root_markers = markers,
            .init_options = init_options,
            .settings = settings,
        }) catch oom();
    }
}

fn oom() noreturn {
    @panic("out of memory");
}

test "lsp tool references apply overrides and skip unknown tools" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var out: std.ArrayList(sup.ServerSpec) = .empty;
    defer out.deinit(testing.allocator);

    const tools = [_]plugin_host.LspToolView{
        .{
            .id = "clangd",
            .command = "clangd",
            .args = &.{"--plugin-default"},
            .root_markers = &.{ "compile_commands.json", ".git" },
            .init_options = null,
            .settings = null,
        },
        .{
            .id = "cleared",
            .command = "other-lsp",
            .args = &.{"--remove-me"},
            .root_markers = &.{},
            .init_options = null,
            .settings = null,
        },
    };
    const refs = [_]config_mod.LspServerRef{
        .{ .language = "cpp", .tool = "clangd" },
        .{ .language = "missing", .tool = "absent" },
        .{ .language = "zig", .tool = "cleared" },
    };
    const overrides = [_]config_mod.LspTool{
        .{
            .id = "clangd",
            .command = "/opt/clangd/bin/clangd",
            .args = &.{"--background-index"},
            .root_markers = &.{ "CMakeLists.txt", "compile_flags.txt" },
            .init_options = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"a\":1}", .{}),
            .settings = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"b\":true}", .{}),
        },
        .{ .id = "cleared", .args = &.{} },
    };
    appendReferencedToolSpecs(&out, testing.allocator, a, &refs, &overrides, &tools);
    try testing.expectEqual(@as(usize, 2), out.items.len);

    const cpp = out.items[0];
    try testing.expectEqualStrings("cpp", cpp.language);
    try testing.expectEqualStrings("/opt/clangd/bin/clangd", cpp.command);
    try testing.expectEqual(@as(usize, 1), cpp.args.len);
    try testing.expectEqualStrings("--background-index", cpp.args[0]);
    try testing.expectEqual(@as(usize, 3), cpp.root_markers.len);
    try testing.expectEqualStrings("CMakeLists.txt", cpp.root_markers[0]);
    try testing.expectEqualStrings("compile_flags.txt", cpp.root_markers[1]);
    try testing.expectEqualStrings(".git", cpp.root_markers[2]);
    try testing.expectEqual(@as(i64, 1), cpp.init_options.?.object.get("a").?.integer);
    try testing.expectEqual(true, cpp.settings.?.object.get("b").?.bool);

    const zig = out.items[1];
    try testing.expectEqualStrings("zig", zig.language);
    try testing.expectEqualStrings("other-lsp", zig.command);
    try testing.expectEqual(@as(usize, 0), zig.args.len);
    try testing.expectEqual(@as(usize, 1), zig.root_markers.len);
    try testing.expectEqualStrings(".git", zig.root_markers[0]);
}
