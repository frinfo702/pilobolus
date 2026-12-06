//! Core headless editing engine, command algebra, and dialect frontends for Galaxy Editor.
//!
//! Built directly on Zed's GPUI-free `clock`, `sum_tree`, `rope`, and `text` foundation crates.

pub mod command;
pub mod dialect;
pub mod document;
pub mod grapheme;
pub mod input;
pub mod selection;

pub use command::{
    Actor, CaseMode, Command, Direction, EditCommand, HistoryCommand, Mode, MoveBehavior,
    SelectionTransform, SyntaxNodeKind, SyntaxProvider, TextObject, TextObjectScope, WordKind,
};
pub use dialect::{Dialect, HelixDialect};
pub use document::Document;
pub use input::{KeyCode, KeyEvent, Modifiers, parse_key_notation};
pub use selection::{AnchoredSelection, SelectionRange, SelectionSet};
