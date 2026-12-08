//! Headless editor server managing CRDT documents, view scroll windows, incremental
//! `ViewDiff` emission, and Unix domain socket connections.

pub mod config;
pub mod connection;
pub mod diff;
pub mod ipc;
mod plugin;
pub mod server;
pub mod services;

pub use config::{
    Capability, CaptureSectionConfig, ConfigDialect, ConfigLoadKind, ConfigPaths, EditorConfig,
    EditorSectionConfig, ExternalSectionConfig, IndexSectionConfig, LUACATS_DEFINITIONS,
    LspSectionConfig, LspServerConfig, PluginSectionConfig, SyntaxSectionConfig,
    ThemeSectionConfig, UiSectionConfig, eval_lua_config, load_config_with_cache,
};
pub use connection::ServerConnection;
pub use diff::compute_line_ops;
pub use ipc::{UnixSocketServer, UnixSocketServerHandle, connect_unix};
pub use server::{DiskWatchTarget, HandleOutcome, WatchChange, WorkspaceServer, read_disk_text};
pub use services::{IndexSettings, Job, MessageLog, QueryContext, Services};
