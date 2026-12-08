//! Queries from tools and clients (`pb query`, plugins, the editor's own navigation) and the
//! results the server sends back.
//!
//! Positions are 0-based and columns count UTF-8 bytes, as everywhere in the protocol; `pb
//! query` prints them 1-based. Paths are absolute.

use serde::{Deserialize, Serialize};

/// How a symbol name matches the query string.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum NameMatch {
    Exact,
    Prefix,
    #[default]
    Fuzzy,
}

/// What a definition or reference query is about.
#[derive(Clone, Debug, Eq, PartialEq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum QueryTarget {
    /// A symbol name.
    Name(String),
    /// The symbol at a position in a file (as a language server would be asked).
    Position { path: String, line: u32, col: u32 },
}

/// Which way to follow file dependencies.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum DepsDirection {
    /// What the file imports.
    #[default]
    Imports,
    /// What imports the file.
    Importers,
}

/// One query.
#[derive(Clone, Debug, Eq, PartialEq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", tag = "kind")]
pub enum Query {
    /// Definitions whose names match `query`.
    Symbol {
        query: String,
        #[serde(default)]
        mode: NameMatch,
        /// Symbol kinds to keep (`function`, `method`, `class`, …); empty keeps all.
        #[serde(default)]
        kinds: Vec<String>,
        limit: u32,
    },
    Definition {
        target: QueryTarget,
        #[serde(default)]
        kinds: Vec<String>,
    },
    References {
        target: QueryTarget,
        limit: u32,
    },
    TypeDefinition {
        target: QueryTarget,
    },
    Implementation {
        target: QueryTarget,
    },
    /// The symbols of one file, in order.
    DocumentSymbols {
        path: String,
    },
    Grep {
        pattern: String,
        #[serde(default)]
        regex: bool,
        #[serde(default)]
        case_insensitive: bool,
        limit: u32,
    },
    Deps {
        path: String,
        #[serde(default)]
        direction: DepsDirection,
    },
    Status,
    Messages {
        /// Only messages with a sequence number above this.
        #[serde(default)]
        after_seq: Option<u64>,
        #[serde(default)]
        min_level: Option<MessageLevel>,
        limit: u32,
    },
}

/// Where a result came from, in decreasing order of trust.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash, Ord, PartialOrd, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ResultSource {
    /// A language server, asked just now.
    Lsp,
    /// A language server's earlier answer, stored in the index.
    Edge,
    /// Tree-sitter tags.
    Tags,
    /// Trigram search, verified against the text.
    Trigram,
}

/// One location a query found.
#[derive(Clone, Debug, Eq, PartialEq, Hash, Serialize, Deserialize)]
pub struct QueryHit {
    pub path: String,
    pub line: u32,
    pub col: u32,
    pub end_line: u32,
    pub end_col: u32,
    /// The line the hit is on.
    pub text: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub symbol_kind: Option<String>,
    pub source: ResultSource,
    /// A file involved changed since the result was recorded.
    pub stale: bool,
    /// Index generation the result was read at (0 without an index).
    pub generation: u64,
}

/// A file dependency.
#[derive(Clone, Debug, Eq, PartialEq, Hash, Serialize, Deserialize)]
pub struct DepRecord {
    /// The importing file.
    pub path: String,
    pub line: u32,
    /// The module as written.
    pub module: String,
    /// The files it resolves to (empty when it names nothing in the workspace).
    pub targets: Vec<String>,
    pub generation: u64,
}

/// State of the server's index, language servers and capture (`pb query status`).
#[derive(Clone, Debug, Default, Eq, PartialEq, Hash, Serialize, Deserialize)]
pub struct StatusReport {
    pub root: Option<String>,
    pub index: Option<IndexStatusReport>,
    pub lsp: Vec<LspStatusReport>,
    pub capture: Option<CaptureStatusReport>,
}

#[derive(Clone, Debug, Default, Eq, PartialEq, Hash, Serialize, Deserialize)]
pub struct IndexStatusReport {
    /// `starting`, `scanning`, `indexing`, `idle`, `failed`.
    pub state: String,
    pub done: u64,
    pub total: u64,
    pub files: u64,
    pub definitions: u64,
    pub edges: u64,
    pub generation: u64,
    pub disk_bytes: u64,
    pub last_error: Option<String>,
}

#[derive(Clone, Debug, Default, Eq, PartialEq, Hash, Serialize, Deserialize)]
pub struct LspStatusReport {
    pub language: String,
    pub command: String,
    /// `starting`, `running`, `restarting`, `failed`, `stopped`.
    pub state: String,
    pub restarts: u32,
    pub pending_requests: u32,
    pub last_error: Option<String>,
}

#[derive(Clone, Debug, Default, Eq, PartialEq, Hash, Serialize, Deserialize)]
pub struct CaptureStatusReport {
    pub records: u64,
    pub bytes: u64,
}

/// What a query returned.
#[derive(Clone, Debug, Eq, PartialEq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", tag = "kind", content = "items")]
pub enum QueryReply {
    Hits(Vec<QueryHit>),
    Deps(Vec<DepRecord>),
    Status(Box<StatusReport>),
    Messages(Vec<EditorMessage>),
}

/// Severity of an [`EditorMessage`], most severe first.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash, Ord, PartialOrd, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum MessageLevel {
    Error,
    Warning,
    Info,
    Log,
}

/// A structured message from the editor, a plugin or a language server
/// (`window/showMessage`, `window/logMessage`).
#[derive(Clone, Debug, Eq, PartialEq, Hash, Serialize, Deserialize)]
pub struct EditorMessage {
    /// Increases by one per message the server keeps.
    pub seq: u64,
    pub level: MessageLevel,
    /// `editor`, `lsp:<server>`, `plugin:<name>`, `client:<name>`.
    pub source: String,
    pub text: String,
    /// Milliseconds since the Unix epoch.
    pub timestamp_ms: u64,
    /// Language servers' `showMessage` asks to be shown; `logMessage` does not.
    #[serde(default)]
    pub show: bool,
}
