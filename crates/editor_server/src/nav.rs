//! Navigation in views: goto definition and friends, the floating picker, hover, the jump
//! list, and opening `path:line:col` under the cursor.
//!
//! Anything that needs the index or a language server becomes a [`Job::View`]; its answer
//! comes back through [`WorkspaceServer::finish_view_query`], usually a few milliseconds
//! later, and is dropped if the view has moved on since (its token no longer matches).

use super::{HandleOutcome, WorkspaceServer};
use crate::services::{Job, ViewAnswer, ViewRequest};
use editor_core::{KeyCode, Modifiers, NavCommand};
use editor_index::names::fuzzy_score;
use editor_protocol::{
    DocumentId, InputEvent, NameMatch, PickerItem, PickerView, PopupView, Query, QueryHit,
    QueryReply, QueryTarget, ServerMessage, TextPoint, ViewId,
};
use rope::Point;
use std::path::{Path, PathBuf};

/// Rows of picker items sent to the client.
const PICKER_ROWS: usize = 12;

/// A place to jump to.
#[derive(Clone, Debug, Eq, PartialEq)]
pub(crate) struct Location {
    pub path: PathBuf,
    pub line: u32,
    pub col: u32,
}

/// A place in an open document (jump list entries).
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) struct Jump {
    doc: DocumentId,
    point: Point,
}

/// Back/forward history of jumps, per view.
#[derive(Clone, Debug, Default)]
pub(crate) struct JumpList {
    jumps: Vec<Jump>,
    pos: usize,
}

impl JumpList {
    fn push(&mut self, from: Jump) {
        self.jumps.truncate(self.pos);
        if self.jumps.last() != Some(&from) {
            self.jumps.push(from);
        }
        if self.jumps.len() > 100 {
            self.jumps.remove(0);
        }
        self.pos = self.jumps.len();
    }

    fn back(&mut self, current: Jump) -> Option<Jump> {
        if self.pos == 0 {
            return None;
        }
        if self.pos == self.jumps.len() {
            self.jumps.push(current);
        }
        self.pos -= 1;
        self.jumps.get(self.pos).copied()
    }

    fn forward(&mut self) -> Option<Jump> {
        if self.pos + 1 >= self.jumps.len() {
            return None;
        }
        self.pos += 1;
        self.jumps.get(self.pos).copied()
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum LiveKind {
    Symbols,
    Grep,
}

#[derive(Clone, Debug)]
struct PickerEntry {
    label: String,
    detail: String,
    loc: Location,
}

/// The floating picker of a view.
#[derive(Clone, Debug)]
pub(crate) struct Picker {
    title: String,
    query: String,
    cursor: usize,
    /// `None` filters `entries` locally; `Some` asks the index again as the query changes.
    live: Option<LiveKind>,
    entries: Vec<PickerEntry>,
    visible: Vec<usize>,
    selected: usize,
    scroll: usize,
    loading: bool,
    token: u64,
}

impl Picker {
    fn new(title: impl Into<String>, live: Option<LiveKind>, entries: Vec<PickerEntry>) -> Self {
        let mut p = Self {
            title: title.into(),
            query: String::new(),
            cursor: 0,
            live,
            entries,
            visible: Vec::new(),
            selected: 0,
            scroll: 0,
            loading: false,
            token: 0,
        };
        p.refilter();
        p
    }

    fn refilter(&mut self) {
        let q: Vec<u8> = self.query.bytes().map(|b| b.to_ascii_lowercase()).collect();
        if self.live.is_some() || q.is_empty() {
            self.visible = (0..self.entries.len()).collect();
        } else {
            let mut scored: Vec<(i64, usize)> = self
                .entries
                .iter()
                .enumerate()
                .filter_map(|(i, e)| {
                    let hay = format!("{} {}", e.label, e.detail);
                    fuzzy_score(hay.as_bytes(), &q).map(|s| (s, i))
                })
                .collect();
            scored.sort_by(|a, b| b.0.cmp(&a.0).then(a.1.cmp(&b.1)));
            self.visible = scored.into_iter().map(|(_, i)| i).collect();
        }
        self.selected = 0;
        self.scroll = 0;
    }

    fn move_selection(&mut self, delta: isize) {
        let n = self.visible.len();
        if n == 0 {
            return;
        }
        self.selected = (self.selected as isize + delta).rem_euclid(n as isize) as usize;
        if self.selected < self.scroll {
            self.scroll = self.selected;
        } else if self.selected >= self.scroll + PICKER_ROWS {
            self.scroll = self.selected + 1 - PICKER_ROWS;
        }
    }

    fn current(&self) -> Option<&PickerEntry> {
        self.visible
            .get(self.selected)
            .and_then(|&i| self.entries.get(i))
    }

    pub(crate) fn to_view(&self) -> PickerView {
        let items = self.visible[self.scroll.min(self.visible.len())..]
            .iter()
            .take(PICKER_ROWS)
            .filter_map(|&i| self.entries.get(i))
            .map(|e| PickerItem {
                label: e.label.clone(),
                detail: e.detail.clone(),
            })
            .collect();
        PickerView {
            title: self.title.clone(),
            query: self.query.clone(),
            cursor_byte: self.cursor as u32,
            items,
            offset: self.scroll as u32,
            selected: self.selected as u32,
            total: self.visible.len() as u32,
            loading: self.loading,
        }
    }
}

/// What a view is waiting for.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum PendingNav {
    Goto(NavCommand),
    DocumentSymbols,
    Hover(TextPoint),
}

/// Per-view navigation state.
#[derive(Debug, Default)]
pub(crate) struct NavState {
    pub picker: Option<Picker>,
    pub popup: Option<PopupView>,
    pub jumps: JumpList,
    pub pending: Option<(u64, PendingNav)>,
}

fn nav_title(cmd: NavCommand) -> &'static str {
    match cmd {
        NavCommand::Definition => "definitions",
        NavCommand::TypeDefinition => "type definitions",
        NavCommand::Implementation => "implementations",
        NavCommand::References => "references",
        _ => "results",
    }
}

impl WorkspaceServer {
    fn next_token(&mut self) -> u64 {
        self.next_query_token += 1;
        self.next_query_token
    }

    /// Path relative to the workspace root, for display.
    fn display_path(&self, path: &str) -> String {
        match &self.workspace_root {
            Some(root) => Path::new(path)
                .strip_prefix(root)
                .map_or_else(|_| path.to_owned(), |p| p.to_string_lossy().into_owned()),
            None => path.to_owned(),
        }
    }

    fn entry_for(&self, hit: &QueryHit, symbols: bool) -> PickerEntry {
        let mut detail = format!(
            "{}:{}:{}",
            self.display_path(&hit.path),
            hit.line + 1,
            hit.col + 1
        );
        if hit.stale {
            detail.push_str(" (stale)");
        }
        let label = if symbols {
            match (&hit.name, &hit.symbol_kind) {
                (Some(n), Some(k)) => format!("{n}  {k}"),
                (Some(n), None) => n.clone(),
                _ => hit.text.trim().to_owned(),
            }
        } else {
            hit.text.trim().to_owned()
        };
        PickerEntry {
            label,
            detail,
            loc: Location {
                path: PathBuf::from(&hit.path),
                line: hit.line,
                col: hit.col,
            },
        }
    }

    /// The view's document path and primary cursor.
    fn cursor_of(&self, view_id: ViewId) -> Option<(DocumentId, Option<PathBuf>, Point)> {
        let view = self.views.get(&view_id)?;
        let managed = self.documents.get(&view.document_id)?;
        let sel = managed.doc.selections_for(&view.view_ctx);
        let rope = managed.doc.rope();
        let offset = sel.primary().cursor(rope);
        Some((
            managed.id,
            managed.path.clone(),
            rope.offset_to_point(offset),
        ))
    }

    fn view_job(&mut self, view_id: ViewId, request: ViewRequest) -> (u64, Job) {
        let token = self.next_token();
        let job = Job::View {
            view: view_id,
            token,
            request,
            ctx: self.query_context(),
        };
        (token, job)
    }

    fn set_status(&mut self, view_id: ViewId, text: impl Into<String>) {
        if let Some(view) = self.views.get_mut(&view_id) {
            view.status_message = Some(text.into());
        }
    }

    /// Carries out a navigation command; returns jobs to run off the lock.
    pub(crate) fn run_nav(&mut self, view_id: ViewId, cmd: NavCommand) -> Vec<Job> {
        let Some((doc_id, path, point)) = self.cursor_of(view_id) else {
            return Vec::new();
        };
        match cmd {
            NavCommand::JumpBack => {
                let here = Jump { doc: doc_id, point };
                let target = self
                    .views
                    .get_mut(&view_id)
                    .and_then(|v| v.nav.jumps.back(here));
                match target {
                    Some(j) => self.jump_to(view_id, j.doc, j.point, false),
                    None => self.set_status(view_id, "no earlier jump"),
                }
                Vec::new()
            }
            NavCommand::JumpForward => {
                let target = self
                    .views
                    .get_mut(&view_id)
                    .and_then(|v| v.nav.jumps.forward());
                match target {
                    Some(j) => self.jump_to(view_id, j.doc, j.point, false),
                    None => self.set_status(view_id, "no later jump"),
                }
                Vec::new()
            }
            NavCommand::FileAtCursor => {
                self.open_location_at_cursor(view_id, doc_id, point);
                Vec::new()
            }
            NavCommand::PrevPrompt | NavCommand::NextPrompt => {
                self.move_to_prompt(view_id, doc_id, point, cmd == NavCommand::NextPrompt);
                Vec::new()
            }
            NavCommand::WorkspaceSymbols => {
                self.open_live_picker(view_id, "workspace symbols", LiveKind::Symbols);
                Vec::new()
            }
            NavCommand::Grep => {
                self.open_live_picker(view_id, "grep", LiveKind::Grep);
                Vec::new()
            }
            NavCommand::DocumentSymbols => {
                let Some(path) = path else {
                    self.set_status(view_id, "the buffer has no file");
                    return Vec::new();
                };
                let (token, job) = self.view_job(
                    view_id,
                    ViewRequest::Query(Query::DocumentSymbols {
                        path: path.to_string_lossy().into_owned(),
                    }),
                );
                if let Some(v) = self.views.get_mut(&view_id) {
                    v.nav.pending = Some((token, PendingNav::DocumentSymbols));
                }
                vec![job]
            }
            NavCommand::Hover => {
                let Some(path) = path else {
                    self.set_status(view_id, "the buffer has no file");
                    return Vec::new();
                };
                let (token, job) = self.view_job(
                    view_id,
                    ViewRequest::Hover {
                        path,
                        line: point.row,
                        col: point.column,
                    },
                );
                if let Some(v) = self.views.get_mut(&view_id) {
                    v.nav.pending = Some((
                        token,
                        PendingNav::Hover(TextPoint {
                            line: point.row,
                            column_byte: point.column,
                        }),
                    ));
                }
                vec![job]
            }
            NavCommand::Definition
            | NavCommand::TypeDefinition
            | NavCommand::Implementation
            | NavCommand::References => {
                let Some(path) = path else {
                    self.set_status(view_id, "the buffer has no file");
                    return Vec::new();
                };
                let target = QueryTarget::Position {
                    path: path.to_string_lossy().into_owned(),
                    line: point.row,
                    col: point.column,
                };
                let query = match cmd {
                    NavCommand::Definition => Query::Definition {
                        target,
                        kinds: Vec::new(),
                    },
                    NavCommand::TypeDefinition => Query::TypeDefinition { target },
                    NavCommand::Implementation => Query::Implementation { target },
                    _ => Query::References {
                        target,
                        limit: 2000,
                    },
                };
                let (token, job) = self.view_job(view_id, ViewRequest::Query(query));
                if let Some(v) = self.views.get_mut(&view_id) {
                    v.nav.pending = Some((token, PendingNav::Goto(cmd)));
                }
                vec![job]
            }
        }
    }

    fn open_live_picker(&mut self, view_id: ViewId, title: &str, kind: LiveKind) {
        if let Some(v) = self.views.get_mut(&view_id) {
            v.nav.picker = Some(Picker::new(title, Some(kind), Vec::new()));
        }
    }

    /// Moves the view to `point` in `doc` (switching documents if needed), recording the
    /// place it leaves in the jump list when `record` is set.
    pub(crate) fn jump_to(&mut self, view_id: ViewId, doc: DocumentId, point: Point, record: bool) {
        let Some((cur_doc, _, cur_point)) = self.cursor_of(view_id) else {
            return;
        };
        if record && let Some(v) = self.views.get_mut(&view_id) {
            v.nav.jumps.push(Jump {
                doc: cur_doc,
                point: cur_point,
            });
        }
        if doc != cur_doc {
            let Some(new_ctx) = self.documents.get(&doc).map(|m| m.doc.new_view_context()) else {
                self.set_status(view_id, "that buffer is closed");
                return;
            };
            if let Some(view) = self.views.get_mut(&view_id) {
                if let Some(old) = self.documents.get_mut(&view.document_id) {
                    old.doc.close_view_context(&mut view.view_ctx);
                }
                view.document_id = doc;
                view.view_ctx = new_ctx;
                view.dialect.reset();
                view.top_line = 0;
                view.sub_line_row_offset = 0;
                view.sent_state = None;
            }
        }
        let Some(view) = self.views.get_mut(&view_id) else {
            return;
        };
        let Some(managed) = self.documents.get_mut(&doc) else {
            return;
        };
        let rope = managed.doc.rope();
        let row = point.row.min(rope.max_point().row);
        let col = point.column.min(rope.line_len(row));
        let offset = rope.point_to_offset(Point::new(row, col));
        managed.doc.set_cursor_for(&mut view.view_ctx, offset);
        // Show the target a few lines from the top rather than on the last row.
        view.top_line = row.saturating_sub(u32::from(view.size.height / 3));
        view.sub_line_row_offset = 0;
    }

    /// Opens `loc` (a file path; opening it if needed) and jumps there.
    pub(crate) fn jump_to_location(&mut self, view_id: ViewId, loc: &Location) {
        let doc = match self.open_file(&loc.path) {
            Ok(d) => d,
            Err(e) => {
                self.set_status(view_id, format!("cannot open {}: {e}", loc.path.display()));
                return;
            }
        };
        self.jump_to(view_id, doc, Point::new(loc.line, loc.col), true);
    }

    /// Takes the answer to a view's request. Answers to requests the view has moved on from
    /// are dropped.
    pub fn finish_view_query(
        &mut self,
        view_id: ViewId,
        token: u64,
        answer: ViewAnswer,
    ) -> HandleOutcome {
        let Some(view) = self.views.get_mut(&view_id) else {
            return HandleOutcome::none();
        };
        let mut jobs = Vec::new();
        if view
            .nav
            .picker
            .as_ref()
            .is_some_and(|p| p.token == token && p.live.is_some())
        {
            let symbols = view
                .nav
                .picker
                .as_ref()
                .is_some_and(|p| p.live == Some(LiveKind::Symbols));
            let entries = match &answer {
                ViewAnswer::Reply(Ok(QueryReply::Hits(hits))) => Ok(hits
                    .iter()
                    .map(|h| self.entry_for(h, symbols))
                    .collect::<Vec<_>>()),
                ViewAnswer::Reply(Err(e)) => Err(format!("{e:#}")),
                _ => Ok(Vec::new()),
            };
            let Some(view) = self.views.get_mut(&view_id) else {
                return HandleOutcome::none();
            };
            if let Some(picker) = view.nav.picker.as_mut() {
                picker.loading = false;
                match entries {
                    Ok(entries) => {
                        picker.entries = entries;
                        picker.refilter();
                    }
                    Err(e) => {
                        picker.entries.clear();
                        picker.refilter();
                        view.status_message = Some(e);
                    }
                }
            }
        } else if let Some((pending_token, pending)) = view.nav.pending
            && pending_token == token
        {
            view.nav.pending = None;
            match (pending, answer) {
                (PendingNav::Hover(at), ViewAnswer::Hover(result)) => match result {
                    Ok(lines) => {
                        if let Some(v) = self.views.get_mut(&view_id) {
                            v.nav.popup = Some(PopupView { anchor: at, lines });
                        }
                    }
                    Err(e) => self.set_status(view_id, format!("{e:#}")),
                },
                (PendingNav::DocumentSymbols, ViewAnswer::Reply(result)) => match result {
                    Ok(QueryReply::Hits(hits)) => {
                        let entries: Vec<PickerEntry> =
                            hits.iter().map(|h| self.entry_for(h, true)).collect();
                        if entries.is_empty() {
                            self.set_status(view_id, "no symbols");
                        } else if let Some(v) = self.views.get_mut(&view_id) {
                            v.nav.picker = Some(Picker::new("document symbols", None, entries));
                        }
                    }
                    Ok(_) => {}
                    Err(e) => self.set_status(view_id, format!("{e:#}")),
                },
                (PendingNav::Goto(cmd), ViewAnswer::Reply(result)) => match result {
                    Ok(QueryReply::Hits(hits)) => match hits.len() {
                        0 => self.set_status(view_id, format!("no {} found", nav_title(cmd))),
                        1 => {
                            let e = self.entry_for(&hits[0], false);
                            self.jump_to_location(view_id, &e.loc);
                        }
                        n => {
                            let entries: Vec<PickerEntry> =
                                hits.iter().map(|h| self.entry_for(h, false)).collect();
                            if let Some(v) = self.views.get_mut(&view_id) {
                                v.nav.picker = Some(Picker::new(
                                    format!("{} ({n})", nav_title(cmd)),
                                    None,
                                    entries,
                                ));
                            }
                        }
                    },
                    Ok(_) => {}
                    Err(e) => self.set_status(view_id, format!("{e:#}")),
                },
                _ => {}
            }
        } else {
            return HandleOutcome::none();
        }
        let _ = &mut jobs;
        let mut outcome = self.view_update(view_id);
        outcome.jobs = jobs;
        outcome
    }

    /// The view's diff as a broadcast to it.
    fn view_update(&mut self, view_id: ViewId) -> HandleOutcome {
        match self.build_view_diff(view_id) {
            Ok(diff) => HandleOutcome {
                broadcasts: vec![(view_id, ServerMessage::ViewUpdate(Box::new(diff)))],
                ..HandleOutcome::default()
            },
            Err(e) => HandleOutcome::error(Some(view_id), e.to_string()),
        }
    }

    /// Keys while the picker is open.
    pub(crate) fn handle_picker_input(
        &mut self,
        view_id: ViewId,
        event: InputEvent,
    ) -> HandleOutcome {
        let mut requery = false;
        let mut accept = None;
        let mut close = false;
        {
            let Some(view) = self.views.get_mut(&view_id) else {
                return HandleOutcome::error(Some(view_id), format!("unknown view {view_id}"));
            };
            let Some(picker) = view.nav.picker.as_mut() else {
                return self.reply_view_diff(view_id);
            };
            let mut edited = false;
            match event {
                InputEvent::Paste(text) => {
                    let line = text.replace(['\r', '\n'], " ");
                    picker.query.insert_str(picker.cursor, &line);
                    picker.cursor += line.len();
                    edited = true;
                }
                InputEvent::Key(key) => {
                    let ctrl = key.modifiers.contains(Modifiers::CTRL);
                    match key.code {
                        KeyCode::Escape => close = true,
                        KeyCode::Char('c') if ctrl => close = true,
                        KeyCode::Enter => accept = picker.current().map(|e| e.loc.clone()),
                        KeyCode::Up => picker.move_selection(-1),
                        KeyCode::Down | KeyCode::Tab => picker.move_selection(1),
                        KeyCode::Char('p') if ctrl => picker.move_selection(-1),
                        KeyCode::Char('n') if ctrl => picker.move_selection(1),
                        KeyCode::PageUp => picker.move_selection(-(PICKER_ROWS as isize)),
                        KeyCode::PageDown => picker.move_selection(PICKER_ROWS as isize),
                        KeyCode::Backspace => {
                            if let Some((idx, _)) =
                                picker.query[..picker.cursor].char_indices().next_back()
                            {
                                picker.query.drain(idx..picker.cursor);
                                picker.cursor = idx;
                                edited = true;
                            }
                        }
                        KeyCode::Left => {
                            if let Some((idx, _)) =
                                picker.query[..picker.cursor].char_indices().next_back()
                            {
                                picker.cursor = idx;
                            }
                        }
                        KeyCode::Right => {
                            if let Some(c) = picker.query[picker.cursor..].chars().next() {
                                picker.cursor += c.len_utf8();
                            }
                        }
                        KeyCode::Char('u') if ctrl => {
                            picker.query.drain(..picker.cursor);
                            picker.cursor = 0;
                            edited = true;
                        }
                        KeyCode::Char(ch) if !ctrl && !key.modifiers.contains(Modifiers::ALT) => {
                            picker.query.insert(picker.cursor, ch);
                            picker.cursor += ch.len_utf8();
                            edited = true;
                        }
                        _ => {}
                    }
                }
            }
            if edited {
                if picker.live.is_some() {
                    requery = true;
                } else {
                    picker.refilter();
                }
            }
        }
        if (close || accept.is_some())
            && let Some(v) = self.views.get_mut(&view_id)
        {
            v.nav.picker = None;
        }
        if let Some(loc) = accept {
            self.jump_to_location(view_id, &loc);
        }
        let mut jobs = Vec::new();
        if requery {
            jobs.extend(self.requery_picker(view_id));
        }
        let mut outcome = self.reply_view_diff(view_id);
        outcome.jobs = jobs;
        outcome
    }

    fn requery_picker(&mut self, view_id: ViewId) -> Option<Job> {
        let (query, kind) = {
            let picker = self.views.get(&view_id)?.nav.picker.as_ref()?;
            (picker.query.clone(), picker.live?)
        };
        if query.is_empty() {
            let picker = self.views.get_mut(&view_id)?.nav.picker.as_mut()?;
            picker.entries.clear();
            picker.loading = false;
            picker.refilter();
            picker.token = 0;
            return None;
        }
        let request = match kind {
            LiveKind::Symbols => Query::Symbol {
                query,
                mode: NameMatch::Fuzzy,
                kinds: Vec::new(),
                limit: 200,
            },
            LiveKind::Grep => Query::Grep {
                case_insensitive: !query.chars().any(char::is_uppercase),
                pattern: query,
                regex: false,
                limit: 500,
            },
        };
        let (token, job) = self.view_job(view_id, ViewRequest::Query(request));
        let picker = self.views.get_mut(&view_id)?.nav.picker.as_mut()?;
        picker.token = token;
        picker.loading = true;
        Some(job)
    }

    /// `gf`: opens the `path[:line[:col]]` under the cursor, relative to the document's
    /// directory, the command's directory (captured output) or the workspace root.
    fn open_location_at_cursor(&mut self, view_id: ViewId, doc_id: DocumentId, point: Point) {
        let Some(managed) = self.documents.get(&doc_id) else {
            return;
        };
        let line = crate::services::line_of_rope(managed.doc.rope(), point.row);
        let Some((path, l, c)) = parse_location_at(&line, point.column as usize) else {
            self.set_status(view_id, "no path under the cursor");
            return;
        };
        let mut bases: Vec<PathBuf> = Vec::new();
        if let Some(cwd) = self.output_cwd_at(doc_id, point.row) {
            bases.push(cwd);
        }
        if let Some(dir) = managed.path.as_deref().and_then(Path::parent) {
            bases.push(dir.to_path_buf());
        }
        if let Some(root) = &self.workspace_root {
            bases.push(root.clone());
        }
        let candidate = Path::new(&path);
        let resolved = if candidate.is_absolute() {
            Some(candidate.to_path_buf())
        } else {
            bases
                .iter()
                .map(|b| b.join(candidate))
                .find(|p| p.is_file())
        };
        let Some(resolved) = resolved.filter(|p| p.is_file()) else {
            self.set_status(view_id, format!("no file {path}"));
            return;
        };
        let loc = Location {
            path: resolved,
            line: l.map_or(0, |l| l.saturating_sub(1)),
            col: c.map_or(0, |c| c.saturating_sub(1)),
        };
        self.jump_to_location(view_id, &loc);
    }
}

/// Finds `path`, `path:line` or `path:line:col` around byte `col` of `line`.
pub(crate) fn parse_location_at(
    line: &str,
    col: usize,
) -> Option<(String, Option<u32>, Option<u32>)> {
    let is_path_char = |c: char| {
        !c.is_whitespace()
            && !matches!(
                c,
                '"' | '\'' | '(' | ')' | '<' | '>' | '[' | ']' | ',' | '`'
            )
    };
    let col = col.min(line.len());
    if !line.is_char_boundary(col) {
        return None;
    }
    let start = line[..col]
        .char_indices()
        .rev()
        .take_while(|(_, c)| is_path_char(*c))
        .last()
        .map_or(col, |(i, _)| i);
    let end = line[col..]
        .char_indices()
        .find(|(_, c)| !is_path_char(*c))
        .map_or(line.len(), |(i, _)| col + i);
    let token = line.get(start..end)?.trim_end_matches(['.', ':', ';']);
    if token.is_empty() {
        return None;
    }
    let mut parts = token.split(':');
    let path = parts.next()?.to_owned();
    let line_no = parts.next().and_then(|p| p.parse().ok());
    let col_no = parts.next().and_then(|p| p.parse().ok());
    (!path.is_empty()).then_some((path, line_no, col_no))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn locations_under_the_cursor() {
        let line = "error: src/lib.rs:12:5: expected `;`";
        assert_eq!(
            parse_location_at(line, 10),
            Some(("src/lib.rs".into(), Some(12), Some(5)))
        );
        assert_eq!(
            parse_location_at("  --> a/b.py:3", 8),
            Some(("a/b.py".into(), Some(3), None))
        );
        assert_eq!(
            parse_location_at("see README.md.", 6),
            Some(("README.md".into(), None, None))
        );
        assert_eq!(parse_location_at("   ", 1), None);
    }

    #[test]
    fn jump_list_goes_back_and_forward() {
        let j = |row| Jump {
            doc: DocumentId(1),
            point: Point::new(row, 0),
        };
        let mut list = JumpList::default();
        list.push(j(1));
        list.push(j(5));
        assert_eq!(list.back(j(9)), Some(j(5)));
        assert_eq!(list.back(j(5)), Some(j(1)));
        assert_eq!(list.back(j(1)), None);
        assert_eq!(list.forward(), Some(j(5)));
        assert_eq!(list.forward(), Some(j(9)));
        assert_eq!(list.forward(), None);
        // A new jump drops the forward history.
        list.back(j(9));
        list.push(j(5));
        assert_eq!(list.forward(), None);
    }
}
