//! Keymap dialect frontends that compile [`crate::input::KeyEvent`] streams into
//! [`crate::command::Command`] sequences without touching buffer state.

pub mod helix;

use crate::command::{Command, Mode};
use crate::input::KeyEvent;
use smallvec::SmallVec;

pub use helix::HelixDialect;

/// A stateful keystroke-to-command compiler for an editing dialect (Helix, Vim, etc.).
pub trait Dialect: Send + Sync {
    /// Processes a normalized key event and emits zero or more core commands.
    fn on_key(&mut self, key: KeyEvent) -> SmallVec<[Command; 4]>;

    /// Current modal state tracked by the dialect.
    fn mode(&self) -> Mode;

    /// Returns `true` when the dialect is mid-sequence (pending operator, count, register,
    /// `g`/`m`/`f`/`t`, etc.) so single-key prompts like `:` or `/` must not hijack the key.
    fn has_pending_input(&self) -> bool;

    /// Resets any pending multi-key or count/register state back to idle.
    fn reset(&mut self);
}
