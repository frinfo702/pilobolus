//! Streams a client can subscribe to, command capture records, and the hooks plugins build
//! language features on (raw language-server requests, workspace edits).
//!
//! The core does not implement completion, rename, code actions, formatting or diagnostics
//! export itself: a plugin (an outside tool now, a Lua plugin from Phase 5) sends
//! [`crate::ClientMessage::LspRequest`] for the request it needs, applies the answer with
//! [`crate::ClientMessage::ApplyEdits`], and follows [`Topic::Diagnostics`] to export
//! diagnostics.

use crate::query::EditorMessage;
use serde::{Deserialize, Serialize};

/// Event streams a client can subscribe to.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash, Ord, PartialOrd, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Topic {
    /// [`Event::Message`] for every message the server records.
    Messages,
    /// [`Event::Diagnostics`] whenever a file's diagnostics change.
    Diagnostics,
    /// [`Event::Capture`] for each finished command record.
    Capture,
}

/// Diagnostic severity, most severe first (LSP's numbering).
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash, Ord, PartialOrd, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Severity {
    Error,
    Warning,
    Info,
    Hint,
}

/// One diagnostic. Positions are 0-based, columns in UTF-8 bytes of the document the server
/// holds.
#[derive(Clone, Debug, Eq, PartialEq, Hash, Serialize, Deserialize)]
pub struct DiagnosticItem {
    pub line: u32,
    pub col: u32,
    pub end_line: u32,
    pub end_col: u32,
    pub severity: Severity,
    pub message: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub code: Option<String>,
    /// The language server that reported it.
    pub source: String,
}

/// A finished shell command, as captured from OSC 133 marks or reported by a host terminal.
#[derive(Clone, Debug, Default, Eq, PartialEq, Hash, Serialize, Deserialize)]
pub struct CaptureRecord {
    pub id: u64,
    pub command: String,
    /// Output with escape sequences removed and carriage-return overwrites resolved.
    pub output: String,
    pub exit_code: Option<i32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    pub started_ms: u64,
    pub finished_ms: u64,
}

/// Pushed to subscribed clients.
#[derive(Clone, Debug, Eq, PartialEq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", tag = "kind")]
pub enum Event {
    Message(EditorMessage),
    Diagnostics {
        path: String,
        items: Vec<DiagnosticItem>,
    },
    Capture(CaptureRecord),
}

/// Part of a command capture sent by a producer (`pb shell`, `pb run`, a host terminal).
/// Output streams in as it arrives; `Start` opens a record, `End` closes it.
#[derive(Clone, Debug, Eq, PartialEq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", tag = "kind")]
pub enum CaptureEvent {
    Start {
        /// Unique across producers: records are found by id (`pb shell` uses `pid << 32 | n`).
        id: u64,
        command: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cwd: Option<String>,
    },
    /// Cleaned text (no escapes, `\r` overwrites resolved) to append to the record.
    Output {
        id: u64,
        text: String,
    },
    End {
        id: u64,
        exit_code: Option<i32>,
    },
}

/// A text replacement in a file. Positions are 0-based, columns in UTF-8 bytes.
#[derive(Clone, Debug, Eq, PartialEq, Hash, Serialize, Deserialize)]
pub struct TextEdit {
    pub line: u32,
    pub col: u32,
    pub end_line: u32,
    pub end_col: u32,
    pub text: String,
}

/// Edits to one file, applied together. Ranges refer to the text before any of them.
#[derive(Clone, Debug, Eq, PartialEq, Hash, Serialize, Deserialize)]
pub struct FileEdits {
    pub path: String,
    pub edits: Vec<TextEdit>,
}
