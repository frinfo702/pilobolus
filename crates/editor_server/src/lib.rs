//! Headless editor server managing CRDT documents, view scroll windows, incremental
//! `ViewDiff` emission, and Unix domain socket connections.

pub mod connection;
pub mod diff;
pub mod ipc;
pub mod server;

pub use connection::ServerConnection;
pub use diff::compute_line_ops;
pub use ipc::{UnixSocketServer, UnixSocketServerHandle, connect_unix};
pub use server::{HandleOutcome, WorkspaceServer};
