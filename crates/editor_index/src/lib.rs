//! Workspace index: definitions and references from `tags.scm`, file dependencies from import
//! queries, a trigram index for literal and regex search, and the edges an LSP resolved.

pub mod extract;
pub mod index;
pub mod lang;
pub mod names;
pub mod paths;
pub mod query;
pub mod scan;
pub mod segment;
pub mod store;
pub mod trigram;

pub use index::{Index, IndexHandle, IndexOptions, IndexState, IndexStatus};
pub use lang::{Span, SymbolKind};
pub use names::MatchMode;
pub use query::{Dep, DepDirection, GrepQuery, Hit, Overlay, OverlayFile, Source};
pub use store::{Edge, EdgeKind, Site};
