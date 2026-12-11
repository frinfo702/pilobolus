//! Questions tools ask about the workspace (`pb query`), and the answers.
//! Port of `crates/editor_protocol/src/query.rs`.

const wire = @import("serde.zig");

/// How a symbol name matches the query string.
pub const NameMatch = enum {
    exact,
    prefix,
    fuzzy,

    pub const default: NameMatch = .fuzzy;
    pub const serde: wire.Options = .{ .case = .lower };
};

/// What a definition or reference query is about.
pub const QueryTarget = union(enum) {
    /// A symbol name.
    name: []const u8,
    /// The symbol at a position in a file (as a language server would be asked).
    position: struct { path: []const u8, line: u32, col: u32 },

    pub const serde: wire.Options = .{ .case = .snake };
};

/// Which way to follow file dependencies.
pub const DepsDirection = enum {
    /// What the file imports.
    imports,
    /// What imports the file.
    importers,

    pub const default: DepsDirection = .imports;
    pub const serde: wire.Options = .{ .case = .lower };
};

pub const Query = union(enum) {
    /// Definitions whose names match `query`.
    symbol: struct {
        query: []const u8,
        mode: NameMatch = .default,
        /// Symbol kinds to keep (`function`, `method`, `class`, …); empty keeps all.
        kinds: []const []const u8 = &.{},
        limit: u32,
    },
    definition: struct {
        target: QueryTarget,
        kinds: []const []const u8 = &.{},
    },
    references: struct { target: QueryTarget, limit: u32 },
    type_definition: struct { target: QueryTarget },
    implementation: struct { target: QueryTarget },
    /// The symbols of one file, in order.
    document_symbols: struct { path: []const u8 },
    grep: struct {
        pattern: []const u8,
        regex: bool = false,
        case_insensitive: bool = false,
        limit: u32,
    },
    deps: struct {
        path: []const u8,
        direction: DepsDirection = .default,
    },
    status,
    messages: struct {
        /// Only messages with a sequence number above this.
        after_seq: ?u64 = null,
        min_level: ?MessageLevel = null,
        limit: u32,
    },

    pub const serde: wire.Options = .{ .case = .snake, .tag = "kind" };
};

/// Where a result came from, in decreasing order of trust.
pub const ResultSource = enum {
    lsp,
    edge,
    tags,
    trigram,

    pub const serde: wire.Options = .{ .case = .lower };
};

pub const QueryHit = struct {
    path: []const u8,
    line: u32,
    col: u32,
    end_line: u32,
    end_col: u32,
    text: []const u8,
    name: ?[]const u8 = null,
    symbol_kind: ?[]const u8 = null,
    source: ResultSource,
    stale: bool,
    generation: u64,

    pub const serde: wire.Options = .{ .skip_if_empty = &.{ "name", "symbol_kind" } };
};

pub const DepRecord = struct {
    path: []const u8,
    line: u32,
    module: []const u8,
    targets: []const []const u8,
    generation: u64,
};

pub const StatusReport = struct {
    root: ?[]const u8,
    index: ?IndexStatusReport,
    lsp: []const LspStatusReport,
    capture: ?CaptureStatusReport,
};

pub const IndexStatusReport = struct {
    state: []const u8,
    done: u64,
    total: u64,
    files: u64,
    definitions: u64,
    edges: u64,
    generation: u64,
    disk_bytes: u64,
    last_error: ?[]const u8,
};

pub const LspStatusReport = struct {
    language: []const u8,
    command: []const u8,
    state: []const u8,
    restarts: u32,
    pending_requests: u32,
    last_error: ?[]const u8,
};

pub const CaptureStatusReport = struct {
    records: u64,
    bytes: u64,
};

pub const QueryReply = union(enum) {
    hits: []const QueryHit,
    deps: []const DepRecord,
    status: StatusReport,
    messages: []const EditorMessage,

    pub const serde: wire.Options = .{ .case = .snake, .tag = "kind", .content = "items" };
};

pub const MessageLevel = enum {
    @"error",
    warning,
    info,
    log,

    pub const serde: wire.Options = .{ .case = .lower };
};

pub const EditorMessage = struct {
    seq: u64,
    level: MessageLevel,
    source: []const u8,
    text: []const u8,
    timestamp_ms: u64,
    show: bool = false,
};
