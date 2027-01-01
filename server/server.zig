//! The headless workspace server: documents, the views attached to them, prompts (`:`, `/`),
//! outside writes, and the incremental `ViewDiff`s each view is sent. It owns the documents,
//! views, prompts, capture buffer and language-server state. The built-in language servers
//! of `config.zig` run with their defaults, and captured shell commands stream into their
//! read-only buffer. Queries leave the server as `QueryJob`s, which `services.zig` answers
//! off its lock.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const view_ = @import("../protocol/view.zig");
const input = @import("../protocol/input.zig");
const layout = @import("../protocol/layout.zig");
const ViewId = view_.ViewId;
const DocumentId = view_.DocumentId;
const ServerMessage = view_.ServerMessage;
const ClientMessage = view_.ClientMessage;
const ViewDiff = view_.ViewDiff;
const VisibleLine = view_.VisibleLine;
const clone = @import("../protocol/clone.zig");
const command = @import("../core/command.zig");
const Command = command.Command;
const DialectKind = command.DialectKind;
const Dialect = @import("../core/dialect/dialect.zig").Dialect;
const DialectMenu = @import("../core/dialect/dialect.zig").Menu;
const document_ = @import("../core/document.zig");
const document = document_;
const Document = document.Document;
const ViewContext = document.ViewContext;
const RegisterBank = document.RegisterBank;
const syntax = @import("../core/syntax/syntax.zig");
const ts = @import("../core/syntax/ts.zig");
const LanguageId = syntax.LanguageId;
const query_ = @import("../protocol/query.zig");
const events = @import("../protocol/events.zig");
const services = @import("services.zig");
const chars = @import("../unicode/chars.zig");
const cmdline = @import("cmdline.zig");
const viewport = @import("viewport.zig");
const blocks_ = @import("blocks.zig");
const cells_ = @import("cells.zig");
const plugin_keys = @import("plugin_keys.zig");
const plugin_host = @import("../plugin/host.zig");
const line_ops = @import("line_ops.zig");
const rope_types = @import("../rope/types.zig");
const rope_mod = @import("../rope/rope.zig");
const nav = @import("nav.zig");
const hover_ = @import("hover.zig");
const clipboard = @import("clipboard.zig");
const substitute = @import("substitute.zig");
const core_search = @import("../core/search.zig");
const SelectionRange = @import("../core/selection.zig").SelectionRange;
const fuzzyScore = @import("../index/names.zig").fuzzyScore;
const lsp_sync = @import("lsp_sync.zig");
const server_config = @import("config.zig");
const capture = @import("capture.zig");
const lang_registry = @import("lang_registry.zig");
const icon_themes = @import("icon_themes.zig");
const editor_settings = @import("editor_settings.zig");
const editorconfig = @import("editorconfig.zig");
const width_ = @import("../protocol/width.zig");
const sup = @import("../lsp/supervisor.zig");
const lsp_manager = @import("../lsp/manager.zig");

/// Makes each atomic-save temporary name unique within the process.
var save_counter: std.atomic.Value(u64) = .init(0);

/// The settings the server runs with: Rust's `EditorConfig::default()` for what this port
/// covers.
pub const Config = struct {
    dialect: DialectKind = .helix,
    /// `editor`: what documents are edited and saved with, unless their language or their
    /// `.editorconfig` says otherwise.
    editor: editor_settings.Settings = .{},
    /// `languages.<language>`: overrides of `editor`.
    languages: []const editor_settings.LanguageOverride = &.{},
    /// Lay files' `.editorconfig` settings over the rest (`editor.editorconfig`).
    editorconfig: bool = false,
    /// Rows kept between the cursor and the view's edges (`editor.scrolloff`).
    scrolloff: u16 = 0,
    /// Clicks and the wheel move the cursor and scroll (`editor.mouse`).
    mouse: bool = false,
    /// `path:line[:col]` in the file picker and `:e` opens the file there (`editor.path_line`).
    path_line: bool = true,
    /// Drawn at the start of continuation rows (`ui.wrap_indicator`).
    wrap_indicator: editor_settings.Glyph = .{},
    /// What whitespace is drawn as (`ui.whitespace`).
    whitespace: editor_settings.Whitespace = .{},
    /// How `+` and `*` reach the system clipboard (`editor.clipboard`).
    clipboard: clipboard.Mode = .auto,
    /// The clipboard command found on the server's machine, for `.auto`.
    clipboard_provider: ?clipboard.Provider = null,
    syntax: syntax.SyntaxOptions = .{},
    line_numbers: bool = true,
    relative_line_numbers: bool = false,
    statusline: bool = true,
    tab_bar: bool = false,
    breadcrumb: bool = false,
    /// Pickers show what the selected item points at (`ui.picker_preview`).
    picker_preview: bool = true,
    /// The icon theme pickers use (`icon_theme`); null picks the first registered one.
    icon_theme: ?[]const u8 = null,
    /// Rows of picker items shown at most (`ui.picker_rows`).
    picker_rows: u16 = nav.default_picker_rows,
    /// While a key sequence waits (after space), list what the next key can do
    /// (`ui.key_hints`). Independent of the dialect.
    key_hints: bool = true,
    syntax_colors: bool = true,
    /// Merge what other programs write into open files (`external.watch`).
    watch: bool = true,
    /// How long the watcher waits for a burst of file events to end (`external.debounce_ms`).
    debounce_ms: u16 = 20,
    /// Accept command captures (`capture.enabled`).
    capture_enabled: bool = true,
    /// Records kept (`capture.max_records`).
    capture_max_records: u32 = 1000,
    /// Bytes kept across all records (`capture.max_bytes`).
    capture_max_bytes: u64 = 64 << 20,
    /// Index the workspace (`index.enabled`); read once, when the server starts.
    index_enabled: bool = true,
    /// Globs the index skips (`index.exclude`).
    index_exclude: []const []const u8 = &.{},
    /// Index threads (`index.threads`); 0 for logical cores minus one.
    index_threads: u16 = 0,
    /// The language servers to run (`config.resolveServers`); none starts nothing.
    lsp_specs: []const sup.ServerSpec = &.{},
    /// Languages selecting plugin-registered LSP tools (`lsp.servers.<language> = "clangd"`).
    lsp_server_refs: []const server_config.LspServerRef = &.{},
    /// Per-tool overrides (`lsp.tools.<tool>`) applied when resolving `lsp_server_refs`.
    lsp_tools: []const server_config.LspTool = &.{},
    /// Language-server timeout (`lsp.timeout_ms`).
    lsp_timeout_ms: u32 = 2000,
    /// Restarts before a server is given up (`lsp.max_restarts`).
    lsp_max_restarts: u32 = 5,
    /// Runs `:command`-style bindings before the editor sees a key (`keymap`).
    keymap: server_config.Keymap = .{},
    /// Cell style overrides for the client (`theme`).
    theme: view_.ThemeWireSpec = .{},
    /// `theme.mode`: light, dark or system; null for one static theme.
    theme_mode: ?view_.ThemeMode = null,
    /// `theme.light` / `theme.dark`: the themes for the two terminal appearances.
    theme_light: ?view_.ThemeWireSpec = null,
    theme_dark: ?view_.ThemeWireSpec = null,

    pub fn layoutOptions(c: Config) layout.LayoutOptions {
        return .{
            .line_numbers = c.line_numbers,
            .relative_line_numbers = c.relative_line_numbers,
            .statusline = c.statusline,
            .tab_width = c.editor.tab_width,
            .tab_bar = c.tab_bar,
            .breadcrumb = c.breadcrumb,
        };
    }

    /// Columns the wrap indicator takes.
    pub fn wrapIndent(c: *const Config) u16 {
        return @intCast(@min(width_.strWidth(c.wrap_indicator.slice(), 1), std.math.maxInt(u16)));
    }

    pub fn clientSpec(c: *const Config) view_.ClientConfigSpec {
        const display: view_.DisplaySpec = .{
            .wrap_indicator = c.wrap_indicator.opt(),
            .whitespace_tab = c.whitespace.tab.opt(),
            .whitespace_space = c.whitespace.space.opt(),
            .whitespace_trailing = c.whitespace.trailing.opt(),
            .whitespace_eol = c.whitespace.eol.opt(),
            .mouse = if (c.mouse) true else null,
        };
        return .{
            .layout = c.layoutOptions(),
            .syntax_colors = c.syntax_colors,
            .theme = c.theme,
            .display = if (std.meta.eql(display, view_.DisplaySpec{})) null else display,
            .theme_mode = c.theme_mode,
            .theme_light = c.theme_light,
            .theme_dark = c.theme_dark,
        };
    }
};

const ManagedDocument = struct {
    id: DocumentId,
    /// Canonical; owned.
    path: ?[]u8,
    /// Owned.
    title: []u8,
    doc: Document,
    /// Bumped whenever the server syncs `doc` with its file (a save or an ingested write).
    disk_generation: u64 = 0,
    /// Whether `doc`'s disk snapshot is the content of `path`: false for a scratch buffer and
    /// after `:w <other path>` until the first save there, so that neither the watcher nor a
    /// save merges an unrelated file into the buffer.
    disk_synced: bool,
    /// Rejects edits.
    read_only: bool = false,
    /// Its file had no write permission when it was opened: edits are allowed, but a save
    /// would fail, so the views say so (Vim's `[readonly]`).
    write_protected: bool = false,
    /// What the language servers reported, anchored in `doc`'s text.
    diagnostics: std.ArrayList(lsp_sync.StoredDiagnostic) = .empty,
    /// What it is edited and saved with (`Server.applySettings`).
    settings: editor_settings.Settings = .{},
    /// The line endings and byte order mark its file had, which a save writes back.
    encoding: editor_settings.Encoding = .{},
    /// What plugins show under its lines.
    blocks: blocks_.Blocks = .{},
    /// The plugin that created this virtual buffer (`editor.open_virtual_buffer`), if any (owned).
    owner_plugin: ?[]u8 = null,
    /// Blocks its format writes to the file changed since the last save.
    blocks_dirty: bool = false,
    /// Its format could not read the file: the buffer holds the file's own text, and is
    /// saved as it is.
    raw: bool = false,
    /// The formatted file as last read or written: it tells an outside write from our own,
    /// and gives a save what the buffer does not hold (metadata), whatever path it saves to.
    file_text: []u8 = &.{},

    fn setFileText(m: *ManagedDocument, gpa: Allocator, text: []const u8) void {
        gpa.free(m.file_text);
        m.file_text = gpa.dupe(u8, text) catch oom();
    }

    fn isDirty(m: *const ManagedDocument) bool {
        return m.blocks_dirty or m.doc.isDirty();
    }
};

/// A directory the file watcher should start or stop observing (the path is owned by the
/// server until `takeWatchChanges` hands it over).
pub const WatchChange = union(enum) {
    watch: []u8,
    unwatch: []u8,

    pub fn path(c: WatchChange) []u8 {
        return switch (c) {
            inline else => |p| p,
        };
    }
};

/// The open document a changed path maps to, as `diskWatchTarget` saw it. `generation` lets
/// `ingestDiskChange` drop a read that a save or another ingest overtook in the meantime.
pub const DiskWatchTarget = struct {
    document_id: DocumentId,
    generation: u64,
};

const PromptKind = enum {
    command,
    search_forward,
    search_backward,
    select_regex,
    split_regex,

    fn prefix(k: PromptKind) []const u8 {
        return switch (k) {
            .command => ":",
            .search_forward => "/",
            .search_backward => "?",
            .select_regex => "select:",
            .split_regex => "split:",
        };
    }
};

const Prompt = struct {
    kind: PromptKind,
    input: std.ArrayList(u8) = .empty,
    cursor_byte: usize = 0,
    /// While `Tab` or an arrow cycles the `:` completions: the word they complete (owned) and the one
    /// in the input.
    cycle: ?struct { stem: []u8, index: u32 } = null,

    fn deinit(p: *Prompt, gpa: Allocator) void {
        p.input.deinit(gpa);
        p.endCycle(gpa);
    }

    fn endCycle(p: *Prompt, gpa: Allocator) void {
        if (p.cycle) |c| gpa.free(c.stem);
        p.cycle = null;
    }

    /// The word the `:` prompt completes, or null when nothing is being completed.
    fn completionWord(p: *const Prompt) ?[]const u8 {
        if (p.kind != .command) return null;
        return if (p.cycle) |c| c.stem else cmdline.stem(p.input.items);
    }

    /// What the input offers to complete to, best first.
    fn completions(p: *const Prompt, arena: Allocator, extra: []const cmdline.Command) []const view_.PickerItem {
        const word = p.completionWord() orelse return &.{};
        return cmdline.completeWithExtra(arena, word, extra);
    }

    /// `Tab` or Down (`back`: `Shift-Tab` or Up): puts the next (previous) completion in the input.
    fn cycleCompletion(p: *Prompt, gpa: Allocator, arena: Allocator, back: bool, extra: []const cmdline.Command) void {
        const items = p.completions(arena, extra);
        if (items.len == 0) return;
        const n: u32 = @intCast(items.len);
        if (p.cycle) |*c| {
            c.index = if (back) (c.index + n - 1) % n else (c.index + 1) % n;
        } else {
            p.cycle = .{ .stem = gpa.dupe(u8, p.input.items) catch oom(), .index = if (back) n - 1 else 0 };
        }
        p.input.clearRetainingCapacity();
        p.input.appendSlice(gpa, items[p.cycle.?.index].label) catch oom();
        p.cursor_byte = p.input.items.len;
    }
};

/// What a view was last sent (owned).
const Sent = struct {
    lines: []const VisibleLine,
    title: []u8,
};

/// One completion entry the server keeps, including what accepting it inserts.
const CompletionItem = struct {
    label: []const u8,
    detail: []const u8,
    documentation: []const u8,
    insert_text: []const u8,
};

/// The code completion menu a view is showing. Owns its strings.
const Completion = struct {
    anchor: view_.TextPoint,
    items: []CompletionItem,
    selected: u32 = 0,

    fn deinit(c: *Completion, gpa: Allocator) void {
        for (c.items) |it| {
            gpa.free(it.label);
            gpa.free(it.detail);
            gpa.free(it.documentation);
            gpa.free(it.insert_text);
        }
        gpa.free(c.items);
    }
};

/// A surface a plugin can claim (`ui.claim_surface`) to open in a window of its own:
/// a view's picker, popup, side image (`ui.show_image`), or split virtual buffer.
pub const Surface = enum { picker, popup, image, split };

/// Where the view's client would draw a popup, for a plugin placing its window there: the
/// anchor's cell on the view's screen, the screen's size, and the cells the popup's text
/// takes as a float no wider than that screen (one column of margin each side, its long
/// lines word-wrapped; see `layout.popupFloatSize`).
pub const SurfacePlacement = struct {
    anchor: struct { row: u16, col: u16 },
    view_size: view_.ViewportSize,
    content: view_.ViewportSize,
};

/// Where a view's open overlay is drawn.
const SurfaceState = enum {
    /// By the view's own client.
    in_view,
    /// Nowhere yet: the claiming plugin was asked to open a window for it.
    asked,
    /// By the client attached as its `Float`.
    floating,
};

/// A client showing the overlay of another view (`attach_view.float_of`). It has no document
/// and is not in `Server.views`, so nothing that walks the views takes it for an editor.
const Float = struct {
    parent: ViewId,
    size: view_.ViewportSize,
    ack_seq: u64 = 0,
    revision: u64 = 0,
    /// First line of a popup shown.
    scroll: u32 = 0,
};

/// The image a plugin shows beside a view (`ui.show_image`). It is drawn by the view's own
/// client, beside the text, or by a client attached as its window (`attach_view.image_of`).
const ViewImage = struct {
    /// Owned.
    png_base64: []u8,
    width_percent: u8,
    /// The plugin that showed it, told when its window closes (owned).
    plugin_id: []u8,
    state: SurfaceState,
    /// Tells one showing of an image from the next, among the tokens of overlays.
    token: u64 = 0,
    /// The client drawing it, when `state` is `floating`.
    window: ?ViewId = null,

    fn deinit(img: ViewImage, gpa: Allocator) void {
        gpa.free(img.png_base64);
        gpa.free(img.plugin_id);
    }
};

const ViewSession = struct {
    id: ViewId,
    document_id: DocumentId,
    ctx: ViewContext,
    dialect_kind: DialectKind,
    dialect: Dialect,
    size: view_.ViewportSize,
    scroll: viewport.Scroll = .{},
    /// The row the cursor was last left on in a document shown as cells.
    cell_row: u32 = 0,
    revision: u64 = 0,
    ack_seq: u64 = 0,
    sent: ?Sent = null,
    prompt: ?Prompt = null,
    completion: ?Completion = null,
    nav: nav.NavState,
    /// Keys typed that may start a `keymap` binding.
    keys_pending: std.ArrayList(input.KeyEvent) = .empty,
    /// The plugin mode on top of normal mode, in the buffer it was entered in.
    plugin_mode: ?struct { mode: *const plugin_keys.Mode, document_id: DocumentId } = null,
    /// Owned.
    status_message: ?[]u8 = null,
    /// The first and last row of the last visual selection a command line was opened on
    /// (`'<` and `'>`).
    last_visual: ?[2]u32 = null,
    /// Where the cursor was in each buffer this view left, to come back there.
    last_points: std.AutoHashMapUnmanaged(DocumentId, rope_types.Point) = .empty,
    /// The buffers this view showed, least recently first (the current one not included).
    mru: std.ArrayList(DocumentId) = .empty,
    /// The overlay that was open when the last diff was built, and where it is drawn.
    surface: ?Surface = null,
    surface_state: SurfaceState = .in_view,
    /// Tells one opening of an overlay from the next.
    surface_token: u64 = 0,
    /// The image beside the view.
    image: ?ViewImage = null,
    /// A virtual buffer waiting for a split window (`Surface.split`) to attach to it.
    pending_split: ?struct {
        token: u64,
        doc_id: DocumentId,
        initial_cursor: ?rope_types.Point = null,
    } = null,
    /// Virtual buffer this view was created as a dedicated split pane for (by consuming
    /// another view's `pending_split`). Closing that virtual buffer detaches this view.
    dedicated_split_doc: ?DocumentId = null,
    /// The client's environment variables plugins asked for (owned).
    env: []const view_.EnvVar = &.{},
    /// Whether the client's terminal draws images (`ClientMessage.graphics`): blocks' images
    /// take their rows only then.
    graphics: bool = true,
    /// The blocks' images the client was sent (`ServerMessage.block_image`), by id.
    sent_images: std.AutoHashMapUnmanaged(u64, void) = .empty,
};

pub const Broadcast = struct { view_id: ViewId, msg: ServerMessage };

/// A query to answer off the server's lock (Rust's `Job::Query`), with what it needs of the
/// open documents. Owns everything it holds; `destroy` frees it.
pub const QueryJob = struct {
    arena_state: std.heap.ArenaAllocator,
    id: u64,
    query: query_.Query,
    ctx: services.QueryContext,

    pub fn destroy(j: *QueryJob, gpa: Allocator) void {
        for (j.ctx.docs) |d| {
            var rope = d.rope;
            rope.deinit(gpa);
        }
        j.arena_state.deinit();
        gpa.destroy(j);
    }
};

/// What a view asked for (Rust's `ViewRequest`), from `services`.
pub const ViewRequest = services.ViewRequest;

/// A view's navigation request (Rust's `Job::View`): the answer goes to
/// `Server.finishViewQuery`. Owns everything it holds.
pub const ViewJob = struct {
    arena_state: std.heap.ArenaAllocator,
    view: ViewId,
    token: u64,
    request: ViewRequest,
    ctx: services.QueryContext,

    pub fn destroy(j: *ViewJob, gpa: Allocator) void {
        for (j.ctx.docs) |d| {
            var rope = d.rope;
            rope.deinit(gpa);
        }
        j.arena_state.deinit();
        gpa.destroy(j);
    }
};

/// A raw request passed through to the language server of `path` (Rust's `Job::Lsp`); the
/// answer goes back as `lsp_response`. Owns its copy of the parameters.
pub const LspJob = struct {
    arena_state: std.heap.ArenaAllocator,
    id: u64,
    path: []const u8,
    method: []const u8,
    params: std.json.Value,

    pub fn destroy(j: *LspJob, gpa: Allocator) void {
        j.arena_state.deinit();
        gpa.destroy(j);
    }
};

/// A plugin-registered `:` command. Owned by `Server`.
pub const PluginCommand = struct {
    pub const FileFilter = struct {
        extensions: [][]u8,
        line_prefix: ?[]u8,

        fn deinit(f: *FileFilter, gpa: Allocator) void {
            for (f.extensions) |ext| gpa.free(ext);
            gpa.free(f.extensions);
            if (f.line_prefix) |p| gpa.free(p);
        }
    };

    plugin_id: []u8,
    name: []u8,
    detail: []u8,
    /// When non-empty, the command is only offered and allowed on buffers matching one of
    /// these filters (or virtual buffers owned by `plugin_id`).
    files: []FileFilter = &.{},

    fn deinit(c: *PluginCommand, gpa: Allocator) void {
        gpa.free(c.plugin_id);
        gpa.free(c.name);
        gpa.free(c.detail);
        for (c.files) |*f| f.deinit(gpa);
        gpa.free(c.files);
    }

    fn matchesDocument(c: *const PluginCommand, m: *const ManagedDocument) bool {
        return c.matchesDocumentWithCache(m, null, null);
    }

    fn matchesDocumentWithCache(
        c: *const PluginCommand,
        m: *const ManagedDocument,
        arena: ?Allocator,
        prefix_cache: ?*std.StringHashMapUnmanaged(bool),
    ) bool {
        if (c.files.len == 0) return true;
        if (m.owner_plugin) |owner| {
            if (std.mem.eql(u8, owner, c.plugin_id)) return true;
        }
        const buf: plugin_keys.Buffer = .{ .path = m.path, .rope = m.doc.rope() };
        for (c.files) |*f| {
            if (!buf.matchesExtensions(f.extensions)) continue;
            const prefix = f.line_prefix orelse return true;
            if (prefix_cache) |cache| {
                const gop = cache.getOrPut(arena.?, prefix) catch oom();
                if (!gop.found_existing) gop.value_ptr.* = buf.hasLinePrefix(prefix);
                if (gop.value_ptr.*) return true;
            } else if (buf.hasLinePrefix(prefix)) {
                return true;
            }
        }
        return false;
    }

    fn unavailableMessage(c: *const PluginCommand, arena: Allocator) []const u8 {
        var buf: std.ArrayList(u8) = .empty;
        buf.appendSlice(arena, ":") catch oom();
        buf.appendSlice(arena, c.name) catch oom();
        buf.appendSlice(arena, " is only available for ") catch oom();
        var count: usize = 0;
        var has_ext = false;
        for (c.files) |f| {
            if (f.extensions.len > 0) {
                has_ext = true;
                for (f.extensions) |ext| {
                    if (count > 0) buf.appendSlice(arena, ", ") catch oom();
                    buf.append(arena, '.') catch oom();
                    buf.appendSlice(arena, ext) catch oom();
                    if (f.line_prefix) |prefix| {
                        buf.appendSlice(arena, " (") catch oom();
                        buf.appendSlice(arena, prefix) catch oom();
                        buf.append(arena, ')') catch oom();
                    }
                    count += 1;
                }
            } else if (f.line_prefix) |prefix| {
                if (count > 0) buf.appendSlice(arena, ", ") catch oom();
                buf.appendSlice(arena, "files containing \"") catch oom();
                buf.appendSlice(arena, prefix) catch oom();
                buf.append(arena, '"') catch oom();
                count += 1;
            }
        }
        if (has_ext) buf.appendSlice(arena, " files") catch oom();
        return buf.items;
    }
};

/// A plugin-registered statusline indicator. Owned by `Server`.
pub const PluginIndicator = struct {
    plugin_id: []u8,
    id: []u8,
    text: []u8,
    level: view_.IndicatorLevel,
    /// Shown only in views of this document; in every view when null.
    document_id: ?DocumentId = null,

    fn deinit(i: *PluginIndicator, gpa: Allocator) void {
        gpa.free(i.plugin_id);
        gpa.free(i.id);
        gpa.free(i.text);
    }
};

/// An asynchronous event dispatched to a Wasm plugin off `server_mutex`.
pub const PluginJob = struct {
    arena_state: std.heap.ArenaAllocator,
    kind: Kind,

    pub const Kind = union(enum) {
        command: struct {
            plugin_id: []const u8,
            name: []const u8,
            args: []const u8,
            view_id: ViewId,
            document_id: DocumentId,
        },
        picker_select: struct {
            plugin_id: []const u8,
            callback_id: u64,
            item_id: []const u8,
            view_id: ViewId,
        },
        surface_open: struct {
            plugin_id: []const u8,
            surface: Surface,
            title: []const u8,
            view_id: ViewId,
            token: u64,
            placement: ?SurfacePlacement = null,
            /// Of the terminal, for an image or split: the share its window may take.
            width_percent: u8 = 0,
            /// For `split`: the open document id the new pane attaches to.
            document_id: ?DocumentId = null,
            /// For `split`: whether the new pane takes focus.
            focus: bool = true,
        },
        /// The window of the plugin's image was closed: the image is gone.
        image_closed: struct {
            plugin_id: []const u8,
            view_id: ViewId,
        },
        /// A plugin-owned virtual buffer was closed (via `:bd` or its last view detaching).
        virtual_buffer_closed: struct {
            plugin_id: []const u8,
            document_id: DocumentId,
        },
    };

    pub fn destroy(j: *PluginJob, gpa: Allocator) void {
        j.arena_state.deinit();
        gpa.destroy(j);
    }
};

/// Snapshot of the active view returned to plugins (`editor.get_active_view`).
pub const ActiveViewInfo = struct {
    view_id: ViewId,
    document_id: DocumentId,
    path: ?[]const u8,
    language: ?[]const u8,
    line: u32,
    column_byte: u32,
    dirty: bool,
};

/// Work a message hands out to run without the server lock.
pub const Job = union(enum) {
    query: *QueryJob,
    view: *ViewJob,
    lsp: *LspJob,
    plugin: *PluginJob,

    pub fn destroy(j: Job, gpa: Allocator) void {
        switch (j) {
            .query => |q| q.destroy(gpa),
            .view => |v| v.destroy(gpa),
            .lsp => |l| l.destroy(gpa),
            .plugin => |p| p.destroy(gpa),
        }
    }
};

/// A reparse handed out by `Server.takeSyntaxJobs`.
pub const SyntaxJob = struct { document_id: DocumentId, job: syntax.ParseJob };

/// What handling one client message produced. Everything in it lives in its arena.
pub const Outcome = struct {
    arena_state: std.heap.ArenaAllocator,
    direct_replies: std.ArrayList(ServerMessage) = .empty,
    /// Updates for other views (of the same document, mostly), in view order.
    broadcasts: std.ArrayList(Broadcast) = .empty,
    /// Messages for every connection.
    global_broadcasts: std.ArrayList(ServerMessage) = .empty,
    attached_view: ?ViewId = null,
    detached_view: ?ViewId = null,
    should_shutdown: bool = false,
    /// Work to run off the lock. Owned by the outcome until taken (set to empty).
    jobs: std.ArrayList(Job) = .empty,
    /// The event topics the connection now wants (replacing what it wanted before).
    subscribe: ?[]const events.Topic = null,

    pub fn init(gpa: Allocator) Outcome {
        return .{ .arena_state = .init(gpa) };
    }

    pub fn deinit(o: *Outcome) void {
        const gpa = o.arena_state.child_allocator;
        for (o.jobs.items) |j| j.destroy(gpa);
        o.arena_state.deinit();
        o.* = undefined;
    }

    pub fn arena(o: *Outcome) Allocator {
        return o.arena_state.allocator();
    }

    fn reply(o: *Outcome, msg: ServerMessage) void {
        o.direct_replies.append(o.arena(), msg) catch oom();
    }

    fn broadcast(o: *Outcome, view_id: ViewId, msg: ServerMessage) void {
        o.broadcasts.append(o.arena(), .{ .view_id = view_id, .msg = msg }) catch oom();
    }

    fn fail(o: *Outcome, view_id: ?ViewId, comptime fmt: []const u8, args: anytype) void {
        o.reply(.{ .@"error" = .{ .view_id = view_id, .message = std.fmt.allocPrint(o.arena(), fmt, args) catch oom() } });
    }
};

/// Why an operation failed, for the error reply (in the outcome's arena).
const Failure = error{Failed};

/// Why a write failed, in words: the error's name says little to someone saving a file.
fn writeErrorText(e: anyerror) []const u8 {
    const words = [_]struct { []const u8, []const u8 }{
        .{ "AccessDenied", "permission denied" },
        .{ "PermissionDenied", "permission denied" },
        .{ "NoSpaceLeft", "no space left on the device" },
        .{ "DiskQuota", "over the disk quota" },
        .{ "ReadOnlyFileSystem", "the file system is read-only" },
        .{ "IsDir", "it is a directory" },
        .{ "NotDir", "a part of the path is not a directory" },
        .{ "FileBusy", "the file is busy" },
        .{ "NameTooLong", "the name is too long" },
    };
    const name = @errorName(e);
    for (words) |w| if (std.mem.eql(u8, w[0], name)) return w[1];
    return name;
}

fn failWith(o: *Outcome, why: *[]const u8, comptime fmt: []const u8, args: anytype) Failure {
    why.* = std.fmt.allocPrint(o.arena(), fmt, args) catch oom();
    return error.Failed;
}

const ViewFmt = struct {
    id: ViewId,
    pub fn format(v: ViewFmt, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("view-{d}", .{@backingInt(v.id)});
    }
};

const DocFmt = struct {
    id: DocumentId,
    pub fn format(d: DocFmt, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("doc-{d}", .{@backingInt(d.id)});
    }
};

fn vfmt(id: ViewId) ViewFmt {
    return .{ .id = id };
}

fn dfmt(id: DocumentId) DocFmt {
    return .{ .id = id };
}

/// A headless single-workspace editor server hosting documents and their views.
pub const Server = struct {
    gpa: Allocator,
    io: Io,
    config: Config = .{},
    next_doc_id: u64 = 1,
    next_view_id: u64 = 1,
    documents: std.AutoArrayHashMapUnmanaged(DocumentId, *ManagedDocument) = .empty,
    /// Keys are the documents' own paths.
    path_index: std.StringHashMapUnmanaged(DocumentId) = .empty,
    views: std.AutoArrayHashMapUnmanaged(ViewId, *ViewSession) = .empty,
    registers: RegisterBank = .{},
    /// Open documents per watched directory (keys owned).
    watched_dirs: std.StringHashMapUnmanaged(usize) = .empty,
    watch_changes: std.ArrayList(WatchChange) = .empty,
    /// Bumped whenever the set of open files changes, which the file watcher follows
    /// beyond the directories `watch_changes` names.
    paths_generation: u64 = 0,
    /// Where relative paths under the cursor are looked up last (owned).
    workspace_root: ?[]u8 = null,
    /// The message history clients post to (`Services.messages`), when there is one.
    messages: ?*services.MessageLog = null,
    /// Tokens for view navigation queries, increasing.
    next_query_token: u64 = 0,
    /// The statusline indicators, cloned into every view diff (`setIndicators` owns the
    /// slice and each text).
    indicators: []const view_.StatusIndicator = &.{},
    indicator_strings: std.ArrayList([]const u8) = .empty,
    /// What the language servers were last told of each document.
    lsp: lsp_sync.Tracking,
    /// The plugins that read and write file formats, when plugins are loaded.
    formats: ?*plugin_host.Manager = null,
    /// The text version of each open document plugins watch (`backend.watch_documents`), as
    /// they last heard of it (paths owned).
    plugin_watched: std.AutoArrayHashMapUnmanaged(u64, lsp_sync.Tracking.Synced) = .empty,
    /// Last watched `(document_id, line)` reported per view for `cursor_moved`.
    plugin_watched_views: std.AutoArrayHashMapUnmanaged(u64, struct { document_id: u64, line: u32 }) = .empty,
    /// The captured commands' buffer and records.
    capture: capture.Store = .{},
    /// Dynamic language mappings (built-ins + plugin-registered languages).
    lang_registry: lang_registry.LanguageRegistry,
    /// Dynamic `:` commands registered by plugins.
    plugin_commands: std.ArrayList(PluginCommand) = .empty,
    /// Keymaps and modes registered by plugins.
    plugin_keys: plugin_keys.PluginKeys,
    /// Statusline indicators set by plugins, appended to `indicators` in `ViewDiff`.
    plugin_indicators: std.ArrayList(PluginIndicator) = .empty,
    /// The plugin that shows each overlay in a window of its own (ids owned).
    surface_owners: std.EnumArray(Surface, ?[]u8) = .initFill(null),
    next_surface_token: u64 = 0,
    /// Clients showing another view's overlay.
    floats: std.AutoArrayHashMapUnmanaged(ViewId, Float) = .empty,
    /// Clients showing another view's image, each with that view.
    image_windows: std.AutoArrayHashMapUnmanaged(ViewId, ViewId) = .empty,
    /// Environment variables plugins want from clients (owned).
    client_env: std.ArrayList([]const u8) = .empty,
    /// The mode chosen with `:theme` at runtime, overriding `config.theme_mode` for every client.
    theme_mode_override: ?view_.ThemeMode = null,
    /// The preset chosen with `:theme` at runtime, overriding the preset of `config.theme` and its variants.
    theme_preset_override: ?view_.ThemePreset = null,
    /// The icon theme chosen with `:icons` at runtime (owned); null uses `config.icon_theme`
    /// or the first registered theme.
    icon_theme_override: ?[]u8 = null,
    /// Icon themes registered by plugins.
    icon_themes: icon_themes.Registry,

    pub fn init(gpa: Allocator, io: Io) Server {
        return .{
            .gpa = gpa,
            .io = io,
            .lsp = .init(gpa),
            .lang_registry = .init(gpa, io),
            .plugin_keys = .init(gpa),
            .icon_themes = .init(gpa),
        };
    }

    pub fn deinit(s: *Server) void {
        const gpa = s.gpa;
        for (s.views.values()) |v| s.freeView(v);
        s.views.deinit(gpa);
        for (s.documents.values()) |m| freeDocument(gpa, m);
        s.documents.deinit(gpa);
        s.path_index.deinit(gpa);
        s.registers.deinit(gpa);
        var dirs = s.watched_dirs.keyIterator();
        while (dirs.next()) |k| gpa.free(k.*);
        s.watched_dirs.deinit(gpa);
        for (s.watch_changes.items) |c| gpa.free(c.path());
        s.watch_changes.deinit(gpa);
        s.freeIndicators();
        s.lsp.deinit();
        for (s.plugin_watched.values()) |*e| {
            gpa.free(e.path);
            e.version.deinit(gpa);
        }
        s.plugin_watched.deinit(gpa);
        s.plugin_watched_views.deinit(gpa);
        s.capture.deinit(gpa);
        s.lang_registry.deinit();
        for (s.plugin_commands.items) |*c| c.deinit(gpa);
        s.plugin_commands.deinit(gpa);
        s.plugin_keys.deinit();
        for (s.plugin_indicators.items) |*ind| ind.deinit(gpa);
        s.plugin_indicators.deinit(gpa);
        for (s.surface_owners.values) |owner| if (owner) |id| gpa.free(id);
        s.floats.deinit(gpa);
        s.image_windows.deinit(gpa);
        for (s.client_env.items) |n| gpa.free(n);
        s.client_env.deinit(gpa);
        s.config.keymap.deinit(gpa);
        if (s.icon_theme_override) |name| gpa.free(name);
        s.icon_themes.deinit();
        if (s.workspace_root) |r| gpa.free(r);
        s.* = undefined;
    }

    fn freeIndicators(s: *Server) void {
        for (s.indicator_strings.items) |str| s.gpa.free(str);
        // `ArrayList.deinit` takes the list by value; reset the field as well, since the
        // server keeps using it.
        s.indicator_strings.deinit(s.gpa);
        s.indicator_strings = .empty;
        if (s.indicators.len > 0) s.gpa.free(@constCast(s.indicators));
        s.indicators = &.{};
    }

    /// Replaces the statusline indicators (index progress, language servers) and adds the
    /// update of every view to `o`, since they all show them.
    pub fn setIndicators(s: *Server, o: *Outcome, list: []const view_.StatusIndicator) void {
        const gpa = s.gpa;
        var same = list.len == s.indicators.len;
        if (same) for (list, s.indicators) |n, old| {
            if (n.level != old.level or !std.mem.eql(u8, n.text, old.text)) {
                same = false;
                break;
            }
        };
        if (same) return;
        s.freeIndicators();
        const owned = gpa.alloc(view_.StatusIndicator, list.len) catch oom();
        for (owned, list) |*dst, src| {
            dst.* = .{ .text = gpa.dupe(u8, src.text) catch oom(), .level = src.level };
            s.indicator_strings.append(gpa, dst.text) catch oom();
        }
        s.indicators = owned;
        for (s.views.values()) |v| {
            if (s.buildViewDiff(o, v.id)) |diff| o.broadcast(v.id, .{ .view_update = diff });
        }
    }

    fn freeDocument(gpa: Allocator, m: *ManagedDocument) void {
        if (m.path) |p| gpa.free(p);
        gpa.free(m.title);
        gpa.free(m.file_text);
        for (m.diagnostics.items) |d| gpa.free(d.message);
        m.diagnostics.deinit(gpa);
        m.blocks.deinit(gpa);
        if (m.owner_plugin) |p| gpa.free(p);
        m.doc.deinit();
        gpa.destroy(m);
    }

    fn freeView(s: *Server, v: *ViewSession) void {
        const gpa = s.gpa;
        v.ctx.deinit(gpa);
        v.dialect.deinit(gpa);
        if (v.sent) |sent| freeSent(gpa, sent);
        if (v.prompt) |*p| p.deinit(gpa);
        if (v.completion) |*c| c.deinit(gpa);
        v.nav.deinit();
        v.keys_pending.deinit(gpa);
        if (v.status_message) |m| gpa.free(m);
        v.last_points.deinit(gpa);
        v.mru.deinit(gpa);
        clone.free([]const view_.EnvVar, gpa, v.env);
        if (v.image) |img| img.deinit(gpa);
        v.sent_images.deinit(gpa);
        gpa.destroy(v);
    }

    fn freeSent(gpa: Allocator, sent: Sent) void {
        clone.free([]const VisibleLine, gpa, sent.lines);
        gpa.free(sent.title);
    }

    fn newDocument(s: *Server, text: []const u8, path: ?[]u8, title: []u8) *ManagedDocument {
        const gpa = s.gpa;
        const id: DocumentId = @fromBackingInt(@intCast(s.next_doc_id));
        s.next_doc_id += 1;
        const m = gpa.create(ManagedDocument) catch oom();
        m.* = .{ .id = id, .path = path, .title = title, .doc = .init(gpa, text), .disk_synced = path != null };
        m.doc.setSyntaxOptions(s.config.syntax);
        s.applySettings(m);
        s.documents.put(gpa, id, m) catch oom();
        return m;
    }

    /// The language `m` is edited as: what the registry says of its path, or its
    /// tree-sitter language.
    fn languageNameOf(s: *Server, m: *const ManagedDocument) ?[]const u8 {
        if (m.path) |p| if (s.lang_registry.languageForPath(p)) |name| return name;
        return if (m.doc.language()) |l| l.name() else null;
    }

    /// Resolves `m`'s settings (the editor's, its language's, then its `.editorconfig`'s)
    /// and hands the editing ones to its document.
    fn applySettings(s: *Server, m: *ManagedDocument) void {
        var st = editor_settings.forLanguage(s.config.editor, s.config.languages, s.languageNameOf(m));
        if (s.config.editorconfig) if (m.path) |p| st.applyEditorConfig(editorconfig.resolve(s.gpa, s.io, p));
        m.settings = st;
        m.doc.setTabConfig(st.tab_width, st.insert_spaces);
        m.doc.setAutoIndent(st.auto_indent);
        m.doc.setAutoPairs(st.auto_pairs);
    }

    /// Has `m` move by `v`'s rows for `gj` and `gk`: views of one document can be of
    /// different widths, so it is set before each such command.
    fn setVisualWrap(s: *const Server, arena: Allocator, v: *const ViewSession, m: *ManagedDocument) void {
        m.doc.visual_wrap = viewport.wrapOf(&m.doc, v.size, s.viewOptions(m), s.cellsOf(arena, m).len > 0);
    }

    /// What a view of `m` lays its lines out with.
    fn viewOptions(s: *const Server, m: *const ManagedDocument) viewport.Options {
        var l = s.config.layoutOptions();
        l.tab_width = m.settings.tab_width;
        return .{
            .layout = l,
            .soft_wrap = m.settings.soft_wrap,
            .wrap_indent = s.config.wrapIndent(),
            .scrolloff = s.config.scrolloff,
        };
    }

    pub fn setWorkspaceRoot(s: *Server, root: ?[]const u8) void {
        if (s.workspace_root) |r| s.gpa.free(r);
        s.workspace_root = if (root) |r| s.gpa.dupe(u8, r) catch oom() else null;
    }

    /// Opens an in-memory scratch document holding `text`.
    pub fn openScratchDocument(s: *Server, text: []const u8) DocumentId {
        return s.newDocument(text, null, s.gpa.dupe(u8, "[scratch]") catch oom()).id;
    }

    /// Sets the tree-sitter language of an open document (a scratch buffer, say).
    pub fn setDocumentLanguage(s: *Server, doc_id: DocumentId, language: ?LanguageId) void {
        if (s.documents.get(doc_id)) |m| {
            m.doc.setLanguage(language);
            s.applySettings(m);
        }
    }

    pub fn document(s: *const Server, doc_id: DocumentId) ?*Document {
        const m = s.documents.get(doc_id) orelse return null;
        return &m.doc;
    }

    pub fn viewDocument(s: *const Server, view_id: ViewId) ?DocumentId {
        const v = s.views.get(view_id) orelse return null;
        return v.document_id;
    }

    /// Starts (or stops) reporting document changes for language servers.
    pub fn setLspTracking(s: *Server, on: bool) void {
        s.lsp.setEnabled(on);
    }

    /// Opens, changes, saves and closes since the last call, taking what it reports. The
    /// caller hands each to the manager, which frees what it does not forward.
    pub fn takeLspSync(s: *Server) []sup.DocSync {
        if (!s.lsp.enabled) return &.{};
        const gpa = s.gpa;
        var out: std.ArrayList(sup.DocSync) = .empty;
        // Closed: what was synced but the document is gone or bound to another file.
        var closed: std.ArrayList(u64) = .empty;
        defer closed.deinit(gpa);
        var it = s.lsp.synced.iterator();
        while (it.next()) |e| {
            const id = e.key_ptr.*;
            const m = s.documents.get(@fromBackingInt(id)) orelse {
                closed.append(gpa, id) catch oom();
                continue;
            };
            const path = m.path orelse {
                closed.append(gpa, id) catch oom();
                continue;
            };
            if (!std.mem.eql(u8, path, e.value_ptr.path)) closed.append(gpa, id) catch oom();
        }
        for (closed.items) |id| {
            var kv = s.lsp.synced.fetchRemove(id).?;
            gpa.free(kv.value.path);
            kv.value.version.deinit(gpa);
            out.append(gpa, .{ .close = id }) catch oom();
        }
        for (s.documents.values()) |m| {
            const path = m.path orelse continue;
            const lang_name = s.lang_registry.languageForPath(path) orelse if (m.doc.language()) |l| l.name() else continue;
            if (m.read_only) continue;
            const id = @backingInt(m.id);
            const snapshot = m.doc.snapshot();
            if (s.lsp.synced.getPtr(id)) |sent| {
                if (!sent.version.eql(&snapshot.version)) {
                    sent.version.deinit(gpa);
                    sent.version = snapshot.version.clone(gpa) catch oom();
                    out.append(gpa, .{ .change = .{ .doc = id, .snapshot = snapshot.clone(gpa), .masked = s.maskedText(m) } }) catch oom();
                }
            } else {
                s.lsp.synced.put(gpa, id, .{
                    .path = gpa.dupe(u8, path) catch oom(),
                    .version = snapshot.version.clone(gpa) catch oom(),
                }) catch oom();
                var opened = sup.DocSync.opened(gpa, id, path, lang_name, snapshot);
                opened.open.masked = s.maskedText(m);
                out.append(gpa, opened) catch oom();
            }
        }
        for (s.lsp.saved.items) |id| {
            if (s.lsp.synced.contains(id)) out.append(gpa, .{ .save = id }) catch oom();
        }
        s.lsp.saved.clearRetainingCapacity();
        return out.toOwnedSlice(gpa) catch oom();
    }

    /// The documents plugins watch (`backend.watch_documents`) whose text changed since the
    /// last call, opened ones included, and those that closed or now belong to another file
    /// (strings in `arena`).
    pub fn takeDocumentEvents(s: *Server, arena: Allocator) []const plugin_host.DocumentEvent {
        const gpa = s.gpa;
        const pm = s.formats orelse return &.{};
        if (s.plugin_watched.count() == 0 and s.plugin_watched_views.count() == 0 and !pm.hasWatches()) return &.{};
        var out: std.ArrayList(plugin_host.DocumentEvent) = .empty;
        var i: usize = 0;
        while (i < s.plugin_watched.count()) {
            const id = s.plugin_watched.keys()[i];
            const seen = &s.plugin_watched.values()[i];
            const same = if (s.documents.get(@fromBackingInt(id))) |m| if (m.path) |p| std.mem.eql(u8, p, seen.path) else false else false;
            if (same) {
                i += 1;
                continue;
            }
            out.append(arena, .{ .document_id = id, .path = arena.dupe(u8, seen.path) catch oom(), .kind = .closed }) catch oom();
            gpa.free(seen.path);
            seen.version.deinit(gpa);
            s.plugin_watched.swapRemoveAt(i);
        }
        for (s.documents.values()) |m| {
            const path = m.path orelse continue;
            const id = @backingInt(m.id);
            const version = &m.doc.snapshot().version;
            if (s.plugin_watched.getPtr(id)) |seen| {
                if (seen.version.eql(version)) continue;
                seen.version.deinit(gpa);
                seen.version = version.clone(gpa) catch oom();
            } else {
                if (!pm.watchesPath(path)) continue;
                s.plugin_watched.put(gpa, id, .{
                    .path = gpa.dupe(u8, path) catch oom(),
                    .version = version.clone(gpa) catch oom(),
                }) catch oom();
            }
            out.append(arena, .{ .document_id = id, .path = arena.dupe(u8, path) catch oom(), .kind = .changed }) catch oom();
        }
        var vi: usize = 0;
        while (vi < s.plugin_watched_views.count()) {
            const vid = s.plugin_watched_views.keys()[vi];
            const keep = if (s.views.get(@fromBackingInt(vid))) |v|
                if (s.documents.get(v.document_id)) |m|
                    if (m.path) |p| pm.watchesPath(p) else false
                else
                    false
            else
                false;
            if (keep) {
                vi += 1;
            } else {
                s.plugin_watched_views.swapRemoveAt(vi);
            }
        }
        for (s.views.values()) |v| {
            const m = s.documents.get(v.document_id) orelse continue;
            const path = m.path orelse continue;
            if (!pm.watchesPath(path)) continue;
            const vid = @backingInt(v.id);
            const doc_id = @backingInt(v.document_id);
            var sel = m.doc.selectionsFor(&v.ctx);
            defer sel.deinit(gpa);
            const line = m.doc.rope().offsetToPoint(sel.primary().cursor(m.doc.rope())).row;
            if (s.plugin_watched_views.getPtr(vid)) |seen| {
                if (seen.document_id == doc_id and seen.line == line) continue;
                seen.* = .{ .document_id = doc_id, .line = line };
            } else {
                s.plugin_watched_views.put(gpa, vid, .{ .document_id = doc_id, .line = line }) catch oom();
            }
            out.append(arena, .{
                .document_id = doc_id,
                .path = arena.dupe(u8, path) catch oom(),
                .kind = .cursor_moved,
                .view_id = vid,
                .line = line,
            }) catch oom();
        }
        return out.items;
    }

    /// Hands out a reparse for every document whose syntax tree is stale, appended to
    /// `out`. Each must come back through `finishSyntaxJob` or `cancelSyntaxJob`.
    pub fn takeSyntaxJobs(s: *Server, out: *std.ArrayList(SyntaxJob)) void {
        for (s.documents.keys(), s.documents.values()) |id, m| {
            const job = m.doc.takeParseJob() orelse continue;
            out.append(s.gpa, .{ .document_id = id, .job = job }) catch oom();
        }
    }

    /// Installs a finished parse and adds the refreshed views of its document to `o`. The
    /// tree is dropped if the document closed meanwhile.
    pub fn finishSyntaxJob(s: *Server, o: *Outcome, doc_id: DocumentId, parsed: syntax.ParsedTree) void {
        const m = s.documents.get(doc_id) orelse {
            if (parsed.tree) |tree| ts.ts_tree_delete(tree);
            return;
        };
        if (m.doc.finishParse(parsed)) {
            s.buildDiffsForDocument(o, doc_id);
            s.refreshPickerPreviewsFor(o, doc_id);
        }
    }

    /// Takes back a job from `takeSyntaxJobs` that will not run.
    pub fn cancelSyntaxJob(s: *Server, doc_id: DocumentId, job: syntax.ParseJob) void {
        if (s.documents.get(doc_id)) |m| return m.doc.cancelParse(job);
        var j = job;
        j.deinit(s.gpa);
    }

    /// Runs every pending parse on the calling thread and adds the refreshed views to `o`
    /// (deterministic harnesses and tests).
    pub fn parseSyntaxNow(s: *Server, o: *Outcome) void {
        var jobs: std.ArrayList(SyntaxJob) = .empty;
        defer jobs.deinit(s.gpa);
        while (true) {
            s.takeSyntaxJobs(&jobs);
            if (jobs.items.len == 0) return;
            for (jobs.items) |j| s.finishSyntaxJob(o, j.document_id, j.job.run(s.gpa));
            jobs.clearRetainingCapacity();
        }
    }

    // ----------------------------------------------------------------------------------
    // Files

    /// Opens a file (or an empty buffer bound to `path` if it does not exist yet).
    pub fn openFile(s: *Server, o: *Outcome, path: []const u8, why: *[]const u8) Failure!DocumentId {
        const gpa = s.gpa;
        const canonical = s.canonicalizeOrNormalize(path);
        if (s.path_index.get(canonical)) |existing| {
            gpa.free(canonical);
            return existing;
        }
        const raw = Io.Dir.cwd().readFileAlloc(s.io, canonical, gpa, .unlimited) catch |e| switch (e) {
            error.FileNotFound => gpa.dupe(u8, "") catch oom(),
            error.IsDir => {
                defer gpa.free(canonical);
                return failWith(o, why, "{s} is a directory (:files picks a file)", .{canonical});
            },
            error.AccessDenied, error.PermissionDenied => {
                defer gpa.free(canonical);
                return failWith(o, why, "cannot read {s}: permission denied", .{canonical});
            },
            else => {
                defer gpa.free(canonical);
                return failWith(o, why, "failed to read {s}: {t}", .{ canonical, e });
            },
        };
        defer gpa.free(raw);
        if (!std.unicode.utf8ValidateSlice(raw)) {
            defer gpa.free(canonical);
            return failWith(o, why, "cannot open {s}: not UTF-8 text (a binary file?)", .{canonical});
        }
        const write_protected = s.pathWriteProtected(canonical);
        const decoded = editor_settings.decode(gpa, raw);
        defer gpa.free(decoded.text);
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const format = if (s.formats) |f| f.formatFor(canonical) else null;
        const notebook = if (format != null) s.formats.?.decodeFormat(arena_state.allocator(), canonical, decoded.text) else null;
        const m = s.newDocument(if (notebook) |n| n.text else decoded.text, canonical, titleOf(gpa, canonical));
        m.encoding = decoded.encoding;
        m.write_protected = write_protected;
        m.doc.setLanguage(if (notebook != null) s.syntaxFor(canonical) else LanguageId.fromPath(canonical));
        if (notebook) |n| {
            m.setFileText(gpa, decoded.text);
            s.setFormatBlocks(m, format.?.plugin_id, n.blocks);
        } else if (format) |f| {
            m.raw = true;
            if (s.messages) |log| _ = log.post(.@"error", f.plugin_id, "cannot read the file's format; showing its text", true);
        }
        s.applySettings(m);
        s.watchDirOf(canonical);
        s.path_index.put(gpa, canonical, m.id) catch oom();
        s.paths_generation += 1;
        return m.id;
    }

    fn titleOf(gpa: Allocator, canonical: []const u8) []u8 {
        const name = std.fs.path.basename(canonical);
        return gpa.dupe(u8, if (name.len > 0) name else canonical) catch oom();
    }

    /// Canonicalizes `path`, or for a file that does not exist yet, its nearest existing
    /// ancestor with the rest appended, so that the key matches the path the watcher reports
    /// once the file is created (even under a symlinked directory). Caller owns it.
    pub fn canonicalizeOrNormalize(s: *const Server, path: []const u8) []u8 {
        const gpa = s.gpa;
        if (Io.Dir.cwd().realPathFileAlloc(s.io, path, gpa)) |real| {
            defer gpa.free(real);
            return gpa.dupe(u8, real) catch oom();
        } else |_| {}
        const name = std.fs.path.basename(path);
        if (std.fs.path.dirname(path)) |parent| {
            if (parent.len > 0 and name.len > 0) {
                const base = s.canonicalizeOrNormalize(parent);
                defer gpa.free(base);
                return std.fs.path.join(gpa, &.{ base, name }) catch oom();
            }
        }
        if (std.fs.path.isAbsolute(path)) return gpa.dupe(u8, path) catch oom();
        const cwd = Io.Dir.cwd().realPathFileAlloc(s.io, ".", gpa) catch return gpa.dupe(u8, path) catch oom();
        defer gpa.free(cwd);
        return std.fs.path.join(gpa, &.{ cwd, path }) catch oom();
    }

    /// Drops `doc_id` and stops tracking its file.
    pub fn removeDocument(s: *Server, doc_id: DocumentId) void {
        const m = (s.documents.fetchOrderedRemove(doc_id) orelse return).value;
        var i = s.plugin_indicators.items.len;
        while (i > 0) {
            i -= 1;
            if (s.plugin_indicators.items[i].document_id == doc_id) {
                var removed = s.plugin_indicators.orderedRemove(i);
                removed.deinit(s.gpa);
            }
        }
        if (m.path) |p| {
            _ = s.path_index.remove(p);
            s.unwatchDirOf(p);
            s.paths_generation += 1;
        }
        freeDocument(s.gpa, m);
    }

    fn watchDirOf(s: *Server, path: []const u8) void {
        const gpa = s.gpa;
        const dir = std.fs.path.dirname(path) orelse return;
        const entry = s.watched_dirs.getOrPut(gpa, dir) catch oom();
        if (!entry.found_existing) {
            entry.key_ptr.* = gpa.dupe(u8, dir) catch oom();
            entry.value_ptr.* = 0;
        }
        entry.value_ptr.* += 1;
        if (entry.value_ptr.* == 1) s.watch_changes.append(gpa, .{ .watch = gpa.dupe(u8, dir) catch oom() }) catch oom();
    }

    fn unwatchDirOf(s: *Server, path: []const u8) void {
        const gpa = s.gpa;
        const dir = std.fs.path.dirname(path) orelse return;
        const count = s.watched_dirs.getPtr(dir) orelse return;
        count.* -= 1;
        if (count.* == 0) {
            const kv = s.watched_dirs.fetchRemove(dir).?;
            gpa.free(kv.key);
            s.watch_changes.append(gpa, .{ .unwatch = gpa.dupe(u8, dir) catch oom() }) catch oom();
        }
    }

    /// The directories to start or stop watching since the last call, in order; the caller
    /// owns them (free each `path()` and the slice with the server's allocator).
    pub fn takeWatchChanges(s: *Server) []WatchChange {
        return s.watch_changes.toOwnedSlice(s.gpa) catch oom();
    }

    /// The files of the open documents directly inside `dir` (borrowed from the server).
    pub fn documentPathsIn(s: *const Server, gpa: Allocator, dir: []const u8) [][]const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var it = s.path_index.keyIterator();
        while (it.next()) |p| {
            const parent = std.fs.path.dirname(p.*) orelse continue;
            if (std.mem.eql(u8, parent, dir)) out.append(gpa, p.*) catch oom();
        }
        return out.toOwnedSlice(gpa) catch oom();
    }

    /// The open document bound to `path`, as given or canonicalized.
    pub fn diskWatchTarget(s: *const Server, path: []const u8) ?DiskWatchTarget {
        if (s.diskWatchTargetOfKey(path)) |target| return target;
        const canonical = s.canonicalizeOrNormalize(path);
        defer s.gpa.free(canonical);
        return s.diskWatchTargetOfKey(canonical);
    }

    /// The open document bound to `key`, a path already canonicalized; never touches the
    /// filesystem, so the watcher can call it under the server lock.
    pub fn diskWatchTargetOfKey(s: *const Server, key: []const u8) ?DiskWatchTarget {
        const id = s.path_index.get(key) orelse return null;
        const m = s.documents.get(id) orelse return null;
        return .{ .document_id = id, .generation = m.disk_generation };
    }

    /// Merges `disk_text`, read from the file behind `target`, into its document as the
    /// outside actor, and adds the updates of every view showing it to `o`. Unsaved human
    /// edits stay. A read a save or another ingest overtook is dropped; our own saves come
    /// back equal to the snapshot and change nothing.
    pub fn ingestDiskChange(s: *Server, o: *Outcome, target: DiskWatchTarget, disk_text: []const u8) void {
        const m = s.documents.get(target.document_id) orelse return;
        if (!m.disk_synced or m.disk_generation != target.generation) return;
        const changed = s.mergeDisk(m, disk_text) catch {
            for (s.views.values()) |v| if (v.document_id == m.id) s.setStatus(v, "{s} changed on disk but cannot be read; saving will refuse", .{m.title});
            s.buildDiffsForDocument(o, target.document_id);
            return;
        };
        if (!changed) return;
        m.disk_generation += 1;
        s.buildDiffsForDocument(o, target.document_id);
    }

    /// Merges the file's text into the buffer, through its format; whether what views show
    /// changed. error.Format: the format cannot read the file (say, conflict markers).
    fn mergeDisk(s: *Server, m: *ManagedDocument, disk_text: []const u8) error{Format}!bool {
        const format = if (s.formats) |f| if (m.path) |p| f.formatFor(p) else null else null;
        if (format == null or m.raw) return m.doc.applyExternalDiskWrite(disk_text) != null;
        // Its blocks say nothing new, and their line numbers are the file's, not the buffer's.
        if (std.mem.eql(u8, disk_text, m.file_text)) return false;
        var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena_state.deinit();
        const n = s.formats.?.decodeFormat(arena_state.allocator(), m.path.?, disk_text) orelse return error.Format;
        m.setFileText(s.gpa, disk_text);
        const changed = m.doc.applyExternalDiskWrite(n.text) != null;
        // Unsaved edits and outputs stay; otherwise take the file's outputs.
        if (m.isDirty()) return changed;
        _ = m.blocks.remove(s.gpa, format.?.plugin_id, null);
        s.setFormatBlocks(m, format.?.plugin_id, n.blocks);
        return true;
    }

    /// The language of the buffer of the file at `path`: its format's, else its own.
    fn syntaxFor(s: *const Server, path: []const u8) ?LanguageId {
        if (s.formats) |f| if (f.formatFor(path)) |format| return std.meta.stringToEnum(LanguageId, format.language);
        return LanguageId.fromPath(path);
    }

    /// How `m`'s format shows it as cells; null for text.
    fn cellSpec(s: *const Server, m: *const ManagedDocument) ?cells_.Spec {
        const formats = s.formats orelse return null;
        if (m.raw) return null;
        return (formats.formatFor(m.path orelse return null) orelse return null).cells;
    }

    fn cellsOf(s: *const Server, arena: Allocator, m: *const ManagedDocument) []cells_.Cell {
        const spec = s.cellSpec(m) orelse return &.{};
        return cells_.find(arena, m.doc.rope(), &spec);
    }

    /// What a language server sees of `m`, when it is not its text.
    fn maskedText(s: *const Server, m: *const ManagedDocument) ?[]u8 {
        const spec = s.cellSpec(m) orelse return null;
        return cells_.masked(s.gpa, m.doc.text(s.gpa), m.doc.rope(), &spec);
    }

    /// Gives every cell a line to type in and a blank line under it, and takes a cursor the
    /// edit left between cells back into the cell it came from.
    fn fillCells(s: *Server, arena: Allocator, v: *ViewSession, m: *ManagedDocument) void {
        const edits = cells_.fillEdits(arena, m.doc.rope(), s.cellsOf(arena, m));
        _ = m.doc.applyPointEditsFor(&v.ctx, edits) catch |e| std.log.warn("cannot fill the cells of {s}: {t}", .{ m.title, e });
        var sel = m.doc.selectionsFor(&v.ctx);
        defer sel.deinit(s.gpa);
        if (sel.items().len > 1 or v.dialect.mode() == .select) return;
        const r_ = m.doc.rope();
        const row = r_.offsetToPoint(sel.primary().cursor(r_)).row;
        const to = cells_.home(s.cellsOf(arena, m), row) orelse return;
        m.doc.setCursorFor(&v.ctx, r_.pointToOffset(.{ .row = to, .column = 0 }));
        v.cell_row = to;
    }

    /// Runs `cmds`, which edit `m`, as one undo step with the refill of its cells. A command
    /// typed in normal mode (`from`) that breaks a marker, which is not on screen, is taken
    /// back; in insert mode `breaksCell` has looked at the key, and a selection is the user's
    /// to delete. Emacs, always in insert mode, is checked but for a kill of its region.
    fn editCells(s: *Server, arena: Allocator, v: *ViewSession, m: *ManagedDocument, spec: *const cells_.Spec, cmds: []const Command, from: command.Mode) void {
        const kills_region = for (cmds) |c| {
            if (c == .edit and c.edit == .kill and c.edit.kill.region) break true;
        } else false;
        const check = from == .normal or (v.dialect_kind == .emacs and !kills_region);
        // Emacs ends its run of typing with the command after it, which is a step of its own.
        const ends_typing = cmds.len > 0 and cmds[0] == .history and cmds[0].history == .commit_transaction;
        if (ends_typing) m.doc.executeFor(&v.ctx, &s.registers, cmds[0]);
        const before = cells_.marks(arena, m.doc.rope(), cells_.find(arena, m.doc.rope(), spec));
        var version = m.doc.snapshot().version.clone(s.gpa) catch oom();
        defer version.deinit(s.gpa);
        m.doc.executeFor(&v.ctx, &s.registers, .{ .history = .begin_transaction });
        m.doc.executeAllFor(&v.ctx, &s.registers, if (ends_typing) cmds[1..] else cmds);
        if (check) {
            var edits: std.ArrayList(cells_.Edit) = .empty;
            var it = m.doc.snapshot().editsSince(rope_mod.dim.Offset, arena, &version);
            defer it.deinit();
            while (it.next()) |e| edits.append(arena, e) catch oom();
            if (cells_.broken(m.doc.rope(), before, edits.items)) {
                m.doc.executeFor(&v.ctx, &s.registers, .{ .history = .commit_transaction });
                m.doc.retractFor(&v.ctx);
                s.toNormal(v, m);
                return s.setStatus(v, "that would change a hidden cell marker", .{});
            }
        }
        s.fillCells(arena, v, m);
        m.doc.executeFor(&v.ctx, &s.registers, .{ .history = .commit_transaction });
    }

    /// Takes a cursor that is between cells into the next one its way.
    fn settleCursor(s: *Server, v: *ViewSession, m: *ManagedDocument, cells: []const cells_.Cell) void {
        if (cells.len == 0) return;
        const r_ = m.doc.rope();
        var sel = m.doc.selectionsFor(&v.ctx);
        defer sel.deinit(s.gpa);
        const row = r_.offsetToPoint(sel.primary().cursor(r_)).row;
        // Where the cursor ends up, so the next move's way is from there.
        var to = row;
        defer v.cell_row = to;
        // A selection may well span cells.
        const p = sel.primary();
        if (sel.items().len > 1 or v.dialect.mode() == .select or r_.offsetToPoint(p.to()).row - r_.offsetToPoint(p.from()).row > 1) return;
        to = cells_.nearest(cells, row, row >= v.cell_row) orelse row;
        if (to != row) m.doc.setCursorFor(&v.ctx, r_.pointToOffset(.{ .row = to, .column = 0 }));
    }

    /// Whether typing `key` in insert mode, or pasting (`key` null), would change a cell's
    /// marker, which is not shown, or join it to a line, at any cursor. Other modes have
    /// their edits checked after the fact: see `editCells`.
    fn breaksCell(s: *const Server, arena: Allocator, v: *ViewSession, m: *ManagedDocument, key: ?input.KeyEvent) bool {
        if (key) |k| switch (k.code) {
            .escape, .up, .down, .left, .right, .home, .end, .page_up, .page_down => return false,
            // Emacs chords, and the keys after a prefix, are commands, not typing.
            else => if (v.dialect.mode() != .insert or (v.dialect_kind == .emacs and (k.modifiers.ctrl or k.modifiers.alt or v.dialect.hasPendingInput()))) return false,
        };
        const cells = s.cellsOf(arena, m);
        if (cells.len == 0) return false;
        const r_ = m.doc.rope();
        var sel = m.doc.selectionsFor(&v.ctx);
        defer sel.deinit(s.gpa);
        const back = if (key) |k| k.code == .backspace else false;
        const delete = if (key) |k| k.code == .delete else false;
        for (sel.items()) |range| {
            const at = r_.offsetToPoint(if (v.ctx.mode == .insert) range.head else range.cursor(r_));
            const cell = cells_.at(cells, at.row) orelse continue;
            if (cell.head == at.row or
                (back and cell.head != null and at.row == cell.first and at.column == 0) or
                (delete and at.row == cell.last and at.column == r_.lineLen(at.row))) return true;
        }
        return false;
    }

    /// The buffer text of `disk_text` when `m`'s file has a format; null when it has none.
    fn decodeFor(s: *Server, arena: Allocator, m: *const ManagedDocument, disk_text: []const u8) error{Format}!?plugin_host.Decoded {
        const formats = s.formats orelse return null;
        const path = m.path orelse return null;
        if (m.raw or formats.formatFor(path) == null) return null;
        return formats.decodeFormat(arena, path, disk_text) orelse error.Format;
    }

    fn setFormatBlocks(s: *Server, m: *ManagedDocument, plugin_id: []const u8, specs: []const blocks_.Spec) void {
        for (specs) |spec| _ = m.blocks.set(s.gpa, m.doc.snapshot(), plugin_id, null, spec);
    }

    /// Merges an outside rewrite of the file behind `doc_id` and adds the updates of every
    /// view showing it to `o`.
    pub fn applyExternalWrite(s: *Server, o: *Outcome, doc_id: DocumentId, new_disk_text: []const u8) void {
        const m = s.documents.get(doc_id) orelse return;
        if (!(s.mergeDisk(m, new_disk_text) catch false)) return;
        m.disk_generation += 1;
        s.buildDiffsForDocument(o, doc_id);
    }

    /// Undoes the latest outside transaction on `doc_id` and adds the updates of its views.
    pub fn undoExternal(s: *Server, o: *Outcome, doc_id: DocumentId) void {
        const m = s.documents.get(doc_id) orelse return;
        if (!m.doc.undoActor(.external)) return;
        s.buildDiffsForDocument(o, doc_id);
    }

    /// Redoes the latest undone outside transaction on `doc_id` and adds the updates of its
    /// views.
    pub fn redoExternal(s: *Server, o: *Outcome, doc_id: DocumentId) void {
        const m = s.documents.get(doc_id) orelse return;
        if (!m.doc.redoActor(.external)) return;
        s.buildDiffsForDocument(o, doc_id);
    }

    /// Reads `path` as the watcher and a save see it: null when it is gone or not UTF-8.
    /// Caller owns it.
    pub fn readDiskText(s: *const Server, path: []const u8) ?[]u8 {
        const raw = Io.Dir.cwd().readFileAlloc(s.io, path, s.gpa, .unlimited) catch |e| {
            if (e != error.FileNotFound) std.log.warn("cannot read {s}: {t}", .{ path, e });
            return null;
        };
        defer s.gpa.free(raw);
        if (!std.unicode.utf8ValidateSlice(raw)) {
            std.log.warn("cannot read {s}: not UTF-8", .{path});
            return null;
        }
        // As the buffer holds it: the disk snapshot compares with the buffer's text.
        return editor_settings.decode(s.gpa, raw).text;
    }

    /// Saves `doc_id` to its file, first merging a write the watcher has not delivered, and
    /// moves its disk branch to the buffer.
    pub fn saveDocument(s: *Server, o: *Outcome, doc_id: DocumentId, why: *[]const u8) Failure!void {
        const gpa = s.gpa;
        const m = s.documents.get(doc_id) orelse return failWith(o, why, "unknown document {f}", .{dfmt(doc_id)});
        const path = m.path orelse return failWith(o, why, "scratch buffer {f} has no file path", .{dfmt(doc_id)});
        var created_dir: ?[]const u8 = null;
        if (std.fs.path.dirname(path)) |parent| {
            const is_dir = if (Io.Dir.cwd().statFile(s.io, parent, .{})) |st| st.kind == .directory else |_| false;
            if (parent.len > 0 and !is_dir) {
                Io.Dir.cwd().createDirPath(s.io, parent) catch |e|
                    return failWith(o, why, "failed to create parent directory {s}: {s}", .{ parent, writeErrorText(e) });
                created_dir = parent;
            }
        }
        // Merge a write the watcher has not delivered yet, so that saving does not overwrite
        // it. A write landing between this read and the write below is still lost.
        if (m.disk_synced) {
            if (s.readDiskText(path)) |on_disk| {
                defer gpa.free(on_disk);
                // Writing over a file the format cannot read would lose what is in it.
                _ = s.mergeDisk(m, on_disk) catch
                    return failWith(o, why, "{s} on disk cannot be read as its format; not saved (fix it, or :e! to reload)", .{path});
            }
        }
        s.cleanUpForSave(m);
        const text = m.doc.text(gpa);
        defer gpa.free(text);
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const encoded: ?plugin_host.Decoded = blk: {
            const formats = s.formats orelse break :blk null;
            if (m.raw) break :blk null;
            const format = formats.formatFor(path) orelse break :blk null;
            // Writing the buffer's text instead would destroy the file.
            break :blk formats.encodeFormat(arena, path, text, m.file_text, m.blocks.infos(arena, m.doc.snapshot(), format.plugin_id)) orelse
                return failWith(o, why, "failed to convert {s} to its file format; not saved", .{path});
        };
        const bytes = if (encoded) |e| e.text else editor_settings.encode(arena, text, .{
            .end_of_line = m.settings.end_of_line orelse m.encoding.end_of_line,
            .bom = m.settings.bom orelse m.encoding.bom,
        });
        writeFileAtomic(s, path, bytes) catch |e| {
            if (e == error.ReadOnlyFile) {
                m.write_protected = true;
                return failWith(o, why, "{s} is read-only (no write permission); :w <path> saves it under another path", .{m.title});
            }
            if (e == error.ReadOnlyFileSystem) m.write_protected = true;
            return failWith(o, why, "failed to write {s}: {s}", .{ path, writeErrorText(e) });
        };
        m.write_protected = false;
        m.doc.resetDiskSnapshotToBuffer();
        m.blocks_dirty = false;
        if (encoded) |e| {
            m.setFileText(gpa, e.text);
            s.addSavedBlocks(arena, m, path, e.blocks);
        }
        m.disk_generation += 1;
        m.disk_synced = true;
        s.lsp.noteSaved(@backingInt(doc_id));
        // The watcher could not watch the directory while it was missing, and the count says
        // it is watched, so nothing else would ask again.
        if (created_dir) |dir| {
            for (s.watch_changes.items) |c| {
                if (c == .watch and std.mem.eql(u8, c.watch, dir)) break;
            } else s.watch_changes.append(gpa, .{ .watch = gpa.dupe(u8, dir) catch oom() }) catch oom();
        }
    }

    /// Gives the buffer the unseen blocks (no rows, no badge) a save answered, in place of its
    /// own on the same lines: what the format keeps besides the text, such as a new notebook
    /// cell's id, then stays with its line as it does after a read. The format answers only
    /// for the lines whose block should change.
    fn addSavedBlocks(s: *Server, arena: Allocator, m: *ManagedDocument, path: []const u8, specs: []const blocks_.Spec) void {
        const formats = s.formats orelse return;
        const plugin_id = (formats.formatFor(path) orelse return).plugin_id;
        const have = m.blocks.infos(arena, m.doc.snapshot(), plugin_id);
        for (specs) |spec| {
            if (spec.lines.len > 0 or spec.badge.len > 0) continue;
            const same: ?u64 = for (have) |b| {
                if (b.line == spec.line and b.badge.len == 0) break b.id;
            } else null;
            _ = m.blocks.set(s.gpa, m.doc.snapshot(), plugin_id, same, spec);
        }
    }

    /// Trims trailing whitespace and adds the final newline, as `m`'s settings ask, as one
    /// undoable edit made through a view of it (or a passing one).
    fn cleanUpForSave(s: *Server, m: *ManagedDocument) void {
        const gpa = s.gpa;
        if (m.read_only or !(m.settings.trim_trailing_whitespace or m.settings.insert_final_newline)) return;
        const text = m.doc.text(gpa);
        defer gpa.free(text);
        const cleanup = editor_settings.saveCleanup(gpa, text, m.settings);
        defer gpa.free(cleanup);
        if (cleanup.len == 0) return;
        const edits = gpa.alloc(Document.PointEdit, cleanup.len) catch oom();
        defer gpa.free(edits);
        for (edits, cleanup) |*e, c| e.* = .{
            .start = .{ .row = c.row, .column = c.start },
            .end = .{ .row = c.row, .column = c.end },
            .new_text = c.text,
        };
        for (s.views.values()) |v| if (v.document_id == m.id) {
            _ = m.doc.applyPointEditsFor(&v.ctx, edits) catch |e| std.log.warn("cannot clean up {s} for saving: {t}", .{ m.title, e });
            return;
        };
        var ctx = m.doc.newViewContext();
        defer ctx.deinit(gpa);
        defer m.doc.closeViewContext(&ctx);
        _ = m.doc.applyPointEditsFor(&ctx, edits) catch |e| std.log.warn("cannot clean up {s} for saving: {t}", .{ m.title, e });
    }

    /// Whether this process may not write `path`, as the kernel decides (mode bits, owner,
    /// ACLs, a read-only file system).
    fn cannotWrite(s: *const Server, path: []const u8) bool {
        Io.Dir.cwd().access(s.io, path, .{ .write = true }) catch |e| return switch (e) {
            error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => true,
            else => false,
        };
        return false;
    }

    /// Whether `path` is a regular file this process may not write: what `[RO]` and the
    /// first-change warning reflect. Checked on open and again on `:e!`.
    fn pathWriteProtected(s: *const Server, path: []const u8) bool {
        const st = Io.Dir.cwd().statFile(s.io, path, .{}) catch return false;
        return st.kind == .file and s.cannotWrite(path);
    }

    /// Writes `data` to `path` through a temporary file in the same directory, so a failed
    /// write leaves the old file intact. Special files (a device, a FIFO) keep the direct
    /// write: renaming over them would replace the node itself.
    fn writeFileAtomic(s: *Server, path: []const u8, data: []const u8) !void {
        const gpa = s.gpa;
        const existing = Io.Dir.cwd().statFile(s.io, path, .{}) catch null;
        if (existing) |st| {
            if (st.kind != .file) {
                return Io.Dir.cwd().writeFile(s.io, .{ .sub_path = path, .data = data });
            }
            // A writable directory would let the rename replace a read-only file; the
            // direct write this save replaces would have failed instead. Asking the kernel
            // covers what the mode bits do not: another owner's 0644 file, an ACL.
            Io.Dir.cwd().access(s.io, path, .{ .write = true }) catch |e| switch (e) {
                error.AccessDenied, error.PermissionDenied => return error.ReadOnlyFile,
                else => {},
            };
        }
        const permissions: Io.File.Permissions = if (existing) |st| st.permissions else .default_file;
        const dir = std.fs.path.dirname(path) orelse ".";
        const base = std.fs.path.basename(path);
        const n = save_counter.fetchAdd(1, .monotonic);
        const tmp = try std.fmt.allocPrint(gpa, "{s}/.{s}.pb-save-{d}-{d}", .{ dir, base, std.c.getpid(), n });
        defer gpa.free(tmp);

        const file = try Io.Dir.cwd().createFile(s.io, tmp, .{ .exclusive = true, .permissions = permissions });
        var open = true;
        defer if (open) file.close(s.io);
        errdefer Io.Dir.cwd().deleteFile(s.io, tmp) catch {};
        try file.writeStreamingAll(s.io, data);
        try file.sync(s.io);
        file.close(s.io);
        open = false;
        try Io.Dir.renameAbsolute(tmp, path, s.io);
    }

    /// Binds `doc_id` to `path` (`:w <path>`).
    fn bindDocumentPath(s: *Server, o: *Outcome, doc_id: DocumentId, path: []const u8, why: *[]const u8) Failure!void {
        const gpa = s.gpa;
        const canonical = s.canonicalizeOrNormalize(path);
        // Two documents on one file would make the save merge and the watcher's routing
        // ambiguous, and dropping either would unbind the other's path.
        if (s.path_index.get(canonical)) |other| {
            if (other != doc_id) {
                defer gpa.free(canonical);
                return failWith(o, why, "{s} is already open in another buffer", .{canonical});
            }
        }
        const m = s.documents.get(doc_id) orelse {
            gpa.free(canonical);
            return failWith(o, why, "unknown document {f}", .{dfmt(doc_id)});
        };
        const cells_before = s.cellSpec(m);
        gpa.free(m.title);
        m.title = titleOf(gpa, canonical);
        // Under a name without a format it is plain text like any other.
        if (s.formats == null or s.formats.?.formatFor(canonical) == null) m.raw = false;
        m.doc.setLanguage(if (m.raw) LanguageId.fromPath(canonical) else s.syntaxFor(canonical));
        if (m.path) |old| {
            // `:w <its own path>` keeps the binding; unwatching first would drop the
            // directory's count to zero and make the watcher reinstall the watch.
            if (std.mem.eql(u8, old, canonical)) {
                gpa.free(canonical);
                return;
            }
            _ = s.path_index.remove(old);
            s.unwatchDirOf(old);
            gpa.free(old);
        }
        m.path = canonical;
        // `raw` stays under a format's name: the buffer still holds a file's own text, which a format's encode
        // would wrap in a cell (a merge conflict fixed and saved under another name).
        // ponytail: the cells show on the next open; decode here to show them at once.
        m.disk_synced = false;
        s.watchDirOf(canonical);
        s.path_index.put(gpa, canonical, doc_id) catch oom();
        s.paths_generation += 1;

        // Only a format with cells holds their plain text as it is.
        const cells_now = s.cellSpec(m);
        if ((cells_before == null) != (cells_now == null)) {
            const spec = cells_before orelse cells_now.?;
            const edits = cells_.commentEdits(o.arena(), m.doc.rope(), &spec, cells_now == null);
            var ctx = m.doc.newViewContext();
            defer ctx.deinit(gpa);
            defer m.doc.closeViewContext(&ctx);
            _ = m.doc.applyPointEditsUnrecordedFor(&ctx, edits) catch |e| std.log.warn("cannot convert the cells of {s}: {t}", .{ m.title, e });
            // Cells shown need their lines to type in and the blank lines between them.
            if (cells_now != null) {
                const fill = cells_.fillEdits(o.arena(), m.doc.rope(), cells_.find(o.arena(), m.doc.rope(), &spec));
                _ = m.doc.applyPointEditsUnrecordedFor(&ctx, fill) catch |e| std.log.warn("cannot fill the cells of {s}: {t}", .{ m.title, e });
            }
        }
    }

    // ----------------------------------------------------------------------------------
    // Views

    /// Removes a view, closing its transaction state on its document. The updates other
    /// clients need (a float whose view went away, a view whose float did) go to `o`.
    pub fn detachView(s: *Server, o: *Outcome, view_id: ViewId) bool {
        if (s.floats.fetchOrderedRemove(view_id)) |kv| {
            // Closing the float's window closes what it showed.
            if (s.views.get(kv.value.parent)) |parent| s.closeSurface(o, parent);
            return true;
        }
        if (s.image_windows.fetchOrderedRemove(view_id)) |kv| {
            // Closing the image's window closes the image, and its plugin hears of it.
            const parent = s.views.get(kv.value) orelse return true;
            const img = parent.image orelse return true;
            if (img.window == null or img.window.? != view_id) return true;
            const job = s.gpa.create(PluginJob) catch oom();
            job.* = .{ .arena_state = .init(s.gpa), .kind = undefined };
            job.kind = .{ .image_closed = .{
                .plugin_id = job.arena_state.allocator().dupe(u8, img.plugin_id) catch oom(),
                .view_id = parent.id,
            } };
            o.jobs.append(o.arena(), .{ .plugin = job }) catch oom();
            img.deinit(s.gpa);
            parent.image = null;
            return true;
        }
        s.closeFloats(o, view_id);
        if (s.views.get(view_id)) |v| s.closeImageWindow(o, v);
        const v = (s.views.fetchOrderedRemove(view_id) orelse return false).value;
        const closed_doc = v.document_id;
        const pending_doc = if (v.pending_split) |sp| sp.doc_id else null;
        if (s.documents.get(closed_doc)) |m| m.doc.closeViewContext(&v.ctx);
        s.freeView(v);
        s.maybeCleanupOrphanedVirtualBuffer(o, closed_doc);
        if (pending_doc) |pd| if (pd != closed_doc) s.maybeCleanupOrphanedVirtualBuffer(o, pd);
        return true;
    }

    fn maybeCleanupOrphanedVirtualBuffer(s: *Server, o: *Outcome, doc_id: DocumentId) void {
        const m = s.documents.get(doc_id) orelse return;
        if (m.path != null) return;
        const owner = m.owner_plugin orelse return;
        if (m.isDirty()) return;
        for (s.views.values()) |other| {
            if (other.document_id == doc_id) return;
            if (other.pending_split) |sp| if (sp.doc_id == doc_id) return;
        }
        s.emitVirtualBufferClosed(o, owner, doc_id);
        for (s.views.values()) |other| {
            _ = other.last_points.remove(doc_id);
            removeId(&other.mru, doc_id);
        }
        s.removeDocument(doc_id);
    }

    fn emitVirtualBufferClosed(s: *Server, o: *Outcome, plugin_id: []const u8, doc_id: DocumentId) void {
        const job = s.gpa.create(PluginJob) catch oom();
        job.* = .{ .arena_state = .init(s.gpa), .kind = undefined };
        job.kind = .{ .virtual_buffer_closed = .{
            .plugin_id = job.arena_state.allocator().dupe(u8, plugin_id) catch oom(),
            .document_id = doc_id,
        } };
        o.jobs.append(o.arena(), .{ .plugin = job }) catch oom();
    }

    pub fn activeViewCount(s: *const Server) usize {
        return s.views.count();
    }

    /// Handles one client message.
    pub fn handle(s: *Server, msg: ClientMessage) Outcome {
        var o: Outcome = .init(s.gpa);
        switch (msg) {
            .hello => |h| {
                if (h.protocol_version != view_.protocol_version) {
                    o.fail(null, "protocol version mismatch: client={d}, server={d}", .{ h.protocol_version, view_.protocol_version });
                } else {
                    o.reply(.{ .welcome = .{ .protocol_version = view_.protocol_version } });
                    o.reply(.{ .client_config = s.clientSpec() });
                }
            },
            .attach_view => |a| if (a.float_of) |parent|
                s.attachFloat(&o, parent, a.size)
            else if (a.image_of) |parent|
                s.attachImageWindow(&o, parent)
            else
                s.handleAttachView(&o, a.document, a.document_id, a.size, a.beside),
            .client_env => |e| if (s.views.get(e.view_id)) |v| {
                clone.free([]const view_.EnvVar, s.gpa, v.env);
                v.env = clone.clone([]const view_.EnvVar, s.gpa, e.vars) catch oom();
            },
            .graphics => |g| if (s.views.get(g.view_id)) |v| if (v.graphics != g.supported) {
                v.graphics = g.supported;
                s.replyViewDiff(&o, g.view_id);
            },
            .input => |i| s.handleInput(&o, i.view_id, i.seq, i.event),
            .resize => |r| {
                if (s.floats.getPtr(r.view_id)) |f| {
                    f.size = clampSize(r.size);
                    s.broadcastView(&o, f.parent);
                    return o;
                }
                // An image's window draws it again at its new size.
                if (s.image_windows.get(r.view_id)) |parent| {
                    s.sendImageTo(&o, r.view_id, parent);
                    return o;
                }
                const v = s.views.get(r.view_id) orelse return failed(&o, r.view_id);
                v.size = clampSize(r.size);
                s.replyViewDiff(&o, r.view_id);
            },
            .request_full_sync => |r| {
                // Every update of a float is a full one.
                if (s.floats.get(r.view_id)) |f| {
                    s.broadcastView(&o, f.parent);
                    return o;
                }
                if (s.image_windows.get(r.view_id)) |parent| {
                    s.sendImageTo(&o, r.view_id, parent);
                    return o;
                }
                const v = s.views.get(r.view_id) orelse return failed(&o, r.view_id);
                if (v.sent) |sent| freeSent(s.gpa, sent);
                v.sent = null;
                // A client starting afresh has no images either.
                v.sent_images.clearRetainingCapacity();
                s.replyViewDiff(&o, r.view_id);
            },
            .save => |r| {
                const v = s.views.get(r.view_id) orelse return failed(&o, r.view_id);
                s.finishSaveForView(&o, r.view_id, v.document_id, false);
            },
            .detach_view => |d| {
                if (s.detachView(&o, d.view_id)) o.detached_view = d.view_id;
            },
            .shutdown => {
                o.reply(.shutdown_ack);
                o.should_shutdown = true;
            },
            .query => |q| o.jobs.append(o.arena(), .{ .query = s.queryJob(q.id, q.query) }) catch oom(),
            .lsp_request => |l| {
                const gpa = s.gpa;
                const job = gpa.create(LspJob) catch oom();
                job.* = .{
                    .arena_state = .init(gpa),
                    .id = l.id,
                    .path = undefined,
                    .method = undefined,
                    .params = undefined,
                };
                const a = job.arena_state.allocator();
                job.path = a.dupe(u8, l.path) catch oom();
                job.method = a.dupe(u8, l.method) catch oom();
                job.params = sup.cloneValue(a, l.params);
                o.jobs.append(o.arena(), .{ .lsp = job }) catch oom();
            },
            .subscribe => |sub| o.subscribe = clone.clone([]const events.Topic, o.arena(), sub.topics) catch oom(),
            .post_message => |m| if (s.messages) |log| {
                const source = std.fmt.allocPrint(o.arena(), "client:{s}", .{m.source}) catch oom();
                // Errors and warnings show in the status line.
                const show = @backingInt(m.level) <= @backingInt(query_.MessageLevel.warning);
                _ = log.post(m.level, source, m.text, show);
            },
            .capture => |ev| s.handleCapture(&o, ev),
        }
        return o;
    }

    /// A job for query `q`, holding cheap copies of the open documents' ropes.
    fn queryJob(s: *Server, id: u64, q: query_.Query) *QueryJob {
        const job = s.gpa.create(QueryJob) catch oom();
        job.* = .{ .arena_state = .init(s.gpa), .id = id, .query = undefined, .ctx = .{} };
        const a = job.arena_state.allocator();
        job.query = clone.clone(query_.Query, a, q) catch oom();
        var docs: std.ArrayList(services.OpenDoc) = .empty;
        for (s.documents.values()) |m| {
            const path = m.path orelse continue;
            docs.append(a, .{
                .id = m.id,
                .path = a.dupe(u8, path) catch oom(),
                .version = m.doc.snapshot().version.clone(a) catch oom(),
                .rope = m.doc.rope().clone(s.gpa),
                .dirty = m.isDirty(),
            }) catch oom();
        }
        job.ctx.docs = docs.items;
        job.ctx.capture = s.captureStatus();
        return job;
    }

    fn failed(o: *Outcome, view_id: ViewId) Outcome {
        o.fail(view_id, "unknown view {f}", .{vfmt(view_id)});
        return o.*;
    }

    fn clampSize(size: view_.ViewportSize) view_.ViewportSize {
        return .{ .width = @max(size.width, 1), .height = @max(size.height, 1) };
    }

    fn handleAttachView(s: *Server, o: *Outcome, path: ?[]const u8, doc_id_opt: ?DocumentId, size: view_.ViewportSize, beside: ?ViewId) void {
        const gpa = s.gpa;
        var why: []const u8 = "";
        var dedicated_split_doc: ?DocumentId = null;
        var pending_cursor: ?rope_types.Point = null;
        const doc_id = if (doc_id_opt) |d| blk: {
            if (!s.documents.contains(d)) return o.fail(null, "unknown document {f}", .{dfmt(d)});
            for (s.views.values()) |other| {
                if (other.pending_split) |sp| if (sp.doc_id == d) {
                    if (sp.initial_cursor) |pc| pending_cursor = pc;
                    other.pending_split = null;
                    dedicated_split_doc = d;
                };
            }
            break :blk d;
        } else if (path) |p|
            s.openFile(o, p, &why) catch return o.fail(null, "{s}", .{why})
        else if (if (beside) |b| s.views.get(b) else null) |other|
            other.document_id
        else if (s.documents.count() > 0)
            minId(s.documents.keys())
        else
            s.openScratchDocument("");
        const m = s.documents.get(doc_id) orelse return o.fail(null, "unknown document {f}", .{dfmt(doc_id)});

        const id: ViewId = @fromBackingInt(@intCast(s.next_view_id));
        s.next_view_id += 1;
        const v = gpa.create(ViewSession) catch oom();
        v.* = .{
            .id = id,
            .document_id = doc_id,
            .ctx = m.doc.newViewContext(),
            .dialect_kind = s.config.dialect,
            .dialect = .init(s.config.dialect),
            .size = clampSize(size),
            .nav = nav.NavState.init(gpa),
            .dedicated_split_doc = dedicated_split_doc,
        };
        if (pending_cursor) |pc| {
            const r_ = m.doc.rope();
            const row = @min(pc.row, r_.maxPoint().row);
            const off = r_.pointToOffset(.{ .row = row, .column = @min(pc.column, r_.lineLen(row)) });
            m.doc.setCursorFor(&v.ctx, off);
            v.scroll.top_line = row;
            v.scroll.sub_line_row_offset = 0;
        } else if (if (beside) |b| s.views.get(b) else null) |other| if (other.document_id == doc_id) {
            // `setSelectionsFor` takes the copy over.
            m.doc.setSelectionsFor(&v.ctx, m.doc.selectionsFor(&other.ctx));
            // `enterRest` would put the point at the start of the region, not where it is.
            if (v.dialect_kind == .emacs and other.dialect_kind == .emacs)
                m.doc.setCursorFor(&v.ctx, s.primaryRange(other, m).head);
            v.scroll = other.scroll;
        };
        s.enterRest(v, m);
        s.views.put(gpa, id, v) catch oom();
        s.noteWriteProtected(v, m);
        const diff = s.buildViewDiff(o, id) orelse return o.fail(id, "unknown view {f}", .{vfmt(id)});
        o.reply(.{ .view_attached = .{ .view_id = id, .document_id = doc_id } });
        o.reply(.{ .view_update = diff });
        o.attached_view = id;
    }

    /// Attaches a client as the window showing `parent_id`'s open overlay. When there is none
    /// (it closed while the window was opening) the client is told to go at once.
    fn attachFloat(s: *Server, o: *Outcome, parent_id: ViewId, size: view_.ViewportSize) void {
        const id: ViewId = @fromBackingInt(@intCast(s.next_view_id));
        s.next_view_id += 1;
        const parent = s.views.get(parent_id);
        const doc_id: DocumentId = if (parent) |p| p.document_id else @fromBackingInt(0);
        o.reply(.{ .view_attached = .{ .view_id = id, .document_id = doc_id } });
        const p = parent orelse return o.reply(.{ .view_detached = .{ .view_id = id } });
        if (p.surface == null) return o.reply(.{ .view_detached = .{ .view_id = id } });
        s.closeFloats(o, parent_id);
        s.floats.put(s.gpa, id, .{ .parent = parent_id, .size = clampSize(size) }) catch oom();
        p.surface_state = .floating;
        o.attached_view = id;
        s.broadcastView(o, parent_id);
    }

    /// Input in a float goes to the overlay it shows.
    fn handleFloatInput(s: *Server, o: *Outcome, f: *Float, seq: u64, event: input.InputEvent) void {
        f.ack_seq = seq;
        const parent = s.views.get(f.parent) orelse return;
        if (parent.nav.picker != null) {
            // The replies are the parent's, whose client is another one than sent this.
            const first = o.direct_replies.items.len;
            s.handleInputWith(o, parent.id, parent.ack_seq, event, .replayed);
            for (o.direct_replies.items[first..]) |msg| o.broadcast(parent.id, msg);
            o.direct_replies.shrinkRetainingCapacity(first);
            return;
        }
        const pop = parent.nav.popup orelse return;
        const page: i64 = @max(f.size.height / 2, 1);
        const delta: i64 = switch (event) {
            .paste => 0,
            .mouse => |me| switch (me.kind) {
                .scroll_up => -wheel_rows,
                .scroll_down => wheel_rows,
                .press, .drag => 0,
            },
            .key => |key| switch (key.code) {
                .escape, .enter => return s.closeSurface(o, parent),
                .up => -1,
                .down => 1,
                .page_up => -page,
                .page_down => page,
                .char => |c| if (c.cp == 'q' or (key.modifiers.ctrl and c.cp == 'c'))
                    return s.closeSurface(o, parent)
                else switch (c.cp) {
                    'k' => -1,
                    'j' => 1,
                    'u' => -page,
                    'd', ' ' => page,
                    else => 0,
                },
                else => 0,
            },
        };
        const last: i64 = @intCast(pop.lines.len -| 1);
        f.scroll = @intCast(std.math.clamp(@as(i64, f.scroll) + delta, 0, last));
        s.broadcastView(o, parent.id);
    }

    /// Shows `popup` (owned) in place of any other, from its top.
    fn setPopup(s: *Server, v: *ViewSession, popup: @typeInfo(@FieldType(nav.NavState, "popup")).optional.child) void {
        if (v.nav.popup) |old| nav.NavState.freePopup(s.gpa, old);
        v.nav.popup = popup;
        if (s.floatOf(v.id)) |f| f.float.scroll = 0;
    }

    /// Closes the view's picker or popup, and with it the float showing it.
    fn closeSurface(s: *Server, o: *Outcome, v: *ViewSession) void {
        if (v.nav.picker) |*p| p.deinit();
        v.nav.picker = null;
        if (v.nav.popup) |pop| nav.NavState.freePopup(s.gpa, pop);
        v.nav.popup = null;
        s.broadcastView(o, v.id);
    }

    /// Sends the clients showing `parent`'s overlay away.
    fn closeFloats(s: *Server, o: *Outcome, parent: ViewId) void {
        var i = s.floats.count();
        while (i > 0) {
            i -= 1;
            if (s.floats.values()[i].parent != parent) continue;
            const id = s.floats.keys()[i];
            s.floats.orderedRemoveAt(i);
            o.broadcast(id, .{ .view_detached = .{ .view_id = id } });
        }
    }

    fn floatOf(s: *Server, parent: ViewId) ?struct { id: ViewId, float: *Float } {
        for (s.floats.keys(), s.floats.values()) |id, *f| if (f.parent == parent) return .{ .id = id, .float = f };
        return null;
    }

    fn broadcastView(s: *Server, o: *Outcome, view_id: ViewId) void {
        if (s.buildViewDiff(o, view_id)) |diff| o.broadcast(view_id, .{ .view_update = diff });
    }

    /// Notices an overlay that opened or closed since the view's last diff: a newly opened
    /// one that a plugin claimed is held back while the plugin opens a window for it.
    fn syncSurface(s: *Server, o: *Outcome, v: *ViewSession) void {
        const open: ?Surface = if (v.nav.picker != null) .picker else if (v.nav.popup != null) .popup else null;
        if (open == v.surface) return;
        s.closeFloats(o, v.id);
        v.surface = open;
        v.surface_state = .in_view;
        const surface = open orelse return;
        const owner = s.surface_owners.get(surface) orelse return;
        s.next_surface_token += 1;
        v.surface_token = s.next_surface_token;
        v.surface_state = .asked;
        const job = s.gpa.create(PluginJob) catch oom();
        job.* = .{ .arena_state = .init(s.gpa), .kind = undefined };
        const a = job.arena_state.allocator();
        job.kind = .{ .surface_open = .{
            .plugin_id = a.dupe(u8, owner) catch oom(),
            .surface = surface,
            .title = a.dupe(u8, if (v.nav.picker) |p| p.title else "hover") catch oom(),
            .view_id = v.id,
            .token = v.surface_token,
            .placement = if (surface == .popup) s.popupPlacement(o.arena(), v) else null,
        } };
        o.jobs.append(o.arena(), .{ .plugin = job }) catch oom();
    }

    /// Where the view's popup would be drawn in it (`renderPopup`); null when its anchor is
    /// off screen.
    pub fn popupPlacement(s: *Server, arena: Allocator, v: *const ViewSession) ?SurfacePlacement {
        const pop = v.nav.popup orelse return null;
        const m = s.documents.get(v.document_id) orelse return null;
        const opts = s.viewOptions(m);
        const cells = s.cellsOf(arena, m);
        // As the next update will scroll.
        var scroll = v.scroll;
        const snap = viewport.compute(arena, &m.doc, &v.ctx, v.size, opts, &scroll, m.blocks.layout(arena, m.doc.snapshot(), v.graphics), cells);
        const w = @max(v.size.width, 1);
        const h = @max(v.size.height, 1);
        const area = layout.textAreaFor(snap.total_lines, w, opts.layout.line_numbers, cells.len > 0);
        const wrap: layout.Wrap = .of(area.width, @max(opts.layout.tab_width, 1), opts.wrap_indent, opts.soft_wrap);
        const ed_rows = layout.editorRowsForLayout(w, h, opts.layout);
        const left_col = if (opts.soft_wrap) 0 else scroll.left_col;
        const cell = layout.anchorCell(snap.visible_lines, scroll.top_line, scroll.sub_line_row_offset, left_col, wrap, pop.anchor.line, pop.anchor.column_byte, ed_rows, area.width) orelse return null;
        // No wider than the view's screen: the window holding it is at least as wide, so a
        // float of this size is never narrowed further, and its text wraps as counted here.
        const size = layout.popupFloatSize(pop.lines, w);
        return .{
            .anchor = .{ .row = layout.headerRowsFor(w, h, opts.layout) + cell.row, .col = area.left + cell.col },
            .view_size = v.size,
            .content = .{ .width = size.width, .height = size.height },
        };
    }

    /// Whether the overlay opened as `token` still waits for its window.
    pub fn surfaceWaiting(s: *const Server, view_id: ViewId, token: u64) bool {
        const v = s.views.get(view_id) orelse return false;
        if (v.image) |img| if (img.token == token) return img.state == .asked;
        if (v.pending_split) |sp| if (sp.token == token) return true;
        return v.surface_token == token and v.surface_state == .asked;
    }

    /// No window is coming for the overlay opened as `token`: the view draws it itself.
    pub fn declineSurface(s: *Server, o: *Outcome, view_id: ViewId, token: u64) void {
        if (!s.surfaceWaiting(view_id, token)) return;
        const v = s.views.get(view_id).?;
        if (v.image) |*img| if (img.token == token) {
            img.state = .in_view;
            return s.sendImageTo(o, v.id, v.id);
        };
        if (v.pending_split) |sp| if (sp.token == token) {
            v.pending_split = null;
            if (s.documents.get(sp.doc_id)) |m| {
                s.switchToDocument(o, v, sp.doc_id);
                if (sp.initial_cursor) |pc| {
                    const r_ = m.doc.rope();
                    const row = @min(pc.row, r_.maxPoint().row);
                    const off = r_.pointToOffset(.{ .row = row, .column = @min(pc.column, r_.lineLen(row)) });
                    m.doc.setCursorFor(&v.ctx, off);
                    v.scroll.top_line = row;
                    v.scroll.sub_line_row_offset = 0;
                }
                s.broadcastView(o, view_id);
            }
            return;
        };
        v.surface_state = .in_view;
        s.broadcastView(o, view_id);
    }

    /// Attaches a client as the window drawing `parent_id`'s image, taking it from the view's
    /// own client if that drew it. When there is none the client is told to go at once.
    fn attachImageWindow(s: *Server, o: *Outcome, parent_id: ViewId) void {
        const id: ViewId = @fromBackingInt(@intCast(s.next_view_id));
        s.next_view_id += 1;
        const parent = s.views.get(parent_id);
        const doc_id: DocumentId = if (parent) |p| p.document_id else @fromBackingInt(0);
        o.reply(.{ .view_attached = .{ .view_id = id, .document_id = doc_id } });
        const p = parent orelse return o.reply(.{ .view_detached = .{ .view_id = id } });
        const img = if (p.image) |*img| img else return o.reply(.{ .view_detached = .{ .view_id = id } });
        s.closeImageWindow(o, p);
        if (img.state == .in_view) o.broadcast(p.id, .{ .image = .{ .view_id = p.id } });
        img.state = .floating;
        img.window = id;
        s.image_windows.put(s.gpa, id, parent_id) catch oom();
        o.attached_view = id;
        s.sendImageTo(o, id, parent_id);
    }

    /// Sends the client drawing the view's image away; the image stays, undrawn.
    fn closeImageWindow(s: *Server, o: *Outcome, v: *ViewSession) void {
        const img = if (v.image) |*img| img else return;
        const window = img.window orelse return;
        img.window = null;
        _ = s.image_windows.orderedRemove(window);
        o.broadcast(window, .{ .view_detached = .{ .view_id = window } });
    }

    /// Sends `parent`'s image to the client of `to`: the view's own, or its image's window,
    /// which takes all of its terminal.
    fn sendImageTo(s: *Server, o: *Outcome, to: ViewId, parent: ViewId) void {
        const v = s.views.get(parent) orelse return;
        const img = v.image orelse return;
        o.broadcast(to, .{ .image = .{ .view_id = to, .image = .{
            .png_base64 = o.arena().dupe(u8, img.png_base64) catch oom(),
            .width_percent = if (to == parent) img.width_percent else 100,
        } } });
    }

    /// The whole of what a float shows; its updates are never incremental.
    fn floatDiff(arena: Allocator, id: ViewId, f: *Float, v: *const ViewSession, theme: ?*const icon_themes.Theme) ViewDiff {
        f.revision += 1;
        return .{
            .view_id = id,
            .document_id = v.document_id,
            .revision = f.revision,
            .ack_seq = f.ack_seq,
            .is_full = true,
            .viewport = .{ .top_line = f.scroll, .sub_line_row_offset = 0, .total_lines = 1, .size = f.size },
            .mode = .normal,
            .dirty = false,
            .title = "",
            .line_ops = &.{},
            .selections = &.{},
            .picker = if (v.nav.picker) |*p| clone.clone(view_.PickerView, arena, p.toView(arena, theme)) catch oom() else null,
            .popup = if (v.nav.popup) |pop| .{
                .anchor = pop.anchor,
                .lines = clone.clone([]const []const u8, arena, pop.lines) catch oom(),
                .spans = clone.clone([]const []const view_.SemanticSpan, arena, pop.spans) catch oom(),
            } else null,
            .read_only = true,
        };
    }

    fn setStatus(s: *Server, v: *ViewSession, comptime fmt: []const u8, args: anytype) void {
        if (v.status_message) |old| s.gpa.free(old);
        v.status_message = std.fmt.allocPrint(s.gpa, fmt, args) catch oom();
    }

    /// The client config with any `:theme` overrides laid over `s.config`.
    fn clientSpec(s: *const Server) view_.ClientConfigSpec {
        var spec = s.config.clientSpec();
        spec.client_env = s.client_env.items;
        if (s.theme_mode_override) |mode| spec.theme_mode = mode;
        if (s.theme_preset_override) |preset| {
            spec.theme.preset = preset;
            if (spec.theme_light) |*t| t.preset = preset;
            if (spec.theme_dark) |*t| t.preset = preset;
        }
        return spec;
    }

    /// Applies a `:theme` choice to every attached client and says what was chosen in the
    /// view's statusline.
    fn setThemeChoice(s: *Server, o: *Outcome, view_id: ViewId, choice: nav.ThemeChoice) void {
        switch (choice) {
            .mode => |mode| s.theme_mode_override = mode,
            .preset => |preset| s.theme_preset_override = preset,
        }
        if (s.views.get(view_id)) |v| switch (choice) {
            .mode => |mode| s.setStatus(v, "theme: {s}", .{@tagName(mode)}),
            .preset => |preset| s.setStatus(v, "theme: {s}", .{@tagName(preset)}),
        };
        const spec = s.clientSpec();
        for (s.views.keys()) |id| o.broadcast(id, .{ .client_config = spec });
        for (s.floats.keys()) |id| o.broadcast(id, .{ .client_config = spec });
    }

    fn hasThemeVariants(s: *const Server) bool {
        return s.config.theme_light != null or s.config.theme_dark != null;
    }

    /// The `:theme` picker: the modes (when light/dark themes are configured), then the
    /// built-in presets.
    fn openThemePicker(s: *Server, v: *ViewSession) void {
        if (v.nav.picker) |*old| old.deinit();
        var entries: [6]nav.PickerEntry = undefined;
        var n: usize = 0;
        if (s.hasThemeVariants()) {
            entries[n] = .{ .label = "system", .detail = "follow the terminal's dark or light appearance", .loc = .{ .path = "", .line = 0, .col = 0 }, .theme = .{ .mode = .system } };
            n += 1;
            entries[n] = .{ .label = "light", .detail = "always use the light theme", .loc = .{ .path = "", .line = 0, .col = 0 }, .theme = .{ .mode = .light } };
            n += 1;
            entries[n] = .{ .label = "dark", .detail = "always use the dark theme", .loc = .{ .path = "", .line = 0, .col = 0 }, .theme = .{ .mode = .dark } };
            n += 1;
        }
        entries[n] = .{ .label = "zed", .detail = "preset: Zed One Light", .loc = .{ .path = "", .line = 0, .col = 0 }, .theme = .{ .preset = .zed } };
        n += 1;
        entries[n] = .{ .label = "quiet", .detail = "preset: the terminal's ANSI colors", .loc = .{ .path = "", .line = 0, .col = 0 }, .theme = .{ .preset = .quiet } };
        n += 1;
        entries[n] = .{ .label = "bare", .detail = "preset: no filled surfaces", .loc = .{ .path = "", .line = 0, .col = 0 }, .theme = .{ .preset = .bare } };
        n += 1;
        var picker = nav.Picker.init(s.gpa, "theme", null, entries[0..n]);
        var current: ?nav.ThemeChoice = null;
        if (s.theme_mode_override) |mode| {
            current = .{ .mode = mode };
        } else if (s.theme_preset_override) |preset| {
            current = .{ .preset = preset };
        } else if (s.hasThemeVariants() and s.config.theme_mode != null) {
            current = .{ .mode = s.config.theme_mode.? };
        } else if (s.config.theme.preset) |preset| {
            current = .{ .preset = preset };
        }
        if (current) |choice| {
            for (entries[0..n], 0..) |entry, i| if (std.meta.eql(entry.theme.?, choice)) {
                picker.moveSelection(@intCast(i));
                break;
            };
        }
        v.nav.picker = picker;
    }

    /// The icon theme pickers use: the `:icons` choice, then `icon_theme`, then the first
    /// registered theme.
    pub fn activeIconTheme(s: *const Server) ?*const icon_themes.Theme {
        if (s.icon_theme_override) |name| if (s.icon_themes.find(name)) |theme| return theme;
        if (s.config.icon_theme) |name| return s.icon_themes.find(name);
        return s.icon_themes.first();
    }

    /// Registers the themes in a plugin's `ui.register_icon_theme` family.
    pub fn registerIconTheme(s: *Server, plugin_id: []const u8, value: std.json.Value, err_arena: Allocator) ?[]const u8 {
        return s.icon_themes.addFamily(plugin_id, value, err_arena);
    }

    /// Applies `name` as the runtime icon theme, refreshing pickers in the other views.
    fn setIconThemeChoice(s: *Server, o: *Outcome, view_id: ViewId, name: []const u8) bool {
        const theme = s.icon_themes.find(name) orelse return false;
        const owned = s.gpa.dupe(u8, theme.name) catch oom();
        if (s.icon_theme_override) |old| s.gpa.free(old);
        s.icon_theme_override = owned;
        if (s.views.get(view_id)) |v| s.setStatus(v, "icon theme: {s}", .{theme.name});
        for (s.views.values()) |v| {
            if (v.id == view_id or v.nav.picker == null) continue;
            if (s.buildViewDiff(o, v.id)) |diff| o.broadcast(v.id, .{ .view_update = diff });
        }
        return true;
    }

    /// The `:icons` picker: every registered theme, starting on the active one.
    fn openIconThemePicker(s: *Server, v: *ViewSession) void {
        var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const themes = s.icon_themes.all(a);
        if (themes.len == 0) return s.setStatus(v, "no icon themes registered", .{});
        const entries = a.alloc(nav.PickerEntry, themes.len) catch oom();
        for (entries, themes) |*entry, theme| {
            var detail: []const u8 = if (theme.appearance) |appearance| @tagName(appearance) else "icons";
            if (theme.author.len > 0) {
                detail = std.fmt.allocPrint(a, "{s} · by {s}", .{ detail, theme.author }) catch oom();
            }
            entry.* = .{
                .label = theme.name,
                .detail = detail,
                .loc = .{ .path = "", .line = 0, .col = 0 },
                .icon_theme = theme.name,
            };
        }
        if (v.nav.picker) |*old| old.deinit();
        var picker = nav.Picker.init(s.gpa, "icon themes", null, entries);
        if (s.activeIconTheme()) |current| for (entries, 0..) |entry, i| {
            if (std.mem.eql(u8, entry.label, current.name)) {
                picker.moveSelection(@intCast(i));
                break;
            }
        };
        v.nav.picker = picker;
    }

    fn handleInput(s: *Server, o: *Outcome, view_id: ViewId, seq: u64, event: input.InputEvent) void {
        if (s.floats.getPtr(view_id)) |f| return s.handleFloatInput(o, f, seq, event);
        // An image's window takes no input; its client leaves on `q`.
        if (s.image_windows.contains(view_id)) return;
        s.handleInputWith(o, view_id, seq, event, .typed);
    }

    const KeySource = enum {
        /// Matched against the keymaps first.
        typed,
        /// Keys that started a binding but did not finish one.
        replayed,
        /// A binding's `send`: for the editor, whatever mode a plugin put on top.
        sent,
    };

    /// The key that does in a prompt, picker, menu or popup what `key` does in Emacs.
    fn emacsListKey(v: *const ViewSession, key: input.KeyEvent) ?input.KeyCode {
        if (v.dialect_kind != .emacs or key.code != .char or !key.modifiers.ctrl or key.modifiers.alt) return null;
        const line = v.prompt != null or v.nav.picker != null;
        if (!line and v.completion == null and v.nav.popup == null) return null;
        return switch (key.code.char.cp) {
            'g' => .escape,
            'n' => .down,
            'p' => .up,
            else => |c| if (!line) null else switch (c) {
                'a' => .home,
                'e' => .end,
                'b' => .left,
                'f' => .right,
                'd' => .delete,
                else => null,
            },
        };
    }

    fn handleInputWith(s: *Server, o: *Outcome, view_id: ViewId, seq: u64, typed: input.InputEvent, source: KeySource) void {
        const gpa = s.gpa;
        const v = s.views.get(view_id) orelse return o.fail(view_id, "unknown view {f}", .{vfmt(view_id)});
        var event = typed;
        if (typed == .key) if (emacsListKey(v, typed.key)) |code| {
            event = .{ .key = .key(code) };
        };
        v.ack_seq = seq;
        if (v.status_message) |m| gpa.free(m);
        v.status_message = null;
        // A binding is typed in one go: a popup, picker, prompt or paste in between ends it.
        if (v.nav.popup != null or v.nav.picker != null or v.prompt != null or event != .key)
            v.keys_pending.clearRetainingCapacity();
        // A hover popup closes on the next key, Escape at once.
        if (v.nav.popup) |pop| {
            nav.NavState.freePopup(gpa, pop);
            v.nav.popup = null;
            if (event == .key and event.key.code == .escape) return s.replyViewDiff(o, view_id);
        }
        if (event == .mouse) {
            // Over a picker the wheel moves its selection; a prompt ignores the mouse.
            if (v.nav.picker) |*p| {
                switch (event.mouse.kind) {
                    .scroll_up => p.moveSelection(-1),
                    .scroll_down => p.moveSelection(1),
                    .press, .drag => {},
                }
                return s.replyViewDiff(o, view_id);
            }
            if (v.prompt != null) return s.replyViewDiff(o, view_id);
        }
        if (v.nav.picker != null) return s.handlePickerInput(o, v, event);
        if (v.prompt != null) return s.handlePromptInput(o, v, event);
        if (v.completion != null and event == .key) {
            switch (event.key.code) {
                .up, .down => {
                    if (v.completion) |*c| if (c.items.len > 0) {
                        const n: u32 = @intCast(c.items.len);
                        c.selected = if (event.key.code == .up) (c.selected + n - 1) % n else (c.selected + 1) % n;
                    };
                    return s.replyViewDiff(o, view_id);
                },
                .escape => {
                    s.clearCompletion(v);
                    return s.replyViewDiff(o, view_id);
                },
                .tab => return s.acceptCompletion(o, v),
                .enter => if (event.key.modifiers.isEmpty()) return s.acceptCompletion(o, v),
                else => {},
            }
        }
        if (source == .typed and event == .key and !v.dialect.hasPendingInput()) {
            v.keys_pending.append(gpa, event.key) catch oom();
            switch (s.lookupKeys(v, v.keys_pending.items)) {
                .command => |line| {
                    v.keys_pending.clearRetainingCapacity();
                    s.clearCompletion(v);
                    return s.runBoundCommand(o, v, line);
                },
                .plugin => |found| {
                    const b, const plugin_id = found;
                    v.keys_pending.clearRetainingCapacity();
                    s.clearCompletion(v);
                    if (b.mode) |name| _ = s.enterMode(v, plugin_id, name);
                    if (b.command) |line| return s.runBoundCommand(o, v, line);
                    s.sendNormalKeys(o, v, seq, b.send);
                    if (!s.views.contains(view_id)) return;
                    return s.replyViewDiff(o, view_id);
                },
                .prefix => return s.replyViewDiff(o, view_id),
                .none => {
                    _ = v.keys_pending.pop();
                    if (v.keys_pending.items.len > 0) {
                        // Keys that started a binding but did not finish one go to the
                        // editor as typed; the last may start another binding.
                        for (v.keys_pending.items) |k| s.handleInputWith(o, view_id, seq, .{ .key = k }, .replayed);
                        v.keys_pending.clearRetainingCapacity();
                        return s.handleInputWith(o, view_id, seq, event, .typed);
                    }
                },
            }
        }
        // A plugin's mode takes plain keys, so it does not type; keys with Ctrl or Alt
        // still reach normal mode, and a click into the text leaves the mode.
        if (source != .sent and !v.dialect.hasPendingInput()) if (pluginMode(v)) |mode| switch (event) {
            // Emacs has no space menu under the mode: the key would be typed.
            .key => |key| if (!plugin_keys.passes(key) or (v.dialect_kind == .emacs and std.meta.eql(key, input.KeyEvent.char(' '))))
                return s.replyViewDiff(o, view_id),
            .paste => {
                s.setStatus(v, "cannot paste in {s} mode", .{mode.label});
                return s.replyViewDiff(o, view_id);
            },
            .mouse => |me| if (me.kind == .press) {
                v.plugin_mode = null;
            },
        };
        if ((v.dialect.mode() == .normal or pluginMode(v) != null) and !v.dialect.hasPendingInput() and event == .key) {
            const key = event.key;
            if (!key.modifiers.ctrl and !key.modifiers.alt and key.code == .char) {
                const kind: ?PromptKind = switch (key.code.char.cp) {
                    ':' => .command,
                    '/' => .search_forward,
                    else => null,
                };
                if (kind) |k| {
                    s.interruptKeys(v, null);
                    s.clearCompletion(v);
                    v.prompt = .{ .kind = k };
                    return s.replyViewDiff(o, view_id);
                }
            }
        }

        const doc_id = v.document_id;
        const m = s.documents.get(doc_id) orelse return o.fail(view_id, "unknown document {f}", .{dfmt(doc_id)});
        // Set here, as the file's format can change with its path.
        m.doc.paragraph_stop = if (s.cellSpec(m)) |spec| spec.marker else "";
        var before_version = m.doc.snapshot().version.clone(gpa) catch oom();
        defer before_version.deinit(gpa);
        const before_dirty = m.isDirty();

        var navs: std.ArrayList(command.NavCommand) = .empty;
        defer navs.deinit(gpa);
        var prompt_request: ?command.PromptRequest = null;
        var ex_line: ?[]const u8 = null;
        if (event != .key) s.interruptKeys(v, event);
        switch (event) {
            .key => |key| {
                if (s.breaksCell(o.arena(), v, m, key)) return s.replyViewDiff(o, view_id);
                var cmds: std.ArrayList(Command) = .empty;
                defer cmds.deinit(gpa);
                const mode_before = v.dialect.mode();
                v.dialect.onKey(gpa, key, &cmds);
                if (m.read_only) {
                    const before = cmds.items.len;
                    var kept: usize = 0;
                    for (cmds.items) |c| {
                        const keep = switch (c) {
                            .edit => |e| e == .yank or e == .yank_linewise,
                            .history => false,
                            .set_mode => |mode| mode != .insert,
                            else => true,
                        };
                        if (keep) {
                            cmds.items[kept] = c;
                            kept += 1;
                        }
                    }
                    cmds.shrinkRetainingCapacity(kept);
                    if (kept != before) {
                        v.dialect.reset();
                        s.setStatus(v, "{s} is read-only", .{m.title});
                    }
                }
                var kept: usize = 0;
                for (cmds.items) |c| switch (c) {
                    .navigate => |n| navs.append(gpa, n) catch oom(),
                    .prompt => |r| prompt_request = r,
                    .ex => |line| ex_line = line,
                    else => {
                        cmds.items[kept] = c;
                        kept += 1;
                    },
                };
                const run = cmds.items[0..kept];
                for (run) |c| if (c == .select and c.select == .move_visual_line) {
                    s.setVisualWrap(o.arena(), v, m);
                    break;
                };
                s.fillClipboardRegisters(v, run);
                // Only a search reports where it went from.
                const primary_before: ?SelectionRange = for (run) |c| {
                    if (c == .select and (c.select == .search_next or c.select == .search_toward)) break s.primaryRange(v, m);
                } else null;
                defer s.reportKeyOutcome(v, m, run, primary_before, &before_version);
                const clip_seq = s.registers.clipboard_seq;
                // Not after an undo, which would then have the refill to undo next.
                const edits = for (run) |c| {
                    if (c == .edit) break true;
                } else false;
                if (if (edits) s.cellSpec(m) else null) |spec| {
                    s.editCells(o.arena(), v, m, &spec, run, mode_before);
                } else m.doc.executeAllFor(&v.ctx, &s.registers, run);
                if (s.registers.clipboard_seq != clip_seq) s.publishClipboard(o);
            },
            .paste => |text| if (m.read_only) {
                s.setStatus(v, "{s} is read-only", .{m.title});
            } else if (s.breaksCell(o.arena(), v, m, null)) {
                s.setStatus(v, "a cursor is on a hidden cell marker", .{});
            } else if (text.len > 0) {
                if (v.dialect.mode() == .insert) {
                    m.doc.executeFor(&v.ctx, &s.registers, .{ .edit = .{ .insert_text = text } });
                } else {
                    m.doc.executeAllFor(&v.ctx, &s.registers, &.{
                        .{ .history = .begin_transaction },
                        .{ .edit = .{ .insert_text = text } },
                        .{ .history = .commit_transaction },
                    });
                }
            },
            .mouse => |me| s.handleMouse(v, m, me),
        }
        if (ex_line) |line| {
            s.clearCompletion(v);
            return s.executeCommandPrompt(o, view_id, line);
        }
        const doc_changed = !m.doc.snapshot().version.eql(&before_version) or m.isDirty() != before_dirty;
        s.warnFirstChangeWriteProtected(v, m, before_dirty);
        for (navs.items) |n| s.runNav(o, v, m, n);
        if (prompt_request) |r| s.openPrompt(v, m, r);
        if (v.prompt != null or v.nav.picker != null) {
            s.clearCompletion(v);
        } else {
            s.refreshCompletion(o, v, m, event, doc_changed);
        }

        const diff = s.buildViewDiff(o, view_id) orelse return o.fail(view_id, "unknown view {f}", .{vfmt(view_id)});
        o.reply(.{ .view_update = diff });
        if (doc_changed) s.broadcastsForOtherViews(o, doc_id, view_id);
    }

    /// Ends what the dialect keeps open between keys, before something other than a key of its
    /// own (`event`, or null for the server's doing) acts on the view: see `Dialect.interrupt`.
    fn interruptKeys(s: *Server, v: *ViewSession, event: ?input.InputEvent) void {
        const m = s.documents.get(v.document_id) orelse return;
        var cmds: std.ArrayList(Command) = .empty;
        defer cmds.deinit(s.gpa);
        v.dialect.interrupt(s.gpa, event, &cmds);
        m.doc.executeAllFor(&v.ctx, &s.registers, cmds.items);
    }

    /// Runs the command line a key is bound to. It may close the view.
    fn runBoundCommand(s: *Server, o: *Outcome, v: *ViewSession, line: []const u8) void {
        const view_id = v.id;
        s.interruptKeys(v, null);
        s.executeCommandPrompt(o, view_id, line);
        // A command that moved the cursor left no region for an Emacs mark to go on with.
        const now = s.views.get(view_id) orelse return;
        const m = s.documents.get(now.document_id) orelse return;
        if (now.dialect == .emacs and s.primaryRange(now, m).isEmpty()) now.dialect.emacs.mark = false;
    }

    /// Types a binding's `send`, which is written for normal mode. Emacs has none and would
    /// type the keys, so the view is a Helix one, in normal mode, until the last of them.
    fn sendNormalKeys(s: *Server, o: *Outcome, v: *ViewSession, seq: u64, keys: []const input.KeyEvent) void {
        const view_id = v.id;
        const emacs = v.dialect_kind == .emacs and keys.len > 0;
        if (emacs) {
            s.interruptKeys(v, null);
            v.dialect_kind = .helix;
            v.dialect = .init(.helix);
            if (s.documents.get(v.document_id)) |m| m.doc.executeFor(&v.ctx, &s.registers, .{ .set_mode = .normal });
        }
        for (keys) |k| {
            s.handleInputWith(o, view_id, seq, .{ .key = k }, .sent);
            // The key may have closed the view.
            if (!s.views.contains(view_id)) return;
        }
        if (!emacs) return;
        const now = s.views.get(view_id).?;
        // The keys may have switched the dialect.
        if (now.dialect_kind != .helix) return;
        if (s.documents.get(now.document_id)) |m| {
            if (now.dialect.mode() == .insert) m.doc.executeFor(&now.ctx, &s.registers, .{ .history = .commit_transaction });
            m.doc.executeFor(&now.ctx, &s.registers, .{ .select = .collapse_to_cursor });
            now.dialect_kind = .emacs;
            now.dialect = .init(.emacs);
            s.enterRest(now, m);
        }
    }

    /// The plugin mode `v` is in. Another buffer, or insert or select mode, hides it.
    fn pluginMode(v: *const ViewSession) ?*const plugin_keys.Mode {
        const pm = v.plugin_mode orelse return null;
        return if (pm.document_id == v.document_id and v.dialect.atRest()) pm.mode else null;
    }

    const KeyMatch = union(enum) {
        /// The user's binding: a command line.
        command: []const u8,
        /// A plugin's, with the plugin's id.
        plugin: struct { *const plugin_keys.Binding, []const u8 },
        prefix,
        none,
    };

    fn keyBuffer(s: *const Server, v: *const ViewSession) ?plugin_keys.Buffer {
        const m = s.documents.get(v.document_id) orelse return null;
        return .{ .path = m.path, .rope = m.doc.rope() };
    }

    /// What `keys` are bound to: by the plugin mode on top, then, for the keys that mode
    /// leaves to the editor, by the user, then by plugins.
    fn lookupKeys(s: *const Server, v: *const ViewSession, keys: []const input.KeyEvent) KeyMatch {
        const buffer = s.keyBuffer(v) orelse return .none;
        if (pluginMode(v)) |mode| {
            const match, const id = s.plugin_keys.lookup(mode, "", buffer, keys);
            switch (match) {
                .binding => |b| return .{ .plugin = .{ b, id } },
                .prefix => return .prefix,
                .none => if (!plugin_keys.passes(keys[0])) return .none,
            }
        }
        const user = s.config.keymap.lookup(v.dialect_kind, keymapMode(v), keys);
        if (user == .command) return .{ .command = user.command };
        const match, const id = s.plugin_keys.lookup(null, @tagName(keymapMode(v)), buffer, keys);
        // The user's longer binding waits for the rest of its keys.
        if (user == .prefix or match == .prefix) return .prefix;
        return if (match == .binding) .{ .plugin = .{ match.binding, id } } else .none;
    }

    /// Puts `v` in `normal`, `insert` or a mode of `plugin_id`; false when there is no such
    /// mode or the buffer cannot be typed in.
    fn enterMode(s: *Server, v: *ViewSession, plugin_id: []const u8, name: []const u8) bool {
        const insert = std.mem.eql(u8, name, "insert");
        const mode = s.plugin_keys.findMode(plugin_id, name);
        if (mode == null and !insert and !std.mem.eql(u8, name, "normal")) return false;
        const m = s.documents.get(v.document_id) orelse return false;
        if (insert and m.read_only) return false;
        v.keys_pending.clearRetainingCapacity();
        s.clearCompletion(v);
        s.interruptKeys(v, null);
        s.toNormal(v, m);
        v.plugin_mode = if (mode) |x| .{ .mode = x, .document_id = v.document_id } else null;
        if (insert and v.dialect.mode() != .insert) s.feedDialect(v, m, .char('i'));
        return true;
    }

    fn toNormal(s: *Server, v: *ViewSession, m: *ManagedDocument) void {
        // One Escape ends a sequence, the next the mode.
        for (0..3) |_| {
            if (v.dialect.atRest() and !v.dialect.hasPendingInput()) break;
            s.feedDialect(v, m, .key(.escape));
        }
    }

    /// Puts a view just given `m` or its dialect in the state the dialect starts from. Views
    /// start in normal mode; Emacs has none, and its point is where the block cursor starts.
    fn enterRest(s: *Server, v: *ViewSession, m: *ManagedDocument) void {
        if (v.dialect_kind != .emacs) return;
        m.doc.executeAllFor(&v.ctx, &s.registers, &.{ .{ .set_mode = .insert }, .{ .select = .place_point_at_start } });
    }

    /// Has the dialect take `key` as typed, for a key that only changes the mode.
    fn feedDialect(s: *Server, v: *ViewSession, m: *ManagedDocument, key: input.KeyEvent) void {
        var cmds: std.ArrayList(Command) = .empty;
        defer cmds.deinit(s.gpa);
        v.dialect.onKey(s.gpa, key, &cmds);
        m.doc.executeAllFor(&v.ctx, &s.registers, cmds.items);
    }

    /// `ui.set_mode`.
    pub fn setModeForView(s: *Server, o: *Outcome, plugin_id: []const u8, view_id: ?ViewId, name: []const u8) bool {
        const v = s.resolveView(view_id) orelse return false;
        if (!s.enterMode(v, plugin_id, name)) return false;
        if (s.buildViewDiff(o, v.id)) |diff| o.broadcast(v.id, .{ .view_update = diff });
        return true;
    }

    /// Rows the wheel scrolls at a time.
    const wheel_rows = 3;

    /// A click puts the cursor under the pointer and a drag extends the selection to it; the
    /// wheel scrolls the view, taking the cursor along when it would leave it.
    fn handleMouse(s: *Server, v: *ViewSession, m: *ManagedDocument, me: input.MouseEvent) void {
        const r_ = m.doc.rope();
        const max_row = r_.maxPoint().row;
        switch (me.kind) {
            .press, .drag => {
                const p = me.point orelse return;
                const row = @min(p.line, max_row);
                const offset = r_.clipOffset(r_.pointToOffset(.{ .row = row, .column = @min(p.column_byte, r_.lineLen(row)) }), .left);
                if (me.kind == .press) return m.doc.setCursorFor(&v.ctx, offset);
                var set = m.doc.selectionsFor(&v.ctx);
                defer set.deinit(s.gpa);
                // The Emacs point is between characters: no block cursor to take in.
                const extended: SelectionRange = if (v.dialect_kind == .emacs)
                    .init(set.primary().anchor, offset)
                else
                    set.primary().putCursor(r_, offset, true);
                m.doc.setSelectionsFor(&v.ctx, .single(s.gpa, extended));
            },
            .scroll_up, .scroll_down => {
                const opts = s.viewOptions(m);
                const ed_rows = layout.editorRowsForLayout(v.size.width, v.size.height, opts.layout);
                const margin: u32 = @min(opts.scrolloff, (@max(ed_rows, 1) - 1) / 2);
                v.scroll.sub_line_row_offset = 0;
                v.scroll.top_line = if (me.kind == .scroll_down)
                    @min(v.scroll.top_line + wheel_rows, max_row)
                else
                    v.scroll.top_line -| wheel_rows;
                // The cursor's line, kept inside the view and its margins.
                var sel = m.doc.selectionsFor(&v.ctx);
                defer sel.deinit(s.gpa);
                const cur = r_.offsetToPoint(sel.primary().cursor(r_));
                const lo = @min(v.scroll.top_line + (if (v.scroll.top_line > 0) margin else 0), max_row);
                const hi = @max(v.scroll.top_line + ed_rows -| 1 -| margin, lo);
                const row = std.math.clamp(cur.row, lo, @min(hi, max_row));
                if (row == cur.row) return;
                const offset = r_.clipOffset(r_.pointToOffset(.{ .row = row, .column = @min(cur.column, r_.lineLen(row)) }), .left);
                m.doc.setCursorFor(&v.ctx, offset);
            },
        }
    }

    fn clearCompletion(s: *Server, v: *ViewSession) void {
        if (v.completion) |*c| c.deinit(s.gpa);
        v.completion = null;
        if (v.nav.pending) |*p| switch (p.kind) {
            .completion => {
                p.kind.deinit(s.gpa);
                v.nav.pending = null;
            },
            else => {},
        };
    }

    /// The bytes of `point`'s line before `point`, allocated in `gpa`.
    fn linePrefix(gpa: Allocator, rope: *const rope_mod.Rope, point: rope_types.Point) []u8 {
        var buf: std.ArrayList(u8) = .empty;
        const start = rope.pointToOffset(.{ .row = point.row, .column = 0 });
        const end = rope.pointToOffset(point);
        var chunks = rope.chunksInRange(start, end);
        while (chunks.next()) |chunk| buf.appendSlice(gpa, chunk) catch oom();
        return buf.toOwnedSlice(gpa) catch oom();
    }

    /// The byte length of the identifier-like suffix of `text`.
    fn wordSuffixLen(text: []const u8) usize {
        var i = text.len;
        while (i > 0) {
            const c = text[i - 1];
            if (c >= 0x80 or std.ascii.isAlphanumeric(c) or c == '_') {
                i -= 1;
            } else break;
        }
        return text.len - i;
    }

    /// Requests completions while typing in insert mode, or closes a stale menu.
    fn refreshCompletion(s: *Server, o: *Outcome, v: *ViewSession, m: *ManagedDocument, event: input.InputEvent, doc_changed: bool) void {
        const typing = switch (event) {
            .mouse => false,
            .paste => |text| text.len > 0,
            .key => |key| switch (key.code) {
                .backspace, .delete => true,
                .char => |c| !key.modifiers.ctrl and !key.modifiers.alt and c.cp >= 0x20,
                else => false,
            },
        };
        if (v.dialect.mode() != .insert or m.read_only or !doc_changed or !typing) {
            s.clearCompletion(v);
            return;
        }
        const path = m.path orelse {
            s.clearCompletion(v);
            return;
        };
        if (s.config.lsp_specs.len == 0 or !layout.completionFits(v.size.width, v.size.height, s.config.layoutOptions())) {
            s.clearCompletion(v);
            return;
        }
        const gpa = s.gpa;
        var sel = m.doc.selectionsFor(&v.ctx);
        defer sel.deinit(gpa);
        const rope = m.doc.rope();
        const point = rope.offsetToPoint(sel.primary().cursor(rope));
        const prefix = linePrefix(gpa, rope, point);
        defer gpa.free(prefix);
        const word_len = wordSuffixLen(prefix);
        const before_word = if (word_len < prefix.len) prefix[prefix.len - word_len - 1] else 0;
        const trigger = word_len > 0 or before_word == '.' or before_word == ':';
        if (!trigger) {
            s.clearCompletion(v);
            return;
        }
        const token = s.nextToken(o, v, .{
            .completion = .{
                .doc_id = v.document_id,
                .version = m.doc.snapshot().version.clone(gpa) catch oom(),
                // At the word's start, as Helix and VS Code do, so the menu stays put while typing.
                .anchor = .{ .line = point.row, .column_byte = point.column - @as(u32, @intCast(word_len)) },
            },
        });
        const job = s.viewJob(token, v.id, .{ .completion = .{ .path = path, .line = point.row, .col = point.column } });
        o.jobs.append(o.arena(), .{ .view = job }) catch oom();
    }

    /// Applies the selected completion entry over the word before the cursor.
    fn acceptCompletion(s: *Server, o: *Outcome, v: *ViewSession) void {
        const gpa = s.gpa;
        const completion = if (v.completion) |c| c else return;
        const m = s.documents.get(v.document_id) orelse {
            s.clearCompletion(v);
            return s.replyViewDiff(o, v.id);
        };
        if (completion.items.len == 0) {
            s.clearCompletion(v);
            return s.replyViewDiff(o, v.id);
        }
        s.interruptKeys(v, null);
        const item = completion.items[@min(completion.selected, completion.items.len - 1)];
        var sel = m.doc.selectionsFor(&v.ctx);
        defer sel.deinit(gpa);
        const rope = m.doc.rope();
        const point = rope.offsetToPoint(sel.primary().cursor(rope));
        const prefix = linePrefix(gpa, rope, point);
        defer gpa.free(prefix);
        // shortcut: the word before the cursor is replaced with insert_text; a server's
        // textEdit range and additionalTextEdits are ignored until snippet edits are needed.
        const remove_len: u32 = @intCast(wordSuffixLen(prefix));
        const start_point: rope_types.Point = .{ .row = point.row, .column = point.column -| remove_len };
        const start_off = rope.pointToOffset(start_point);
        const edit: Document.PointEdit = .{ .start = start_point, .end = point, .new_text = item.insert_text };
        _ = m.doc.applyPointEditsFor(&v.ctx, &.{edit}) catch {
            s.clearCompletion(v);
            return s.replyViewDiff(o, v.id);
        };
        m.doc.setCursorFor(&v.ctx, start_off + item.insert_text.len);
        s.clearCompletion(v);
        const diff = s.buildViewDiff(o, v.id) orelse return;
        o.reply(.{ .view_update = diff });
        s.broadcastsForOtherViews(o, v.document_id, v.id);
    }

    /// Before a paste from `+` or `*`, takes the system clipboard into that register, unless
    /// it still holds what the register does (which keeps a multi-cursor yank's parts).
    fn fillClipboardRegisters(s: *Server, v: *const ViewSession, cmds: []const Command) void {
        if (s.config.clipboard != .auto) return;
        const provider = s.config.clipboard_provider orelse return;
        const gpa = s.gpa;
        for (cmds) |c| {
            if (c != .edit or c.edit != .paste) continue;
            const reg = c.edit.paste.register;
            if (!RegisterBank.isClipboard(reg)) continue;
            const text = clipboard.read(gpa, s.io, provider) orelse return;
            const current = s.registers.joined(gpa, reg);
            defer if (current) |cur| gpa.free(cur);
            if (text.len == 0 or (current != null and std.mem.eql(u8, current.?, text))) {
                gpa.free(text);
                return;
            }
            const vals = gpa.alloc([]u8, 1) catch oom();
            vals[0] = text;
            // Vim pastes a copied line as a line; Helix pastes text as it is.
            const linewise = v.dialect_kind == .vim and std.mem.endsWith(u8, text, "\n");
            s.registers.set(gpa, reg, vals, linewise);
            return;
        }
    }

    /// After a yank into `+` or `*`: the client puts it on the clipboard with OSC 52, and so
    /// does the clipboard command when there is one.
    fn publishClipboard(s: *Server, o: *Outcome) void {
        if (s.config.clipboard == .none) return;
        const text = s.registers.joined(o.arena(), s.registers.clipboard_register) orelse return;
        o.reply(.{ .set_clipboard = .{ .text = text } });
        if (s.config.clipboard == .auto) if (s.config.clipboard_provider) |p| clipboard.write(s.gpa, s.io, p, text);
    }

    /// Carries out a navigation command, queuing what needs the index to run off the lock.
    fn runNav(s: *Server, o: *Outcome, v: *ViewSession, m: *ManagedDocument, cmd: command.NavCommand) void {
        const gpa = s.gpa;
        // The view's document path and primary cursor, as `cursor_of` has them.
        var sel = m.doc.selectionsFor(&v.ctx);
        defer sel.deinit(gpa);
        const rope = m.doc.rope();
        const point = rope.offsetToPoint(sel.primary().cursor(rope));
        switch (cmd) {
            .jump_back => {
                const target = v.nav.jumps.back(.{ .doc = m.id, .point = point });
                if (target) |j| s.jumpInView(o, v, j.doc, j.point, false) else s.setStatus(v, "no earlier jump", .{});
            },
            .jump_forward => {
                const target = v.nav.jumps.forward();
                if (target) |j| s.jumpInView(o, v, j.doc, j.point, false) else s.setStatus(v, "no later jump", .{});
            },
            .file_at_cursor => s.openLocationAtCursor(o, v, m, point),
            .prev_prompt, .next_prompt => s.moveToPrompt(o, v, m, point, cmd == .next_prompt),
            .workspace_symbols => v.nav.picker = nav.Picker.init(gpa, "workspace symbols", .symbols, &.{}),
            .grep => v.nav.picker = nav.Picker.init(gpa, "grep", .grep, &.{}),
            .buffers => s.openBufferPicker(o, v),
            .files => s.requestFiles(o, v),
            .document_symbols => {
                const path = m.path orelse return s.setStatus(v, "the buffer has no file", .{});
                const token = s.nextToken(o, v, .document_symbols);
                const job = s.viewJob(token, v.id, .{ .query = .{ .document_symbols = .{ .path = path } } });
                o.jobs.append(o.arena(), .{ .view = job }) catch oom();
            },
            .hover => {
                const path = m.path orelse return s.setStatus(v, "the buffer has no file", .{});
                const token = s.nextToken(o, v, .{ .hover = .{ .line = point.row, .column_byte = point.column } });
                const job = s.viewJob(token, v.id, .{ .hover = .{ .path = path, .line = point.row, .col = point.column } });
                o.jobs.append(o.arena(), .{ .view = job }) catch oom();
            },
            .definition, .type_definition, .implementation, .references => {
                const path = m.path orelse return s.setStatus(v, "the buffer has no file", .{});
                const target: query_.QueryTarget = .{ .position = .{ .path = path, .line = point.row, .col = point.column } };
                const q: query_.Query = switch (cmd) {
                    .definition => .{ .definition = .{ .target = target, .kinds = &.{} } },
                    .type_definition => .{ .type_definition = .{ .target = target } },
                    .implementation => .{ .implementation = .{ .target = target } },
                    else => .{ .references = .{ .target = target, .limit = 2000 } },
                };
                const token = s.nextToken(o, v, .{ .goto = cmd });
                const job = s.viewJob(token, v.id, .{ .query = q });
                o.jobs.append(o.arena(), .{ .view = job }) catch oom();
            },
        }
    }

    fn nextToken(s: *Server, o: *Outcome, v: *ViewSession, kind: nav.PendingNav) u64 {
        s.next_query_token += 1;
        const token = s.next_query_token;
        var replaced: ?nav.PendingNav = null;
        if (v.nav.pending) |old| replaced = old.kind;
        v.nav.pending = .{ .token = token, .kind = kind };
        if (replaced) |*old| {
            defer old.deinit(s.gpa);
            // A save waiting for its formatting is not dropped with it: it saves as the
            // buffer is. It stays open even after `:wq`, as the caller still holds the view.
            if (old.* == .format) if (old.format.save) |_| {
                s.saveNow(o, v.id, old.format.doc_id, false);
                s.setStatus(v, "written without formatting: the format answer was overtaken", .{});
            };
        }
        return token;
    }

    /// A view navigation job, holding cheap copies of the open documents' ropes. The strings
    /// in `request` and `ctx` are cloned into the job's own arena.
    fn viewJob(s: *Server, token: u64, view_id: ViewId, request: ViewRequest) *ViewJob {
        const gpa = s.gpa;
        const job = gpa.create(ViewJob) catch oom();
        job.* = .{ .arena_state = .init(gpa), .view = view_id, .token = token, .request = undefined, .ctx = .{} };
        const a = job.arena_state.allocator();
        switch (request) {
            .query => |q| job.request = .{ .query = clone.clone(query_.Query, a, q) catch oom() },
            .files => job.request = .files,
            .hover => |h| job.request = .{ .hover = .{
                .path = a.dupe(u8, h.path) catch oom(),
                .line = h.line,
                .col = h.col,
            } },
            .completion => |comp| job.request = .{ .completion = .{
                .path = a.dupe(u8, comp.path) catch oom(),
                .line = comp.line,
                .col = comp.col,
            } },
            .format => |f| job.request = .{ .format = .{
                .path = a.dupe(u8, f.path) catch oom(),
                .tab_size = f.tab_size,
                .insert_spaces = f.insert_spaces,
            } },
        }
        job.ctx = s.snapshotDocs(a);
        return job;
    }

    /// Snapshots the open documents into a context; everything is allocated in `arena`, the
    /// ropes with the server's allocator (freed by the job's `destroy`).
    fn snapshotDocs(s: *Server, arena: Allocator) services.QueryContext {
        var docs: std.ArrayList(services.OpenDoc) = .empty;
        for (s.documents.values()) |m| {
            const path = m.path orelse continue;
            docs.append(arena, .{
                .id = m.id,
                .path = arena.dupe(u8, path) catch oom(),
                .version = m.doc.snapshot().version.clone(arena) catch oom(),
                .rope = m.doc.rope().clone(s.gpa),
                .dirty = m.isDirty(),
            }) catch oom();
        }
        return .{ .docs = docs.items, .capture = s.captureStatus() };
    }

    /// Replaces the diagnostics of the document at `d.path` (if open) and adds the update of
    /// every view showing it to `o`, returning the event for subscribers. The diagnostics are
    /// anchored in the text their points describe, so they move with later edits.
    pub fn setDiagnostics(s: *Server, o: *Outcome, source: []const u8, d: sup.FileDiagnostics) events.Event {
        const a = o.arena();
        const items = a.alloc(events.DiagnosticItem, d.items.len) catch oom();
        for (items, d.items) |*it, di| it.* = .{
            .line = di.start.row,
            .col = di.start.column,
            .end_line = di.end.row,
            .end_col = di.end.column,
            .severity = di.severity,
            .message = a.dupe(u8, di.message) catch oom(),
            .code = if (di.code) |c| a.dupe(u8, c) catch oom() else null,
            .source = a.dupe(u8, di.source orelse source) catch oom(),
        };
        const event: events.Event = .{ .diagnostics = .{
            .path = a.dupe(u8, d.path) catch oom(),
            .items = items,
        } };
        const doc_id = s.path_index.get(d.path) orelse return event;
        const m = s.documents.get(doc_id) orelse return event;
        const current = m.doc.snapshot();
        // Anchor in the text the points describe; a basis from another buffer (the document
        // was reopened) cannot anchor here, so fall back to the current text.
        const basis = if (d.basis) |b|
            (if (b.remote_id == current.remote_id and !b.version.changedSince(&current.version)) b else current)
        else
            current;
        const rope = basis.asRope();
        const clamp = struct {
            fn at(r: *const rope_mod.Rope, p: rope_mod.Point) rope_mod.Point {
                const max = r.maxPoint();
                if (p.row > max.row) return max;
                return .{ .row = p.row, .column = @min(p.column, r.lineLen(p.row)) };
            }
        }.at;
        // Anchor and sort the new diagnostics in the outcome arena first, so identical
        // republishes from a language server cost no view updates.
        const fresh = a.alloc(lsp_sync.StoredDiagnostic, d.items.len) catch oom();
        for (fresh, d.items) |*dst, di| {
            const first_line = di.message[0 .. std.mem.indexOfScalar(u8, di.message, '\n') orelse di.message.len];
            dst.* = .{
                .start = basis.anchorAfter(rope.pointToOffset(clamp(rope, di.start))),
                .end = basis.anchorBefore(rope.pointToOffset(clamp(rope, di.end))),
                .severity = di.severity,
                .message = chars.trimWhitespace(first_line),
            };
        }
        // Least severe first: the client draws later marks over earlier ones.
        const lessThan = struct {
            fn f(_: void, x: lsp_sync.StoredDiagnostic, y: lsp_sync.StoredDiagnostic) bool {
                return @backingInt(x.severity) > @backingInt(y.severity);
            }
        }.f;
        std.mem.sort(lsp_sync.StoredDiagnostic, fresh, {}, lessThan);
        var same = fresh.len == m.diagnostics.items.len;
        if (same) for (fresh, m.diagnostics.items) |new, old| {
            if (new.severity != old.severity or !std.mem.eql(u8, new.message, old.message) or
                !current.canResolve(&old.start) or !current.canResolve(&old.end) or
                current.offsetForAnchor(&new.start) != current.offsetForAnchor(&old.start) or
                current.offsetForAnchor(&new.end) != current.offsetForAnchor(&old.end))
            {
                same = false;
                break;
            }
        };
        if (same) return event;
        for (m.diagnostics.items) |old| s.gpa.free(old.message);
        m.diagnostics.clearRetainingCapacity();
        for (fresh) |new| {
            m.diagnostics.append(s.gpa, .{
                .start = new.start,
                .end = new.end,
                .severity = new.severity,
                .message = s.gpa.dupe(u8, new.message) catch oom(),
            }) catch oom();
        }
        for (s.views.values()) |v| {
            if (v.document_id != doc_id) continue;
            if (s.buildViewDiff(o, v.id)) |diff| o.broadcast(v.id, .{ .view_update = diff });
        }
        return event;
    }

    /// Shows buffer `doc` in `v` where the view last left it (its start the first time),
    /// recording the jump.
    fn switchToDocument(s: *Server, o: *Outcome, v: *ViewSession, doc: DocumentId) void {
        const point = v.last_points.get(doc) orelse rope_types.Point{ .row = 0, .column = 0 };
        s.jumpInView(o, v, doc, point, true);
    }

    /// The open buffers for `v`, most recently shown first and the current one last.
    fn bufferOrder(s: *const Server, arena: Allocator, v: *const ViewSession) []DocumentId {
        var out: std.ArrayList(DocumentId) = .empty;
        var i = v.mru.items.len;
        while (i > 0) {
            i -= 1;
            const id = v.mru.items[i];
            if (id != v.document_id and s.documents.contains(id)) out.append(arena, id) catch oom();
        }
        for (s.documents.keys()) |id| {
            if (id == v.document_id or std.mem.indexOfScalar(DocumentId, out.items, id) != null) continue;
            out.append(arena, id) catch oom();
        }
        out.append(arena, v.document_id) catch oom();
        return out.items;
    }

    /// What the buffer picker and `:b` call a buffer.
    fn bufferName(s: *const Server, arena: Allocator, m: *const ManagedDocument) []const u8 {
        return if (m.path) |p| s.displayPath(arena, p) else m.title;
    }

    /// Asks the language server covering `v`'s document to format it.
    /// With `then_save`, the answer's edits are applied and the buffer saved, whatever the
    /// language server says.
    fn requestFormat(s: *Server, o: *Outcome, v: *ViewSession, then_save: ?nav.SaveAfter) void {
        const m = s.documents.get(v.document_id) orelse return;
        if (m.read_only) return s.setStatus(v, "buffer is read-only", .{});
        const path = m.path orelse return s.setStatus(v, "buffer has no file path", .{});
        if (s.cellSpec(m) != null) return s.setStatus(v, "cannot format a buffer shown as cells", .{});
        const token = s.nextToken(o, v, .{ .format = .{
            .doc_id = v.document_id,
            .version = m.doc.snapshot().version.clone(s.gpa) catch oom(),
            .save = then_save,
        } });
        const job = s.viewJob(token, v.id, .{ .format = .{
            .path = path,
            .tab_size = m.settings.tab_width,
            .insert_spaces = m.settings.insert_spaces,
        } });
        o.jobs.append(o.arena(), .{ .view = job }) catch oom();
    }

    /// Asks for the workspace's files. The picker opens at once in its loading state so the
    /// user can type the query while the list is gathered; the answer fills it in.
    fn requestFiles(s: *Server, o: *Outcome, v: *ViewSession) void {
        if (s.workspace_root == null) return s.setStatus(v, "no workspace root", .{});
        const token = s.nextToken(o, v, .files);
        if (v.nav.picker) |*old| old.deinit();
        v.nav.picker = nav.Picker.init(s.gpa, "files", null, &.{});
        v.nav.picker.?.line_suffix = s.config.path_line;
        v.nav.picker.?.loading = true;
        v.nav.picker.?.token = token;
        const job = s.viewJob(token, v.id, .files);
        o.jobs.append(o.arena(), .{ .view = job }) catch oom();
    }

    /// The file picker over `paths` (relative to the root). Files already open switch to
    /// their buffer, where the view left it.
    fn openFilePicker(s: *Server, o: *Outcome, v: *ViewSession, paths: []const []const u8) void {
        const arena = o.arena();
        const root = s.workspace_root.?;
        const entries = arena.alloc(nav.PickerEntry, paths.len) catch oom();
        for (entries, paths) |*e, rel| {
            const abs = std.fs.path.join(arena, &.{ root, rel }) catch oom();
            e.* = .{ .label = rel, .detail = "", .loc = .{ .path = abs, .line = 0, .col = 0 }, .doc = s.path_index.get(abs) };
        }
        v.nav.picker.?.setEntries(entries);
    }

    fn openBufferPicker(s: *Server, o: *Outcome, v: *ViewSession) void {
        const arena = o.arena();
        const order = s.bufferOrder(arena, v);
        const entries = arena.alloc(nav.PickerEntry, order.len) catch oom();
        for (entries, order) |*e, id| {
            const m = s.documents.get(id).?;
            e.* = .{
                .label = s.bufferName(arena, m),
                .detail = std.fmt.allocPrint(arena, "{d}{s}{s}{s}", .{
                    @backingInt(id),
                    if (m.isDirty()) " [+]" else "",
                    if (m.read_only or m.write_protected) " [RO]" else "",
                    if (id == v.document_id) " (current)" else "",
                }) catch oom(),
                .loc = .{ .path = m.path orelse "", .line = 0, .col = 0 },
                .doc = id,
            };
        }
        if (v.nav.picker) |*old| old.deinit();
        v.nav.picker = nav.Picker.init(s.gpa, "buffers", null, entries);
    }

    /// `:b <arg>`: a buffer number, the buffer named `arg`, or the one buffer whose name
    /// contains `arg`.
    fn findBuffer(s: *const Server, o: *Outcome, arg: []const u8, why: *[]const u8) ?DocumentId {
        if (std.fmt.parseInt(u64, arg, 10)) |n| {
            for (s.documents.keys()) |id| if (@backingInt(id) == n) return id;
            why.* = std.fmt.allocPrint(o.arena(), "no buffer {d}", .{n}) catch oom();
            return null;
        } else |_| {}
        // A name or file name that is exactly `arg` wins over names that merely contain it.
        for (s.documents.values()) |m| {
            const name = s.bufferName(o.arena(), m);
            if (std.mem.eql(u8, name, arg) or std.mem.eql(u8, std.fs.path.basename(name), arg)) return m.id;
        }
        var found: ?DocumentId = null;
        var count: usize = 0;
        for (s.documents.values()) |m| {
            if (std.ascii.findIgnoreCase(s.bufferName(o.arena(), m), arg) == null) continue;
            found = m.id;
            count += 1;
        }
        if (count == 1) return found;
        why.* = if (count == 0)
            std.fmt.allocPrint(o.arena(), "no buffer matches {s}", .{arg}) catch oom()
        else
            std.fmt.allocPrint(o.arena(), "{d} buffers match {s}", .{ count, arg }) catch oom();
        return null;
    }

    /// `:bn` / `:bp`: the next or previous buffer by number, wrapping around.
    fn cycleBuffer(s: *Server, o: *Outcome, v: *ViewSession, forward: bool) void {
        const ids = o.arena().dupe(DocumentId, s.documents.keys()) catch oom();
        std.mem.sortUnstable(DocumentId, ids, {}, struct {
            fn lessThan(_: void, a: DocumentId, b: DocumentId) bool {
                return @backingInt(a) < @backingInt(b);
            }
        }.lessThan);
        const at = std.mem.indexOfScalar(DocumentId, ids, v.document_id) orelse 0;
        const next = if (forward) (at + 1) % ids.len else (at + ids.len - 1) % ids.len;
        if (ids[next] != v.document_id) s.switchToDocument(o, v, ids[next]);
    }

    /// Detaches dedicated split views for `doc_id` (keeping at least one view on the
    /// server), moves any remaining views off `doc_id`, scrubs view references to it, and
    /// removes the document. Returns whether `requesting_view` itself was detached.
    /// Callers must have already cleared `m.owner_plugin` if they handle notification
    /// themselves (or suppress it).
    fn closeDocumentAndViews(s: *Server, o: *Outcome, doc_id: DocumentId, requesting_view: ?ViewId) bool {
        var to_detach: std.ArrayList(ViewId) = .empty;
        for (s.views.values()) |other| {
            if (other.document_id == doc_id and other.dedicated_split_doc == doc_id) {
                to_detach.append(o.arena(), other.id) catch oom();
            }
        }
        var detached_self = false;
        for (to_detach.items) |vid| {
            if (s.views.count() <= 1) break;
            if (requesting_view != null and vid == requesting_view.?) {
                detached_self = true;
                o.detached_view = vid;
                o.reply(.{ .view_detached = .{ .view_id = vid } });
            } else {
                o.broadcast(vid, .{ .view_detached = .{ .view_id = vid } });
            }
            _ = s.detachView(o, vid);
        }

        var scratch: ?DocumentId = null;
        for (s.views.values()) |other| {
            if (other.document_id != doc_id) continue;
            const order = s.bufferOrder(o.arena(), other);
            // The current buffer is last; the first is the most recent other one.
            const target = if (order.len >= 2) order[0] else scratch orelse blk: {
                scratch = s.openScratchDocument("");
                break :blk scratch.?;
            };
            // Not recorded: the jump list would lead back to a closed buffer.
            s.jumpInView(o, other, target, other.last_points.get(target) orelse .{ .row = 0, .column = 0 }, false);
            if (requesting_view == null or other.id != requesting_view.?) {
                if (s.buildViewDiff(o, other.id)) |diff| o.broadcast(other.id, .{ .view_update = diff });
            }
        }
        for (s.views.values()) |other| {
            _ = other.last_points.remove(doc_id);
            removeId(&other.mru, doc_id);
            if (other.pending_split) |sp| if (sp.doc_id == doc_id) {
                other.pending_split = null;
            };
        }
        s.removeDocument(doc_id);
        return detached_self;
    }

    /// `:bd[!]`: closes the view's buffer. Dedicated split panes for a virtual buffer are
    /// detached (while another view remains); every other view showing it moves to the
    /// buffer it showed before (another open one, or a new scratch buffer).
    fn deleteBuffer(s: *Server, o: *Outcome, view_id: ViewId, force: bool) void {
        const v = s.views.get(view_id) orelse return o.fail(view_id, "unknown view {f}", .{vfmt(view_id)});
        const doc = v.document_id;
        const m = s.documents.get(doc) orelse return o.fail(view_id, "unknown document {f}", .{dfmt(doc)});
        if (s.isCaptureDoc(doc)) return o.fail(view_id, "the capture buffer stays open", .{});
        if (m.isDirty() and !force) return o.fail(view_id, "unsaved changes (add ! to override)", .{});
        // Take ownership of `owner_plugin` before detaching dedicated split panes so
        // `detachView` and `jumpInView` do not remove `doc` or emit a duplicate
        // `virtual_buffer_closed`.
        const owner_plugin: ?[]u8 = if (m.path == null) m.owner_plugin else null;
        if (owner_plugin != null) m.owner_plugin = null;
        defer if (owner_plugin) |p| s.gpa.free(p);

        const detached_self = s.closeDocumentAndViews(o, doc, view_id);
        if (owner_plugin) |owner| s.emitVirtualBufferClosed(o, owner, doc);
        if (!detached_self) s.replyViewDiff(o, view_id);
    }

    /// `:e!`: the view's buffer becomes its file again (undoably).
    fn revertBuffer(s: *Server, o: *Outcome, view_id: ViewId) void {
        const v = s.views.get(view_id) orelse return o.fail(view_id, "unknown view {f}", .{vfmt(view_id)});
        const m = s.documents.get(v.document_id) orelse return o.fail(view_id, "unknown document {f}", .{dfmt(v.document_id)});
        const path = m.path orelse return o.fail(view_id, "the buffer has no file", .{});
        if (m.read_only) return o.fail(view_id, "{s} is read-only", .{m.title});
        const disk = s.readDiskText(path) orelse return o.fail(view_id, "cannot read {s}", .{path});
        defer s.gpa.free(disk);
        var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena_state.deinit();
        const notebook = s.decodeFor(arena_state.allocator(), m, disk) catch return o.fail(view_id, "cannot read the format of {s}", .{path});
        m.doc.revertFor(&v.ctx, if (notebook) |n| n.text else disk);
        if (notebook) |n| {
            const format = s.formats.?.formatFor(path).?;
            _ = m.blocks.remove(s.gpa, format.plugin_id, null);
            s.setFormatBlocks(m, format.plugin_id, n.blocks);
            m.blocks_dirty = false;
            m.setFileText(s.gpa, disk);
        }
        m.disk_generation += 1;
        m.disk_synced = true;
        // The file's permissions may have changed since it was opened.
        m.write_protected = s.pathWriteProtected(path);
        s.setStatus(v, "reverted {s}", .{m.title});
        s.replyViewDiff(o, view_id);
        s.broadcastsForOtherViews(o, m.id, view_id);
    }

    /// `:wa`: saves every buffer with a file and unsaved changes. Returns whether all saves
    /// succeeded; the first failure is reported on `view_id`. The caller answers `view_id`
    /// with its diff, success or not.
    fn saveAll(s: *Server, o: *Outcome, view_id: ViewId) bool {
        var why: []const u8 = "";
        var saved: usize = 0;
        const ids = o.arena().dupe(DocumentId, s.documents.keys()) catch oom();
        for (ids) |id| {
            const m = s.documents.get(id) orelse continue;
            if (m.path == null or m.read_only or !m.isDirty()) continue;
            s.saveShowingWriteProtection(o, view_id, id, &why) catch {
                o.fail(view_id, "{s}", .{why});
                return false;
            };
            saved += 1;
            o.reply(.{ .saved = .{ .document_id = id } });
            for (s.views.values()) |other| {
                if (other.document_id != id or other.id == view_id) continue;
                if (s.buildViewDiff(o, other.id)) |diff| o.broadcast(other.id, .{ .view_update = diff });
            }
        }
        if (s.views.get(view_id)) |v| s.setStatus(v, "written {d} buffer{s}", .{ saved, if (saved == 1) "" else "s" });
        return true;
    }

    /// The first buffer with a file and unsaved changes, for `:qa`.
    fn firstUnsaved(s: *const Server) ?*ManagedDocument {
        for (s.documents.values()) |m| if (m.path != null and m.isDirty()) return m;
        return null;
    }

    /// Opens `loc` (a file path; opening it if needed) and jumps there.
    fn jumpToLocation(s: *Server, o: *Outcome, v: *ViewSession, loc: nav.Location) void {
        var why: []const u8 = "";
        const doc = s.openFile(o, loc.path, &why) catch {
            return s.setStatus(v, "cannot open {s}: {s}", .{ loc.path, why });
        };
        s.jumpInView(o, v, doc, .{ .row = loc.line, .column = loc.col }, true);
    }

    /// Tells `v`, now showing `m`, that `m`'s file cannot be saved as it is.
    fn noteWriteProtected(s: *Server, v: *ViewSession, m: *const ManagedDocument) void {
        if (m.write_protected and !m.read_only) s.setStatus(v, "{s} [readonly]: no write permission", .{m.title});
    }

    fn primaryRange(s: *const Server, v: *const ViewSession, m: *const ManagedDocument) SelectionRange {
        var sel = m.doc.selectionsFor(&v.ctx);
        defer sel.deinit(s.gpa);
        return sel.primary();
    }

    /// Warns on the change that made a file that cannot be saved dirty (Vim's W10). It goes
    /// over any other message from the same edit.
    fn warnFirstChangeWriteProtected(s: *Server, v: *ViewSession, m: *const ManagedDocument, dirty_before: bool) void {
        if (!dirty_before and m.isDirty() and m.write_protected)
            s.setStatus(v, "warning: changing {s}, which has no write permission", .{m.title});
    }

    /// What a key's commands did that the view would not show: an undo or redo with nothing
    /// left, a search that found nothing or wrapped around the end. As Vim says them.
    fn reportKeyOutcome(s: *Server, v: *ViewSession, m: *ManagedDocument, run: []const Command, primary_before: ?SelectionRange, version_before: anytype) void {
        const changed = !m.doc.snapshot().version.eql(version_before);
        for (run) |c| switch (c) {
            .history => |h| switch (h) {
                .undo => if (!changed) return s.setStatus(v, "already at oldest change", .{}),
                .redo => if (!changed) return s.setStatus(v, "already at newest change", .{}),
                else => {},
            },
            .edit => |e| if (e == .paste and !changed and s.registers.values(e.paste.register) == null) {
                return s.setStatus(v, "nothing in register {u}", .{e.paste.register});
            },
            .select => |sel| switch (sel) {
                .search_next => |n| return s.reportSearch(v, m, primary_before.?, s.registers.search_backward != (n.dir == .backward), n.behavior == .extend),
                .search_toward => |n| return s.reportSearch(v, m, primary_before.?, n.dir == .backward, n.behavior == .extend),
                else => {},
            },
            else => {},
        };
    }

    /// After a search from the primary selection `before`: that nothing matches, or that it
    /// went round the end of the buffer to find the match. Without `extend` the match itself
    /// becomes the selection, so it starts at `after.from()`; with `extend` the anchor stays
    /// and only the head moves to the match, so it is where the cursor (or the head) is.
    fn reportSearch(s: *Server, v: *ViewSession, m: *ManagedDocument, before: SelectionRange, backward: bool, extend: bool) void {
        const pattern = s.registers.searchPattern() orelse return s.setStatus(v, "no previous search pattern", .{});
        const r_ = m.doc.rope();
        const after = s.primaryRange(v, m);
        // A search that moved found something; only one that stayed searches again.
        if (after.anchor == before.anchor and after.head == before.head and
            core_search.next(s.gpa, r_, 0, pattern, .forward, 1) == null)
            return s.setStatus(v, "pattern not found: {s}", .{pattern});
        // Where the search started and where the match starts, as `search_next` takes them:
        // forward past the cursor, backward before the selection; an extending search in
        // insert mode from an empty selection leaves its head on the match.
        const from = if (backward) before.from() else before.cursor(r_);
        const found = if (!extend)
            after.from()
        else if (v.ctx.mode == .insert and before.isEmpty())
            after.head
        else
            after.cursor(r_);
        if (!backward and found <= from) return s.setStatus(v, "search hit BOTTOM, continuing at TOP", .{});
        if (backward and found >= from) return s.setStatus(v, "search hit TOP, continuing at BOTTOM", .{});
    }

    /// Moves the view to `point` in `doc` (switching documents if needed), recording the
    /// place it leaves in the jump list when `record` is set.
    fn jumpInView(s: *Server, o: *Outcome, v: *ViewSession, doc: DocumentId, point: rope_types.Point, record: bool) void {
        const gpa = s.gpa;
        const cur = s.documents.get(v.document_id) orelse return;
        const prev_doc = cur.id;
        var sel = cur.doc.selectionsFor(&v.ctx);
        defer sel.deinit(gpa);
        const cur_point = cur.doc.rope().offsetToPoint(sel.primary().cursor(cur.doc.rope()));
        if (record) v.nav.jumps.push(.{ .doc = cur.id, .point = cur_point });
        var stale_pending: ?DocumentId = null;
        var left_doc: ?DocumentId = null;
        if (doc != v.document_id) {
            v.dedicated_split_doc = null;
            if (v.pending_split) |sp| {
                v.pending_split = null;
                if (sp.doc_id != doc) stale_pending = sp.doc_id;
            }
            v.last_points.put(gpa, cur.id, cur_point) catch oom();
            removeId(&v.mru, cur.id);
            removeId(&v.mru, doc);
            v.mru.append(gpa, cur.id) catch oom();
            const new_m = s.documents.get(doc) orelse {
                if (stale_pending) |pd| s.maybeCleanupOrphanedVirtualBuffer(o, pd);
                return s.setStatus(v, "that buffer is closed", .{});
            };
            if (s.documents.get(v.document_id)) |old| old.doc.closeViewContext(&v.ctx);
            v.ctx.deinit(gpa);
            v.ctx = new_m.doc.newViewContext();
            v.document_id = doc;
            v.dialect.reset();
            s.enterRest(v, new_m);
            v.scroll = .{};
            if (v.sent) |sent| freeSent(s.gpa, sent);
            v.sent = null;
            s.noteWriteProtected(v, new_m);
            left_doc = prev_doc;
        }
        if (stale_pending) |pd| s.maybeCleanupOrphanedVirtualBuffer(o, pd);
        if (left_doc) |ld| if (stale_pending == null or stale_pending.? != ld) s.maybeCleanupOrphanedVirtualBuffer(o, ld);
        const m = s.documents.get(v.document_id).?;
        const rope = m.doc.rope();
        const row = @min(point.row, rope.maxPoint().row);
        const col = @min(point.column, rope.lineLen(row));
        const offset = rope.pointToOffset(.{ .row = row, .column = col });
        m.doc.setCursorFor(&v.ctx, offset);
        // Show the target a few lines from the top rather than on the last row.
        v.scroll.top_line = row -| (v.size.height / 3);
        v.scroll.sub_line_row_offset = 0;
    }

    /// Takes the answer to a view's request. Answers to requests the view has moved on from
    /// are dropped, and a dropped or no-op answer sends no view diff.
    pub fn finishViewQuery(s: *Server, o: *Outcome, view_id: ViewId, token: u64, answer: services.ViewAnswer) void {
        const v = s.views.get(view_id) orelse return;
        const gpa = s.gpa;
        const arena = o.arena();
        var changed = false;
        if (v.nav.picker != null and v.nav.picker.?.token == token and v.nav.picker.?.live != null) {
            const symbols = v.nav.picker.?.live == .symbols;
            const p = &v.nav.picker.?;
            p.loading = false;
            switch (answer) {
                .reply => |r| switch (r) {
                    .reply => |qr| {
                        for (p.entries.items) |e| {
                            gpa.free(e.label);
                            gpa.free(e.detail);
                            gpa.free(e.loc.path);
                        }
                        p.entries.clearRetainingCapacity();
                        for (qr.hits) |h| p.entries.append(gpa, ownEntry(gpa, s.entryFor(arena, h, symbols))) catch oom();
                        p.refilter();
                        changed = true;
                    },
                    .err => |e| {
                        for (p.entries.items) |e2| {
                            gpa.free(e2.label);
                            gpa.free(e2.detail);
                            gpa.free(e2.loc.path);
                        }
                        p.entries.clearRetainingCapacity();
                        p.refilter();
                        s.setStatus(v, "{s}", .{e});
                        changed = true;
                    },
                },
                else => {},
            }
        } else if (v.nav.pending) |pending_val| if (pending_val.token == token) {
            var pending = pending_val;
            v.nav.pending = null;
            defer pending.kind.deinit(gpa);
            switch (pending.kind) {
                .hover => |at| switch (answer) {
                    .hover => |h| switch (h) {
                        .lines => |lines| {
                            // The answer lives in the job's arena; the view keeps its rendering.
                            const lang = if (s.documents.get(v.document_id)) |m| m.doc.language() else null;
                            const r = hover_.render(gpa, lines, lang, s.config.syntax);
                            if (r.lines.len == 0) {
                                hover_.free(gpa, r);
                                s.setStatus(v, "nothing to show under the cursor", .{});
                            } else s.setPopup(v, .{ .anchor = at, .lines = r.lines, .spans = r.spans });
                            changed = true;
                        },
                        .err => |e| {
                            s.setStatus(v, "{s}", .{e});
                            changed = true;
                        },
                    },
                    else => {},
                },
                .completion => |req| switch (answer) {
                    .completion => |ca| {
                        const cur = s.documents.get(req.doc_id);
                        if (v.document_id == req.doc_id and v.dialect.mode() == .insert and cur != null and cur.?.doc.snapshot().version.eql(&req.version)) {
                            switch (ca) {
                                .items => |items| {
                                    const had = v.completion != null;
                                    s.clearCompletion(v);
                                    if (items.len > 0) {
                                        const owned = gpa.alloc(CompletionItem, items.len) catch oom();
                                        for (owned, items) |*dst, it| dst.* = .{
                                            .label = gpa.dupe(u8, it.label) catch oom(),
                                            .detail = gpa.dupe(u8, it.detail) catch oom(),
                                            .documentation = gpa.dupe(u8, it.documentation) catch oom(),
                                            .insert_text = gpa.dupe(u8, it.insert_text) catch oom(),
                                        };
                                        v.completion = .{ .anchor = req.anchor, .items = owned, .selected = 0 };
                                        changed = true;
                                    } else {
                                        changed = had;
                                    }
                                },
                                .err => {
                                    const had = v.completion != null;
                                    s.clearCompletion(v);
                                    changed = had;
                                },
                            }
                        }
                    },
                    else => {},
                },
                // Unless the loading picker was closed or replaced since.
                .files => switch (answer) {
                    .files => |f| if (v.nav.picker != null and v.nav.picker.?.token == token) {
                        if (f == .paths and f.paths.len > 0) s.openFilePicker(o, v, f.paths) else {
                            var picker = v.nav.picker.?;
                            v.nav.picker = null;
                            picker.deinit();
                            s.setStatus(v, "{s}", .{if (f == .err) f.err else "no files"});
                        }
                        changed = true;
                    },
                    else => {},
                },
                .document_symbols => switch (answer) {
                    .reply => |r| switch (r) {
                        .reply => |qr| {
                            const entries = arena.alloc(nav.PickerEntry, qr.hits.len) catch oom();
                            for (entries, qr.hits) |*e, h| e.* = s.entryFor(arena, h, true);
                            if (entries.len == 0) {
                                s.setStatus(v, "no symbols", .{});
                            } else {
                                if (v.nav.picker) |*p| p.deinit();
                                v.nav.picker = nav.Picker.init(gpa, "document symbols", null, entries);
                            }
                            changed = true;
                        },
                        .err => |e| {
                            s.setStatus(v, "{s}", .{e});
                            changed = true;
                        },
                    },
                    else => {},
                },
                .format => |req| if (req.save) |after| {
                    // A save waiting for its formatting: apply what came back, if the buffer
                    // is still what was sent, and save either way.
                    if (answer == .format and answer.format == .edits and v.document_id == req.doc_id) {
                        if (s.documents.get(req.doc_id)) |cur| if (cur.doc.snapshot().version.eql(&req.version)) {
                            _ = s.applyTextEdits(o, req.doc_id, answer.format.edits) catch {};
                        };
                    }
                    return s.saveNow(o, view_id, req.doc_id, after.detach);
                } else switch (answer) {
                    .format => |f| switch (f) {
                        .edits => |edits| {
                            if (v.document_id == req.doc_id) {
                                if (s.documents.get(req.doc_id)) |cur| {
                                    const dirty_before = cur.isDirty();
                                    if (!cur.doc.snapshot().version.eql(&req.version)) {
                                        s.setStatus(v, "buffer changed; :format again", .{});
                                    } else if (edits.len == 0) {
                                        s.setStatus(v, "already formatted", .{});
                                    } else if (s.applyTextEdits(o, req.doc_id, edits)) |applied| {
                                        s.setStatus(v, "formatted ({d} edits)", .{applied});
                                        // The warning `applyTextEdits` gave goes over it.
                                        s.warnFirstChangeWriteProtected(v, cur, dirty_before);
                                    } else |err| {
                                        s.setStatus(v, "format failed: {t}", .{err});
                                    }
                                    changed = true;
                                }
                            }
                        },
                        .err => |e| {
                            s.setStatus(v, "{s}", .{e});
                            changed = true;
                        },
                    },
                    else => {},
                },
                .goto => |cmd| switch (answer) {
                    .reply => |r| switch (r) {
                        .reply => |qr| switch (qr.hits.len) {
                            0 => {
                                s.setStatus(v, "no {s} found", .{nav.titleFor(cmd)});
                                changed = true;
                            },
                            1 => {
                                const e = s.entryFor(arena, qr.hits[0], false);
                                s.jumpToLocation(o, v, e.loc);
                                changed = true;
                            },
                            else => |n| {
                                const entries = arena.alloc(nav.PickerEntry, qr.hits.len) catch oom();
                                for (entries, qr.hits) |*e, h| e.* = s.entryFor(arena, h, false);
                                const title = std.fmt.allocPrint(arena, "{s} ({d})", .{ nav.titleFor(cmd), n }) catch oom();
                                if (v.nav.picker) |*p| p.deinit();
                                v.nav.picker = nav.Picker.init(gpa, title, null, entries);
                                changed = true;
                            },
                        },
                        .err => |e| {
                            s.setStatus(v, "{s}", .{e});
                            changed = true;
                        },
                    },
                    else => {},
                },
            }
        };
        if (changed) if (s.buildViewDiff(o, view_id)) |diff| o.broadcast(view_id, .{ .view_update = diff });
    }

    /// A picker entry for `hit`, with the strings taken from `arena`.
    fn entryFor(s: *Server, arena: Allocator, hit: query_.QueryHit, symbols: bool) nav.PickerEntry {
        const detail = std.fmt.allocPrint(arena, "{s}:{d}:{d}{s}", .{
            s.displayPath(arena, hit.path),
            hit.line + 1,
            hit.col + 1,
            if (hit.stale) " (stale)" else "",
        }) catch oom();
        const label: []const u8 = if (!symbols)
            chars.trimWhitespace(hit.text)
        else if (hit.name) |n| blk: {
            if (hit.symbol_kind) |k| break :blk std.fmt.allocPrint(arena, "{s}  {s}", .{ n, k }) catch oom();
            break :blk n;
        } else chars.trimWhitespace(hit.text);
        return .{ .label = label, .detail = detail, .loc = .{ .path = hit.path, .line = hit.line, .col = hit.col } };
    }

    /// A copy of `e` the picker owns (a live picker keeps entries beyond one answer's arena).
    fn ownEntry(gpa: Allocator, e: nav.PickerEntry) nav.PickerEntry {
        return .{
            .label = gpa.dupe(u8, e.label) catch oom(),
            .detail = gpa.dupe(u8, e.detail) catch oom(),
            .loc = .{ .path = gpa.dupe(u8, e.loc.path) catch oom(), .line = e.loc.line, .col = e.loc.col },
            .doc = e.doc,
        };
    }

    /// Path relative to the workspace root, for display.
    fn displayPath(s: *const Server, arena: Allocator, path: []const u8) []const u8 {
        const root = s.workspace_root orelse return path;
        if (std.mem.startsWith(u8, path, root)) {
            if (path.len == root.len) return "";
            if (path[root.len] == '/') return path[root.len + 1 ..];
        }
        _ = arena;
        return path;
    }

    /// Keys while the picker is open.
    fn handlePickerInput(s: *Server, o: *Outcome, v: *ViewSession, event: input.InputEvent) void {
        const gpa = s.gpa;
        if (v.nav.picker == null) return s.replyViewDiff(o, v.id);
        var p = &v.nav.picker.?;
        var action: nav.PickerAction = .redraw;
        switch (event) {
            .mouse => {},
            .paste => |text| {
                const line = gpa.dupe(u8, text) catch oom();
                defer gpa.free(line);
                for (line) |*c| if (c.* == '\r' or c.* == '\n') {
                    c.* = ' ';
                };
                p.query.insertSlice(gpa, p.cursor, line) catch oom();
                p.cursor += line.len;
                action = .edited;
            },
            .key => |key| switch (key.code) {
                .escape => action = .close,
                .char => |c| {
                    const ctrl = key.modifiers.ctrl;
                    if (ctrl and c.cp == 'c') {
                        action = .close;
                    } else if (ctrl and c.cp == 'p') {
                        p.moveSelection(-1);
                    } else if (ctrl and c.cp == 'n') {
                        p.moveSelection(1);
                    } else if (ctrl and c.cp == 'u') {
                        p.query.replaceRange(gpa, 0, p.cursor, &.{}) catch oom();
                        p.cursor = 0;
                        action = .edited;
                    } else if (!ctrl and !key.modifiers.alt) {
                        var buf: [4]u8 = undefined;
                        const n = std.unicode.utf8Encode(c.cp, &buf) catch unreachable;
                        p.query.insertSlice(gpa, p.cursor, buf[0..n]) catch oom();
                        p.cursor += n;
                        action = .edited;
                    }
                },
                .enter => if (p.current()) |e| {
                    if (e.theme) |choice| {
                        action = .{ .theme = choice };
                    } else if (e.icon_theme) |name| {
                        action = .{ .icon_theme = gpa.dupe(u8, name) catch oom() };
                    } else if (p.plugin_callback) |cb| {
                        action = .{ .plugin_select = .{
                            .plugin_id = gpa.dupe(u8, cb.plugin_id) catch oom(),
                            .callback_id = cb.callback_id,
                            .item_id = gpa.dupe(u8, e.item_id orelse e.label) catch oom(),
                        } };
                    } else if (p.querySuffix()) |sfx| {
                        // `path:line[:col]`: the file there, open already or not.
                        action = .{ .accept = .{ .path = gpa.dupe(u8, e.loc.path) catch oom(), .line = sfx.line -| 1, .col = if (sfx.col) |c| c -| 1 else 0 } };
                    } else {
                        action = if (e.doc) |id|
                            .{ .switch_doc = id }
                        else
                            .{ .accept = .{ .path = gpa.dupe(u8, e.loc.path) catch oom(), .line = e.loc.line, .col = e.loc.col } };
                    }
                },
                .up => p.moveSelection(-1),
                .down, .tab => p.moveSelection(1),
                .page_up => p.moveSelection(-@as(isize, @intCast(p.rows))),
                .page_down => p.moveSelection(@intCast(p.rows)),
                .backspace => {
                    if (p.cursor > 0) {
                        const prev = prevCharStart(p.query.items, p.cursor);
                        p.query.replaceRangeAssumeCapacity(prev, p.cursor - prev, &.{});
                        p.cursor = prev;
                        action = .edited;
                    }
                },
                .left => if (p.cursor > 0) {
                    p.cursor = prevCharStart(p.query.items, p.cursor);
                },
                .right => if (p.cursor < p.query.items.len) {
                    p.cursor += charLenAt(p.query.items, p.cursor);
                },
                else => {},
            },
        }
        if (action == .edited) {
            if (p.live != null) {
                action = .requery;
            } else {
                p.refilter();
                action = .redraw;
            }
        }
        if (action == .close) {
            var picker = v.nav.picker.?;
            v.nav.picker = null;
            picker.deinit();
        }
        if (action == .accept) {
            const loc = action.accept;
            var picker = v.nav.picker.?;
            v.nav.picker = null;
            picker.deinit();
            s.jumpToLocation(o, v, loc);
            gpa.free(loc.path);
        }
        if (action == .switch_doc) {
            var picker = v.nav.picker.?;
            v.nav.picker = null;
            picker.deinit();
            if (s.documents.contains(action.switch_doc)) {
                if (action.switch_doc != v.document_id) s.switchToDocument(o, v, action.switch_doc);
            } else s.setStatus(v, "that buffer is closed", .{});
        }
        if (action == .plugin_select) {
            const ps = action.plugin_select;
            defer {
                gpa.free(ps.plugin_id);
                gpa.free(ps.item_id);
            }
            var picker = v.nav.picker.?;
            v.nav.picker = null;
            picker.deinit();
            const job = gpa.create(PluginJob) catch oom();
            job.* = .{ .arena_state = .init(gpa), .kind = undefined };
            const a = job.arena_state.allocator();
            job.kind = .{ .picker_select = .{
                .plugin_id = a.dupe(u8, ps.plugin_id) catch oom(),
                .callback_id = ps.callback_id,
                .item_id = a.dupe(u8, ps.item_id) catch oom(),
                .view_id = v.id,
            } };
            o.jobs.append(o.arena(), .{ .plugin = job }) catch oom();
        }
        if (action == .theme) {
            const choice = action.theme;
            var picker = v.nav.picker.?;
            v.nav.picker = null;
            picker.deinit();
            s.setThemeChoice(o, v.id, choice);
        }
        if (action == .icon_theme) {
            const name = action.icon_theme;
            defer gpa.free(name);
            var picker = v.nav.picker.?;
            v.nav.picker = null;
            picker.deinit();
            _ = s.setIconThemeChoice(o, v.id, name);
        }
        if (action == .requery) {
            if (s.requeryPicker(o, v)) |job| o.jobs.append(o.arena(), .{ .view = job }) catch oom();
        }
        s.replyViewDiff(o, v.id);
    }

    /// Asks the index again for a live picker's query, as a job. `o` takes the job; the
    /// answer comes back through `finishViewQuery`.
    fn requeryPicker(s: *Server, o: *Outcome, v: *ViewSession) ?*ViewJob {
        const p = &(v.nav.picker orelse return null);
        const live = p.live orelse return null;
        const query = p.query.items;
        if (query.len == 0) {
            p.entries.clearRetainingCapacity();
            p.loading = false;
            p.refilter();
            p.token = 0;
            return null;
        }
        const q: query_.Query = switch (live) {
            .symbols => .{ .symbol = .{ .query = o.arena().dupe(u8, query) catch oom(), .mode = .fuzzy, .kinds = &.{}, .limit = 200 } },
            .grep => blk: {
                var upper = false;
                for (query) |c| if (std.ascii.isUpper(c)) {
                    upper = true;
                    break;
                };
                break :blk .{ .grep = .{ .pattern = o.arena().dupe(u8, query) catch oom(), .regex = false, .case_insensitive = !upper, .limit = 500 } };
            },
        };
        const token = s.next_query_token + 1;
        s.next_query_token = token;
        p.token = token;
        p.loading = true;
        const job = s.viewJob(token, v.id, .{ .query = q });
        return job;
    }

    /// `gf`: opens the `path[:line[:col]]` under the cursor, relative to the document's
    /// directory or the workspace root.
    fn openLocationAtCursor(s: *Server, o: *Outcome, v: *ViewSession, m: *ManagedDocument, point: rope_types.Point) void {
        const gpa = s.gpa;
        const rope = m.doc.rope();
        const line = services.lineOfRope(gpa, rope, point.row);
        defer gpa.free(line);
        const loc = parseLocationAt(line, point.column) orelse return s.setStatus(v, "no path under the cursor", .{});
        // The command's directory (captured output), then the document's, then the root.
        const bases = [_]?[]const u8{
            s.outputCwdAt(o.arena(), m.id, point.row),
            if (m.path) |own| std.fs.path.dirname(own) else null,
            s.workspace_root,
        };
        const resolved: ?[]u8 = if (std.fs.path.isAbsolute(loc.path)) blk: {
            break :blk if (s.isFile(loc.path)) gpa.dupe(u8, loc.path) catch oom() else null;
        } else for (bases) |base| {
            const b = base orelse continue;
            const joined = std.fs.path.join(gpa, &.{ b, loc.path }) catch oom();
            if (s.isFile(joined)) break joined;
            gpa.free(joined);
        } else null;
        const resolved_full = resolved orelse return s.setStatus(v, "no file {s}", .{loc.path});
        defer gpa.free(resolved_full);
        s.jumpToLocation(o, v, .{
            .path = resolved_full,
            // `path:line:col` is 1-based; the jump wants byte points.
            .line = if (loc.line) |l| l -| 1 else 0,
            .col = if (loc.col) |c| c -| 1 else 0,
        });
    }

    fn isFile(s: *const Server, path: []const u8) bool {
        const st = Io.Dir.cwd().statFile(s.io, path, .{}) catch return false;
        return st.kind == .file;
    }

    // ----------------------------------------------------------------------------------
    // Captured commands

    /// The capture buffer's status for `Query::Status`, when capture is on.
    pub fn captureStatus(s: *const Server) ?query_.CaptureStatusReport {
        if (!s.config.capture_enabled) return null;
        const bytes: u64 = if (s.capture.doc) |d| blk: {
            const m = s.documents.get(@fromBackingInt(d)) orelse break :blk 0;
            break :blk m.doc.len();
        } else 0;
        return .{ .records = s.capture.records.items.len, .bytes = bytes };
    }

    /// The capture buffer, created on first use.
    fn captureDocument(s: *Server) DocumentId {
        if (s.capture.doc) |id| {
            const doc: DocumentId = @fromBackingInt(id);
            if (s.documents.contains(doc)) return doc;
        }
        const id = s.openScratchDocument("");
        const m = s.documents.get(id).?;
        s.gpa.free(m.title);
        m.title = s.gpa.dupe(u8, "*capture*") catch oom();
        m.read_only = true;
        s.capture.doc = @backingInt(id);
        return id;
    }

    fn isCaptureDoc(s: *const Server, doc: DocumentId) bool {
        return s.capture.doc == @backingInt(doc);
    }

    fn captureLen(s: *const Server, doc: DocumentId) usize {
        const m = s.documents.get(doc) orelse return 0;
        return m.doc.len();
    }

    /// Appends `text` to the document's buffer as an outside edit (no undo history).
    fn appendCapture(s: *Server, doc: DocumentId, text: []const u8) document_.ExternalEditError!void {
        if (text.len == 0) return;
        const m = s.documents.get(doc) orelse return;
        const len = m.doc.len();
        _ = try m.doc.applyExternalEdits(m.doc.snapshot(), &.{.{ .start = len, .end = len, .text = text }});
        m.doc.resetDiskSnapshotToBuffer();
    }

    /// Takes a part of a capture from a producer (`pb shell`, `pb run`, a host terminal).
    pub fn handleCapture(s: *Server, o: *Outcome, ev: events.CaptureEvent) void {
        if (!s.config.capture_enabled) return o.fail(null, "capture is off (capture.enabled = false)", .{});
        const gpa = s.gpa;
        const a = o.arena();
        const doc = s.captureDocument();
        switch (ev) {
            .start => |st| {
                const start = s.captureLen(doc) + s.capture.evicted;
                const header = std.fmt.allocPrint(a, "$ {s}\n", .{singleLine(a, st.command)}) catch oom();
                s.appendCapture(doc, header) catch |e| return o.fail(null, "capture: {t}", .{e});
                s.capture.appendRecord(gpa, .{
                    .id = st.id,
                    .command = gpa.dupe(u8, st.command) catch oom(),
                    .cwd = if (st.cwd) |c| gpa.dupe(u8, c) catch oom() else null,
                    .start = start,
                    .out_start = start + header.len,
                    .exit_code = null,
                    .finished = false,
                    .started_ms = services.nowMs(s.io),
                });
            },
            .output => |ou| if (s.capture.unfinished(ou.id) != null) {
                s.appendCapture(doc, ou.text) catch |e| return o.fail(null, "capture: {t}", .{e});
            },
            .end => |en| s.endCapture(o, doc, en.id, en.exit_code) catch |e| return o.fail(null, "capture: {t}", .{e}),
        }
        s.evictCapture(doc);
        for (s.views.values()) |v| {
            if (v.document_id != doc) continue;
            if (s.buildViewDiff(o, v.id)) |diff| o.broadcast(v.id, .{ .view_update = diff });
        }
    }

    /// `text` with its newlines as spaces (a command's header on one line).
    fn singleLine(a: Allocator, text: []const u8) []const u8 {
        const out = a.dupe(u8, text) catch oom();
        for (out) |*c| if (c.* == '\r' or c.* == '\n') {
            c.* = ' ';
        };
        return out;
    }

    fn endCapture(s: *Server, o: *Outcome, doc: DocumentId, id: u64, exit_code: ?i32) document_.ExternalEditError!void {
        const idx = s.capture.unfinished(id) orelse return;
        const a = o.arena();
        const out_start = s.capture.records.items[idx].out_start -| s.capture.evicted;
        var output: []const u8 = "";
        if (s.documents.get(doc)) |m| {
            const rope = m.doc.rope();
            const end = rope.len();
            var buf: std.ArrayList(u8) = .empty;
            var it = rope.chunksInRange(@min(out_start, end), end);
            while (it.next()) |chunk| buf.appendSlice(a, chunk) catch oom();
            output = buf.items;
        }
        if (exit_code != 0) {
            const trailer = if (exit_code) |c|
                std.fmt.allocPrint(a, "[exit {d}]\n", .{c}) catch oom()
            else
                "[exit status unknown]\n";
            try s.appendCapture(doc, trailer);
        }
        const r = &s.capture.records.items[idx];
        r.finished = true;
        r.exit_code = exit_code;
        const record: events.CaptureRecord = .{
            .id = id,
            .command = a.dupe(u8, r.command) catch oom(),
            .output = output,
            .exit_code = exit_code,
            .cwd = if (r.cwd) |c| a.dupe(u8, c) catch oom() else null,
            .started_ms = r.started_ms,
            .finished_ms = services.nowMs(s.io),
        };
        // Subscribers hear of each finished record whole.
        if (s.messages) |log| log.emit(.{ .capture = record });
    }

    /// Drops the oldest records past the limits, down to 90% of the record cap and 75% of
    /// the byte cap so this happens rarely. The buffer is rebuilt from the text that stays:
    /// deleting would keep the removed text in the buffer's history.
    fn evictCapture(s: *Server, doc: DocumentId) void {
        const max_records: usize = s.config.capture_max_records;
        const max_bytes: usize = @intCast(@min(s.config.capture_max_bytes, std.math.maxInt(usize)));
        const len = s.captureLen(doc);
        if (s.capture.records.items.len <= max_records and len <= max_bytes) return;
        const keep_records = max_records - max_records / 10;
        const keep_bytes = max_bytes / 4 * 3;
        const evicted = s.capture.evicted;
        var cut: usize = 0;
        while (s.capture.records.items.len > 0) {
            const over_count = s.capture.records.items.len > keep_records;
            const over_bytes = len - cut > keep_bytes;
            if (!over_count and !over_bytes) break;
            if (s.capture.records.items.len == 1) break;
            s.capture.popFront(s.gpa);
            cut = if (s.capture.front()) |r| r.start - evicted else len;
        }
        const m = s.documents.get(doc) orelse return;
        const rope = m.doc.rope();
        if (len - cut > keep_bytes) {
            // One record bigger than the budget: drop the head of its output, at a line start.
            const target = len - keep_bytes;
            const row = rope.offsetToPoint(target).row + 1;
            cut = rope.pointToOffset(.{ .row = @min(row, rope.maxPoint().row), .column = 0 });
            if (s.capture.front()) |r| {
                r.start = @max(r.start, cut + evicted);
                r.out_start = @max(r.out_start, cut + evicted);
            }
        }
        if (cut == 0) return;
        var rest: std.ArrayList(u8) = .empty;
        var it = rope.chunksInRange(cut, len);
        while (it.next()) |chunk| rest.appendSlice(s.gpa, chunk) catch oom();
        defer rest.deinit(s.gpa);
        s.capture.evicted += cut;
        s.replaceDocument(doc, rest.items, cut);
    }

    /// Replaces a document's buffer with `text` (whose offset 0 was `shift` before), keeping
    /// each view's cursor on the same text.
    fn replaceDocument(s: *Server, doc_id: DocumentId, text: []const u8, shift: usize) void {
        const gpa = s.gpa;
        const m = s.documents.get(doc_id) orelse return;
        var old = m.doc;
        defer old.deinit();
        // Where each view's cursor is in the old text.
        const Place = struct { v: *ViewSession, at: usize };
        var places: std.ArrayList(Place) = .empty;
        defer places.deinit(gpa);
        for (s.views.values()) |v| {
            if (v.document_id != doc_id) continue;
            var sel = old.selectionsFor(&v.ctx);
            defer sel.deinit(gpa);
            places.append(gpa, .{ .v = v, .at = sel.primary().cursor(old.rope()) -| shift }) catch oom();
        }
        m.doc = .init(gpa, text);
        m.doc.setTabConfig(m.settings.tab_width, m.settings.insert_spaces);
        const limit = m.doc.len();
        for (places.items) |place| {
            place.v.ctx.deinit(gpa);
            place.v.ctx = m.doc.newViewContext();
            s.enterRest(place.v, m);
            m.doc.setCursorFor(&place.v.ctx, @min(place.at, limit));
            place.v.scroll = .{};
            if (place.v.sent) |sent| freeSent(gpa, sent);
            place.v.sent = null;
        }
    }

    /// The header rows of the records in the capture buffer, oldest first.
    fn promptRows(s: *const Server, arena: Allocator, doc: DocumentId) []u32 {
        const m = s.documents.get(doc) orelse return &.{};
        const rope = m.doc.rope();
        var out: std.ArrayList(u32) = .empty;
        for (s.capture.records.items) |r| {
            if (r.start < s.capture.evicted) continue;
            const at = r.start - s.capture.evicted;
            if (at > rope.len()) continue;
            out.append(arena, rope.offsetToPoint(at).row) catch oom();
        }
        return out.items;
    }

    /// The working directory of the command whose output holds `row` of `doc_id`.
    fn outputCwdAt(s: *const Server, arena: Allocator, doc: DocumentId, row: u32) ?[]const u8 {
        if (!s.isCaptureDoc(doc)) return null;
        const rows = s.promptRows(arena, doc);
        var idx: ?usize = null;
        for (rows, 0..) |r, i| {
            if (r <= row) idx = i;
        }
        const rec = s.capture.records.items[idx orelse return null];
        return rec.cwd;
    }

    /// `[p` / `]p`: to the previous / next command in the capture buffer.
    fn moveToPrompt(s: *Server, o: *Outcome, v: *ViewSession, m: *ManagedDocument, point: rope_types.Point, forward: bool) void {
        if (!s.isCaptureDoc(m.id)) return s.setStatus(v, "no commands in this buffer (see :output)", .{});
        const rows = s.promptRows(o.arena(), m.id);
        var target: ?u32 = null;
        if (forward) {
            for (rows) |r| if (r > point.row) {
                target = r;
                break;
            };
        } else {
            var i = rows.len;
            while (i > 0) {
                i -= 1;
                if (rows[i] < point.row) {
                    target = rows[i];
                    break;
                }
            }
        }
        if (target) |row|
            s.jumpInView(o, v, m.id, .{ .row = row, .column = 0 }, false)
        else if (forward)
            s.setStatus(v, "no later command", .{})
        else
            s.setStatus(v, "no earlier command", .{});
    }

    /// `:output`: shows the capture buffer in the view.
    fn showCapture(s: *Server, o: *Outcome, view_id: ViewId) void {
        if (!s.config.capture_enabled) return o.fail(view_id, "capture is off (capture.enabled = false)", .{});
        const v = s.views.get(view_id) orelse return o.fail(view_id, "unknown view {f}", .{vfmt(view_id)});
        const doc = s.captureDocument();
        const end = s.captureLen(doc);
        const row = if (s.documents.get(doc)) |m| m.doc.rope().offsetToPoint(end).row else 0;
        s.jumpInView(o, v, doc, .{ .row = row, .column = 0 }, true);
        s.replyViewDiff(o, view_id);
    }

    /// Opens the prompt a dialect asked for. A command line on a visual selection records
    /// the selection's rows for `'<,'>` and leaves visual mode at once.
    fn openPrompt(s: *Server, v: *ViewSession, m: *ManagedDocument, request: command.PromptRequest) void {
        const gpa = s.gpa;
        if (v.prompt) |*old| old.deinit(gpa);
        v.prompt = .{ .kind = switch (request) {
            .command, .command_on_selection => .command,
            .search_forward => .search_forward,
            .search_backward => .search_backward,
            .select_regex => .select_regex,
            .split_regex => .split_regex,
        } };
        if (request != .command_on_selection) return;
        const rope = m.doc.rope();
        var sel = m.doc.selectionsFor(&v.ctx);
        defer sel.deinit(gpa);
        var first: u32 = std.math.maxInt(u32);
        var last: u32 = 0;
        for (sel.items()) |r| {
            first = @min(first, rope.offsetToPoint(r.from()).row);
            // A selection ending at a line start does not take that line.
            const end = if (r.to() > r.from()) r.to() - 1 else r.to();
            last = @max(last, rope.offsetToPoint(end).row);
        }
        v.last_visual = .{ first, @max(first, last) };
        m.doc.executeAllFor(&v.ctx, &s.registers, &.{ .{ .set_mode = .normal }, .{ .select = .collapse_to_cursor } });
        const p = &v.prompt.?;
        p.input.appendSlice(gpa, "'<,'>") catch oom();
        p.cursor_byte = p.input.items.len;
    }

    fn handlePromptInput(s: *Server, o: *Outcome, v: *ViewSession, event: input.InputEvent) void {
        const gpa = s.gpa;
        const p = &(v.prompt.?);
        var submit = false;
        if (event == .key and (event.key.code == .tab or event.key.code == .up or event.key.code == .down)) {
            if (p.completionWord()) |word| {
                const back = event.key.code == .up or (event.key.code == .tab and event.key.modifiers.shift);
                p.cycleCompletion(gpa, o.arena(), back, s.extraCommands(o.arena(), v.document_id, word));
            }
            return s.replyViewDiff(o, v.id);
        }
        // Anything else typed keeps the completion as it stands.
        p.endCycle(gpa);
        switch (event) {
            .mouse => {},
            .paste => |text| {
                const line = gpa.dupe(u8, text) catch oom();
                defer gpa.free(line);
                for (line) |*c| if (c.* == '\r' or c.* == '\n') {
                    c.* = ' ';
                };
                p.input.insertSlice(gpa, p.cursor_byte, line) catch oom();
                p.cursor_byte += line.len;
            },
            .key => |key| switch (key.code) {
                .escape => return s.closePrompt(o, v, false),
                .enter => submit = true,
                .backspace => if (p.input.items.len == 0) {
                    return s.closePrompt(o, v, false);
                } else if (p.cursor_byte > 0) {
                    const prev = prevCharStart(p.input.items, p.cursor_byte);
                    p.input.replaceRangeAssumeCapacity(prev, p.cursor_byte - prev, &.{});
                    p.cursor_byte = prev;
                },
                .delete => if (p.cursor_byte < p.input.items.len) {
                    const n = charLenAt(p.input.items, p.cursor_byte);
                    p.input.replaceRangeAssumeCapacity(p.cursor_byte, n, &.{});
                },
                .left => if (p.cursor_byte > 0) {
                    p.cursor_byte = prevCharStart(p.input.items, p.cursor_byte);
                },
                .right => if (p.cursor_byte < p.input.items.len) {
                    p.cursor_byte += charLenAt(p.input.items, p.cursor_byte);
                },
                .home => p.cursor_byte = 0,
                .end => p.cursor_byte = p.input.items.len,
                .char => |c| if (!key.modifiers.ctrl and !key.modifiers.alt) {
                    var buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(c.cp, &buf) catch unreachable;
                    p.input.insertSlice(gpa, p.cursor_byte, buf[0..n]) catch oom();
                    p.cursor_byte += n;
                },
                else => {},
            },
        }
        if (!submit) return s.replyViewDiff(o, v.id);
        s.closePrompt(o, v, true);
    }

    /// Closes the view's prompt, running what it holds when `submit` is set.
    fn closePrompt(s: *Server, o: *Outcome, v: *ViewSession, submit: bool) void {
        var p = v.prompt.?;
        v.prompt = null;
        defer p.deinit(s.gpa);
        if (!submit) return s.replyViewDiff(o, v.id);
        const text = o.arena().dupe(u8, p.input.items) catch oom();
        switch (p.kind) {
            .search_forward => s.executeSearchPrompt(o, v.id, text, false),
            .search_backward => s.executeSearchPrompt(o, v.id, text, true),
            .select_regex => s.executeRegexSelection(o, v.id, text, false),
            .split_regex => s.executeRegexSelection(o, v.id, text, true),
            .command => s.executeCommandPrompt(o, v.id, text),
        }
    }

    /// Whether `pattern` compiles; if not, says why on `v`'s status line.
    fn checkPattern(s: *Server, v: *ViewSession, pattern: []const u8) bool {
        var re = core_search.compile(s.gpa, pattern) catch |e| {
            s.setStatus(v, "invalid regex {s}: {t}", .{ pattern, e });
            return false;
        };
        re.deinit();
        return true;
    }

    /// Emacs `C-s` and `C-r`: puts the point at the end of the match it finds going forward
    /// and at its start going backward, extending an active region. An empty `query` searches for the last one again.
    fn searchFromPoint(s: *Server, v: *ViewSession, m: *ManagedDocument, query: []const u8, backward: bool) void {
        if (query.len > 0) {
            if (!s.checkPattern(v, query)) return;
            s.registers.setSearchPattern(s.gpa, query);
        }
        s.registers.search_backward = backward;
        const pattern = s.registers.searchPattern() orelse return s.setStatus(v, "no previous search pattern", .{});
        const range = s.primaryRange(v, m);
        const point = range.head;
        const found = core_search.fromPoint(s.gpa, m.doc.rope(), point, pattern, if (backward) .backward else .forward) orelse
            return s.setStatus(v, "pattern not found: {s}", .{pattern});
        const to = if (backward) found.start else found.end;
        // An active mark stays where it is.
        m.doc.setSelectionsFor(&v.ctx, .single(s.gpa, .init(if (v.dialect.emacs.mark) range.anchor else to, to)));
        if (!backward and found.start < point) s.setStatus(v, "search hit BOTTOM, continuing at TOP", .{});
        if (backward and found.start >= point) s.setStatus(v, "search hit TOP, continuing at BOTTOM", .{});
    }

    fn executeSearchPrompt(s: *Server, o: *Outcome, view_id: ViewId, query: []const u8, backward: bool) void {
        if (s.views.get(view_id)) |v| if (v.dialect_kind == .emacs) {
            if (s.documents.get(v.document_id)) |m| s.searchFromPoint(v, m, query, backward);
            return s.replyViewDiff(o, view_id);
        };
        if (query.len > 0) if (s.views.get(view_id)) |v| if (s.checkPattern(v, query)) {
            s.registers.setSearchPattern(s.gpa, query);
            s.registers.search_backward = backward;
            if (s.documents.get(v.document_id)) |m| {
                const before = s.primaryRange(v, m);
                m.doc.executeFor(&v.ctx, &s.registers, .{ .select = .{ .search_next = .{ .dir = .forward, .count = 1, .behavior = .move } } });
                if (v.dialect_kind == .vim) m.doc.executeFor(&v.ctx, &s.registers, .{ .select = .place_point_at_start });
                s.reportSearch(v, m, before, backward, false);
            }
        };
        s.replyViewDiff(o, view_id);
    }

    /// Helix `s` / `S`: selects (or splits the selections at) the matches of `pattern`.
    fn executeRegexSelection(s: *Server, o: *Outcome, view_id: ViewId, pattern: []const u8, split: bool) void {
        if (pattern.len > 0) if (s.views.get(view_id)) |v| if (s.checkPattern(v, pattern)) {
            if (s.documents.get(v.document_id)) |m| {
                m.doc.executeFor(&v.ctx, &s.registers, .{ .select = if (split) .{ .split_regex = pattern } else .{ .select_regex = pattern } });
            }
        };
        s.replyViewDiff(o, view_id);
    }

    /// `:[range]s/pattern/replacement/[flags]` on `v`'s document.
    fn runSubstitute(s: *Server, o: *Outcome, view_id: ViewId, sub: substitute.Substitute) void {
        const v = s.views.get(view_id) orelse return o.fail(view_id, "unknown view {f}", .{vfmt(view_id)});
        const m = s.documents.get(v.document_id) orelse return o.fail(view_id, "unknown document {f}", .{dfmt(v.document_id)});
        if (m.read_only) return o.fail(view_id, "{s} is read-only", .{m.title});
        const rope = m.doc.rope();
        var sel = m.doc.selectionsFor(&v.ctx);
        const cursor_row = rope.offsetToPoint(sel.primary().cursor(rope)).row;
        sel.deinit(s.gpa);
        // A final line break ends the last line; it does not start another.
        const max = rope.maxPoint();
        const last_row = if (max.row > 0 and max.column == 0) max.row - 1 else max.row;
        const row_of = struct {
            fn f(a: substitute.Address, cur: u32, last: u32, visual: ?[2]u32) ?u32 {
                return switch (a) {
                    .current => cur,
                    .last => last,
                    .line => |n| n,
                    .visual_start => if (visual) |vis| vis[0] else null,
                    .visual_end => if (visual) |vis| vis[1] else null,
                };
            }
        }.f;
        const rows: [2]u32 = switch (sub.range) {
            .none => .{ cursor_row, cursor_row },
            .all => .{ 0, last_row },
            .span => |sp| .{
                row_of(sp.from, cursor_row, last_row, v.last_visual) orelse return o.fail(view_id, "no visual selection", .{}),
                row_of(sp.to, cursor_row, last_row, v.last_visual) orelse return o.fail(view_id, "no visual selection", .{}),
            },
        };
        var re = core_search.compileWith(s.gpa, sub.pattern, sub.case_insensitive) catch |e|
            return o.fail(view_id, "invalid regex {s}: {t}", .{ sub.pattern, e });
        defer re.deinit();
        // Cell markers are not shown, so a pattern does not change them.
        var heads: std.ArrayList(u32) = .empty;
        for (s.cellsOf(o.arena(), m)) |c| if (c.head) |h| heads.append(o.arena(), h) catch oom();
        const dirty_before = m.isDirty();
        const n = m.doc.substituteFor(&v.ctx, &re, @min(rows[0], rows[1]), @max(rows[0], rows[1]), sub.global, sub.replacement, heads.items);
        if (n == 0) {
            s.setStatus(v, "pattern not found: {s}", .{sub.pattern});
        } else {
            s.setStatus(v, "{d} substitution{s}", .{ n, if (n == 1) "" else "s" });
        }
        s.warnFirstChangeWriteProtected(v, m, dirty_before);
        s.replyViewDiff(o, view_id);
        if (n > 0) s.broadcastsForOtherViews(o, m.id, view_id);
    }

    fn executeCommandPrompt(s: *Server, o: *Outcome, view_id: ViewId, raw: []const u8) void {
        const trimmed = chars.trimWhitespace(raw);
        if (trimmed.len == 0) return s.replyViewDiff(o, view_id);
        const split = splitAtWhitespace(trimmed);
        const cmd = split[0];
        const arg: ?[]const u8 = if (split[1]) |rest| blk: {
            const a = chars.trimWhitespace(rest);
            break :blk if (a.len > 0) a else null;
        } else null;
        var why: []const u8 = "";

        // `:34` and `:$`: an absolute line, whatever the gutter numbers.
        if (std.mem.eql(u8, trimmed, "$")) return s.gotoLineCommand(o, view_id, null);
        if (std.ascii.isDigit(trimmed[0])) if (parseU32(trimmed)) |line| return s.gotoLineCommand(o, view_id, line);

        switch (substitute.parse(o.arena(), trimmed)) {
            .not_substitute => {},
            .ok => |sub| return s.runSubstitute(o, view_id, sub),
            .invalid => |msg| return o.fail(view_id, "{s}", .{msg}),
        }

        if (cmdline.resolveBuiltin(cmd)) |builtin| {
            const bang = builtin.bang;
            switch (builtin.kind) {
                .write, .wq => {
                    const v = s.views.get(view_id) orelse return o.fail(view_id, "unknown view {f}", .{vfmt(view_id)});
                    if (arg) |target| s.bindDocumentPath(o, v.document_id, target, &why) catch return o.fail(view_id, "{s}", .{why});
                    return s.finishSaveForView(o, view_id, v.document_id, builtin.kind == .wq);
                },
                .quit => {
                    if (!bang and s.abandonsUnsavedChanges(view_id))
                        return o.fail(view_id, "unsaved changes (add ! to override)", .{});
                    return s.detachForQuit(o, view_id);
                },
                .qall => {
                    if (!bang) if (s.firstUnsaved()) |m| return o.fail(view_id, "{s} has unsaved changes (add ! to override)", .{m.title});
                    return s.detachForQuit(o, view_id);
                },
                .wall => {
                    _ = s.saveAll(o, view_id);
                    return s.replyViewDiff(o, view_id);
                },
                .wqall => {
                    // A failed save may have saved other buffers or found one read-only.
                    if (!s.saveAll(o, view_id)) return s.replyViewDiff(o, view_id);
                    return s.detachForQuit(o, view_id);
                },
                .edit => {
                    // Buffers stay open when the view leaves them, saved or not (hidden buffers).
                    const path = arg orelse {
                        if (bang) return s.revertBuffer(o, view_id);
                        return o.fail(view_id, "usage: :e <path>, or :e! to revert", .{});
                    };
                    const at = if (s.config.path_line) nav.splitLineSuffix(path) else null;
                    const file = if (at) |a| a.path else path;
                    const was_open = blk: {
                        const canonical = s.canonicalizeOrNormalize(file);
                        defer s.gpa.free(canonical);
                        break :blk s.path_index.contains(canonical);
                    };
                    const new_file = !was_open and if (Io.Dir.cwd().access(s.io, file, .{})) |_| false else |e| e == error.FileNotFound;
                    const new_doc_id = s.openFile(o, file, &why) catch return o.fail(view_id, "{s}", .{why});
                    const v = s.views.get(view_id) orelse return o.fail(view_id, "unknown view {f}", .{vfmt(view_id)});
                    if (at) |a| {
                        s.jumpInView(o, v, new_doc_id, .{ .row = a.line -| 1, .column = if (a.col) |c| c -| 1 else 0 }, true);
                    } else if (new_doc_id != v.document_id) s.switchToDocument(o, v, new_doc_id);
                    if (new_file) if (s.documents.get(new_doc_id)) |nm| s.setStatus(v, "{s} [new file]", .{nm.title});
                    return s.replyViewDiff(o, view_id);
                },
                .buffer, .buffers => {
                    const v = s.views.get(view_id) orelse return o.fail(view_id, "unknown view {f}", .{vfmt(view_id)});
                    if (arg) |a| if (cmd[0] == 'b') {
                        const id = s.findBuffer(o, a, &why) orelse return o.fail(view_id, "{s}", .{why});
                        if (id != v.document_id) s.switchToDocument(o, v, id);
                        return s.replyViewDiff(o, view_id);
                    };
                    s.openBufferPicker(o, v);
                    return s.replyViewDiff(o, view_id);
                },
                .files => {
                    const v = s.views.get(view_id) orelse return o.fail(view_id, "unknown view {f}", .{vfmt(view_id)});
                    s.requestFiles(o, v);
                    return s.replyViewDiff(o, view_id);
                },
                .bnext, .bprev => {
                    const v = s.views.get(view_id) orelse return o.fail(view_id, "unknown view {f}", .{vfmt(view_id)});
                    s.cycleBuffer(o, v, builtin.kind == .bnext);
                    return s.replyViewDiff(o, view_id);
                },
                .bdelete => return s.deleteBuffer(o, view_id, bang),
                .dialect => {
                    const kind = std.meta.stringToEnum(DialectKind, arg orelse "") orelse
                        return o.fail(view_id, "usage: :dialect <helix|vim|kakoune|emacs>", .{});
                    if (s.views.get(view_id)) |v| {
                        if (s.documents.get(v.document_id)) |m| m.doc.closeViewContext(&v.ctx);
                        v.dialect.deinit(s.gpa);
                        v.dialect_kind = kind;
                        v.dialect = .init(kind);
                        if (s.documents.get(v.document_id)) |m| s.enterRest(v, m);
                        s.setStatus(v, "dialect: {t}", .{kind});
                    }
                    return s.replyViewDiff(o, view_id);
                },
                .theme => {
                    const v = s.views.get(view_id) orelse return o.fail(view_id, "unknown view {f}", .{vfmt(view_id)});
                    if (arg) |a| {
                        if (std.meta.stringToEnum(view_.ThemeMode, a)) |mode| {
                            if (!s.hasThemeVariants())
                                return o.fail(view_id, "no light or dark theme is configured (set theme.light or theme.dark)", .{});
                            s.setThemeChoice(o, view_id, .{ .mode = mode });
                        } else if (std.meta.stringToEnum(view_.ThemePreset, a)) |preset| {
                            s.setThemeChoice(o, view_id, .{ .preset = preset });
                        } else {
                            return o.fail(view_id, "usage: :theme <system|light|dark|zed|quiet|bare>", .{});
                        }
                    } else {
                        s.openThemePicker(v);
                    }
                    return s.replyViewDiff(o, view_id);
                },
                .icons => {
                    const v = s.views.get(view_id) orelse return o.fail(view_id, "unknown view {f}", .{vfmt(view_id)});
                    if (arg) |name| {
                        if (!s.setIconThemeChoice(o, view_id, name))
                            return o.fail(view_id, "no icon theme named \"{s}\"", .{name});
                    } else {
                        s.openIconThemePicker(v);
                    }
                    return s.replyViewDiff(o, view_id);
                },
                .format => {
                    const v = s.views.get(view_id) orelse return o.fail(view_id, "unknown view {f}", .{vfmt(view_id)});
                    s.requestFormat(o, v, null);
                    return s.replyViewDiff(o, view_id);
                },
                .reload => return o.fail(view_id, "no config path configured", .{}),
                .output => return s.showCapture(o, view_id),
                .ext => return s.handleExternalHistory(o, view_id, arg),
                .row_down, .row_up => {
                    const count = if (arg) |a| parseU32(a) orelse return o.fail(view_id, "usage: :{s} [count]", .{cmd}) else 1;
                    return s.moveRows(o, view_id, if (builtin.kind == .row_down) .forward else .backward, @max(count, 1));
                },
            }
        }
        if (s.findPluginCommand(cmd)) |pc| {
            const v = s.views.get(view_id) orelse return o.fail(view_id, "unknown view {f}", .{vfmt(view_id)});
            if (s.documents.get(v.document_id)) |m| {
                if (!pc.matchesDocument(m)) {
                    return o.fail(view_id, "{s}", .{pc.unavailableMessage(o.arena())});
                }
            }
            const job = s.gpa.create(PluginJob) catch oom();
            job.* = .{ .arena_state = .init(s.gpa), .kind = undefined };
            const a = job.arena_state.allocator();
            job.kind = .{ .command = .{
                .plugin_id = a.dupe(u8, pc.plugin_id) catch oom(),
                .name = a.dupe(u8, pc.name) catch oom(),
                .args = a.dupe(u8, arg orelse "") catch oom(),
                .view_id = view_id,
                .document_id = v.document_id,
            } };
            o.jobs.append(o.arena(), .{ .plugin = job }) catch oom();
            return s.replyViewDiff(o, view_id);
        }
        if (cmdline.refusesBang(cmd))
            return o.fail(view_id, ":{s} does not take !", .{cmd[0 .. cmd.len - 1]});
        const suggest_doc: ?DocumentId = if (s.views.get(view_id)) |v| v.document_id else null;
        if (cmdline.suggest(cmd, s.extraCommands(o.arena(), suggest_doc, null))) |name| {
            const bang: []const u8 = if (std.mem.endsWith(u8, cmd, "!")) "!" else "";
            return o.fail(view_id, "unknown command: {s} (did you mean :{s}{s}?)", .{ cmd, name, bang });
        }
        o.fail(view_id, "unknown command: {s}", .{cmd});
    }

    /// `:34`: the first non-blank of line 34 (the last line past the end; `null` for `:$`),
    /// recorded in the jump list as `G` is.
    fn gotoLineCommand(s: *Server, o: *Outcome, view_id: ViewId, line_1_based: ?u32) void {
        const v = s.views.get(view_id) orelse return o.fail(view_id, "unknown view {f}", .{vfmt(view_id)});
        const m = s.documents.get(v.document_id) orelse return o.fail(view_id, "unknown document {f}", .{dfmt(v.document_id)});
        const rope = m.doc.rope();
        const max_row = rope.maxPoint().row;
        const row = if (line_1_based) |l| @min(l -| 1, max_row) else max_row;
        const text = services.lineOfRope(s.gpa, rope, row);
        defer s.gpa.free(text);
        var indent: u32 = @intCast(text.len - std.mem.trimStart(u8, text, " \t").len);
        // A line of only blanks has its last blank, as in Vim, not the newline after it.
        if (indent == text.len and indent > 0) indent -= 1;
        s.jumpInView(o, v, m.id, .{ .row = row, .column = indent }, true);
        s.replyViewDiff(o, view_id);
    }

    /// `:row-down` / `:row-up`: `gj` / `gk` for `keymap`, extending the selection in select
    /// (visual) mode.
    fn moveRows(s: *Server, o: *Outcome, view_id: ViewId, dir: command.Direction, count: u32) void {
        const v = s.views.get(view_id) orelse return o.fail(view_id, "unknown view {f}", .{vfmt(view_id)});
        const m = s.documents.get(v.document_id) orelse return o.fail(view_id, "unknown document {f}", .{dfmt(v.document_id)});
        const extend = v.dialect.mode() == .select;
        s.setVisualWrap(o.arena(), v, m);
        m.doc.executeFor(&v.ctx, &s.registers, .{ .select = .{ .move_visual_line = .{ .dir = dir, .count = count, .behavior = if (extend) .extend else .move } } });
        const linewise = switch (v.dialect) {
            .vim => |d| d.visual_line,
            else => false,
        };
        if (extend and linewise) m.doc.executeFor(&v.ctx, &s.registers, .{ .select = .ensure_linewise_selection });
        s.replyViewDiff(o, view_id);
    }

    fn detachForQuit(s: *Server, o: *Outcome, view_id: ViewId) void {
        _ = s.detachView(o, view_id);
        o.reply(.{ .view_detached = .{ .view_id = view_id } });
        o.detached_view = view_id;
    }

    /// `:ext undo` / `:ext redo`: steps through the writes other programs made to the
    /// view's file, leaving the human's edits and undo history alone.
    fn handleExternalHistory(s: *Server, o: *Outcome, view_id: ViewId, arg: ?[]const u8) void {
        const redo = if (arg != null and std.mem.eql(u8, arg.?, "undo"))
            false
        else if (arg != null and std.mem.eql(u8, arg.?, "redo"))
            true
        else
            return o.fail(view_id, "usage: :ext <undo|redo>", .{});
        const v = s.views.get(view_id) orelse return o.fail(view_id, "unknown view {f}", .{vfmt(view_id)});
        const doc_id = v.document_id;
        const m = s.documents.get(doc_id) orelse return o.fail(view_id, "unknown document {f}", .{dfmt(doc_id)});
        const changed = if (redo) m.doc.redoActorFor(&v.ctx, .external) else m.doc.undoActorFor(&v.ctx, .external);
        s.setStatus(v, "{s}", .{if (redo)
            (if (changed) "redid an outside write" else "no outside write to redo")
        else
            (if (changed) "undid an outside write" else "no outside write to undo")});
        s.replyViewDiff(o, view_id);
        if (changed) s.broadcastsForOtherViews(o, doc_id, view_id);
    }

    /// Saves `doc_id` for `view_id`, formatting it with its language server first when its
    /// settings ask for that (the save then waits for the answer).
    fn finishSaveForView(s: *Server, o: *Outcome, view_id: ViewId, doc_id: DocumentId, detach_after: bool) void {
        const m = s.documents.get(doc_id) orelse return o.fail(view_id, "unknown document {f}", .{dfmt(doc_id)});
        const has_lsp = s.config.lsp_specs.len > 0 or s.config.lsp_server_refs.len > 0;
        // Language servers see a buffer shown as cells masked; formatting would write that back.
        if (m.settings.format_on_save and has_lsp and m.path != null and !m.read_only and s.cellSpec(m) == null) {
            if (s.views.get(view_id)) |v| if (v.document_id == doc_id) {
                s.requestFormat(o, v, .{ .detach = detach_after });
                return s.replyViewDiff(o, view_id);
            };
        }
        s.saveNow(o, view_id, doc_id, detach_after);
    }

    fn writeProtected(s: *const Server, doc_id: DocumentId) bool {
        return if (s.documents.get(doc_id)) |m| m.write_protected else false;
    }

    /// `saveDocument`, and a save that found the file read-only shows [RO] in the other views
    /// on it. The view that saved, `view_id`, is the caller's to answer: its diff goes as a
    /// direct reply, which the client receives before any broadcast, so a broadcast diff for
    /// it would arrive after a later one.
    fn saveShowingWriteProtection(s: *Server, o: *Outcome, view_id: ViewId, doc_id: DocumentId, why: *[]const u8) Failure!void {
        const protected_before = s.writeProtected(doc_id);
        s.saveDocument(o, doc_id, why) catch |e| {
            if (s.writeProtected(doc_id) != protected_before) s.broadcastsForOtherViews(o, doc_id, view_id);
            return e;
        };
    }

    fn saveNow(s: *Server, o: *Outcome, view_id: ViewId, doc_id: DocumentId, detach_after: bool) void {
        var why: []const u8 = "";
        const protected_before = s.writeProtected(doc_id);
        s.saveShowingWriteProtection(o, view_id, doc_id, &why) catch {
            o.fail(view_id, "{s}", .{why});
            // The saving view shows [RO] too.
            if (s.writeProtected(doc_id) != protected_before)
                if (s.buildViewDiff(o, view_id)) |diff| o.reply(.{ .view_update = diff });
            return;
        };
        o.reply(.{ .saved = .{ .document_id = doc_id } });
        if (detach_after) {
            _ = s.detachView(o, view_id);
            o.reply(.{ .view_detached = .{ .view_id = view_id } });
            o.detached_view = view_id;
        } else {
            if (s.views.get(view_id)) |v| if (s.documents.get(doc_id)) |m| s.setStatus(v, "written {s}", .{m.title});
            const diff = s.buildViewDiff(o, view_id) orelse return o.fail(view_id, "unknown view {f}", .{vfmt(view_id)});
            o.reply(.{ .view_update = diff });
        }
        // Other panes on the document see it clean now, and see any write the save merged.
        s.broadcastsForOtherViews(o, doc_id, view_id);
    }

    /// Whether `view_id` is the last view on a document with unsaved changes, so that
    /// leaving it would strand them in a buffer no pane shows.
    fn abandonsUnsavedChanges(s: *const Server, view_id: ViewId) bool {
        const v = s.views.get(view_id) orelse return false;
        const m = s.documents.get(v.document_id) orelse return false;
        if (!m.isDirty()) return false;
        for (s.views.values()) |other| {
            if (other.document_id == v.document_id and other.id != view_id) return false;
        }
        return true;
    }

    /// Sends the view the images of `lines` it has not had, and tells it to forget those no
    /// block of its buffer has any more (replaced, removed, or another buffer's).
    fn sendBlockImages(s: *Server, o: *Outcome, v: *ViewSession, m: *const ManagedDocument, lines: []const VisibleLine) void {
        var gone: std.ArrayList(u64) = .empty;
        var it = v.sent_images.keyIterator();
        while (it.next()) |id| if (m.blocks.image(id.*) == null) gone.append(o.arena(), id.*) catch oom();
        for (gone.items) |id| {
            _ = v.sent_images.remove(id);
            o.broadcast(v.id, .{ .block_image = .{ .view_id = v.id, .id = id } });
        }
        for (lines) |line| for (line.below) |row| {
            const ref = row.image orelse continue;
            const got = v.sent_images.getOrPut(s.gpa, ref.id) catch oom();
            if (got.found_existing) continue;
            const img = m.blocks.image(ref.id) orelse {
                _ = v.sent_images.remove(ref.id);
                continue;
            };
            const png = o.arena().dupe(u8, img.png) catch oom();
            o.broadcast(v.id, .{ .block_image = .{ .view_id = v.id, .id = ref.id, .png_base64 = png } });
        };
    }

    fn replyViewDiff(s: *Server, o: *Outcome, view_id: ViewId) void {
        const diff = s.buildViewDiff(o, view_id) orelse return o.fail(view_id, "unknown view {f}", .{vfmt(view_id)});
        o.reply(.{ .view_update = diff });
    }

    fn broadcastsForOtherViews(s: *Server, o: *Outcome, doc_id: DocumentId, exclude: ViewId) void {
        for (s.views.values()) |v| {
            if (v.document_id != doc_id or v.id == exclude) continue;
            if (s.buildViewDiff(o, v.id)) |diff| o.broadcast(v.id, .{ .view_update = diff });
        }
    }

    fn buildDiffsForDocument(s: *Server, o: *Outcome, doc_id: DocumentId) void {
        for (s.views.values()) |v| {
            if (v.document_id != doc_id) continue;
            if (s.buildViewDiff(o, v.id)) |diff| o.broadcast(v.id, .{ .view_update = diff });
        }
    }

    /// Views whose picker previews `doc_id` refresh their preview when its parse lands, so
    /// the preview gets its spans without waiting for the view's next update.
    fn refreshPickerPreviewsFor(s: *Server, o: *Outcome, doc_id: DocumentId) void {
        if (!s.config.picker_preview) return;
        for (s.views.values()) |v| {
            if (v.document_id == doc_id) continue;
            const p: *nav.Picker = if (v.nav.picker) |*p| p else continue;
            if (p.loading) continue;
            const e = p.current() orelse continue;
            const id = e.doc orelse s.path_index.get(e.loc.path) orelse continue;
            if (id != doc_id) continue;
            if (s.buildViewDiff(o, v.id)) |diff| o.broadcast(v.id, .{ .view_update = diff });
        }
    }

    /// A full update for the view, allocated in `arena`, leaving what was sent and the
    /// scroll position alone: what a client starting afresh would be sent (tests compare it
    /// with what the incremental updates built). Null for an unknown view or document.
    pub fn fullViewDiff(s: *const Server, arena: Allocator, view_id: ViewId) ?ViewDiff {
        const v = s.views.get(view_id) orelse return null;
        const m = s.documents.get(v.document_id) orelse return null;
        var scroll = v.scroll;
        const snap = viewport.compute(arena, &m.doc, &v.ctx, v.size, s.viewOptions(m), &scroll, m.blocks.layout(arena, m.doc.snapshot(), v.graphics), s.cellsOf(arena, m));
        applyDiagnostics(arena, m, scroll.top_line, snap);
        const ops = arena.alloc(view_.LinePatchOp, 1) catch oom();
        ops[0] = .{ .splice = .{ .index = 0, .delete_count = 0, .insert = snap.visible_lines } };
        return s.viewDiffOf(arena, v, m, scroll, snap, true, m.title, ops);
    }

    /// The view's next update: what changed since it was last sent (everything, the first
    /// time or after a full sync). Null for an unknown view or document.
    fn buildViewDiff(s: *Server, o: *Outcome, view_id: ViewId) ?ViewDiff {
        const gpa = s.gpa;
        const arena = o.arena();
        const v = s.views.get(view_id) orelse return null;
        const m = s.documents.get(v.document_id) orelse return null;
        s.syncSurface(o, v);
        const cells = s.cellsOf(arena, m);
        s.settleCursor(v, m, cells);
        const snap = viewport.compute(arena, &m.doc, &v.ctx, v.size, s.viewOptions(m), &v.scroll, m.blocks.layout(arena, m.doc.snapshot(), v.graphics), cells);
        applyDiagnostics(arena, m, v.scroll.top_line, snap);
        s.sendBlockImages(o, v, m, snap.visible_lines);
        const float = s.floatOf(v.id);
        if (v.nav.picker) |*p| if (float) |f| {
            // The picker fills its window: all but the edges, the query line and its rule.
            p.setRows(f.float.size.height -| 4);
            s.refreshPickerPreview(p, f.float.size.height -| 2, f.float.size.height -| 2);
        } else {
            p.setRows(s.pickerRows(v.size.width, v.size.height));
            // As many lines as the box beside the list has rows (the client's `renderPicker`).
            s.refreshPickerPreview(p, v.size.height, @max(@as(u32, layout.picker_preview_rows), @as(u32, @intCast(p.listRows())) + 2));
        };
        if (float) |f| o.broadcast(f.id, .{ .view_update = floatDiff(arena, f.id, f.float, v, s.activeIconTheme()) });

        v.revision += 1;
        var is_full = false;
        var title: ?[]const u8 = null;
        var ops: []const view_.LinePatchOp = undefined;
        if (v.sent) |prev| {
            ops = line_ops.computeLineOps(arena, prev.lines, snap.visible_lines);
            if (!std.mem.eql(u8, prev.title, m.title)) title = arena.dupe(u8, m.title) catch oom();
            freeSent(gpa, prev);
        } else {
            is_full = true;
            const one = arena.alloc(view_.LinePatchOp, 1) catch oom();
            one[0] = .{ .splice = .{ .index = 0, .delete_count = 0, .insert = snap.visible_lines } };
            ops = one;
            title = arena.dupe(u8, m.title) catch oom();
        }
        v.sent = .{
            .lines = clone.clone([]const VisibleLine, gpa, snap.visible_lines) catch oom(),
            .title = gpa.dupe(u8, m.title) catch oom(),
        };

        return s.viewDiffOf(arena, v, m, v.scroll, snap, is_full, title, ops);
    }

    /// Rows of picker items a view of `width × height` shows at most: `ui.picker_rows`, cut
    /// to what the text area holds under the picker's edges and query line.
    fn pickerRows(s: *const Server, width: u16, height: u16) usize {
        const ed_rows = layout.editorRowsForLayout(width, height, s.config.layoutOptions());
        return @max(@min(s.config.picker_rows, ed_rows -| 4), 1);
    }

    /// Brings the picker's preview to its selected entry: the lines around the place it
    /// names, from the open buffer when there is one, else from the start of the file on
    /// disk (read again only when the selection moves to another entry or the number of
    /// lines the preview shows changes with the view's size).
    /// With nothing to show (still loading, or no match) the preview is empty rather than
    /// gone, so the picker keeps its shape.
    fn refreshPickerPreview(s: *Server, p: *nav.Picker, view_rows: u16, box_rows: u32) void {
        if (!s.config.picker_preview) return p.setPreview(null);
        const gpa = s.gpa;
        const e = (if (p.loading) null else p.current()) orelse
            return p.setPreview(.{ .key_path = gpa.dupe(u8, "") catch oom(), .key_line = 0 });
        if (e.theme != null) return p.setPreview(null);
        const rows: u32 = @max(@min(view_rows, box_rows), 1);
        if (p.preview) |*pv| if (pv.isDiskPreviewOf(e, rows)) return;
        var pv: nav.Picker.Preview = .{ .key_path = gpa.dupe(u8, e.loc.path) catch oom(), .key_line = e.loc.line, .rows = rows };
        const open = if (e.doc orelse s.path_index.get(e.loc.path)) |id| s.documents.get(id) else null;
        if (open) |m| {
            nav.previewRope(&pv, gpa, m.doc.rope(), e.loc.line, rows);
            const first = pv.first_line;
            const raw = m.doc.highlightLines(first, first +| @as(u32, @intCast(pv.lines.len)));
            nav.setPreviewSpans(&pv, gpa, raw);
        } else if (e.loc.path.len > 0) {
            pv.from_disk = true;
            s.readFilePreview(&pv, e.loc.line, rows);
        }
        p.setPreview(pv);
    }

    /// At most this much of a file that is not open is read for its preview.
    const preview_file_bytes = 256 * 1024;

    /// Fills `pv` from the start of the file at `pv.key_path` (relative paths are under the
    /// workspace root), reading only until the lines it shows are in.
    fn readFilePreview(s: *Server, pv: *nav.Picker.Preview, line: u32, rows: u32) void {
        const gpa = s.gpa;
        const path = if (std.fs.path.isAbsolute(pv.key_path) or s.workspace_root == null)
            gpa.dupe(u8, pv.key_path) catch oom()
        else
            std.fs.path.join(gpa, &.{ s.workspace_root.?, pv.key_path }) catch oom();
        defer gpa.free(path);
        const file = Io.Dir.cwd().openFile(s.io, path, .{}) catch {
            pv.message = "cannot read the file";
            return;
        };
        defer file.close(s.io);
        const buf = gpa.alloc(u8, preview_file_bytes) catch oom();
        defer gpa.free(buf);
        // Lines up to the last one shown, plus the one that ends it.
        const want_newlines = @as(usize, line) + rows + 1;
        var n: usize = 0;
        var newlines: usize = 0;
        var eof = false;
        while (n < buf.len and newlines < want_newlines) {
            const start = n;
            const end = @min(start + 16 * 1024, buf.len);
            const got = file.readPositionalAll(s.io, buf[start..end], start) catch {
                pv.message = "cannot read the file";
                return;
            };
            newlines += std.mem.count(u8, buf[start .. start + got], "\n");
            n = start + got;
            if (got < end - start) {
                eof = true;
                break;
            }
        }
        nav.previewText(pv, gpa, buf[0..n], !eof, line, rows);
        if (pv.message == null) {
            nav.highlightPreviewText(pv, gpa, buf[0..n], !eof, LanguageId.fromPath(pv.key_path), s.config.syntax);
        }
    }

    /// Puts the diagnostics' marks on the lines `snap` shows of `m`, anchored in the
    /// document's current text.
    fn applyDiagnostics(arena: Allocator, m: *const ManagedDocument, first: u32, snap: viewport.Snapshot) void {
        if (m.diagnostics.items.len == 0 or snap.visible_lines.len == 0) return;
        const marks = lsp_sync.rowMarks(arena, m.doc.snapshot(), m.diagnostics.items, first, snap.visible_lines.len);
        for (snap.visible_lines, marks) |*line, rm| {
            line.marks = rm.marks;
            line.gutter = rm.gutter;
            line.diagnostic = rm.diagnostic;
        }
    }

    /// How many diagnostics of each severity `m` has; null when it has none.
    fn diagnosticCounts(m: *const ManagedDocument) ?view_.DiagnosticCounts {
        if (m.diagnostics.items.len == 0) return null;
        var c: view_.DiagnosticCounts = .{};
        for (m.diagnostics.items) |d| switch (d.severity) {
            .@"error" => c.errors += 1,
            .warning => c.warnings += 1,
            .info => c.info += 1,
            .hint => c.hints += 1,
        };
        return c;
    }

    /// The open buffers as tabs, with `active` highlighted.
    fn tabsFor(s: *const Server, arena: Allocator, active: DocumentId) []const view_.TabView {
        var out: std.ArrayList(view_.TabView) = .empty;
        for (s.documents.keys(), s.documents.values()) |id, dm| {
            if (s.isCaptureDoc(id)) continue;
            out.append(arena, .{
                .title = arena.dupe(u8, dm.title) catch oom(),
                .active = id == active,
                .dirty = dm.isDirty(),
            }) catch oom();
        }
        return out.items;
    }

    fn completionView(arena: Allocator, c: *const Completion) view_.CompletionView {
        const items = arena.alloc(view_.CompletionItem, c.items.len) catch oom();
        for (items, c.items) |*dst, it| dst.* = .{
            .label = it.label,
            .detail = it.detail,
            .documentation = it.documentation,
        };
        return .{ .anchor = c.anchor, .items = items, .selected = c.selected };
    }

    /// What the next key can do while a sequence waits: the keymap bindings that continue
    /// the keys typed so far, and the dialect's menu (space) under them. Null when nothing
    /// waits or nothing could follow.
    fn keyHints(s: *const Server, arena: Allocator, v: *const ViewSession) ?view_.KeyHintsView {
        if (v.prompt != null or v.nav.picker != null) return null;
        var hints: std.ArrayList(view_.KeyHint) = .empty;
        var next_keys: std.ArrayList(input.KeyEvent) = .empty;
        var typed: []const input.KeyEvent = &.{};
        var menu: ?DialectMenu = null;
        if (v.keys_pending.items.len > 0) {
            typed = v.keys_pending.items;
            const buffer = s.keyBuffer(v) orelse return null;
            const top = pluginMode(v);
            const own = if (top) |mode| s.plugin_keys.continuing(arena, mode, "", buffer, typed) else &.{};
            for (own) |b| addHint(arena, &hints, &next_keys, b.keys[typed.len..], b.label);
            // What the plugin's mode does not leave to the editor ends here.
            if (top != null and !plugin_keys.passes(typed[0])) {
                if (hints.items.len == 0) return null;
                return .{ .title = keysLabel(arena, typed), .hints = hints.items };
            }
            const first_user = hints.items.len;
            for (s.config.keymap.bindingsFor(v.dialect_kind, keymapMode(v))) |b| {
                if (b.keys.len <= typed.len or !server_config.keysEql(b.keys[0..typed.len], typed)) continue;
                addHint(arena, &hints, &next_keys, b.keys[typed.len..], std.mem.trim(u8, b.command, " \t\r\n"));
            }
            // The keymap is a Lua table, whose order means nothing: list it by key.
            std.mem.sort(view_.KeyHint, hints.items[first_user..], {}, struct {
                fn lt(_: void, a: view_.KeyHint, b: view_.KeyHint) bool {
                    return std.mem.order(u8, a.key, b.key) == .lt;
                }
            }.lt);
            for (s.plugin_keys.continuing(arena, null, @tagName(keymapMode(v)), buffer, typed)) |b|
                addHint(arena, &hints, &next_keys, b.keys[typed.len..], b.label);
            // Keys that started a binding but did not finish one are replayed into the
            // dialect, which may leave the space menu waiting for the next key.
            menu = v.dialect.menuAfterKeys(arena, typed);
        } else if (v.dialect.menu()) |m| {
            menu = m;
            typed = &.{input.KeyEvent.char(' ')};
        }
        if (menu) |m| for (m.entries) |entry| {
            const key = input.KeyEvent.char(entry.key);
            const taken = for (next_keys.items) |k| {
                if (std.meta.eql(k, key)) break true;
            } else false;
            if (!taken) hints.append(arena, .{ .key = keyLabel(arena, key), .label = entry.label }) catch oom();
        };
        if (hints.items.len == 0) return null;
        return .{ .title = keysLabel(arena, typed), .hints = hints.items };
    }

    /// Adds the hint of a binding `rest` keys away, unless its next key has one.
    fn addHint(arena: Allocator, hints: *std.ArrayList(view_.KeyHint), next_keys: *std.ArrayList(input.KeyEvent), rest: []const input.KeyEvent, label: []const u8) void {
        for (next_keys.items) |k| if (std.meta.eql(k, rest[0])) return;
        next_keys.append(arena, rest[0]) catch oom();
        hints.append(arena, .{ .key = keyLabel(arena, rest[0]), .label = if (rest.len == 1) label else "+more" }) catch oom();
    }

    fn keysLabel(arena: Allocator, keys: []const input.KeyEvent) []const u8 {
        var title: std.Io.Writer.Allocating = .init(arena);
        for (keys, 0..) |k, i| {
            if (i > 0) title.writer.writeByte(' ') catch oom();
            title.writer.writeAll(keyLabel(arena, k)) catch oom();
        }
        return title.written();
    }

    /// `key` in key notation, a plain named key without its brackets (`space`, `esc`).
    fn keyLabel(arena: Allocator, key: input.KeyEvent) []const u8 {
        const text = std.fmt.allocPrint(arena, "{f}", .{key}) catch oom();
        if (key.modifiers.isEmpty() and text.len > 2 and text[0] == '<') return text[1 .. text.len - 1];
        return text;
    }

    fn keymapMode(v: *const ViewSession) server_config.Keymap.Mode {
        return switch (v.dialect.mode()) {
            .normal => .normal,
            .select => .select,
            .insert => .insert,
        };
    }

    fn viewDiffOf(
        s: *const Server,
        arena: Allocator,
        v: *const ViewSession,
        m: *const ManagedDocument,
        scroll: viewport.Scroll,
        snap: viewport.Snapshot,
        is_full: bool,
        title: ?[]const u8,
        ops: []const view_.LinePatchOp,
    ) ViewDiff {
        const chrome = layout.hasChromeFor(v.size.width, v.size.height);
        return .{
            .view_id = v.id,
            .document_id = m.id,
            .revision = v.revision,
            .ack_seq = v.ack_seq,
            .is_full = is_full,
            .viewport = .{
                .top_line = scroll.top_line,
                .sub_line_row_offset = scroll.sub_line_row_offset,
                .total_lines = snap.total_lines,
                .size = v.size,
                .tab_width = if (m.settings.tab_width != s.config.editor.tab_width) m.settings.tab_width else null,
                .left_col = if (m.settings.soft_wrap) null else scroll.left_col,
                .rulers = arena.dupe(u16, m.settings.rulers.slice()) catch oom(),
            },
            .mode = v.ctx.mode,
            .dirty = m.isDirty(),
            .title = title,
            .line_ops = ops,
            .selections = snap.selections,
            .prompt = if (v.prompt) |p| .{
                .prefix = p.kind.prefix(),
                .input = arena.dupe(u8, p.input.items) catch oom(),
                .cursor_byte = @intCast(p.cursor_byte),
                .completions = if (p.completionWord()) |word|
                    p.completions(arena, s.extraCommands(arena, v.document_id, word))
                else
                    &.{},
                .completion_selected = if (p.cycle) |c| c.index else null,
            } else null,
            .status_message = if (v.status_message) |msg| arena.dupe(u8, msg) catch oom() else null,
            .picker = if (v.surface_state != .in_view) null else if (v.nav.picker) |*p| p.toView(arena, s.activeIconTheme()) else null,
            .popup = if (v.surface_state != .in_view) null else if (v.nav.popup) |pop| .{
                .anchor = pop.anchor,
                .lines = clone.clone([]const []const u8, arena, pop.lines) catch oom(),
                .spans = clone.clone([]const []const view_.SemanticSpan, arena, pop.spans) catch oom(),
            } else null,
            .completion = if (v.completion) |*c| completionView(arena, c) else null,
            .key_hints = if (s.config.key_hints) s.keyHints(arena, v) else null,
            .tabs = if (chrome and s.config.tab_bar) s.tabsFor(arena, v.document_id) else &.{},
            .breadcrumb = if (chrome and s.config.breadcrumb)
                (if (m.path) |p| s.displayPath(arena, p) else m.title)
            else
                null,
            .indicators = s.allIndicators(arena, v.document_id),
            // `[RO]` on the status line, also for a file that cannot be saved.
            .read_only = m.read_only or m.write_protected,
            .diagnostics = diagnosticCounts(m),
            .ctrl_s_is_key = if (v.dialect_kind == .emacs) true else null,
            .mode_label = if (pluginMode(v)) |mode| arena.dupe(u8, mode.label) catch oom() else null,
            .section = if (pluginMode(v)) |mode| if (mode.section) |prefix| blk: {
                const row = for (snap.selections) |sel| {
                    if (sel.is_primary) break sel.cursor.line;
                } else 0;
                if (cells_.at(s.cellsOf(arena, m), row)) |c| break :blk .{ .start = c.head orelse c.first, .end = c.bottom() };
                break :blk blocks_.section(m.doc.rope(), @min(row, m.doc.rope().maxPoint().row), prefix);
            } else null else null,
        };
    }

    // -------------------------------------------------------------------------
    // Plugin host API surface (called under `server_mutex` by the plugin bridge)
    // -------------------------------------------------------------------------

    fn extraCommands(s: *const Server, arena: Allocator, doc_id: ?DocumentId, name_prefix: ?[]const u8) []const cmdline.Command {
        if (s.plugin_commands.items.len == 0) return &.{};
        const m = if (doc_id) |id| s.documents.get(id) else null;
        var prefix_cache: std.StringHashMapUnmanaged(bool) = .empty;
        var out: std.ArrayList(cmdline.Command) = .empty;
        for (s.plugin_commands.items) |*src| {
            if (name_prefix) |prefix| if (!std.mem.startsWith(u8, src.name, prefix)) continue;
            if (m) |doc| if (!src.matchesDocumentWithCache(doc, arena, &prefix_cache)) continue;
            out.append(arena, .{ .name = src.name, .detail = src.detail }) catch oom();
        }
        return out.items;
    }

    fn findPluginCommand(s: *const Server, name: []const u8) ?*const PluginCommand {
        var i = s.plugin_commands.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, s.plugin_commands.items[i].name, name)) return &s.plugin_commands.items[i];
        }
        return null;
    }

    /// The indicators a view of `doc_id` shows.
    fn allIndicators(s: *const Server, arena: Allocator, doc_id: DocumentId) []const view_.StatusIndicator {
        if (s.plugin_indicators.items.len == 0) return s.indicators;
        var out: std.ArrayList(view_.StatusIndicator) = .empty;
        out.appendSlice(arena, s.indicators) catch oom();
        for (s.plugin_indicators.items) |src| {
            if (src.document_id) |d| if (d != doc_id) continue;
            out.append(arena, .{ .text = arena.dupe(u8, src.text) catch oom(), .level = src.level }) catch oom();
        }
        return out.items;
    }

    pub fn registerLanguage(
        s: *Server,
        plugin_id: ?[]const u8,
        id: []const u8,
        extensions: []const []const u8,
        filenames: []const []const u8,
    ) void {
        s.lang_registry.registerForPlugin(plugin_id, id, extensions, filenames);
    }

    /// Hands the drawing of `surface` to a plugin; the last plugin to ask has it.
    pub fn claimSurface(s: *Server, plugin_id: []const u8, surface: Surface) void {
        if (s.surface_owners.get(surface)) |old| s.gpa.free(old);
        s.surface_owners.set(surface, s.gpa.dupe(u8, plugin_id) catch oom());
    }

    /// Asks clients that attach from now on for these environment variables.
    pub fn requestClientEnv(s: *Server, names: []const []const u8) void {
        for (names) |name| {
            for (s.client_env.items) |have| {
                if (std.mem.eql(u8, have, name)) break;
            } else s.client_env.append(s.gpa, s.gpa.dupe(u8, name) catch oom()) catch oom();
        }
    }

    /// The variables of the view's client, copied into `arena`. Null for an unknown view.
    pub fn clientEnv(s: *Server, arena: Allocator, view_id: ?ViewId) ?[]const view_.EnvVar {
        const v = s.resolveView(view_id) orelse return null;
        return clone.clone([]const view_.EnvVar, arena, v.env) catch oom();
    }

    /// Removes languages, commands, and indicators registered by `plugin_id` (used when
    /// `pb_init` traps or times out).
    pub fn unregisterPlugin(s: *Server, plugin_id: []const u8) void {
        s.lang_registry.unregisterPlugin(plugin_id);
        s.plugin_keys.unregister(plugin_id);
        for (s.views.values()) |v| if (v.plugin_mode) |pm| if (std.mem.eql(u8, pm.mode.plugin_id, plugin_id)) {
            v.plugin_mode = null;
        };
        for (&s.surface_owners.values) |*owner| if (owner.*) |id| if (std.mem.eql(u8, id, plugin_id)) {
            s.gpa.free(id);
            owner.* = null;
        };
        var i = s.plugin_commands.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, s.plugin_commands.items[i].plugin_id, plugin_id)) {
                var removed = s.plugin_commands.orderedRemove(i);
                removed.deinit(s.gpa);
            }
        }
        var j = s.plugin_indicators.items.len;
        while (j > 0) {
            j -= 1;
            if (std.mem.eql(u8, s.plugin_indicators.items[j].plugin_id, plugin_id)) {
                var removed = s.plugin_indicators.orderedRemove(j);
                removed.deinit(s.gpa);
            }
        }
        s.icon_themes.unregister(plugin_id);
        if (s.icon_theme_override) |name| if (s.icon_themes.find(name) == null) {
            s.gpa.free(name);
            s.icon_theme_override = null;
        };
    }

    pub fn registerPluginCommand(s: *Server, plugin_id: []const u8, name: []const u8, detail: []const u8, files: []const plugin_keys.Files) bool {
        if (cmdline.isBuiltin(name)) return false;
        const gpa = s.gpa;
        const owned_files = cloneCommandFiles(gpa, files);
        for (s.plugin_commands.items) |*existing| {
            if (std.mem.eql(u8, existing.name, name)) {
                existing.deinit(gpa);
                existing.* = .{
                    .plugin_id = gpa.dupe(u8, plugin_id) catch oom(),
                    .name = gpa.dupe(u8, name) catch oom(),
                    .detail = gpa.dupe(u8, detail) catch oom(),
                    .files = owned_files,
                };
                return true;
            }
        }
        s.plugin_commands.append(gpa, .{
            .plugin_id = gpa.dupe(u8, plugin_id) catch oom(),
            .name = gpa.dupe(u8, name) catch oom(),
            .detail = gpa.dupe(u8, detail) catch oom(),
            .files = owned_files,
        }) catch oom();
        return true;
    }

    fn cloneCommandFiles(gpa: Allocator, files: []const plugin_keys.Files) []PluginCommand.FileFilter {
        if (files.len == 0) return &.{};
        const out = gpa.alloc(PluginCommand.FileFilter, files.len) catch oom();
        for (out, files) |*dst, src| {
            const exts = gpa.alloc([]u8, src.extensions.len) catch oom();
            for (exts, src.extensions) |*edst, esrc| {
                edst.* = gpa.dupe(u8, std.mem.trimStart(u8, esrc, ".")) catch oom();
            }
            dst.* = .{
                .extensions = exts,
                .line_prefix = if (src.line_prefix) |p| gpa.dupe(u8, p) catch oom() else null,
            };
        }
        return out;
    }

    pub fn setPluginIndicator(
        s: *Server,
        o: *Outcome,
        plugin_id: []const u8,
        id: []const u8,
        text: ?[]const u8,
        level: view_.IndicatorLevel,
        document_id: ?DocumentId,
    ) void {
        const gpa = s.gpa;
        // A closed document's (a kernel's first output after it): removeDocument has run, and
        // its id is never used again, so the entry would stay unseen until the server ends.
        if (document_id) |doc| if (!s.documents.contains(doc)) return;
        var found: ?usize = null;
        // One per document: a plugin uses the same `id` for each.
        for (s.plugin_indicators.items, 0..) |ind, i| {
            if (std.mem.eql(u8, ind.plugin_id, plugin_id) and std.mem.eql(u8, ind.id, id) and ind.document_id == document_id) {
                found = i;
                break;
            }
        }
        if (text) |t| {
            if (found) |idx| {
                const cur = &s.plugin_indicators.items[idx];
                if (cur.level == level and std.mem.eql(u8, cur.text, t)) return;
                gpa.free(cur.text);
                cur.text = gpa.dupe(u8, t) catch oom();
                cur.level = level;
            } else {
                s.plugin_indicators.append(gpa, .{
                    .plugin_id = gpa.dupe(u8, plugin_id) catch oom(),
                    .id = gpa.dupe(u8, id) catch oom(),
                    .text = gpa.dupe(u8, t) catch oom(),
                    .level = level,
                    .document_id = document_id,
                }) catch oom();
            }
        } else if (found) |idx| {
            var old = s.plugin_indicators.orderedRemove(idx);
            old.deinit(gpa);
        } else {
            return;
        }
        for (s.views.values()) |v| {
            // One document's indicator shows only in its views.
            if (document_id) |doc| if (v.document_id != doc) continue;
            if (s.buildViewDiff(o, v.id)) |diff| o.broadcast(v.id, .{ .view_update = diff });
        }
    }

    pub const ApplyTextEditsError = Document.PointEditError || error{ DocumentNotFound, ReadOnly };

    /// Validates and applies `edits` (in byte points) to `doc_id` as a single undoable edit
    /// and broadcasts the updated view diffs to every view showing `doc_id`.
    pub fn applyTextEdits(s: *Server, o: *Outcome, doc_id: DocumentId, edits: []const lsp_manager.TextEdit) ApplyTextEditsError!usize {
        const m = s.documents.get(doc_id) orelse return error.DocumentNotFound;
        if (m.read_only) return error.ReadOnly;
        if (edits.len == 0) return 0;
        const point_edits = o.arena().alloc(Document.PointEdit, edits.len) catch oom();
        for (point_edits, edits) |*dst, src| {
            dst.* = .{ .start = src.start, .end = src.end, .new_text = src.new_text };
        }
        var applied: usize = 0;
        const dirty_before = m.isDirty();
        var owner_view: ?*ViewSession = null;
        for (s.views.values()) |v| {
            if (v.document_id == doc_id) {
                owner_view = v;
                break;
            }
        }
        if (owner_view) |v| {
            applied = try m.doc.applyPointEditsFor(&v.ctx, point_edits);
        } else {
            var tmp_ctx = m.doc.newViewContext();
            defer tmp_ctx.deinit(s.gpa);
            defer m.doc.closeViewContext(&tmp_ctx);
            applied = try m.doc.applyPointEditsFor(&tmp_ctx, point_edits);
        }
        if (applied > 0) {
            for (s.views.values()) |v| {
                if (v.document_id == doc_id) {
                    // `:format`, a rename or a code action changes the file as `:s` does.
                    s.warnFirstChangeWriteProtected(v, m, dirty_before);
                    if (s.buildViewDiff(o, v.id)) |diff| o.broadcast(v.id, .{ .view_update = diff });
                }
            }
        }
        return applied;
    }

    fn resolveView(s: *Server, view_id: ?ViewId) ?*ViewSession {
        if (view_id) |id| return s.views.get(id);
        return if (s.views.count() > 0) s.views.values()[s.views.count() - 1] else null;
    }

    /// Tells the client of the view to leave for the server `argv` reaches, attaching to
    /// `path` there (`editor.reconnect`). Refused while the view's buffer has unsaved
    /// changes: they would stay behind, out of sight, in this server.
    pub fn reconnectView(s: *Server, o: *Outcome, view_id: ?ViewId, argv: []const []const u8, path: ?[]const u8) error{ NoView, Unsaved }!void {
        const v = s.resolveView(view_id) orelse return error.NoView;
        if (s.documents.get(v.document_id)) |m| if (m.isDirty()) return error.Unsaved;
        const a = o.arena();
        const owned = clone.clone([]const []const u8, a, argv) catch oom();
        const doc = if (path) |p| a.dupe(u8, p) catch oom() else null;
        o.broadcast(v.id, .{ .reconnect = .{ .command = owned, .document = doc } });
    }

    /// Shows a PNG beside the view, in place of the one shown, or takes it away when
    /// `png_base64` is null (`ui.show_image`, `ui.close_image`). A new image goes to the
    /// plugin that claimed the `image` surface to open a window for, as an overlay does;
    /// without one, or until a window attaches, the view's client draws it beside the text
    /// and sizes the view to what is left.
    pub fn showImageForView(s: *Server, o: *Outcome, plugin_id: []const u8, view_id: ?ViewId, png_base64: ?[]const u8, width_percent: u8) bool {
        const gpa = s.gpa;
        const v = s.resolveView(view_id) orelse return false;
        const png = png_base64 orelse {
            const img = v.image orelse return true;
            s.closeImageWindow(o, v);
            if (img.state == .in_view) o.broadcast(v.id, .{ .image = .{ .view_id = v.id } });
            img.deinit(gpa);
            v.image = null;
            return true;
        };
        if (v.image) |*img| {
            gpa.free(img.png_base64);
            img.png_base64 = gpa.dupe(u8, png) catch oom();
            img.width_percent = width_percent;
            if (!std.mem.eql(u8, img.plugin_id, plugin_id)) {
                gpa.free(img.plugin_id);
                img.plugin_id = gpa.dupe(u8, plugin_id) catch oom();
            }
            switch (img.state) {
                .in_view => s.sendImageTo(o, v.id, v.id),
                .floating => if (img.window) |w| s.sendImageTo(o, w, v.id),
                .asked => {},
            }
            return true;
        }
        v.image = .{
            .png_base64 = gpa.dupe(u8, png) catch oom(),
            .width_percent = width_percent,
            .plugin_id = gpa.dupe(u8, plugin_id) catch oom(),
            .state = .in_view,
        };
        const owner = s.surface_owners.get(.image) orelse {
            s.sendImageTo(o, v.id, v.id);
            return true;
        };
        s.next_surface_token += 1;
        v.image.?.token = s.next_surface_token;
        v.image.?.state = .asked;
        const job = gpa.create(PluginJob) catch oom();
        job.* = .{ .arena_state = .init(gpa), .kind = undefined };
        job.kind = .{ .surface_open = .{
            .plugin_id = job.arena_state.allocator().dupe(u8, owner) catch oom(),
            .surface = .image,
            .title = "image",
            .view_id = v.id,
            .token = v.image.?.token,
            .width_percent = width_percent,
        } };
        o.jobs.append(o.arena(), .{ .plugin = job }) catch oom();
        return true;
    }

    pub fn setStatusForView(s: *Server, o: *Outcome, view_id: ?ViewId, text: []const u8) bool {
        const v = s.resolveView(view_id) orelse return false;
        if (v.status_message) |cur| if (std.mem.eql(u8, cur, text)) return true;
        s.setStatus(v, "{s}", .{text});
        if (s.buildViewDiff(o, v.id)) |diff| o.broadcast(v.id, .{ .view_update = diff });
        return true;
    }

    pub fn showPopupForView(s: *Server, o: *Outcome, view_id: ?ViewId, anchor: ?view_.TextPoint, lines: []const []const u8) bool {
        const v = s.resolveView(view_id) orelse return false;
        const m = s.documents.get(v.document_id) orelse return false;
        const owned = s.gpa.alloc([]const u8, lines.len) catch oom();
        for (owned, lines) |*dst, l| dst.* = s.gpa.dupe(u8, l) catch oom();
        const at: view_.TextPoint = anchor orelse blk: {
            const r_ = m.doc.rope();
            var sels = m.doc.selectionsFor(&v.ctx);
            defer sels.deinit(s.gpa);
            const pt = r_.offsetToPoint(sels.primary().cursor(r_));
            break :blk .{ .line = pt.row, .column_byte = pt.column };
        };
        s.setPopup(v, .{ .anchor = at, .lines = owned });
        if (s.buildViewDiff(o, v.id)) |diff| o.broadcast(v.id, .{ .view_update = diff });
        return true;
    }

    pub fn closePopupForView(s: *Server, o: *Outcome, view_id: ?ViewId) bool {
        const v = s.resolveView(view_id) orelse return false;
        if (v.nav.popup) |old| {
            nav.NavState.freePopup(s.gpa, old);
            v.nav.popup = null;
            if (s.buildViewDiff(o, v.id)) |diff| o.broadcast(v.id, .{ .view_update = diff });
        }
        return true;
    }

    pub fn openPluginPicker(
        s: *Server,
        o: *Outcome,
        view_id: ?ViewId,
        plugin_id: []const u8,
        callback_id: u64,
        title: []const u8,
        items: []const nav.PickerEntry,
    ) bool {
        const v = s.resolveView(view_id) orelse return false;
        if (v.nav.picker) |*old| old.deinit();
        var picker = nav.Picker.init(s.gpa, title, null, items);
        picker.plugin_callback = .{
            .plugin_id = s.gpa.dupe(u8, plugin_id) catch oom(),
            .callback_id = callback_id,
        };
        v.nav.picker = picker;
        if (s.buildViewDiff(o, v.id)) |diff| o.broadcast(v.id, .{ .view_update = diff });
        return true;
    }

    pub const VirtualBufferOptions = struct {
        read_only: bool = true,
        split: bool = false,
        width_percent: u8 = 50,
        focus: bool = true,
        document_id: ?DocumentId = null,
        owner_plugin: ?[]const u8 = null,
    };

    pub const VirtualBufferResult = union(enum) {
        ok: DocumentId,
        no_view,
        invalid_document,
    };

    pub fn openVirtualBuffer(s: *Server, o: *Outcome, view_id: ?ViewId, title: []const u8, text: []const u8, read_only: bool) ?DocumentId {
        return switch (s.openVirtualBufferWith(o, view_id, title, text, .{ .read_only = read_only })) {
            .ok => |id| id,
            .no_view, .invalid_document => null,
        };
    }

    fn virtualBufferOwnedBy(m: *const ManagedDocument, plugin_id: ?[]const u8) bool {
        const expected = plugin_id orelse return m.owner_plugin == null;
        const actual = m.owner_plugin orelse return false;
        return std.mem.eql(u8, actual, expected);
    }

    pub fn openVirtualBufferWith(s: *Server, o: *Outcome, view_id: ?ViewId, title: []const u8, text: []const u8, opts: VirtualBufferOptions) VirtualBufferResult {
        if (opts.document_id) |existing_id| {
            const m = s.documents.get(existing_id) orelse return .invalid_document;
            if (m.path != null or s.isCaptureDoc(existing_id)) return .invalid_document;
            if (!virtualBufferOwnedBy(m, opts.owner_plugin)) return .invalid_document;
            // Resolve the split target view before mutating the document so a `.no_view`
            // error never leaves unbroadcast diffs or advances view revisions/sent state.
            const split_view: ?*ViewSession = if (opts.split) blk: {
                for (s.views.values()) |other| if (other.document_id == existing_id) break :blk null;
                break :blk s.resolveView(view_id) orelse return .no_view;
            } else null;
            const r_ = m.doc.rope();
            const current_text = r_.toOwnedSlice(o.arena());
            var changed = false;
            if (title.len > 0 and !std.mem.eql(u8, m.title, title)) {
                s.gpa.free(m.title);
                m.title = s.gpa.dupe(u8, title) catch oom();
                changed = true;
            }
            if (!std.mem.eql(u8, current_text, text)) {
                const end_pt = r_.maxPoint();
                var tmp_ctx = m.doc.newViewContext();
                defer tmp_ctx.deinit(s.gpa);
                defer m.doc.closeViewContext(&tmp_ctx);
                _ = m.doc.applyPointEditsUnrecordedFor(&tmp_ctx, &.{.{
                    .start = .{ .row = 0, .column = 0 },
                    .end = .{ .row = end_pt.row, .column = end_pt.column },
                    .new_text = text,
                }}) catch return .invalid_document;
                m.doc.resetDiskSnapshotToBuffer();
                changed = true;
            }
            if (changed) s.buildDiffsForDocument(o, existing_id);
            if (split_view) |v| {
                s.openSplitSurface(o, v, existing_id, if (m.title.len > 0) m.title else title, opts.width_percent, opts.focus);
            }
            return .{ .ok = existing_id };
        }

        const v = s.resolveView(view_id) orelse return .no_view;
        const doc_id: DocumentId = @fromBackingInt(s.next_doc_id);
        s.next_doc_id += 1;
        const m = s.gpa.create(ManagedDocument) catch oom();
        m.* = .{
            .id = doc_id,
            .path = null,
            .title = s.gpa.dupe(u8, title) catch oom(),
            .doc = Document.init(s.gpa, text),
            .disk_synced = false,
            .read_only = opts.read_only,
            .owner_plugin = if (opts.owner_plugin) |p| s.gpa.dupe(u8, p) catch oom() else null,
        };
        s.applySettings(m);
        s.documents.put(s.gpa, doc_id, m) catch oom();
        if (opts.split) {
            s.openSplitSurface(o, v, doc_id, title, opts.width_percent, opts.focus);
        } else {
            s.switchToDocument(o, v, doc_id);
            if (s.buildViewDiff(o, v.id)) |diff| o.broadcast(v.id, .{ .view_update = diff });
        }
        return .{ .ok = doc_id };
    }

    fn openSplitSurface(s: *Server, o: *Outcome, v: *ViewSession, doc_id: DocumentId, title: []const u8, width_percent: u8, focus: bool) void {
        const owner = s.surface_owners.get(.split) orelse {
            s.switchToDocument(o, v, doc_id);
            if (s.buildViewDiff(o, v.id)) |diff| o.broadcast(v.id, .{ .view_update = diff });
            return;
        };
        if (v.pending_split) |prev| {
            v.pending_split = null;
            if (prev.doc_id != doc_id) s.maybeCleanupOrphanedVirtualBuffer(o, prev.doc_id);
        }
        s.next_surface_token += 1;
        v.pending_split = .{ .token = s.next_surface_token, .doc_id = doc_id };
        const job = s.gpa.create(PluginJob) catch oom();
        job.* = .{ .arena_state = .init(s.gpa), .kind = undefined };
        const ja = job.arena_state.allocator();
        job.kind = .{ .surface_open = .{
            .plugin_id = ja.dupe(u8, owner) catch oom(),
            .surface = .split,
            .title = ja.dupe(u8, title) catch oom(),
            .view_id = v.id,
            .token = s.next_surface_token,
            .width_percent = width_percent,
            .document_id = doc_id,
            .focus = focus,
        } };
        o.jobs.append(o.arena(), .{ .plugin = job }) catch oom();
    }

    /// Closes a virtual buffer (`m.path == null`) owned by `plugin_id`: detaches dedicated
    /// split panes showing it, switches any other view back to its previous buffer, and
    /// removes the document.
    pub fn closeVirtualBuffer(s: *Server, o: *Outcome, doc_id: DocumentId, plugin_id: ?[]const u8) bool {
        const m = s.documents.get(doc_id) orelse return false;
        if (m.path != null or s.isCaptureDoc(doc_id)) return false;
        if (!virtualBufferOwnedBy(m, plugin_id)) return false;
        // Clear owner before detaching views so `detachView` and `jumpInView` do not also
        // emit `virtual_buffer_closed` for an explicit plugin close.
        if (m.owner_plugin) |p| {
            s.gpa.free(p);
            m.owner_plugin = null;
        }
        _ = s.closeDocumentAndViews(o, doc_id, null);
        return true;
    }

    pub fn openFileForView(s: *Server, o: *Outcome, view_id: ?ViewId, path: []const u8, line: ?u32, col: ?u32) bool {
        const v = s.resolveView(view_id) orelse return false;
        var why: []const u8 = "";
        const doc_id = s.openFile(o, path, &why) catch return false;
        if (doc_id != v.document_id) s.switchToDocument(o, v, doc_id);
        if (line) |l| {
            if (s.documents.get(doc_id)) |m| {
                const r_ = m.doc.rope();
                const clamped_row = @min(l, r_.maxPoint().row);
                const clamped_col = @min(col orelse 0, r_.lineLen(clamped_row));
                m.doc.setCursorFor(&v.ctx, r_.pointToOffset(.{ .row = clamped_row, .column = clamped_col }));
            }
        }
        if (s.buildViewDiff(o, v.id)) |diff| o.broadcast(v.id, .{ .view_update = diff });
        return true;
    }

    /// `editor.set_block`: the block's id, or null for an unknown document or block.
    pub fn setBlock(s: *Server, o: *Outcome, plugin_id: []const u8, doc_id: DocumentId, id: ?u64, spec: blocks_.Spec) ?u64 {
        const m = s.documents.get(doc_id) orelse return null;
        const block = m.blocks.set(s.gpa, m.doc.snapshot(), plugin_id, id, spec) orelse return null;
        s.blocksChanged(o, m, plugin_id);
        return block;
    }

    pub fn removeBlocks(s: *Server, o: *Outcome, plugin_id: []const u8, doc_id: DocumentId, id: ?u64) bool {
        const m = s.documents.get(doc_id) orelse return false;
        if (m.blocks.remove(s.gpa, plugin_id, id)) s.blocksChanged(o, m, plugin_id);
        return true;
    }

    pub fn getBlocks(s: *Server, arena: Allocator, plugin_id: []const u8, doc_id: DocumentId) ?[]const blocks_.Info {
        const m = s.documents.get(doc_id) orelse return null;
        const infos = m.blocks.infos(arena, m.doc.snapshot(), plugin_id);
        for (infos) |*info| info.* = .{
            .id = info.id,
            .line = info.line,
            .badge = arena.dupe(u8, info.badge) catch oom(),
            .data = arena.dupe(u8, info.data) catch oom(),
        };
        return infos;
    }

    fn blocksChanged(s: *Server, o: *Outcome, m: *ManagedDocument, plugin_id: []const u8) void {
        // Only a format keeps blocks in the file, and only its own plugin's.
        if (s.formats) |f| if (m.path) |p| if (!m.raw) if (f.formatFor(p)) |format| {
            if (std.mem.eql(u8, format.plugin_id, plugin_id)) m.blocks_dirty = true;
        };
        s.buildDiffsForDocument(o, m.id);
    }

    /// `editor.set_cursor`: moves the cursor in `view_id`, or in every view showing
    /// `doc_id` when `doc_id` is given.
    pub fn setCursorForView(s: *Server, o: *Outcome, view_id: ?ViewId, doc_id: ?DocumentId, line: u32, col: u32) bool {
        if (doc_id) |did| {
            const m = s.documents.get(did) orelse return false;
            const r_ = m.doc.rope();
            const row = @min(line, r_.maxPoint().row);
            const off = r_.pointToOffset(.{ .row = row, .column = @min(col, r_.lineLen(row)) });
            var moved = false;
            for (s.views.values()) |v| {
                if (v.document_id == did) {
                    m.doc.setCursorFor(&v.ctx, off);
                    // Place the target line at the top of the viewport so any block image
                    // attached below it (such as a rendered preview page) is visible.
                    v.scroll.top_line = row;
                    v.scroll.sub_line_row_offset = 0;
                    if (s.buildViewDiff(o, v.id)) |diff| o.broadcast(v.id, .{ .view_update = diff });
                    moved = true;
                }
                if (v.pending_split) |*sp| if (sp.doc_id == did) {
                    sp.initial_cursor = .{ .row = row, .column = @min(col, r_.lineLen(row)) };
                    moved = true;
                };
            }
            return moved;
        }
        const v = s.resolveView(view_id) orelse return false;
        const m = s.documents.get(v.document_id) orelse return false;
        const r_ = m.doc.rope();
        const row = @min(line, r_.maxPoint().row);
        m.doc.setCursorFor(&v.ctx, r_.pointToOffset(.{ .row = row, .column = @min(col, r_.lineLen(row)) }));
        if (s.buildViewDiff(o, v.id)) |diff| o.broadcast(v.id, .{ .view_update = diff });
        return true;
    }

    pub fn activeViewSnapshot(s: *Server, arena: Allocator, view_id: ?ViewId) ?ActiveViewInfo {
        const v = s.resolveView(view_id) orelse return null;
        const m = s.documents.get(v.document_id) orelse return null;
        const r_ = m.doc.rope();
        var sels = m.doc.selectionsFor(&v.ctx);
        defer sels.deinit(s.gpa);
        const pt = r_.offsetToPoint(sels.primary().cursor(r_));
        const lang_name: ?[]const u8 = if (m.path) |p|
            s.lang_registry.languageForPath(p)
        else if (m.doc.language()) |l|
            l.name()
        else
            null;
        return .{
            .view_id = v.id,
            .document_id = v.document_id,
            .path = if (m.path) |p| arena.dupe(u8, p) catch oom() else null,
            .language = if (lang_name) |ln| arena.dupe(u8, ln) catch oom() else null,
            .line = pt.row,
            .column_byte = pt.column,
            .dirty = m.isDirty(),
        };
    }

    pub fn documentText(s: *const Server, arena: Allocator, doc_id: DocumentId, start_line: ?u32, end_line: ?u32) ?[]u8 {
        const m = s.documents.get(doc_id) orelse return null;
        const r_ = m.doc.rope();
        if (start_line == null and end_line == null) return m.doc.text(arena);
        const max_row = r_.maxPoint().row;
        const lo = @min(start_line orelse 0, max_row);
        const hi = @min(@max(end_line orelse max_row, lo), max_row);
        const from = r_.pointToOffset(.{ .row = lo, .column = 0 });
        const to = if (hi < max_row) r_.pointToOffset(.{ .row = hi + 1, .column = 0 }) else r_.len();
        var out: std.ArrayList(u8) = .empty;
        var chunks = r_.chunksInRange(from, to);
        while (chunks.next()) |chunk| out.appendSlice(arena, chunk) catch oom();
        return out.toOwnedSlice(arena) catch oom();
    }
};

const Location = struct { path: []const u8, line: ?u32, col: ?u32 };

/// `parse_location_at`: the `path`, `path:line` or `path:line:col` around byte `col` of
/// `line`.
fn parseLocationAt(line: []const u8, col_in: u32) ?Location {
    const col: usize = @min(@as(usize, col_in), line.len);
    if (col < line.len and line[col] & 0xC0 == 0x80) return null;
    var start = col;
    while (start > 0) {
        const at = prevCharStart(line, start);
        if (!isPathChar(std.unicode.utf8Decode(line[at..start]) catch return null)) break;
        start = at;
    }
    var end = col;
    while (end < line.len) {
        const n = charLenAt(line, end);
        if (!isPathChar(std.unicode.utf8Decode(line[end..][0..n]) catch return null)) break;
        end += n;
    }
    const token = std.mem.trimEnd(u8, line[start..end], ".:;");
    if (token.len == 0) return null;
    var parts = std.mem.splitScalar(u8, token, ':');
    const path = parts.first();
    if (path.len == 0) return null;
    return .{
        .path = path,
        .line = if (parts.next()) |p| parseU32(p) else null,
        .col = if (parts.next()) |p| parseU32(p) else null,
    };
}

/// Rust's `str::parse::<u32>`: an optional `+`, then decimal digits only (`parseInt` would
/// also take `_` between them).
fn parseU32(s: []const u8) ?u32 {
    const digits = if (std.mem.startsWith(u8, s, "+")) s[1..] else s;
    if (digits.len == 0) return null;
    for (digits) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(u32, digits, 10) catch null;
}

test "locations under the cursor" {
    const expectLocation = struct {
        fn f(want: ?Location, line: []const u8, col: u32) !void {
            const got = parseLocationAt(line, col);
            if (want == null or got == null) return std.testing.expectEqual(want == null, got == null);
            try std.testing.expectEqualStrings(want.?.path, got.?.path);
            try std.testing.expectEqual(want.?.line, got.?.line);
            try std.testing.expectEqual(want.?.col, got.?.col);
        }
    }.f;
    try expectLocation(.{ .path = "src/lib.rs", .line = 12, .col = 5 }, "error: src/lib.rs:12:5: expected `;`", 10);
    try expectLocation(.{ .path = "a/b.py", .line = 3, .col = null }, "  --> a/b.py:3", 8);
    try expectLocation(.{ .path = "README.md", .line = null, .col = null }, "see README.md.", 6);
    try expectLocation(null, "   ", 1);
    // Not Rust numbers.
    try expectLocation(.{ .path = "a", .line = null, .col = 7 }, "a:1_0:+7", 0);
    try expectLocation(.{ .path = "a", .line = null, .col = null }, "a:-1:99999999999", 0);
    // Inside a character.
    try expectLocation(null, "é", 1);
}

fn isPathChar(c: u21) bool {
    return !chars.isWhitespace(c) and switch (c) {
        '"', '\'', '(', ')', '<', '>', '[', ']', ',', '`' => false,
        else => true,
    };
}

fn minId(ids: []const DocumentId) DocumentId {
    var min = ids[0];
    for (ids[1..]) |id| {
        if (@backingInt(id) < @backingInt(min)) min = id;
    }
    return min;
}

fn removeId(list: *std.ArrayList(DocumentId), id: DocumentId) void {
    if (std.mem.indexOfScalar(DocumentId, list.items, id)) |i| _ = list.orderedRemove(i);
}

/// `splitn(2, char::is_whitespace)`: the text before the first white space, and what follows
/// that character, if there is one.
fn splitAtWhitespace(s: []const u8) struct { []const u8, ?[]const u8 } {
    var it = std.unicode.Utf8View.initUnchecked(s).iterator();
    var at: usize = 0;
    while (it.nextCodepointSlice()) |c| {
        if (chars.isWhitespace(std.unicode.utf8Decode(c) catch unreachable)) return .{ s[0..at], s[it.i..] };
        at = it.i;
    }
    return .{ s, null };
}

fn prevCharStart(s: []const u8, end: usize) usize {
    var i = end - 1;
    while (i > 0 and s[i] & 0xC0 == 0x80) i -= 1;
    return i;
}

fn charLenAt(s: []const u8, at: usize) usize {
    return std.unicode.utf8ByteSequenceLength(s[at]) catch 1;
}

fn oom() noreturn {
    @panic("out of memory");
}
