//! The index as a running service: a writer thread that scans and applies changes, a pool of
//! low-priority extraction threads, a merge thread for trigram segments, and [`IndexHandle`]s
//! that query from any thread.
//!
//! Opening never waits for the scan: the database and the segments from the last run answer
//! queries at once, and the writer brings them up to date in the background, reindexing only
//! files whose path, mtime, size and content hash say they changed.

use crate::extract::{FileData, Limits, extract_file};
use crate::lang::LanguageRegistry;
use crate::names::NameTable;
use crate::paths::create_private_dir;
use crate::scan::{IgnoreRules, rel_path, walk};
use crate::segment::{SegmentStore, TextIndex};
use crate::store::{
    CommitOutcome, Edge, EdgeKind, FileState, FileWrite, RefEntry, Site, SqliteReader, SqliteStore,
    SymbolReader, SymbolStore, WriteBatch, open_reader, open_writer,
};
use crate::trigram::Trigram;
use anyhow::{Context, Result, bail};
use rustc_hash::FxHashMap;
use serde::{Deserialize, Serialize};
use std::fs::File;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, RwLock, mpsc};
use std::thread::{self, JoinHandle};
use std::time::Instant;

/// How to open an index.
#[derive(Clone)]
pub struct IndexOptions {
    /// Workspace root (canonical).
    pub root: PathBuf,
    /// Directory holding the index files (see [`crate::paths::index_dir`]).
    pub dir: PathBuf,
    /// `index.exclude` globs (gitignore syntax).
    pub exclude: Vec<String>,
    /// Extraction threads.
    pub threads: usize,
    pub limits: Limits,
    pub registry: LanguageRegistry,
    /// Write trigram segments after this many files (tests use small values to exercise
    /// segment writes and merges).
    pub segment_flush_files: Option<u64>,
}

impl IndexOptions {
    /// Defaults for `root`, storing under `dir`: logical cores − 1 threads, default tiers,
    /// the built-in languages.
    pub fn new(root: PathBuf, dir: PathBuf) -> Self {
        Self {
            root,
            dir,
            exclude: Vec::new(),
            threads: default_threads(),
            limits: Limits::default(),
            registry: LanguageRegistry::builtin(),
            segment_flush_files: None,
        }
    }
}

/// Logical cores minus one, at least one.
pub fn default_threads() -> usize {
    thread::available_parallelism().map_or(1, |n| n.get().saturating_sub(1).max(1))
}

/// What the writer is doing.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum IndexState {
    #[default]
    Starting,
    Scanning,
    Indexing,
    Idle,
    Failed,
}

/// Progress and size of the index (`pb query status`, the statusline).
#[derive(Clone, Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
pub struct IndexStatus {
    pub state: IndexState,
    /// Files processed / queued in the current pass.
    pub done: u64,
    pub total: u64,
    pub files: u64,
    pub definitions: u64,
    pub edges: u64,
    pub generation: u64,
    pub db_bytes: u64,
    pub trigram_segments: u64,
    pub last_error: Option<String>,
    /// Milliseconds the last full pass took.
    pub last_pass_ms: u64,
}

pub(crate) enum Cmd {
    Rescan,
    Paths(Vec<PathBuf>),
    Edges {
        edges: Vec<Edge>,
        replace: Vec<(EdgeKind, Site)>,
    },
    Rebuild,
    Barrier(mpsc::Sender<()>),
    Shutdown,
}

pub(crate) struct Shared {
    pub(crate) root: PathBuf,
    pub(crate) dir: PathBuf,
    db_path: PathBuf,
    pub(crate) registry: LanguageRegistry,
    pub(crate) limits: Limits,
    pub(crate) names: RwLock<NameTable>,
    pub(crate) names_loaded: AtomicBool,
    pub(crate) text: Box<dyn TextIndex>,
    readers: Mutex<Vec<SqliteReader>>,
    read_only: bool,
    status: Mutex<IndexStatus>,
    generation: AtomicU64,
}

impl Shared {
    /// Runs `f` with a pooled read connection.
    pub(crate) fn with_reader<R>(&self, f: impl FnOnce(&SqliteReader) -> Result<R>) -> Result<R> {
        let reader = self
            .readers
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .pop();
        let reader = match reader {
            Some(r) => r,
            None => open_reader(&self.db_path, self.read_only)?,
        };
        let out = f(&reader);
        let mut pool = self
            .readers
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if pool.len() < 8 {
            pool.push(reader);
        }
        out
    }

    fn set_status(&self, f: impl FnOnce(&mut IndexStatus)) {
        f(&mut self
            .status
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner));
    }

    pub(crate) fn generation(&self) -> u64 {
        self.generation.load(Ordering::Acquire)
    }
}

/// A cloneable, thread-safe way to query the index and send it work.
#[derive(Clone)]
pub struct IndexHandle {
    pub(crate) shared: Arc<Shared>,
    tx: Option<mpsc::Sender<Cmd>>,
}

/// The running index. Dropping it stops the threads after flushing the trigram delta.
pub struct Index {
    handle: IndexHandle,
    writer: Option<JoinHandle<()>>,
    merger: Option<JoinHandle<()>>,
    _lock: File,
}

fn lock_dir(dir: &Path) -> Result<File> {
    use std::os::unix::fs::OpenOptionsExt;
    let file = std::fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .open(dir.join("lock"))
        .context("open index lock")?;
    if let Err(e) = rustix::fs::flock(&file, rustix::fs::FlockOperation::NonBlockingLockExclusive) {
        bail!(
            "index at {} is in use by another process ({e})",
            dir.display()
        );
    }
    Ok(file)
}

fn remove_db(db: &Path) {
    for suffix in ["", "-wal", "-shm"] {
        let mut p = db.as_os_str().to_owned();
        p.push(suffix);
        let _ = std::fs::remove_file(PathBuf::from(p));
    }
}

/// Lowers the calling thread's scheduling priority, so indexing yields to the editor: nice 19
/// on Linux (per thread there), the lowest pthread priority on macOS.
fn lower_thread_priority() {
    #[cfg(target_os = "linux")]
    {
        let tid = rustix::thread::gettid();
        let _ = rustix::process::setpriority_process(Some(tid), 19);
    }
    #[cfg(target_os = "macos")]
    {
        let _ = thread_priority::set_current_thread_priority(thread_priority::ThreadPriority::Min);
    }
}

impl Index {
    /// Opens (or creates) the index for `opts.root` and starts bringing it up to date.
    ///
    /// A database of another schema version, or one that fails SQLite's check, and trigram
    /// segments that fail to load, are deleted and rebuilt.
    pub fn open(opts: IndexOptions) -> Result<Self> {
        let started = Instant::now();
        create_private_dir(&opts.dir)?;
        let lock = lock_dir(&opts.dir)?;
        let db_path = opts.dir.join("index.db");
        let store = match open_writer(&db_path)? {
            Some(s) => s,
            None => {
                remove_db(&db_path);
                let _ = std::fs::remove_dir_all(opts.dir.join("trigram"));
                open_writer(&db_path)?.context("fresh index database failed to open")?
            }
        };
        let trigram_dir = opts.dir.join("trigram");
        let mut text = match SegmentStore::open(&trigram_dir) {
            Ok(t) => t,
            Err(e) => {
                log::warn!("trigram index unusable ({e:#}); rebuilding it");
                let _ = std::fs::remove_dir_all(&trigram_dir);
                SegmentStore::open(&trigram_dir)?
            }
        };
        if let Some(n) = opts.segment_flush_files {
            text.set_flush_files(n);
        }
        let generation = store.generation()?;
        let shared = Arc::new(Shared {
            root: opts.root.clone(),
            dir: opts.dir.clone(),
            db_path,
            registry: opts.registry.clone(),
            limits: opts.limits,
            names: RwLock::new(NameTable::default()),
            names_loaded: AtomicBool::new(false),
            text: Box::new(text),
            readers: Mutex::new(Vec::new()),
            read_only: false,
            status: Mutex::new(IndexStatus {
                generation,
                ..IndexStatus::default()
            }),
            generation: AtomicU64::new(generation),
        });
        let (tx, rx) = mpsc::channel();
        let (merge_tx, merge_rx) = mpsc::channel::<()>();
        let rules = IgnoreRules::new(&opts.root, &opts.exclude)?;
        let pool = rayon::ThreadPoolBuilder::new()
            .num_threads(opts.threads.max(1))
            .thread_name(|i| format!("pb-index-{i}"))
            .start_handler(|_| lower_thread_priority())
            .build()
            .context("index thread pool")?;
        let writer_state = Writer {
            shared: Arc::clone(&shared),
            store,
            rules,
            exclude: opts.exclude.clone(),
            threads: opts.threads.max(1),
            pool: Arc::new(pool),
            files: FxHashMap::default(),
            next_name_id: 0,
            merge_tx,
        };
        let writer = thread::Builder::new()
            .name("pb-index-writer".into())
            .spawn(move || {
                lower_thread_priority();
                writer_state.run(&rx);
            })
            .context("spawn index writer")?;
        let merger = {
            let shared = Arc::clone(&shared);
            thread::Builder::new()
                .name("pb-index-merge".into())
                .spawn(move || {
                    lower_thread_priority();
                    run_merger(&shared, &merge_rx);
                })
                .context("spawn index merger")?
        };
        log::info!(
            "index open at {} (generation {generation}) in {:?}",
            opts.dir.display(),
            started.elapsed()
        );
        Ok(Self {
            handle: IndexHandle {
                shared,
                tx: Some(tx),
            },
            writer: Some(writer),
            merger: Some(merger),
            _lock: lock,
        })
    }

    pub fn handle(&self) -> IndexHandle {
        self.handle.clone()
    }
}

impl Drop for Index {
    fn drop(&mut self) {
        if let Some(tx) = &self.handle.tx {
            let _ = tx.send(Cmd::Shutdown);
        }
        if let Some(w) = self.writer.take() {
            let _ = w.join();
        }
        // The writer dropped its merge sender, which ends the merger.
        if let Some(m) = self.merger.take() {
            let _ = m.join();
        }
    }
}

impl IndexHandle {
    /// Opens an existing index for reading only, without a writer (`pb query` with no server).
    pub fn open_read_only(root: PathBuf, dir: &Path) -> Result<Self> {
        let db_path = dir.join("index.db");
        if !db_path.exists() {
            bail!("no index at {}", dir.display());
        }
        let reader = open_reader(&db_path, true)?;
        let generation = reader.generation()?;
        let text = SegmentStore::open_read_only(&dir.join("trigram"))?;
        Ok(Self {
            shared: Arc::new(Shared {
                root,
                dir: dir.to_path_buf(),
                db_path,
                registry: LanguageRegistry::builtin(),
                limits: Limits::default(),
                names: RwLock::new(NameTable::default()),
                names_loaded: AtomicBool::new(false),
                text: Box::new(text),
                readers: Mutex::new(vec![reader]),
                read_only: true,
                status: Mutex::new(IndexStatus {
                    state: IndexState::Idle,
                    generation,
                    ..IndexStatus::default()
                }),
                generation: AtomicU64::new(generation),
            }),
            tx: None,
        })
    }

    pub fn root(&self) -> &Path {
        &self.shared.root
    }

    pub fn generation(&self) -> u64 {
        self.shared.generation()
    }

    fn send(&self, cmd: Cmd) {
        if let Some(tx) = &self.tx {
            let _ = tx.send(cmd);
        }
    }

    /// Reindexes these paths (files or directories, created, changed or removed).
    pub fn notify_paths(&self, paths: Vec<PathBuf>) {
        if !paths.is_empty() {
            self.send(Cmd::Paths(paths));
        }
    }

    /// Walks the whole workspace again.
    pub fn rescan(&self) {
        self.send(Cmd::Rescan);
    }

    /// Drops the index and builds it again from the files.
    pub fn rebuild(&self) {
        self.send(Cmd::Rebuild);
    }

    /// Records LSP-resolved edges. `replace` names the queries they answer, whose earlier
    /// answers are dropped.
    pub fn record_edges(&self, edges: Vec<Edge>, replace: Vec<(EdgeKind, Site)>) {
        self.send(Cmd::Edges { edges, replace });
    }

    /// Blocks until the writer has handled everything sent before this call.
    pub fn sync(&self) {
        if let Some(tx) = &self.tx {
            let (done_tx, done_rx) = mpsc::channel();
            if tx.send(Cmd::Barrier(done_tx)).is_ok() {
                let _ = done_rx.recv();
            }
        }
    }

    pub fn status(&self) -> IndexStatus {
        let mut status = self
            .shared
            .status
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clone();
        status.generation = self.generation();
        let text = self.shared.text.stats();
        status.trigram_segments = text.segments as u64;
        status.db_bytes = dir_size(&self.shared.dir);
        if let Ok(stats) = self.shared.with_reader(SymbolReader::stats) {
            status.files = stats.files;
            status.definitions = stats.defs;
            status.edges = stats.edges;
        }
        status
    }
}

fn dir_size(dir: &Path) -> u64 {
    let mut total = 0;
    let mut stack = vec![dir.to_path_buf()];
    while let Some(d) = stack.pop() {
        let Ok(entries) = std::fs::read_dir(&d) else {
            continue;
        };
        for e in entries.flatten() {
            match e.metadata() {
                Ok(m) if m.is_dir() => stack.push(e.path()),
                Ok(m) => total += m.len(),
                Err(_) => {}
            }
        }
    }
    total
}

fn run_merger(shared: &Shared, wake: &mpsc::Receiver<()>) {
    while wake.recv().is_ok() {
        loop {
            match shared.text.merge_step() {
                Ok(true) => continue,
                Ok(false) => break,
                Err(e) => {
                    log::warn!("trigram merge failed: {e:#}");
                    break;
                }
            }
        }
    }
}

/// A file to look at, as the scan or an event found it.
struct Job {
    abs: PathBuf,
    rel: String,
    known: Option<FileState>,
}

enum JobResult {
    Unchanged,
    Touch(String, i64),
    Upsert {
        rel: String,
        mtime_ns: i64,
        data: FileData,
    },
    Remove(String),
}

struct Writer {
    shared: Arc<Shared>,
    store: SqliteStore,
    rules: IgnoreRules,
    exclude: Vec<String>,
    threads: usize,
    pool: Arc<rayon::ThreadPool>,
    /// Every indexed file by relative path.
    files: FxHashMap<String, FileState>,
    next_name_id: u32,
    merge_tx: mpsc::Sender<()>,
}

/// Commit after this many files or this many bytes of source. Extracted data is about three
/// times its source (trigrams, references), so these and the extraction queue below bound the
/// writer's memory, whatever the size of the workspace.
const BATCH_FILES: usize = 1000;
const BATCH_BYTES: u64 = 12 << 20;
/// Files handed to the extraction pool at a time (the queue holds two chunks per thread).
const CHUNK: usize = 32;

impl Writer {
    fn run(mut self, rx: &mpsc::Receiver<Cmd>) {
        if let Err(e) = self.startup() {
            log::error!("index startup failed: {e:#}");
            self.fail(&e);
        }
        // A command the coalescing below took from the channel, to run before anything else.
        let mut held: Option<Cmd> = None;
        while let Some(cmd) = held.take().or_else(|| rx.recv().ok()) {
            let result = match cmd {
                Cmd::Shutdown => break,
                Cmd::Barrier(done) => {
                    let _ = done.send(());
                    Ok(())
                }
                Cmd::Rescan => self.full_scan(),
                Cmd::Rebuild => self.rebuild(),
                Cmd::Paths(mut paths) => {
                    // Coalesce a burst of events into one pass.
                    let mut barriers = Vec::new();
                    let mut stop = false;
                    while let Ok(next) = rx.try_recv() {
                        match next {
                            Cmd::Paths(more) => paths.extend(more),
                            Cmd::Barrier(done) => barriers.push(done),
                            Cmd::Shutdown => {
                                stop = true;
                                break;
                            }
                            other => {
                                // Still ahead of whatever was sent after it (a barrier, say).
                                held = Some(other);
                                break;
                            }
                        }
                    }
                    let r = self.apply_paths(paths);
                    for b in barriers {
                        let _ = b.send(());
                    }
                    if stop {
                        if let Err(e) = r {
                            self.fail(&e);
                        }
                        break;
                    }
                    r
                }
                Cmd::Edges { edges, replace } => self.write_edges(&edges, &replace),
            };
            if let Err(e) = result {
                log::error!("index update failed: {e:#}");
                self.fail(&e);
            }
        }
        if let Err(e) = self.shared.text.flush() {
            log::warn!("trigram flush at shutdown failed: {e:#}");
        }
    }

    fn fail(&self, e: &anyhow::Error) {
        self.shared.set_status(|s| {
            s.state = IndexState::Failed;
            s.last_error = Some(format!("{e:#}"));
        });
    }

    fn startup(&mut self) -> Result<()> {
        // A damaged segment that still loads is caught here, on the writer thread: queries are
        // already being answered meanwhile, and this pass reads the segments once.
        if !self.store.quick_check() {
            log::warn!("index database failed its check; rebuilding");
            // Queries already opened readers on the damaged file.
            self.shared
                .readers
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .clear();
            remove_db(&self.shared.db_path);
            self.store = open_writer(&self.shared.db_path)?
                .context("fresh index database failed to open")?;
            self.shared.text.clear()?;
        } else if let Err(e) = self.shared.text.verify() {
            log::warn!("trigram index failed verification ({e:#}); rebuilding");
            self.shared.text.clear()?;
            self.store.clear()?;
        }
        let t = Instant::now();
        let mut builder = crate::names::NameTableBuilder::default();
        self.store
            .for_each_name(&mut |id, name| builder.push(id, name))?;
        // The sort runs on the index pool's low-priority threads, not rayon's global pool:
        // on a cold start it is the largest burst of CPU the index takes at once.
        let table = self.pool.install(|| builder.finish());
        self.next_name_id = table.max_id() + 1;
        *self
            .shared
            .names
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = table;
        self.shared.names_loaded.store(true, Ordering::Release);
        log::debug!("index names loaded in {:?}", t.elapsed());

        self.files = self
            .store
            .file_states()?
            .into_iter()
            .map(|f| (f.path.clone(), f))
            .collect();
        // Reconcile the trigram store with the files table: a killed process can leave either
        // ahead of the other.
        let live = self.shared.text.live_files();
        let mut known = roaring::RoaringBitmap::new();
        let mut missing = Vec::new();
        for f in self.files.values() {
            known.insert(f.id);
            if !live.contains(f.id) {
                missing.push(f.path.clone());
            }
        }
        for id in &live - &known {
            self.shared.text.remove(id);
        }
        if !missing.is_empty() {
            log::info!(
                "{} file(s) missing from the trigram index; reindexing them",
                missing.len()
            );
            // Forgetting them makes the scan below treat them as changed.
            for rel in &missing {
                if let Some(f) = self.files.get_mut(rel) {
                    f.mtime_ns = i64::MIN;
                }
            }
        }
        self.full_scan()
    }

    fn rebuild(&mut self) -> Result<()> {
        self.store.clear()?;
        self.shared.text.clear()?;
        self.files.clear();
        *self
            .shared
            .names
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = NameTable::default();
        self.next_name_id = 1;
        self.full_scan()
    }

    fn full_scan(&mut self) -> Result<()> {
        let started = Instant::now();
        self.shared.set_status(|s| {
            s.state = IndexState::Scanning;
            s.done = 0;
            s.total = 0;
        });
        self.rules.reset();
        let found = walk(&self.shared.root, &self.exclude, self.threads)?;
        let mut seen = rustc_hash::FxHashSet::default();
        let mut jobs = Vec::new();
        for f in found {
            seen.insert(f.rel.clone());
            let known = self.files.get(&f.rel);
            if let Some(k) = known
                && k.mtime_ns == f.mtime_ns
                && k.size == f.size
                && self.shared.limits.tier(k.size) == Some(k.tier)
            {
                continue;
            }
            jobs.push(Job {
                abs: f.abs,
                known: known.cloned(),
                rel: f.rel,
            });
        }
        let removes: Vec<String> = self
            .files
            .keys()
            .filter(|p| !seen.contains(*p))
            .cloned()
            .collect();
        log::info!(
            "index scan: {} file(s) to check, {} removed, of {} ({:?})",
            jobs.len(),
            removes.len(),
            seen.len(),
            started.elapsed()
        );
        self.process(jobs, removes)?;
        let ms = started.elapsed().as_millis() as u64;
        self.shared.set_status(|s| {
            s.state = IndexState::Idle;
            s.last_pass_ms = ms;
        });
        log::info!("index up to date in {ms} ms");
        Ok(())
    }

    fn apply_paths(&mut self, paths: Vec<PathBuf>) -> Result<()> {
        let mut jobs = Vec::new();
        let mut removes = Vec::new();
        let mut rescan = false;
        let mut seen = rustc_hash::FxHashSet::default();
        for path in paths {
            let Some(rel) = rel_path(&self.shared.root, &path) else {
                continue;
            };
            if !seen.insert(rel.clone()) {
                continue;
            }
            let name = path.file_name().and_then(|n| n.to_str()).unwrap_or("");
            if matches!(name, ".gitignore" | ".ignore") {
                rescan = true;
                continue;
            }
            match std::fs::metadata(&path) {
                Ok(meta) if meta.is_dir() => {
                    // A directory appeared or moved in: its files raise no events of their own.
                    if !self.rules.is_ignored(&path, true) {
                        rescan = true;
                    }
                }
                Ok(meta) if meta.is_file() => {
                    if self.rules.is_ignored(&path, false) {
                        if self.files.contains_key(&rel) {
                            removes.push(rel);
                        }
                        continue;
                    }
                    let known = self.files.get(&rel).cloned();
                    if let Some(k) = &known
                        && k.mtime_ns == crate::scan::mtime_ns(&meta)
                        && k.size == meta.len()
                        && self.shared.limits.tier(k.size) == Some(k.tier)
                    {
                        continue;
                    }
                    jobs.push(Job {
                        abs: path,
                        rel,
                        known,
                    });
                }
                _ => {
                    // Gone: the file itself, or a directory with files under it.
                    if self.files.contains_key(&rel) {
                        removes.push(rel.clone());
                    }
                    let prefix = format!("{rel}/");
                    removes.extend(
                        self.files
                            .keys()
                            .filter(|p| p.starts_with(&prefix))
                            .cloned(),
                    );
                }
            }
        }
        if rescan {
            return self.full_scan();
        }
        if jobs.is_empty() && removes.is_empty() {
            return Ok(());
        }
        self.process(jobs, removes)
    }

    /// Runs `jobs` through the extraction pool and commits the results in batches.
    fn process(&mut self, jobs: Vec<Job>, removes: Vec<String>) -> Result<()> {
        let total = jobs.len() as u64;
        self.shared.set_status(|s| {
            s.state = IndexState::Indexing;
            s.done = 0;
            s.total = total;
        });
        let mut batch = Batch {
            removes,
            ..Batch::default()
        };
        let mut chunks: Vec<Vec<Job>> = Vec::with_capacity(jobs.len() / CHUNK + 1);
        let mut it = jobs.into_iter().peekable();
        while it.peek().is_some() {
            chunks.push(it.by_ref().take(CHUNK).collect());
        }
        let n_chunks = chunks.len();
        // A bounded channel makes extraction wait for commits instead of piling up results.
        let (res_tx, res_rx) = mpsc::sync_channel::<Vec<JobResult>>(self.threads * 2);
        let pool = Arc::clone(&self.pool);
        let shared = Arc::clone(&self.shared);
        let failed = pool.in_place_scope(|scope| {
            for chunk in chunks {
                let shared = Arc::clone(&shared);
                let res_tx = res_tx.clone();
                scope.spawn(move |_| {
                    let results = chunk.into_iter().map(|job| run_job(&shared, job)).collect();
                    let _ = res_tx.send(results);
                });
            }
            drop(res_tx);
            let mut err: Option<anyhow::Error> = None;
            let mut done = 0u64;
            for _ in 0..n_chunks {
                let Ok(results) = res_rx.recv() else { break };
                if err.is_some() {
                    continue;
                }
                for r in results {
                    done += 1;
                    match r {
                        JobResult::Unchanged => {}
                        JobResult::Touch(rel, mtime) => batch.touches.push((rel, mtime)),
                        JobResult::Remove(rel) => batch.removes.push(rel),
                        JobResult::Upsert {
                            rel,
                            mtime_ns,
                            data,
                        } => {
                            batch.bytes += data.size;
                            batch.writes.push(pending_write(rel, mtime_ns, data));
                        }
                    }
                }
                self.shared.set_status(|s| s.done = done);
                if (batch.writes.len() + batch.touches.len() >= BATCH_FILES
                    || batch.bytes >= BATCH_BYTES)
                    && let Err(e) = self.commit(&mut batch)
                {
                    err = Some(e);
                }
            }
            err
        });
        if let Some(e) = failed {
            return Err(e);
        }
        self.commit(&mut batch)
    }

    /// Interns names, commits `batch`, and applies the outcome to the trigram store and the
    /// in-memory maps.
    fn commit(&mut self, batch: &mut Batch) -> Result<()> {
        if batch.writes.is_empty() && batch.touches.is_empty() && batch.removes.is_empty() {
            return Ok(());
        }
        batch.bytes = 0;
        let writes = std::mem::take(&mut batch.writes);
        let mut new_names: FxHashMap<String, u32> = FxHashMap::default();
        let mut trigrams: FxHashMap<String, (Vec<Trigram>, u64)> = FxHashMap::default();
        let mut upserts = Vec::with_capacity(writes.len());
        {
            let names = self
                .shared
                .names
                .read()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            let next = &mut self.next_name_id;
            let mut intern = |name: String| -> u32 {
                if let Some(id) = names.get(&name) {
                    return id;
                }
                if let Some(&id) = new_names.get(&name) {
                    return id;
                }
                let id = *next;
                *next += 1;
                new_names.insert(name, id);
                id
            };
            for mut w in writes {
                for (slot, name) in std::mem::take(&mut w.pending_names) {
                    let id = intern(name);
                    match slot {
                        NameSlot::Def(i) => w.write.defs[i].0 = id,
                        NameSlot::Ref(i) => w.write.refs[i].name_id = id,
                    }
                }
                w.write.refs.sort_by_key(|r| (r.line, r.col));
                trigrams.insert(w.write.path.clone(), (w.trigrams, w.write.size));
                upserts.push(w.write);
            }
        }
        let store_batch = WriteBatch {
            names: new_names.iter().map(|(n, &id)| (id, n.clone())).collect(),
            upserts,
            touches: std::mem::take(&mut batch.touches),
            removes: std::mem::take(&mut batch.removes),
        };
        let outcome: CommitOutcome = self.store.commit(&store_batch)?;

        for id in &outcome.removed {
            self.shared.text.remove(*id);
        }
        for (rel, id) in &outcome.inserted {
            if let Some((tris, size)) = trigrams.get(rel) {
                self.shared.text.insert(*id, tris, *size);
            }
        }
        {
            let mut names = self
                .shared
                .names
                .write()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            for (name, id) in new_names {
                // `intern` above only made ids for names the table lacked.
                let kept = names.insert(&name, id);
                debug_assert_eq!(kept, id, "{name} was already interned");
            }
        }
        for rel in &store_batch.removes {
            self.files.remove(rel);
        }
        let inserted: FxHashMap<&str, u32> = outcome
            .inserted
            .iter()
            .map(|(p, id)| (p.as_str(), *id))
            .collect();
        for w in &store_batch.upserts {
            match (w.tier, inserted.get(w.path.as_str())) {
                (Some(tier), Some(&id)) => {
                    self.files.insert(
                        w.path.clone(),
                        FileState {
                            id,
                            path: w.path.clone(),
                            mtime_ns: w.mtime_ns,
                            size: w.size,
                            hash: w.hash,
                            tier,
                            lang: w.lang.clone(),
                        },
                    );
                }
                _ => {
                    self.files.remove(&w.path);
                }
            }
        }
        for (rel, mtime) in &store_batch.touches {
            if let Some(f) = self.files.get_mut(rel) {
                f.mtime_ns = *mtime;
            }
        }
        self.shared
            .generation
            .store(outcome.generation, Ordering::Release);
        if self.shared.text.should_flush() {
            self.shared.text.flush()?;
            let _ = self.merge_tx.send(());
        }
        Ok(())
    }

    fn write_edges(&mut self, edges: &[Edge], replace: &[(EdgeKind, Site)]) -> Result<()> {
        self.store.write_edges(edges, replace)?;
        let generation = self.store.generation()?;
        self.shared.generation.store(generation, Ordering::Release);
        Ok(())
    }
}

/// Where a pending name goes once it has an id.
#[derive(Clone, Copy, Debug)]
enum NameSlot {
    Def(usize),
    Ref(usize),
}

/// A [`FileWrite`] whose names are not interned yet, with its trigrams.
struct PendingWrite {
    write: FileWrite,
    pending_names: Vec<(NameSlot, String)>,
    trigrams: Vec<Trigram>,
}

#[derive(Default)]
struct Batch {
    writes: Vec<PendingWrite>,
    touches: Vec<(String, i64)>,
    removes: Vec<String>,
    bytes: u64,
}

fn pending_write(rel: String, mtime_ns: i64, data: FileData) -> PendingWrite {
    let mut pending_names = Vec::with_capacity(data.tags.defs.len() + data.tags.refs.len());
    let defs = data
        .tags
        .defs
        .into_iter()
        .enumerate()
        .map(|(i, t)| {
            pending_names.push((NameSlot::Def(i), t.name));
            (0, t.kind, t.span)
        })
        .collect();
    let refs = data
        .tags
        .refs
        .into_iter()
        .enumerate()
        .map(|(i, t)| {
            pending_names.push((NameSlot::Ref(i), t.name));
            RefEntry {
                name_id: 0,
                kind: t.kind,
                line: t.span.line,
                col: t.span.col,
            }
        })
        .collect();
    PendingWrite {
        write: FileWrite {
            path: rel,
            mtime_ns,
            size: data.size,
            hash: data.hash,
            tier: data.tier,
            lang: data.lang,
            module: data.module,
            defs,
            refs,
            imports: data.imports,
        },
        pending_names,
        trigrams: data.trigrams,
    }
}

fn run_job(shared: &Shared, job: Job) -> JobResult {
    let bytes = match std::fs::read(&job.abs) {
        Ok(b) => b,
        Err(_) => {
            return if job.known.is_some() {
                JobResult::Remove(job.rel)
            } else {
                JobResult::Unchanged
            };
        }
    };
    let mtime_ns = std::fs::metadata(&job.abs).map_or(0, |m| crate::scan::mtime_ns(&m));
    let hash = crate::extract::content_hash(&bytes);
    if let Some(k) = &job.known
        && k.hash == hash
        && k.size == bytes.len() as u64
        && k.mtime_ns != i64::MIN
        && shared.limits.tier(k.size) == Some(k.tier)
    {
        return JobResult::Touch(job.rel, mtime_ns);
    }
    let data = extract_file(&shared.registry, shared.limits, &job.rel, &bytes);
    if data.tier.is_none() {
        return if job.known.is_some() {
            JobResult::Remove(job.rel)
        } else {
            JobResult::Unchanged
        };
    }
    JobResult::Upsert {
        rel: job.rel,
        mtime_ns,
        data,
    }
}
