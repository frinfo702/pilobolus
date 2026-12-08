//! Generic endpoint driver connecting a protocol endpoint to [`WorkspaceServer`].

use crate::server::{HandleOutcome, WorkspaceServer};
use crate::services::{Job, Services, ViewAnswer};
use anyhow::{Result, anyhow};
use editor_protocol::{
    ClientMessage, MemoryEndpoint, MessageReceiver, MessageSender, ServerMessage, ViewDiff,
};
use std::sync::Arc;

/// Drives a single client connection against a [`WorkspaceServer`].
///
/// Jobs (queries) run synchronously on the calling thread, right after the message that made
/// them, so harnesses stay deterministic.
pub struct ServerConnection<E> {
    endpoint: E,
    services: Option<Arc<Services>>,
}

impl<E> ServerConnection<E> {
    pub fn new(endpoint: E) -> Self {
        Self {
            endpoint,
            services: None,
        }
    }

    /// Answers queries with `services` (without them, queries fail).
    pub fn with_services(mut self, services: Arc<Services>) -> Self {
        self.services = Some(services);
        self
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
        let mut outcome = server.handle_client_message(msg);
        for reply in &outcome.direct_replies {
            self.endpoint.send(reply)?;
        }
        let mut jobs = std::mem::take(&mut outcome.jobs);
        while let Some(job) = jobs.pop() {
            match job {
                Job::Query { id, query, ctx } => {
                    let result = match &self.services {
                        Some(s) => s.run_query(&query, &ctx),
                        None => Err(anyhow!("no services")),
                    };
                    let msg = match result {
                        Ok(reply) => ServerMessage::QueryResult { id, reply },
                        Err(e) => ServerMessage::QueryError {
                            id,
                            message: format!("{e:#}"),
                        },
                    };
                    self.endpoint.send(&msg)?;
                }
                Job::Lsp {
                    id,
                    path,
                    method,
                    params,
                } => {
                    let result = match &self.services {
                        Some(s) => s.lsp_raw(&path, &method, params),
                        None => Err(anyhow!("no services")),
                    };
                    let msg = match result {
                        Ok(r) => ServerMessage::LspResponse {
                            id,
                            result: Some(r),
                            error: None,
                        },
                        Err(e) => ServerMessage::LspResponse {
                            id,
                            result: None,
                            error: Some(format!("{e:#}")),
                        },
                    };
                    self.endpoint.send(&msg)?;
                }
                Job::View {
                    view,
                    token,
                    request,
                    ctx,
                } => {
                    let answer = match &self.services {
                        Some(s) => s.run_view_request(&request, &ctx),
                        None => ViewAnswer::Reply(Err(anyhow!("no services"))),
                    };
                    let done = server.finish_view_query(view, token, answer);
                    for reply in &done.direct_replies {
                        self.endpoint.send(reply)?;
                    }
                    outcome.broadcasts.extend(done.broadcasts);
                    jobs.extend(done.jobs);
                }
                // Plugins run only under the socket server, which registers their commands.
                Job::Plugin { view, plugin, .. } => {
                    let error = Err("plugins run only under the socket server".to_owned());
                    let updates = server.finish_plugin_call(view, &plugin, error);
                    outcome.broadcasts.extend(updates);
                }
            }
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
