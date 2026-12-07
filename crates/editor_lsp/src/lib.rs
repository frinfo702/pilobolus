//! Language server client for Pilobolus.
//!
//! The editor core is a client of language servers, nothing more: it keeps them in sync with
//! open documents, asks for locations, symbols and hover, and shows diagnostics. Edits that
//! servers propose (completion, rename, code actions, formatting) are left to plugins, which
//! reach servers through [`LspManager::raw_request`].

mod manager;
pub mod wire;

pub use manager::{
    Diagnostic, DocKey, DocSync, FileDiagnostics, LanguageOf, Location, LspConfig, LspEvents,
    LspManager, Params, ServerSpec, Symbol, hover_lines,
};
pub use wire::Encoding;
