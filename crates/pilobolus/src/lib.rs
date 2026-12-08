//! Thin `pb` CLI runtime helpers and deterministic in-memory E2E verification harness.

pub mod query_cli;
pub mod shell;

use anyhow::{Context, Result};
use editor_core::LanguageId;
use editor_protocol::{
    ClientMessage, DocumentId, InputEvent, KeyEvent, MemoryEndpoint, MessageReceiver,
    MessageSender, ServerMessage, StreamEndpoint, ViewId, ViewportSize, memory_transport_pair,
    parse_key_notation,
};
use editor_server::{
    ConfigPaths, EditorConfig, ServerConnection, Services, WorkspaceServer, connect_unix,
    read_disk_text,
};
use editor_tui::{
    AnsiRenderer, ClientAction, ClientViewState, ScreenGrid, TuiClient, VirtualTerminal,
};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};

/// End-to-end deterministic test harness connecting `WorkspaceServer`, `ServerConnection`,
/// `MemoryEndpoint`, `TuiClient`, and `VirtualTerminal` without PTYs or sleeps.
pub struct E2eHarness {
    server: WorkspaceServer,
    doc_id: DocumentId,
    conn: ServerConnection<MemoryEndpoint>,
    client: TuiClient<MemoryEndpoint>,
    vt: VirtualTerminal,
    services: Option<Arc<Services>>,
    relay: Option<Relay>,
}

/// One thing a client did or received, in order: enough to replay the client alone, without
/// a server, and check it sends and draws what this one did (the Zig port does).
#[derive(Clone, Debug, serde::Serialize)]
#[serde(rename_all = "snake_case")]
pub enum TranscriptEvent {
    /// `TuiClient::start_session`.
    Start {
        client_name: String,
        document: Option<String>,
        width: u16,
        height: u16,
    },
    /// `TuiClient::on_input_event` with a key.
    Key(KeyEvent),
    /// `TuiClient::on_stdin`.
    Stdin(Vec<u8>),
    /// `TuiClient::on_input_event` with a paste.
    Paste(String),
    /// The terminal resized: `VirtualTerminal::resize`, then `TuiClient::on_resize`.
    Resize { width: u16, height: u16 },
    /// A message the client received, in the order it handled them.
    Server(ServerMessage),
    /// A message the client sent, in the order it sent them.
    Client(ClientMessage),
    /// The bytes of one frame the client rendered, in the order it rendered them.
    Frame(String),
    /// The terminal screen at this point (`ScreenGrid::framed_snapshot`).
    Screen(String),
}

/// The terminal the harness client draws to: the virtual terminal, plus each frame's bytes
/// when recording. The renderer writes a frame in one `write_all` and then flushes.
struct FrameTap<'a> {
    vt: &'a mut VirtualTerminal,
    log: Option<&'a mut Vec<TranscriptEvent>>,
    frame: Vec<u8>,
}

impl std::io::Write for FrameTap<'_> {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.vt.feed(buf);
        if self.log.is_some() {
            self.frame.extend_from_slice(buf);
        }
        Ok(buf.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        if let Some(log) = self.log.as_mut()
            && !self.frame.is_empty()
        {
            let bytes = std::mem::take(&mut self.frame);
            let frame = String::from_utf8(bytes)
                .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))?;
            log.push(TranscriptEvent::Frame(frame));
        }
        Ok(())
    }
}

/// Whether an [`E2eHarness`] records a transcript.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Recording {
    Off,
    On,
}

/// Sits between the client and the server connection and records every message crossing.
struct Relay {
    /// Connected to the client: receives what it sends.
    client_side: MemoryEndpoint,
    /// Connected to the server connection: receives what the server sends.
    server_side: MemoryEndpoint,
    log: Vec<TranscriptEvent>,
}

impl Relay {
    /// Moves every queued frame across, recording it.
    fn forward(&mut self) -> Result<()> {
        while let Some(msg) = self.client_side.try_recv::<ClientMessage>()? {
            self.server_side.send(&msg)?;
            self.log.push(TranscriptEvent::Client(msg));
        }
        while let Some(msg) = self.server_side.try_recv::<ServerMessage>()? {
            self.client_side.send(&msg)?;
            self.log.push(TranscriptEvent::Server(msg));
        }
        Ok(())
    }
}

impl E2eHarness {
    /// Creates an in-memory editor session initialized with `initial_text` and `width x height`.
    pub fn new(initial_text: &str, width: u16, height: u16) -> Result<Self> {
        let mut server = WorkspaceServer::new();
        let doc_id = server.open_scratch_document(initial_text);
        Self::attach_to_server(server, doc_id, None, width, height)
    }

    /// Like [`Self::new`], also recording a [`TranscriptEvent`] log of the client's side.
    pub fn new_recording(initial_text: &str, width: u16, height: u16) -> Result<Self> {
        let mut server = WorkspaceServer::new();
        let doc_id = server.open_scratch_document(initial_text);
        Self::attach_with(server, doc_id, None, width, height, None, Recording::On)
    }

    /// Takes the transcript recorded so far (empty unless made with [`Self::new_recording`]).
    pub fn take_transcript(&mut self) -> Vec<TranscriptEvent> {
        self.relay
            .as_mut()
            .map(|r| std::mem::take(&mut r.log))
            .unwrap_or_default()
    }

    /// Records the current screen in the transcript, if recording.
    pub fn record_screen(&mut self) {
        let screen = self.snapshot();
        self.record(TranscriptEvent::Screen(screen));
    }

    fn record(&mut self, event: TranscriptEvent) {
        if let Some(r) = self.relay.as_mut() {
            r.log.push(event);
        }
    }

    fn relay_forward(&mut self) -> Result<()> {
        match self.relay.as_mut() {
            Some(r) => r.forward(),
            None => Ok(()),
        }
    }

    /// Creates an in-memory editor session backed by an on-disk `path`.
    pub fn open_file(path: &Path, width: u16, height: u16) -> Result<Self> {
        let mut server = WorkspaceServer::new();
        let doc_id = server.open_file(path)?;
        let doc_arg = Some(path.to_string_lossy().into_owned());
        Self::attach_to_server(server, doc_id, doc_arg, width, height)
    }

    /// Opens `path` in a server for the workspace `services` covers (its index and language
    /// servers answer navigation, synchronously, as part of each step).
    pub fn open_in_workspace(
        path: &Path,
        services: Arc<Services>,
        config: EditorConfig,
        width: u16,
        height: u16,
    ) -> Result<Self> {
        let mut server = WorkspaceServer::with_config(config, None);
        server.set_message_log(Arc::clone(&services.messages));
        server.set_workspace_root(services.root().map(Path::to_path_buf));
        let doc_id = server.open_file(path)?;
        let doc_arg = Some(path.to_string_lossy().into_owned());
        Self::attach_with(
            server,
            doc_id,
            doc_arg,
            width,
            height,
            Some(services),
            Recording::Off,
        )
    }

    fn attach_to_server(
        server: WorkspaceServer,
        doc_id: DocumentId,
        document: Option<String>,
        width: u16,
        height: u16,
    ) -> Result<Self> {
        Self::attach_with(
            server,
            doc_id,
            document,
            width,
            height,
            None,
            Recording::Off,
        )
    }

    fn attach_with(
        server: WorkspaceServer,
        doc_id: DocumentId,
        document: Option<String>,
        width: u16,
        height: u16,
        services: Option<Arc<Services>>,
        recording: Recording,
    ) -> Result<Self> {
        let (client_end, server_end, relay) = if recording == Recording::On {
            let (client_end, client_side) = memory_transport_pair();
            let (server_side, server_end) = memory_transport_pair();
            let relay = Relay {
                client_side,
                server_side,
                log: Vec::new(),
            };
            (client_end, server_end, Some(relay))
        } else {
            let (client_end, server_end) = memory_transport_pair();
            (client_end, server_end, None)
        };
        let mut conn = ServerConnection::new(server_end);
        if let Some(s) = &services {
            conn = conn.with_services(Arc::clone(s));
        }
        let mut harness = Self {
            server,
            doc_id,
            conn,
            client: TuiClient::new(client_end),
            vt: VirtualTerminal::new(width, height),
            services,
            relay,
        };
        let client_name = "e2e-harness";
        harness.record(TranscriptEvent::Start {
            client_name: client_name.to_owned(),
            document: document.clone(),
            width,
            height,
        });
        harness
            .client
            .start_session(client_name, document, ViewportSize::new(width, height))?;
        harness.pump()?;
        Ok(harness)
    }

    /// Drives all pending protocol frames across `ServerConnection <-> TuiClient -> VirtualTerminal`.
    pub fn pump(&mut self) -> Result<usize> {
        let mut frames = 0usize;
        loop {
            self.relay_forward()?;
            if !self.conn.endpoint_mut().has_pending() && !self.client.endpoint_mut().has_pending()
            {
                break;
            }
            let own_view = self.client.view_id();
            for outcome in self.conn.process_pending(&mut self.server)? {
                // Answers to the view's own queries arrive as broadcasts to it.
                for (vid, msg) in outcome.broadcasts {
                    if Some(vid) == own_view {
                        self.conn.endpoint_mut().send(&msg)?;
                    }
                }
            }
            // The live server parses on a worker thread; here parsing finishes before rendering.
            for (_, update) in self.server.parse_syntax_now() {
                self.conn.endpoint_mut().send(&update)?;
            }
            self.relay_forward()?;
            let mut out = FrameTap {
                vt: &mut self.vt,
                log: self.relay.as_mut().map(|r| &mut r.log),
                frame: Vec::new(),
            };
            frames += self.client.drain_and_render(false, &mut out)?;
        }
        Ok(frames)
    }

    /// Sends parsed key notation (e.g. `"wwcgalaxy<esc>"`) one keystroke at a time and renders each step.
    pub fn press_keys(&mut self, notation: &str) -> Result<()> {
        let events = parse_key_notation(notation)?;
        for key in events {
            self.send_key(key)?;
        }
        Ok(())
    }

    /// Sends a single normalized [`KeyEvent`] through `TuiClient::on_input_event` and pumps the resulting screen diff.
    pub fn send_key(&mut self, key: KeyEvent) -> Result<()> {
        self.record(TranscriptEvent::Key(key));
        if self.client.on_input_event(InputEvent::Key(key))? == ClientAction::Quit {
            self.relay_forward()?;
            self.conn.process_pending(&mut self.server)?;
            return Ok(());
        }
        self.pump()?;
        Ok(())
    }

    /// Feeds raw terminal bytes (Kitty `CSI u`, CSI arrows, bracketed paste, UTF-8) through
    /// [`TuiClient::on_stdin`] — the exact same path `pb` runs on live stdin.
    pub fn feed_raw_terminal_input(&mut self, bytes: &[u8]) -> Result<()> {
        self.record(TranscriptEvent::Stdin(bytes.to_vec()));
        let _ = self.client.on_stdin(bytes)?;
        self.pump()?;
        Ok(())
    }

    /// Sends a pasted string as [`InputEvent::Paste`].
    pub fn send_paste(&mut self, text: impl Into<String>) -> Result<()> {
        let text = text.into();
        self.record(TranscriptEvent::Paste(text.clone()));
        let _ = self.client.on_input_event(InputEvent::Paste(text))?;
        self.pump()?;
        Ok(())
    }

    /// Resizes both the virtual terminal and the remote view.
    pub fn resize(&mut self, width: u16, height: u16) -> Result<()> {
        self.record(TranscriptEvent::Resize { width, height });
        self.vt.resize(width, height);
        self.client.on_resize(ViewportSize::new(width, height))?;
        self.pump()?;
        Ok(())
    }

    /// Simulates an external coding agent rewriting the file on disk concurrently.
    pub fn external_write(&mut self, new_disk_text: &str) -> Result<()> {
        for diff in self.server.apply_external_write(self.doc_id, new_disk_text) {
            self.conn.push_view_diff(diff)?;
        }
        self.pump()?;
        Ok(())
    }

    /// Undoes the last external-actor transaction and renders the diff.
    pub fn undo_external(&mut self) -> Result<()> {
        for diff in self.server.undo_external(self.doc_id) {
            self.conn.push_view_diff(diff)?;
        }
        self.pump()?;
        Ok(())
    }

    /// Redoes the last undone external-actor transaction and renders the diff.
    pub fn redo_external(&mut self) -> Result<()> {
        for diff in self.server.redo_external(self.doc_id) {
            self.conn.push_view_diff(diff)?;
        }
        self.pump()?;
        Ok(())
    }

    /// Saves the document to disk (if backed by a file path).
    pub fn save(&mut self) -> Result<()> {
        self.client.send_save()?;
        self.pump()?;
        Ok(())
    }

    /// Detaches the active view cleanly.
    pub fn detach(&mut self) -> Result<()> {
        self.client.send_detach()?;
        self.pump()?;
        Ok(())
    }

    pub fn has_exited(&self) -> bool {
        self.client.has_exited()
    }

    /// Runs `query` against the server's current state, as `pb query` would.
    pub fn query(&self, query: &editor_protocol::Query) -> Result<editor_protocol::QueryReply> {
        let services = self
            .services
            .as_ref()
            .context("the harness has no workspace services")?;
        services.run_query(query, &self.server.query_context())
    }

    /// Replaces the statusline indicators and renders the result.
    pub fn set_indicators(
        &mut self,
        indicators: Vec<editor_protocol::StatusIndicator>,
    ) -> Result<()> {
        for (_, msg) in self.server.set_indicators(indicators) {
            self.conn.endpoint_mut().send(&msg)?;
        }
        self.pump()?;
        Ok(())
    }

    /// Delivers a language server's diagnostics, as the LSP bridge would, and renders them.
    pub fn apply_diagnostics(&mut self, d: &editor_lsp::FileDiagnostics) -> Result<()> {
        let (updates, _) = self.server.set_diagnostics("test", d);
        for (_, msg) in updates {
            self.conn.endpoint_mut().send(&msg)?;
        }
        self.pump()?;
        Ok(())
    }

    /// Feeds a capture event, as `pb shell` or a host terminal would, and renders the result.
    pub fn capture(&mut self, ev: editor_protocol::CaptureEvent) -> Result<()> {
        let own = self.client.view_id();
        let outcome = self.server.handle_capture(ev);
        if let Some(ServerMessage::Error { message, .. }) = outcome.direct_replies.first() {
            anyhow::bail!("{message}");
        }
        for (vid, msg) in outcome.broadcasts {
            if Some(vid) == own {
                self.conn.endpoint_mut().send(&msg)?;
            }
        }
        self.pump()?;
        Ok(())
    }

    /// Applies a plugin's edits, as `ApplyEdits` would, and renders them.
    pub fn apply_plugin_edits(&mut self, edits: &[editor_protocol::FileEdits]) -> Result<()> {
        for (_, msg) in self.server.apply_plugin_edits(edits)? {
            self.conn.endpoint_mut().send(&msg)?;
        }
        self.pump()?;
        Ok(())
    }

    /// The document the view shows now (it changes when navigation opens another file).
    pub fn current_document_text(&self) -> String {
        self.server
            .view_document(self.view_id())
            .and_then(|d| self.server.document_text(d))
            .unwrap_or_default()
    }

    pub fn server(&self) -> &WorkspaceServer {
        &self.server
    }

    pub fn server_mut(&mut self) -> &mut WorkspaceServer {
        &mut self.server
    }

    pub fn status_error(&self) -> Option<&str> {
        self.client.status_error()
    }

    pub fn active_view_count(&self) -> usize {
        self.server.active_view_count()
    }

    /// Exposes the underlying [`TuiClient`] for protocol/desync tests.
    pub fn client_mut(&mut self) -> &mut TuiClient<MemoryEndpoint> {
        &mut self.client
    }

    /// Sends `msg` to the client as if the server had, through the transport (and the
    /// transcript, when recording), and renders what follows.
    pub fn send_from_server(&mut self, msg: &ServerMessage) -> Result<()> {
        self.conn.endpoint_mut().send(msg)?;
        self.pump()?;
        Ok(())
    }

    /// Pushes an arbitrary [`ServerMessage`] through `TuiClient::on_server` into [`VirtualTerminal`],
    /// bypassing the transport: it is not recorded (see [`Self::send_from_server`]).
    pub fn inject_server_message(&mut self, msg: ServerMessage) -> Result<ClientAction> {
        self.client.on_server(msg, false, &mut self.vt)
    }

    pub fn view_id(&self) -> ViewId {
        self.client
            .view_id()
            .expect("harness attached view during initialization")
    }

    pub fn buffer_text(&self) -> String {
        self.server
            .document_text(self.doc_id)
            .expect("harness document exists")
    }

    pub fn screen(&self) -> &ScreenGrid {
        self.vt.grid()
    }

    pub fn vt(&self) -> &VirtualTerminal {
        &self.vt
    }

    pub fn client_state(&self) -> &ClientViewState {
        self.client
            .view_state()
            .expect("harness view state initialized")
    }

    pub fn snapshot(&self) -> String {
        self.vt.grid().framed_snapshot()
    }

    /// Differential UI invariant: verifies that incremental `ViewDiff` + incremental `AnsiRenderer`
    /// state matches a clean full redraw from scratch cell-for-cell (including styles & cursor).
    pub fn assert_full_redraw_equivalence(&self) -> Result<()> {
        assert_view_equivalence(
            &self.server,
            self.view_id(),
            &self.client,
            self.client_state(),
            &self.vt,
        )
    }
}

fn assert_view_equivalence(
    server: &WorkspaceServer,
    view_id: ViewId,
    client: &TuiClient<MemoryEndpoint>,
    live_state: &ClientViewState,
    live_vt: &VirtualTerminal,
) -> Result<()> {
    let live_grid = live_vt.grid();
    live_grid.assert_invariants();
    assert!(
        !live_vt.in_synchronized_update(),
        "synchronized update mode (DECSET 2026) was left open after frame"
    );

    let full_diff = server.full_view_diff(view_id)?;
    let size = full_diff.viewport.size;
    let mut fresh_state = ClientViewState::empty(full_diff.view_id, full_diff.document_id, size);
    fresh_state.layout = client.layout();
    fresh_state.syntax_colors = client.syntax_colors();
    fresh_state.apply_diff(full_diff)?;

    assert_eq!(
        live_state, &fresh_state,
        "incremental ClientViewState diverged from fresh full sync"
    );

    let fresh_grid = fresh_state.render_grid(client.theme());
    let mut fresh_vt = VirtualTerminal::new(size.width, size.height);
    let mut fresh_renderer = AnsiRenderer::new();
    fresh_renderer.render_frame(&fresh_grid, true, &mut fresh_vt)?;

    assert_eq!(
        live_grid,
        fresh_vt.grid(),
        "incremental VirtualTerminal grid diverged from fresh full redraw:\nLIVE:\n{}\nFRESH:\n{}",
        live_grid.framed_snapshot(),
        fresh_vt.grid().framed_snapshot()
    );
    assert_eq!(live_vt.cursor(), fresh_vt.cursor());
    assert_eq!(live_vt.cursor_shape(), fresh_vt.cursor_shape());
    Ok(())
}

struct PaneEndpoint {
    /// The server-side view this pane owns, recorded when the server attaches it (before the
    /// client has read `ViewAttached`), like the socket server's peer registry.
    view_id: Option<ViewId>,
    conn: ServerConnection<MemoryEndpoint>,
    client: TuiClient<MemoryEndpoint>,
    vt: VirtualTerminal,
    closed: bool,
}

/// Deterministic multi-pane E2E harness connecting `N` in-memory view clients to a single
/// [`WorkspaceServer`], routing direct replies and live multi-pane broadcasts without PTYs.
pub struct MultiPaneHarness {
    server: WorkspaceServer,
    panes: Vec<PaneEndpoint>,
}

impl MultiPaneHarness {
    pub fn new() -> Self {
        Self::with_config(EditorConfig::default(), None)
    }

    pub fn with_config(config: EditorConfig, config_paths: Option<ConfigPaths>) -> Self {
        Self {
            server: WorkspaceServer::with_config(config, config_paths),
            panes: Vec::new(),
        }
    }

    pub fn open_scratch_document(&mut self, initial_text: &str) -> DocumentId {
        self.server.open_scratch_document(initial_text)
    }

    pub fn set_document_language(&mut self, doc_id: DocumentId, language: Option<LanguageId>) {
        self.server.set_document_language(doc_id, language);
    }

    pub fn add_pane(&mut self, document: Option<String>, width: u16, height: u16) -> Result<usize> {
        let (client_end, server_end) = memory_transport_pair();
        let conn = ServerConnection::new(server_end);
        let mut client = TuiClient::new(client_end);
        let vt = VirtualTerminal::new(width, height);
        client.start_session(
            &format!("pane-{}", self.panes.len() + 1),
            document,
            ViewportSize::new(width, height),
        )?;
        let idx = self.panes.len();
        self.panes.push(PaneEndpoint {
            view_id: None,
            conn,
            client,
            vt,
            closed: false,
        });
        self.pump()?;
        Ok(idx)
    }

    pub fn pump(&mut self) -> Result<()> {
        loop {
            let mut progressed = false;

            for i in 0..self.panes.len() {
                if self.panes[i].closed {
                    continue;
                }
                while self.panes[i].conn.endpoint_mut().has_pending() {
                    if let Some(outcome) = self.panes[i].conn.step_one(&mut self.server)? {
                        progressed = true;
                        if let Some(vid) = outcome.attached_view {
                            self.panes[i].view_id = Some(vid);
                        }
                        if outcome.detached_view.is_some() {
                            self.panes[i].view_id = None;
                        }
                        for (target_vid, msg) in outcome.broadcasts {
                            send_to_view(&mut self.panes, target_vid, &msg)?;
                        }
                        for msg in outcome.global_broadcasts {
                            for p in &mut self.panes {
                                if !p.closed {
                                    p.conn.endpoint_mut().send(&msg)?;
                                }
                            }
                        }
                    }
                }
            }

            // The live server parses on a worker thread; here parsing finishes before rendering.
            for (target_vid, update) in self.server.parse_syntax_now() {
                progressed = true;
                send_to_view(&mut self.panes, target_vid, &update)?;
            }

            for pane in &mut self.panes {
                if pane.closed {
                    continue;
                }
                while pane.client.endpoint_mut().has_pending() {
                    progressed = true;
                    if let Some(ClientAction::Quit) = pane.client.recv_once(false, &mut pane.vt)? {
                        pane.closed = true;
                        break;
                    }
                }
            }

            if !progressed {
                break;
            }
        }
        Ok(())
    }

    pub fn press_keys(&mut self, pane: usize, notation: &str) -> Result<()> {
        for key in parse_key_notation(notation)? {
            self.send_key(pane, key)?;
        }
        Ok(())
    }

    pub fn send_key(&mut self, pane: usize, key: KeyEvent) -> Result<()> {
        if self.panes[pane]
            .client
            .on_input_event(InputEvent::Key(key))?
            == ClientAction::Quit
        {
            self.panes[pane].closed = true;
        }
        self.pump()?;
        Ok(())
    }

    pub fn feed_raw(&mut self, pane: usize, bytes: &[u8]) -> Result<()> {
        if self.panes[pane].client.on_stdin(bytes)? == ClientAction::Quit {
            self.panes[pane].closed = true;
        }
        self.pump()?;
        Ok(())
    }

    pub fn resize(&mut self, pane: usize, width: u16, height: u16) -> Result<()> {
        self.panes[pane].vt.resize(width, height);
        self.panes[pane]
            .client
            .on_resize(ViewportSize::new(width, height))?;
        self.pump()?;
        Ok(())
    }

    pub fn save(&mut self, pane: usize) -> Result<()> {
        self.panes[pane].client.send_save()?;
        self.pump()?;
        Ok(())
    }

    pub fn external_write(&mut self, doc_id: DocumentId, new_disk_text: &str) -> Result<()> {
        for diff in self.server.apply_external_write(doc_id, new_disk_text) {
            send_to_view(
                &mut self.panes,
                diff.view_id,
                &ServerMessage::ViewUpdate(Box::new(diff)),
            )?;
        }
        self.pump()?;
        Ok(())
    }

    /// Does what the file watcher does when `path` changes: reads it and merges it into the
    /// open document bound to it. Returns whether anything was merged.
    pub fn ingest_file(&mut self, path: &Path) -> Result<bool> {
        let Some(target) = self.server.disk_watch_target(path) else {
            return Ok(false);
        };
        let Some(text) = read_disk_text(path) else {
            return Ok(false);
        };
        let diffs = self.server.ingest_disk_change(target, &text);
        let merged = !diffs.is_empty();
        for diff in diffs {
            send_to_view(
                &mut self.panes,
                diff.view_id,
                &ServerMessage::ViewUpdate(Box::new(diff)),
            )?;
        }
        self.pump()?;
        Ok(merged)
    }

    pub fn undo_external(&mut self, doc_id: DocumentId) -> Result<()> {
        for diff in self.server.undo_external(doc_id) {
            send_to_view(
                &mut self.panes,
                diff.view_id,
                &ServerMessage::ViewUpdate(Box::new(diff)),
            )?;
        }
        self.pump()?;
        Ok(())
    }

    pub fn server(&self) -> &WorkspaceServer {
        &self.server
    }

    pub fn buffer_text(&self, doc_id: DocumentId) -> String {
        self.server
            .document_text(doc_id)
            .expect("harness document exists")
    }

    pub fn pane_screen(&self, pane: usize) -> &ScreenGrid {
        self.panes[pane].vt.grid()
    }

    pub fn pane_vt(&self, pane: usize) -> &VirtualTerminal {
        &self.panes[pane].vt
    }

    pub fn pane_client_state(&self, pane: usize) -> &ClientViewState {
        self.panes[pane]
            .client
            .view_state()
            .expect("pane view state initialized")
    }

    pub fn pane_closed(&self, pane: usize) -> bool {
        self.panes[pane].closed
    }

    pub fn pane_view_id(&self, pane: usize) -> ViewId {
        self.panes[pane]
            .client
            .view_id()
            .expect("pane attached view")
    }

    pub fn assert_all_full_redraw_equivalence(&self) -> Result<()> {
        for pane in &self.panes {
            if pane.closed {
                continue;
            }
            let Some(vid) = pane.client.view_id() else {
                continue;
            };
            let Some(state) = pane.client.view_state() else {
                continue;
            };
            if state.status_error.is_some() {
                continue;
            }
            assert_view_equivalence(&self.server, vid, &pane.client, state, &pane.vt)?;
        }
        Ok(())
    }
}

fn send_to_view(panes: &mut [PaneEndpoint], view_id: ViewId, msg: &ServerMessage) -> Result<()> {
    if let Some(pane) = panes
        .iter_mut()
        .find(|p| !p.closed && p.view_id == Some(view_id))
    {
        pane.conn.endpoint_mut().send(msg)?;
    }
    Ok(())
}

impl Default for MultiPaneHarness {
    fn default() -> Self {
        Self::new()
    }
}

/// Detects the workspace root by walking `start` ancestors for `.git` or `.jj`, falling back
/// to `start` itself if none is found.
pub fn detect_workspace_root(start: &Path) -> PathBuf {
    let base = std::fs::canonicalize(start).unwrap_or_else(|_| start.to_path_buf());
    for ancestor in base.ancestors() {
        if ancestor.join(".git").exists() || ancestor.join(".jj").exists() {
            return ancestor.to_path_buf();
        }
    }
    base
}

/// Computes the deterministic per-workspace Unix domain socket path inside a private (`0700`)
/// per-user runtime directory: `$XDG_RUNTIME_DIR/pilobolus` when set, else `/tmp/pilobolus-<uid>`.
///
/// `$TMPDIR` is deliberately ignored. It names a process's scratch space, and tools rewrite
/// it: a Nix dev shell entered through direnv sets its own. Following it would give one
/// workspace a different socket, and so a second server holding the same files, depending
/// on which shell `pb` was started from. tmux ignores `$TMPDIR` for the same reason.
pub fn default_socket_path(workspace_dir: &Path) -> Result<PathBuf> {
    let xdg = std::env::var_os("XDG_RUNTIME_DIR")
        .filter(|val| !val.is_empty())
        .map(PathBuf::from);
    resolve_socket_path_with_xdg(workspace_dir, xdg.as_deref())
}

/// Resolves the workspace socket path using an explicit `xdg_runtime_dir` override (exposed for
/// deterministic tests without mutating process-wide environment variables).
pub fn resolve_socket_path_with_xdg(
    workspace_dir: &Path,
    xdg_runtime_dir: Option<&Path>,
) -> Result<PathBuf> {
    let canonical =
        std::fs::canonicalize(workspace_dir).unwrap_or_else(|_| workspace_dir.to_path_buf());
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for byte in canonical.as_os_str().as_encoded_bytes() {
        hash ^= u64::from(*byte);
        hash = hash.wrapping_mul(0x0100_0000_01b3);
    }

    let uid = rustix::process::getuid().as_raw();
    let runtime_dir = match xdg_runtime_dir {
        Some(dir) if dir.is_absolute() => dir.join("pilobolus"),
        _ => Path::new("/tmp").join(format!("pilobolus-{uid}")),
    };
    ensure_private_dir(&runtime_dir, uid)?;
    Ok(runtime_dir.join(format!("{hash:016x}.sock")))
}

fn ensure_private_dir(dir: &Path, uid: u32) -> Result<()> {
    use std::os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt};

    if !dir.exists() {
        let mut builder = std::fs::DirBuilder::new();
        builder.recursive(true).mode(0o700);
        builder
            .create(dir)
            .with_context(|| format!("failed to create private socket dir {}", dir.display()))?;
    }

    let meta = std::fs::symlink_metadata(dir)
        .with_context(|| format!("failed to stat socket dir {}", dir.display()))?;
    anyhow::ensure!(
        !meta.file_type().is_symlink() && meta.is_dir(),
        "socket runtime path {} must be a real directory",
        dir.display()
    );
    anyhow::ensure!(
        meta.uid() == uid,
        "socket runtime directory {} is owned by uid {}, expected {uid}",
        dir.display(),
        meta.uid()
    );

    if meta.permissions().mode() & 0o077 != 0 {
        std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700)).with_context(
            || {
                format!(
                    "failed to restrict permissions on socket dir {}",
                    dir.display()
                )
            },
        )?;
        let checked = std::fs::symlink_metadata(dir)?;
        anyhow::ensure!(
            checked.permissions().mode() & 0o077 == 0,
            "socket runtime directory {} remains accessible to other users",
            dir.display()
        );
    }

    Ok(())
}

/// Connects to an existing headless server on `socket_path` or spawns `pb --server` in the background,
/// returning the raw [`UnixStream`].
pub fn connect_or_spawn_unix_stream(socket_path: &Path) -> Result<UnixStream> {
    connect_or_spawn_unix_stream_with_config(socket_path, None)
}

/// Connects to an existing headless server on `socket_path` or spawns `pb --server` in the
/// background (forwarding `--config <path>` when given).
pub fn connect_or_spawn_unix_stream_with_config(
    socket_path: &Path,
    config_path: Option<&Path>,
) -> Result<UnixStream> {
    if let Ok(stream) = UnixStream::connect(socket_path) {
        return Ok(stream);
    }

    let exe = std::env::current_exe().context("failed to locate current executable")?;
    // The log is a debugging aid: if it cannot be created, run the server without one rather
    // than refuse to open the editor.
    // ponytail: each spawn truncates the log, so when two clients race to spawn, the loser
    // can wipe the winner's first lines. Open it from the server with O_APPEND if that bites.
    let log = create_server_log(&server_log_path(socket_path))
        .map_or_else(|_| Stdio::null(), Stdio::from);
    let mut cmd = Command::new(exe);
    cmd.arg("--server").arg("--socket").arg(socket_path);
    if let Some(cfg) = config_path {
        cmd.arg("--config").arg(cfg);
    }
    let mut child = cmd
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(log)
        .spawn()
        .context("failed to spawn background pilobolus server")?;

    let deadline = Instant::now() + Duration::from_secs(2);
    while Instant::now() < deadline {
        if let Ok(stream) = UnixStream::connect(socket_path) {
            return Ok(stream);
        }
        if let Ok(Some(status)) = child.try_wait() {
            // Another client may have raced to start the server; try connecting once more.
            if let Ok(stream) = UnixStream::connect(socket_path) {
                return Ok(stream);
            }
            anyhow::bail!("background pilobolus server exited early with status {status}");
        }
        thread::sleep(Duration::from_millis(2));
    }

    anyhow::bail!(
        "timed out waiting for pilobolus server socket at {}",
        socket_path.display()
    )
}

/// Where a server spawned by [`connect_or_spawn_unix_stream`] writes its stderr log: next to
/// its socket.
pub fn server_log_path(socket_path: &Path) -> PathBuf {
    socket_path.with_extension("log")
}

/// Creates an empty server log readable by the user alone, since at the default level it
/// records every key typed. The old file is removed rather than truncated, and `create_new`
/// refuses to follow a symlink left in its place, so a `--socket` path in a shared directory
/// such as /tmp cannot be used to read the log or to make it overwrite another file.
fn create_server_log(path: &Path) -> std::io::Result<std::fs::File> {
    use std::os::unix::fs::OpenOptionsExt;

    match std::fs::remove_file(path) {
        Err(err) if err.kind() != std::io::ErrorKind::NotFound => return Err(err),
        _ => {}
    }
    std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(path)
}

/// Connects to an existing headless server on `socket_path` or spawns `pb --server` in the background.
pub fn connect_or_spawn_server(
    socket_path: &Path,
) -> Result<StreamEndpoint<UnixStream, UnixStream>> {
    let stream = connect_or_spawn_unix_stream(socket_path)?;
    let writer = stream
        .try_clone()
        .context("failed to clone UnixStream for writer")?;
    Ok(StreamEndpoint::new(stream, writer))
}

/// Sends a clean shutdown request to a server listening on `socket_path`.
pub fn shutdown_socket_server(socket_path: &Path) -> Result<()> {
    let mut ep = connect_unix(socket_path)?;
    ep.send(&ClientMessage::Shutdown)?;
    let _: Option<ServerMessage> = ep.recv()?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn server_log_is_private_and_replaces_what_was_there() {
        let dir = tempfile::TempDir::new().unwrap();
        let log = dir.path().join("server.log");

        // A stale world-readable log from an earlier server.
        std::fs::write(&log, "old keys").unwrap();
        std::fs::set_permissions(&log, std::fs::Permissions::from_mode(0o644)).unwrap();
        create_server_log(&log).unwrap();
        assert_eq!(std::fs::read_to_string(&log).unwrap(), "");
        let mode = std::fs::metadata(&log).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o600);

        // A symlink in the log's place is removed, not followed into its target.
        let target = dir.path().join("target.txt");
        std::fs::write(&target, "keep me").unwrap();
        std::fs::remove_file(&log).unwrap();
        std::os::unix::fs::symlink(&target, &log).unwrap();
        create_server_log(&log).unwrap();
        assert_eq!(std::fs::read_to_string(&target).unwrap(), "keep me");
        assert!(
            !std::fs::symlink_metadata(&log)
                .unwrap()
                .file_type()
                .is_symlink()
        );
    }
}
