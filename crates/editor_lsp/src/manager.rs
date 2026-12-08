//! Language servers: one supervisor thread per configured server, started lazily, restarted
//! with exponential backoff, stopped for good after too many failures.
//!
//! Every message to a server goes through its supervisor's channel, so a request always
//! follows the `didChange` notifications sent before it. Callers wait for answers on their
//! own threads with a timeout, so a crashed or hung server never blocks anyone for longer.

use crate::wire::{Encoding, path_to_uri, read_message, uri_to_path, write_message};
use anyhow::{Context, Result, anyhow, bail};
use editor_protocol::{LspStatusReport, MessageLevel, Severity};
use rope::{Point, Rope};
use rustc_hash::FxHashMap;
use serde_json::{Value, json};
use std::collections::VecDeque;
use std::io::{BufReader, BufWriter, Read};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::atomic::{AtomicI64, AtomicU32, Ordering};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::sync::{Arc, Mutex, RwLock};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};
use text::BufferSnapshot;

/// One configured language server.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct ServerSpec {
    /// Language name (`rust`, `lua`, `python`), also sent as the LSP `languageId`.
    pub language: String,
    pub command: String,
    pub args: Vec<String>,
    /// Files or directories marking a project root (`Cargo.toml`, `.git`).
    pub root_markers: Vec<String>,
    pub init_options: Option<Value>,
    /// Answers to `workspace/configuration`.
    pub settings: Option<Value>,
}

/// Maps a path to the language of the server that covers it.
pub type LanguageOf = Arc<dyn Fn(&Path) -> Option<String> + Send + Sync>;

pub struct LspConfig {
    /// The workspace root; server roots are found between a file and it.
    pub root: PathBuf,
    pub timeout: Duration,
    pub max_restarts: u32,
    pub servers: Vec<ServerSpec>,
    pub language_of: LanguageOf,
}

/// Key of an open document (the server's document id).
pub type DocKey = u64;

/// Changes to open documents, in the order they happened.
#[derive(Clone)]
pub enum DocSync {
    Open {
        doc: DocKey,
        path: PathBuf,
        language: String,
        snapshot: BufferSnapshot,
    },
    Change {
        doc: DocKey,
        snapshot: BufferSnapshot,
    },
    Save {
        doc: DocKey,
    },
    Close {
        doc: DocKey,
    },
}

impl std::fmt::Debug for DocSync {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Open { doc, path, .. } => write!(f, "Open({doc}, {})", path.display()),
            Self::Change { doc, .. } => write!(f, "Change({doc})"),
            Self::Save { doc } => write!(f, "Save({doc})"),
            Self::Close { doc } => write!(f, "Close({doc})"),
        }
    }
}

/// A diagnostic, in byte points of the text it was computed for.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Diagnostic {
    pub start: Point,
    pub end: Point,
    pub severity: Severity,
    pub message: String,
    pub source: Option<String>,
    pub code: Option<String>,
}

/// A server's diagnostics for one file, replacing any earlier ones.
#[derive(Clone)]
pub struct FileDiagnostics {
    pub path: PathBuf,
    /// The text the points refer to, for an open document (anchor them in it); `None` for a
    /// file that is not open (the points are in its text on disk).
    pub basis: Option<BufferSnapshot>,
    pub items: Vec<Diagnostic>,
}

/// What servers report outside answers to requests.
pub trait LspEvents: Send + Sync + 'static {
    fn diagnostics(&self, language: &str, diagnostics: FileDiagnostics);
    /// `window/showMessage` (`show` set) and `window/logMessage`, and the client's own notes
    /// about servers (failures, restarts).
    fn message(&self, level: MessageLevel, source: &str, text: &str, show: bool);
}

/// A location in byte points.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Location {
    pub path: PathBuf,
    pub start: Point,
    pub end: Point,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Symbol {
    pub name: String,
    /// Kind named as the index names kinds (`function`, `class`, …).
    pub kind: String,
    pub location: Location,
    pub container: Option<String>,
}

/// Parameters of a request, filled in by the supervisor that owns the document texts.
#[derive(Debug)]
pub enum Params {
    Raw(Value),
    /// `textDocument` and `position` for a byte point of `path`, plus the fields of `extra`.
    At {
        path: PathBuf,
        point: Point,
        extra: Value,
    },
    /// `textDocument` for `path`, plus the fields of `extra`.
    Doc {
        path: PathBuf,
        extra: Value,
    },
}

enum Cmd {
    Sync(DocSync),
    Request {
        id: i64,
        method: String,
        params: Params,
        reply: Sender<Result<Value>>,
    },
    Cancel(i64),
    Incoming {
        generation: u64,
        msg: Value,
    },
    Exited {
        generation: u64,
        error: Option<String>,
    },
    Shutdown,
}

#[derive(Clone, Debug, Default)]
struct SlotStatus {
    state: &'static str,
    restarts: u32,
    last_error: Option<String>,
    encoding: Encoding,
}

struct Slot {
    spec: ServerSpec,
    tx: Mutex<Option<Sender<Cmd>>>,
    thread: Mutex<Option<JoinHandle<()>>>,
    status: Mutex<SlotStatus>,
    pending: AtomicU32,
    next_id: AtomicI64,
}

struct Shared {
    root: PathBuf,
    timeout: Duration,
    max_restarts: u32,
    events: Arc<dyn LspEvents>,
    language_of: LanguageOf,
    /// Last synced text of each open document, to convert positions in answers.
    texts: RwLock<FxHashMap<PathBuf, Rope>>,
}

fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// All configured language servers.
pub struct LspManager {
    shared: Arc<Shared>,
    slots: Vec<Arc<Slot>>,
    by_language: FxHashMap<String, usize>,
    doc_slot: Mutex<FxHashMap<DocKey, usize>>,
}

impl LspManager {
    pub fn new(config: LspConfig, events: Arc<dyn LspEvents>) -> Self {
        let mut by_language = FxHashMap::default();
        let slots = config
            .servers
            .into_iter()
            .enumerate()
            .map(|(i, spec)| {
                by_language.insert(spec.language.clone(), i);
                Arc::new(Slot {
                    spec,
                    tx: Mutex::new(None),
                    thread: Mutex::new(None),
                    status: Mutex::new(SlotStatus {
                        state: "stopped",
                        ..SlotStatus::default()
                    }),
                    pending: AtomicU32::new(0),
                    next_id: AtomicI64::new(1),
                })
            })
            .collect();
        Self {
            shared: Arc::new(Shared {
                root: config.root,
                timeout: config.timeout,
                max_restarts: config.max_restarts,
                events,
                language_of: config.language_of,
                texts: RwLock::new(FxHashMap::default()),
            }),
            slots,
            by_language,
            doc_slot: Mutex::new(FxHashMap::default()),
        }
    }

    pub fn has_language(&self, language: &str) -> bool {
        self.by_language.contains_key(language)
    }

    /// Forwards document changes to the servers of their languages (starting them lazily).
    /// Only channel sends: cheap enough for the input path.
    pub fn sync(&self, events: Vec<DocSync>) {
        let mut doc_slot = lock(&self.doc_slot);
        for ev in events {
            let slot = match &ev {
                DocSync::Open { doc, language, .. } => {
                    let Some(&i) = self.by_language.get(language) else {
                        continue;
                    };
                    doc_slot.insert(*doc, i);
                    i
                }
                DocSync::Change { doc, .. } | DocSync::Save { doc } => match doc_slot.get(doc) {
                    Some(&i) => i,
                    None => continue,
                },
                DocSync::Close { doc } => match doc_slot.remove(doc) {
                    Some(i) => i,
                    None => continue,
                },
            };
            self.send(slot, Cmd::Sync(ev));
        }
    }

    fn send(&self, slot: usize, cmd: Cmd) -> bool {
        let Some(s) = self.slots.get(slot) else {
            return false;
        };
        let mut tx = lock(&s.tx);
        if tx.is_none() {
            let (stx, srx) = mpsc::channel();
            let sup = Supervisor::new(Arc::clone(s), Arc::clone(&self.shared), srx, stx.clone());
            let handle = thread::Builder::new()
                .name(format!("pb-lsp-{}", s.spec.language))
                .spawn(move || sup.run());
            match handle {
                Ok(h) => *lock(&s.thread) = Some(h),
                Err(e) => {
                    log::error!("cannot start the {} server thread: {e}", s.spec.language);
                    return false;
                }
            }
            *tx = Some(stx);
        }
        tx.as_ref().is_some_and(|t| t.send(cmd).is_ok())
    }

    fn slot_for_path(&self, path: &Path) -> Option<usize> {
        let language = (self.shared.language_of)(path)?;
        self.by_language.get(&language).copied()
    }

    /// Sends a request to the server of `slot` and waits for the answer, at most the
    /// configured timeout.
    fn request(&self, slot: usize, method: &str, params: Params) -> Result<Value> {
        let s = &self.slots[slot];
        let id = s.next_id.fetch_add(1, Ordering::Relaxed);
        let (tx, rx) = mpsc::channel();
        s.pending.fetch_add(1, Ordering::Relaxed);
        let sent = self.send(
            slot,
            Cmd::Request {
                id,
                method: method.to_owned(),
                params,
                reply: tx,
            },
        );
        let result = if sent {
            rx.recv_timeout(self.shared.timeout)
        } else {
            Err(RecvTimeoutError::Disconnected)
        };
        s.pending.fetch_sub(1, Ordering::Relaxed);
        match result {
            Ok(r) => r,
            Err(RecvTimeoutError::Timeout) => {
                self.send(slot, Cmd::Cancel(id));
                bail!(
                    "{} did not answer {method} within {} ms",
                    s.spec.command,
                    self.shared.timeout.as_millis()
                )
            }
            Err(RecvTimeoutError::Disconnected) => bail!("{} is not running", s.spec.command),
        }
    }

    /// A request about `path` passed through as is (plugins): `None` when no server covers it.
    pub fn raw_request(&self, path: &Path, method: &str, params: Value) -> Option<Result<Value>> {
        let slot = self.slot_for_path(path)?;
        Some(self.request(slot, method, Params::Raw(params)))
    }

    /// The position encoding the server covering `path` uses (for raw requests).
    pub fn encoding_for(&self, path: &Path) -> Option<Encoding> {
        let slot = self.slot_for_path(path)?;
        Some(lock(&self.slots[slot].status).encoding)
    }

    /// `textDocument/definition`, `typeDefinition`, `implementation` or `references` at a
    /// byte point.
    pub fn locations(
        &self,
        method: &str,
        path: &Path,
        point: Point,
    ) -> Option<Result<Vec<Location>>> {
        let slot = self.slot_for_path(path)?;
        let extra = if method == "textDocument/references" {
            json!({ "context": { "includeDeclaration": false } })
        } else {
            json!({})
        };
        let answer = self.request(
            slot,
            method,
            Params::At {
                path: path.to_path_buf(),
                point,
                extra,
            },
        );
        Some(answer.map(|v| self.parse_locations(slot, &v)))
    }

    pub fn document_symbols(&self, path: &Path) -> Option<Result<Vec<Symbol>>> {
        let slot = self.slot_for_path(path)?;
        let answer = self.request(
            slot,
            "textDocument/documentSymbol",
            Params::Doc {
                path: path.to_path_buf(),
                extra: json!({}),
            },
        );
        Some(answer.map(|v| self.parse_symbols(slot, &v, Some(path))))
    }

    pub fn hover(&self, path: &Path, point: Point) -> Option<Result<Vec<String>>> {
        let slot = self.slot_for_path(path)?;
        let answer = self.request(
            slot,
            "textDocument/hover",
            Params::At {
                path: path.to_path_buf(),
                point,
                extra: json!({}),
            },
        );
        Some(answer.map(|v| hover_lines(&v)))
    }

    /// `workspace/symbol` from every running server; `None` when none runs.
    pub fn workspace_symbols(&self, query: &str) -> Option<Result<Vec<Symbol>>> {
        let running: Vec<usize> = (0..self.slots.len())
            .filter(|&i| lock(&self.slots[i].status).state == "running")
            .collect();
        if running.is_empty() {
            return None;
        }
        let mut out = Vec::new();
        let mut last_err = None;
        for slot in running {
            match self.request(
                slot,
                "workspace/symbol",
                Params::Raw(json!({ "query": query })),
            ) {
                Ok(v) => out.extend(self.parse_symbols(slot, &v, None)),
                Err(e) => last_err = Some(e),
            }
        }
        match last_err {
            Some(e) if out.is_empty() => Some(Err(e)),
            _ => Some(Ok(out)),
        }
    }

    pub fn status(&self) -> Vec<LspStatusReport> {
        self.slots
            .iter()
            .map(|s| {
                let st = lock(&s.status).clone();
                LspStatusReport {
                    language: s.spec.language.clone(),
                    command: s.spec.command.clone(),
                    state: st.state.to_owned(),
                    restarts: st.restarts,
                    pending_requests: s.pending.load(Ordering::Relaxed),
                    last_error: st.last_error,
                }
            })
            .collect()
    }

    /// Stops every server (politely, then by force) and waits for the supervisors.
    pub fn shutdown(&self) {
        for (i, s) in self.slots.iter().enumerate() {
            if lock(&s.tx).is_some() {
                self.send(i, Cmd::Shutdown);
            }
        }
        for s in &self.slots {
            lock(&s.tx).take();
            if let Some(h) = lock(&s.thread).take() {
                let _ = h.join();
            }
        }
    }

    /// Text to convert a path's positions with: the open document's, else the file's.
    fn rope_for(&self, path: &Path, cache: &mut FxHashMap<PathBuf, Option<Rope>>) -> Option<Rope> {
        if let Some(r) = self
            .shared
            .texts
            .read()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .get(path)
        {
            return Some(r.clone());
        }
        cache
            .entry(path.to_path_buf())
            .or_insert_with(|| {
                std::fs::read_to_string(path)
                    .ok()
                    .map(|t| Rope::from(t.as_str()))
            })
            .clone()
    }

    fn location(
        &self,
        enc: Encoding,
        uri: &str,
        range: &Value,
        cache: &mut FxHashMap<PathBuf, Option<Rope>>,
    ) -> Option<Location> {
        let path = uri_to_path(uri)?;
        let rope = self.rope_for(&path, cache);
        let point = |key: &str| -> Option<Point> {
            let pos = range.get(key)?;
            match &rope {
                Some(r) => enc.from_lsp(r, pos),
                None => Some(Point::new(
                    u32::try_from(pos.get("line")?.as_u64()?).ok()?,
                    u32::try_from(pos.get("character")?.as_u64()?).ok()?,
                )),
            }
        };
        Some(Location {
            start: point("start")?,
            end: point("end")?,
            path,
        })
    }

    fn parse_locations(&self, slot: usize, v: &Value) -> Vec<Location> {
        let enc = lock(&self.slots[slot].status).encoding;
        let mut cache = FxHashMap::default();
        let items: Vec<&Value> = match v {
            Value::Array(a) => a.iter().collect(),
            Value::Object(_) => vec![v],
            _ => Vec::new(),
        };
        items
            .into_iter()
            .filter_map(|item| {
                if let Some(uri) = item.get("targetUri").and_then(Value::as_str) {
                    let range = item
                        .get("targetSelectionRange")
                        .or_else(|| item.get("targetRange"))?;
                    self.location(enc, uri, range, &mut cache)
                } else {
                    let uri = item.get("uri")?.as_str()?;
                    self.location(enc, uri, item.get("range")?, &mut cache)
                }
            })
            .collect()
    }

    fn parse_symbols(&self, slot: usize, v: &Value, doc: Option<&Path>) -> Vec<Symbol> {
        let enc = lock(&self.slots[slot].status).encoding;
        let mut cache = FxHashMap::default();
        let mut out = Vec::new();
        let Some(items) = v.as_array() else {
            return out;
        };
        fn walk(
            mgr: &LspManager,
            enc: Encoding,
            item: &Value,
            container: Option<&str>,
            doc: Option<&Path>,
            cache: &mut FxHashMap<PathBuf, Option<Rope>>,
            out: &mut Vec<Symbol>,
        ) {
            let Some(name) = item.get("name").and_then(Value::as_str) else {
                return;
            };
            let kind = symbol_kind(item.get("kind").and_then(Value::as_u64).unwrap_or(0));
            let location = if let Some(loc) = item.get("location") {
                // SymbolInformation / WorkspaceSymbol (whose range may be missing).
                let uri = loc.get("uri").and_then(Value::as_str).unwrap_or_default();
                let zero = json!({"start":{"line":0,"character":0},"end":{"line":0,"character":0}});
                mgr.location(enc, uri, loc.get("range").unwrap_or(&zero), cache)
            } else {
                // DocumentSymbol: in `doc`.
                let range = item.get("selectionRange").or_else(|| item.get("range"));
                match (doc, range) {
                    (Some(d), Some(r)) => mgr.location(enc, &path_to_uri(d), r, cache),
                    _ => None,
                }
            };
            if let Some(location) = location {
                out.push(Symbol {
                    name: name.to_owned(),
                    kind: kind.to_owned(),
                    location,
                    container: item
                        .get("containerName")
                        .and_then(Value::as_str)
                        .or(container)
                        .map(str::to_owned),
                });
            }
            if let Some(children) = item.get("children").and_then(Value::as_array) {
                for c in children {
                    walk(mgr, enc, c, Some(name), doc, cache, out);
                }
            }
        }
        for item in items {
            walk(self, enc, item, None, doc, &mut cache, &mut out);
        }
        out
    }
}

impl Drop for LspManager {
    fn drop(&mut self) {
        self.shutdown();
    }
}

/// LSP `SymbolKind` as the index names kinds.
fn symbol_kind(k: u64) -> &'static str {
    match k {
        2..=4 => "module",
        5 | 10 | 23 => "class",
        6 | 9 => "method",
        11 => "interface",
        12 => "function",
        13 | 14 => "constant",
        22 => "variant",
        _ => "other",
    }
}

/// Hover contents as lines.
pub fn hover_lines(v: &Value) -> Vec<String> {
    fn text_of(c: &Value) -> String {
        match c {
            Value::String(s) => s.clone(),
            Value::Object(o) => o
                .get("value")
                .and_then(Value::as_str)
                .unwrap_or_default()
                .to_owned(),
            Value::Array(a) => a.iter().map(text_of).collect::<Vec<_>>().join("\n\n"),
            _ => String::new(),
        }
    }
    let text = v.get("contents").map(text_of).unwrap_or_default();
    let lines: Vec<String> = text.lines().map(str::to_owned).collect();
    let start = lines
        .iter()
        .position(|l| !l.trim().is_empty())
        .unwrap_or(lines.len());
    let end = lines
        .iter()
        .rposition(|l| !l.trim().is_empty())
        .map_or(start, |i| i + 1);
    lines[start..end].to_vec()
}

/// A document as the server has it.
struct ServerDoc {
    path: PathBuf,
    language: String,
    snapshot: BufferSnapshot,
    version: i32,
    /// Recent versions, to read diagnostics computed for one of them.
    history: VecDeque<(i32, BufferSnapshot)>,
}

#[derive(Clone, Copy, Debug)]
struct Caps {
    encoding: Encoding,
    /// 0 none, 1 full text, 2 incremental.
    change: u8,
    open_close: bool,
    /// `Some(include_text)` when the server wants `didSave`.
    save: Option<bool>,
}

type Pending = Arc<Mutex<FxHashMap<i64, Sender<Result<Value>>>>>;

/// A server process that is killed and reaped when dropped, on every path out of
/// [`Supervisor::spawn`] and after: `std::process::Child` does neither on drop, so an early
/// return would leave the server running and then a zombie.
struct ChildGuard(Child);

impl Drop for ChildGuard {
    fn drop(&mut self) {
        if !matches!(self.0.try_wait(), Ok(Some(_))) {
            let _ = self.0.kill();
        }
        let _ = self.0.wait();
    }
}

struct Proc {
    child: ChildGuard,
    stdin: BufWriter<ChildStdin>,
    pending: Pending,
    caps: Caps,
    started: Instant,
    root: PathBuf,
}

/// Restarts allowed in a row; a server that ran this long counts as healthy again.
const HEALTHY_RUN: Duration = Duration::from_secs(60);
const HISTORY: usize = 16;

struct Supervisor {
    slot: Arc<Slot>,
    shared: Arc<Shared>,
    rx: Receiver<Cmd>,
    tx: Sender<Cmd>,
    docs: FxHashMap<DocKey, ServerDoc>,
    proc: Option<Proc>,
    generation: u64,
    failures: u32,
    restart_at: Option<Instant>,
    failed: bool,
    /// Server-side request ids we answer with.
    own_id: i64,
}

impl Supervisor {
    fn new(slot: Arc<Slot>, shared: Arc<Shared>, rx: Receiver<Cmd>, tx: Sender<Cmd>) -> Self {
        Self {
            slot,
            shared,
            rx,
            tx,
            docs: FxHashMap::default(),
            proc: None,
            generation: 0,
            failures: 0,
            restart_at: None,
            failed: false,
            own_id: -1,
        }
    }

    fn lang(&self) -> &str {
        &self.slot.spec.language
    }

    fn source(&self) -> String {
        format!("lsp:{}", self.slot.spec.language)
    }

    fn set_state(&self, state: &'static str, error: Option<String>) {
        let mut st = lock(&self.slot.status);
        st.state = state;
        if error.is_some() {
            st.last_error = error;
        }
    }

    fn run(mut self) {
        loop {
            let cmd = match self.restart_at {
                Some(at) => match self
                    .rx
                    .recv_timeout(at.saturating_duration_since(Instant::now()))
                {
                    Ok(c) => c,
                    Err(RecvTimeoutError::Timeout) => {
                        self.restart_at = None;
                        if !self.docs.is_empty() {
                            self.start();
                        } else {
                            self.set_state("stopped", None);
                        }
                        continue;
                    }
                    Err(RecvTimeoutError::Disconnected) => break,
                },
                None => match self.rx.recv() {
                    Ok(c) => c,
                    Err(_) => break,
                },
            };
            match cmd {
                Cmd::Shutdown => break,
                Cmd::Sync(ev) => self.on_sync(ev),
                Cmd::Request {
                    id,
                    method,
                    params,
                    reply,
                } => self.on_request(id, &method, params, reply),
                Cmd::Cancel(id) => {
                    if let Some(p) = &mut self.proc
                        && lock(&p.pending).remove(&id).is_some()
                    {
                        let _ = write_message(
                            &mut p.stdin,
                            &json!({"jsonrpc":"2.0","method":"$/cancelRequest","params":{"id":id}}),
                        );
                    }
                }
                Cmd::Incoming { generation, msg } => {
                    if generation == self.generation {
                        self.on_incoming(&msg);
                    }
                }
                Cmd::Exited { generation, error } => {
                    if generation == self.generation && self.proc.is_some() {
                        self.on_exit(error);
                    }
                }
            }
        }
        self.stop();
    }

    fn may_start(&self) -> bool {
        self.proc.is_none() && !self.failed && self.restart_at.is_none()
    }

    fn on_sync(&mut self, ev: DocSync) {
        match ev {
            DocSync::Open {
                doc,
                path,
                language,
                snapshot,
            } => {
                self.set_text(&path, &snapshot);
                let d = ServerDoc {
                    path,
                    language,
                    snapshot,
                    version: 0,
                    history: VecDeque::new(),
                };
                self.docs.insert(doc, d);
                if self.may_start() {
                    self.start();
                } else if self.proc.is_some() {
                    self.send_open(doc);
                }
            }
            DocSync::Change { doc, snapshot } => {
                let Some(d) = self.docs.get(&doc) else { return };
                let path = d.path.clone();
                self.set_text(&path, &snapshot);
                if self.proc.is_some() {
                    self.send_change(doc, snapshot);
                } else if let Some(d) = self.docs.get_mut(&doc) {
                    d.snapshot = snapshot;
                }
            }
            DocSync::Save { doc } => {
                let Some(p) = &mut self.proc else { return };
                let (Some(include_text), Some(d)) = (p.caps.save, self.docs.get(&doc)) else {
                    return;
                };
                let mut params = json!({ "textDocument": { "uri": path_to_uri(&d.path) } });
                if include_text {
                    params["text"] = Value::String(d.snapshot.text());
                }
                let _ = notify(&mut p.stdin, "textDocument/didSave", params);
            }
            DocSync::Close { doc } => {
                let Some(d) = self.docs.remove(&doc) else {
                    return;
                };
                self.shared
                    .texts
                    .write()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .remove(&d.path);
                if let Some(p) = &mut self.proc
                    && p.caps.open_close
                {
                    let _ = notify(
                        &mut p.stdin,
                        "textDocument/didClose",
                        json!({ "textDocument": { "uri": path_to_uri(&d.path) } }),
                    );
                }
            }
        }
    }

    fn set_text(&self, path: &Path, snapshot: &BufferSnapshot) {
        self.shared
            .texts
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .insert(path.to_path_buf(), snapshot.as_rope().clone());
    }

    fn send_open(&mut self, doc: DocKey) {
        let Some(p) = &mut self.proc else { return };
        let Some(d) = self.docs.get_mut(&doc) else {
            return;
        };
        d.version += 1;
        d.history.clear();
        d.history.push_back((d.version, d.snapshot.clone()));
        if p.caps.open_close {
            let _ = notify(
                &mut p.stdin,
                "textDocument/didOpen",
                json!({ "textDocument": {
                    "uri": path_to_uri(&d.path),
                    "languageId": d.language,
                    "version": d.version,
                    "text": d.snapshot.text(),
                }}),
            );
        }
    }

    /// Sends what changed since the server's copy: each edit, last first, so every range is
    /// in the text the server has when it applies it (LSP applies changes in order).
    fn send_change(&mut self, doc: DocKey, snapshot: BufferSnapshot) {
        let Some(p) = &mut self.proc else { return };
        let Some(d) = self.docs.get_mut(&doc) else {
            return;
        };
        let old = std::mem::replace(&mut d.snapshot, snapshot);
        let new = &d.snapshot;
        if old.version() == new.version() || p.caps.change == 0 {
            return;
        }
        let changes = content_changes(&old, new, p.caps.encoding, p.caps.change == 1);
        d.version += 1;
        d.history.push_back((d.version, d.snapshot.clone()));
        while d.history.len() > HISTORY {
            d.history.pop_front();
        }
        let _ = notify(
            &mut p.stdin,
            "textDocument/didChange",
            json!({
                "textDocument": { "uri": path_to_uri(&d.path), "version": d.version },
                "contentChanges": changes,
            }),
        );
    }

    fn on_request(&mut self, id: i64, method: &str, params: Params, reply: Sender<Result<Value>>) {
        if self.may_start() {
            self.start();
        }
        if self.failed {
            let err = lock(&self.slot.status).last_error.clone();
            let _ = reply.send(Err(anyhow!(
                "{} has stopped{}",
                self.slot.spec.command,
                err.map(|e| format!(": {e}")).unwrap_or_default()
            )));
            return;
        }
        let Some(p) = &mut self.proc else {
            let _ = reply.send(Err(anyhow!("{} is restarting", self.slot.spec.command)));
            return;
        };
        let enc = p.caps.encoding;
        let params = match params {
            Params::Raw(v) => v,
            Params::Doc { path, extra } => {
                let mut v = json!({ "textDocument": { "uri": path_to_uri(&path) } });
                merge(&mut v, extra);
                v
            }
            Params::At { path, point, extra } => {
                let rope = self
                    .docs
                    .values()
                    .find(|d| d.path == path)
                    .map(|d| d.snapshot.as_rope().clone())
                    .or_else(|| {
                        std::fs::read_to_string(&path)
                            .ok()
                            .map(|t| Rope::from(t.as_str()))
                    });
                let position = match &rope {
                    Some(r) => enc.to_lsp(r, point),
                    None => json!({ "line": point.row, "character": point.column }),
                };
                let mut v =
                    json!({ "textDocument": { "uri": path_to_uri(&path) }, "position": position });
                merge(&mut v, extra);
                v
            }
        };
        lock(&p.pending).insert(id, reply);
        let msg = json!({ "jsonrpc": "2.0", "id": id, "method": method, "params": params });
        if let Err(e) = write_message(&mut p.stdin, &msg)
            && let Some(r) = lock(&p.pending).remove(&id)
        {
            let _ = r.send(Err(anyhow!(
                "cannot write to {}: {e}",
                self.slot.spec.command
            )));
        }
    }

    /// Requests and notifications from the server.
    fn on_incoming(&mut self, msg: &Value) {
        let Some(method) = msg.get("method").and_then(Value::as_str) else {
            return;
        };
        let params = msg.get("params").cloned().unwrap_or(Value::Null);
        if let Some(id) = msg.get("id").cloned() {
            let result: Result<Value, (i64, String)> = match method {
                "workspace/configuration" => Ok(Value::Array(
                    params
                        .get("items")
                        .and_then(Value::as_array)
                        .map(|items| {
                            items
                                .iter()
                                .map(|i| self.setting(i.get("section").and_then(Value::as_str)))
                                .collect()
                        })
                        .unwrap_or_default(),
                )),
                "workspace/workspaceFolders" => {
                    let root = self
                        .proc
                        .as_ref()
                        .map_or(self.shared.root.clone(), |p| p.root.clone());
                    Ok(
                        json!([{ "uri": path_to_uri(&root), "name": root.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default() }]),
                    )
                }
                "window/workDoneProgress/create"
                | "client/registerCapability"
                | "client/unregisterCapability"
                | "workspace/diagnostic/refresh"
                | "workspace/semanticTokens/refresh"
                | "workspace/inlayHint/refresh"
                | "workspace/codeLens/refresh" => Ok(Value::Null),
                "window/showMessageRequest" => {
                    self.message_from(&params, true);
                    Ok(Value::Null)
                }
                // Edits from servers are a plugin feature: the core does not apply them.
                "workspace/applyEdit" => Ok(json!({
                    "applied": false,
                    "failureReason": "pilobolus core does not apply server edits",
                })),
                _ => Err((-32601, format!("{method} is not supported"))),
            };
            let reply = match result {
                Ok(r) => json!({ "jsonrpc": "2.0", "id": id, "result": r }),
                Err((code, message)) => {
                    json!({ "jsonrpc": "2.0", "id": id, "error": { "code": code, "message": message } })
                }
            };
            if let Some(p) = &mut self.proc {
                let _ = write_message(&mut p.stdin, &reply);
            }
            return;
        }
        match method {
            "textDocument/publishDiagnostics" => self.on_diagnostics(&params),
            "window/showMessage" => self.message_from(&params, true),
            "window/logMessage" => self.message_from(&params, false),
            _ => {}
        }
    }

    fn setting(&self, section: Option<&str>) -> Value {
        let Some(settings) = &self.slot.spec.settings else {
            return Value::Null;
        };
        let Some(section) = section.filter(|s| !s.is_empty()) else {
            return settings.clone();
        };
        let mut v = settings;
        for part in section.split('.') {
            match v.get(part) {
                Some(x) => v = x,
                None => return settings.get(section).cloned().unwrap_or(Value::Null),
            }
        }
        v.clone()
    }

    fn message_from(&self, params: &Value, show: bool) {
        let level = match params.get("type").and_then(Value::as_u64) {
            Some(1) => MessageLevel::Error,
            Some(2) => MessageLevel::Warning,
            Some(3) => MessageLevel::Info,
            _ => MessageLevel::Log,
        };
        let text = params
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or_default();
        self.shared
            .events
            .message(level, &self.source(), text, show);
    }

    fn on_diagnostics(&self, params: &Value) {
        let Some(path) = params
            .get("uri")
            .and_then(Value::as_str)
            .and_then(uri_to_path)
        else {
            return;
        };
        let enc = self
            .proc
            .as_ref()
            .map_or(Encoding::Utf16, |p| p.caps.encoding);
        let version = params.get("version").and_then(Value::as_i64);
        let open = self.docs.values().find(|d| d.path == path);
        let basis = open.map(|d| {
            version
                .and_then(|v| d.history.iter().find(|(hv, _)| i64::from(*hv) == v))
                .map_or_else(|| d.snapshot.clone(), |(_, s)| s.clone())
        });
        let disk;
        let rope = match &basis {
            Some(s) => s.as_rope(),
            None => {
                disk = std::fs::read_to_string(&path)
                    .map(|t| Rope::from(t.as_str()))
                    .unwrap_or_default();
                &disk
            }
        };
        let items = params
            .get("diagnostics")
            .and_then(Value::as_array)
            .map(|ds| {
                ds.iter()
                    .filter_map(|d| {
                        let range = d.get("range")?;
                        Some(Diagnostic {
                            start: enc.from_lsp(rope, range.get("start")?)?,
                            end: enc.from_lsp(rope, range.get("end")?)?,
                            severity: match d.get("severity").and_then(Value::as_u64) {
                                Some(2) => Severity::Warning,
                                Some(3) => Severity::Info,
                                Some(4) => Severity::Hint,
                                _ => Severity::Error,
                            },
                            message: d
                                .get("message")
                                .and_then(Value::as_str)
                                .unwrap_or_default()
                                .to_owned(),
                            source: d.get("source").and_then(Value::as_str).map(str::to_owned),
                            code: d.get("code").map(|c| match c {
                                Value::String(s) => s.clone(),
                                other => other.to_string(),
                            }),
                        })
                    })
                    .collect()
            })
            .unwrap_or_default();
        self.shared
            .events
            .diagnostics(self.lang(), FileDiagnostics { path, basis, items });
    }

    /// The root of the server: the nearest ancestor of an open file holding a root marker,
    /// not above the workspace root; else the workspace root.
    fn find_root(&self) -> PathBuf {
        let ws = &self.shared.root;
        let Some(first) = self.docs.values().map(|d| &d.path).min() else {
            return ws.clone();
        };
        for dir in first.ancestors().skip(1) {
            if !dir.starts_with(ws) {
                break;
            }
            if self
                .slot
                .spec
                .root_markers
                .iter()
                .any(|m| dir.join(m).exists())
            {
                return dir.to_path_buf();
            }
        }
        ws.clone()
    }

    fn start(&mut self) {
        self.generation += 1;
        self.set_state("starting", None);
        match self.spawn() {
            Ok(proc) => {
                self.proc = Some(proc);
                let keys: Vec<DocKey> = self.docs.keys().copied().collect();
                for k in keys {
                    self.send_open(k);
                }
                self.set_state("running", None);
                if self.failures > 0 {
                    let text = format!("{} restarted", self.slot.spec.command);
                    self.shared
                        .events
                        .message(MessageLevel::Info, &self.source(), &text, false);
                }
            }
            Err(e) => {
                let not_found = e
                    .downcast_ref::<std::io::Error>()
                    .is_some_and(|io| io.kind() == std::io::ErrorKind::NotFound);
                let text = format!("{}: {e:#}", self.slot.spec.command);
                if not_found {
                    self.give_up(format!(
                        "{} is not installed (not found in PATH)",
                        self.slot.spec.command
                    ));
                } else {
                    self.failed_once(text);
                }
            }
        }
    }

    fn spawn(&mut self) -> Result<Proc> {
        let spec = &self.slot.spec;
        let root = self.find_root();
        let mut child = ChildGuard(
            Command::new(&spec.command)
                .args(&spec.args)
                .current_dir(&root)
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .stderr(Stdio::piped())
                .spawn()
                .map_err(anyhow::Error::from)?,
        );
        let stdout = child.0.stdout.take().context("no stdout")?;
        let stderr = child.0.stderr.take().context("no stderr")?;
        let stdin = BufWriter::new(child.0.stdin.take().context("no stdin")?);
        let pending: Pending = Arc::new(Mutex::new(FxHashMap::default()));
        let generation = self.generation;
        {
            let pending = Arc::clone(&pending);
            let tx = self.tx.clone();
            let name = format!("pb-lsp-{}-read", spec.language);
            thread::Builder::new().name(name).spawn(move || {
                let mut r = BufReader::new(stdout);
                let error = loop {
                    match read_message(&mut r) {
                        Ok(Some(msg)) => {
                            let is_response = msg.get("method").is_none();
                            if is_response {
                                let Some(id) = msg.get("id").and_then(Value::as_i64) else {
                                    continue;
                                };
                                let Some(reply) = lock(&pending).remove(&id) else {
                                    continue;
                                };
                                let result = match msg.get("error") {
                                    Some(e) => Err(anyhow!(
                                        "{}",
                                        e.get("message").and_then(Value::as_str).unwrap_or("error")
                                    )),
                                    None => Ok(msg.get("result").cloned().unwrap_or(Value::Null)),
                                };
                                let _ = reply.send(result);
                            } else if tx.send(Cmd::Incoming { generation, msg }).is_err() {
                                return;
                            }
                        }
                        Ok(None) => break None,
                        Err(e) => break Some(format!("{e:#}")),
                    }
                };
                // Nobody will answer these now (initialize included).
                for (_, r) in lock(&pending).drain() {
                    let _ = r.send(Err(anyhow!("the server exited")));
                }
                let _ = tx.send(Cmd::Exited { generation, error });
            })?;
        }
        {
            let lang = spec.language.clone();
            thread::Builder::new()
                .name(format!("pb-lsp-{}-err", spec.language))
                .spawn(move || {
                    let mut r = BufReader::new(stderr);
                    let mut buf = Vec::new();
                    let mut chunk = [0u8; 4096];
                    while let Ok(n) = r.read(&mut chunk) {
                        if n == 0 {
                            break;
                        }
                        buf.extend_from_slice(&chunk[..n]);
                        while let Some(i) = buf.iter().position(|&b| b == b'\n') {
                            let line: Vec<u8> = buf.drain(..=i).collect();
                            log::debug!(
                                "lsp:{lang} stderr: {}",
                                String::from_utf8_lossy(&line).trim_end()
                            );
                        }
                    }
                })?;
        }
        let mut proc = Proc {
            child,
            stdin,
            pending,
            caps: Caps {
                encoding: Encoding::Utf16,
                change: 2,
                open_close: true,
                save: None,
            },
            started: Instant::now(),
            root: root.clone(),
        };
        // initialize, waiting here: commands queue meanwhile, and callers time out on their own.
        let (tx, rx) = mpsc::channel();
        let init_id = self.own_id;
        self.own_id -= 1;
        lock(&proc.pending).insert(init_id, tx);
        let root_uri = path_to_uri(&root);
        let params = json!({
            "processId": std::process::id(),
            "clientInfo": { "name": "pilobolus", "version": env!("CARGO_PKG_VERSION") },
            "rootUri": root_uri,
            "rootPath": root,
            "workspaceFolders": [{ "uri": root_uri, "name": root.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default() }],
            "initializationOptions": spec.init_options.clone().unwrap_or(Value::Null),
            "capabilities": client_capabilities(),
        });
        write_message(
            &mut proc.stdin,
            &json!({ "jsonrpc": "2.0", "id": init_id, "method": "initialize", "params": params }),
        )?;
        let init_timeout = self.shared.timeout.max(Duration::from_secs(10));
        // Every early return drops `proc`, which kills and reaps the server.
        let result = match rx.recv_timeout(init_timeout) {
            Ok(r) => r?,
            Err(_) => bail!(
                "no answer to initialize within {} s",
                init_timeout.as_secs()
            ),
        };
        proc.caps = parse_caps(result.get("capabilities").unwrap_or(&Value::Null));
        lock(&self.slot.status).encoding = proc.caps.encoding;
        notify(&mut proc.stdin, "initialized", json!({}))?;
        log::info!(
            "lsp:{} started {} in {} ({:?})",
            spec.language,
            spec.command,
            root.display(),
            proc.caps
        );
        Ok(proc)
    }

    fn on_exit(&mut self, error: Option<String>) {
        let Some(mut p) = self.proc.take() else {
            return;
        };
        // Dropping `p` (below, before any restart) kills it if it still runs, and reaps it.
        let status = p.child.0.try_wait().ok().flatten();
        for (_, r) in lock(&p.pending).drain() {
            let _ = r.send(Err(anyhow!("{} exited", self.slot.spec.command)));
        }
        if p.started.elapsed() >= HEALTHY_RUN {
            self.failures = 0;
        }
        drop(p);
        let text = format!(
            "{} exited{}{}",
            self.slot.spec.command,
            status.map(|s| format!(" ({s})")).unwrap_or_default(),
            error.map(|e| format!(": {e}")).unwrap_or_default()
        );
        self.failed_once(text);
    }

    /// Records a failure and schedules a restart, or gives up after `max_restarts`.
    fn failed_once(&mut self, text: String) {
        self.failures += 1;
        if self.failures > self.shared.max_restarts {
            self.give_up(format!(
                "{text}; stopped after {} restarts",
                self.shared.max_restarts
            ));
            return;
        }
        lock(&self.slot.status).restarts += 1;
        let backoff = Duration::from_millis(250)
            .saturating_mul(1 << (self.failures - 1).min(7))
            .min(Duration::from_secs(30));
        self.restart_at = Some(Instant::now() + backoff);
        self.set_state("restarting", Some(text.clone()));
        self.shared.events.message(
            MessageLevel::Warning,
            &self.source(),
            &format!("{text}; restarting in {} ms", backoff.as_millis()),
            false,
        );
    }

    fn give_up(&mut self, text: String) {
        self.failed = true;
        self.restart_at = None;
        self.set_state("failed", Some(text.clone()));
        self.shared
            .events
            .message(MessageLevel::Error, &self.source(), &text, true);
    }

    fn stop(&mut self) {
        let Some(mut p) = self.proc.take() else {
            self.set_state("stopped", None);
            return;
        };
        let (tx, rx) = mpsc::channel();
        let id = self.own_id;
        lock(&p.pending).insert(id, tx);
        if write_message(
            &mut p.stdin,
            &json!({"jsonrpc":"2.0","id":id,"method":"shutdown"}),
        )
        .is_ok()
        {
            let _ = rx.recv_timeout(Duration::from_millis(500));
            let _ = notify(&mut p.stdin, "exit", Value::Null);
        }
        drop(p.stdin);
        let deadline = Instant::now() + Duration::from_millis(500);
        loop {
            // Past the deadline, dropping `p` kills and reaps it.
            match p.child.0.try_wait() {
                Ok(None) if Instant::now() < deadline => thread::sleep(Duration::from_millis(5)),
                _ => break,
            }
        }
        for (_, r) in lock(&p.pending).drain() {
            let _ = r.send(Err(anyhow!("{} stopped", self.slot.spec.command)));
        }
        self.set_state("stopped", None);
    }
}

/// `contentChanges` taking a server from `old` to `new`: each edit, last first, so every
/// range is in the text the server has when it applies it (LSP applies them in order).
pub fn content_changes(
    old: &BufferSnapshot,
    new: &BufferSnapshot,
    enc: Encoding,
    full: bool,
) -> Vec<Value> {
    let edits: Vec<text::Edit<usize>> = if full || old.version().changed_since(new.version()) {
        Vec::new()
    } else {
        new.edits_since::<usize>(old.version()).collect()
    };
    if edits.is_empty() || edits.len() > 256 {
        return vec![json!({ "text": new.text() })];
    }
    let old_rope = old.as_rope();
    let new_rope = new.as_rope();
    edits
        .iter()
        .rev()
        .map(|e| {
            let start = enc.to_lsp(old_rope, old_rope.offset_to_point(e.old.start));
            let end = enc.to_lsp(old_rope, old_rope.offset_to_point(e.old.end));
            let text: String = new_rope.chunks_in_range(e.new.clone()).collect();
            json!({ "range": { "start": start, "end": end }, "text": text })
        })
        .collect()
}

fn notify(w: &mut BufWriter<ChildStdin>, method: &str, params: Value) -> Result<()> {
    let mut msg = json!({ "jsonrpc": "2.0", "method": method });
    if !params.is_null() {
        msg["params"] = params;
    }
    write_message(w, &msg)
}

fn merge(into: &mut Value, extra: Value) {
    if let (Some(o), Value::Object(e)) = (into.as_object_mut(), extra) {
        o.extend(e);
    }
}

fn client_capabilities() -> Value {
    json!({
        "general": { "positionEncodings": ["utf-8", "utf-16"] },
        "textDocument": {
            "synchronization": { "dynamicRegistration": false, "didSave": true, "willSave": false },
            "publishDiagnostics": { "relatedInformation": false, "versionSupport": true },
            "definition": { "linkSupport": true },
            "typeDefinition": { "linkSupport": true },
            "implementation": { "linkSupport": true },
            "references": {},
            "documentSymbol": { "hierarchicalDocumentSymbolSupport": true },
            "hover": { "contentFormat": ["plaintext", "markdown"] },
        },
        "workspace": {
            "configuration": true,
            "workspaceFolders": true,
            "symbol": {},
            "applyEdit": false,
        },
        "window": { "workDoneProgress": true, "showMessage": {} },
    })
}

fn parse_caps(caps: &Value) -> Caps {
    let encoding = Encoding::from_name(caps.get("positionEncoding").and_then(Value::as_str));
    let (change, open_close, save) = match caps.get("textDocumentSync") {
        Some(Value::Number(n)) => (n.as_u64().unwrap_or(0) as u8, true, Some(false)),
        Some(o @ Value::Object(_)) => {
            let save = match o.get("save") {
                Some(Value::Bool(true)) => Some(false),
                Some(Value::Object(s)) => Some(
                    s.get("includeText")
                        .and_then(Value::as_bool)
                        .unwrap_or(false),
                ),
                _ => None,
            };
            (
                o.get("change").and_then(Value::as_u64).unwrap_or(0) as u8,
                o.get("openClose").and_then(Value::as_bool).unwrap_or(false),
                save,
            )
        }
        _ => (0, false, None),
    };
    Caps {
        encoding,
        change: change.min(2),
        open_close,
        save,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use text::{Buffer, BufferId, ReplicaId};

    /// Applies `changes` the way a server does, to check them.
    fn apply(text: &mut String, changes: &[Value], enc: Encoding) {
        for c in changes {
            let new = c["text"].as_str().unwrap();
            let Some(r) = c.get("range") else {
                *text = new.to_owned();
                continue;
            };
            let rope = Rope::from(text.as_str());
            let s = rope.point_to_offset(enc.from_lsp(&rope, &r["start"]).unwrap());
            let e = rope.point_to_offset(enc.from_lsp(&rope, &r["end"]).unwrap());
            text.replace_range(s..e, new);
        }
    }

    #[test]
    fn changes_rebuild_the_new_text() {
        for enc in [Encoding::Utf8, Encoding::Utf16] {
            let mut buf = Buffer::new(ReplicaId::LOCAL, BufferId::new(1).unwrap(), "ab😀c\nd\n");
            let mut server = buf.text();
            let mut seed = 3u64;
            let mut rnd = |n: usize| {
                seed = seed.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1);
                ((seed >> 33) as usize) % n.max(1)
            };
            for step in 0..600 {
                let old = buf.snapshot().clone();
                for _ in 0..=rnd(3) {
                    let t = buf.text();
                    let b: Vec<usize> = (0..=t.len()).filter(|&i| t.is_char_boundary(i)).collect();
                    let (x, y) = (b[rnd(b.len())], b[rnd(b.len())]);
                    let ins = ["", "z", "é", "😀", "\n", "q\nr", "ẞ\u{301}"][rnd(7)];
                    if rnd(8) == 0 {
                        buf.undo();
                    } else {
                        buf.edit([(x.min(y)..x.max(y), ins)]);
                    }
                }
                let changes = content_changes(&old, buf.snapshot(), enc, false);
                apply(&mut server, &changes, enc);
                assert_eq!(server, buf.text(), "{enc:?} step {step}: {changes:?}");
            }
        }
    }

    #[test]
    fn hover_contents_become_lines() {
        assert_eq!(
            hover_lines(
                &json!({"contents": {"kind":"markdown","value":"\n```rust\nfn a()\n```\n"}})
            ),
            vec!["```rust", "fn a()", "```"]
        );
        assert_eq!(
            hover_lines(&json!({"contents": ["a", {"language":"rust","value":"b"}]})),
            vec!["a", "", "b"]
        );
        assert!(hover_lines(&Value::Null).is_empty());
    }

    #[test]
    fn capabilities_are_read_in_every_shape() {
        let c = parse_caps(
            &json!({"positionEncoding":"utf-8","textDocumentSync":{"openClose":true,"change":2,"save":{"includeText":true}}}),
        );
        assert_eq!(
            (c.encoding, c.change, c.open_close, c.save),
            (Encoding::Utf8, 2, true, Some(true))
        );
        let c = parse_caps(&json!({"textDocumentSync":1}));
        assert_eq!(
            (c.encoding, c.change, c.open_close, c.save),
            (Encoding::Utf16, 1, true, Some(false))
        );
        let c = parse_caps(&json!({}));
        assert_eq!((c.change, c.open_close, c.save), (0, false, None));
    }
}
