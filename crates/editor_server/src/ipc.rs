//! Unix domain socket listener hosting a [`WorkspaceServer`].

use crate::config::MAX_WATCH_BATCH_DELAY_MS;
use crate::server::{
    DiskWatchTarget, HandleOutcome, WatchChange, WorkspaceServer, canonicalize_or_normalize,
    read_disk_text,
};
use crate::services::{IndexSettings, Job, MessageLog, Services};
use anyhow::{Context, Result};
use editor_core::ParseJob;
use editor_protocol::MessageLevel;
use editor_protocol::{
    ClientMessage, DocumentId, Event, ServerMessage, StreamEndpoint, Topic, ViewId, read_frame,
    write_frame,
};
use notify::Watcher as _;
use rustc_hash::{FxHashMap, FxHashSet};
use std::io::BufWriter;
use std::net::Shutdown;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, Weak, mpsc};
use std::thread;
use std::time::{Duration, Instant};

/// Numbers connections for the log, so lines from two clients can be told apart.
static NEXT_CONNECTION: AtomicU64 = AtomicU64::new(1);

#[derive(Default)]
struct PeerRegistry {
    by_conn: FxHashMap<u64, mpsc::Sender<ServerMessage>>,
    by_view: FxHashMap<ViewId, mpsc::Sender<ServerMessage>>,
    topics: FxHashMap<u64, Vec<Topic>>,
}

fn event_topic(event: &Event) -> Topic {
    match event {
        Event::Message(_) => Topic::Messages,
        Event::Diagnostics { .. } => Topic::Diagnostics,
        Event::Capture(_) => Topic::Capture,
    }
}

/// Language server events, delivered into the server and to subscribers.
struct LspBridge {
    server: Arc<Mutex<WorkspaceServer>>,
    peers: Arc<Mutex<PeerRegistry>>,
    messages: Arc<MessageLog>,
}

impl editor_lsp::LspEvents for LspBridge {
    fn diagnostics(&self, language: &str, d: editor_lsp::FileDiagnostics) {
        let event = {
            let Ok(mut srv) = self.server.lock() else {
                return;
            };
            let (updates, event) = srv.set_diagnostics(language, &d);
            deliver(&self.peers, &updates, &[]);
            event
        };
        deliver_event(&self.peers, event);
    }

    fn message(&self, level: MessageLevel, source: &str, text: &str, show: bool) {
        self.messages.post(level, source, text, show);
    }
}

/// Sends `event` to every connection subscribed to its topic.
fn deliver_event(peers: &Mutex<PeerRegistry>, event: Event) {
    let topic = event_topic(&event);
    let Ok(reg) = peers.lock() else {
        return;
    };
    let msg = ServerMessage::Event(Box::new(event));
    for (conn, topics) in &reg.topics {
        if topics.contains(&topic)
            && let Some(sender) = reg.by_conn.get(conn)
        {
            let _ = sender.send(msg.clone());
        }
    }
}

/// The loaded WebAssembly plugins and the runtime they run on.
pub(crate) struct Plugins {
    runtime: editor_plugin::Runtime,
    /// Filled in as plugins finish loading.
    by_name: Mutex<FxHashMap<String, editor_plugin::Plugin>>,
    /// The plugins that asked for buffer events. Locked under the server lock, so events
    /// reach each plugin in the order the server saw them.
    listeners: Mutex<Vec<(String, editor_plugin::EventQueue)>>,
}

impl Plugins {
    /// Queues `events` for the plugins that asked for them.
    pub(crate) fn dispatch(&self, events: &[editor_plugin::BufferEvent]) {
        if events.is_empty() {
            return;
        }
        let Ok(listeners) = self.listeners.lock() else {
            return;
        };
        for (name, queue) in listeners.iter() {
            let dropped = events.iter().filter(|e| !queue.send(e)).count();
            if dropped > 0 {
                log::warn!("plugin {name} is behind on buffer events; dropped {dropped}");
            }
        }
    }
}

/// The editor as plugins see it: each host call takes the server lock just long enough to read
/// or edit a buffer.
struct PluginBridge {
    server: Arc<Mutex<WorkspaceServer>>,
    peers: Arc<Mutex<PeerRegistry>>,
    /// Weak: the services own the plugin runtime, which owns this bridge.
    services: Weak<Services>,
    syntax_jobs: mpsc::Sender<SyntaxJob>,
    messages: Arc<MessageLog>,
}

impl editor_plugin::Host for PluginBridge {
    fn info(&self, buffer: u64) -> Result<editor_plugin::BufferInfo, String> {
        let mut srv = self.server.lock().map_err(|_| "the server stopped")?;
        srv.plugin_buffer_info(buffer)
    }

    fn lines(&self, buffer: u64, start: u32, end: u32) -> Result<Vec<String>, String> {
        let srv = self.server.lock().map_err(|_| "the server stopped")?;
        srv.plugin_buffer_lines(buffer, start, end)
    }

    fn apply(
        &self,
        buffer: u64,
        version: u64,
        edits: Vec<editor_plugin::TextEdit>,
    ) -> Result<u64, editor_plugin::EditError> {
        let mut srv = self
            .server
            .lock()
            .map_err(|_| editor_plugin::EditError::Unavailable("the server stopped".to_owned()))?;
        let (version, updates) = srv.apply_plugin_buffer_edits(buffer, version, &edits)?;
        deliver(&self.peers, &updates, &[]);
        if let Some(services) = self.services.upgrade() {
            services.sync_documents(&mut srv);
        }
        if queue_syntax_jobs(&mut srv, &self.syntax_jobs) > 0 {
            log::error!("syntax worker has exited; a plugin edit's reparse was skipped");
        }
        Ok(version)
    }

    fn select(
        &self,
        view: u64,
        buffer: u64,
        version: u64,
        selections: Vec<editor_plugin::Selection>,
        primary: u32,
    ) -> Result<(), editor_plugin::EditError> {
        let mut srv = self
            .server
            .lock()
            .map_err(|_| editor_plugin::EditError::Unavailable("the server stopped".to_owned()))?;
        let updates = srv.plugin_select(view, buffer, version, &selections, primary)?;
        deliver(&self.peers, &updates, &[]);
        Ok(())
    }

    fn query(&self, request: &str) -> Result<String, String> {
        let query: editor_protocol::Query =
            serde_json::from_str(request).map_err(|e| format!("not a query: {e}"))?;
        let services = self.services.upgrade().ok_or("the server stopped")?;
        // The context is cheap rope clones; the query itself runs off the lock.
        let ctx = self
            .server
            .lock()
            .map_err(|_| "the server stopped")?
            .query_context();
        let reply = services
            .run_query(&query, &ctx)
            .map_err(|e| format!("{e:#}"))?;
        serde_json::to_string(&reply).map_err(|e| e.to_string())
    }

    fn lsp(&self, path: &str, method: &str, params: &str) -> Result<String, String> {
        // The editor runs the servers' lifecycle and document sync; a plugin restarting one or
        // telling it about documents would break it for everyone.
        let sync = [
            "textDocument/did",
            "workspace/did",
            "notebookDocument/did",
            "$/",
        ];
        if matches!(method, "initialize" | "initialized" | "shutdown" | "exit")
            || sync.iter().any(|p| method.starts_with(p))
        {
            return Err(format!("plugins may not send {method}"));
        }
        let params =
            serde_json::from_str(params).map_err(|e| format!("params are not JSON: {e}"))?;
        let services = self.services.upgrade().ok_or("the server stopped")?;
        let path = match services.root() {
            Some(root) => root.join(path),
            None => PathBuf::from(path),
        };
        let result = services
            .lsp_raw(&path, method, params)
            .map_err(|e| format!("{e:#}"))?;
        Ok(result.to_string())
    }

    fn message(&self, plugin: &str, level: editor_plugin::Level, text: &str) {
        let level = match level {
            editor_plugin::Level::Info => MessageLevel::Info,
            editor_plugin::Level::Warning => MessageLevel::Warning,
            editor_plugin::Level::Error => MessageLevel::Error,
        };
        let show = level != MessageLevel::Info;
        self.messages
            .post(level, &format!("plugin:{plugin}"), text, show);
    }
}

/// Records that plugin `name` did not load: the whole reason in the message history, its first
/// line as what the plugin's commands answer.
fn plugin_failed(server: &Mutex<WorkspaceServer>, messages: &MessageLog, name: &str, reason: &str) {
    let first = reason.lines().next().unwrap_or(reason);
    if let Ok(mut srv) = server.lock() {
        srv.set_plugin_unavailable(name, Some(format!("was not loaded: {first}")));
    }
    // After the lock: posting logs and feeds subscribers.
    messages.post(
        MessageLevel::Warning,
        &format!("plugin:{name}"),
        &format!("not loaded: {reason}"),
        true,
    );
}

/// Loads one plugin and registers its commands, or records why it is not there.
// ponytail: every start compiles each component again; Wasmtime's compilation cache if that
// gets slow.
fn load_plugin(
    server: &Mutex<WorkspaceServer>,
    services: &Services,
    dir: &Path,
    name: &str,
    allow: &[editor_plugin::Permission],
) {
    let Some(plugins) = services.plugins.get() else {
        return;
    };
    // Not under the server lock: loading runs the plugin, which may post a message. A panic
    // in Wasmtime fails this plugin, not the ones after it.
    let loaded = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        plugins.runtime.load(&dir.join(name), allow)
    }))
    .unwrap_or_else(|_| Err(anyhow::anyhow!("loading it panicked")));
    let plugin = match loaded {
        Ok(p) => p,
        Err(e) => return plugin_failed(server, &services.messages, name, &format!("{e:#}")),
    };
    // Runnable before its commands are registered, so no call finds it missing.
    if let Ok(mut by_name) = plugins.by_name.lock() {
        by_name.insert(name.to_owned(), plugin.clone());
    }
    let Ok(mut srv) = server.lock() else { return };
    if let Some(queue) = plugins.runtime.event_queue(&plugin) {
        // Under the server lock: the others get what happened so far, then the newcomer
        // learns what is open, then it listens like the others.
        let (pending, now) = srv.subscribe_plugin_events();
        plugins.dispatch(&pending);
        for event in &now {
            queue.send(event);
        }
        if let Ok(mut listeners) = plugins.listeners.lock() {
            listeners.push((name.to_owned(), queue));
        }
    }
    for command in plugin.commands() {
        if let Err(e) = srv.register_plugin_command(name, command) {
            log::warn!("plugin {name}: {e}");
        }
    }
    srv.set_plugin_unavailable(name, None);
    drop(srv);
    log::info!(
        "plugin {name} loaded: commands [{}], granted [{}]",
        plugin.commands().join(", "),
        plugin
            .granted()
            .iter()
            .map(|p| p.name())
            .collect::<Vec<_>>()
            .join(", ")
    );
}

/// Runs a plugin command on the plugin runtime and shows its result in the view that ran it.
fn run_plugin_command(
    services: &Services,
    server: Arc<Mutex<WorkspaceServer>>,
    peers: Arc<Mutex<PeerRegistry>>,
    (view, plugin, command, ctx): (ViewId, String, String, editor_plugin::CommandContext),
) {
    let finish = move |plugin: &str, result| {
        let Ok(mut srv) = server.lock() else { return };
        let updates = srv.finish_plugin_call(view, plugin, result);
        deliver(&peers, &updates, &[]);
    };
    let Some((runtime, loaded)) = services
        .plugins
        .get()
        .and_then(|p| Some((&p.runtime, p.by_name.lock().ok()?.get(&plugin)?.clone())))
    else {
        finish(&plugin, Err("the plugin is not running".to_owned()));
        return;
    };
    runtime.spawn(async move {
        let started = Instant::now();
        let result = loaded.run(&command, ctx).await;
        log::debug!(
            "plugin {plugin} ran {command} ({:?}): {result:?}",
            started.elapsed()
        );
        finish(&plugin, result);
    });
}

/// Runs a job from a message off the server lock, on its own thread: a query that waits on a
/// language server must not hold up the next keystroke, nor other queries.
fn spawn_job(
    job: Job,
    services: &Arc<Services>,
    server: &Arc<Mutex<WorkspaceServer>>,
    peers: &Arc<Mutex<PeerRegistry>>,
    syntax_jobs: &mpsc::Sender<SyntaxJob>,
    reply: &mpsc::Sender<ServerMessage>,
    conn: u64,
) {
    let services = Arc::clone(services);
    let server = Arc::clone(server);
    let peers = Arc::clone(peers);
    let syntax_jobs = syntax_jobs.clone();
    let reply = reply.clone();
    let spawned = thread::Builder::new()
        .name("pb-query".into())
        .spawn(move || {
            let mut next = vec![job];
            while let Some(job) = next.pop() {
                let started = Instant::now();
                match job {
                    Job::Query { id, query, ctx } => {
                        let msg = match services.run_query(&query, &ctx) {
                            Ok(reply) => ServerMessage::QueryResult { id, reply },
                            Err(e) => ServerMessage::QueryError {
                                id,
                                message: format!("{e:#}"),
                            },
                        };
                        log::debug!("conn={conn} -> {msg} ({:?})", started.elapsed());
                        let _ = reply.send(msg);
                    }
                    Job::Lsp {
                        id,
                        path,
                        method,
                        params,
                    } => {
                        let msg = match services.lsp_raw(&path, &method, params) {
                            Ok(result) => ServerMessage::LspResponse {
                                id,
                                result: Some(result),
                                error: None,
                            },
                            Err(e) => ServerMessage::LspResponse {
                                id,
                                result: None,
                                error: Some(format!("{e:#}")),
                            },
                        };
                        log::debug!("conn={conn} -> {msg} ({:?})", started.elapsed());
                        let _ = reply.send(msg);
                    }
                    Job::View {
                        view,
                        token,
                        request,
                        ctx,
                    } => {
                        let result = services.run_view_request(&request, &ctx);
                        log::debug!("{view} query #{token} done ({:?})", started.elapsed());
                        let Ok(mut srv) = server.lock() else { return };
                        let outcome = srv.finish_view_query(view, token, result);
                        services.sync_documents(&mut srv);
                        deliver(&peers, &outcome.broadcasts, &outcome.global_broadcasts);
                        for msg in outcome.direct_replies {
                            let _ = reply.send(msg);
                        }
                        let _ = queue_syntax_jobs(&mut srv, &syntax_jobs);
                        next.extend(outcome.jobs);
                    }
                    Job::Plugin {
                        view,
                        plugin,
                        command,
                        ctx,
                    } => run_plugin_command(
                        &services,
                        Arc::clone(&server),
                        Arc::clone(&peers),
                        (view, plugin, command, ctx),
                    ),
                }
            }
        });
    if let Err(e) = spawned {
        log::error!("conn={conn} cannot start a query thread: {e}");
    }
}

/// A reparse handed out by [`WorkspaceServer::take_syntax_jobs`], queued for the syntax worker.
type SyntaxJob = (DocumentId, ParseJob);

/// Input of the file watcher thread: the server's directory changes and the OS's file events.
enum WatchMsg {
    Change(WatchChange),
    Event(notify::Result<notify::Event>),
    Stop,
}

/// Stops the file watcher when the accept loop ends, however it ends.
struct WatcherStopGuard(Option<mpsc::Sender<WatchMsg>>);

impl Drop for WatcherStopGuard {
    fn drop(&mut self) {
        if let Some(watch_tx) = &self.0 {
            let _ = watch_tx.send(WatchMsg::Stop);
        }
    }
}

/// Longest a burst of file events can hold back ingesting, however long it keeps going.
const MAX_WATCH_BATCH_DELAY: Duration = Duration::from_millis(MAX_WATCH_BATCH_DELAY_MS as u64);

/// Queues `broadcasts` and `globals` on the peers' channels.
///
/// Call it while holding the server lock: each view diff is incremental against the one
/// built before it, so diffs must reach a view's channel in the order the server built them.
/// Sends on the unbounded channels never block, so a slow client still stalls only itself.
fn deliver(
    peers: &Mutex<PeerRegistry>,
    broadcasts: &[(ViewId, ServerMessage)],
    globals: &[ServerMessage],
) {
    if broadcasts.is_empty() && globals.is_empty() {
        return;
    }
    let Ok(reg) = peers.lock() else {
        return;
    };
    for msg in globals {
        for sender in reg.by_conn.values() {
            let _ = sender.send(msg.clone());
        }
    }
    for (vid, msg) in broadcasts {
        if let Some(sender) = reg.by_view.get(vid) {
            let _ = sender.send(msg.clone());
        }
    }
}

/// Applies one client message to the server, queues its replies and multi-pane broadcasts,
/// and hands any stale syntax trees to the syntax worker.
///
/// It also logs one line per message in each direction: `conn=N <- ...` for what the client
/// sent, with the time the server took, and `conn=N -> ...` for each reply. `debug` gives the
/// one-line summaries, `trace` adds the full messages. Logging happens after the server lock
/// is released, so a log sink that blocks (a paused terminal) stalls this connection alone.
#[expect(
    clippy::too_many_arguments,
    reason = "a connection passes its own handles along with the server's shared ones"
)]
fn process_message(
    server: &Arc<Mutex<WorkspaceServer>>,
    peers: &Arc<Mutex<PeerRegistry>>,
    services: &Arc<Services>,
    syntax_jobs: &mpsc::Sender<SyntaxJob>,
    watch: Option<&mpsc::Sender<WatchMsg>>,
    conn: u64,
    msg: ClientMessage,
    tx: &mpsc::Sender<ServerMessage>,
    owned_views: &mut Vec<ViewId>,
) -> Result<HandleOutcome> {
    let summary = log::log_enabled!(log::Level::Debug).then(|| msg.to_string());
    log::trace!("conn={conn} <- {msg:?}");
    let (outcome, took, lost_jobs) = {
        let mut srv = server
            .lock()
            .map_err(|_| anyhow::anyhow!("server mutex poisoned"))?;
        let started = Instant::now();
        let outcome = srv.handle_client_message(msg);
        let took = started.elapsed();

        if let Ok(mut reg) = peers.lock() {
            if let Some(vid) = outcome.attached_view {
                if !owned_views.contains(&vid) {
                    owned_views.push(vid);
                }
                reg.by_view.insert(vid, tx.clone());
            }
            if let Some(vid) = outcome.detached_view {
                owned_views.retain(|&v| v != vid);
                reg.by_view.remove(&vid);
            }
            if let Some(topics) = &outcome.subscribe {
                reg.topics.insert(conn, topics.clone());
            }
        }
        for reply in &outcome.direct_replies {
            if tx.send(reply.clone()).is_err() {
                break;
            }
        }
        deliver(peers, &outcome.broadcasts, &outcome.global_broadcasts);
        services.sync_documents(&mut srv);
        let lost_jobs = queue_syntax_jobs(&mut srv, syntax_jobs);
        forward_watch_changes(&mut srv, watch);
        (outcome, took, lost_jobs)
    };
    let mut outcome = outcome;
    for job in std::mem::take(&mut outcome.jobs) {
        spawn_job(job, services, server, peers, syntax_jobs, tx, conn);
    }
    if lost_jobs > 0 {
        log::error!("conn={conn} syntax worker has exited; {lost_jobs} reparse(s) skipped");
    }

    if let Some(summary) = summary {
        log::debug!("conn={conn} <- {summary} ({took:?})");
    }
    for reply in &outcome.direct_replies {
        match reply {
            ServerMessage::Error { .. } => log::warn!("conn={conn} -> {reply}"),
            _ => log::debug!("conn={conn} -> {reply}"),
        }
        log::trace!("conn={conn} -> {reply:?}");
    }
    for msg in &outcome.global_broadcasts {
        log::debug!("global -> {msg}");
    }
    for (vid, msg) in &outcome.broadcasts {
        log::debug!("broadcast {vid} -> {msg}");
    }

    Ok(outcome)
}

/// Hands the server's stale syntax trees to the syntax worker and returns how many it lost.
fn queue_syntax_jobs(srv: &mut WorkspaceServer, syntax_jobs: &mpsc::Sender<SyntaxJob>) -> usize {
    let mut lost_jobs = 0;
    for job in srv.take_syntax_jobs() {
        // Only fails once the worker has exited; highlights then stay stale.
        if let Err(mpsc::SendError((doc_id, job))) = syntax_jobs.send(job) {
            srv.cancel_syntax_job(doc_id, job);
            lost_jobs += 1;
        }
    }
    lost_jobs
}

/// Passes the directories to start or stop watching on to the watcher, if one runs.
fn forward_watch_changes(srv: &mut WorkspaceServer, watch: Option<&mpsc::Sender<WatchMsg>>) {
    let changes = srv.take_watch_changes();
    if let Some(watch) = watch {
        for change in changes {
            let _ = watch.send(WatchMsg::Change(change));
        }
    }
}

/// Watches the directories of open files and merges what other programs write into them.
///
/// The thread owns the OS watcher. File events are batched until `debounce` passes without a
/// new one (but no longer than [`MAX_WATCH_BATCH_DELAY`]), since an editor or an agent often
/// writes a file in several steps. Each changed file is read off the server lock, then merged
/// under it and its diffs delivered like any other edit.
#[expect(
    clippy::too_many_arguments,
    reason = "the watcher's shared handles and settings"
)]
fn run_fs_watcher(
    server: &Mutex<WorkspaceServer>,
    peers: &Mutex<PeerRegistry>,
    syntax_jobs: &mpsc::Sender<SyntaxJob>,
    events_tx: mpsc::Sender<WatchMsg>,
    rx: &mpsc::Receiver<WatchMsg>,
    debounce: Duration,
    services: &Services,
    watch: WatchScope,
) {
    let mut watcher = match notify::recommended_watcher(move |event| {
        let _ = events_tx.send(WatchMsg::Event(event));
    }) {
        Ok(w) => w,
        Err(e) => {
            log::error!("file watcher unavailable, outside writes will not be merged: {e}");
            return;
        }
    };

    if let Some(root) = watch.workspace.as_deref() {
        // The index follows every file of the workspace, not only the open ones.
        match watcher.watch(root, notify::RecursiveMode::Recursive) {
            Ok(()) => log::info!("watching {} for the index", root.display()),
            Err(e) => log::warn!("cannot watch {} for the index: {e}", root.display()),
        }
    }
    let flush = |pending: &mut FxHashSet<PathBuf>| {
        let paths: Vec<PathBuf> = pending.drain().collect();
        if watch.workspace.is_some() {
            services.notify_paths(
                paths
                    .iter()
                    .filter(|p| !p.components().any(|c| c.as_os_str() == ".git"))
                    .cloned()
                    .collect(),
            );
        }
        if watch.open_files {
            ingest_changed_files(server, peers, services, syntax_jobs, paths.into_iter());
        }
    };
    let mut pending: FxHashSet<PathBuf> = FxHashSet::default();
    let mut batch_started = Instant::now();
    loop {
        let msg = if pending.is_empty() {
            rx.recv().ok()
        } else {
            let budget = MAX_WATCH_BATCH_DELAY.saturating_sub(batch_started.elapsed());
            // A queued message makes `recv_timeout` return at once even with no budget left,
            // so a steady stream of events would hold the batch forever without this check.
            let received = if budget.is_zero() {
                Err(mpsc::RecvTimeoutError::Timeout)
            } else {
                rx.recv_timeout(debounce.min(budget))
            };
            match received {
                Ok(msg) => Some(msg),
                Err(mpsc::RecvTimeoutError::Timeout) => {
                    flush(&mut pending);
                    continue;
                }
                Err(mpsc::RecvTimeoutError::Disconnected) => None,
            }
        };
        match msg {
            None | Some(WatchMsg::Stop) => return,
            Some(WatchMsg::Change(WatchChange::Watch(dir))) => {
                log::debug!("watch {}", dir.display());
                if let Err(e) = watcher.watch(&dir, notify::RecursiveMode::NonRecursive) {
                    log::warn!("cannot watch {}: {e}", dir.display());
                    continue;
                }
                // A write between opening a file and this watch taking effect raised no
                // event, so look at the directory's open files once more now.
                let Ok(srv) = server.lock() else {
                    return;
                };
                if pending.is_empty() {
                    batch_started = Instant::now();
                }
                pending.extend(srv.document_paths_in(&dir));
            }
            Some(WatchMsg::Change(WatchChange::Unwatch(dir))) => {
                let _ = watcher.unwatch(&dir);
            }
            Some(WatchMsg::Event(Ok(event))) => {
                log::trace!("watch <- {:?} {:?}", event.kind, event.paths);
                if matches!(event.kind, notify::EventKind::Access(_)) {
                    continue;
                }
                if pending.is_empty() {
                    batch_started = Instant::now();
                }
                pending.extend(event.paths);
            }
            Some(WatchMsg::Event(Err(e))) => log::warn!("file watcher error: {e}"),
        }
    }
}

/// What the file watcher follows.
#[derive(Clone, Debug, Default)]
struct WatchScope {
    /// Merge outside writes into open documents (`external.watch`).
    open_files: bool,
    /// Report every change under this root to the index (`index.enabled`).
    workspace: Option<PathBuf>,
}

/// Merges the current content of each changed path that belongs to an open document.
fn ingest_changed_files(
    server: &Mutex<WorkspaceServer>,
    peers: &Mutex<PeerRegistry>,
    services: &Services,
    syntax_jobs: &mpsc::Sender<SyntaxJob>,
    paths: impl Iterator<Item = PathBuf>,
) {
    // Canonicalizing touches the filesystem, and most events are for files no buffer has open,
    // so it happens before the lock and the lookups under it stay hash lookups.
    let keys: Vec<PathBuf> = paths.map(|p| canonicalize_or_normalize(&p)).collect();
    let targets: Vec<(PathBuf, DiskWatchTarget)> = {
        let Ok(srv) = server.lock() else {
            return;
        };
        keys.into_iter()
            .filter_map(|k| srv.disk_watch_target_of_key(&k).map(|t| (k, t)))
            .collect()
    };
    for (path, target) in targets {
        // Gone or unreadable: keep the buffer as it is.
        let Some(text) = read_disk_text(&path) else {
            continue;
        };
        // Log only after the lock is released, as `process_message` does.
        let (updates, lost_jobs) = {
            let Ok(mut srv) = server.lock() else {
                return;
            };
            let updates: Vec<(ViewId, ServerMessage)> = srv
                .ingest_disk_change(target, &text)
                .into_iter()
                .map(|diff| (diff.view_id, ServerMessage::ViewUpdate(Box::new(diff))))
                .collect();
            if updates.is_empty() {
                continue;
            }
            deliver(peers, &updates, &[]);
            services.sync_documents(&mut srv);
            (updates, queue_syntax_jobs(&mut srv, syntax_jobs))
        };
        if lost_jobs > 0 {
            log::error!("syntax worker has exited; {lost_jobs} reparse(s) skipped");
        }
        log::debug!("watch -> merged {}", path.display());
        for (vid, msg) in &updates {
            log::debug!("broadcast {vid} -> {msg}");
        }
    }
}

/// Parses stale documents one job at a time, off the server lock, and pushes the refreshed
/// highlights to every pane showing the document.
// ponytail: one worker for the whole workspace; a pathological parse delays other documents'
// highlights (never input). Per-document workers if that ever matters.
fn run_syntax_worker(
    server: &Mutex<WorkspaceServer>,
    peers: &Mutex<PeerRegistry>,
    jobs: &mpsc::Receiver<SyntaxJob>,
) {
    while let Ok(first) = jobs.recv() {
        let mut queue = vec![first];
        while let Some((doc_id, job)) = queue.pop() {
            let parsed = job.run();
            let Ok(mut srv) = server.lock() else {
                return;
            };
            let updates = srv.finish_syntax_job(doc_id, parsed);
            deliver(peers, &updates, &[]);
            // Edits that landed while parsing leave the tree stale again.
            queue.extend(srv.take_syntax_jobs());
        }
    }
}

fn cleanup_connection(
    server: &mut WorkspaceServer,
    peers: &Mutex<PeerRegistry>,
    conn: u64,
    owned_views: Vec<ViewId>,
) {
    if let Ok(mut reg) = peers.lock() {
        reg.by_conn.remove(&conn);
        reg.topics.remove(&conn);
        for vid in &owned_views {
            reg.by_view.remove(vid);
        }
    }
    for vid in owned_views {
        server.detach_view(vid);
    }
}

/// Headless workspace daemon accepting view client connections over a Unix domain socket.
pub struct UnixSocketServer {
    socket_path: PathBuf,
    listener: UnixListener,
    server: Arc<Mutex<WorkspaceServer>>,
    services: Arc<Services>,
    peers: Arc<Mutex<PeerRegistry>>,
    active_streams: Arc<Mutex<Vec<UnixStream>>>,
    shutdown: Arc<AtomicBool>,
}

impl UnixSocketServer {
    /// Binds a Unix socket at `socket_path`, removing an orphaned stale socket if nothing listens on it.
    pub fn bind(socket_path: impl AsRef<Path>, server: WorkspaceServer) -> Result<Self> {
        Self::bind_with_services(socket_path, server, Services::new(None))
    }

    /// Like [`Self::bind`], with services for the workspace at `services.root()`: the index
    /// (if `index.enabled`) opens in the background once [`Self::run`] starts.
    pub fn bind_with_services(
        socket_path: impl AsRef<Path>,
        mut server: WorkspaceServer,
        mut services: Services,
    ) -> Result<Self> {
        if server.config().index.enabled && services.root().is_some() {
            services.expect_index();
        }
        server.set_message_log(Arc::clone(&services.messages));
        server.set_workspace_root(services.root().map(Path::to_path_buf));
        let socket_path = socket_path.as_ref().to_path_buf();
        if let Some(parent) = socket_path.parent()
            && !parent.as_os_str().is_empty()
        {
            std::fs::create_dir_all(parent).with_context(|| {
                format!("failed to create socket directory {}", parent.display())
            })?;
        }

        if socket_path.exists() {
            match UnixStream::connect(&socket_path) {
                Ok(_) => {
                    anyhow::bail!(
                        "an active editor server is already listening on {}",
                        socket_path.display()
                    );
                }
                Err(_) => {
                    let _ = std::fs::remove_file(&socket_path);
                }
            }
        }

        let listener = UnixListener::bind(&socket_path)
            .with_context(|| format!("failed to bind Unix socket {}", socket_path.display()))?;

        Ok(Self {
            socket_path,
            listener,
            server: Arc::new(Mutex::new(server)),
            services: Arc::new(services),
            peers: Arc::new(Mutex::new(PeerRegistry::default())),
            active_streams: Arc::new(Mutex::new(Vec::new())),
            shutdown: Arc::new(AtomicBool::new(false)),
        })
    }

    pub fn socket_path(&self) -> &Path {
        &self.socket_path
    }

    /// Runs the accept loop until a client sends [`ClientMessage::Shutdown`].
    pub fn run(self) -> Result<()> {
        log::info!(
            "listening on {} (pid {})",
            self.socket_path.display(),
            std::process::id()
        );
        {
            let peers = Arc::clone(&self.peers);
            self.services
                .messages
                .set_sink(Box::new(move |event| deliver_event(&peers, event)));
        }
        self.start_index();
        self.start_lsp();
        let (syntax_tx, syntax_rx) = mpsc::channel::<SyntaxJob>();
        {
            let server = Arc::clone(&self.server);
            let peers = Arc::clone(&self.peers);
            // Detached: it exits once every sender is gone, and joining it could wait on a
            // multi-second parse during shutdown.
            thread::spawn(move || run_syntax_worker(&server, &peers, &syntax_rx));
        }
        let watcher = WatcherStopGuard(self.start_fs_watcher(&syntax_tx));
        self.start_indicator_poller();
        self.start_plugins(&syntax_tx);
        let mut handles = Vec::new();
        for stream_res in self.listener.incoming() {
            if self.shutdown.load(Ordering::Acquire) {
                break;
            }
            let stream = match stream_res {
                Ok(s) => s,
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(e) => return Err(e).context("UnixListener::accept failed"),
            };
            if self.shutdown.load(Ordering::Acquire) {
                let _ = stream.shutdown(Shutdown::Both);
                break;
            }
            if let Ok(cloned) = stream.try_clone()
                && let Ok(mut list) = self.active_streams.lock()
            {
                list.push(cloned);
            }
            let server = Arc::clone(&self.server);
            let peers = Arc::clone(&self.peers);
            let services = Arc::clone(&self.services);
            let syntax_tx = syntax_tx.clone();
            let watch_tx = watcher.0.clone();
            let active_streams = Arc::clone(&self.active_streams);
            let shutdown = Arc::clone(&self.shutdown);
            let socket_path = self.socket_path.clone();
            let conn = NEXT_CONNECTION.fetch_add(1, Ordering::Relaxed);
            log::info!("conn={conn} connected");
            handles.push(thread::spawn(move || {
                if let Err(err) = handle_client_stream(
                    conn,
                    stream,
                    server,
                    peers,
                    services,
                    syntax_tx,
                    watch_tx,
                    active_streams,
                    shutdown,
                    socket_path,
                ) {
                    log::warn!("conn={conn} ended with error: {err:#}");
                }
            }));
        }

        if let Ok(list) = self.active_streams.lock() {
            for s in list.iter() {
                let _ = s.shutdown(Shutdown::Both);
            }
        }
        for h in handles {
            let _ = h.join();
        }
        drop(syntax_tx);
        drop(watcher);
        self.services.shutdown();
        log::info!("shut down");
        Ok(())
    }

    /// Opens the index on its own thread when `index.enabled`: the previous run's index
    /// answers queries as soon as it is open, and the first frame never waits for it.
    fn start_index(&self) {
        let Ok(srv) = self.server.lock() else { return };
        let cfg = srv.config().index.clone();
        drop(srv);
        if !cfg.enabled || self.services.root().is_none() {
            return;
        }
        let settings = IndexSettings {
            enabled: true,
            exclude: cfg.exclude,
            threads: usize::from(cfg.threads),
            cache_base: self.services.cache_base().map(Path::to_path_buf),
        };
        let services = Arc::clone(&self.services);
        let spawned = thread::Builder::new()
            .name("pb-index-open".into())
            .spawn(move || services.start_index(&settings));
        if let Err(e) = spawned {
            log::error!("cannot start the index: {e}");
        }
    }

    /// Sets up the language servers when `lsp.enabled` (none starts before a document of its
    /// language opens) and turns on change tracking for them.
    fn start_lsp(&self) {
        let Ok(mut srv) = self.server.lock() else {
            return;
        };
        let cfg = srv.config().lsp.clone();
        let Some(root) = self.services.root().map(Path::to_path_buf) else {
            return;
        };
        let servers: Vec<editor_lsp::ServerSpec> = cfg
            .resolved_servers()
            .into_iter()
            .map(|s| editor_lsp::ServerSpec {
                language: s.language,
                command: s.command,
                args: s.args,
                root_markers: s.root_markers,
                init_options: s.init_options,
                settings: s.settings,
            })
            .collect();
        if servers.is_empty() {
            return;
        }
        let bridge = Arc::new(LspBridge {
            server: Arc::clone(&self.server),
            peers: Arc::clone(&self.peers),
            messages: Arc::clone(&self.services.messages),
        });
        let manager = editor_lsp::LspManager::new(
            editor_lsp::LspConfig {
                root,
                timeout: Duration::from_millis(u64::from(cfg.timeout_ms)),
                max_restarts: cfg.max_restarts,
                servers,
                language_of: Arc::new(|p: &Path| {
                    editor_core::LanguageId::from_path(p).map(|l| l.name().to_owned())
                }),
            },
            bridge,
        );
        self.services.set_lsp(Arc::new(manager));
        srv.set_lsp_tracking(true);
        self.services.sync_documents(&mut srv);
    }

    /// Loads the plugins `init.lua` enables from `plugins/<name>/` next to it, on a thread of
    /// its own, and registers their commands as each one loads. Until then, and for one that
    /// fails, running its commands says why they are not there. `:reload` does not come back
    /// here.
    // ponytail: only the config directory is searched. Workspace-local `.pilobolus/plugins/`
    // waits for workspace trust (P2): loading code from a cloned repository needs consent.
    fn start_plugins(&self, syntax_tx: &mpsc::Sender<SyntaxJob>) {
        let (wanted, dir, workers) = {
            let Ok(srv) = self.server.lock() else { return };
            let config = srv.config();
            let wanted: Vec<_> = config
                .plugins
                .iter()
                .filter(|(_, p)| p.enabled)
                .map(|(name, p)| (name.clone(), p.allow.clone()))
                .collect();
            let dir = srv
                .config_paths()
                .and_then(|p| p.config_path.parent())
                .map(|d| d.join("plugins"));
            (wanted, dir, config.plugin_workers as usize)
        };
        if wanted.is_empty() {
            return;
        }
        let names: Vec<String> = wanted.iter().map(|(name, _)| name.clone()).collect();
        let fail_all = |reason: &str| {
            for name in &names {
                plugin_failed(&self.server, &self.services.messages, name, reason);
            }
        };
        let Some(dir) = dir else {
            fail_all("no config directory to load it from");
            return;
        };
        let bridge = Arc::new(PluginBridge {
            server: Arc::clone(&self.server),
            peers: Arc::clone(&self.peers),
            services: Arc::downgrade(&self.services),
            syntax_jobs: syntax_tx.clone(),
            messages: Arc::clone(&self.services.messages),
        });
        let runtime =
            match editor_plugin::Runtime::new(bridge, workers, editor_plugin::Limits::default()) {
                Ok(r) => r,
                Err(e) => {
                    fail_all(&format!("{e:#}"));
                    return;
                }
            };
        if let Ok(mut srv) = self.server.lock() {
            for (name, _) in &wanted {
                srv.set_plugin_unavailable(name, Some("is still loading".to_owned()));
            }
        }
        let _ = self.services.plugins.set(Plugins {
            runtime,
            by_name: Mutex::new(FxHashMap::default()),
            listeners: Mutex::new(Vec::new()),
        });
        let server = Arc::clone(&self.server);
        let services = Arc::clone(&self.services);
        let shutdown = Arc::clone(&self.shutdown);
        // Off the accept loop: compiling and starting plugins must not delay the first client.
        let spawned = thread::Builder::new()
            .name("plugin-load".into())
            .spawn(move || {
                for (name, allow) in &wanted {
                    if shutdown.load(Ordering::Acquire) {
                        break;
                    }
                    load_plugin(&server, &services, &dir, name, allow);
                }
            });
        if let Err(e) = spawned {
            fail_all(&format!("cannot start the loading thread: {e}"));
        }
    }

    /// Keeps the statusline indicators (index progress, language servers) current: every
    /// 250 ms while something is busy, every 2 s otherwise. It takes the server lock only when
    /// an indicator changed, and does nothing at all with the index and LSP off.
    fn start_indicator_poller(&self) {
        let enabled = self.server.lock().is_ok_and(|srv| {
            (srv.config().index.enabled && self.services.root().is_some())
                || srv.config().lsp.enabled
        });
        if !enabled {
            return;
        }
        let server = Arc::clone(&self.server);
        let peers = Arc::clone(&self.peers);
        let services = Arc::clone(&self.services);
        let shutdown = Arc::clone(&self.shutdown);
        let spawned = thread::Builder::new()
            .name("pb-indicators".into())
            .spawn(move || {
                let mut last = Vec::new();
                while !shutdown.load(Ordering::Acquire) {
                    let indicators = services.indicators();
                    let busy = indicators
                        .iter()
                        .any(|i| i.level == editor_protocol::IndicatorLevel::Busy);
                    if indicators != last {
                        last.clone_from(&indicators);
                        if let Ok(mut srv) = server.lock() {
                            let updates = srv.set_indicators(indicators);
                            deliver(&peers, &updates, &[]);
                        }
                    }
                    thread::sleep(Duration::from_millis(if busy { 250 } else { 2000 }));
                }
            });
        if let Err(e) = spawned {
            log::error!("cannot start the indicator poller: {e}");
        }
    }

    /// Starts the file watcher if `external.watch` is on, and hands it the directories of the
    /// documents already open.
    fn start_fs_watcher(
        &self,
        syntax_tx: &mpsc::Sender<SyntaxJob>,
    ) -> Option<mpsc::Sender<WatchMsg>> {
        let mut srv = self.server.lock().ok()?;
        let external = srv.config().external;
        let scope = WatchScope {
            open_files: external.watch,
            workspace: srv
                .config()
                .index
                .enabled
                .then(|| self.services.root().map(Path::to_path_buf))
                .flatten(),
        };
        if !scope.open_files && scope.workspace.is_none() {
            let _ = srv.take_watch_changes();
            return None;
        }
        let (watch_tx, watch_rx) = mpsc::channel::<WatchMsg>();
        forward_watch_changes(&mut srv, Some(&watch_tx));
        drop(srv);

        let server = Arc::clone(&self.server);
        let peers = Arc::clone(&self.peers);
        let services = Arc::clone(&self.services);
        let syntax_tx = syntax_tx.clone();
        let events_tx = watch_tx.clone();
        let debounce = Duration::from_millis(u64::from(external.debounce_ms));
        // Detached like the syntax worker; `run` sends Stop when it returns.
        thread::spawn(move || {
            run_fs_watcher(
                &server, &peers, &syntax_tx, events_tx, &watch_rx, debounce, &services, scope,
            );
        });
        Some(watch_tx)
    }

    /// Spawns the server on a background thread and returns a handle that cleans up on drop.
    pub fn spawn(self) -> UnixSocketServerHandle {
        let socket_path = self.socket_path.clone();
        let active_streams = Arc::clone(&self.active_streams);
        let shutdown = Arc::clone(&self.shutdown);
        let join = thread::spawn(move || self.run());
        UnixSocketServerHandle {
            socket_path,
            active_streams,
            shutdown,
            join: Some(join),
        }
    }
}

impl Drop for UnixSocketServer {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.socket_path);
    }
}

/// Handle to a background [`UnixSocketServer`] thread; signals shutdown on drop if still running.
pub struct UnixSocketServerHandle {
    socket_path: PathBuf,
    active_streams: Arc<Mutex<Vec<UnixStream>>>,
    shutdown: Arc<AtomicBool>,
    join: Option<thread::JoinHandle<Result<()>>>,
}

impl UnixSocketServerHandle {
    pub fn socket_path(&self) -> &Path {
        &self.socket_path
    }

    /// Requests server shutdown cleanly and waits for the background thread to finish.
    pub fn shutdown(mut self) -> Result<()> {
        self.trigger_shutdown();
        if let Some(j) = self.join.take() {
            j.join()
                .map_err(|_| anyhow::anyhow!("server thread panicked"))??;
        }
        Ok(())
    }

    fn trigger_shutdown(&self) {
        if !self.shutdown.swap(true, Ordering::AcqRel) {
            if let Ok(list) = self.active_streams.lock() {
                for s in list.iter() {
                    let _ = s.shutdown(Shutdown::Both);
                }
            }
            let _ = UnixStream::connect(&self.socket_path);
        }
    }
}

impl Drop for UnixSocketServerHandle {
    fn drop(&mut self) {
        self.trigger_shutdown();
        if let Some(j) = self.join.take() {
            let _ = j.join();
        }
        let _ = std::fs::remove_file(&self.socket_path);
    }
}

/// Connects to an existing Unix socket server as a [`StreamEndpoint`].
pub fn connect_unix(
    socket_path: impl AsRef<Path>,
) -> Result<StreamEndpoint<UnixStream, UnixStream>> {
    let stream = UnixStream::connect(socket_path.as_ref()).with_context(|| {
        format!(
            "failed to connect to editor server at {}",
            socket_path.as_ref().display()
        )
    })?;
    let timeout = Some(Duration::from_secs(5));
    stream
        .set_read_timeout(timeout)
        .context("failed to set read timeout on UnixStream")?;
    stream
        .set_write_timeout(timeout)
        .context("failed to set write timeout on UnixStream")?;
    let writer = stream
        .try_clone()
        .context("failed to clone UnixStream for writer")?;
    Ok(StreamEndpoint::new(stream, writer))
}

#[expect(
    clippy::too_many_arguments,
    reason = "each connection thread owns clones of the server's shared handles"
)]
fn handle_client_stream(
    conn: u64,
    stream: UnixStream,
    server: Arc<Mutex<WorkspaceServer>>,
    peers: Arc<Mutex<PeerRegistry>>,
    services: Arc<Services>,
    syntax_tx: mpsc::Sender<SyntaxJob>,
    watch_tx: Option<mpsc::Sender<WatchMsg>>,
    active_streams: Arc<Mutex<Vec<UnixStream>>>,
    shutdown: Arc<AtomicBool>,
    socket_path: PathBuf,
) -> Result<()> {
    let mut reader = std::io::BufReader::new(stream.try_clone()?);
    let writer_stream = stream;
    let (tx, rx) = mpsc::channel::<ServerMessage>();

    if let Ok(mut reg) = peers.lock() {
        reg.by_conn.insert(conn, tx.clone());
    }

    let writer_handle = thread::spawn(move || -> Result<()> {
        let mut writer = BufWriter::new(writer_stream);
        while let Ok(msg) = rx.recv() {
            write_frame(&mut writer, &msg)?;
            if matches!(msg, ServerMessage::ShutdownAck) {
                break;
            }
        }
        Ok(())
    });

    let mut owned_views: Vec<ViewId> = Vec::new();
    let loop_res: Result<()> = (|| {
        while let Some(msg) = read_frame::<_, ClientMessage>(&mut reader)? {
            let should_shutdown = process_message(
                &server,
                &peers,
                &services,
                &syntax_tx,
                watch_tx.as_ref(),
                conn,
                msg,
                &tx,
                &mut owned_views,
            )?
            .should_shutdown;

            if should_shutdown {
                shutdown.store(true, Ordering::Release);
                if let Ok(list) = active_streams.lock() {
                    for s in list.iter() {
                        let _ = s.shutdown(Shutdown::Both);
                    }
                }
                let _ = UnixStream::connect(&socket_path);
                break;
            }
        }
        Ok(())
    })();

    let released: Vec<String> = owned_views.iter().map(ToString::to_string).collect();
    log::info!("conn={conn} closed, releasing [{}]", released.join(", "));
    if let Ok(mut srv) = server.lock() {
        cleanup_connection(&mut srv, &peers, conn, owned_views);
    }
    drop(tx);
    let _ = writer_handle.join();
    loop_res
}
