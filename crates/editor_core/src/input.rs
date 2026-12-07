//! Normalized keyboard input events and notation parser.
//!
//! Re-exported from [`editor_protocol`] so dialects, headless core, and terminal clients
//! share one canonical input representation.

pub use editor_protocol::input::{KeyCode, KeyEvent, Modifiers, parse_key_notation};
