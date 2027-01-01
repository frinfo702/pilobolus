//! Keymap dialects: they compile key events into `Command`s without touching any buffer.
//! Port of `crates/editor_core/src/dialect/mod.rs`, with a tagged union in place of the
//! `Dialect` trait object.

const std = @import("std");
const Allocator = std.mem.Allocator;
const KeyEvent = @import("../../protocol/input.zig").KeyEvent;
const InputEvent = @import("../../protocol/input.zig").InputEvent;
const command = @import("../command.zig");

pub const HelixDialect = @import("helix.zig").HelixDialect;
pub const VimDialect = @import("vim.zig").VimDialect;
pub const KakouneDialect = @import("kakoune.zig").KakouneDialect;
pub const EmacsDialect = @import("emacs.zig").EmacsDialect;
const common = @import("common.zig");
pub const Menu = common.Menu;
pub const MenuEntry = common.MenuEntry;

pub const Dialect = union(command.DialectKind) {
    helix: HelixDialect,
    vim: VimDialect,
    kakoune: KakouneDialect,
    emacs: EmacsDialect,

    pub fn init(kind: command.DialectKind) Dialect {
        return switch (kind) {
            inline else => |k| @unionInit(Dialect, @tagName(k), .{}),
        };
    }

    pub fn deinit(d: *Dialect, gpa: Allocator) void {
        switch (d.*) {
            .helix, .kakoune, .emacs => {},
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

    /// Whether the dialect is where it starts: in normal mode, or in Emacs, which has no
    /// other place to be.
    pub fn atRest(d: *const Dialect) bool {
        return d.* == .emacs or d.mode() == .normal;
    }

    /// Before a paste or a mouse event reaches the text, or the server does something for a
    /// key it kept from the dialect (`event` null): appends what has to run first.
    /// Only Emacs keeps state between keys that such an event ends.
    pub fn interrupt(d: *Dialect, gpa: Allocator, event: ?InputEvent, out: *std.ArrayList(command.Command)) void {
        if (d.* == .emacs) d.emacs.interrupt(gpa, event, out);
    }

    /// Whether the dialect is mid-sequence (operator, count, register, `g`/`m`/`f`/`t`, ...),
    /// so single-key prompts such as `:` or `/` must not take the key.
    pub fn hasPendingInput(d: *const Dialect) bool {
        return switch (d.*) {
            inline else => |*v| v.hasPendingInput(),
        };
    }

    /// The menu waiting for its key (after space), for the key hints.
    pub fn menu(d: *const Dialect) ?Menu {
        return switch (d.*) {
            inline else => |*v| v.menu(),
        };
    }

    /// The menu waiting after `keys` were replayed into the dialect from its current mode,
    /// for a keymap prefix the next key may abandon.
    pub fn menuAfterKeys(d: *const Dialect, gpa: Allocator, keys: []const KeyEvent) ?Menu {
        var probe: Dialect = switch (d.*) {
            .helix => |h| .{ .helix = .{ .mode = h.mode } },
            .vim => |v| .{ .vim = .{ .mode = v.mode, .visual_line = v.visual_line } },
            .kakoune => |k| .{ .kakoune = .{ .mode = k.mode } },
            .emacs => return null,
        };
        defer probe.deinit(gpa);
        var out: std.ArrayList(command.Command) = .empty;
        defer out.deinit(gpa);
        for (keys) |key| {
            // The server opens a prompt for these keys before the dialect sees them.
            if (probe.mode() == .normal and !probe.hasPendingInput()) {
                if (common.plainChar(key)) |ch| if (ch == ':' or ch == '/') return null;
            }
            out.clearRetainingCapacity();
            probe.onKey(gpa, key, &out);
            // Navigation and prompts take the keys after them away from the dialect.
            for (out.items) |cmd| switch (cmd) {
                .navigate, .prompt => return null,
                else => {},
            };
        }
        return probe.menu();
    }

    /// Drops any pending sequence and returns to normal mode (Emacs: drops the mark).
    pub fn reset(d: *Dialect) void {
        switch (d.*) {
            inline else => |*v| v.reset(),
        }
    }
};
