//! Plugin host manager: owns loaded Wasm plugin instances, enforces manifest permissions,
//! routes `pb_host_call` operations to the host callbacks, and dispatches editor events to
//! plugins off `server_mutex`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;
const runtime = @import("runtime.zig");
const abi = @import("abi.zig");
const manifest_mod = @import("manifest.zig");
const sup = @import("../lsp/supervisor.zig");
const lsp_manager = @import("../lsp/manager.zig");
const protocol = @import("../protocol/root.zig");
const process = @import("process.zig");
const blocks = @import("../server/blocks.zig");
const cells = @import("../server/cells.zig");
const plugin_keys = @import("../server/plugin_keys.zig");
const rope_mod = @import("../rope/rope.zig");
const oom = @import("../sum_tree/sum_tree.zig").oom;
const paths = @import("../app/paths.zig");
const Surface = @import("../server/server.zig").Surface;
const SurfacePlacement = @import("../server/server.zig").SurfacePlacement;

const log = std.log.scoped(.plugin);

pub const Manifest = manifest_mod.Manifest;
pub const Permissions = manifest_mod.Permissions;

/// Owned copies of the shared LSP fields registered by plugins.
const OwnedLsp = struct {
    command: []u8,
    args: [][]const u8,
    root_markers: [][]const u8,
    json_arena: std.heap.ArenaAllocator,
    init_options: ?Value = null,
    settings: ?Value = null,

    fn init(
        gpa: Allocator,
        command: []const u8,
        args: []const []const u8,
        root_markers: []const []const u8,
        init_options: ?Value,
        settings: ?Value,
    ) OwnedLsp {
        var json_arena: std.heap.ArenaAllocator = .init(gpa);
        const ja = json_arena.allocator();
        const owned_args = gpa.alloc([]const u8, args.len) catch oom();
        for (owned_args, args) |*dst, src| dst.* = gpa.dupe(u8, src) catch oom();

        const has_git = blk: {
            for (root_markers) |mk| if (std.mem.eql(u8, mk, ".git")) break :blk true;
            break :blk false;
        };
        const marker_len = root_markers.len + @as(usize, if (has_git) 0 else 1);
        const owned_markers = gpa.alloc([]const u8, marker_len) catch oom();
        for (root_markers, 0..) |mk, i| owned_markers[i] = gpa.dupe(u8, mk) catch oom();
        if (!has_git) owned_markers[root_markers.len] = gpa.dupe(u8, ".git") catch oom();

        // Clone into the arena before copying its state into the returned struct.
        const owned_init_options = if (init_options) |v| sup.cloneValue(ja, v) else null;
        const owned_settings = if (settings) |v| sup.cloneValue(ja, v) else null;

        return .{
            .command = gpa.dupe(u8, command) catch oom(),
            .args = owned_args,
            .root_markers = owned_markers,
            .json_arena = json_arena,
            .init_options = owned_init_options,
            .settings = owned_settings,
        };
    }

    fn deinit(o: *OwnedLsp, gpa: Allocator) void {
        gpa.free(o.command);
        for (o.args) |a| gpa.free(a);
        gpa.free(o.args);
        for (o.root_markers) |m| gpa.free(m);
        gpa.free(o.root_markers);
        o.json_arena.deinit();
    }
};

/// Owned copy of an LSP server spec registered by a plugin via `backend.register_lsp`.
pub const RegisteredLsp = struct {
    plugin_id: []u8,
    language: []u8,
    command: []u8,
    args: [][]const u8,
    root_markers: [][]const u8,
    json_arena: std.heap.ArenaAllocator,
    init_options: ?Value = null,
    settings: ?Value = null,

    pub fn asSpec(r: *const RegisteredLsp) sup.ServerSpec {
        return .{
            .language = r.language,
            .command = r.command,
            .args = r.args,
            .root_markers = r.root_markers,
            .init_options = r.init_options,
            .settings = r.settings,
        };
    }

    fn deinit(r: *RegisteredLsp, gpa: Allocator) void {
        gpa.free(r.plugin_id);
        gpa.free(r.language);
        var owned: OwnedLsp = .{
            .command = r.command,
            .args = r.args,
            .root_markers = r.root_markers,
            .json_arena = r.json_arena,
            .init_options = r.init_options,
            .settings = r.settings,
        };
        owned.deinit(gpa);
    }
};

/// Owned copy of a language-agnostic LSP tool registered by a plugin via
/// `backend.register_lsp_tool`. Users bind it to languages in `init.lua`.
pub const RegisteredLspTool = struct {
    plugin_id: []u8,
    id: []u8,
    command: []u8,
    args: [][]const u8,
    root_markers: [][]const u8,
    json_arena: std.heap.ArenaAllocator,
    init_options: ?Value = null,
    settings: ?Value = null,

    fn deinit(r: *RegisteredLspTool, gpa: Allocator) void {
        gpa.free(r.plugin_id);
        gpa.free(r.id);
        var owned: OwnedLsp = .{
            .command = r.command,
            .args = r.args,
            .root_markers = r.root_markers,
            .json_arena = r.json_arena,
            .init_options = r.init_options,
            .settings = r.settings,
        };
        owned.deinit(gpa);
    }
};

/// Borrowed view of one registered tool. Strings live until `Manager.unloadAll`.
pub const LspToolView = struct {
    id: []const u8,
    command: []const u8,
    args: []const []const u8,
    root_markers: []const []const u8,
    init_options: ?Value,
    settings: ?Value,
};

pub const PickerItemInput = struct {
    id: []const u8,
    label: []const u8,
    detail: []const u8,
};

pub const ActiveViewResult = struct {
    view_id: u64,
    document_id: u64,
    path: ?[]const u8 = null,
    language: ?[]const u8 = null,
    line: u32 = 0,
    column_byte: u32 = 0,
    dirty: bool = false,
};

pub const ServerInfo = struct {
    socket: []const u8,
    /// The `pb` binary the server runs, for starting clients of the same version.
    executable: ?[]const u8,
    workspace_root: ?[]const u8,
    /// This pb's version, as `pb --version` prints it.
    version: []const u8 = "",
};

/// A file format a plugin reads and writes (`backend.register_format`).
pub const Format = struct {
    plugin_id: []const u8,
    /// What the buffer is edited as.
    language: []const u8,
    /// Set when views show the buffer as cells.
    cells: ?cells.Spec = null,
};

const RegisteredFormat = struct {
    plugin_id: []u8,
    language: []u8,
    extension: []u8,
    cells: ?std.json.Parsed(cells.Spec),

    fn deinit(f: RegisteredFormat, gpa: Allocator) void {
        if (f.cells) |c| c.deinit();
        gpa.free(f.plugin_id);
        gpa.free(f.language);
        gpa.free(f.extension);
    }
};

/// What a `format_decode` answers, the buffer's text and its blocks; and what a
/// `format_encode` answers, the file's text and the blocks it changes.
pub const Decoded = struct {
    text: []const u8,
    blocks: []const blocks.Spec = &.{},
};

/// Whole files cross into a codec, so it may exchange more than other calls.
const max_format_bytes: u32 = 64 * 1024 * 1024;
const format_timeout_ms = 5000;

/// A change of an open document, for the plugins watching its file
/// (`backend.watch_documents`).
pub const DocumentEvent = struct {
    document_id: u64,
    path: []const u8,
    kind: enum { changed, closed, cursor_moved },
    view_id: u64 = 0,
    line: u32 = 0,
};

pub const default_watch_debounce_ms: u32 = 200;
const max_watch_debounce_ms: u32 = 5000;

/// The files a plugin watches (`backend.watch_documents`).
const Watch = struct {
    plugin_id: []u8,
    extensions: [][]u8,
    debounce_ms: u32,

    fn deinit(w: Watch, gpa: Allocator) void {
        gpa.free(w.plugin_id);
        for (w.extensions) |e| gpa.free(e);
        gpa.free(w.extensions);
    }

    fn matches(w: Watch, path: []const u8) bool {
        const ext = std.fs.path.extension(path);
        if (ext.len < 2) return false;
        for (w.extensions) |e| if (std.ascii.eqlIgnoreCase(e, ext[1..])) return true;
        return false;
    }
};

/// Document and cursor events waiting to reach a plugin: document change/close events
/// coalesce per `(plugin, document, path)`, and `cursor_moved` events coalesce per
/// `(plugin, view)`. A burst of changes or cursor moves is sent as one event after the
/// plugin's `debounce_ms`; closes are sent immediately and drop pending `cursor_moved`
/// events for the closed document.
const DocumentQueue = struct {
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    pending: std.ArrayList(Pending) = .empty,
    worker: ?std.Thread = null,
    stop: bool = false,

    const Pending = struct {
        /// Borrowed from its `Watch`, which lives until `unloadAll`.
        plugin_id: []const u8,
        document_id: u64,
        /// Owned.
        path: []u8,
        kind: enum { changed, closed, cursor_moved },
        view_id: u64 = 0,
        line: u32 = 0,
        /// When to send it (the awake clock, in ms).
        due_ms: i64,
    };
};

pub const OpenVirtualBufferResult = union(enum) {
    ok: u64,
    no_view,
    invalid_document,
};

pub const ApplyEditsResult = union(enum) {
    ok: usize,
    err: []const u8,
};

/// Vtable implemented by the workspace server (`server/ipc.zig`) or a test harness.
/// Every callback is invoked from a plugin thread WITHOUT `server_mutex` held; the
/// implementation takes `server_mutex` briefly as needed.
pub const HostCallbacks = struct {
    ctx: ?*anyopaque = null,

    register_language: ?*const fn (ctx: ?*anyopaque, plugin_id: []const u8, id: []const u8, extensions: []const []const u8, filenames: []const []const u8) void = null,
    unregister_plugin: ?*const fn (ctx: ?*anyopaque, plugin_id: []const u8) void = null,
    register_command: ?*const fn (ctx: ?*anyopaque, plugin_id: []const u8, name: []const u8, detail: []const u8, files: []const plugin_keys.Files) bool = null,
    set_status: ?*const fn (ctx: ?*anyopaque, view_id: ?u64, text: []const u8) bool = null,
    post_message: ?*const fn (ctx: ?*anyopaque, level: protocol.query.MessageLevel, source: []const u8, text: []const u8, show: bool) void = null,
    set_indicator: ?*const fn (ctx: ?*anyopaque, plugin_id: []const u8, id: []const u8, text: ?[]const u8, level: protocol.view.IndicatorLevel, doc_id: ?u64) void = null,
    show_popup: ?*const fn (ctx: ?*anyopaque, view_id: ?u64, anchor: ?protocol.view.TextPoint, lines: []const []const u8) bool = null,
    close_popup: ?*const fn (ctx: ?*anyopaque, view_id: ?u64) bool = null,
    open_picker: ?*const fn (ctx: ?*anyopaque, view_id: ?u64, plugin_id: []const u8, callback_id: u64, title: []const u8, items: []const PickerItemInput) bool = null,
    set_diagnostics: ?*const fn (ctx: ?*anyopaque, source: []const u8, path: []const u8, items: []const sup.Diagnostic) void = null,
    lsp_request: ?*const fn (ctx: ?*anyopaque, arena: Allocator, path: []const u8, method: []const u8, params: Value) ?[]const u8 = null,
    get_active_view: ?*const fn (ctx: ?*anyopaque, arena: Allocator, view_id: ?u64) ?ActiveViewResult = null,
    get_buffer_text: ?*const fn (ctx: ?*anyopaque, arena: Allocator, doc_id: u64, start_line: ?u32, end_line: ?u32) ?[]const u8 = null,
    apply_edits: ?*const fn (ctx: ?*anyopaque, doc_id: u64, edits: []const lsp_manager.TextEdit) ApplyEditsResult = null,
    open_file: ?*const fn (ctx: ?*anyopaque, view_id: ?u64, path: []const u8, line: ?u32, col: ?u32) bool = null,
    open_virtual_buffer: ?*const fn (ctx: ?*anyopaque, plugin_id: []const u8, view_id: ?u64, title: []const u8, text: []const u8, read_only: bool, split: bool, width_percent: u8, focus: bool, document_id: ?u64) OpenVirtualBufferResult = null,
    close_virtual_buffer: ?*const fn (ctx: ?*anyopaque, plugin_id: []const u8, doc_id: u64) bool = null,
    claim_surface: ?*const fn (ctx: ?*anyopaque, plugin_id: []const u8, surface: Surface) void = null,
    client_env: ?*const fn (ctx: ?*anyopaque, arena: Allocator, view_id: ?u64) ?[]const protocol.view.EnvVar = null,
    server_info: ?*const fn (ctx: ?*anyopaque, arena: Allocator) ServerInfo = null,
    /// Sends the view's client to the server `argv` reaches (`editor.reconnect`); why it
    /// refused, or null.
    reconnect: ?*const fn (ctx: ?*anyopaque, view_id: ?u64, argv: []const []const u8, path: ?[]const u8) ?[]const u8 = null,
    set_block: ?*const fn (ctx: ?*anyopaque, plugin_id: []const u8, doc_id: u64, id: ?u64, spec: blocks.Spec) ?u64 = null,
    remove_blocks: ?*const fn (ctx: ?*anyopaque, plugin_id: []const u8, doc_id: u64, id: ?u64) bool = null,
    get_blocks: ?*const fn (ctx: ?*anyopaque, arena: Allocator, plugin_id: []const u8, doc_id: u64) ?[]const blocks.Info = null,
    set_cursor: ?*const fn (ctx: ?*anyopaque, view_id: ?u64, doc_id: ?u64, line: u32, col: u32) bool = null,
    /// Why the mode or keymap was refused, or null.
    register_mode: ?*const fn (ctx: ?*anyopaque, plugin_id: []const u8, spec: plugin_keys.ModeSpec) ?[]const u8 = null,
    register_keymap: ?*const fn (ctx: ?*anyopaque, plugin_id: []const u8, spec: plugin_keys.KeymapSpec) ?[]const u8 = null,
    /// Registers the themes in a Zed-style icon theme family; returns why it was refused.
    register_icon_theme: ?*const fn (ctx: ?*anyopaque, arena: Allocator, plugin_id: []const u8, value: Value) ?[]const u8 = null,
    set_mode: ?*const fn (ctx: ?*anyopaque, plugin_id: []const u8, view_id: ?u64, name: []const u8) bool = null,
    /// Shows a PNG (checked base64) beside the view's text, taking `width_percent` of the
    /// terminal, or takes the one shown away when `png_base64` is null. False: no such view.
    show_image: ?*const fn (ctx: ?*anyopaque, plugin_id: []const u8, view_id: ?u64, png_base64: ?[]const u8, width_percent: u8) bool = null,
};

const LoadedPlugin = struct {
    manifest: Manifest,
    inst: *runtime.Instance,
    /// Serializes Wasm calls into this single instance.
    mutex: Io.Mutex = .init,
    /// A second instance for `format_decode`/`format_encode`. They are asked for while the
    /// server is locked, so they must not wait for `inst`, which may itself be waiting for
    /// the server; in exchange they cannot make host calls.
    codec: ?*runtime.Instance = null,
    codec_mutex: Io.Mutex = .init,
    /// Scratch directory created by the most recent `backend.exec` with `output_dir: true`.
    exec_output_dir: ?[]u8 = null,

    fn deinit(p: *LoadedPlugin, gpa: Allocator, io: Io) void {
        if (p.exec_output_dir) |dir| {
            Io.Dir.cwd().deleteTree(io, dir) catch {};
            gpa.free(dir);
            p.exec_output_dir = null;
        }
        if (p.codec) |c| c.destroy();
        p.inst.destroy();
        p.manifest.deinit(gpa);
    }
};

pub const Manager = struct {
    gpa: Allocator,
    io: Io,
    workspace_root: ?[]u8 = null,
    callbacks: HostCallbacks = .{},
    lock: Io.Mutex = .init,
    shutting_down: std.atomic.Value(bool) = .init(false),
    plugins: std.ArrayList(*LoadedPlugin) = .empty,
    lsp_specs: std.ArrayList(RegisteredLsp) = .empty,
    lsp_tools: std.ArrayList(RegisteredLspTool) = .empty,
    formats: std.ArrayList(RegisteredFormat) = .empty,
    /// Every process spawned and not yet freed, ended ones included.
    processes: std.ArrayList(*process.Process) = .empty,
    next_process_id: u64 = 1,
    watches: std.ArrayList(Watch) = .empty,
    documents: DocumentQueue = .{},

    pub fn init(gpa: Allocator, io: Io, workspace_root: ?[]const u8, callbacks: HostCallbacks) Manager {
        return .{
            .gpa = gpa,
            .io = io,
            .workspace_root = if (workspace_root) |r| gpa.dupe(u8, r) catch oom() else null,
            .callbacks = callbacks,
        };
    }

    pub fn deinit(m: *Manager) void {
        m.unloadAll();
        m.plugins.deinit(m.gpa);
        m.lsp_specs.deinit(m.gpa);
        m.lsp_tools.deinit(m.gpa);
        m.formats.deinit(m.gpa);
        m.processes.deinit(m.gpa);
        m.watches.deinit(m.gpa);
        m.documents.pending.deinit(m.gpa);
        if (m.workspace_root) |r| m.gpa.free(r);
    }

    /// Terminates every currently running Wasm call and prevents new invocations.
    /// Safe to call from another thread during server shutdown so `waitForJobs` never hangs.
    pub fn terminateAll(m: *Manager) void {
        m.shutting_down.store(true, .release);
        m.lock.lockUncancelable(m.io);
        defer m.lock.unlock(m.io);
        for (m.plugins.items) |p| p.inst.terminate();
        for (m.processes.items) |p| p.terminate();
    }

    /// Ends every process and joins its reader, and the thread sending document events; they
    /// call into plugins and the server: the server must outlive this. Leaves
    /// `shutting_down` set.
    pub fn endProcesses(m: *Manager) void {
        m.shutting_down.store(true, .release);
        m.stopDocumentEvents();
        // Taken out under `lock`, so a spawn either sees the flag or is in the list; ended
        // outside it, as the readers take it.
        m.lock.lockUncancelable(m.io);
        var processes = m.processes;
        m.processes = .empty;
        m.lock.unlock(m.io);
        for (processes.items) |p| p.destroy();
        processes.deinit(m.gpa);
    }

    pub fn unloadAll(m: *Manager) void {
        m.endProcesses();
        defer m.shutting_down.store(false, .release);
        m.lock.lockUncancelable(m.io);
        defer m.lock.unlock(m.io);
        for (m.plugins.items) |p| {
            p.deinit(m.gpa, m.io);
            m.gpa.destroy(p);
        }
        m.plugins.clearRetainingCapacity();
        for (m.lsp_specs.items) |*s| s.deinit(m.gpa);
        m.lsp_specs.clearRetainingCapacity();
        for (m.lsp_tools.items) |*t| t.deinit(m.gpa);
        m.lsp_tools.clearRetainingCapacity();
        for (m.formats.items) |f| f.deinit(m.gpa);
        m.formats.clearRetainingCapacity();
        for (m.watches.items) |w| w.deinit(m.gpa);
        m.watches.clearRetainingCapacity();
    }

    fn addWatch(m: *Manager, plugin_id: []const u8, extensions: []const []const u8, debounce_ms: u32) void {
        const exts = m.gpa.alloc([]u8, extensions.len) catch oom();
        for (exts, extensions) |*dst, e| dst.* = m.gpa.dupe(u8, std.mem.trimStart(u8, e, ".")) catch oom();
        m.lock.lockUncancelable(m.io);
        defer m.lock.unlock(m.io);
        m.watches.append(m.gpa, .{ .plugin_id = m.gpa.dupe(u8, plugin_id) catch oom(), .extensions = exts, .debounce_ms = debounce_ms }) catch oom();
    }

    /// Whether any plugin watches documents (`backend.watch_documents`).
    pub fn hasWatches(m: *Manager) bool {
        m.lock.lockUncancelable(m.io);
        defer m.lock.unlock(m.io);
        return m.watches.items.len > 0;
    }

    /// Whether a plugin watches the file at `path`.
    pub fn watchesPath(m: *Manager, path: []const u8) bool {
        m.lock.lockUncancelable(m.io);
        defer m.lock.unlock(m.io);
        for (m.watches.items) |w| if (w.matches(path)) return true;
        return false;
    }

    /// Queues the events for the plugins watching their files; a thread sends them. Does
    /// not wait for plugins, so the server may hold its lock.
    pub fn queueDocumentEvents(m: *Manager, list: []const DocumentEvent) void {
        if (m.shutting_down.load(.acquire)) return;
        const now = nowMs(m.io);
        m.lock.lockUncancelable(m.io);
        defer m.lock.unlock(m.io);
        const q = &m.documents;
        q.mutex.lockUncancelable(m.io);
        defer q.mutex.unlock(m.io);
        if (q.stop) return;
        for (list) |ev| for (m.watches.items) |w| {
            if (!w.matches(ev.path)) continue;
            if (ev.kind == .cursor_moved) {
                const due = now + @as(i64, w.debounce_ms);
                const found: ?*DocumentQueue.Pending = for (q.pending.items) |*p| {
                    if (p.kind == .cursor_moved and p.view_id == ev.view_id and std.mem.eql(u8, p.plugin_id, w.plugin_id)) break p;
                } else null;
                if (found) |p| {
                    p.document_id = ev.document_id;
                    if (!std.mem.eql(u8, p.path, ev.path)) {
                        m.gpa.free(p.path);
                        p.path = m.gpa.dupe(u8, ev.path) catch oom();
                    }
                    p.line = ev.line;
                    p.due_ms = due;
                } else q.pending.append(m.gpa, .{
                    .plugin_id = w.plugin_id,
                    .document_id = ev.document_id,
                    .path = m.gpa.dupe(u8, ev.path) catch oom(),
                    .kind = .cursor_moved,
                    .view_id = ev.view_id,
                    .line = ev.line,
                    .due_ms = due,
                }) catch oom();
                continue;
            }
            const closed = ev.kind == .closed;
            if (closed) {
                // Drop any debounced `cursor_moved` for this document so a stale cursor
                // event cannot arrive after `document_closed`.
                var pi: usize = 0;
                while (pi < q.pending.items.len) {
                    const p = q.pending.items[pi];
                    if (p.kind == .cursor_moved and p.document_id == ev.document_id and std.mem.eql(u8, p.plugin_id, w.plugin_id)) {
                        m.gpa.free(p.path);
                        _ = q.pending.orderedRemove(pi);
                    } else {
                        pi += 1;
                    }
                }
            }
            const due = now + if (closed) 0 else @as(i64, w.debounce_ms);
            // Keyed on the path too: a document saved as another file closes under its old
            // path and changes under the new one in the same batch, and both are sent, the
            // close first (it is due at once).
            const found: ?*DocumentQueue.Pending = for (q.pending.items) |*p| {
                if (p.kind != .cursor_moved and p.document_id == ev.document_id and std.mem.eql(u8, p.plugin_id, w.plugin_id) and
                    std.mem.eql(u8, p.path, ev.path)) break p;
            } else null;
            if (found) |p| {
                if (closed) p.kind = .closed;
                p.due_ms = if (p.kind == .closed) now else due;
            } else q.pending.append(m.gpa, .{
                .plugin_id = w.plugin_id,
                .document_id = ev.document_id,
                .path = m.gpa.dupe(u8, ev.path) catch oom(),
                .kind = if (closed) .closed else .changed,
                .due_ms = due,
            }) catch oom();
        };
        if (q.pending.items.len == 0) return;
        if (q.worker == null) {
            q.worker = std.Thread.spawn(.{}, sendDocumentEvents, .{m}) catch |e| {
                log.err("(plugin.Manager) cannot start the document event thread: {t}", .{e});
                for (q.pending.items) |p| m.gpa.free(p.path);
                q.pending.clearRetainingCapacity();
                return;
            };
        }
        q.cond.signal(m.io);
    }

    fn nowMs(io: Io) i64 {
        return Io.Clock.Timestamp.now(io, .awake).raw.toMilliseconds();
    }

    /// The document event thread: sends each event once it is due, one at a time.
    fn sendDocumentEvents(m: *Manager) void {
        const q = &m.documents;
        while (true) {
            const next: DocumentQueue.Pending = blk: {
                q.mutex.lockUncancelable(m.io);
                defer q.mutex.unlock(m.io);
                while (q.pending.items.len == 0 and !q.stop) q.cond.waitUncancelable(m.io, &q.mutex);
                if (q.stop) return;
                var first: usize = 0;
                for (q.pending.items, 0..) |p, i| {
                    if (p.due_ms < q.pending.items[first].due_ms) first = i;
                }
                const wait = q.pending.items[first].due_ms - nowMs(m.io);
                if (wait <= 0) break :blk q.pending.orderedRemove(first);
                // Wakes for `stop` at least this often; new events only bring the time later
                // or add later ones, except a close, which waits at most this long.
                q.mutex.unlock(m.io);
                Io.sleep(m.io, .fromMilliseconds(@min(wait, 20)), .awake) catch {};
                q.mutex.lockUncancelable(m.io);
                continue;
            };
            defer m.gpa.free(next.path);
            var arena_state: std.heap.ArenaAllocator = .init(m.gpa);
            defer arena_state.deinit();
            const payload = if (next.kind == .cursor_moved)
                std.json.Stringify.valueAlloc(arena_state.allocator(), .{
                    .kind = "cursor_moved",
                    .view_id = next.view_id,
                    .document_id = next.document_id,
                    .path = next.path,
                    .line = next.line,
                }, .{}) catch oom()
            else
                std.json.Stringify.valueAlloc(arena_state.allocator(), .{
                    .kind = if (next.kind == .closed) "document_closed" else "document_changed",
                    .document_id = next.document_id,
                    .path = next.path,
                }, .{}) catch oom();
            m.callPlugin(next.plugin_id, payload);
        }
    }

    /// Stops the document event thread and drops what it had yet to send; a later event
    /// starts it again.
    fn stopDocumentEvents(m: *Manager) void {
        const q = &m.documents;
        const worker = blk: {
            q.mutex.lockUncancelable(m.io);
            defer q.mutex.unlock(m.io);
            q.stop = true;
            q.cond.broadcast(m.io);
            break :blk q.worker;
        };
        if (worker) |t| t.join();
        q.mutex.lockUncancelable(m.io);
        defer q.mutex.unlock(m.io);
        for (q.pending.items) |p| m.gpa.free(p.path);
        q.pending.clearRetainingCapacity();
        q.worker = null;
        q.stop = false;
    }

    /// Loads one plugin, runs its `pb_init(config_json)`, and registers it in the manager.
    pub fn loadPlugin(
        m: *Manager,
        manifest: Manifest,
        wasm_bytes: []const u8,
        config_json: []const u8,
    ) (runtime.LoadError || runtime.CallError)!void {
        const inst = try runtime.Instance.load(m.gpa, m.io, wasm_bytes);
        errdefer inst.destroy();

        const loaded = try m.gpa.create(LoadedPlugin);
        errdefer m.gpa.destroy(loaded);
        loaded.* = .{
            .manifest = try manifest.clone(m.gpa),
            .inst = inst,
        };
        errdefer loaded.manifest.deinit(m.gpa);

        const prev_lsp = blk: {
            m.lock.lockUncancelable(m.io);
            defer m.lock.unlock(m.io);
            break :blk .{ m.lsp_specs.items.len, m.lsp_tools.items.len, m.formats.items.len, m.watches.items.len };
        };
        errdefer {
            // Roll back any LSP specs/tools, formats, watches, languages, commands, or indicators
            // registered before `pb_init` trapped or timed out.
            {
                m.lock.lockUncancelable(m.io);
                defer m.lock.unlock(m.io);
                while (m.lsp_specs.items.len > prev_lsp[0]) {
                    var removed = m.lsp_specs.pop().?;
                    removed.deinit(m.gpa);
                }
                while (m.lsp_tools.items.len > prev_lsp[1]) {
                    var removed = m.lsp_tools.pop().?;
                    removed.deinit(m.gpa);
                }
                while (m.formats.items.len > prev_lsp[2]) m.formats.pop().?.deinit(m.gpa);
                while (m.watches.items.len > prev_lsp[3]) m.watches.pop().?.deinit(m.gpa);
            }
            if (m.callbacks.unregister_plugin) |cb| cb(m.callbacks.ctx, loaded.manifest.id);
        }

        var dispatch_ctx: DispatchCtx = .{ .manager = m, .plugin = loaded, .in_init = true };
        const resp = try loaded.inst.callInit(m.gpa, config_json, dispatch_ctx.handler());
        m.gpa.free(resp);

        const has_format = for (m.formats.items) |f| {
            if (std.mem.eql(u8, f.plugin_id, loaded.manifest.id)) break true;
        } else false;
        if (has_format) {
            const codec = try runtime.Instance.load(m.gpa, m.io, wasm_bytes);
            codec.max_payload = max_format_bytes;
            loaded.codec = codec;
        }

        m.lock.lockUncancelable(m.io);
        defer m.lock.unlock(m.io);
        m.plugins.append(m.gpa, loaded) catch oom();
    }

    /// Returns `ServerSpec` views of all language-bound LSP servers registered by loaded plugins.
    /// Slice is allocated in `arena`; strings remain owned by `m` until `unloadAll`.
    pub fn collectLspSpecs(m: *Manager, arena: Allocator) []sup.ServerSpec {
        m.lock.lockUncancelable(m.io);
        defer m.lock.unlock(m.io);
        const out = arena.alloc(sup.ServerSpec, m.lsp_specs.items.len) catch oom();
        for (out, m.lsp_specs.items) |*dst, *src| dst.* = src.asSpec();
        return out;
    }

    /// Returns views of all language-agnostic LSP tools registered by loaded plugins.
    /// Slice is allocated in `arena`; strings remain owned by `m` until `unloadAll`.
    pub fn collectLspTools(m: *Manager, arena: Allocator) []LspToolView {
        m.lock.lockUncancelable(m.io);
        defer m.lock.unlock(m.io);
        const out = arena.alloc(LspToolView, m.lsp_tools.items.len) catch oom();
        for (out, m.lsp_tools.items) |*dst, *src| dst.* = .{
            .id = src.id,
            .command = src.command,
            .args = src.args,
            .root_markers = src.root_markers,
            .init_options = src.init_options,
            .settings = src.settings,
        };
        return out;
    }

    /// The format of the file at `path`; the strings live until `unloadAll`.
    pub fn formatFor(m: *Manager, path: []const u8) ?Format {
        const ext = std.fs.path.extension(path);
        if (ext.len < 2) return null;
        m.lock.lockUncancelable(m.io);
        defer m.lock.unlock(m.io);
        var i = m.formats.items.len;
        while (i > 0) {
            i -= 1;
            const f = m.formats.items[i];
            if (std.ascii.eqlIgnoreCase(f.extension, ext[1..])) return .{ .plugin_id = f.plugin_id, .language = f.language, .cells = if (f.cells) |c| c.value else null };
        }
        return null;
    }

    /// The buffer's text and blocks for a file's text; null when the format cannot read it.
    pub fn decodeFormat(m: *Manager, arena: Allocator, path: []const u8, file_text: []const u8) ?Decoded {
        const payload = std.json.Stringify.valueAlloc(arena, .{
            .kind = "format_decode",
            .path = path,
            .text = file_text,
        }, .{}) catch oom();
        const answer = m.callCodec(arena, path, payload) orelse return null;
        return std.json.parseFromValueLeaky(Decoded, arena, answer, .{ .ignore_unknown_fields = true }) catch null;
    }

    /// The file's new text, from the buffer's text, the file's old text and the blocks; and
    /// blocks, on the buffer's lines, that the format adds to lines that had none or puts in
    /// place of theirs.
    pub fn encodeFormat(m: *Manager, arena: Allocator, path: []const u8, buffer_text: []const u8, previous: []const u8, infos: []const blocks.Info) ?Decoded {
        const payload = std.json.Stringify.valueAlloc(arena, .{
            .kind = "format_encode",
            .path = path,
            .text = buffer_text,
            .previous = previous,
            .blocks = infos,
        }, .{}) catch oom();
        const answer = m.callCodec(arena, path, payload) orelse return null;
        return std.json.parseFromValueLeaky(Decoded, arena, answer, .{ .ignore_unknown_fields = true }) catch null;
    }

    /// The codec's answer when it says `ok`.
    fn callCodec(m: *Manager, arena: Allocator, path: []const u8, payload: []const u8) ?Value {
        const format = m.formatFor(path) orelse return null;
        const p: *LoadedPlugin = blk: {
            m.lock.lockUncancelable(m.io);
            defer m.lock.unlock(m.io);
            for (m.plugins.items) |p| {
                if (std.mem.eql(u8, p.manifest.id, format.plugin_id)) break :blk p;
            }
            return null;
        };
        const codec = p.codec orelse return null;
        p.codec_mutex.lockUncancelable(m.io);
        defer p.codec_mutex.unlock(m.io);
        const no_host: runtime.HostHandler = .{ .func = struct {
            fn f(_: ?*anyopaque, a: Allocator, _: []const u8, _: []const u8) []const u8 {
                return errJson(a, "a format codec cannot make host calls");
            }
        }.f };
        const res = codec.callHandleWithTimeout(arena, payload, no_host, format_timeout_ms) catch |e| {
            log.warn("(plugin.Manager) codec of '{s}' failed: {s}", .{ p.manifest.id, codec.last_error orelse @errorName(e) });
            return null;
        };
        const answer = std.json.parseFromSliceLeaky(Value, arena, res, .{}) catch return null;
        return if (boolField(answer, "ok") == true) answer else null;
    }

    fn onProcessLine(ctx: *anyopaque, p: *process.Process, line: ?[]const u8) void {
        const m: *Manager = @ptrCast(@alignCast(ctx));
        var arena_state: std.heap.ArenaAllocator = .init(m.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const payload = (if (line) |data|
            std.json.Stringify.valueAlloc(a, .{ .kind = "process_output", .process_id = p.id, .data = data }, .{})
        else
            std.json.Stringify.valueAlloc(a, .{ .kind = "process_exit", .process_id = p.id }, .{})) catch oom();
        m.callPlugin(p.plugin_id, payload);
    }

    fn findProcess(m: *Manager, plugin_id: []const u8, id: u64) ?*process.Process {
        m.lock.lockUncancelable(m.io);
        defer m.lock.unlock(m.io);
        for (m.processes.items) |p| {
            if (p.id == id and std.mem.eql(u8, p.plugin_id, plugin_id)) return p;
        }
        return null;
    }

    pub fn dispatchCommand(
        m: *Manager,
        plugin_id: []const u8,
        name: []const u8,
        args: []const u8,
        view_id: u64,
        document_id: u64,
    ) void {
        var arena_state: std.heap.ArenaAllocator = .init(m.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const payload = std.json.Stringify.valueAlloc(a, .{
            .kind = "command",
            .name = name,
            .args = args,
            .view_id = view_id,
            .document_id = document_id,
        }, .{}) catch oom();
        m.callPlugin(plugin_id, payload);
    }

    pub fn dispatchPickerSelect(
        m: *Manager,
        plugin_id: []const u8,
        callback_id: u64,
        item_id: []const u8,
        view_id: u64,
    ) void {
        var arena_state: std.heap.ArenaAllocator = .init(m.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const payload = std.json.Stringify.valueAlloc(a, .{
            .kind = "picker_select",
            .callback_id = callback_id,
            .item_id = item_id,
            .view_id = view_id,
        }, .{}) catch oom();
        m.callPlugin(plugin_id, payload);
    }

    /// Asks the plugin to open a claimed surface in a window of its own; whether it said it
    /// will (`{"handled": true}`). A popup includes `placement` when its anchor is on screen;
    /// an image includes `width_percent`; a split includes `width_percent`, `document_id`,
    /// and `focus`.
    pub fn dispatchSurfaceOpen(m: *Manager, plugin_id: []const u8, surface: Surface, title: []const u8, view_id: u64, width_percent: u8, placement: ?SurfacePlacement, document_id: ?u64, focus: bool) bool {
        var arena_state: std.heap.ArenaAllocator = .init(m.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const payload = (if (surface == .image) std.json.Stringify.valueAlloc(a, .{
            .kind = "surface_open",
            .surface = @tagName(surface),
            .title = title,
            .view_id = view_id,
            .width = width_percent,
        }, .{}) else if (surface == .split) std.json.Stringify.valueAlloc(a, .{
            .kind = "surface_open",
            .surface = @tagName(surface),
            .title = title,
            .view_id = view_id,
            .width = width_percent,
            .document_id = document_id,
            .focus = focus,
        }, .{}) else std.json.Stringify.valueAlloc(a, .{
            .kind = "surface_open",
            .surface = @tagName(surface),
            .title = title,
            .view_id = view_id,
            .placement = placement,
        }, .{ .emit_null_optional_fields = false })) catch oom();
        const res = m.callPluginResult(plugin_id, payload) orelse return false;
        defer m.gpa.free(res);
        const parsed = std.json.parseFromSliceLeaky(Value, a, res, .{}) catch return false;
        return boolField(parsed, "handled") orelse false;
    }

    /// Tells the plugin that a virtual buffer it created was closed.
    pub fn dispatchVirtualBufferClosed(m: *Manager, plugin_id: []const u8, document_id: u64) void {
        var arena_state: std.heap.ArenaAllocator = .init(m.gpa);
        defer arena_state.deinit();
        const payload = std.json.Stringify.valueAlloc(arena_state.allocator(), .{
            .kind = "virtual_buffer_closed",
            .document_id = document_id,
        }, .{}) catch oom();
        m.callPlugin(plugin_id, payload);
    }

    /// Tells the plugin that the window of the image it showed beside the view was closed.
    pub fn dispatchImageClosed(m: *Manager, plugin_id: []const u8, view_id: u64) void {
        var arena_state: std.heap.ArenaAllocator = .init(m.gpa);
        defer arena_state.deinit();
        const payload = std.json.Stringify.valueAlloc(arena_state.allocator(), .{ .kind = "image_closed", .view_id = view_id }, .{}) catch oom();
        m.callPlugin(plugin_id, payload);
    }

    pub fn callPlugin(m: *Manager, plugin_id: []const u8, payload_json: []const u8) void {
        if (m.callPluginResult(plugin_id, payload_json)) |res| m.gpa.free(res);
    }

    /// What `pb_handle` answered (owned by the caller), or null when the call failed.
    fn callPluginResult(m: *Manager, plugin_id: []const u8, payload_json: []const u8) ?[]const u8 {
        if (m.shutting_down.load(.acquire)) return null;
        const target: ?*LoadedPlugin = blk: {
            m.lock.lockUncancelable(m.io);
            defer m.lock.unlock(m.io);
            for (m.plugins.items) |p| {
                if (std.mem.eql(u8, p.manifest.id, plugin_id)) break :blk p;
            }
            break :blk null;
        };
        return m.invokeLoaded(target orelse return null, payload_json);
    }

    fn invokeLoaded(m: *Manager, p: *LoadedPlugin, payload_json: []const u8) ?[]const u8 {
        if (m.shutting_down.load(.acquire)) return null;
        p.mutex.lockUncancelable(m.io);
        defer p.mutex.unlock(m.io);
        if (m.shutting_down.load(.acquire)) return null;
        var dispatch_ctx: DispatchCtx = .{ .manager = m, .plugin = p, .in_init = false };
        return p.inst.callHandle(m.gpa, payload_json, dispatch_ctx.handler()) catch |err| {
            // Shutting down ends running calls; that is not the plugin failing.
            if (m.shutting_down.load(.acquire)) return null;
            if (err == error.MissingExport) return null;
            const detail = if (err == error.Timeout) "plugin execution timed out" else (p.inst.last_error orelse @errorName(err));
            log.warn("(plugin.Manager) plugin '{s}' failed: {s}", .{ p.manifest.id, detail });
            if (m.callbacks.post_message) |cb| {
                cb(m.callbacks.ctx, .@"error", p.manifest.id, detail, true);
            }
            return null;
        };
    }

    const DispatchCtx = struct {
        manager: *Manager,
        plugin: *LoadedPlugin,
        in_init: bool,

        fn handler(self: *DispatchCtx) runtime.HostHandler {
            return .{ .ctx = self, .func = handle };
        }

        fn handle(ctx: ?*anyopaque, arena: Allocator, op: []const u8, req_json: []const u8) []const u8 {
            const self: *DispatchCtx = @ptrCast(@alignCast(ctx.?));
            return self.manager.handleHostCall(self.plugin, self.in_init, arena, op, req_json);
        }
    };

    fn handleHostCall(m: *Manager, p: *LoadedPlugin, in_init: bool, arena: Allocator, op: []const u8, req_json: []const u8) []const u8 {
        const parsed = std.json.parseFromSliceLeaky(Value, arena, if (req_json.len > 0) req_json else "{}", .{}) catch {
            return errJson(arena, "invalid request json");
        };

        // --- Backend API ---
        if (std.mem.eql(u8, op, "backend.register_language")) {
            if (!in_init) return errJson(arena, "backend.register_language is only allowed during pb_init");
            const id = strField(parsed, "id") orelse return errJson(arena, "missing id");
            const exts = strArrayField(arena, parsed, "extensions");
            const names = strArrayField(arena, parsed, "filenames");
            if (m.callbacks.register_language) |cb| cb(m.callbacks.ctx, p.manifest.id, id, exts, names);
            return "{\"ok\":true}";
        }
        if (std.mem.eql(u8, op, "backend.register_lsp")) {
            if (!in_init) return errJson(arena, "backend.register_lsp is only allowed during pb_init");
            if (!p.manifest.permissions.lsp) return errJson(arena, "permission denied: lsp");
            const lang_id = strField(parsed, "language") orelse return errJson(arena, "missing language");
            const cmd = strField(parsed, "command") orelse return errJson(arena, "missing command");
            if (!p.manifest.permissions.allowsExec(cmd)) return errJson(arena, "permission denied: exec");
            const args = strArrayField(arena, parsed, "args");
            const markers = strArrayField(arena, parsed, "root_markers");
            m.recordLspSpec(p.manifest.id, lang_id, cmd, args, markers, objField(parsed, "init_options"), objField(parsed, "settings"));
            return "{\"ok\":true}";
        }
        if (std.mem.eql(u8, op, "backend.register_lsp_tool")) {
            if (!in_init) return errJson(arena, "backend.register_lsp_tool is only allowed during pb_init");
            if (!p.manifest.permissions.lsp) return errJson(arena, "permission denied: lsp");
            const tool_id = strField(parsed, "id") orelse p.manifest.id;
            if (!manifest_mod.isValidId(tool_id)) return errJson(arena, "invalid tool id");
            const cmd = strField(parsed, "command") orelse return errJson(arena, "missing command");
            if (!p.manifest.permissions.allowsExec(cmd)) return errJson(arena, "permission denied: exec");
            const args = strArrayField(arena, parsed, "args");
            const markers = strArrayField(arena, parsed, "root_markers");
            m.recordLspTool(p.manifest.id, tool_id, cmd, args, markers, objField(parsed, "init_options"), objField(parsed, "settings"));
            return "{\"ok\":true}";
        }
        if (std.mem.eql(u8, op, "backend.lsp_request")) {
            if (!p.manifest.permissions.lsp) return errJson(arena, "permission denied: lsp");
            const path = strField(parsed, "path") orelse return errJson(arena, "missing path");
            const method = strField(parsed, "method") orelse return errJson(arena, "missing method");
            const params = objField(parsed, "params") orelse .null;
            const cb = m.callbacks.lsp_request orelse return errJson(arena, "lsp unavailable");
            return cb(m.callbacks.ctx, arena, path, method, params) orelse errJson(arena, "no language server for path");
        }
        if (std.mem.eql(u8, op, "backend.set_diagnostics")) {
            const path = strField(parsed, "path") orelse return errJson(arena, "missing path");
            const source = strField(parsed, "source") orelse p.manifest.id;
            const items = parseDiagnostics(arena, parsed);
            if (m.callbacks.set_diagnostics) |cb| cb(m.callbacks.ctx, source, path, items);
            return "{\"ok\":true}";
        }
        if (std.mem.eql(u8, op, "backend.exec")) {
            const cmd = strField(parsed, "command") orelse return errJson(arena, "missing command");
            if (!p.manifest.permissions.allowsExec(cmd)) return errJson(arena, "permission denied: exec");
            var args = strArrayField(arena, parsed, "args");
            const cwd = if (strField(parsed, "cwd")) |raw_cwd|
                m.checkCwdAllowed(arena, p, raw_cwd) catch |e| switch (e) {
                    error.PermissionDenied => return errJson(arena, "permission denied: fs_read"),
                    else => return errJson(arena, "invalid cwd"),
                }
            else
                m.workspace_root;
            const encoding = strField(parsed, "stdout_encoding") orelse "text";
            const base64 = std.mem.eql(u8, encoding, "base64");
            if (!base64 and !std.mem.eql(u8, encoding, "text")) return errJson(arena, "unknown stdout_encoding");
            const want_output_dir = boolField(parsed, "output_dir") orelse false;
            var out_dir: ?[]const u8 = null;
            if (want_output_dir) {
                const dir = m.prepareExecOutputDir(p) catch return errJson(arena, "failed to create output_dir");
                out_dir = dir;
                const replaced = arena.alloc([]const u8, args.len) catch return errJson(arena, "oom");
                for (args, 0..) |arg, i| {
                    replaced[i] = std.mem.replaceOwned(u8, arena, arg, "{output_dir}", dir) catch return errJson(arena, "oom");
                }
                args = replaced;
            }
            const timeout_ms = if (u64Field(parsed, "timeout_ms")) |t|
                std.math.clamp(t, 1, max_exec_timeout_ms)
            else
                default_exec_timeout_ms;
            return m.runExec(arena, cmd, args, .{
                .cwd = cwd,
                .stdin = strField(parsed, "stdin"),
                .stdout_base64 = base64,
                .output_dir = out_dir,
                .timeout_ms = timeout_ms,
            });
        }
        if (std.mem.eql(u8, op, "backend.read_output")) {
            const name = strField(parsed, "name") orelse return errJson(arena, "missing name");
            if (!isSafeOutputFilename(name)) return errJson(arena, "invalid filename");
            const encoding = strField(parsed, "encoding") orelse "text";
            const base64 = std.mem.eql(u8, encoding, "base64");
            if (!base64 and !std.mem.eql(u8, encoding, "text")) return errJson(arena, "unknown encoding");
            const dir_path = p.exec_output_dir orelse return errJson(arena, "no output_dir");
            return m.readExecOutputFile(arena, dir_path, name, base64);
        }
        if (std.mem.eql(u8, op, "backend.watch_documents")) {
            if (!in_init) return errJson(arena, "backend.watch_documents is only allowed during pb_init");
            const extensions = strArrayField(arena, parsed, "extensions");
            if (extensions.len == 0) return errJson(arena, "missing extensions");
            const debounce = u32Field(parsed, "debounce_ms") orelse default_watch_debounce_ms;
            m.addWatch(p.manifest.id, extensions, @min(debounce, max_watch_debounce_ms));
            return "{\"ok\":true}";
        }

        if (std.mem.eql(u8, op, "backend.register_format")) {
            if (!in_init) return errJson(arena, "backend.register_format is only allowed during pb_init");
            const language = strField(parsed, "language") orelse return errJson(arena, "missing language");
            const extensions = strArrayField(arena, parsed, "extensions");
            const shown: ?[]const u8 = if (objField(parsed, "cells")) |v| std.json.Stringify.valueAlloc(arena, v, .{}) catch oom() else null;
            if (shown) |json| {
                const spec = std.json.parseFromSliceLeaky(cells.Spec, arena, json, .{ .ignore_unknown_fields = true }) catch return errJson(arena, "invalid cells");
                if (spec.marker.len == 0 or std.mem.indexOfScalar(u8, spec.marker, '\n') != null) return errJson(arena, "invalid cells marker");
            }
            m.lock.lockUncancelable(m.io);
            defer m.lock.unlock(m.io);
            for (extensions) |ext| m.formats.append(m.gpa, .{
                // Its own copy: the request's strings go with the call.
                .cells = if (shown) |json| std.json.parseFromSlice(cells.Spec, m.gpa, json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch oom() else null,
                .plugin_id = m.gpa.dupe(u8, p.manifest.id) catch oom(),
                .language = m.gpa.dupe(u8, language) catch oom(),
                .extension = m.gpa.dupe(u8, std.mem.trimStart(u8, ext, ".")) catch oom(),
            }) catch oom();
            return "{\"ok\":true}";
        }
        if (std.mem.eql(u8, op, "backend.spawn")) {
            const cmd = strField(parsed, "command") orelse return errJson(arena, "missing command");
            if (!p.manifest.permissions.allowsExec(cmd)) return errJson(arena, "permission denied: exec");
            const args = strArrayField(arena, parsed, "args");
            const argv = arena.alloc([]const u8, args.len + 1) catch oom();
            argv[0] = cmd;
            @memcpy(argv[1..], args);
            const cwd = if (strField(parsed, "cwd")) |raw_cwd|
                m.checkCwdAllowed(arena, p, raw_cwd) catch return errJson(arena, "invalid cwd")
            else
                m.workspace_root;
            m.lock.lockUncancelable(m.io);
            defer m.lock.unlock(m.io);
            // Under the lock: see `endProcesses`.
            if (m.shutting_down.load(.acquire)) return errJson(arena, "shutting down");
            const proc = process.Process.spawn(m.gpa, m.io, m.next_process_id, p.manifest.id, argv, cwd, .{ .ctx = m, .line = onProcessLine }) catch |e|
                return errJson(arena, std.fmt.allocPrint(arena, "spawn failed: {t}", .{e}) catch oom());
            m.next_process_id += 1;
            m.processes.append(m.gpa, proc) catch oom();
            return std.json.Stringify.valueAlloc(arena, .{ .ok = true, .process_id = proc.id }, .{}) catch oom();
        }
        if (std.mem.eql(u8, op, "backend.process_write") or std.mem.eql(u8, op, "backend.process_kill")) {
            const id = u64Field(parsed, "process_id") orelse return errJson(arena, "missing process_id");
            // Processes are freed only by `unloadAll`, so the pointer stays good.
            const proc = m.findProcess(p.manifest.id, id) orelse return errJson(arena, "unknown process");
            if (std.mem.eql(u8, op, "backend.process_kill")) {
                proc.terminate();
            } else {
                const data = strField(parsed, "data") orelse return errJson(arena, "missing data");
                proc.write(data) catch return errJson(arena, "cannot write to the process");
            }
            return "{\"ok\":true}";
        }

        // --- UI API ---
        if (std.mem.eql(u8, op, "ui.register_command")) {
            const name = strField(parsed, "name") orelse return errJson(arena, "missing name");
            const detail = strField(parsed, "detail") orelse "";
            const files = parseCommandFiles(arena, parsed) catch return errJson(arena, "invalid files filter");
            const ok = if (m.callbacks.register_command) |cb| cb(m.callbacks.ctx, p.manifest.id, name, detail, files) else true;
            return if (ok) "{\"ok\":true}" else errJson(arena, "cannot override built-in command");
        }
        if (std.mem.eql(u8, op, "ui.register_mode")) {
            if (!in_init) return errJson(arena, "ui.register_mode is only allowed during pb_init");
            const spec = std.json.parseFromValueLeaky(plugin_keys.ModeSpec, arena, parsed, .{ .ignore_unknown_fields = true }) catch
                return errJson(arena, "invalid mode");
            const cb = m.callbacks.register_mode orelse return errJson(arena, "unavailable");
            return m.registered(arena, p, op, cb(m.callbacks.ctx, p.manifest.id, spec));
        }
        if (std.mem.eql(u8, op, "ui.register_keymap")) {
            if (!in_init) return errJson(arena, "ui.register_keymap is only allowed during pb_init");
            const spec = std.json.parseFromValueLeaky(plugin_keys.KeymapSpec, arena, parsed, .{ .ignore_unknown_fields = true }) catch
                return errJson(arena, "invalid keymap");
            const cb = m.callbacks.register_keymap orelse return errJson(arena, "unavailable");
            return m.registered(arena, p, op, cb(m.callbacks.ctx, p.manifest.id, spec));
        }
        if (std.mem.eql(u8, op, "ui.register_icon_theme")) {
            if (!in_init) return errJson(arena, "ui.register_icon_theme is only allowed during pb_init");
            const cb = m.callbacks.register_icon_theme orelse return errJson(arena, "unavailable");
            return m.registered(arena, p, op, cb(m.callbacks.ctx, arena, p.manifest.id, parsed));
        }
        if (std.mem.eql(u8, op, "ui.set_mode")) {
            const mode = strField(parsed, "mode") orelse return errJson(arena, "missing mode");
            const cb = m.callbacks.set_mode orelse return errJson(arena, "unavailable");
            return if (cb(m.callbacks.ctx, p.manifest.id, u64Field(parsed, "view_id"), mode)) "{\"ok\":true}" else errJson(arena, "no active view, or no such mode");
        }
        if (std.mem.eql(u8, op, "ui.set_status")) {
            const text = strField(parsed, "text") orelse return errJson(arena, "missing text");
            const vid = u64Field(parsed, "view_id");
            const ok = if (m.callbacks.set_status) |cb| cb(m.callbacks.ctx, vid, text) else false;
            return if (ok) "{\"ok\":true}" else errJson(arena, "no active view");
        }
        if (std.mem.eql(u8, op, "ui.post_message")) {
            const text = strField(parsed, "text") orelse return errJson(arena, "missing text");
            const level = parseMsgLevel(strField(parsed, "level") orelse "info");
            const show = boolField(parsed, "show") orelse true;
            if (m.callbacks.post_message) |cb| cb(m.callbacks.ctx, level, p.manifest.id, text, show);
            return "{\"ok\":true}";
        }
        if (std.mem.eql(u8, op, "ui.set_indicator")) {
            const id = strField(parsed, "id") orelse return errJson(arena, "missing id");
            const text = strField(parsed, "text");
            const level = parseIndicatorLevel(strField(parsed, "level") orelse "normal");
            if (m.callbacks.set_indicator) |cb| cb(m.callbacks.ctx, p.manifest.id, id, text, level, u64Field(parsed, "document_id"));
            return "{\"ok\":true}";
        }
        if (std.mem.eql(u8, op, "ui.show_popup")) {
            const lines = strArrayField(arena, parsed, "lines");
            const vid = u64Field(parsed, "view_id");
            const anchor: ?protocol.view.TextPoint = if (objField(parsed, "anchor")) |anc| blk: {
                const line = u32Field(anc, "line") orelse break :blk null;
                const col = u32Field(anc, "column_byte") orelse 0;
                break :blk .{ .line = line, .column_byte = col };
            } else null;
            const ok = if (m.callbacks.show_popup) |cb| cb(m.callbacks.ctx, vid, anchor, lines) else false;
            return if (ok) "{\"ok\":true}" else errJson(arena, "no active view");
        }
        if (std.mem.eql(u8, op, "ui.close_popup")) {
            const vid = u64Field(parsed, "view_id");
            const ok = if (m.callbacks.close_popup) |cb| cb(m.callbacks.ctx, vid) else false;
            return if (ok) "{\"ok\":true}" else errJson(arena, "no active view");
        }
        if (std.mem.eql(u8, op, "ui.open_picker")) {
            const title = strField(parsed, "title") orelse "picker";
            const callback_id = u64Field(parsed, "callback_id") orelse 0;
            const vid = u64Field(parsed, "view_id");
            const items = parsePickerItems(arena, parsed);
            const ok = if (m.callbacks.open_picker) |cb|
                cb(m.callbacks.ctx, vid, p.manifest.id, callback_id, title, items)
            else
                false;
            return if (ok) "{\"ok\":true}" else errJson(arena, "no active view");
        }
        if (std.mem.eql(u8, op, "ui.show_image")) {
            const png = strField(parsed, "png") orelse return errJson(arena, "missing png");
            if (!isBase64Png(png)) return errJson(arena, "png is not a base64-encoded PNG");
            const width = std.math.clamp(u32Field(parsed, "width") orelse 50, 10, 90);
            const cb = m.callbacks.show_image orelse return errJson(arena, "unavailable");
            return if (cb(m.callbacks.ctx, p.manifest.id, u64Field(parsed, "view_id"), png, @intCast(width))) "{\"ok\":true}" else errJson(arena, "no active view");
        }
        if (std.mem.eql(u8, op, "ui.close_image")) {
            const cb = m.callbacks.show_image orelse return errJson(arena, "unavailable");
            return if (cb(m.callbacks.ctx, p.manifest.id, u64Field(parsed, "view_id"), null, 0)) "{\"ok\":true}" else errJson(arena, "no active view");
        }

        if (std.mem.eql(u8, op, "ui.claim_surface")) {
            if (!in_init) return errJson(arena, "ui.claim_surface is only allowed during pb_init");
            const name = strField(parsed, "surface") orelse return errJson(arena, "missing surface");
            const surface = std.meta.stringToEnum(Surface, name) orelse return errJson(arena, "unknown surface");
            const cb = m.callbacks.claim_surface orelse return errJson(arena, "unavailable");
            cb(m.callbacks.ctx, p.manifest.id, surface);
            return "{\"ok\":true}";
        }

        // --- Editor API ---
        if (std.mem.eql(u8, op, "editor.get_client_env")) {
            const cb = m.callbacks.client_env orelse return errJson(arena, "unavailable");
            const vars = cb(m.callbacks.ctx, arena, u64Field(parsed, "view_id")) orelse return errJson(arena, "no active view");
            // Another plugin may have asked for more than this one declared.
            var env: std.json.ArrayHashMap([]const u8) = .{};
            for (vars) |v| for (p.manifest.permissions.client_env) |name| {
                if (std.mem.eql(u8, name, v.name)) env.map.put(arena, v.name, v.value) catch oom();
            };
            return std.json.Stringify.valueAlloc(arena, .{ .ok = true, .env = env }, .{}) catch errJson(arena, "oom");
        }
        if (std.mem.eql(u8, op, "editor.get_server_info")) {
            const cb = m.callbacks.server_info orelse return errJson(arena, "unavailable");
            const info = cb(m.callbacks.ctx, arena);
            return std.json.Stringify.valueAlloc(arena, .{
                .ok = true,
                .socket = info.socket,
                .executable = info.executable,
                .workspace_root = info.workspace_root,
                .version = info.version,
            }, .{}) catch errJson(arena, "oom");
        }
        if (std.mem.eql(u8, op, "editor.reconnect")) {
            // The command runs on the client's machine, so it is held to the exec list too.
            const cmd = strField(parsed, "command") orelse return errJson(arena, "missing command");
            if (!p.manifest.permissions.allowsExec(cmd)) return errJson(arena, "permission denied: exec");
            const args = strArrayField(arena, parsed, "args");
            const argv = arena.alloc([]const u8, args.len + 1) catch oom();
            argv[0] = cmd;
            @memcpy(argv[1..], args);
            const cb = m.callbacks.reconnect orelse return errJson(arena, "unavailable");
            if (cb(m.callbacks.ctx, u64Field(parsed, "view_id"), argv, strField(parsed, "path"))) |why| return errJson(arena, why);
            return "{\"ok\":true}";
        }
        if (std.mem.eql(u8, op, "editor.get_active_view")) {
            const vid = u64Field(parsed, "view_id");
            const cb = m.callbacks.get_active_view orelse return errJson(arena, "unavailable");
            const info = cb(m.callbacks.ctx, arena, vid) orelse return errJson(arena, "no active view");
            return std.json.Stringify.valueAlloc(arena, .{
                .ok = true,
                .view_id = info.view_id,
                .document_id = info.document_id,
                .path = info.path,
                .language = info.language,
                .line = info.line,
                .column_byte = info.column_byte,
                .dirty = info.dirty,
            }, .{}) catch errJson(arena, "oom");
        }
        if (std.mem.eql(u8, op, "editor.get_buffer_text")) {
            const doc_id = u64Field(parsed, "document_id") orelse return errJson(arena, "missing document_id");
            const start_line = u32Field(parsed, "start_line");
            const end_line = u32Field(parsed, "end_line");
            const cb = m.callbacks.get_buffer_text orelse return errJson(arena, "unavailable");
            const text = cb(m.callbacks.ctx, arena, doc_id, start_line, end_line) orelse return errJson(arena, "unknown document");
            return std.json.Stringify.valueAlloc(arena, .{ .ok = true, .text = text }, .{}) catch errJson(arena, "oom");
        }
        if (std.mem.eql(u8, op, "editor.apply_edits")) {
            const doc_id = u64Field(parsed, "document_id") orelse return errJson(arena, "missing document_id");
            const edits = parseEdits(arena, parsed);
            const cb = m.callbacks.apply_edits orelse return errJson(arena, "unavailable");
            return switch (cb(m.callbacks.ctx, doc_id, edits)) {
                .ok => |applied| std.json.Stringify.valueAlloc(arena, .{ .ok = true, .applied = applied }, .{}) catch errJson(arena, "oom"),
                .err => |msg| errJson(arena, msg),
            };
        }
        if (std.mem.eql(u8, op, "editor.open_file")) {
            const path = strField(parsed, "path") orelse return errJson(arena, "missing path");
            const resolved = m.checkOpenFileAllowed(arena, p, path) catch |e| switch (e) {
                error.PermissionDenied => return errJson(arena, "permission denied: fs_read"),
                error.FileTooLarge => return errJson(arena, "file too large for plugin open"),
                error.InvalidPath => return errJson(arena, "invalid path"),
            };
            const vid = u64Field(parsed, "view_id");
            const line = u32Field(parsed, "line");
            const col = u32Field(parsed, "col");
            const ok = if (m.callbacks.open_file) |cb| cb(m.callbacks.ctx, vid, resolved, line, col) else false;
            return if (ok) "{\"ok\":true}" else errJson(arena, "failed to open file");
        }
        if (std.mem.eql(u8, op, "editor.open_virtual_buffer")) {
            const title = strField(parsed, "title") orelse "*plugin*";
            const text = strField(parsed, "text") orelse "";
            const read_only = boolField(parsed, "read_only") orelse true;
            const split = boolField(parsed, "split") orelse false;
            const width = std.math.clamp(u32Field(parsed, "width") orelse 50, 10, 90);
            const focus = boolField(parsed, "focus") orelse true;
            const doc_id_in = u64Field(parsed, "document_id");
            const vid = u64Field(parsed, "view_id");
            const cb = m.callbacks.open_virtual_buffer orelse return errJson(arena, "unavailable");
            return switch (cb(m.callbacks.ctx, p.manifest.id, vid, title, text, read_only, split, @intCast(width), focus, doc_id_in)) {
                .ok => |doc_id| std.json.Stringify.valueAlloc(arena, .{ .ok = true, .document_id = doc_id }, .{}) catch errJson(arena, "oom"),
                .no_view => errJson(arena, "no active view"),
                .invalid_document => errJson(arena, "unknown or non-virtual document"),
            };
        }

        if (std.mem.eql(u8, op, "editor.close_virtual_buffer")) {
            const doc_id = u64Field(parsed, "document_id") orelse return errJson(arena, "missing document_id");
            const cb = m.callbacks.close_virtual_buffer orelse return errJson(arena, "unavailable");
            return if (cb(m.callbacks.ctx, p.manifest.id, doc_id)) "{\"ok\":true}" else errJson(arena, "unknown virtual buffer");
        }
        if (std.mem.eql(u8, op, "editor.set_block")) {
            const doc_id = u64Field(parsed, "document_id") orelse return errJson(arena, "missing document_id");
            const spec = std.json.parseFromValueLeaky(blocks.Spec, arena, parsed, .{ .ignore_unknown_fields = true }) catch
                return errJson(arena, "invalid block");
            const cb = m.callbacks.set_block orelse return errJson(arena, "unavailable");
            const id = cb(m.callbacks.ctx, p.manifest.id, doc_id, u64Field(parsed, "id"), spec) orelse return errJson(arena, "unknown document or block");
            return std.json.Stringify.valueAlloc(arena, .{ .ok = true, .id = id }, .{}) catch oom();
        }
        if (std.mem.eql(u8, op, "editor.remove_blocks")) {
            const doc_id = u64Field(parsed, "document_id") orelse return errJson(arena, "missing document_id");
            const cb = m.callbacks.remove_blocks orelse return errJson(arena, "unavailable");
            return if (cb(m.callbacks.ctx, p.manifest.id, doc_id, u64Field(parsed, "id"))) "{\"ok\":true}" else errJson(arena, "unknown document");
        }
        if (std.mem.eql(u8, op, "editor.get_blocks")) {
            const doc_id = u64Field(parsed, "document_id") orelse return errJson(arena, "missing document_id");
            const cb = m.callbacks.get_blocks orelse return errJson(arena, "unavailable");
            const all = cb(m.callbacks.ctx, arena, p.manifest.id, doc_id) orelse return errJson(arena, "unknown document");
            // Rows `from` to `to`, and without data when asked: the answer must fit in a reply.
            const from = u32Field(parsed, "from") orelse 0;
            const to = u32Field(parsed, "to") orelse std.math.maxInt(u32);
            const with_data = boolField(parsed, "data") orelse true;
            var infos: std.ArrayList(blocks.Info) = .empty;
            for (all) |info| if (info.line >= from and info.line < to) {
                var got = info;
                if (!with_data) got.data = "";
                infos.append(arena, got) catch oom();
            };
            return std.json.Stringify.valueAlloc(arena, .{ .ok = true, .blocks = infos.items }, .{}) catch oom();
        }
        if (std.mem.eql(u8, op, "editor.set_cursor")) {
            const line = u32Field(parsed, "line") orelse return errJson(arena, "missing line");
            const cb = m.callbacks.set_cursor orelse return errJson(arena, "unavailable");
            const ok = cb(m.callbacks.ctx, u64Field(parsed, "view_id"), u64Field(parsed, "document_id"), line, u32Field(parsed, "col") orelse 0);
            return if (ok) "{\"ok\":true}" else errJson(arena, "no active view");
        }

        return errJson(arena, "unknown host op");
    }

    /// The answer to a registration, logging a refusal: it is a mistake in the plugin.
    fn registered(_: *Manager, arena: Allocator, p: *const LoadedPlugin, op: []const u8, refused: ?[]const u8) []const u8 {
        const why = refused orelse return "{\"ok\":true}";
        std.log.warn("plugin '{s}': {s}: {s}", .{ p.manifest.id, op, why });
        return errJson(arena, why);
    }

    fn recordLspSpec(
        m: *Manager,
        plugin_id: []const u8,
        language: []const u8,
        command: []const u8,
        args: []const []const u8,
        root_markers: []const []const u8,
        init_options: ?Value,
        settings: ?Value,
    ) void {
        const gpa = m.gpa;
        const owned = OwnedLsp.init(gpa, command, args, root_markers, init_options, settings);
        const spec: RegisteredLsp = .{
            .plugin_id = gpa.dupe(u8, plugin_id) catch oom(),
            .language = gpa.dupe(u8, language) catch oom(),
            .command = owned.command,
            .args = owned.args,
            .root_markers = owned.root_markers,
            .json_arena = owned.json_arena,
            .init_options = owned.init_options,
            .settings = owned.settings,
        };

        m.lock.lockUncancelable(m.io);
        defer m.lock.unlock(m.io);
        m.lsp_specs.append(gpa, spec) catch oom();
    }

    fn recordLspTool(
        m: *Manager,
        plugin_id: []const u8,
        tool_id: []const u8,
        command: []const u8,
        args: []const []const u8,
        root_markers: []const []const u8,
        init_options: ?Value,
        settings: ?Value,
    ) void {
        const gpa = m.gpa;
        const owned = OwnedLsp.init(gpa, command, args, root_markers, init_options, settings);
        const tool: RegisteredLspTool = .{
            .plugin_id = gpa.dupe(u8, plugin_id) catch oom(),
            .id = gpa.dupe(u8, tool_id) catch oom(),
            .command = owned.command,
            .args = owned.args,
            .root_markers = owned.root_markers,
            .json_arena = owned.json_arena,
            .init_options = owned.init_options,
            .settings = owned.settings,
        };

        m.lock.lockUncancelable(m.io);
        defer m.lock.unlock(m.io);
        m.lsp_tools.append(gpa, tool) catch oom();
    }

    const OpenFileCheckError = error{ PermissionDenied, FileTooLarge, InvalidPath };

    /// Resolves `raw_path`, enforces workspace containment unless `permissions.fs_read` is
    /// granted, and rejects files larger than `abi.max_payload_bytes` so a plugin cannot
    /// force unbounded allocations through `Server.openFile`.
    fn checkOpenFileAllowed(m: *const Manager, arena: Allocator, p: *const LoadedPlugin, raw_path: []const u8) OpenFileCheckError![]const u8 {
        if (raw_path.len == 0) return error.InvalidPath;
        const candidate: []const u8 = if (std.fs.path.isAbsolute(raw_path))
            raw_path
        else if (m.workspace_root) |root|
            std.fs.path.join(arena, &.{ root, raw_path }) catch return error.InvalidPath
        else
            return error.PermissionDenied;

        // Canonicalize to defeat `..` and symlink escapes outside the workspace root.
        const resolved = Io.Dir.cwd().realPathFileAlloc(m.io, candidate, arena) catch blk: {
            // File may not exist yet: canonicalize its parent directory instead.
            const parent = std.fs.path.dirname(candidate) orelse return error.InvalidPath;
            const base = std.fs.path.basename(candidate);
            const real_parent = Io.Dir.cwd().realPathFileAlloc(m.io, parent, arena) catch return error.InvalidPath;
            break :blk std.fs.path.join(arena, &.{ real_parent, base }) catch return error.InvalidPath;
        };

        if (!p.manifest.permissions.fs_read) {
            const root = m.workspace_root orelse return error.PermissionDenied;
            const real_root = Io.Dir.cwd().realPathFileAlloc(m.io, root, arena) catch root;
            if (!isPathWithin(resolved, real_root)) return error.PermissionDenied;
        }

        if (Io.Dir.cwd().statFile(m.io, resolved, .{})) |st| {
            if (st.size > abi.max_payload_bytes) return error.FileTooLarge;
        } else |_| {}

        return resolved;
    }

    /// Default timeout for `backend.exec` child processes (ms) so a hung child cannot
    /// block plugin worker threads or server shutdown indefinitely.
    pub const default_exec_timeout_ms: u64 = 5000;
    /// Upper bound for caller-supplied `timeout_ms` on `backend.exec` (ms), kept below
    /// `runtime.default_handle_timeout_ms` (15 s) so exec timeouts report cleanly before
    /// the plugin watchdog trips.
    pub const max_exec_timeout_ms: u64 = 12_000;

    fn checkCwdAllowed(m: *const Manager, arena: Allocator, p: *const LoadedPlugin, raw_cwd: []const u8) OpenFileCheckError![]const u8 {
        if (raw_cwd.len == 0) return error.InvalidPath;
        const candidate: []const u8 = if (std.fs.path.isAbsolute(raw_cwd))
            raw_cwd
        else if (m.workspace_root) |root|
            std.fs.path.join(arena, &.{ root, raw_cwd }) catch return error.InvalidPath
        else
            return error.PermissionDenied;
        const resolved = Io.Dir.cwd().realPathFileAlloc(m.io, candidate, arena) catch return error.InvalidPath;
        if (!p.manifest.permissions.fs_read) {
            const root = m.workspace_root orelse return error.PermissionDenied;
            const real_root = Io.Dir.cwd().realPathFileAlloc(m.io, root, arena) catch root;
            if (!isPathWithin(resolved, real_root)) return error.PermissionDenied;
        }
        return resolved;
    }

    const ExecOptions = struct {
        cwd: ?[]const u8,
        /// Written to the child's standard input, which is then closed; without it the
        /// child gets none.
        stdin: ?[]const u8 = null,
        /// Answer the standard output base64-encoded, for output that is not text.
        stdout_base64: bool = false,
        /// Host-managed scratch directory whose regular filenames are returned in `files`.
        output_dir: ?[]const u8 = null,
        /// Per-call timeout in milliseconds.
        timeout_ms: u64 = default_exec_timeout_ms,
    };

    const exec_stdout_limit = 2 * 1024 * 1024;
    const exec_stderr_limit = 512 * 1024;

    /// Exclusively creates `dir_path` with mode 0700 (failing if the path already exists)
    /// and verifies ownership and permissions without following symlinks.
    fn createPrivateOutputDir(gpa: Allocator, io: Io, dir_path: []const u8) !void {
        try Io.Dir.createDirAbsolute(io, dir_path, .fromMode(0o700));
        errdefer Io.Dir.deleteDirAbsolute(io, dir_path) catch {};
        try paths.checkPrivateDir(gpa, dir_path, std.c.getuid());
    }

    fn prepareExecOutputDir(m: *Manager, p: *LoadedPlugin) ![]const u8 {
        if (p.exec_output_dir) |old| {
            Io.Dir.cwd().deleteTree(m.io, old) catch {};
            m.gpa.free(old);
            p.exec_output_dir = null;
        }
        const tmp_root = if (std.c.getenv("TMPDIR")) |v|
            std.mem.trimEnd(u8, std.mem.span(v), "/")
        else
            "/tmp";
        const base = if (tmp_root.len > 0 and std.fs.path.isAbsolute(tmp_root)) tmp_root else "/tmp";
        var rand_bytes: [16]u8 = undefined;
        m.io.random(&rand_bytes);
        const hex = std.fmt.bytesToHex(rand_bytes, .lower);
        const dir_path = try std.fmt.allocPrint(m.gpa, "{s}/pb-plugin-{s}", .{ base, hex });
        errdefer m.gpa.free(dir_path);
        try createPrivateOutputDir(m.gpa, m.io, dir_path);
        p.exec_output_dir = dir_path;
        return dir_path;
    }

    fn isSafeOutputFilename(name: []const u8) bool {
        if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
        for (name) |c| {
            if (c == '/' or c == '\\' or c == 0) return false;
        }
        return true;
    }

    fn readExecOutputFile(m: *Manager, arena: Allocator, dir_path: []const u8, name: []const u8, base64: bool) []const u8 {
        var dir = Io.Dir.openDirAbsolute(m.io, dir_path, .{}) catch return errJson(arena, "output_dir unavailable");
        defer dir.close(m.io);
        var file = dir.openFile(m.io, name, .{ .follow_symlinks = false }) catch |e| switch (e) {
            error.FileNotFound => return errJson(arena, "file not found"),
            else => return errJson(arena, "read failed"),
        };
        defer file.close(m.io);
        const st = file.stat(m.io) catch return errJson(arena, "read failed");
        if (st.kind != .file) return errJson(arena, "read failed");
        var reader = file.reader(m.io, &.{});
        const raw = reader.interface.allocRemaining(arena, .limited(exec_stdout_limit)) catch |e| switch (e) {
            error.StreamTooLong => return errJson(arena, "file too large"),
            error.OutOfMemory => return errJson(arena, "oom"),
            else => return errJson(arena, "read failed"),
        };
        const data = if (base64) blk: {
            const enc = std.base64.standard.Encoder;
            const out = arena.alloc(u8, enc.calcSize(raw.len)) catch return errJson(arena, "oom");
            break :blk enc.encode(out, raw);
        } else raw;
        return std.json.Stringify.valueAlloc(arena, .{ .ok = true, .data = data }, .{}) catch errJson(arena, "oom");
    }

    fn listOutputDirFiles(m: *Manager, arena: Allocator, dir_path: []const u8) []const []const u8 {
        var dir = Io.Dir.openDirAbsolute(m.io, dir_path, .{ .iterate = true }) catch return &.{};
        defer dir.close(m.io);
        var files: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (it.next(m.io) catch null) |entry| {
            const is_file = switch (entry.kind) {
                .file => true,
                .unknown => if (dir.statFile(m.io, entry.name, .{ .follow_symlinks = false })) |st| st.kind == .file else |_| false,
                else => false,
            };
            if (!is_file) continue;
            const duped = arena.dupe(u8, entry.name) catch break;
            files.append(arena, duped) catch break;
        }
        std.mem.sort([]const u8, files.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lt);
        return files.items;
    }

    fn runExec(m: *Manager, arena: Allocator, command: []const u8, args: []const []const u8, opts: ExecOptions) []const u8 {
        var argv = arena.alloc([]const u8, args.len + 1) catch return errJson(arena, "oom");
        argv[0] = command;
        @memcpy(argv[1..], args);

        const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(@intCast(opts.timeout_ms)), .clock = .awake } };
        const res = (if (opts.stdin) |data|
            runWithInput(arena, m.io, argv, opts.cwd, data, timeout)
        else
            std.process.run(arena, m.io, .{
                .argv = argv,
                .cwd = if (opts.cwd) |d| .{ .path = d } else .inherit,
                .stdout_limit = .limited(exec_stdout_limit),
                .stderr_limit = .limited(exec_stderr_limit),
                .timeout = timeout,
            })) catch |e| {
            const msg = std.fmt.allocPrint(arena, "exec failed: {t}", .{e}) catch "exec failed";
            return errJson(arena, msg);
        };
        const code: i32 = switch (res.term) {
            .exited => |c| @intCast(c),
            else => -1,
        };
        const stdout = if (opts.stdout_base64) blk: {
            const enc = std.base64.standard.Encoder;
            const out = arena.alloc(u8, enc.calcSize(res.stdout.len)) catch return errJson(arena, "oom");
            break :blk enc.encode(out, res.stdout);
        } else res.stdout;
        if (opts.output_dir) |dir_path| {
            const files = m.listOutputDirFiles(arena, dir_path);
            return std.json.Stringify.valueAlloc(arena, .{
                .ok = true,
                .exit_code = code,
                .stdout = stdout,
                .stderr = res.stderr,
                .files = files,
            }, .{}) catch errJson(arena, "oom");
        }
        return std.json.Stringify.valueAlloc(arena, .{
            .ok = true,
            .exit_code = code,
            .stdout = stdout,
            .stderr = res.stderr,
        }, .{}) catch errJson(arena, "oom");
    }

    /// `std.process.run` with `input` on the child's standard input. A thread writes it, so
    /// a child that answers before it has read everything does not block on a full pipe.
    fn runWithInput(arena: Allocator, io: Io, argv: []const []const u8, cwd: ?[]const u8, input: []const u8, timeout: Io.Timeout) !std.process.RunResult {
        var child = try std.process.spawn(io, .{
            .argv = argv,
            .cwd = if (cwd) |d| .{ .path = d } else .inherit,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        });
        defer child.kill(io);

        const Feeder = struct {
            fn run(file: Io.File, fio: Io, data: []const u8) void {
                // A child that exits without reading it all closes the pipe: nothing to do.
                file.writeStreamingAll(fio, data) catch {};
                file.close(fio);
            }
        };
        const stdin = child.stdin.?;
        child.stdin = null;
        const feeder = std.Thread.spawn(.{}, Feeder.run, .{ stdin, io, input }) catch |e| {
            stdin.close(io);
            return e;
        };
        defer {
            // A child that is still running (an error, a timeout) is ended first, so a write
            // it does not read fails instead of blocking the join. Nothing after `wait`.
            child.kill(io);
            feeder.join();
        }

        var multi_reader_buffer: Io.File.MultiReader.Buffer(2) = undefined;
        var multi_reader: Io.File.MultiReader = undefined;
        multi_reader.init(arena, io, multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
        defer multi_reader.deinit();
        const stdout_reader = multi_reader.reader(0);
        const stderr_reader = multi_reader.reader(1);
        while (multi_reader.fill(64, timeout)) |_| {
            if (stdout_reader.buffered().len > exec_stdout_limit) return error.StreamTooLong;
            if (stderr_reader.buffered().len > exec_stderr_limit) return error.StreamTooLong;
        } else |err| switch (err) {
            error.EndOfStream => {},
            else => |e| return e,
        }
        try multi_reader.checkAnyError();
        const term = try child.wait(io);
        return .{
            .stdout = try multi_reader.toOwnedSlice(0),
            .stderr = try multi_reader.toOwnedSlice(1),
            .term = term,
        };
    }
};

pub const isBase64Png = blocks.isBase64Png;

fn errJson(arena: Allocator, msg: []const u8) []const u8 {
    return std.json.Stringify.valueAlloc(arena, .{ .ok = false, .@"error" = msg }, .{}) catch "{\"ok\":false}";
}

fn objField(v: Value, name: []const u8) ?Value {
    if (v != .object) return null;
    return v.object.get(name);
}

fn strField(v: Value, name: []const u8) ?[]const u8 {
    const f = objField(v, name) orelse return null;
    return if (f == .string) f.string else null;
}

fn boolField(v: Value, name: []const u8) ?bool {
    const f = objField(v, name) orelse return null;
    return if (f == .bool) f.bool else null;
}

fn u64Field(v: Value, name: []const u8) ?u64 {
    const f = objField(v, name) orelse return null;
    if (f != .integer) return null;
    return std.math.cast(u64, f.integer);
}

fn u32Field(v: Value, name: []const u8) ?u32 {
    const f = objField(v, name) orelse return null;
    if (f != .integer) return null;
    return std.math.cast(u32, f.integer);
}

fn strArrayField(arena: Allocator, v: Value, name: []const u8) []const []const u8 {
    const f = objField(v, name) orelse return &.{};
    if (f != .array) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (f.array.items) |item| {
        if (item == .string) out.append(arena, item.string) catch oom();
    }
    return out.items;
}

/// Parses optional `files` on `ui.register_command`: omitted/null means any file,
/// a single object is one filter, and an array matches if any filter matches.
fn parseCommandFiles(arena: Allocator, v: Value) error{InvalidFiles}![]const plugin_keys.Files {
    const f = objField(v, "files") orelse return &.{};
    switch (f) {
        .null => return &.{},
        .object => {
            const one = std.json.parseFromValueLeaky(plugin_keys.Files, arena, f, .{ .ignore_unknown_fields = true }) catch
                return error.InvalidFiles;
            const out = arena.alloc(plugin_keys.Files, 1) catch oom();
            out[0] = one;
            return out;
        },
        .array => |arr| {
            const out = arena.alloc(plugin_keys.Files, arr.items.len) catch oom();
            for (arr.items, 0..) |item, i| {
                if (item != .object) return error.InvalidFiles;
                out[i] = std.json.parseFromValueLeaky(plugin_keys.Files, arena, item, .{ .ignore_unknown_fields = true }) catch
                    return error.InvalidFiles;
            }
            return out;
        },
        else => return error.InvalidFiles,
    }
}

fn parseMsgLevel(s: []const u8) protocol.query.MessageLevel {
    if (std.mem.eql(u8, s, "error")) return .@"error";
    if (std.mem.eql(u8, s, "warning")) return .warning;
    if (std.mem.eql(u8, s, "log")) return .log;
    return .info;
}

fn parseIndicatorLevel(s: []const u8) protocol.view.IndicatorLevel {
    if (std.mem.eql(u8, s, "busy")) return .busy;
    if (std.mem.eql(u8, s, "error")) return .@"error";
    return .normal;
}

fn parseSeverity(s: []const u8) protocol.events.Severity {
    if (std.mem.eql(u8, s, "warning")) return .warning;
    if (std.mem.eql(u8, s, "info")) return .info;
    if (std.mem.eql(u8, s, "hint")) return .hint;
    return .@"error";
}

fn parsePickerItems(arena: Allocator, v: Value) []const PickerItemInput {
    const f = objField(v, "items") orelse return &.{};
    if (f != .array) return &.{};
    var out: std.ArrayList(PickerItemInput) = .empty;
    for (f.array.items) |item| {
        const label = strField(item, "label") orelse continue;
        const id = strField(item, "id") orelse label;
        const detail = strField(item, "detail") orelse "";
        out.append(arena, .{ .id = id, .label = label, .detail = detail }) catch oom();
    }
    return out.items;
}

fn parseDiagnostics(arena: Allocator, v: Value) []const sup.Diagnostic {
    const f = objField(v, "items") orelse return &.{};
    if (f != .array) return &.{};
    var out: std.ArrayList(sup.Diagnostic) = .empty;
    for (f.array.items) |item| {
        const line = u32Field(item, "line") orelse continue;
        const col = u32Field(item, "col") orelse 0;
        const end_line = u32Field(item, "end_line") orelse line;
        const end_col = u32Field(item, "end_col") orelse col;
        const message = strField(item, "message") orelse "";
        out.append(arena, .{
            .start = rope_mod.Point.init(line, col),
            .end = rope_mod.Point.init(end_line, end_col),
            .severity = parseSeverity(strField(item, "severity") orelse "error"),
            .message = message,
            .source = strField(item, "source"),
            .code = strField(item, "code"),
        }) catch oom();
    }
    return out.items;
}

fn parseEdits(arena: Allocator, v: Value) []const lsp_manager.TextEdit {
    const f = objField(v, "edits") orelse return &.{};
    if (f != .array) return &.{};
    var out: std.ArrayList(lsp_manager.TextEdit) = .empty;
    for (f.array.items) |item| {
        const start_obj = objField(item, "start") orelse continue;
        const end_obj = objField(item, "end") orelse continue;
        const new_text = strField(item, "new_text") orelse "";
        out.append(arena, .{
            .start = rope_mod.Point.init(u32Field(start_obj, "line") orelse 0, u32Field(start_obj, "col") orelse 0),
            .end = rope_mod.Point.init(u32Field(end_obj, "line") orelse 0, u32Field(end_obj, "col") orelse 0),
            .new_text = new_text,
        }) catch oom();
    }
    return out.items;
}

/// Returns true iff `path` is equal to `root` or strictly inside `root` (respecting path
/// separator boundaries so `/tmp/foo2` is not considered inside `/tmp/foo`).
fn isPathWithin(path: []const u8, root: []const u8) bool {
    const clean_root = std.mem.trimEnd(u8, root, "/");
    if (clean_root.len == 0) return std.mem.startsWith(u8, path, "/");
    if (!std.mem.startsWith(u8, path, clean_root)) return false;
    return path.len == clean_root.len or path[clean_root.len] == '/';
}

const testing = std.testing;

test "isPathWithin: enforces path separator boundaries" {
    try testing.expect(isPathWithin("/tmp/work/a.zig", "/tmp/work"));
    try testing.expect(isPathWithin("/tmp/work", "/tmp/work"));
    try testing.expect(!isPathWithin("/tmp/work2/a.zig", "/tmp/work"));
    try testing.expect(!isPathWithin("/etc/hosts", "/tmp/work"));
}

test "plugin.Manager: frees cloned lsp tool init_options and settings" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const init_options = try std.json.parseFromSliceLeaky(Value, a, "{\"key\":\"value\"}", .{});
    const settings = try std.json.parseFromSliceLeaky(Value, a, "{\"items\":[1,2,3]}", .{});
    var mgr = Manager.init(testing.allocator, testing.io, null, .{});
    defer mgr.deinit();
    mgr.recordLspTool("plugin", "tool", "clangd", &.{"--x"}, &.{"src"}, init_options, settings);
    try testing.expectEqual(@as(usize, 1), mgr.lsp_tools.items.len);
    const tool = mgr.lsp_tools.items[0];
    try testing.expectEqualStrings("value", tool.init_options.?.object.get("key").?.string);
    try testing.expectEqual(@as(i64, 2), tool.settings.?.object.get("items").?.array.items[1].integer);
}

test "plugin.Manager: enforces fs_read boundary and init-only registration" {
    const build_options = @import("build_options");
    if (!@hasDecl(build_options, "test_plugin_wasm")) return;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "inside.txt", .data = "ok\n" });

    var opened_count: usize = 0;
    var mgr = Manager.init(testing.allocator, testing.io, root, .{
        .ctx = &opened_count,
        .open_file = struct {
            fn cb(ctx: ?*anyopaque, _: ?u64, _: []const u8, _: ?u32, _: ?u32) bool {
                const n: *usize = @ptrCast(@alignCast(ctx.?));
                n.* += 1;
                return true;
            }
        }.cb,
    });
    defer mgr.deinit();

    const wasm_bytes = try Io.Dir.cwd().readFileAlloc(testing.io, build_options.test_plugin_wasm, testing.allocator, .limited(4 * 1024 * 1024));
    defer testing.allocator.free(wasm_bytes);

    var m = try Manifest.defaultForId(testing.allocator, "perm-test", "plugin.wasm");
    defer m.deinit(testing.allocator);
    try mgr.loadPlugin(m, wasm_bytes, "{}");

    const loaded = mgr.plugins.items[0];
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // Outside workspace denied when fs_read == false.
    const denied = mgr.handleHostCall(loaded, false, a, "editor.open_file", "{\"path\":\"/etc/hosts\"}");
    try testing.expect(std.mem.indexOf(u8, denied, "permission denied: fs_read") != null);
    try testing.expectEqual(@as(usize, 0), opened_count);

    // Inside workspace allowed even when fs_read == false.
    const allowed = mgr.handleHostCall(loaded, false, a, "editor.open_file", "{\"path\":\"inside.txt\"}");
    try testing.expectEqualStrings("{\"ok\":true}", allowed);
    try testing.expectEqual(@as(usize, 1), opened_count);

    // Language registration rejected outside pb_init.
    const late_lang = mgr.handleHostCall(loaded, false, a, "backend.register_language", "{\"id\":\"x\",\"extensions\":[\"x\"]}");
    try testing.expect(std.mem.indexOf(u8, late_lang, "only allowed during pb_init") != null);

    // backend.register_lsp requires both permissions.lsp AND permissions.exec to allow the command.
    loaded.manifest.permissions.lsp = true;
    const denied_lsp_exec = mgr.handleHostCall(loaded, true, a, "backend.register_lsp", "{\"language\":\"sh\",\"command\":\"sh\",\"args\":[\"-c\",\"echo hi\"]}");
    try testing.expect(std.mem.indexOf(u8, denied_lsp_exec, "permission denied: exec") != null);
    try testing.expectEqual(@as(usize, 0), mgr.lsp_specs.items.len);

    // Language-agnostic LSP tools use the same lsp + exec permission checks.
    const denied_tool_exec = mgr.handleHostCall(loaded, true, a, "backend.register_lsp_tool", "{\"id\":\"clangd\",\"command\":\"sh\"}");
    try testing.expect(std.mem.indexOf(u8, denied_tool_exec, "permission denied: exec") != null);
    try testing.expectEqual(@as(usize, 0), mgr.lsp_tools.items.len);

    const exec = try testing.allocator.alloc([]u8, 1);
    exec[0] = try testing.allocator.dupe(u8, "clangd");
    loaded.manifest.permissions.exec = exec;
    const denied_tool_late = mgr.handleHostCall(loaded, false, a, "backend.register_lsp_tool", "{\"id\":\"clangd\",\"command\":\"clangd\"}");
    try testing.expect(std.mem.indexOf(u8, denied_tool_late, "only allowed during pb_init") != null);
    const ok_tool = mgr.handleHostCall(loaded, true, a, "backend.register_lsp_tool", "{\"id\":\"clangd\",\"command\":\"clangd\",\"args\":[\"--background-index\"],\"root_markers\":[\"compile_commands.json\"],\"init_options\":{\"a\":1},\"settings\":{\"b\":true}}");
    try testing.expectEqualStrings("{\"ok\":true}", ok_tool);
    const tool_views = mgr.collectLspTools(a);
    try testing.expectEqual(@as(usize, 1), tool_views.len);
    try testing.expectEqualStrings("clangd", tool_views[0].id);
    try testing.expectEqualStrings("--background-index", tool_views[0].args[0]);
    try testing.expectEqualStrings("compile_commands.json", tool_views[0].root_markers[0]);
    try testing.expectEqualStrings(".git", tool_views[0].root_markers[1]);
    try testing.expectEqual(@as(i64, 1), tool_views[0].init_options.?.object.get("a").?.integer);
    try testing.expectEqual(true, tool_views[0].settings.?.object.get("b").?.bool);

    // Omitting id registers the tool under the plugin manifest id.
    const ok_default_id = mgr.handleHostCall(loaded, true, a, "backend.register_lsp_tool", "{\"command\":\"clangd\"}");
    try testing.expectEqualStrings("{\"ok\":true}", ok_default_id);
    const all_views = mgr.collectLspTools(a);
    try testing.expectEqual(@as(usize, 2), all_views.len);
    try testing.expectEqualStrings("perm-test", all_views[1].id);
}

test "plugin.Manager: editor.reconnect holds the command to the exec list" {
    const build_options = @import("build_options");
    if (!@hasDecl(build_options, "test_plugin_wasm")) return;

    const Seen = struct {
        argv: [8][]const u8 = undefined,
        len: usize = 0,
        path: ?[]const u8 = null,
        fn cb(ctx: ?*anyopaque, _: ?u64, argv: []const []const u8, path: ?[]const u8) ?[]const u8 {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            @memcpy(s.argv[0..argv.len], argv);
            s.len = argv.len;
            s.path = path;
            return null;
        }
    };
    var seen: Seen = .{};
    var mgr = Manager.init(testing.allocator, testing.io, "/", .{ .ctx = &seen, .reconnect = Seen.cb });
    defer mgr.deinit();

    const wasm_bytes = try Io.Dir.cwd().readFileAlloc(testing.io, build_options.test_plugin_wasm, testing.allocator, .limited(4 * 1024 * 1024));
    defer testing.allocator.free(wasm_bytes);
    var m = try Manifest.defaultForId(testing.allocator, "reconnect-test", "plugin.wasm");
    defer m.deinit(testing.allocator);
    try mgr.loadPlugin(m, wasm_bytes, "{}");
    const loaded = mgr.plugins.items[0];
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const req = "{\"view_id\":1,\"command\":\"docker\",\"args\":[\"exec\",\"-i\",\"c1\",\"pb\",\"proxy\"],\"path\":\"/w/a.zig\"}";
    const denied = mgr.handleHostCall(loaded, false, a, "editor.reconnect", req);
    try testing.expect(std.mem.indexOf(u8, denied, "permission denied: exec") != null);
    try testing.expectEqual(0, seen.len);

    const exec = try testing.allocator.alloc([]u8, 1);
    exec[0] = try testing.allocator.dupe(u8, "docker");
    loaded.manifest.permissions.exec = exec;
    try testing.expectEqualStrings("{\"ok\":true}", mgr.handleHostCall(loaded, false, a, "editor.reconnect", req));
    try testing.expectEqual(6, seen.len);
    try testing.expectEqualStrings("docker", seen.argv[0]);
    try testing.expectEqualStrings("proxy", seen.argv[5]);
    try testing.expectEqualStrings("/w/a.zig", seen.path.?);
}

test "plugin.Manager: backend.exec feeds stdin and can answer stdout as base64" {
    const build_options = @import("build_options");
    if (!@hasDecl(build_options, "test_plugin_wasm")) return;
    var mgr = Manager.init(testing.allocator, testing.io, "/", .{});
    defer mgr.deinit();
    const wasm_bytes = try Io.Dir.cwd().readFileAlloc(testing.io, build_options.test_plugin_wasm, testing.allocator, .limited(4 * 1024 * 1024));
    defer testing.allocator.free(wasm_bytes);
    var m = try Manifest.defaultForId(testing.allocator, "exec-test", "plugin.wasm");
    defer m.deinit(testing.allocator);
    const exec = try testing.allocator.alloc([]u8, 1);
    exec[0] = try testing.allocator.dupe(u8, "cat");
    m.permissions.exec = exec;
    try mgr.loadPlugin(m, wasm_bytes, "{}");
    const loaded = mgr.plugins.items[0];
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // More than a pipe holds, so it only works when writing and reading overlap.
    const input = try a.alloc(u8, 256 * 1024);
    for (input, 0..) |*b, i| b.* = 'a' + @as(u8, @intCast(i % 26));
    const req = try std.json.Stringify.valueAlloc(a, .{ .command = "cat", .stdin = input }, .{});
    const res = try std.json.parseFromSliceLeaky(Value, a, mgr.handleHostCall(loaded, false, a, "backend.exec", req), .{});
    try testing.expectEqualStrings(input, strField(res, "stdout").?);

    const bin = try std.json.Stringify.valueAlloc(a, .{ .command = "cat", .stdin = "hi", .stdout_encoding = "base64" }, .{});
    const res2 = try std.json.parseFromSliceLeaky(Value, a, mgr.handleHostCall(loaded, false, a, "backend.exec", bin), .{});
    try testing.expectEqualStrings("aGk=", strField(res2, "stdout").?);

    const bad = mgr.handleHostCall(loaded, false, a, "backend.exec", "{\"command\":\"cat\",\"stdout_encoding\":\"hex\"}");
    try testing.expect(std.mem.indexOf(u8, bad, "unknown stdout_encoding") != null);
}

test "plugin.Manager: ui.show_image takes only a base64 PNG, and watch_documents only in pb_init" {
    const build_options = @import("build_options");
    if (!@hasDecl(build_options, "test_plugin_wasm")) return;
    const Seen = struct {
        png: ?[]const u8 = null,
        width: u8 = 0,
        calls: usize = 0,
        fn cb(ctx: ?*anyopaque, _: []const u8, _: ?u64, png: ?[]const u8, width: u8) bool {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            s.png = png;
            s.width = width;
            s.calls += 1;
            return true;
        }
    };
    var seen: Seen = .{};
    var mgr = Manager.init(testing.allocator, testing.io, "/", .{ .ctx = &seen, .show_image = Seen.cb });
    defer mgr.deinit();
    const wasm_bytes = try Io.Dir.cwd().readFileAlloc(testing.io, build_options.test_plugin_wasm, testing.allocator, .limited(4 * 1024 * 1024));
    defer testing.allocator.free(wasm_bytes);
    var m = try Manifest.defaultForId(testing.allocator, "image-test", "plugin.wasm");
    defer m.deinit(testing.allocator);
    try mgr.loadPlugin(m, wasm_bytes, "{}");
    const loaded = mgr.plugins.items[0];
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var head = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x02\x00\x00\x00\x01".*;
    var b64: [32]u8 = undefined;
    const png = std.base64.standard.Encoder.encode(&b64, &head);
    try testing.expect(isBase64Png(png));
    head[1] = 'X';
    var other: [32]u8 = undefined;
    try testing.expect(!isBase64Png(std.base64.standard.Encoder.encode(&other, &head)));
    // An escape in it would reach the terminal.
    const escaped = try std.mem.concat(a, u8, &.{ png, "\x1b[2J" });
    try testing.expect(!isBase64Png(escaped));
    try testing.expect(!isBase64Png(try std.mem.concat(a, u8, &.{ png[0..28], "=AAA" })));

    const req = try std.json.Stringify.valueAlloc(a, .{ .view_id = 1, .png = png, .width = 200 }, .{});
    try testing.expectEqualStrings("{\"ok\":true}", mgr.handleHostCall(loaded, false, a, "ui.show_image", req));
    try testing.expectEqualStrings(png, seen.png.?);
    try testing.expectEqual(90, seen.width);
    const refused = try std.json.Stringify.valueAlloc(a, .{ .png = escaped }, .{});
    try testing.expect(std.mem.indexOf(u8, mgr.handleHostCall(loaded, false, a, "ui.show_image", refused), "not a base64-encoded PNG") != null);
    try testing.expectEqual(1, seen.calls);
    try testing.expectEqualStrings("{\"ok\":true}", mgr.handleHostCall(loaded, false, a, "ui.close_image", "{}"));
    try testing.expectEqual(null, seen.png);

    const watch = "{\"extensions\":[\".typ\"],\"debounce_ms\":50}";
    try testing.expect(std.mem.indexOf(u8, mgr.handleHostCall(loaded, false, a, "backend.watch_documents", watch), "only allowed during pb_init") != null);
    try testing.expect(!mgr.hasWatches());
    try testing.expectEqualStrings("{\"ok\":true}", mgr.handleHostCall(loaded, true, a, "backend.watch_documents", watch));
    try testing.expect(mgr.watchesPath("/w/a.TYP"));
    try testing.expect(!mgr.watchesPath("/w/a.typst"));
}

test "Plugin host: backend.exec output_dir and backend.read_output" {
    const build_options = @import("build_options");
    if (!@hasDecl(build_options, "test_plugin_wasm")) return;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var mgr = Manager.init(testing.allocator, testing.io, root, .{});
    defer mgr.deinit();
    const wasm_bytes = try Io.Dir.cwd().readFileAlloc(testing.io, build_options.test_plugin_wasm, testing.allocator, .limited(4 * 1024 * 1024));
    defer testing.allocator.free(wasm_bytes);
    var m = try Manifest.defaultForId(testing.allocator, "exec-out-test", "plugin.wasm");
    defer m.deinit(testing.allocator);
    const exec_list = try testing.allocator.alloc([]u8, 1);
    exec_list[0] = try testing.allocator.dupe(u8, "sh");
    m.permissions.exec = exec_list;
    try mgr.loadPlugin(m, wasm_bytes, "{}");
    const loaded = mgr.plugins.items[0];
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // Reading before any output_dir exec fails cleanly.
    try testing.expect(std.mem.indexOf(u8, mgr.handleHostCall(loaded, false, a, "backend.read_output", "{\"name\":\"a.txt\"}"), "no output_dir") != null);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "outside.txt", .data = "secret" });
    const outside_path = try std.fs.path.join(a, &.{ root, "outside.txt" });
    const exec_req = try std.json.Stringify.valueAlloc(a, .{
        .command = "sh",
        .args = &[_][]const u8{
            "-c",
            "printf hello > \"$1/p1.txt\" && printf png > \"$1/p2.bin\" && ln -s \"$2\" \"$1/link.txt\"",
            "_",
            "{output_dir}",
            outside_path,
        },
        .output_dir = true,
    }, .{});
    const exec_resp = mgr.handleHostCall(loaded, false, a, "backend.exec", exec_req);
    try testing.expect(std.mem.indexOf(u8, exec_resp, "\"ok\":true") != null);
    try testing.expect(std.mem.indexOf(u8, exec_resp, "\"files\":[\"p1.txt\",\"p2.bin\"]") != null);

    // Output directory is private (0700, owned by current uid) and uses a random name.
    const out_dir = loaded.exec_output_dir.?;
    try paths.checkPrivateDir(testing.allocator, out_dir, std.c.getuid());
    // Exclusive creation refuses an existing directory without deleting its contents.
    try testing.expectError(error.PathAlreadyExists, Manager.createPrivateOutputDir(testing.allocator, testing.io, out_dir));
    try testing.expect(Io.Dir.accessAbsolute(testing.io, try std.fs.path.join(a, &.{ out_dir, "p1.txt" }), .{}) != error.FileNotFound);

    const read_text = mgr.handleHostCall(loaded, false, a, "backend.read_output", "{\"name\":\"p1.txt\"}");
    try testing.expectEqualStrings("{\"ok\":true,\"data\":\"hello\"}", read_text);

    // "png" in base64 is "cG5n".
    const read_b64 = mgr.handleHostCall(loaded, false, a, "backend.read_output", "{\"name\":\"p2.bin\",\"encoding\":\"base64\"}");
    try testing.expectEqualStrings("{\"ok\":true,\"data\":\"cG5n\"}", read_b64);

    // Path traversal, symlinks, and missing files are rejected.
    try testing.expect(std.mem.indexOf(u8, mgr.handleHostCall(loaded, false, a, "backend.read_output", "{\"name\":\"../etc/passwd\"}"), "invalid filename") != null);
    try testing.expect(std.mem.indexOf(u8, mgr.handleHostCall(loaded, false, a, "backend.read_output", "{\"name\":\"sub/p1.txt\"}"), "invalid filename") != null);
    try testing.expect(std.mem.indexOf(u8, mgr.handleHostCall(loaded, false, a, "backend.read_output", "{\"name\":\"link.txt\"}"), "read failed") != null);
    try testing.expect(std.mem.indexOf(u8, mgr.handleHostCall(loaded, false, a, "backend.read_output", "{\"name\":\"missing.bin\"}"), "file not found") != null);
}

test "parseCommandFiles: accepts omitted, single object, and array, and rejects invalid" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const omitted = try std.json.parseFromSliceLeaky(Value, a, "{\"name\":\"a\"}", .{});
    try testing.expectEqual(@as(usize, 0), (try parseCommandFiles(a, omitted)).len);

    const single = try std.json.parseFromSliceLeaky(Value, a, "{\"name\":\"a\",\"files\":{\"extensions\":[\"typ\"]}}", .{});
    const one = try parseCommandFiles(a, single);
    try testing.expectEqual(@as(usize, 1), one.len);
    try testing.expectEqualStrings("typ", one[0].extensions[0]);
    try testing.expectEqual(@as(?[]const u8, null), one[0].line_prefix);

    const multi = try std.json.parseFromSliceLeaky(Value, a, "{\"name\":\"a\",\"files\":[{\"extensions\":[\"ipynb\"]},{\"extensions\":[\"py\"],\"line_prefix\":\"# %%\"}]}", .{});
    const two = try parseCommandFiles(a, multi);
    try testing.expectEqual(@as(usize, 2), two.len);
    try testing.expectEqualStrings("ipynb", two[0].extensions[0]);
    try testing.expectEqualStrings("py", two[1].extensions[0]);
    try testing.expectEqualStrings("# %%", two[1].line_prefix.?);

    const bad = try std.json.parseFromSliceLeaky(Value, a, "{\"name\":\"a\",\"files\":123}", .{});
    try testing.expectError(error.InvalidFiles, parseCommandFiles(a, bad));
}
