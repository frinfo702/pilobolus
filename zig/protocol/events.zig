//! Events pushed to subscribed clients, command capture, and edits from outside tools.
//! Port of `crates/editor_protocol/src/events.rs`.

const wire = @import("serde.zig");
const EditorMessage = @import("query.zig").EditorMessage;

pub const Topic = enum {
    messages,
    diagnostics,
    capture,

    pub const serde: wire.Options = .{ .case = .lower };
};

pub const Severity = enum {
    @"error",
    warning,
    info,
    hint,

    pub const serde: wire.Options = .{ .case = .lower };
};

pub const DiagnosticItem = struct {
    line: u32,
    col: u32,
    end_line: u32,
    end_col: u32,
    severity: Severity,
    message: []const u8,
    code: ?[]const u8 = null,
    source: []const u8,

    pub const serde: wire.Options = .{ .skip_if_empty = &.{"code"} };
};

pub const CaptureRecord = struct {
    id: u64,
    command: []const u8,
    /// Output with escape sequences removed and carriage-return overwrites resolved.
    output: []const u8,
    exit_code: ?i32,
    cwd: ?[]const u8 = null,
    started_ms: u64,
    finished_ms: u64,

    pub const serde: wire.Options = .{ .skip_if_empty = &.{"cwd"} };
};

pub const Event = union(enum) {
    message: EditorMessage,
    diagnostics: struct {
        path: []const u8,
        items: []const DiagnosticItem,
    },
    capture: CaptureRecord,

    pub const serde: wire.Options = .{ .case = .snake, .tag = "kind" };
};

/// Part of a command capture sent by a producer (`pb shell`, `pb run`, a host terminal).
pub const CaptureEvent = union(enum) {
    start: struct {
        /// Unique across producers (`pb shell` uses `pid << 32 | n`).
        id: u64,
        command: []const u8,
        cwd: ?[]const u8 = null,

        pub const serde: wire.Options = .{ .skip_if_empty = &.{"cwd"} };
    },
    /// Cleaned text (no escapes, `\r` overwrites resolved) to append to the record.
    output: struct {
        id: u64,
        text: []const u8,
    },
    end: struct {
        id: u64,
        exit_code: ?i32,
    },

    pub const serde: wire.Options = .{ .case = .snake, .tag = "kind" };
};

pub const TextEdit = struct {
    line: u32,
    col: u32,
    end_line: u32,
    end_col: u32,
    text: []const u8,
};

pub const FileEdits = struct {
    path: []const u8,
    edits: []const TextEdit,
};
