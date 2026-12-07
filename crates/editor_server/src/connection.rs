//! Generic endpoint driver connecting a protocol endpoint to [`WorkspaceServer`].

use crate::server::{HandleOutcome, WorkspaceServer};
use anyhow::Result;
use editor_protocol::{
    ClientMessage, MemoryEndpoint, MessageReceiver, MessageSender, ServerMessage, ViewDiff,
};

/// Drives a single client connection against a [`WorkspaceServer`].
pub struct ServerConnection<E> {
    endpoint: E,
}

impl<E> ServerConnection<E> {
    pub fn new(endpoint: E) -> Self {
        Self { endpoint }
    }

    pub fn endpoint_mut(&mut self) -> &mut E {
        &mut self.endpoint
    }
}

impl<E> ServerConnection<E>
where
    E: MessageSender<ServerMessage> + MessageReceiver<ClientMessage>,
{
    /// Receives and handles one message if available, returning `Ok(None)` on EOF.
    pub fn step_one(&mut self, server: &mut WorkspaceServer) -> Result<Option<HandleOutcome>> {
        let Some(msg) = self.endpoint.recv()? else {
            return Ok(None);
        };
        let outcome = server.handle_client_message(msg);
        for reply in &outcome.direct_replies {
            self.endpoint.send(reply)?;
        }
        Ok(Some(outcome))
    }

    /// Sends an out-of-band [`ViewDiff`] (e.g. triggered by an external file rewrite).
    pub fn push_view_diff(&mut self, diff: ViewDiff) -> Result<()> {
        self.endpoint
            .send(&ServerMessage::ViewUpdate(Box::new(diff)))
    }
}

impl ServerConnection<MemoryEndpoint> {
    /// Drains all currently queued messages from the in-memory transport without blocking.
    pub fn process_pending(&mut self, server: &mut WorkspaceServer) -> Result<Vec<HandleOutcome>> {
        let mut outcomes = Vec::new();
        while self.endpoint.has_pending() {
            if let Some(outcome) = self.step_one(server)? {
                outcomes.push(outcome);
            }
        }
        Ok(outcomes)
    }
}
