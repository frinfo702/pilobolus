//! Keymap dialects: they compile key events into `Command`s without touching any buffer.
//! Port of `crates/editor_core/src/dialect/mod.rs`, with a tagged union in place of the
//! `Dialect` trait object.

const std = @import("std");
const Allocator = std.mem.Allocator;
const KeyEvent = @import("../../protocol/input.zig").KeyEvent;
const command = @import("../command.zig");

pub const HelixDialect = @import("helix.zig").HelixDialect;
pub const VimDialect = @import("vim.zig").VimDialect;

pub const Dialect = union(command.DialectKind) {
    helix: HelixDialect,
    vim: VimDialect,

    pub fn init(kind: command.DialectKind) Dialect {
        return switch (kind) {
            .helix => .{ .helix = .{} },
            .vim => .{ .vim = .{} },
        };
    }

    pub fn deinit(d: *Dialect, gpa: Allocator) void {
        switch (d.*) {
            .helix => {},
            .vim => |*v| v.deinit(gpa),
        }
    }

    /// Appends the commands `key` compiles to (none, one, or a replayed change's many).
    pub fn onKey(d: *Dialect, gpa: Allocator, key: KeyEvent, out: *std.ArrayList(command.Command)) void {
        switch (d.*) {
            inline else => |*v| v.onKey(gpa, key, out),
        }
    }

    /// The modal state the dialect tracks.
    pub fn mode(d: *const Dialect) command.Mode {
        return switch (d.*) {
            inline else => |*v| v.mode,
        };
    }

    /// Whether the dialect is mid-sequence (operator, count, register, `g`/`m`/`f`/`t`, ...),
    /// so single-key prompts such as `:` or `/` must not take the key.
    pub fn hasPendingInput(d: *const Dialect) bool {
        return switch (d.*) {
            inline else => |*v| v.hasPendingInput(),
        };
    }

    /// Drops any pending sequence and returns to normal mode.
    pub fn reset(d: *Dialect) void {
        switch (d.*) {
            inline else => |*v| v.reset(),
        }
    }
};
