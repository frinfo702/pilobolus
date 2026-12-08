//! Core headless editing engine, command algebra, and dialect frontends for Pilobolus.
//!
//! Built directly on Zed's GPUI-free `clock`, `sum_tree`, `rope`, and `text` foundation crates.

pub mod command;
pub mod dialect;
pub mod document;
pub mod grapheme;
pub mod input;
pub mod selection;
pub mod syntax;

pub use command::{
    Actor, CaseMode, Command, DialectKind, Direction, EditCommand, HistoryCommand, Mode,
    MoveBehavior, NavCommand, SelectionTransform, SyntaxNodeKind, SyntaxProvider, TextObject,
    TextObjectScope, VimMotionOp, VimWordTarget, WordKind,
};
pub use dialect::{Dialect, HelixDialect, VimDialect, create_dialect};
pub use document::{Document, RegisterBank, RegisterValue, ViewContext};
pub use input::{KeyCode, KeyEvent, Modifiers, parse_key_notation};
pub use selection::{AnchoredSelection, SelectionRange, SelectionSet};
pub use syntax::{
    DocumentSyntax, LanguageId, MAX_SYNTAX_BYTES, ParseJob, ParsedTree, SyntaxOptions,
};
