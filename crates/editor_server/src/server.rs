//! Headless workspace server managing CRDT documents, multi-pane views, syntax highlights,
//! prompts (`:`, `/`), Lua configuration, and incremental `ViewDiff` emission.

use crate::config::{ConfigPaths, EditorConfig, KeyMatch, load_config_with_cache};
use crate::services::{Job, MessageLog, OpenDoc, QueryContext};

#[path = "capture.rs"]
mod capture;
#[path = "lsp_sync.rs"]
mod lsp_sync;
#[path = "nav.rs"]
mod nav;
#[path = "plugins.rs"]
mod plugins;
use crate::diff::compute_line_ops;
use anyhow::{Context, Result, anyhow, bail};
use editor_core::{
    Actor, Command, Dialect, DialectKind, Direction, Document, EditCommand, HistoryCommand,
    KeyCode, LanguageId, Mode, Modifiers, MoveBehavior, ParseJob, ParsedTree, RegisterBank,
    SelectionTransform, SyntaxOptions, ViewContext, create_dialect,
};
use editor_protocol::{
    ClientConfigSpec, ClientMessage, DocumentId, InputEvent, LayoutOptions, LinePatchOp,
    PROTOCOL_VERSION, PromptView, ServerMessage, TextPoint, ViewDiff, ViewId, ViewSelection,
    ViewportSize, ViewportState, VisibleLine, byte_col_to_visual_pos_with_tab, editor_rows_for,
    text_area_width_for, visual_row_count_with_tab,
};
use editor_protocol::{MessageLevel, StatusIndicator, Topic};
use rope::{Point, Rope};
use rustc_hash::{FxHashMap, FxHashSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;

struct ManagedDocument {
    id: DocumentId,
    path: Option<PathBuf>,
    title: String,
    doc: Document,
    /// Bumped whenever the server syncs `doc` with its file (a save or an ingested write).
    disk_generation: u64,
    /// Whether `doc`'s disk snapshot is the content of `path`. False for a scratch buffer and
    /// after `:w <other path>` until the first save there, so neither the watcher nor a save
    /// merges an unrelated file into the buffer.
    disk_synced: bool,
    /// Rejects edits (captured command output).
    read_only: bool,
    /// The latest diagnostics language servers sent for it.
    diagnostics: Vec<lsp_sync::StoredDiagnostic>,
    /// The version plugins see, and the document version it was last bumped for.
    plugin_version: (u64, clock::Global),
}

/// A directory the file watcher should start or stop observing.
///
/// The server counts the open documents in each directory and asks for a directory once, when
/// its first document opens, and gives it up when its last one goes.
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum WatchChange {
    Watch(PathBuf),
    Unwatch(PathBuf),
}

/// An open document a changed path maps to, as [`WorkspaceServer::disk_watch_target`] saw it.
///
/// The watcher reads the file without the server lock. `generation` lets
/// [`WorkspaceServer::ingest_disk_change`] drop a read that a save or another ingest overtook
/// in the meantime: applying it would diff an older disk text against a newer snapshot and
/// undo the newer change.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct DiskWatchTarget {
    pub document_id: DocumentId,
    pub generation: u64,
}

/// Reads `path` as the watcher and the save path see it: `None` when it is gone or not UTF-8.
pub fn read_disk_text(path: &Path) -> Option<String> {
    match std::fs::read_to_string(path) {
        Ok(text) => Some(text),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
        Err(e) => {
            log::warn!("cannot read {}: {e}", path.display());
            None
        }
    }
}

#[derive(Clone, Debug)]
struct SentViewSnapshot {
    lines: Vec<VisibleLine>,
    title: String,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum PromptKind {
    Command,
    Search,
}

impl PromptKind {
    fn prefix(self) -> char {
        match self {
            Self::Command => ':',
            Self::Search => '/',
        }
    }
}

#[derive(Clone, Debug)]
struct ActivePrompt {
    kind: PromptKind,
    input: String,
    cursor_byte: usize,
}

impl ActivePrompt {
    fn new(kind: PromptKind) -> Self {
        Self {
            kind,
            input: String::new(),
            cursor_byte: 0,
        }
    }

    fn to_view(&self) -> PromptView {
        PromptView {
            prefix: self.kind.prefix(),
            input: self.input.clone(),
            cursor_byte: self.cursor_byte as u32,
        }
    }
}

struct ViewSession {
    id: ViewId,
    document_id: DocumentId,
    view_ctx: ViewContext,
    dialect_kind: DialectKind,
    dialect: Box<dyn Dialect>,
    size: ViewportSize,
    top_line: u32,
    sub_line_row_offset: u16,
    revision: u64,
    ack_seq: u64,
    sent_state: Option<SentViewSnapshot>,
    prompt: Option<ActivePrompt>,
    status_message: Option<String>,
    nav: nav::NavState,
    /// Keys typed so far that start a `keymap` binding.
    keys_pending: Vec<editor_protocol::KeyEvent>,
}

/// Result of processing a single [`ClientMessage`].
#[derive(Debug, Default)]
pub struct HandleOutcome {
    pub direct_replies: Vec<ServerMessage>,
    pub broadcasts: Vec<(ViewId, ServerMessage)>,
    pub global_broadcasts: Vec<ServerMessage>,
    pub attached_view: Option<ViewId>,
    pub detached_view: Option<ViewId>,
    pub should_shutdown: bool,
    /// Work to run off the server lock (queries); see [`Job`].
    pub jobs: Vec<Job>,
    /// The connection's new event subscriptions.
    pub subscribe: Option<Vec<Topic>>,
}

fn event_is_key(event: &InputEvent) -> bool {
    matches!(event, InputEvent::Key(_))
}

impl HandleOutcome {
    pub fn none() -> Self {
        Self::default()
    }

    /// Adds what `later` does after this outcome's own replies and work.
    fn then(mut self, later: Self) -> Self {
        self.direct_replies.extend(later.direct_replies);
        self.broadcasts.extend(later.broadcasts);
        self.global_broadcasts.extend(later.global_broadcasts);
        self.attached_view = later.attached_view.or(self.attached_view);
        self.detached_view = later.detached_view.or(self.detached_view);
        self.should_shutdown |= later.should_shutdown;
        self.jobs.extend(later.jobs);
        self.subscribe = later.subscribe.or(self.subscribe);
        self
    }

    pub fn reply(msg: ServerMessage) -> Self {
        Self {
            direct_replies: vec![msg],
            ..Self::default()
        }
    }

    pub fn replies(direct_replies: Vec<ServerMessage>) -> Self {
        Self {
            direct_replies,
            ..Self::default()
        }
    }

    pub fn error(view_id: Option<ViewId>, message: impl Into<String>) -> Self {
        Self::reply(ServerMessage::Error {
            view_id,
            message: message.into(),
        })
    }
}

/// Headless single-workspace editor server hosting documents and concurrent registered views.
pub struct WorkspaceServer {
    next_doc_id: u64,
    next_view_id: u64,
    documents: FxHashMap<DocumentId, ManagedDocument>,
    path_index: FxHashMap<PathBuf, DocumentId>,
    views: FxHashMap<ViewId, ViewSession>,
    registers: RegisterBank,
    config: EditorConfig,
    config_paths: Option<ConfigPaths>,
    /// Open documents per watched directory.
    watched_dirs: FxHashMap<PathBuf, usize>,
    watch_changes: Vec<WatchChange>,
    messages: Arc<MessageLog>,
    next_query_token: u64,
    capture: capture::CaptureStore,
    lsp: lsp_sync::LspTracking,
    workspace_root: Option<PathBuf>,
    indicators: Vec<StatusIndicator>,
    /// `<plugin>.<command>` names plugins registered.
    plugin_commands: FxHashSet<String>,
    /// Why a configured plugin's commands are not there yet, or at all.
    plugins_unavailable: FxHashMap<String, String>,
    plugin_events: plugins::PluginEvents,
    /// The plugin settings plugins were loaded with, which `:reload` does not change.
    plugins_at_start: (
        std::collections::BTreeMap<String, crate::config::PluginConfig>,
        u32,
    ),
}

impl Default for WorkspaceServer {
    fn default() -> Self {
        Self::new()
    }
}

impl WorkspaceServer {
    pub fn new() -> Self {
        Self::with_config(EditorConfig::default(), None)
    }

    /// Creates a server pre-loaded with `config` and optional `config_paths` for live `:reload`.
    pub fn with_config(config: EditorConfig, config_paths: Option<ConfigPaths>) -> Self {
        let plugins_at_start = (config.plugins.clone(), config.plugin_workers);
        Self {
            next_doc_id: 1,
            next_view_id: 1,
            documents: FxHashMap::default(),
            path_index: FxHashMap::default(),
            views: FxHashMap::default(),
            registers: RegisterBank::new(),
            config,
            config_paths,
            watched_dirs: FxHashMap::default(),
            watch_changes: Vec::new(),
            messages: Arc::new(MessageLog::new(2000)),
            next_query_token: 0,
            capture: capture::CaptureStore::default(),
            lsp: lsp_sync::LspTracking::default(),
            workspace_root: None,
            indicators: Vec::new(),
            plugin_commands: FxHashSet::default(),
            plugins_unavailable: FxHashMap::default(),
            plugin_events: plugins::PluginEvents::default(),
            plugins_at_start,
        }
    }

    /// The workspace root, for showing and resolving relative paths.
    pub fn set_workspace_root(&mut self, root: Option<PathBuf>) {
        self.workspace_root = root;
    }

    /// Replaces the statusline indicators (index progress, language servers) and returns the
    /// updates for every view when they changed.
    pub fn set_indicators(
        &mut self,
        indicators: Vec<StatusIndicator>,
    ) -> Vec<(ViewId, ServerMessage)> {
        if indicators == self.indicators {
            return Vec::new();
        }
        self.indicators = indicators;
        let ids: Vec<ViewId> = self.views.keys().copied().collect();
        ids.into_iter()
            .filter_map(|vid| {
                self.build_view_diff(vid)
                    .ok()
                    .map(|d| (vid, ServerMessage::ViewUpdate(Box::new(d))))
            })
            .collect()
    }

    /// Applies a plugin's edits (rename, code actions, formatting answers) to the files they
    /// name, opening those not open yet; nothing is saved. Every range is checked before any
    /// file changes. Edits land as outside-actor transactions, so the human's undo skips them
    /// and outside undo takes them back.
    pub fn apply_plugin_edits(
        &mut self,
        edits: &[editor_protocol::FileEdits],
    ) -> Result<Vec<(ViewId, ServerMessage)>> {
        let mut planned = Vec::new();
        for file in edits {
            let doc_id = self.open_file(Path::new(&file.path))?;
            let managed = self
                .documents
                .get(&doc_id)
                .ok_or_else(|| anyhow!("{} did not open", file.path))?;
            if managed.read_only {
                bail!("{} is read-only", file.path);
            }
            let rope = managed.doc.rope();
            let offset = |line: u32, col: u32| -> Result<usize> {
                plugins::offset_of(rope, editor_plugin::Position { line, col }).ok_or_else(|| {
                    anyhow!(
                        "{}:{}:{} is outside the file or inside a character",
                        file.path,
                        line + 1,
                        col + 1
                    )
                })
            };
            let ranges = file
                .edits
                .iter()
                .map(|e| {
                    Ok((
                        offset(e.line, e.col)?..offset(e.end_line, e.end_col)?,
                        e.text.clone(),
                    ))
                })
                .collect::<Result<Vec<_>>>()?;
            planned.push((doc_id, managed.doc.snapshot().clone(), ranges));
        }
        let mut touched = Vec::new();
        for (doc_id, snapshot, ranges) in planned {
            if let Some(managed) = self.documents.get_mut(&doc_id) {
                managed.doc.apply_external_edits(&snapshot, ranges)?;
                touched.push(doc_id);
            }
        }
        let mut out = Vec::new();
        for doc_id in touched {
            let views: Vec<ViewId> = self
                .views
                .values()
                .filter(|v| v.document_id == doc_id)
                .map(|v| v.id)
                .collect();
            for vid in views {
                if let Ok(diff) = self.build_view_diff(vid) {
                    out.push((vid, ServerMessage::ViewUpdate(Box::new(diff))));
                }
            }
        }
        Ok(out)
    }

    /// The values in a register (`"` is the default one).
    pub fn register_values(&self, register: char) -> Option<&[String]> {
        self.registers.values(register)
    }

    /// Shares the message history with the services (which keep it).
    pub fn set_message_log(&mut self, log: Arc<MessageLog>) {
        self.messages = log;
    }

    pub fn messages(&self) -> &Arc<MessageLog> {
        &self.messages
    }

    /// What a query needs from the open documents: cheap clones of their ropes.
    pub fn query_context(&self) -> QueryContext {
        QueryContext {
            docs: self
                .documents
                .values()
                .filter_map(|m| {
                    Some(OpenDoc {
                        id: m.id,
                        path: m.path.clone()?,
                        version: m.doc.snapshot().version().clone(),
                        rope: m.doc.rope().clone(),
                        dirty: m.doc.is_dirty(),
                    })
                })
                .collect(),
            capture: self.capture_status(),
        }
    }

    pub(crate) fn config_paths(&self) -> Option<&ConfigPaths> {
        self.config_paths.as_ref()
    }

    pub fn config(&self) -> &EditorConfig {
        &self.config
    }

    pub fn client_config_spec(&self) -> ClientConfigSpec {
        self.config.to_client_spec().unwrap_or_default()
    }

    fn layout_options(&self) -> LayoutOptions {
        LayoutOptions {
            line_numbers: self.config.ui.line_numbers,
            relative_line_numbers: self.config.ui.relative_line_numbers,
            statusline: self.config.ui.statusline,
            tab_width: self.config.editor.tab_width,
        }
    }

    /// Opens an in-memory scratch document with `initial_text`.
    pub fn open_scratch_document(&mut self, initial_text: impl Into<String>) -> DocumentId {
        let id = DocumentId(self.next_doc_id);
        self.next_doc_id += 1;
        let mut doc = Document::new(initial_text);
        doc.set_syntax_options(self.config.syntax.into());
        doc.set_tab_config(
            self.config.editor.tab_width,
            self.config.editor.insert_spaces,
        );
        self.documents.insert(
            id,
            ManagedDocument {
                id,
                path: None,
                title: "[scratch]".to_owned(),
                doc,
                disk_generation: 0,
                disk_synced: false,
                read_only: false,
                diagnostics: Vec::new(),
                plugin_version: (0, clock::Global::default()),
            },
        );
        id
    }

    /// Sets the Tree-sitter language on an already-open document (useful for scratch buffers).
    pub fn set_document_language(&mut self, doc_id: DocumentId, language: Option<LanguageId>) {
        if let Some(managed) = self.documents.get_mut(&doc_id) {
            managed.doc.set_language(language);
        }
    }

    /// Hands out a reparse job for every document whose syntax tree is stale.
    ///
    /// Run the jobs without holding the server (parsing can take seconds on large or broken
    /// files) and pass each result to [`Self::finish_syntax_job`].
    pub fn take_syntax_jobs(&mut self) -> Vec<(DocumentId, ParseJob)> {
        self.documents
            .iter_mut()
            .filter_map(|(&id, managed)| managed.doc.take_parse_job().map(|job| (id, job)))
            .collect()
    }

    /// Installs a finished parse and returns refreshed view updates for every pane on `doc_id`.
    pub fn finish_syntax_job(
        &mut self,
        doc_id: DocumentId,
        parsed: ParsedTree,
    ) -> Vec<(ViewId, ServerMessage)> {
        let installed = self
            .documents
            .get_mut(&doc_id)
            .is_some_and(|managed| managed.doc.finish_parse(parsed));
        if !installed {
            return Vec::new();
        }
        self.build_diffs_for_document(doc_id)
            .into_iter()
            .map(|diff| (diff.view_id, ServerMessage::ViewUpdate(Box::new(diff))))
            .collect()
    }

    /// Takes back a job from [`Self::take_syntax_jobs`] that could not be run.
    pub fn cancel_syntax_job(&mut self, doc_id: DocumentId, job: ParseJob) {
        if let Some(managed) = self.documents.get_mut(&doc_id) {
            managed.doc.cancel_parse(job);
        }
    }

    /// Runs every pending parse on the calling thread (deterministic harnesses and tests).
    pub fn parse_syntax_now(&mut self) -> Vec<(ViewId, ServerMessage)> {
        let mut updates = Vec::new();
        loop {
            let jobs = self.take_syntax_jobs();
            if jobs.is_empty() {
                return updates;
            }
            for (doc_id, job) in jobs {
                updates.extend(self.finish_syntax_job(doc_id, job.run()));
            }
        }
    }

    /// Opens a file from disk (or creates an empty buffer bound to `path` if it does not exist yet).
    pub fn open_file(&mut self, path: &Path) -> Result<DocumentId> {
        let canonical = canonicalize_or_normalize(path);
        if let Some(&existing) = self.path_index.get(&canonical) {
            return Ok(existing);
        }

        let initial_text = match std::fs::read_to_string(&canonical) {
            Ok(s) => s,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => String::new(),
            Err(e) => {
                return Err(e).with_context(|| format!("failed to read {}", canonical.display()));
            }
        };

        let title = canonical
            .file_name()
            .and_then(|n| n.to_str())
            .map_or_else(|| canonical.display().to_string(), str::to_owned);

        let id = DocumentId(self.next_doc_id);
        self.next_doc_id += 1;
        let mut doc = Document::new(initial_text);
        doc.set_syntax_options(self.config.syntax.into());
        doc.set_tab_config(
            self.config.editor.tab_width,
            self.config.editor.insert_spaces,
        );
        doc.set_language(LanguageId::from_path(&canonical));
        self.documents.insert(
            id,
            ManagedDocument {
                id,
                path: Some(canonical.clone()),
                title,
                doc,
                disk_generation: 0,
                disk_synced: true,
                read_only: false,
                diagnostics: Vec::new(),
                plugin_version: (0, clock::Global::default()),
            },
        );
        self.watch_dir_of(&canonical);
        self.path_index.insert(canonical, id);
        Ok(id)
    }

    /// Drops `doc_id` and stops tracking its file.
    fn remove_document(&mut self, doc_id: DocumentId) {
        if let Some(path) = self.documents.remove(&doc_id).and_then(|m| m.path) {
            self.path_index.remove(&path);
            self.unwatch_dir_of(&path);
        }
    }

    fn watch_dir_of(&mut self, path: &Path) {
        let Some(dir) = path.parent() else {
            return;
        };
        let count = self.watched_dirs.entry(dir.to_path_buf()).or_insert(0);
        *count += 1;
        if *count == 1 {
            self.watch_changes
                .push(WatchChange::Watch(dir.to_path_buf()));
        }
    }

    fn unwatch_dir_of(&mut self, path: &Path) {
        let Some(dir) = path.parent() else {
            return;
        };
        let Some(count) = self.watched_dirs.get_mut(dir) else {
            return;
        };
        *count -= 1;
        if *count == 0 {
            self.watched_dirs.remove(dir);
            self.watch_changes
                .push(WatchChange::Unwatch(dir.to_path_buf()));
        }
    }

    /// Takes the directories to start or stop watching since the last call, in order.
    pub fn take_watch_changes(&mut self) -> Vec<WatchChange> {
        std::mem::take(&mut self.watch_changes)
    }

    /// Returns the files of the open documents directly inside `dir`.
    pub fn document_paths_in(&self, dir: &Path) -> Vec<PathBuf> {
        self.path_index
            .keys()
            .filter(|p| p.parent() == Some(dir))
            .cloned()
            .collect()
    }

    /// Maps a path the file watcher reported to the open document bound to it, if any.
    pub fn disk_watch_target(&self, path: &Path) -> Option<DiskWatchTarget> {
        self.disk_watch_target_of_key(path)
            .or_else(|| self.disk_watch_target_of_key(&canonicalize_or_normalize(path)))
    }

    /// [`Self::disk_watch_target`] for a path already passed through
    /// [`canonicalize_or_normalize`]. It never touches the filesystem, so the watcher calls it
    /// under the server lock.
    pub(crate) fn disk_watch_target_of_key(&self, key: &Path) -> Option<DiskWatchTarget> {
        let &doc_id = self.path_index.get(key)?;
        let managed = self.documents.get(&doc_id)?;
        Some(DiskWatchTarget {
            document_id: doc_id,
            generation: managed.disk_generation,
        })
    }

    /// Merges `disk_text`, read from the file behind `target`, into its document under
    /// `Actor::External`, and returns the diffs of every view showing it.
    ///
    /// Unsaved human edits stay: the write is diffed against the document's disk snapshot,
    /// not its live text. A read that a save or another ingest overtook since `target` was
    /// taken is dropped, since the file has changed since and the watcher reports that change
    /// separately. Our own saves come back as a write equal to the snapshot and change nothing.
    pub fn ingest_disk_change(
        &mut self,
        target: DiskWatchTarget,
        disk_text: &str,
    ) -> Vec<ViewDiff> {
        let Some(managed) = self.documents.get_mut(&target.document_id) else {
            return Vec::new();
        };
        if !managed.disk_synced {
            return Vec::new();
        }
        if managed.disk_generation != target.generation {
            log::debug!(
                "{} changed while it was read; skipping the stale read",
                managed.title
            );
            return Vec::new();
        }
        if managed.doc.apply_external_disk_write(disk_text).is_none() {
            return Vec::new();
        }
        managed.disk_generation += 1;
        log::debug!("merged an external write into {}", managed.title);
        self.build_diffs_for_document(target.document_id)
    }

    /// Returns the live text of `doc_id` if present.
    pub fn document_text(&self, doc_id: DocumentId) -> Option<String> {
        self.documents.get(&doc_id).map(|m| m.doc.text())
    }

    /// Returns a reference to the underlying [`Document`] if present.
    pub fn document(&self, doc_id: DocumentId) -> Option<&Document> {
        self.documents.get(&doc_id).map(|m| &m.doc)
    }

    /// Returns the current modal state of `view_id`, if active.
    pub fn view_mode(&self, view_id: ViewId) -> Option<Mode> {
        self.views.get(&view_id).map(|v| v.view_ctx.mode())
    }

    /// Returns the active [`DialectKind`] of `view_id`, if active.
    pub fn view_dialect_kind(&self, view_id: ViewId) -> Option<DialectKind> {
        self.views.get(&view_id).map(|v| v.dialect_kind)
    }

    /// Saves `doc_id` to its bound file path and updates its CRDT disk branch.
    pub fn save_document(&mut self, doc_id: DocumentId) -> Result<()> {
        let managed = self
            .documents
            .get_mut(&doc_id)
            .ok_or_else(|| anyhow!("unknown document {doc_id}"))?;
        let path = managed
            .path
            .as_ref()
            .ok_or_else(|| anyhow!("scratch buffer {doc_id} has no file path"))?;
        let mut created_dir = None;
        if let Some(parent) = path.parent()
            && !parent.as_os_str().is_empty()
            && !parent.is_dir()
        {
            std::fs::create_dir_all(parent).with_context(|| {
                format!("failed to create parent directory {}", parent.display())
            })?;
            created_dir = Some(parent.to_path_buf());
        }
        // Merge a write the watcher has not delivered yet, so saving does not overwrite it. A
        // write landing between this read and the write below is still lost.
        if managed.disk_synced
            && let Some(on_disk) = read_disk_text(path)
        {
            managed.doc.apply_external_disk_write(&on_disk);
        }
        std::fs::write(path, managed.doc.text())
            .with_context(|| format!("failed to write {}", path.display()))?;
        managed.doc.reset_disk_snapshot_to_buffer();
        managed.disk_generation += 1;
        managed.disk_synced = true;
        self.lsp.note_saved(doc_id);
        self.plugin_events.note_saved(doc_id);
        // The watcher could not watch the directory while it was missing, and the count says it
        // is watched, so nothing else would ask again.
        if let Some(dir) = created_dir {
            let watch = WatchChange::Watch(dir);
            if !self.watch_changes.contains(&watch) {
                self.watch_changes.push(watch);
            }
        }
        Ok(())
    }

    fn bind_document_path(&mut self, doc_id: DocumentId, path: &Path) -> Result<PathBuf> {
        let canonical = canonicalize_or_normalize(path);
        // Two documents on one file would make the save merge and the watcher's routing
        // ambiguous, and dropping either would unbind the other's path.
        if let Some(&other) = self.path_index.get(&canonical)
            && other != doc_id
        {
            bail!("{} is already open in another buffer", canonical.display());
        }
        let title = canonical
            .file_name()
            .and_then(|n| n.to_str())
            .map_or_else(|| canonical.display().to_string(), str::to_owned);
        let old_path = {
            let managed = self
                .documents
                .get_mut(&doc_id)
                .ok_or_else(|| anyhow!("unknown document {doc_id}"))?;
            let old = managed.path.replace(canonical.clone());
            if old.as_ref() != Some(&canonical) {
                managed.disk_synced = false;
            }
            managed.title = title;
            managed.doc.set_language(LanguageId::from_path(&canonical));
            old
        };
        // `:w <its own path>` keeps the binding; unwatching first would drop the directory's
        // count to zero and make the watcher reinstall the watch and reread every file in it.
        if old_path.as_ref() != Some(&canonical) {
            if let Some(old) = old_path {
                self.path_index.remove(&old);
                self.unwatch_dir_of(&old);
            }
            self.watch_dir_of(&canonical);
            self.path_index.insert(canonical.clone(), doc_id);
        }
        Ok(canonical)
    }

    /// Applies a validated [`EditorConfig`] across all open documents and active views.
    pub fn apply_config(&mut self, next: EditorConfig) {
        let dialect_changed = self.config.dialect != next.dialect;
        let next_dialect = DialectKind::from(next.dialect);
        let syntax_opts: SyntaxOptions = next.syntax.into();
        let tab_width = next.editor.tab_width;
        let insert_spaces = next.editor.insert_spaces;
        self.config = next;

        for managed in self.documents.values_mut() {
            managed.doc.set_syntax_options(syntax_opts);
            managed.doc.set_tab_config(tab_width, insert_spaces);
        }

        if dialect_changed {
            let view_ids: Vec<ViewId> = self.views.keys().copied().collect();
            for vid in view_ids {
                if let Some(view) = self.views.get_mut(&vid)
                    && let Some(managed) = self.documents.get_mut(&view.document_id)
                {
                    managed.doc.close_view_context(&mut view.view_ctx);
                    view.dialect_kind = next_dialect;
                    view.dialect = create_dialect(next_dialect);
                }
            }
        }
    }

    /// Merges an external disk rewrite into `doc_id` under `Actor::External` and returns
    /// incremental [`ViewDiff`] updates for every view attached to `doc_id`.
    pub fn apply_external_write(
        &mut self,
        doc_id: DocumentId,
        new_disk_text: &str,
    ) -> Vec<ViewDiff> {
        let Some(managed) = self.documents.get_mut(&doc_id) else {
            return Vec::new();
        };
        if managed
            .doc
            .apply_external_disk_write(new_disk_text)
            .is_none()
        {
            return Vec::new();
        }
        managed.disk_generation += 1;
        self.build_diffs_for_document(doc_id)
    }

    /// Undoes the most recent external-actor transaction on `doc_id` and diffs all attached views.
    pub fn undo_external(&mut self, doc_id: DocumentId) -> Vec<ViewDiff> {
        let Some(managed) = self.documents.get_mut(&doc_id) else {
            return Vec::new();
        };
        if !managed.doc.undo_actor(Actor::External) {
            return Vec::new();
        }
        self.build_diffs_for_document(doc_id)
    }

    /// Redoes the most recently undone external-actor transaction on `doc_id` and diffs all attached views.
    pub fn redo_external(&mut self, doc_id: DocumentId) -> Vec<ViewDiff> {
        let Some(managed) = self.documents.get_mut(&doc_id) else {
            return Vec::new();
        };
        if !managed.doc.redo_actor(Actor::External) {
            return Vec::new();
        }
        self.build_diffs_for_document(doc_id)
    }

    /// Removes an active view session and closes its per-view transaction state cleanly.
    pub fn detach_view(&mut self, view_id: ViewId) -> bool {
        let Some(mut view) = self.views.remove(&view_id) else {
            return false;
        };
        if let Some(managed) = self.documents.get_mut(&view.document_id) {
            managed.doc.close_view_context(&mut view.view_ctx);
        }
        true
    }

    /// Returns the number of currently active views across all documents.
    pub fn active_view_count(&self) -> usize {
        self.views.len()
    }

    /// Returns the [`DocumentId`] a view is attached to.
    pub fn view_document(&self, view_id: ViewId) -> Option<DocumentId> {
        self.views.get(&view_id).map(|v| v.document_id)
    }

    /// Computes a full [`ViewDiff`] snapshot for `view_id` without mutating incremental diff state.
    pub fn full_view_diff(&self, view_id: ViewId) -> Result<ViewDiff> {
        let view = self
            .views
            .get(&view_id)
            .ok_or_else(|| anyhow!("unknown view {view_id}"))?;
        let managed = self
            .documents
            .get(&view.document_id)
            .ok_or_else(|| anyhow!("unknown document {}", view.document_id))?;

        let layout = self.layout_options();
        let mut top_line = view.top_line;
        let mut sub_line_row_offset = view.sub_line_row_offset;
        let snapshot = compute_view_snapshot(
            managed,
            &view.view_ctx,
            view.size,
            layout,
            &mut top_line,
            &mut sub_line_row_offset,
        );

        Ok(ViewDiff {
            view_id: view.id,
            document_id: managed.id,
            revision: view.revision,
            ack_seq: view.ack_seq,
            is_full: true,
            viewport: ViewportState {
                top_line,
                sub_line_row_offset,
                total_lines: snapshot.total_lines,
                size: view.size,
            },
            mode: view.view_ctx.mode(),
            dirty: managed.doc.is_dirty(),
            title: Some(managed.title.clone()),
            line_ops: vec![LinePatchOp::Splice {
                index: 0,
                delete_count: 0,
                insert: snapshot.visible_lines,
            }],
            selections: snapshot.selections,
            prompt: view.prompt.as_ref().map(ActivePrompt::to_view),
            status_message: view.status_message.clone(),
            picker: view.nav.picker.as_ref().map(nav::Picker::to_view),
            popup: view.nav.popup.clone(),
            indicators: self.indicators.clone(),
            read_only: managed.read_only,
        })
    }

    /// Processes a single [`ClientMessage`] and produces direct replies and multi-pane broadcasts.
    pub fn handle_client_message(&mut self, msg: ClientMessage) -> HandleOutcome {
        match msg {
            ClientMessage::Hello {
                protocol_version, ..
            } => {
                if protocol_version != PROTOCOL_VERSION {
                    return HandleOutcome::error(
                        None,
                        format!(
                            "protocol version mismatch: client={protocol_version}, server={PROTOCOL_VERSION}"
                        ),
                    );
                }
                HandleOutcome::replies(vec![
                    ServerMessage::Welcome {
                        protocol_version: PROTOCOL_VERSION,
                    },
                    ServerMessage::ClientConfig(Box::new(self.client_config_spec())),
                ])
            }
            ClientMessage::AttachView { document, size } => self.handle_attach_view(document, size),
            ClientMessage::Input {
                view_id,
                seq,
                event,
            } => self.handle_input(view_id, seq, event),
            ClientMessage::Resize { view_id, size } => self.handle_resize(view_id, size),
            ClientMessage::RequestFullSync { view_id } => self.handle_full_sync(view_id),
            ClientMessage::Save { view_id } => self.handle_save(view_id),
            ClientMessage::DetachView { view_id } => HandleOutcome {
                detached_view: self.detach_view(view_id).then_some(view_id),
                ..HandleOutcome::default()
            },
            ClientMessage::Shutdown => HandleOutcome {
                direct_replies: vec![ServerMessage::ShutdownAck],
                should_shutdown: true,
                ..HandleOutcome::default()
            },
            ClientMessage::Query { id, query } => HandleOutcome {
                jobs: vec![Job::Query {
                    id,
                    query,
                    ctx: self.query_context(),
                }],
                ..HandleOutcome::default()
            },
            ClientMessage::Subscribe { topics } => HandleOutcome {
                subscribe: Some(topics),
                ..HandleOutcome::default()
            },
            ClientMessage::PostMessage {
                level,
                source,
                text,
            } => {
                self.messages.post(
                    level,
                    &format!("client:{source}"),
                    &text,
                    level <= MessageLevel::Warning,
                );
                HandleOutcome::none()
            }
            ClientMessage::Capture(ev) => self.handle_capture(ev),
            ClientMessage::LspRequest {
                id,
                path,
                method,
                params,
            } => HandleOutcome {
                jobs: vec![Job::Lsp {
                    id,
                    path: PathBuf::from(path),
                    method,
                    params,
                }],
                ..HandleOutcome::default()
            },
            ClientMessage::ApplyEdits { id, edits } => match self.apply_plugin_edits(&edits) {
                Ok(broadcasts) => HandleOutcome {
                    direct_replies: vec![ServerMessage::EditsApplied { id, error: None }],
                    broadcasts,
                    ..HandleOutcome::default()
                },
                Err(e) => HandleOutcome::reply(ServerMessage::EditsApplied {
                    id,
                    error: Some(format!("{e:#}")),
                }),
            },
        }
    }

    fn handle_attach_view(
        &mut self,
        document: Option<String>,
        size: ViewportSize,
    ) -> HandleOutcome {
        let clamped_size = ViewportSize::new(size.width.max(1), size.height.max(1));

        let doc_id = match document {
            Some(path_str) => match self.open_file(Path::new(&path_str)) {
                Ok(id) => id,
                Err(e) => return HandleOutcome::error(None, e.to_string()),
            },
            None => {
                if let Some(&first_id) = self.documents.keys().min() {
                    first_id
                } else {
                    self.open_scratch_document("")
                }
            }
        };

        let Some(managed) = self.documents.get(&doc_id) else {
            return HandleOutcome::error(None, format!("unknown document {doc_id}"));
        };
        let view_ctx = managed.doc.new_view_context();
        let dialect_kind = DialectKind::from(self.config.dialect);

        let vid = ViewId(self.next_view_id);
        self.next_view_id += 1;

        self.views.insert(
            vid,
            ViewSession {
                id: vid,
                document_id: doc_id,
                view_ctx,
                dialect_kind,
                dialect: create_dialect(dialect_kind),
                size: clamped_size,
                top_line: 0,
                sub_line_row_offset: 0,
                revision: 0,
                ack_seq: 0,
                sent_state: None,
                prompt: None,
                status_message: None,
                nav: nav::NavState::default(),
                keys_pending: Vec::new(),
            },
        );

        let diff = match self.build_view_diff(vid) {
            Ok(d) => d,
            Err(e) => return HandleOutcome::error(Some(vid), e.to_string()),
        };

        HandleOutcome {
            direct_replies: vec![
                ServerMessage::ViewAttached {
                    view_id: vid,
                    document_id: doc_id,
                },
                ServerMessage::ViewUpdate(Box::new(diff)),
            ],
            attached_view: Some(vid),
            ..HandleOutcome::default()
        }
    }

    fn handle_input(&mut self, view_id: ViewId, seq: u64, event: InputEvent) -> HandleOutcome {
        self.handle_input_with(view_id, seq, event, true)
    }

    /// Handles `event`, matching keys against `keymap` first when `keymap` is set.
    fn handle_input_with(
        &mut self,
        view_id: ViewId,
        seq: u64,
        event: InputEvent,
        keymap: bool,
    ) -> HandleOutcome {
        let Some(doc_id) = self.views.get(&view_id).map(|v| v.document_id) else {
            return HandleOutcome::error(Some(view_id), format!("unknown view {view_id}"));
        };

        // Clear transient status banner on any new input.
        if let Some(view) = self.views.get_mut(&view_id) {
            view.ack_seq = seq;
            view.status_message = None;
            // A binding is typed in one go: a popup, picker, prompt or paste in between ends it.
            if view.nav.popup.is_some()
                || view.nav.picker.is_some()
                || view.prompt.is_some()
                || !event_is_key(&event)
            {
                view.keys_pending.clear();
            }
            if view.nav.popup.take().is_some()
                && matches!(&event, InputEvent::Key(k) if k.code == KeyCode::Escape)
            {
                return self.reply_view_diff(view_id);
            }
            if view.nav.picker.is_some() {
                return self.handle_picker_input(view_id, event);
            }
            if view.prompt.is_some() {
                return self.handle_prompt_input(view_id, event);
            }
            if keymap
                && let InputEvent::Key(key) = event
                && !view.dialect.has_pending_input()
            {
                let mode = view.dialect.mode();
                view.keys_pending.push(key);
                match self
                    .config
                    .keymap
                    .lookup(view.dialect_kind, mode, &view.keys_pending)
                {
                    KeyMatch::Command(line) => {
                        let line = line.to_owned();
                        view.keys_pending.clear();
                        return self.execute_command_prompt(view_id, &line);
                    }
                    KeyMatch::Prefix => return self.reply_view_diff(view_id),
                    KeyMatch::None => {
                        // Keys that started a binding but did not finish one go to the
                        // editor as typed; the last may start another binding.
                        let mut keys = std::mem::take(&mut view.keys_pending);
                        keys.pop();
                        if !keys.is_empty() {
                            let mut outcome = HandleOutcome::none();
                            for k in keys {
                                let replayed =
                                    self.handle_input_with(view_id, seq, InputEvent::Key(k), false);
                                outcome = outcome.then(replayed);
                            }
                            return outcome.then(self.handle_input_with(view_id, seq, event, true));
                        }
                    }
                }
            }
            if view.dialect.mode() == Mode::Normal
                && !view.dialect.has_pending_input()
                && let InputEvent::Key(key) = &event
                && !key.modifiers.contains(Modifiers::CTRL)
                && !key.modifiers.contains(Modifiers::ALT)
            {
                if key.code == KeyCode::Char(':') {
                    view.prompt = Some(ActivePrompt::new(PromptKind::Command));
                    return self.reply_view_diff(view_id);
                }
                if key.code == KeyCode::Char('/') {
                    view.prompt = Some(ActivePrompt::new(PromptKind::Search));
                    return self.reply_view_diff(view_id);
                }
            }
        }

        let mut nav_cmds: Vec<editor_core::NavCommand> = Vec::new();
        let (before_version, before_dirty) = {
            let Some(view) = self.views.get_mut(&view_id) else {
                return HandleOutcome::error(Some(view_id), format!("unknown view {view_id}"));
            };
            let Some(managed) = self.documents.get_mut(&doc_id) else {
                return HandleOutcome::error(Some(view_id), format!("unknown document {doc_id}"));
            };
            let before_ver = managed.doc.snapshot().version.clone();
            let before_dirty = managed.doc.is_dirty();

            match event {
                InputEvent::Key(key) => {
                    let mut cmds = view.dialect.on_key(key);
                    if managed.read_only {
                        let before = cmds.len();
                        cmds.retain(|c| match c {
                            Command::Edit(
                                EditCommand::Yank { .. } | EditCommand::YankLinewise { .. },
                            ) => true,
                            Command::Edit(_) | Command::History(_) => false,
                            Command::SetMode(m) => *m != Mode::Insert,
                            _ => true,
                        });
                        if cmds.len() != before {
                            view.dialect.reset();
                            view.status_message = Some(format!("{} is read-only", managed.title));
                        }
                    }
                    let (navs, cmds): (Vec<Command>, Vec<Command>) = cmds
                        .into_iter()
                        .partition(|c| matches!(c, Command::Navigate(_)));
                    managed
                        .doc
                        .execute_all_for(&mut view.view_ctx, &mut self.registers, cmds);
                    nav_cmds.extend(navs.into_iter().filter_map(|c| match c {
                        Command::Navigate(n) => Some(n),
                        _ => None,
                    }));
                }
                InputEvent::Paste(_) if managed.read_only => {
                    view.status_message = Some(format!("{} is read-only", managed.title));
                }
                InputEvent::Paste(text) => {
                    if !text.is_empty() {
                        if view.dialect.mode() == Mode::Insert {
                            managed.doc.execute_for(
                                &mut view.view_ctx,
                                &mut self.registers,
                                Command::Edit(EditCommand::InsertText(text)),
                            );
                        } else {
                            managed.doc.execute_all_for(
                                &mut view.view_ctx,
                                &mut self.registers,
                                [
                                    Command::History(HistoryCommand::BeginTransaction),
                                    Command::Edit(EditCommand::InsertText(text)),
                                    Command::History(HistoryCommand::CommitTransaction),
                                ],
                            );
                        }
                    }
                }
            }
            (before_ver, before_dirty)
        };

        let doc_changed = self.documents.get(&doc_id).is_some_and(|m| {
            m.doc.snapshot().version != before_version || m.doc.is_dirty() != before_dirty
        });
        let mut jobs = Vec::new();
        for nav in nav_cmds {
            jobs.extend(self.run_nav(view_id, nav));
        }

        let diff = match self.build_view_diff(view_id) {
            Ok(d) => d,
            Err(e) => return HandleOutcome::error(Some(view_id), e.to_string()),
        };
        let mut outcome = HandleOutcome::reply(ServerMessage::ViewUpdate(Box::new(diff)));
        if doc_changed {
            outcome.broadcasts = self.broadcasts_for_other_views(doc_id, view_id);
        }
        outcome.jobs = jobs;
        outcome
    }

    fn handle_prompt_input(&mut self, view_id: ViewId, event: InputEvent) -> HandleOutcome {
        let submitted = {
            let Some(view) = self.views.get_mut(&view_id) else {
                return HandleOutcome::error(Some(view_id), format!("unknown view {view_id}"));
            };
            let Some(prompt) = view.prompt.as_mut() else {
                return self.reply_view_diff(view_id);
            };
            match event {
                InputEvent::Paste(text) => {
                    let single_line = text.replace(['\r', '\n'], " ");
                    prompt.input.insert_str(prompt.cursor_byte, &single_line);
                    prompt.cursor_byte += single_line.len();
                    None
                }
                InputEvent::Key(key) => match (key.code, key.modifiers) {
                    (KeyCode::Escape, _) => {
                        view.prompt = None;
                        None
                    }
                    (KeyCode::Enter, _) => view.prompt.take(),
                    (KeyCode::Backspace, _) => {
                        if prompt.input.is_empty() {
                            view.prompt = None;
                        } else if prompt.cursor_byte > 0 {
                            let prev = prompt.input[..prompt.cursor_byte]
                                .char_indices()
                                .next_back()
                                .map_or(0, |(idx, _)| idx);
                            prompt.input.drain(prev..prompt.cursor_byte);
                            prompt.cursor_byte = prev;
                        }
                        None
                    }
                    (KeyCode::Delete, _) => {
                        if prompt.cursor_byte < prompt.input.len() {
                            let next = prompt.input[prompt.cursor_byte..]
                                .chars()
                                .next()
                                .map_or(0, char::len_utf8);
                            prompt
                                .input
                                .drain(prompt.cursor_byte..prompt.cursor_byte + next);
                        }
                        None
                    }
                    (KeyCode::Left, _) => {
                        if prompt.cursor_byte > 0 {
                            prompt.cursor_byte = prompt.input[..prompt.cursor_byte]
                                .char_indices()
                                .next_back()
                                .map_or(0, |(idx, _)| idx);
                        }
                        None
                    }
                    (KeyCode::Right, _) => {
                        if prompt.cursor_byte < prompt.input.len() {
                            let next = prompt.input[prompt.cursor_byte..]
                                .chars()
                                .next()
                                .map_or(0, char::len_utf8);
                            prompt.cursor_byte += next;
                        }
                        None
                    }
                    (KeyCode::Home, _) => {
                        prompt.cursor_byte = 0;
                        None
                    }
                    (KeyCode::End, _) => {
                        prompt.cursor_byte = prompt.input.len();
                        None
                    }
                    (KeyCode::Char(ch), mods)
                        if !mods.contains(Modifiers::CTRL) && !mods.contains(Modifiers::ALT) =>
                    {
                        prompt.input.insert(prompt.cursor_byte, ch);
                        prompt.cursor_byte += ch.len_utf8();
                        None
                    }
                    _ => None,
                },
            }
        };

        let Some(prompt) = submitted else {
            return self.reply_view_diff(view_id);
        };

        match prompt.kind {
            PromptKind::Search => self.execute_search_prompt(view_id, &prompt.input),
            PromptKind::Command => self.execute_command_prompt(view_id, &prompt.input),
        }
    }

    fn execute_search_prompt(&mut self, view_id: ViewId, query: &str) -> HandleOutcome {
        if !query.is_empty() {
            self.registers.set_search_pattern(query);
            if let Some(view) = self.views.get_mut(&view_id)
                && let Some(managed) = self.documents.get_mut(&view.document_id)
            {
                managed.doc.execute_for(
                    &mut view.view_ctx,
                    &mut self.registers,
                    Command::Select(SelectionTransform::SearchNext {
                        dir: Direction::Forward,
                        count: 1,
                        behavior: MoveBehavior::Move,
                    }),
                );
                if view.dialect_kind == DialectKind::Vim {
                    managed.doc.execute_for(
                        &mut view.view_ctx,
                        &mut self.registers,
                        Command::Select(SelectionTransform::PlacePointAtStart),
                    );
                }
            }
        }
        self.reply_view_diff(view_id)
    }

    fn execute_command_prompt(&mut self, view_id: ViewId, raw: &str) -> HandleOutcome {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return self.reply_view_diff(view_id);
        }

        let mut parts = trimmed.splitn(2, char::is_whitespace);
        let cmd = parts.next().unwrap_or("");
        let arg = parts.next().map(str::trim).filter(|s| !s.is_empty());

        match cmd {
            "w" | "write" => {
                let Some(doc_id) = self.views.get(&view_id).map(|v| v.document_id) else {
                    return HandleOutcome::error(Some(view_id), format!("unknown view {view_id}"));
                };
                if let Some(target_path) = arg
                    && let Err(e) = self.bind_document_path(doc_id, Path::new(target_path))
                {
                    return HandleOutcome::error(Some(view_id), e.to_string());
                }
                self.finish_save_for_view(view_id, doc_id, false)
            }
            "q" | "quit" => {
                if self.abandons_unsaved_changes(view_id) {
                    return HandleOutcome::error(
                        Some(view_id),
                        "unsaved changes (add ! to override)",
                    );
                }
                self.detach_view(view_id);
                HandleOutcome {
                    direct_replies: vec![ServerMessage::ViewDetached { view_id }],
                    detached_view: Some(view_id),
                    ..HandleOutcome::default()
                }
            }
            "q!" | "quit!" => {
                self.detach_view(view_id);
                HandleOutcome {
                    direct_replies: vec![ServerMessage::ViewDetached { view_id }],
                    detached_view: Some(view_id),
                    ..HandleOutcome::default()
                }
            }
            "wq" | "x" => {
                let Some(doc_id) = self.views.get(&view_id).map(|v| v.document_id) else {
                    return HandleOutcome::error(Some(view_id), format!("unknown view {view_id}"));
                };
                if let Some(target_path) = arg
                    && let Err(e) = self.bind_document_path(doc_id, Path::new(target_path))
                {
                    return HandleOutcome::error(Some(view_id), e.to_string());
                }
                self.finish_save_for_view(view_id, doc_id, true)
            }
            "e" | "edit" | "e!" | "edit!" => {
                let Some(path_str) = arg else {
                    return HandleOutcome::error(Some(view_id), "usage: :e <path>");
                };
                let discard_old = self.abandons_unsaved_changes(view_id);
                if discard_old && !cmd.ends_with('!') {
                    return HandleOutcome::error(
                        Some(view_id),
                        "unsaved changes (add ! to override)",
                    );
                }
                let new_doc_id = match self.open_file(Path::new(path_str)) {
                    Ok(id) => id,
                    Err(e) => return HandleOutcome::error(Some(view_id), e.to_string()),
                };
                let new_ctx = match self.documents.get(&new_doc_id) {
                    Some(m) => m.doc.new_view_context(),
                    None => return HandleOutcome::error(Some(view_id), "failed to open document"),
                };
                if let Some(view) = self.views.get_mut(&view_id) {
                    let old_doc_id = view.document_id;
                    if old_doc_id != new_doc_id
                        && let Some(old_doc) = self.documents.get_mut(&old_doc_id)
                    {
                        old_doc.doc.close_view_context(&mut view.view_ctx);
                    }
                    view.document_id = new_doc_id;
                    view.view_ctx = new_ctx;
                    view.dialect.reset();
                    view.top_line = 0;
                    view.sub_line_row_offset = 0;
                    view.sent_state = None;
                    // `:e!` throws the unsaved changes away; the next `:e` rereads the file.
                    // ponytail: `:e! <same file>` keeps the dirty buffer; a revert-from-disk
                    // command is the place for that.
                    if discard_old && old_doc_id != new_doc_id {
                        self.remove_document(old_doc_id);
                    }
                }
                self.reply_view_diff(view_id)
            }
            "dialect" => {
                let target_kind = match arg {
                    Some("helix") => DialectKind::Helix,
                    Some("vim") => DialectKind::Vim,
                    _ => return HandleOutcome::error(Some(view_id), "usage: :dialect <helix|vim>"),
                };
                if let Some(view) = self.views.get_mut(&view_id) {
                    if let Some(managed) = self.documents.get_mut(&view.document_id) {
                        managed.doc.close_view_context(&mut view.view_ctx);
                    }
                    view.dialect_kind = target_kind;
                    view.dialect = create_dialect(target_kind);
                    view.status_message = Some(format!(
                        "dialect: {}",
                        match target_kind {
                            DialectKind::Helix => "helix",
                            DialectKind::Vim => "vim",
                        }
                    ));
                }
                self.reply_view_diff(view_id)
            }
            "reload" => self.handle_config_reload(view_id),
            "output" | "capture" => self.show_capture(view_id),
            "ext" => self.handle_external_history(view_id, arg),
            other => self.queue_plugin_call(view_id, other, arg.unwrap_or("")),
        }
    }

    /// `:ext undo` / `:ext redo`: steps back or forward through the writes other programs made
    /// to the view's file, leaving the human's edits and undo history alone. Like any undo it
    /// changes only the buffer; `:w` writes it.
    fn handle_external_history(&mut self, view_id: ViewId, arg: Option<&str>) -> HandleOutcome {
        let redo = match arg {
            Some("undo") => false,
            Some("redo") => true,
            _ => return HandleOutcome::error(Some(view_id), "usage: :ext <undo|redo>"),
        };
        let Some(view) = self.views.get_mut(&view_id) else {
            return HandleOutcome::error(Some(view_id), format!("unknown view {view_id}"));
        };
        let doc_id = view.document_id;
        let Some(managed) = self.documents.get_mut(&doc_id) else {
            return HandleOutcome::error(Some(view_id), format!("unknown document {doc_id}"));
        };
        let changed = if redo {
            managed
                .doc
                .redo_actor_for(&mut view.view_ctx, Actor::External)
        } else {
            managed
                .doc
                .undo_actor_for(&mut view.view_ctx, Actor::External)
        };
        view.status_message = Some(
            match (redo, changed) {
                (false, true) => "undid an outside write",
                (false, false) => "no outside write to undo",
                (true, true) => "redid an outside write",
                (true, false) => "no outside write to redo",
            }
            .to_owned(),
        );
        let mut outcome = self.reply_view_diff(view_id);
        if changed {
            let others = self.broadcasts_for_other_views(doc_id, view_id);
            outcome.broadcasts.extend(others);
        }
        outcome
    }

    /// What to add to a reload's status when `next` changes plugin settings: plugins load
    /// once, at start.
    fn plugin_restart_note(&self, next: &EditorConfig) -> &'static str {
        if (&next.plugins, next.plugin_workers)
            == (&self.plugins_at_start.0, self.plugins_at_start.1)
        {
            ""
        } else {
            "; plugin changes apply after a restart"
        }
    }

    fn handle_config_reload(&mut self, view_id: ViewId) -> HandleOutcome {
        let Some(paths) = self.config_paths.clone() else {
            return HandleOutcome::error(Some(view_id), "no config path configured");
        };
        match load_config_with_cache(&paths) {
            Ok((next_cfg, _)) => {
                let note = self.plugin_restart_note(&next_cfg);
                self.apply_config(next_cfg);
                if let Some(view) = self.views.get_mut(&view_id) {
                    view.status_message = Some(format!("config reloaded{note}"));
                }
                let mut outcome = self.reply_view_diff(view_id);
                outcome
                    .global_broadcasts
                    .push(ServerMessage::ClientConfig(Box::new(
                        self.client_config_spec(),
                    )));
                let all_others: Vec<ViewId> = self
                    .views
                    .keys()
                    .copied()
                    .filter(|&vid| vid != view_id)
                    .collect();
                for vid in all_others {
                    if let Ok(diff) = self.build_view_diff(vid) {
                        outcome
                            .broadcasts
                            .push((vid, ServerMessage::ViewUpdate(Box::new(diff))));
                    }
                }
                outcome
            }
            Err(e) => HandleOutcome::error(Some(view_id), format!("config reload failed: {e}")),
        }
    }

    fn finish_save_for_view(
        &mut self,
        view_id: ViewId,
        doc_id: DocumentId,
        detach_after: bool,
    ) -> HandleOutcome {
        if let Err(e) = self.save_document(doc_id) {
            return HandleOutcome::error(Some(view_id), e.to_string());
        }

        let saved_is_config = self.config_paths.as_ref().is_some_and(|paths| {
            self.documents
                .get(&doc_id)
                .and_then(|m| m.path.as_ref())
                .is_some_and(|p| {
                    *p == canonicalize_or_normalize(&paths.config_path) || *p == paths.config_path
                })
        });

        let mut outcome = HandleOutcome::default();
        outcome.direct_replies.push(ServerMessage::Saved {
            document_id: doc_id,
        });

        let mut reload_error: Option<String> = None;
        let mut reload_note = "";
        if saved_is_config && let Some(paths) = self.config_paths.clone() {
            match load_config_with_cache(&paths) {
                Ok((next_cfg, _)) => {
                    reload_note = self.plugin_restart_note(&next_cfg);
                    self.apply_config(next_cfg);
                    outcome
                        .global_broadcasts
                        .push(ServerMessage::ClientConfig(Box::new(
                            self.client_config_spec(),
                        )));
                }
                Err(e) => {
                    reload_error = Some(format!("config reload failed: {e}"));
                }
            }
        }

        if detach_after {
            self.detach_view(view_id);
            outcome
                .direct_replies
                .push(ServerMessage::ViewDetached { view_id });
            outcome.detached_view = Some(view_id);
        } else {
            if let Some(view) = self.views.get_mut(&view_id)
                && reload_error.is_none()
            {
                view.status_message = self
                    .documents
                    .get(&doc_id)
                    .map(|m| format!("written {}{reload_note}", m.title));
            }
            match self.build_view_diff(view_id) {
                Ok(diff) => outcome
                    .direct_replies
                    .push(ServerMessage::ViewUpdate(Box::new(diff))),
                Err(e) => return HandleOutcome::error(Some(view_id), e.to_string()),
            }
            if let Some(err) = reload_error {
                outcome.direct_replies.push(ServerMessage::Error {
                    view_id: Some(view_id),
                    message: err,
                });
            }
        }

        if saved_is_config
            && outcome
                .global_broadcasts
                .iter()
                .any(|m| matches!(m, ServerMessage::ClientConfig(_)))
        {
            let all_others: Vec<ViewId> = self
                .views
                .keys()
                .copied()
                .filter(|&vid| vid != view_id)
                .collect();
            for vid in all_others {
                if let Ok(diff) = self.build_view_diff(vid) {
                    outcome
                        .broadcasts
                        .push((vid, ServerMessage::ViewUpdate(Box::new(diff))));
                }
            }
        } else {
            // Other panes on the document see it clean now, and see any write the save merged.
            outcome.broadcasts = self.broadcasts_for_other_views(doc_id, view_id);
        }
        outcome
    }

    fn handle_resize(&mut self, view_id: ViewId, size: ViewportSize) -> HandleOutcome {
        let Some(view) = self.views.get_mut(&view_id) else {
            return HandleOutcome::error(Some(view_id), format!("unknown view {view_id}"));
        };
        view.size = ViewportSize::new(size.width.max(1), size.height.max(1));
        self.reply_view_diff(view_id)
    }

    fn handle_full_sync(&mut self, view_id: ViewId) -> HandleOutcome {
        let Some(view) = self.views.get_mut(&view_id) else {
            return HandleOutcome::error(Some(view_id), format!("unknown view {view_id}"));
        };
        view.sent_state = None;
        self.reply_view_diff(view_id)
    }

    fn handle_save(&mut self, view_id: ViewId) -> HandleOutcome {
        let Some(doc_id) = self.views.get(&view_id).map(|v| v.document_id) else {
            return HandleOutcome::error(Some(view_id), format!("unknown view {view_id}"));
        };
        self.finish_save_for_view(view_id, doc_id, false)
    }

    fn reply_view_diff(&mut self, view_id: ViewId) -> HandleOutcome {
        match self.build_view_diff(view_id) {
            Ok(diff) => HandleOutcome::reply(ServerMessage::ViewUpdate(Box::new(diff))),
            Err(e) => HandleOutcome::error(Some(view_id), e.to_string()),
        }
    }

    /// True when `view_id` is the last view on a document with unsaved changes, so leaving it
    /// would strand those changes in a buffer no pane shows.
    fn abandons_unsaved_changes(&self, view_id: ViewId) -> bool {
        let Some(doc_id) = self.views.get(&view_id).map(|v| v.document_id) else {
            return false;
        };
        self.documents
            .get(&doc_id)
            .is_some_and(|m| m.doc.is_dirty())
            && !self
                .views
                .values()
                .any(|v| v.document_id == doc_id && v.id != view_id)
    }

    fn broadcasts_for_other_views(
        &mut self,
        doc_id: DocumentId,
        exclude_view: ViewId,
    ) -> Vec<(ViewId, ServerMessage)> {
        let target_ids: Vec<ViewId> = self
            .views
            .values()
            .filter(|v| v.document_id == doc_id && v.id != exclude_view)
            .map(|v| v.id)
            .collect();
        let mut out = Vec::with_capacity(target_ids.len());
        for vid in target_ids {
            if let Ok(diff) = self.build_view_diff(vid) {
                out.push((vid, ServerMessage::ViewUpdate(Box::new(diff))));
            }
        }
        out
    }

    fn build_diffs_for_document(&mut self, doc_id: DocumentId) -> Vec<ViewDiff> {
        let target_ids: Vec<ViewId> = self
            .views
            .values()
            .filter(|v| v.document_id == doc_id)
            .map(|v| v.id)
            .collect();
        let mut diffs = Vec::with_capacity(target_ids.len());
        for vid in target_ids {
            if let Ok(diff) = self.build_view_diff(vid) {
                diffs.push(diff);
            }
        }
        diffs
    }

    fn build_view_diff(&mut self, view_id: ViewId) -> Result<ViewDiff> {
        let layout = self.layout_options();
        let view = self
            .views
            .get_mut(&view_id)
            .ok_or_else(|| anyhow!("unknown view {view_id}"))?;
        let managed = self
            .documents
            .get(&view.document_id)
            .ok_or_else(|| anyhow!("unknown document {}", view.document_id))?;

        let snapshot = compute_view_snapshot(
            managed,
            &view.view_ctx,
            view.size,
            layout,
            &mut view.top_line,
            &mut view.sub_line_row_offset,
        );

        view.revision += 1;
        let (is_full, line_ops, title) = match &view.sent_state {
            None => (
                true,
                vec![LinePatchOp::Splice {
                    index: 0,
                    delete_count: 0,
                    insert: snapshot.visible_lines.clone(),
                }],
                Some(managed.title.clone()),
            ),
            Some(prev) => {
                let ops = compute_line_ops(&prev.lines, &snapshot.visible_lines);
                let title = (prev.title != managed.title).then(|| managed.title.clone());
                (false, ops, title)
            }
        };

        view.sent_state = Some(SentViewSnapshot {
            lines: snapshot.visible_lines,
            title: managed.title.clone(),
        });

        Ok(ViewDiff {
            view_id: view.id,
            document_id: managed.id,
            revision: view.revision,
            ack_seq: view.ack_seq,
            is_full,
            viewport: ViewportState {
                top_line: view.top_line,
                sub_line_row_offset: view.sub_line_row_offset,
                total_lines: snapshot.total_lines,
                size: view.size,
            },
            mode: view.view_ctx.mode(),
            dirty: managed.doc.is_dirty(),
            title,
            line_ops,
            selections: snapshot.selections,
            prompt: view.prompt.as_ref().map(ActivePrompt::to_view),
            status_message: view.status_message.clone(),
            picker: view.nav.picker.as_ref().map(nav::Picker::to_view),
            popup: view.nav.popup.clone(),
            indicators: self.indicators.clone(),
            read_only: managed.read_only,
        })
    }
}

struct ComputedViewSnapshot {
    total_lines: u32,
    visible_lines: Vec<VisibleLine>,
    selections: Vec<ViewSelection>,
}

fn compute_view_snapshot(
    managed: &ManagedDocument,
    view_ctx: &ViewContext,
    size: ViewportSize,
    layout: LayoutOptions,
    top_line: &mut u32,
    sub_line_row_offset: &mut u16,
) -> ComputedViewSnapshot {
    let doc = &managed.doc;
    let rope = doc.rope();
    let total_lines = rope.max_point().row + 1;
    let ed_rows = editor_rows_for(size.height, layout.statusline);
    let text_w = text_area_width_for(total_lines, size.width, layout.line_numbers);
    let tab_size = u32::from(layout.tab_width.max(1));

    let sel_set = doc.selections_for(view_ctx);
    let primary_ix = sel_set.primary_index();
    let mut selections = Vec::with_capacity(sel_set.len());
    let mut primary_cursor = TextPoint::new(0, 0);
    for (ix, r) in sel_set.ranges().iter().enumerate() {
        let s = rope.offset_to_point(r.from());
        let e = rope.offset_to_point(r.to());
        let c = rope.offset_to_point(r.cursor(rope));
        let is_primary = ix == primary_ix;
        let cursor_pt = TextPoint::new(c.row, c.column);
        if is_primary {
            primary_cursor = cursor_pt;
        }
        selections.push(ViewSelection {
            start: TextPoint::new(s.row, s.column),
            end: TextPoint::new(e.row, e.column),
            cursor: cursor_pt,
            is_primary,
        });
    }

    let mut scratch_line = String::new();
    scroll_into_view(
        rope,
        total_lines,
        text_w,
        tab_size,
        ed_rows,
        primary_cursor,
        top_line,
        sub_line_row_offset,
        &mut scratch_line,
    );

    let mut row_texts: Vec<String> = Vec::new();
    let mut acc_visual_rows: u32 = 0;
    let mut row = *top_line;
    while row < total_lines && acc_visual_rows < u32::from(ed_rows) {
        read_line_string(rope, row, &mut scratch_line);
        let vrows = visual_row_count_with_tab(&scratch_line, text_w, tab_size);
        let shown = if row == *top_line {
            vrows.saturating_sub(u32::from(*sub_line_row_offset))
        } else {
            vrows
        };
        acc_visual_rows = acc_visual_rows.saturating_add(shown);
        row_texts.push(scratch_line.clone());
        row += 1;
    }

    let syntax_spans_per_line = doc.highlight_lines(*top_line, row);
    let mut marks = lsp_sync::diagnostic_marks(managed, *top_line, row_texts.len());

    let visible_lines = row_texts
        .into_iter()
        .enumerate()
        .map(|(idx, text)| {
            let mut line = VisibleLine::with_spans(
                text,
                syntax_spans_per_line.get(idx).cloned().unwrap_or_default(),
            );
            if let Some((m, g)) = marks.get_mut(idx) {
                line.marks = std::mem::take(m);
                line.gutter = *g;
            }
            line
        })
        .collect();

    ComputedViewSnapshot {
        total_lines,
        visible_lines,
        selections,
    }
}

/// Canonicalizes `path`, or for a file that does not exist yet, its nearest existing ancestor
/// with the rest appended. The key then matches the canonical path the watcher reports once
/// the file is created, even under a symlinked directory (`/tmp` and `/var` on macOS).
pub(crate) fn canonicalize_or_normalize(path: &Path) -> PathBuf {
    if let Ok(canonical) = std::fs::canonicalize(path) {
        return canonical;
    }
    if let (Some(parent), Some(name)) = (path.parent(), path.file_name())
        && !parent.as_os_str().is_empty()
    {
        return canonicalize_or_normalize(parent).join(name);
    }
    if path.is_absolute() {
        path.to_path_buf()
    } else if let Ok(cwd) = std::env::current_dir() {
        cwd.join(path)
    } else {
        path.to_path_buf()
    }
}

fn read_line_string(rope: &Rope, row: u32, out: &mut String) {
    out.clear();
    let start = rope.point_to_offset(Point::new(row, 0));
    let len = rope.line_len(row) as usize;
    for chunk in rope.chunks_in_range(start..start + len) {
        out.push_str(chunk);
    }
}

#[allow(clippy::too_many_arguments)]
fn scroll_into_view(
    rope: &Rope,
    total_lines: u32,
    text_w: u16,
    tab_size: u32,
    ed_rows: u16,
    cursor: TextPoint,
    top_line: &mut u32,
    sub_line_row_offset: &mut u16,
    scratch: &mut String,
) {
    let max_line = total_lines.saturating_sub(1);
    *top_line = (*top_line).min(max_line);
    read_line_string(rope, *top_line, scratch);
    let top_vrows = visual_row_count_with_tab(scratch, text_w, tab_size);
    if u32::from(*sub_line_row_offset) >= top_vrows {
        *sub_line_row_offset = top_vrows.saturating_sub(1) as u16;
    }

    read_line_string(rope, cursor.line, scratch);
    let (cursor_sub_row, _) =
        byte_col_to_visual_pos_with_tab(scratch, cursor.column_byte, text_w, tab_size);

    if cursor.line < *top_line
        || (cursor.line == *top_line && cursor_sub_row < *sub_line_row_offset)
    {
        *top_line = cursor.line;
        *sub_line_row_offset = cursor_sub_row;
        return;
    }

    // Check forward distance from current scroll anchor; stop as soon as we exceed `ed_rows`.
    let max_rows = u32::from(ed_rows.max(1));
    let mut visual_dist: u32 = 0;
    let mut fits = true;
    if cursor.line == *top_line {
        visual_dist = u32::from(cursor_sub_row - *sub_line_row_offset);
        if visual_dist >= max_rows {
            fits = false;
        }
    } else if cursor.line - *top_line >= max_rows {
        // Each logical line takes >= 1 visual row, so cursor is guaranteed below viewport.
        fits = false;
    } else {
        let mut r = *top_line;
        while r < cursor.line {
            read_line_string(rope, r, scratch);
            let cnt = visual_row_count_with_tab(scratch, text_w, tab_size);
            let rem_on_r = if r == *top_line {
                cnt.saturating_sub(u32::from(*sub_line_row_offset))
            } else {
                cnt
            };
            visual_dist = visual_dist.saturating_add(rem_on_r);
            if visual_dist >= max_rows {
                fits = false;
                break;
            }
            r += 1;
        }
        if fits && visual_dist.saturating_add(u32::from(cursor_sub_row)) >= max_rows {
            fits = false;
        }
    }

    if fits {
        return;
    }

    // Walk backwards from (cursor.line, cursor_sub_row) by `ed_rows - 1` visual rows.
    let mut rem = max_rows - 1;
    if u32::from(cursor_sub_row) >= rem {
        *top_line = cursor.line;
        *sub_line_row_offset = cursor_sub_row - rem as u16;
        return;
    }
    rem -= u32::from(cursor_sub_row);
    let mut r = cursor.line;
    while r > 0 {
        r -= 1;
        read_line_string(rope, r, scratch);
        let cnt = visual_row_count_with_tab(scratch, text_w, tab_size);
        if cnt >= rem {
            *top_line = r;
            *sub_line_row_offset = (cnt - rem) as u16;
            return;
        }
        rem -= cnt;
    }
    *top_line = 0;
    *sub_line_row_offset = 0;
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::KeyEvent;

    fn attach_scratch(server: &mut WorkspaceServer) -> ViewId {
        let out = server.handle_client_message(ClientMessage::AttachView {
            document: None,
            size: ViewportSize::new(30, 8),
        });
        out.attached_view.expect("view attached")
    }

    fn send_key(server: &mut WorkspaceServer, view_id: ViewId, seq: u64, key: KeyEvent) {
        let _ = server.handle_client_message(ClientMessage::Input {
            view_id,
            seq,
            event: InputEvent::Key(key),
        });
    }

    #[test]
    fn detach_during_insert_commits_transaction_and_resets_mode() {
        let mut server = WorkspaceServer::new();
        let doc_id = server.open_scratch_document("hello");
        let vid1 = attach_scratch(&mut server);

        send_key(&mut server, vid1, 1, KeyEvent::char('i'));
        send_key(&mut server, vid1, 2, KeyEvent::char('a'));
        send_key(&mut server, vid1, 3, KeyEvent::char('b'));
        send_key(&mut server, vid1, 4, KeyEvent::char('c'));
        assert_eq!(server.document_text(doc_id).as_deref(), Some("abchello"));
        assert_eq!(server.view_mode(vid1), Some(Mode::Insert));

        let detach = server.handle_client_message(ClientMessage::DetachView { view_id: vid1 });
        assert_eq!(detach.detached_view, Some(vid1));
        assert_eq!(server.active_view_count(), 0);

        let reattach = server.handle_client_message(ClientMessage::AttachView {
            document: None,
            size: ViewportSize::new(30, 8),
        });
        let vid2 = reattach.attached_view.expect("reattached");
        let diff = reattach
            .direct_replies
            .into_iter()
            .find_map(|m| match m {
                ServerMessage::ViewUpdate(d) => Some(d),
                _ => None,
            })
            .expect("initial ViewUpdate");
        assert_eq!(diff.mode, Mode::Normal);

        // Normal-mode `A` + `!` + Esc works normally and starts its own undo transaction.
        send_key(&mut server, vid2, 1, KeyEvent::char('A'));
        send_key(&mut server, vid2, 2, KeyEvent::char('!'));
        send_key(&mut server, vid2, 3, KeyEvent::key(KeyCode::Escape));
        assert_eq!(server.document_text(doc_id).as_deref(), Some("abchello!"));

        // First `u` undoes only `!`, proving the abandoned insert was committed on detach.
        send_key(&mut server, vid2, 4, KeyEvent::char('u'));
        assert_eq!(server.document_text(doc_id).as_deref(), Some("abchello"));

        // Second `u` undoes the abandoned `abc` insert cleanly.
        send_key(&mut server, vid2, 5, KeyEvent::char('u'));
        assert_eq!(server.document_text(doc_id).as_deref(), Some("hello"));
    }

    #[test]
    fn detach_during_select_with_pending_prefix_resets_mode() {
        let mut server = WorkspaceServer::new();
        let _doc_id = server.open_scratch_document("alpha\nbeta");
        let vid1 = attach_scratch(&mut server);

        send_key(&mut server, vid1, 1, KeyEvent::char('v'));
        send_key(&mut server, vid1, 2, KeyEvent::char('l'));
        send_key(&mut server, vid1, 3, KeyEvent::char('g'));
        assert_eq!(server.view_mode(vid1), Some(Mode::Select));

        assert!(server.detach_view(vid1));

        let reattach = server.handle_client_message(ClientMessage::AttachView {
            document: None,
            size: ViewportSize::new(30, 8),
        });
        let diff = reattach
            .direct_replies
            .into_iter()
            .find_map(|m| match m {
                ServerMessage::ViewUpdate(d) => Some(d),
                _ => None,
            })
            .expect("initial ViewUpdate");
        assert_eq!(diff.mode, Mode::Normal);
    }

    fn attach_file(server: &mut WorkspaceServer, path: &Path) -> ViewId {
        let out = server.handle_client_message(ClientMessage::AttachView {
            document: Some(path.display().to_string()),
            size: ViewportSize::new(30, 8),
        });
        out.attached_view.expect("view attached")
    }

    fn type_keys(server: &mut WorkspaceServer, view_id: ViewId, keys: &str) {
        for (seq, key) in editor_protocol::parse_key_notation(keys)
            .expect("key notation")
            .into_iter()
            .enumerate()
        {
            send_key(server, view_id, seq as u64 + 1, key);
        }
    }

    fn ingest(server: &mut WorkspaceServer, path: &Path) -> Vec<ViewDiff> {
        let target = server.disk_watch_target(path).expect("watched document");
        let text = read_disk_text(path).expect("readable file");
        server.ingest_disk_change(target, &text)
    }

    #[test]
    fn ingest_merges_a_disk_write_into_unsaved_edits() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("a.txt");
        std::fs::write(&path, "one\ntwo\nthree\n").unwrap();
        let mut server = WorkspaceServer::new();
        let vid = attach_file(&mut server, &path);
        let doc_id = server.view_document(vid).unwrap();

        type_keys(&mut server, vid, "2jA // mine<esc>");
        std::fs::write(&path, "ONE\ntwo\nthree\n").unwrap();
        let diffs = ingest(&mut server, &path);

        assert_eq!(diffs.len(), 1);
        assert!(diffs[0].dirty);
        assert_eq!(
            server.document_text(doc_id).as_deref(),
            Some("ONE\ntwo\nthree // mine\n")
        );
        // The human's undo leaves the agent's line alone.
        type_keys(&mut server, vid, "u");
        assert_eq!(
            server.document_text(doc_id).as_deref(),
            Some("ONE\ntwo\nthree\n")
        );
    }

    #[test]
    fn ingest_ignores_our_own_save_and_stale_reads() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("a.txt");
        std::fs::write(&path, "one\n").unwrap();
        let mut server = WorkspaceServer::new();
        let vid = attach_file(&mut server, &path);
        let doc_id = server.view_document(vid).unwrap();

        // The watcher sees our save come back and finds nothing to merge.
        type_keys(&mut server, vid, "A!<esc>");
        let _ = server.handle_client_message(ClientMessage::Save { view_id: vid });
        assert!(ingest(&mut server, &path).is_empty());

        // A read taken before a save is dropped rather than diffed backwards.
        let stale = server.disk_watch_target(&path).unwrap();
        type_keys(&mut server, vid, "A?<esc>");
        let _ = server.handle_client_message(ClientMessage::Save { view_id: vid });
        assert!(server.ingest_disk_change(stale, "one!\n").is_empty());
        assert_eq!(server.document_text(doc_id).as_deref(), Some("one!?\n"));
    }

    #[test]
    fn save_merges_a_write_the_watcher_has_not_delivered() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("a.txt");
        std::fs::write(&path, "one\ntwo\n").unwrap();
        let mut server = WorkspaceServer::new();
        let vid = attach_file(&mut server, &path);
        let other = attach_file(&mut server, &path);

        type_keys(&mut server, vid, "jA // mine<esc>");
        std::fs::write(&path, "agent\none\ntwo\n").unwrap();
        let out = server.handle_client_message(ClientMessage::Save { view_id: vid });

        assert_eq!(
            std::fs::read_to_string(&path).unwrap(),
            "agent\none\ntwo // mine\n"
        );
        // The other pane on the document hears about the merge and the clean state.
        let other_diff = out
            .broadcasts
            .iter()
            .find_map(|(v, m)| match m {
                ServerMessage::ViewUpdate(d) if *v == other => Some(d),
                _ => None,
            })
            .expect("broadcast to the other pane");
        assert!(!other_diff.dirty);
        assert!(!other_diff.line_ops.is_empty(), "merged line missing");
    }

    #[test]
    fn save_as_overwrites_instead_of_merging() {
        let dir = tempfile::tempdir().unwrap();
        let src = dir.path().join("a.txt");
        let dst = dir.path().join("b.txt");
        std::fs::write(&src, "mine\n").unwrap();
        std::fs::write(&dst, "unrelated\n").unwrap();
        let mut server = WorkspaceServer::new();
        let vid = attach_file(&mut server, &src);

        type_keys(&mut server, vid, &format!(":w {}<ret>", dst.display()));
        assert_eq!(std::fs::read_to_string(&dst).unwrap(), "mine\n");
    }

    #[test]
    fn save_as_refuses_a_file_open_in_another_buffer() {
        let dir = tempfile::tempdir().unwrap();
        let a = dir.path().join("a.txt");
        let b = dir.path().join("b.txt");
        std::fs::write(&a, "a\n").unwrap();
        std::fs::write(&b, "b\n").unwrap();
        let mut server = WorkspaceServer::new();
        let va = attach_file(&mut server, &a);
        let vb = attach_file(&mut server, &b);
        let doc_a = server.view_document(va).unwrap();

        type_keys(&mut server, vb, &format!(":w {}<ret>", a.display()));
        assert_eq!(std::fs::read_to_string(&a).unwrap(), "a\n");

        // Dropping b's buffer leaves a.txt bound to its own document.
        type_keys(
            &mut server,
            vb,
            &format!(":e! {}<ret>", dir.path().join("c.txt").display()),
        );
        assert_eq!(
            server.disk_watch_target(&a).map(|t| t.document_id),
            Some(doc_a)
        );
    }

    #[test]
    fn file_created_after_opening_under_a_symlink_is_found_by_the_watcher() {
        let dir = tempfile::tempdir().unwrap();
        let real = dir.path().join("real");
        let link = dir.path().join("link");
        std::fs::create_dir(&real).unwrap();
        std::os::unix::fs::symlink(&real, &link).unwrap();
        let path = link.join("new.txt");
        let mut server = WorkspaceServer::new();
        let vid = attach_file(&mut server, &path);
        let doc_id = server.view_document(vid).unwrap();
        // The real directory is watched, so event paths that start with it (inotify) match too.
        assert_eq!(
            server.take_watch_changes(),
            vec![WatchChange::Watch(std::fs::canonicalize(&real).unwrap())]
        );

        // The watcher reports the canonical path, through no symlink.
        std::fs::write(&path, "agent\n").unwrap();
        let reported = std::fs::canonicalize(&path).unwrap();
        assert_eq!(
            server.disk_watch_target(&reported).map(|t| t.document_id),
            Some(doc_id)
        );
    }

    #[test]
    fn save_asks_again_for_a_directory_it_creates() {
        let dir = tempfile::tempdir().unwrap();
        let new_dir = dir.path().join("new");
        let mut server = WorkspaceServer::new();
        let vid = attach_file(&mut server, &new_dir.join("a.txt"));
        // The watcher cannot watch the directory yet; this request fails there.
        let expected = vec![WatchChange::Watch(
            std::fs::canonicalize(dir.path()).unwrap().join("new"),
        )];
        assert_eq!(server.take_watch_changes(), expected);

        type_keys(&mut server, vid, "ihi<esc>:w<ret>");
        assert!(new_dir.join("a.txt").exists());
        assert_eq!(server.take_watch_changes(), expected);

        // Once the directory exists, saving asks for nothing.
        type_keys(&mut server, vid, ":w<ret>");
        assert_eq!(server.take_watch_changes(), vec![]);
    }

    #[test]
    fn save_as_its_own_path_keeps_the_watch() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("a.txt");
        std::fs::write(&path, "a\n").unwrap();
        let mut server = WorkspaceServer::new();
        let vid = attach_file(&mut server, &path);
        let _ = server.take_watch_changes();

        type_keys(&mut server, vid, &format!(":w {}<ret>", path.display()));
        assert_eq!(server.take_watch_changes(), vec![]);
        assert!(server.disk_watch_target(&path).is_some());
    }

    #[test]
    fn plugin_commands_queue_a_job_and_edits_check_the_version() {
        use editor_plugin::{EditError, Position, Range, Selection, TextEdit};
        let pos = |line, col| Position { line, col };
        let mut server = WorkspaceServer::new();
        let doc_id = server.open_scratch_document("one\ntwo\n");
        let vid = attach_scratch(&mut server);
        server.register_plugin_command("p", "up").unwrap();
        assert!(server.register_plugin_command("p", "up").is_err());

        type_keys(&mut server, vid, "j:p.up a b");
        let enter = editor_protocol::parse_key_notation("<ret>").unwrap()[0];
        let out = server.handle_client_message(ClientMessage::Input {
            view_id: vid,
            seq: 100,
            event: InputEvent::Key(enter),
        });
        let [
            Job::Plugin {
                view,
                plugin,
                command,
                ctx,
            },
        ] = &out.jobs[..]
        else {
            panic!("expected one plugin job, got {:?}", out.jobs);
        };
        assert_eq!((*view, &**plugin, &**command), (vid, "p", "up"));
        assert_eq!((ctx.buffer, &*ctx.args), (doc_id.0, "a b"));
        assert_eq!((ctx.view, ctx.cursor, ctx.primary), (vid.0, pos(1, 0), 0));
        assert_eq!(ctx.selections.len(), 1);

        let info = server.plugin_buffer_info(doc_id.0).unwrap();
        assert_eq!(info.line_count, 2);
        assert_eq!(
            server.plugin_buffer_lines(doc_id.0, 0, 9).unwrap(),
            ["one", "two"]
        );
        let up = TextEdit {
            range: Range {
                start: pos(0, 0),
                end: pos(0, 3),
            },
            text: "ONE".to_owned(),
        };
        let (v2, _) = server
            .apply_plugin_buffer_edits(doc_id.0, info.version, std::slice::from_ref(&up))
            .unwrap();
        assert!(v2 > info.version);
        let (same, _) = server.apply_plugin_buffer_edits(doc_id.0, v2, &[]).unwrap();
        assert_eq!(same, v2);
        assert!(matches!(
            server.apply_plugin_buffer_edits(doc_id.0, info.version, &[up]),
            Err(EditError::Stale(v)) if v == v2
        ));

        // Selecting checks the version and the positions, then moves the view's selections.
        let word = Selection {
            anchor: pos(0, 0),
            head: pos(0, 3),
        };
        assert!(matches!(
            server.plugin_select(vid.0, doc_id.0, info.version, &[word], 0),
            Err(EditError::Stale(_))
        ));
        assert!(matches!(
            server.plugin_select(vid.0, doc_id.0 + 1, v2, &[word], 0),
            Err(EditError::Unavailable(_))
        ));
        assert!(matches!(
            server.plugin_select(vid.0, doc_id.0, v2, &[word], 1),
            Err(EditError::Invalid(_))
        ));
        let past = Selection {
            anchor: pos(0, 9),
            head: pos(0, 9),
        };
        assert!(matches!(
            server.plugin_select(vid.0, doc_id.0, v2, &[past], 0),
            Err(EditError::Invalid(_))
        ));
        assert!(
            !server
                .plugin_select(vid.0, doc_id.0, v2, &[word], 0)
                .unwrap()
                .is_empty()
        );
        let view = &server.views[&vid];
        let set = server.documents[&doc_id].doc.selections_for(&view.view_ctx);
        assert_eq!((set.primary().anchor, set.primary().head), (0, 3));

        // The human types after the plugin's edit; `:ext undo` takes back only the plugin's.
        type_keys(&mut server, vid, "ix<esc>");
        assert_eq!(server.document_text(doc_id).as_deref(), Some("xONE\ntwo\n"));
        type_keys(&mut server, vid, ":ext undo<ret>");
        assert_eq!(server.document_text(doc_id).as_deref(), Some("xone\ntwo\n"));

        let updates = server.finish_plugin_call(vid, "p", Err("boom".to_owned()));
        let ServerMessage::ViewUpdate(diff) = &updates[0].1 else {
            panic!("expected a view update");
        };
        assert_eq!(diff.status_message.as_deref(), Some("p: boom"));

        server.set_plugin_unavailable("q", Some("is still loading".to_owned()));
        type_keys(&mut server, vid, ":q.up");
        let out = server.handle_client_message(ClientMessage::Input {
            view_id: vid,
            seq: 150,
            event: InputEvent::Key(enter),
        });
        assert!(out.jobs.is_empty());
        let [ServerMessage::ViewUpdate(diff)] = &out.direct_replies[..] else {
            panic!("expected a view update, got {:?}", out.direct_replies);
        };
        assert_eq!(
            diff.status_message.as_deref(),
            Some("plugin q is still loading")
        );

        type_keys(&mut server, vid, ":p.nope");
        let out = server.handle_client_message(ClientMessage::Input {
            view_id: vid,
            seq: 200,
            event: InputEvent::Key(enter),
        });
        assert!(out.jobs.is_empty());
    }

    #[test]
    fn plugin_inserts_at_one_position_land_in_the_order_given() {
        use editor_plugin::{Position, Range, TextEdit};
        let mut server = WorkspaceServer::new();
        let doc_id = server.open_scratch_document("ab\n");
        let version = server.plugin_buffer_info(doc_id.0).unwrap().version;
        let at = |text: &str| TextEdit {
            range: Range {
                start: Position { line: 0, col: 1 },
                end: Position { line: 0, col: 1 },
            },
            text: text.to_owned(),
        };
        // Surround's `close` of one selection, then `open` of the next.
        server
            .apply_plugin_buffer_edits(doc_id.0, version, &[at(")"), at("(")])
            .unwrap();
        assert_eq!(server.document_text(doc_id).as_deref(), Some("a)(b\n"));
    }

    #[test]
    fn keymap_runs_a_command_and_replays_keys_that_bind_nothing() {
        let config = crate::config::eval_lua_config(
            "return { keymap = { helix = { normal = { gx = 'p.up a b' } } } }",
        )
        .unwrap();
        let mut server = WorkspaceServer::with_config(config, None);
        let doc_id = server.open_scratch_document("one\ntwo\n");
        let vid = attach_scratch(&mut server);
        server.register_plugin_command("p", "up").unwrap();

        // `g` waits; `x` finishes the binding, which runs like `:p.up a b`.
        type_keys(&mut server, vid, "g");
        let x = editor_protocol::parse_key_notation("x").unwrap()[0];
        let out = server.handle_client_message(ClientMessage::Input {
            view_id: vid,
            seq: 10,
            event: InputEvent::Key(x),
        });
        let [Job::Plugin { command, ctx, .. }] = &out.jobs[..] else {
            panic!("expected one plugin job, got {:?}", out.jobs);
        };
        assert_eq!((&**command, &*ctx.args), ("up", "a b"));

        // `gg` binds nothing: both keys reach Helix, which goes to the top.
        type_keys(&mut server, vid, "jggix<esc>");
        assert_eq!(server.document_text(doc_id).as_deref(), Some("xone\ntwo\n"));
    }

    #[test]
    fn plugin_events_report_opens_changes_saves_closes_and_focus() {
        use editor_plugin::{BufferChanged, BufferEvent, BufferFocused, Change, Position, Range};
        let range = |l0, c0, l1, c1| Range {
            start: Position { line: l0, col: c0 },
            end: Position { line: l1, col: c1 },
        };
        let dir = tempfile::tempdir().unwrap();
        let a = dir.path().join("a.txt");
        std::fs::write(&a, "one\n").unwrap();
        let mut server = WorkspaceServer::new();
        let va = attach_file(&mut server, &a);
        let doc = server.view_document(va).unwrap();
        // Nothing is tracked until a plugin asks.
        assert!(server.take_plugin_events().is_empty());

        let (_, now) = server.subscribe_plugin_events();
        let focused = BufferEvent::Focused(BufferFocused {
            view: va.0,
            buffer: doc.0,
        });
        assert_eq!(now, [BufferEvent::Opened(doc.0), focused]);
        assert!(server.take_plugin_events().is_empty());

        type_keys(&mut server, va, "ix<esc>");
        let version = server.plugin_buffer_info(doc.0).unwrap().version;
        assert_eq!(
            server.take_plugin_events(),
            [BufferEvent::Changed(BufferChanged {
                buffer: doc.0,
                version,
                changes: vec![Change {
                    old: range(0, 0, 0, 0),
                    new: range(0, 0, 0, 1),
                }],
            })]
        );
        type_keys(&mut server, va, ":w<ret>");
        assert_eq!(server.take_plugin_events(), [BufferEvent::Saved(doc.0)]);
        server.remove_document(doc);
        assert_eq!(server.take_plugin_events(), [BufferEvent::Closed(doc.0)]);
    }

    #[test]
    fn reload_says_when_plugin_settings_differ_from_those_loaded() {
        let dir = tempfile::tempdir().unwrap();
        let init = dir.path().join("init.lua");
        let original = "pb.setup({ plugins = { p = { allow = { 'buffer.read' } } } })";
        std::fs::write(&init, original).unwrap();
        let paths = ConfigPaths::from_explicit(init.clone(), dir.path().join("cache"));
        let (config, _) = load_config_with_cache(&paths).unwrap();
        let mut server = WorkspaceServer::with_config(config, Some(paths));
        server.open_scratch_document("x");
        let vid = attach_scratch(&mut server);
        let reload = |server: &mut WorkspaceServer| {
            type_keys(server, vid, ":reload<ret>");
            server
                .build_view_diff(vid)
                .unwrap()
                .status_message
                .unwrap_or_default()
        };

        std::fs::write(&init, "pb.setup({ plugins = { p = { enabled = false } } })").unwrap();
        let changed = "config reloaded; plugin changes apply after a restart";
        assert_eq!(reload(&mut server), changed);
        // Still differs from what was loaded, though not from the last reload.
        assert_eq!(reload(&mut server), changed);
        std::fs::write(&init, original).unwrap();
        assert_eq!(reload(&mut server), "config reloaded");
    }

    #[test]
    fn watch_changes_count_documents_per_directory() {
        let dir = tempfile::tempdir().unwrap();
        let a = dir.path().join("a.txt");
        let b = dir.path().join("b.txt");
        std::fs::write(&a, "a\n").unwrap();
        std::fs::write(&b, "b\n").unwrap();
        let canonical_dir = std::fs::canonicalize(dir.path()).unwrap();
        let mut server = WorkspaceServer::new();

        let va = attach_file(&mut server, &a);
        let _vb = attach_file(&mut server, &b);
        assert_eq!(
            server.take_watch_changes(),
            vec![WatchChange::Watch(canonical_dir.clone())]
        );

        // Dropping one of two documents keeps the directory; dropping both releases it.
        let doc_a = server.view_document(va).unwrap();
        server.remove_document(doc_a);
        assert!(server.take_watch_changes().is_empty());
        let doc_b = server.disk_watch_target(&b).unwrap().document_id;
        server.remove_document(doc_b);
        assert_eq!(
            server.take_watch_changes(),
            vec![WatchChange::Unwatch(canonical_dir)]
        );
        assert!(server.disk_watch_target(&b).is_none());
    }
}
