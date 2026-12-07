//! Workspace index: definitions and references from `tags.scm`, file dependencies from import
//! queries, a trigram index for literal and regex search, and the edges an LSP resolved.

pub mod extract;
pub mod lang;
pub mod names;
pub mod paths;
pub mod scan;
pub mod segment;
pub mod store;
pub mod trigram;
