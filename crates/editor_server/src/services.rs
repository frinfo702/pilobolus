//! Background services the server uses without holding its lock: the workspace index, the
//! query engine on top of it, and the message history.
//!
//! The server (under its lock) only snapshots what a query needs — the open documents and
//! their versions — into a [`QueryContext`]; [`Services::run_query`] then runs on another
//! thread, so a slow query or language server never delays input.

use anyhow::{Context, Result, anyhow, bail};
use editor_index::query::{DepDirection, GrepQuery, Overlay, OverlayFile};
use editor_index::{
    Hit, Index, IndexHandle, IndexOptions, IndexState, MatchMode, Source, SymbolKind,
};
use editor_protocol::{
    CaptureStatusReport, DepRecord, DepsDirection, DocumentId, EditorMessage, Event,
    IndexStatusReport, IndicatorLevel, LspStatusReport, MessageLevel, NameMatch, Query, QueryHit,
    QueryReply, QueryTarget, ResultSource, StatusIndicator, StatusReport,
};
use rope::Rope;
use rustc_hash::FxHashMap;
use std::collections::VecDeque;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{SystemTime, UNIX_EPOCH};

/// An open document as a query sees it.
#[derive(Clone)]
pub struct OpenDoc {
    pub id: DocumentId,
    pub path: PathBuf,
    pub version: clock::Global,
    pub rope: Rope,
    pub dirty: bool,
}

/// What a query needs from the server's state, taken under its lock.
#[derive(Clone, Default)]
pub struct QueryContext {
    /// Open documents that have a path.
    pub docs: Vec<OpenDoc>,
    pub capture: Option<CaptureStatusReport>,
}

impl QueryContext {
    fn doc_at(&self, path: &Path) -> Option<&OpenDoc> {
        self.docs.iter().find(|d| d.path == path)
    }
}

/// Work a message hands out to run without the server lock.
pub enum Job {
    /// A client's query; the answer goes back to the connection that asked.
    Query {
        id: u64,
        query: Query,
        ctx: QueryContext,
    },
    /// A plugin's request passed through to the language server covering `path`; the answer
    /// goes back to the connection as [`editor_protocol::ServerMessage::LspResponse`].
    Lsp {
        id: u64,
        path: PathBuf,
        method: String,
        params: serde_json::Value,
    },
    /// A request the editor itself made for a view (goto, pickers, hover); the answer goes to
    /// [`crate::WorkspaceServer::finish_view_query`].
    View {
        view: editor_protocol::ViewId,
        token: u64,
        request: ViewRequest,
        ctx: QueryContext,
    },
    /// A plugin command a view ran; it runs on the plugin runtime and the result goes to
    /// [`crate::WorkspaceServer::finish_plugin_call`].
    Plugin {
        view: editor_protocol::ViewId,
        plugin: String,
        command: String,
        ctx: editor_plugin::CommandContext,
    },
}

/// What a view asked for.
#[derive(Clone, Debug)]
pub enum ViewRequest {
    Query(Query),
    Hover { path: PathBuf, line: u32, col: u32 },
}

/// The answer to a [`ViewRequest`].
#[derive(Debug)]
pub enum ViewAnswer {
    Reply(Result<QueryReply>),
    Hover(Result<Vec<String>>),
}

impl std::fmt::Debug for Job {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Query { id, query, .. } => write!(f, "Query #{id} {query:?}"),
            Self::Lsp {
                id, path, method, ..
            } => {
                write!(f, "Lsp #{id} {method} {}", path.display())
            }
            Self::View {
                view,
                token,
                request,
                ..
            } => write!(f, "View {view} #{token} {request:?}"),
            Self::Plugin {
                view,
                plugin,
                command,
                ..
            } => write!(f, "Plugin {view} {plugin}.{command}"),
        }
    }
}

/// A position-based question a language server can answer.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
pub enum NavKind {
    Definition,
    TypeDefinition,
    Implementation,
    References,
}

/// A location a live source (a language server) returned. 0-based, byte columns.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct LiveLocation {
    pub path: PathBuf,
    pub line: u32,
    pub col: u32,
    pub end_line: u32,
    pub end_col: u32,
}

/// A symbol a live source returned for a document or the workspace.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct LiveSymbol {
    pub name: String,
    pub kind: String,
    pub location: LiveLocation,
}

/// Answers from language servers. `None` means no server covers the file (or it is not
/// running), `Some(Err)` that the server failed or timed out.
pub trait LiveSource: Send + Sync {
    fn locations(
        &self,
        kind: NavKind,
        path: &Path,
        line: u32,
        col: u32,
    ) -> Option<Result<Vec<LiveLocation>>>;
    fn document_symbols(&self, path: &Path) -> Option<Result<Vec<LiveSymbol>>>;
    /// Hover text as lines (markdown left as is).
    fn hover(&self, path: &Path, line: u32, col: u32) -> Option<Result<Vec<String>>>;
    fn workspace_symbols(&self, query: &str) -> Option<Result<Vec<LiveSymbol>>>;
    fn status(&self) -> Vec<LspStatusReport>;
}

/// Language servers as the live source.
struct LspLive(Arc<editor_lsp::LspManager>);

fn live_location(l: editor_lsp::Location) -> LiveLocation {
    LiveLocation {
        path: l.path,
        line: l.start.row,
        col: l.start.column,
        end_line: l.end.row,
        end_col: l.end.column,
    }
}

fn live_symbol(s: editor_lsp::Symbol) -> LiveSymbol {
    LiveSymbol {
        name: s.name,
        kind: s.kind,
        location: live_location(s.location),
    }
}

impl LiveSource for LspLive {
    fn locations(
        &self,
        kind: NavKind,
        path: &Path,
        line: u32,
        col: u32,
    ) -> Option<Result<Vec<LiveLocation>>> {
        let method = match kind {
            NavKind::Definition => "textDocument/definition",
            NavKind::TypeDefinition => "textDocument/typeDefinition",
            NavKind::Implementation => "textDocument/implementation",
            NavKind::References => "textDocument/references",
        };
        let r = self
            .0
            .locations(method, path, rope::Point::new(line, col))?;
        Some(r.map(|ls| ls.into_iter().map(live_location).collect()))
    }

    fn document_symbols(&self, path: &Path) -> Option<Result<Vec<LiveSymbol>>> {
        let r = self.0.document_symbols(path)?;
        Some(r.map(|ss| ss.into_iter().map(live_symbol).collect()))
    }

    fn hover(&self, path: &Path, line: u32, col: u32) -> Option<Result<Vec<String>>> {
        self.0.hover(path, rope::Point::new(line, col))
    }

    fn workspace_symbols(&self, query: &str) -> Option<Result<Vec<LiveSymbol>>> {
        let r = self.0.workspace_symbols(query)?;
        Some(r.map(|ss| ss.into_iter().map(live_symbol).collect()))
    }

    fn status(&self) -> Vec<LspStatusReport> {
        self.0.status()
    }
}

/// Receives events for subscribed clients.
pub type EventSink = Box<dyn Fn(Event) + Send + Sync>;

/// The server's message history (API-08), with an optional sink for subscribers.
pub struct MessageLog {
    inner: Mutex<LogInner>,
    sink: RwLock<Option<EventSink>>,
}

struct LogInner {
    next_seq: u64,
    entries: VecDeque<EditorMessage>,
    cap: usize,
}

pub(crate) fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_millis() as u64)
}

impl MessageLog {
    pub fn new(cap: usize) -> Self {
        Self {
            inner: Mutex::new(LogInner {
                next_seq: 1,
                entries: VecDeque::new(),
                cap: cap.max(1),
            }),
            sink: RwLock::new(None),
        }
    }

    /// Where new messages go besides the history (subscribed clients).
    pub fn set_sink(&self, sink: EventSink) {
        *self
            .sink
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(sink);
    }

    /// Passes an event other than a message (a capture record) to the sink.
    pub fn emit(&self, event: Event) {
        if let Some(sink) = self
            .sink
            .read()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .as_ref()
        {
            sink(event);
        }
    }

    /// Records a message, logs it, and passes it to the sink.
    pub fn post(&self, level: MessageLevel, source: &str, text: &str, show: bool) -> EditorMessage {
        match level {
            MessageLevel::Error => log::error!("[{source}] {text}"),
            MessageLevel::Warning => log::warn!("[{source}] {text}"),
            MessageLevel::Info => log::info!("[{source}] {text}"),
            MessageLevel::Log => log::debug!("[{source}] {text}"),
        }
        let msg = {
            let mut inner = self
                .inner
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            let msg = EditorMessage {
                seq: inner.next_seq,
                level,
                source: source.to_owned(),
                text: text.to_owned(),
                timestamp_ms: now_ms(),
                show,
            };
            inner.next_seq += 1;
            if inner.entries.len() >= inner.cap {
                inner.entries.pop_front();
            }
            inner.entries.push_back(msg.clone());
            msg
        };
        if let Some(sink) = self
            .sink
            .read()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .as_ref()
        {
            sink(Event::Message(msg.clone()));
        }
        msg
    }

    /// Messages after `after_seq`, at `min_level` or more severe, oldest first, at most the
    /// `limit` newest.
    pub fn query(
        &self,
        after_seq: Option<u64>,
        min_level: Option<MessageLevel>,
        limit: usize,
    ) -> Vec<EditorMessage> {
        let inner = self
            .inner
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut out: Vec<EditorMessage> = inner
            .entries
            .iter()
            .filter(|m| after_seq.is_none_or(|a| m.seq > a))
            .filter(|m| min_level.is_none_or(|l| m.level <= l))
            .cloned()
            .collect();
        if out.len() > limit {
            out.drain(..out.len() - limit);
        }
        out
    }
}

/// Configuration of the index service.
#[derive(Clone, Debug, Default)]
pub struct IndexSettings {
    pub enabled: bool,
    pub exclude: Vec<String>,
    pub threads: usize,
    /// Where index directories live (default `$XDG_CACHE_HOME/pilobolus`).
    pub cache_base: Option<PathBuf>,
}

/// The index, the live source and the message log, shared by every thread of the server.
pub struct Services {
    root: Option<PathBuf>,
    index: RwLock<Option<IndexHandle>>,
    index_owner: Mutex<Option<Index>>,
    index_error: Mutex<Option<String>>,
    index_enabled: bool,
    /// Set (and notified) once `start_index` has finished, opened or failed.
    index_settled: (Mutex<bool>, std::sync::Condvar),
    cache_base: Option<PathBuf>,
    live: RwLock<Option<Arc<dyn LiveSource>>>,
    lsp: RwLock<Option<Arc<editor_lsp::LspManager>>>,
    pub messages: Arc<MessageLog>,
    overlay_cache: Mutex<FxHashMap<DocumentId, (clock::Global, Arc<OverlayFile>)>>,
    pub(crate) plugins: std::sync::OnceLock<crate::ipc::Plugins>,
}

impl Services {
    /// Services with nothing running (no index, no language servers).
    pub fn new(root: Option<PathBuf>) -> Self {
        Self {
            root,
            index: RwLock::new(None),
            index_owner: Mutex::new(None),
            index_error: Mutex::new(None),
            index_enabled: false,
            index_settled: (Mutex::new(false), std::sync::Condvar::new()),
            cache_base: None,
            live: RwLock::new(None),
            lsp: RwLock::new(None),
            messages: Arc::new(MessageLog::new(2000)),
            overlay_cache: Mutex::new(FxHashMap::default()),
            plugins: std::sync::OnceLock::new(),
        }
    }

    pub fn root(&self) -> Option<&Path> {
        self.root.as_deref()
    }

    /// Keeps index directories under `base` instead of `$XDG_CACHE_HOME/pilobolus`.
    pub fn set_cache_base(&mut self, base: PathBuf) {
        self.cache_base = Some(base);
    }

    pub fn cache_base(&self) -> Option<&Path> {
        self.cache_base.as_deref()
    }

    /// Marks the index as enabled so queries wait for it rather than report it off.
    pub fn expect_index(&mut self) {
        self.index_enabled = true;
    }

    /// Opens the index for the root (call off the input thread: it reads the previous run's
    /// state and starts the background scan). Failures are recorded, not returned, so the
    /// editor keeps working without an index.
    pub fn start_index(&self, settings: &IndexSettings) {
        let Some(root) = self.root.clone() else {
            return;
        };
        let base = settings
            .cache_base
            .clone()
            .unwrap_or_else(editor_index::paths::cache_base);
        let dir = editor_index::paths::index_dir(&base, &root);
        let mut opts = IndexOptions::new(root, dir);
        opts.exclude = settings.exclude.clone();
        if settings.threads > 0 {
            opts.threads = settings.threads;
        }
        match Index::open(opts) {
            Ok(index) => {
                *self
                    .index
                    .write()
                    .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(index.handle());
                *self
                    .index_owner
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(index);
            }
            Err(e) => {
                let text = format!("index unavailable: {e:#}");
                self.messages
                    .post(MessageLevel::Warning, "editor", &text, false);
                *self
                    .index_error
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(text);
            }
        }
        let (lock, cvar) = &self.index_settled;
        *lock
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = true;
        cvar.notify_all();
    }

    /// Uses an already open index (harnesses, tests).
    pub fn set_index(&self, handle: IndexHandle) {
        *self
            .index
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(handle);
    }

    /// Stops the index (flushing it) and drops the live source.
    pub fn shutdown(&self) {
        self.index
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take();
        let owner = self
            .index_owner
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take();
        drop(owner);
        self.live
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take();
        let lsp = self
            .lsp
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take();
        if let Some(lsp) = lsp {
            lsp.shutdown();
        }
    }

    /// Uses `lsp` for live answers, and as the target of [`Self::sync_documents`].
    pub fn set_lsp(&self, lsp: Arc<editor_lsp::LspManager>) {
        self.set_live(Arc::new(LspLive(Arc::clone(&lsp))));
        *self
            .lsp
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(lsp);
    }

    fn lsp(&self) -> Option<Arc<editor_lsp::LspManager>> {
        self.lsp
            .read()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clone()
    }

    /// Hands the server's document changes to the language servers and the plugins that asked
    /// for buffer events. Call it under the server lock after each change: it only sends on
    /// channels.
    pub fn sync_documents(&self, server: &mut crate::WorkspaceServer) {
        let events = server.take_lsp_sync();
        if !events.is_empty()
            && let Some(lsp) = self.lsp()
        {
            lsp.sync(events);
        }
        if let Some(plugins) = self.plugins.get() {
            plugins.dispatch(&server.take_plugin_events());
        }
    }

    /// A plugin's request, passed through as is (positions in the server's encoding).
    pub fn lsp_raw(
        &self,
        path: &Path,
        method: &str,
        params: serde_json::Value,
    ) -> Result<serde_json::Value> {
        let lsp = self.lsp().context("no language servers are enabled")?;
        lsp.raw_request(path, method, params)
            .with_context(|| format!("no language server covers {}", path.display()))?
    }

    pub fn set_live(&self, live: Arc<dyn LiveSource>) {
        *self
            .live
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(live);
    }

    pub fn index(&self) -> Option<IndexHandle> {
        self.index
            .read()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clone()
    }

    fn live(&self) -> Option<Arc<dyn LiveSource>> {
        self.live
            .read()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clone()
    }

    /// Paths changed on disk (from the file watcher).
    pub fn notify_paths(&self, paths: Vec<PathBuf>) {
        if let Some(index) = self.index() {
            index.notify_paths(paths);
        }
    }

    fn need_index(&self) -> Result<IndexHandle> {
        if let Some(i) = self.index() {
            return Ok(i);
        }
        if self.index_enabled {
            // Opening reads only the previous run's state, so this wait is short; it runs
            // on a query thread, never the input path.
            let (lock, cvar) = &self.index_settled;
            let guard = lock
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            let _ = cvar
                .wait_timeout_while(guard, std::time::Duration::from_secs(5), |settled| {
                    !*settled
                })
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if let Some(i) = self.index() {
                return Ok(i);
            }
        }
        if let Some(e) = self
            .index_error
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .as_ref()
        {
            bail!("{e}");
        }
        if self.index_enabled {
            bail!("the index is still opening");
        }
        bail!("the index is disabled (index.enabled = false)")
    }

    fn rel(&self, path: &Path) -> Option<String> {
        editor_index::scan::rel_path(self.root.as_deref()?, path)
    }

    fn abs(&self, rel: &str) -> String {
        match &self.root {
            Some(r) => r.join(rel).to_string_lossy().into_owned(),
            None => rel.to_owned(),
        }
    }

    /// Unsaved documents inside the root, keyed by relative path; converted once per version.
    fn overlay(&self, ctx: &QueryContext) -> Overlay {
        let mut cache = self
            .overlay_cache
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let live: rustc_hash::FxHashSet<DocumentId> =
            ctx.docs.iter().filter(|d| d.dirty).map(|d| d.id).collect();
        cache.retain(|id, _| live.contains(id));
        let mut overlay = Overlay::default();
        for d in ctx.docs.iter().filter(|d| d.dirty) {
            let Some(rel) = self.rel(&d.path) else {
                continue;
            };
            let file = match cache.get(&d.id) {
                Some((v, f)) if *v == d.version => Arc::clone(f),
                _ => {
                    let f = Arc::new(OverlayFile::new(d.rope.to_string().into_bytes()));
                    cache.insert(d.id, (d.version.clone(), Arc::clone(&f)));
                    f
                }
            };
            overlay.insert(rel, file);
        }
        overlay
    }

    fn to_query_hit(&self, h: Hit) -> QueryHit {
        QueryHit {
            path: self.abs(&h.path),
            line: h.span.line,
            col: h.span.col,
            end_line: h.span.end_line,
            end_col: h.span.end_col,
            text: h.text,
            name: h.name,
            symbol_kind: h.kind.map(|k| k.as_str().to_owned()),
            source: match h.source {
                Source::Lsp => ResultSource::Lsp,
                Source::Edge => ResultSource::Edge,
                Source::Tags => ResultSource::Tags,
                Source::Trigram => ResultSource::Trigram,
            },
            stale: h.stale,
            generation: h.generation,
        }
    }

    fn live_hits(&self, locs: Vec<LiveLocation>, generation: u64) -> Vec<Hit> {
        locs.into_iter()
            .map(|l| Hit {
                path: self
                    .rel(&l.path)
                    .unwrap_or_else(|| l.path.to_string_lossy().into_owned()),
                span: editor_index::Span {
                    line: l.line,
                    col: l.col,
                    end_line: l.end_line,
                    end_col: l.end_col,
                },
                name: None,
                kind: None,
                text: String::new(),
                source: Source::Lsp,
                stale: false,
                generation,
            })
            .collect()
    }

    /// Fills hit texts, reading open documents from their buffers.
    fn finish_hits(
        &self,
        mut hits: Vec<Hit>,
        overlay: &Overlay,
        ctx: &QueryContext,
    ) -> Vec<QueryHit> {
        for h in &mut hits {
            if h.text.is_empty() {
                let abs = PathBuf::from(self.abs(&h.path));
                if let Some(doc) = ctx.doc_at(&abs) {
                    h.text = line_of_rope(&doc.rope, h.span.line);
                }
            }
        }
        if let Some(index) = self.index() {
            index.fill_text(&mut hits, overlay);
        } else {
            for h in &mut hits {
                if h.text.is_empty()
                    && let Ok(bytes) = std::fs::read(self.abs(&h.path))
                {
                    h.text = editor_index::query::line_text(&bytes, h.span.line);
                }
            }
        }
        hits.into_iter().map(|h| self.to_query_hit(h)).collect()
    }

    /// The identifier at a position, from the open buffer or the file on disk.
    pub fn word_at(&self, ctx: &QueryContext, path: &Path, line: u32, col: u32) -> Option<String> {
        let text = match ctx.doc_at(path) {
            Some(d) => line_of_rope(&d.rope, line),
            None => editor_index::query::line_text(&std::fs::read(path).ok()?, line),
        };
        word_at_col(&text, col as usize).map(str::to_owned)
    }

    /// Runs a view's request (off the server lock).
    pub fn run_view_request(&self, request: &ViewRequest, ctx: &QueryContext) -> ViewAnswer {
        match request {
            ViewRequest::Query(q) => ViewAnswer::Reply(self.run_query(q, ctx)),
            ViewRequest::Hover { path, line, col } => {
                ViewAnswer::Hover(self.hover(path, *line, *col, ctx))
            }
        }
    }

    /// Hover text from the language server, else the definitions the index knows.
    fn hover(&self, path: &Path, line: u32, col: u32, ctx: &QueryContext) -> Result<Vec<String>> {
        let mut live_error = None;
        if let Some(live) = self.live() {
            match live.hover(path, line, col) {
                Some(Ok(lines)) if !lines.is_empty() => return Ok(lines),
                Some(Ok(_)) | None => {}
                Some(Err(e)) => live_error = Some(e),
            }
        }
        let Some(word) = self.word_at(ctx, path, line, col) else {
            return Err(live_error.unwrap_or_else(|| anyhow!("nothing under the cursor")));
        };
        let Some(index) = self.index() else {
            return Err(live_error.unwrap_or_else(|| anyhow!("no information for {word}")));
        };
        let overlay = self.overlay(ctx);
        let mut defs = index.definitions(&word, &[], &overlay)?;
        defs.truncate(5);
        index.fill_text(&mut defs, &overlay);
        if defs.is_empty() {
            return Err(
                live_error.unwrap_or_else(|| anyhow!("no definition of {word} in the index"))
            );
        }
        let mut lines = Vec::new();
        for d in defs {
            lines.push(format!(
                "{} {} — {}:{}",
                d.kind.map_or("symbol", SymbolKind::as_str),
                word,
                d.path,
                d.span.line + 1
            ));
            lines.push(format!("    {}", d.text.trim()));
        }
        Ok(lines)
    }

    /// Runs `query` (off the server lock).
    pub fn run_query(&self, query: &Query, ctx: &QueryContext) -> Result<QueryReply> {
        match query {
            Query::Status => Ok(QueryReply::Status(Box::new(self.status(ctx)))),
            Query::Messages {
                after_seq,
                min_level,
                limit,
            } => Ok(QueryReply::Messages(self.messages.query(
                *after_seq,
                *min_level,
                (*limit).max(1) as usize,
            ))),
            Query::Symbol {
                query,
                mode,
                kinds,
                limit,
            } => {
                let index = self.need_index()?;
                let overlay = self.overlay(ctx);
                let kinds = parse_kinds(kinds)?;
                let hits = index.symbols(
                    query,
                    match_mode(*mode),
                    &kinds,
                    (*limit).max(1) as usize,
                    &overlay,
                )?;
                Ok(QueryReply::Hits(self.finish_hits(hits, &overlay, ctx)))
            }
            Query::Grep {
                pattern,
                regex,
                case_insensitive,
                limit,
            } => {
                let index = self.need_index()?;
                let overlay = self.overlay(ctx);
                let q = GrepQuery {
                    pattern: pattern.clone(),
                    regex: *regex,
                    case_insensitive: *case_insensitive,
                    limit: (*limit).max(1) as usize,
                };
                let hits = index.grep(&q, &overlay)?;
                Ok(QueryReply::Hits(self.finish_hits(hits, &overlay, ctx)))
            }
            Query::Deps { path, direction } => {
                let index = self.need_index()?;
                let overlay = self.overlay(ctx);
                let abs = self.absolute(path);
                let rel = self
                    .rel(&abs)
                    .ok_or_else(|| anyhow!("{path} is outside the workspace"))?;
                let dir = match direction {
                    DepsDirection::Imports => DepDirection::Imports,
                    DepsDirection::Importers => DepDirection::Importers,
                };
                let deps = index.deps(&rel, dir, &overlay)?;
                Ok(QueryReply::Deps(
                    deps.into_iter()
                        .map(|d| DepRecord {
                            path: self.abs(&d.from),
                            line: d.line,
                            module: d.module,
                            targets: d.to.iter().map(|t| self.abs(t)).collect(),
                            generation: d.generation,
                        })
                        .collect(),
                ))
            }
            Query::DocumentSymbols { path } => {
                let abs = self.absolute(path);
                if let Some(live) = self.live()
                    && let Some(Ok(symbols)) = live.document_symbols(&abs)
                {
                    let generation = self.index().map_or(0, |i| i.generation());
                    let hits = symbols
                        .into_iter()
                        .map(|s| {
                            let mut h = self.live_hits(vec![s.location], generation).remove(0);
                            h.name = Some(s.name);
                            h.kind = SymbolKind::from_name(&s.kind);
                            h
                        })
                        .collect();
                    return Ok(QueryReply::Hits(self.finish_hits(
                        hits,
                        &self.overlay(ctx),
                        ctx,
                    )));
                }
                let index = self.need_index()?;
                let overlay = self.overlay(ctx);
                let rel = self
                    .rel(&abs)
                    .ok_or_else(|| anyhow!("{path} is outside the workspace"))?;
                let hits = index.file_symbols(&rel, &overlay)?;
                Ok(QueryReply::Hits(self.finish_hits(hits, &overlay, ctx)))
            }
            Query::Definition { target, kinds } => {
                let kinds = parse_kinds(kinds)?;
                self.navigate(NavKind::Definition, target, &kinds, 1000, ctx)
            }
            Query::TypeDefinition { target } => {
                self.navigate(NavKind::TypeDefinition, target, &[], 1000, ctx)
            }
            Query::Implementation { target } => {
                self.navigate(NavKind::Implementation, target, &[], 1000, ctx)
            }
            Query::References { target, limit } => self.navigate(
                NavKind::References,
                target,
                &[],
                (*limit).max(1) as usize,
                ctx,
            ),
        }
    }

    fn absolute(&self, path: &str) -> PathBuf {
        let p = Path::new(path);
        let joined = if p.is_absolute() {
            p.to_path_buf()
        } else if let Some(root) = &self.root {
            root.join(p)
        } else {
            p.to_path_buf()
        };
        std::fs::canonicalize(&joined).unwrap_or(joined)
    }

    /// Definitions, references and the like: a live answer, stored edges and tags, merged by
    /// trust (LSP-10); a live answer is stored back as edges (LSP-07).
    fn navigate(
        &self,
        kind: NavKind,
        target: &QueryTarget,
        kinds: &[SymbolKind],
        limit: usize,
        ctx: &QueryContext,
    ) -> Result<QueryReply> {
        let index = self.index();
        let overlay = self.overlay(ctx);
        let generation = index.as_ref().map_or(0, IndexHandle::generation);
        let mut groups: Vec<Vec<Hit>> = Vec::new();
        let mut live_error = None;
        let name = match target {
            QueryTarget::Name(n) => n.clone(),
            QueryTarget::Position { path, line, col } => {
                let abs = self.absolute(path);
                let rel = self.rel(&abs);
                if let Some(live) = self.live() {
                    match live.locations(kind, &abs, *line, *col) {
                        Some(Ok(locs)) => {
                            let hits = self.live_hits(locs, generation);
                            if let (Some(index), Some(rel)) = (&index, &rel) {
                                self.record_edges(
                                    index, kind, rel, *line, *col, &hits, &overlay, ctx,
                                );
                            }
                            groups.push(hits);
                        }
                        Some(Err(e)) => live_error = Some(e),
                        None => {}
                    }
                }
                if let (Some(index), Some(rel)) = (&index, &rel) {
                    match kind {
                        NavKind::Definition | NavKind::TypeDefinition => {
                            let ek = edge_kind(kind);
                            groups.push(index.edges_from_site(rel, *line, *col, ek, &overlay)?);
                        }
                        NavKind::References | NavKind::Implementation => {
                            // Edges hang off the definition: find it first.
                            let defs = index.edges_from_site(
                                rel,
                                *line,
                                *col,
                                editor_index::EdgeKind::Definition,
                                &overlay,
                            )?;
                            let mut def_sites: Vec<(String, u32, u32)> = defs
                                .iter()
                                .map(|d| (d.path.clone(), d.span.line, d.span.col))
                                .collect();
                            // The cursor may be on the definition itself.
                            def_sites.push((rel.clone(), *line, *col));
                            if let Some(word) = self.word_at(ctx, &abs, *line, *col) {
                                for d in index.definitions(&word, &[], &overlay)? {
                                    if d.path == *rel
                                        && d.span.line == *line
                                        && d.span.col <= *col
                                        && *col <= d.span.end_col
                                    {
                                        def_sites.push((d.path.clone(), d.span.line, d.span.col));
                                    }
                                }
                            }
                            def_sites.dedup();
                            for (p, l, c) in def_sites {
                                groups.push(index.edges_from_def(
                                    &p,
                                    l,
                                    c,
                                    edge_kind(kind),
                                    &overlay,
                                )?);
                            }
                        }
                    }
                }
                match self.word_at(ctx, &abs, *line, *col) {
                    Some(w) => w,
                    None => {
                        let hits = editor_index::query::merge(groups);
                        if hits.is_empty()
                            && let Some(e) = live_error
                        {
                            return Err(e);
                        }
                        return Ok(QueryReply::Hits(self.finish_hits(hits, &overlay, ctx)));
                    }
                }
            }
        };
        // With nothing live to go on, wait for an index that is still opening and answer from
        // it: the read at the top may predate its opening.
        let index = match index {
            None if groups.is_empty() => {
                if let Some(e) = live_error {
                    return Err(e);
                }
                Some(self.need_index()?)
            }
            index => index,
        };
        if let Some(index) = &index {
            match kind {
                NavKind::Definition => groups.push(index.definitions(&name, kinds, &overlay)?),
                NavKind::References => groups.push(index.tag_references(&name, limit, &overlay)?),
                NavKind::Implementation => groups.push(
                    index
                        .tag_references(&name, limit, &overlay)?
                        .into_iter()
                        .filter(|h| h.kind == Some(SymbolKind::Implementation))
                        .collect(),
                ),
                NavKind::TypeDefinition => {}
            }
        }
        let mut hits = editor_index::query::merge(groups);
        hits.truncate(limit);
        if hits.is_empty()
            && let Some(e) = live_error
        {
            return Err(e);
        }
        Ok(QueryReply::Hits(self.finish_hits(hits, &overlay, ctx)))
    }

    /// Stores a live answer as edges stamped with both files' content hashes.
    #[expect(
        clippy::too_many_arguments,
        reason = "the query's coordinates and its answer"
    )]
    fn record_edges(
        &self,
        index: &IndexHandle,
        kind: NavKind,
        rel: &str,
        line: u32,
        col: u32,
        hits: &[Hit],
        overlay: &Overlay,
        ctx: &QueryContext,
    ) {
        let Some(name) = self.word_at(ctx, &PathBuf::from(self.abs(rel)), line, col) else {
            return;
        };
        let Some(site_hash) = index.hash_of(rel, overlay) else {
            return;
        };
        let len = name.len() as u32;
        let query_site = editor_index::Site {
            path: rel.to_owned(),
            span: editor_index::Span {
                line,
                col,
                end_line: line,
                end_col: col + len,
            },
            hash: site_hash,
        };
        let ek = edge_kind(kind);
        let mut edges = Vec::new();
        let mut replace = Vec::new();
        match kind {
            NavKind::Definition | NavKind::TypeDefinition => {
                replace.push((ek, query_site.clone()));
                for h in hits {
                    let Some(hash) = index.hash_of(&h.path, overlay) else {
                        continue;
                    };
                    edges.push(editor_index::Edge {
                        kind: ek,
                        name: name.clone(),
                        def: editor_index::Site {
                            path: h.path.clone(),
                            span: h.span,
                            hash,
                        },
                        site: query_site.clone(),
                    });
                }
            }
            NavKind::References | NavKind::Implementation => {
                // The symbol is identified by its definition; without one, store nothing.
                let Some(def) = index
                    .edges_from_site(rel, line, col, editor_index::EdgeKind::Definition, overlay)
                    .ok()
                    .and_then(|d| d.into_iter().find(|h| !h.stale))
                else {
                    return;
                };
                let Some(def_hash) = index.hash_of(&def.path, overlay) else {
                    return;
                };
                let def_site = editor_index::Site {
                    path: def.path.clone(),
                    span: def.span,
                    hash: def_hash,
                };
                replace.push((ek, def_site.clone()));
                for h in hits {
                    let Some(hash) = index.hash_of(&h.path, overlay) else {
                        continue;
                    };
                    edges.push(editor_index::Edge {
                        kind: ek,
                        name: name.clone(),
                        def: def_site.clone(),
                        site: editor_index::Site {
                            path: h.path.clone(),
                            span: h.span,
                            hash,
                        },
                    });
                }
            }
        }
        index.record_edges(edges, replace);
    }

    /// Statusline indicators: index progress while it works or after it failed, and each
    /// language server that is starting or has failed (running ones stay quiet).
    pub fn indicators(&self) -> Vec<StatusIndicator> {
        let mut out = Vec::new();
        let status = self.status(&QueryContext::default());
        if let Some(idx) = &status.index {
            match idx.state.as_str() {
                "idle" => {}
                "failed" => out.push(StatusIndicator {
                    text: "index".to_owned(),
                    level: IndicatorLevel::Error,
                }),
                state => {
                    let text = if idx.total > 0 {
                        format!("index {}%", idx.done * 100 / idx.total.max(1))
                    } else {
                        format!("index {state}")
                    };
                    out.push(StatusIndicator {
                        text,
                        level: IndicatorLevel::Busy,
                    });
                }
            }
        }
        for lsp in &status.lsp {
            let level = match lsp.state.as_str() {
                "running" | "stopped" => continue,
                "failed" => IndicatorLevel::Error,
                _ => IndicatorLevel::Busy,
            };
            let name = lsp.command.rsplit('/').next().unwrap_or(&lsp.command);
            out.push(StatusIndicator {
                text: name.to_owned(),
                level,
            });
        }
        out
    }

    pub fn status(&self, ctx: &QueryContext) -> StatusReport {
        let index = self.index().map(|i| {
            let s = i.status();
            IndexStatusReport {
                state: match s.state {
                    IndexState::Starting => "starting",
                    IndexState::Scanning => "scanning",
                    IndexState::Indexing => "indexing",
                    IndexState::Idle => "idle",
                    IndexState::Failed => "failed",
                }
                .to_owned(),
                done: s.done,
                total: s.total,
                files: s.files,
                definitions: s.definitions,
                edges: s.edges,
                generation: s.generation,
                disk_bytes: s.db_bytes,
                last_error: s.last_error,
            }
        });
        let index = index.or_else(|| {
            let err = self
                .index_error
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .clone();
            match (err, self.index_enabled) {
                (Some(e), _) => Some(IndexStatusReport {
                    state: "failed".to_owned(),
                    last_error: Some(e),
                    ..IndexStatusReport::default()
                }),
                (None, true) => Some(IndexStatusReport {
                    state: "starting".to_owned(),
                    ..IndexStatusReport::default()
                }),
                (None, false) => None,
            }
        });
        StatusReport {
            root: self.root.as_ref().map(|r| r.to_string_lossy().into_owned()),
            index,
            lsp: self.live().map(|l| l.status()).unwrap_or_default(),
            capture: ctx.capture.clone(),
        }
    }
}

fn edge_kind(kind: NavKind) -> editor_index::EdgeKind {
    match kind {
        NavKind::Definition => editor_index::EdgeKind::Definition,
        NavKind::TypeDefinition => editor_index::EdgeKind::TypeDefinition,
        NavKind::Implementation => editor_index::EdgeKind::Implementation,
        NavKind::References => editor_index::EdgeKind::Reference,
    }
}

fn match_mode(m: NameMatch) -> MatchMode {
    match m {
        NameMatch::Exact => MatchMode::Exact,
        NameMatch::Prefix => MatchMode::Prefix,
        NameMatch::Fuzzy => MatchMode::Fuzzy,
    }
}

fn parse_kinds(kinds: &[String]) -> Result<Vec<SymbolKind>> {
    kinds
        .iter()
        .map(|k| SymbolKind::from_name(k).with_context(|| format!("unknown symbol kind {k:?}")))
        .collect()
}

/// Line `n` of `rope` without its line ending.
pub fn line_of_rope(rope: &Rope, n: u32) -> String {
    let max = rope.max_point().row;
    if n > max {
        return String::new();
    }
    let start = rope.point_to_offset(rope::Point::new(n, 0));
    let end = rope.point_to_offset(rope::Point::new(n, rope.line_len(n)));
    rope.chunks_in_range(start..end).collect()
}

/// The identifier (`[A-Za-z0-9_]` and non-ASCII) touching byte column `col` of `line`.
pub fn word_at_col(line: &str, col: usize) -> Option<&str> {
    let is_word = |c: char| c.is_alphanumeric() || c == '_';
    let col = col.min(line.len());
    if !line.is_char_boundary(col) {
        return None;
    }
    let start = line[..col]
        .char_indices()
        .rev()
        .take_while(|(_, c)| is_word(*c))
        .last()
        .map_or(col, |(i, _)| i);
    let end = line[col..]
        .char_indices()
        .find(|(_, c)| !is_word(*c))
        .map_or(line.len(), |(i, _)| col + i);
    (start < end).then(|| &line[start..end])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn words_at_columns() {
        assert_eq!(word_at_col("let foo_bar = baz;", 5), Some("foo_bar"));
        assert_eq!(word_at_col("let foo_bar = baz;", 4), Some("foo_bar"));
        assert_eq!(word_at_col("let foo_bar = baz;", 11), Some("foo_bar"));
        assert_eq!(word_at_col("let foo_bar = baz;", 12), None);
        assert_eq!(word_at_col("x", 1), Some("x"));
        assert_eq!(word_at_col("", 0), None);
    }

    /// A definition query that arrives while the index is still opening waits for it and
    /// answers from it, rather than from the empty state it saw first.
    #[test]
    fn a_definition_waits_for_an_index_that_is_still_opening() {
        let tmp = tempfile::tempdir().unwrap();
        let base = std::fs::canonicalize(tmp.path()).unwrap();
        let root = base.join("ws");
        std::fs::create_dir_all(root.join(".git")).unwrap();
        std::fs::write(root.join("geo.rs"), "pub struct Circle;\n").unwrap();
        let cache = base.join("cache");
        let mut opts =
            IndexOptions::new(root.clone(), editor_index::paths::index_dir(&cache, &root));
        opts.threads = 1;
        let index = Index::open(opts).unwrap();
        index.handle().sync();
        drop(index);

        let mut services = Services::new(Some(root));
        services.expect_index();
        let services = Arc::new(services);
        let opener = {
            let services = Arc::clone(&services);
            std::thread::spawn(move || {
                std::thread::sleep(std::time::Duration::from_millis(200));
                services.start_index(&IndexSettings {
                    enabled: true,
                    threads: 1,
                    cache_base: Some(cache),
                    ..IndexSettings::default()
                });
            })
        };
        let reply = services
            .run_query(
                &Query::Definition {
                    target: QueryTarget::Name("Circle".into()),
                    kinds: Vec::new(),
                },
                &QueryContext::default(),
            )
            .unwrap();
        opener.join().unwrap();
        let QueryReply::Hits(hits) = reply else {
            panic!("expected hits, got {reply:?}");
        };
        assert_eq!(hits.len(), 1, "{hits:?}");
        services.shutdown();
    }

    #[test]
    fn message_log_keeps_the_newest_and_filters() {
        let log = MessageLog::new(3);
        for i in 0..5 {
            let level = if i % 2 == 0 {
                MessageLevel::Error
            } else {
                MessageLevel::Log
            };
            log.post(level, "editor", &format!("m{i}"), false);
        }
        let all = log.query(None, None, 10);
        assert_eq!(
            all.iter().map(|m| m.text.as_str()).collect::<Vec<_>>(),
            vec!["m2", "m3", "m4"]
        );
        let errors = log.query(None, Some(MessageLevel::Warning), 10);
        assert_eq!(errors.iter().map(|m| m.seq).collect::<Vec<_>>(), vec![3, 5]);
        assert_eq!(log.query(Some(4), None, 10).len(), 1);
        assert_eq!(log.query(None, None, 1)[0].text, "m4");
    }
}
