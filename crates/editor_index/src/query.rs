//! Queries over the index: symbols, definitions and references by name, grep, file
//! dependencies, and stored LSP edges, with unsaved buffers overlaid on what is on disk.
//!
//! Every query runs on the calling thread against pooled read connections and the shared
//! trigram store; none of them waits for the writer.

use crate::extract::{FileData, dotted_path, extract_file, module_stem};
use crate::index::IndexHandle;
use crate::lang::{Span, SymbolKind, TagRole};
use crate::names::{MatchMode, NameHit, fuzzy_score};
use crate::store::{DefRow, Edge, EdgeKind, ImportRow, SymbolReader};
use crate::trigram::TrigramQuery;
use anyhow::{Context, Result};
use rayon::prelude::*;
use rustc_hash::{FxHashMap, FxHashSet};
use serde::{Deserialize, Serialize};
use std::sync::{Arc, OnceLock};

/// Where a result came from, in decreasing order of trust.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash, Ord, PartialOrd, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Source {
    /// A language server answered just now.
    Lsp,
    /// A language server answered earlier (stored edge).
    Edge,
    /// Tree-sitter tags.
    Tags,
    /// A trigram search, verified against the text.
    Trigram,
}

/// One result. Positions are 0-based; columns count UTF-8 bytes.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct Hit {
    /// Relative to the workspace root, `/`-separated.
    pub path: String,
    pub span: Span,
    /// The symbol's name, for symbol results.
    pub name: Option<String>,
    pub kind: Option<SymbolKind>,
    /// The line the result is on (filled by [`IndexHandle::fill_text`]).
    pub text: String,
    pub source: Source,
    /// The file changed since the result was recorded.
    pub stale: bool,
    /// Index generation the result was read at.
    pub generation: u64,
}

impl Hit {
    fn rank(&self) -> u8 {
        match (self.source, self.stale) {
            (Source::Lsp, _) => 0,
            (Source::Edge, false) => 1,
            (Source::Edge, true) => 2,
            (Source::Tags, _) => 3,
            (Source::Trigram, _) => 4,
        }
    }
}

/// Merges result lists, keeping for each position the most trusted result (live LSP, fresh
/// edge, stale edge, tags, trigram), in the order of first appearance by rank.
pub fn merge(groups: Vec<Vec<Hit>>) -> Vec<Hit> {
    let mut all: Vec<Hit> = groups.into_iter().flatten().collect();
    all.sort_by_key(Hit::rank);
    let mut seen = FxHashSet::default();
    all.retain(|h| seen.insert((h.path.clone(), h.span.line, h.span.col)));
    all
}

/// An unsaved buffer's content, shown to queries in place of the file on disk.
pub struct OverlayFile {
    pub bytes: Vec<u8>,
    pub hash: u64,
    data: OnceLock<FileData>,
}

impl OverlayFile {
    pub fn new(bytes: Vec<u8>) -> Self {
        Self {
            hash: crate::extract::content_hash(&bytes),
            bytes,
            data: OnceLock::new(),
        }
    }
}

/// Unsaved buffers by relative path. Keep entries across queries: extraction is cached in each.
pub type Overlay = FxHashMap<String, Arc<OverlayFile>>;

/// The `n`th line of `bytes` without its line ending, cut to 512 bytes.
pub fn line_text(bytes: &[u8], n: u32) -> String {
    display_text(bytes.split(|&b| b == b'\n').nth(n as usize).unwrap_or(&[]))
}

/// A line as results show it: without a `\r` ending, cut to 512 bytes, without the remains of
/// a character the cut splits.
fn display_text(line: &[u8]) -> String {
    let line = line.strip_suffix(b"\r").unwrap_or(line);
    let mut text = String::from_utf8_lossy(&line[..line.len().min(512)]).into_owned();
    if line.len() > 512 {
        while text.ends_with('\u{FFFD}') {
            text.pop();
        }
    }
    text
}

/// What to look for with [`IndexHandle::grep`].
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct GrepQuery {
    pub pattern: String,
    /// `pattern` is a regex rather than a literal.
    pub regex: bool,
    pub case_insensitive: bool,
    pub limit: usize,
}

/// Which way [`IndexHandle::deps`] follows imports.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum DepDirection {
    /// What the file imports.
    Imports,
    /// What imports the file.
    Importers,
}

/// A file dependency: `from` imports `module` (resolved to `to`, when found) on `line`.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct Dep {
    pub from: String,
    pub line: u32,
    pub module: String,
    pub to: Vec<String>,
    pub generation: u64,
}

impl IndexHandle {
    fn overlay_data<'a>(&self, rel: &str, file: &'a OverlayFile) -> &'a FileData {
        file.data.get_or_init(|| {
            extract_file(&self.shared.registry, self.shared.limits, rel, &file.bytes)
        })
    }

    /// The current content hash of `rel`: the overlay's, else the indexed file's.
    fn current_hash(&self, reader: &dyn SymbolReader, rel: &str, overlay: &Overlay) -> Option<u64> {
        if let Some(o) = overlay.get(rel) {
            return Some(o.hash);
        }
        reader.file(rel).ok().flatten().map(|f| f.hash)
    }

    /// Names matching `query`, best first.
    pub fn search_names(
        &self,
        query: &str,
        mode: MatchMode,
        case_sensitive: bool,
        limit: usize,
    ) -> Result<Vec<NameHit>> {
        if self
            .shared
            .names_loaded
            .load(std::sync::atomic::Ordering::Acquire)
        {
            let table = self
                .shared
                .names
                .read()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .clone();
            return Ok(table.search(query, mode, case_sensitive, limit));
        }
        // The table is still loading (or this is a read-only handle): ask SQLite.
        self.shared.with_reader(|r| {
            let mut hits: Vec<NameHit> = match mode {
                MatchMode::Exact | MatchMode::Prefix => r
                    .names_like(query, mode == MatchMode::Prefix, limit.saturating_mul(4))?
                    .into_iter()
                    .map(|(id, name)| NameHit {
                        score: 1000 - (name.len() as i64 - query.len() as i64),
                        id,
                        name,
                    })
                    .collect(),
                MatchMode::Fuzzy => {
                    let q: Vec<u8> = query.bytes().map(|b| b.to_ascii_lowercase()).collect();
                    let mut out = Vec::new();
                    r.all_names(&mut |id, name| {
                        if let Some(score) = fuzzy_score(name.as_bytes(), &q) {
                            out.push(NameHit {
                                id,
                                name: name.to_owned(),
                                score,
                            });
                        }
                    })?;
                    out
                }
            };
            if case_sensitive {
                hits.retain(|h| match mode {
                    MatchMode::Exact => h.name == query,
                    MatchMode::Prefix => h.name.starts_with(query),
                    MatchMode::Fuzzy => true,
                });
            }
            hits.sort_by(|a, b| b.score.cmp(&a.score).then_with(|| a.name.cmp(&b.name)));
            hits.truncate(limit);
            Ok(hits)
        })
    }

    /// Definitions whose names match `query`, best name first (`pb query symbol`, the symbol
    /// picker). `kinds` filters by kind when not empty.
    pub fn symbols(
        &self,
        query: &str,
        mode: MatchMode,
        kinds: &[SymbolKind],
        limit: usize,
        overlay: &Overlay,
    ) -> Result<Vec<Hit>> {
        let generation = self.generation();
        let case_sensitive =
            query.bytes().any(|b| b.is_ascii_uppercase()) && mode != MatchMode::Fuzzy;
        // Some names are only referenced, never defined: ask for more than `limit`.
        let names =
            self.search_names(query, mode, case_sensitive, limit.saturating_mul(4).max(64))?;
        let mut score: FxHashMap<&str, i64> = FxHashMap::default();
        for n in &names {
            score.insert(n.name.as_str(), n.score);
        }
        let ids: Vec<u32> = names.iter().map(|n| n.id).collect();
        let rows = self
            .shared
            .with_reader(|r| r.defs_for_names(&ids, kinds, limit.saturating_mul(4)))?;
        let mut hits: Vec<(i64, Hit)> = rows
            .into_iter()
            .filter(|d| !overlay.contains_key(&d.path))
            .map(|d| {
                (
                    score.get(d.name.as_str()).copied().unwrap_or(0),
                    def_hit(d, generation),
                )
            })
            .collect();
        let q_lower: Vec<u8> = query.bytes().map(|b| b.to_ascii_lowercase()).collect();
        for (rel, file) in overlay {
            for tag in &self.overlay_data(rel, file).tags.defs {
                if !kinds.is_empty() && !kinds.contains(&tag.kind) {
                    continue;
                }
                let s = match_name(&tag.name, query, &q_lower, mode, case_sensitive);
                if let Some(s) = s {
                    hits.push((
                        s,
                        Hit {
                            path: rel.clone(),
                            span: tag.span,
                            name: Some(tag.name.clone()),
                            kind: Some(tag.kind),
                            text: String::new(),
                            source: Source::Tags,
                            stale: false,
                            generation,
                        },
                    ));
                }
            }
        }
        hits.sort_by(|(sa, a), (sb, b)| {
            sb.cmp(sa)
                .then_with(|| a.path.cmp(&b.path))
                .then_with(|| a.span.line.cmp(&b.span.line))
        });
        hits.truncate(limit);
        Ok(hits.into_iter().map(|(_, h)| h).collect())
    }

    /// Definitions of exactly `name` from tags (`pb query def NAME`).
    pub fn definitions(
        &self,
        name: &str,
        kinds: &[SymbolKind],
        overlay: &Overlay,
    ) -> Result<Vec<Hit>> {
        let mut hits = self.symbols(name, MatchMode::Exact, kinds, 1000, overlay)?;
        hits.retain(|h| h.name.as_deref() == Some(name));
        hits.sort_by(|a, b| {
            (&a.path, a.span.line, a.span.col).cmp(&(&b.path, b.span.line, b.span.col))
        });
        Ok(hits)
    }

    /// The definitions in one file, in order (a document-symbol fallback).
    pub fn file_symbols(&self, rel: &str, overlay: &Overlay) -> Result<Vec<Hit>> {
        let generation = self.generation();
        if let Some(file) = overlay.get(rel) {
            return Ok(self
                .overlay_data(rel, file)
                .tags
                .defs
                .iter()
                .map(|t| Hit {
                    path: rel.to_owned(),
                    span: t.span,
                    name: Some(t.name.clone()),
                    kind: Some(t.kind),
                    text: String::new(),
                    source: Source::Tags,
                    stale: false,
                    generation,
                })
                .collect());
        }
        let rows = self.shared.with_reader(|r| r.defs_in_file(rel))?;
        Ok(rows.into_iter().map(|d| def_hit(d, generation)).collect())
    }

    /// References to `name` from tags, found through the trigram index (`pb query refs NAME`).
    pub fn tag_references(&self, name: &str, limit: usize, overlay: &Overlay) -> Result<Vec<Hit>> {
        let generation = self.generation();
        let mut hits = Vec::new();
        let name_id = self
            .search_names(name, MatchMode::Exact, true, 1)?
            .first()
            .map(|h| h.id);
        if let Some(name_id) = name_id {
            let candidates = self.shared.text.candidates(&TrigramQuery::literal(name))?;
            self.shared.with_reader(|r| {
                for (id, path) in candidate_paths(r, &candidates, overlay)? {
                    if hits.len() >= limit {
                        break;
                    }
                    let refs = r.refs_of_file(id)?;
                    for e in refs.iter().filter(|e| e.name_id == name_id) {
                        hits.push(Hit {
                            path: path.clone(),
                            span: Span {
                                line: e.line,
                                col: e.col,
                                end_line: e.line,
                                end_col: e.col + name.len() as u32,
                            },
                            name: Some(name.to_owned()),
                            kind: Some(e.kind),
                            text: String::new(),
                            source: Source::Tags,
                            stale: false,
                            generation,
                        });
                    }
                }
                Ok(())
            })?;
        }
        for (rel, file) in overlay {
            for tag in &self.overlay_data(rel, file).tags.refs {
                if tag.name == name && tag.role == TagRole::Reference {
                    hits.push(Hit {
                        path: rel.clone(),
                        span: tag.span,
                        name: Some(tag.name.clone()),
                        kind: Some(tag.kind),
                        text: String::new(),
                        source: Source::Tags,
                        stale: false,
                        generation,
                    });
                }
            }
        }
        hits.sort_by(|a, b| {
            (&a.path, a.span.line, a.span.col).cmp(&(&b.path, b.span.line, b.span.col))
        });
        hits.truncate(limit);
        Ok(hits)
    }

    /// Stored LSP edges of `kind` for the symbol defined at `rel:line:col`
    /// (references and implementations).
    pub fn edges_from_def(
        &self,
        rel: &str,
        line: u32,
        col: u32,
        kind: EdgeKind,
        overlay: &Overlay,
    ) -> Result<Vec<Hit>> {
        let generation = self.generation();
        self.shared.with_reader(|r| {
            let edges = r.edges_for_def(rel, line, col, kind)?;
            Ok(edges
                .into_iter()
                .map(|e| self.edge_hit(r, &e, false, overlay, generation))
                .collect())
        })
    }

    /// Stored LSP edges of `kind` from a use at `rel:line:col` (definitions, type definitions).
    pub fn edges_from_site(
        &self,
        rel: &str,
        line: u32,
        col: u32,
        kind: EdgeKind,
        overlay: &Overlay,
    ) -> Result<Vec<Hit>> {
        let generation = self.generation();
        self.shared.with_reader(|r| {
            let edges = r.edges_at_site(rel, line, col, kind)?;
            Ok(edges
                .into_iter()
                .map(|e| self.edge_hit(r, &e, true, overlay, generation))
                .collect())
        })
    }

    fn edge_hit(
        &self,
        r: &dyn SymbolReader,
        e: &Edge,
        to_def: bool,
        overlay: &Overlay,
        generation: u64,
    ) -> Hit {
        let def_fresh = self.current_hash(r, &e.def.path, overlay) == Some(e.def.hash);
        let site_fresh = self.current_hash(r, &e.site.path, overlay) == Some(e.site.hash);
        let at = if to_def { &e.def } else { &e.site };
        Hit {
            path: at.path.clone(),
            span: at.span,
            name: Some(e.name.clone()),
            kind: None,
            text: String::new(),
            source: Source::Edge,
            stale: !(def_fresh && site_fresh),
            generation,
        }
    }

    /// The content hash queries see for `rel` (for stamping edges).
    pub fn hash_of(&self, rel: &str, overlay: &Overlay) -> Option<u64> {
        self.shared
            .with_reader(|r| Ok(self.current_hash(r, rel, overlay)))
            .ok()
            .flatten()
    }

    /// Lines matching `q`, narrowed by the trigram index and verified against the text
    /// (`pb query grep`). One hit per line, ordered by path and line.
    pub fn grep(&self, q: &GrepQuery, overlay: &Overlay) -> Result<Vec<Hit>> {
        let generation = self.generation();
        let (re, tq) = compile_grep(q)?;
        let candidates = self.shared.text.candidates(&tq)?;
        let files = self
            .shared
            .with_reader(|r| candidate_paths(r, &candidates, overlay))?;
        let mut hits = Vec::new();
        let step = rayon::current_num_threads().max(1) * 8;
        for chunk in files.chunks(step) {
            let found: Vec<Vec<Hit>> = chunk
                .par_iter()
                .map(|(_, rel)| {
                    let Ok(bytes) = std::fs::read(self.shared.root.join(rel)) else {
                        return Vec::new();
                    };
                    grep_bytes(&re, &bytes, q.limit)
                        .into_iter()
                        .map(|(span, text)| Hit {
                            path: rel.clone(),
                            span,
                            name: None,
                            kind: None,
                            text,
                            source: Source::Trigram,
                            stale: false,
                            generation,
                        })
                        .collect()
                })
                .collect();
            hits.extend(found.into_iter().flatten());
            if hits.len() >= q.limit {
                break;
            }
        }
        for (rel, file) in overlay {
            for (span, text) in grep_bytes(&re, &file.bytes, q.limit) {
                hits.push(Hit {
                    path: rel.clone(),
                    span,
                    name: None,
                    kind: None,
                    text,
                    source: Source::Trigram,
                    stale: false,
                    generation,
                });
            }
        }
        hits.sort_by(|a, b| (&a.path, a.span.line).cmp(&(&b.path, b.span.line)));
        hits.truncate(q.limit);
        Ok(hits)
    }

    /// Files `rel` imports, or files importing `rel`.
    pub fn deps(&self, rel: &str, direction: DepDirection, overlay: &Overlay) -> Result<Vec<Dep>> {
        let generation = self.generation();
        self.shared.with_reader(|r| {
            let mut out = Vec::new();
            match direction {
                DepDirection::Imports => {
                    let rows: Vec<ImportRow> = match overlay.get(rel) {
                        Some(file) => self
                            .overlay_data(rel, file)
                            .imports
                            .iter()
                            .map(|(module, key, target, line)| ImportRow {
                                file_id: 0,
                                path: rel.to_owned(),
                                module: module.clone(),
                                key: key.clone(),
                                target: target.clone(),
                                line: *line,
                            })
                            .collect(),
                        None => r.imports_of(rel)?,
                    };
                    for row in rows {
                        out.push(Dep {
                            to: resolve_import(r, &row)?,
                            from: row.path,
                            line: row.line,
                            module: row.module,
                            generation,
                        });
                    }
                }
                DepDirection::Importers => {
                    let dotted = dotted_path(rel);
                    let parts: Vec<&str> = dotted.split('.').collect();
                    let keys: Vec<String> =
                        (0..parts.len()).map(|i| parts[i..].join(".")).collect();
                    for row in r.importers(&keys, &module_stem(rel))? {
                        if overlay.contains_key(&row.path) {
                            continue;
                        }
                        let to = resolve_import(r, &row)?;
                        if to.iter().any(|t| t == rel) {
                            out.push(Dep {
                                from: row.path,
                                line: row.line,
                                module: row.module,
                                to,
                                generation,
                            });
                        }
                    }
                    for (orel, file) in overlay {
                        for (module, key, target, line) in &self.overlay_data(orel, file).imports {
                            let row = ImportRow {
                                file_id: 0,
                                path: orel.clone(),
                                module: module.clone(),
                                key: key.clone(),
                                target: target.clone(),
                                line: *line,
                            };
                            let to = resolve_import(r, &row)?;
                            if to.iter().any(|t| t == rel) {
                                out.push(Dep {
                                    from: orel.clone(),
                                    line: *line,
                                    module: module.clone(),
                                    to,
                                    generation,
                                });
                            }
                        }
                    }
                    out.sort_by(|a, b| (&a.from, a.line).cmp(&(&b.from, b.line)));
                }
            }
            Ok(out)
        })
    }

    /// Fills each hit's `text` with its line, from the overlay or the file on disk.
    pub fn fill_text(&self, hits: &mut [Hit], overlay: &Overlay) {
        let mut cache: FxHashMap<String, Option<Arc<Vec<u8>>>> = FxHashMap::default();
        for h in hits.iter_mut() {
            if !h.text.is_empty() {
                continue;
            }
            let bytes = cache
                .entry(h.path.clone())
                .or_insert_with(|| match overlay.get(&h.path) {
                    Some(o) => Some(Arc::new(o.bytes.clone())),
                    None => std::fs::read(self.shared.root.join(&h.path))
                        .ok()
                        .map(Arc::new),
                });
            if let Some(b) = bytes {
                h.text = line_text(b, h.span.line);
            }
        }
    }
}

/// The indexed files among `candidates`, but those the overlay replaces, in path order: a
/// query that stops at its limit then keeps the first results by path, whatever the file ids
/// (which follow the order files were indexed in).
fn candidate_paths(
    r: &dyn SymbolReader,
    candidates: &roaring::RoaringBitmap,
    overlay: &Overlay,
) -> Result<Vec<(u32, String)>> {
    let mut files = Vec::with_capacity(candidates.len() as usize);
    for id in candidates {
        if let Some(f) = r.file_by_id(id)?
            && !overlay.contains_key(&f.path)
        {
            files.push((id, f.path));
        }
    }
    files.sort_by(|a, b| a.1.cmp(&b.1));
    Ok(files)
}

fn def_hit(d: DefRow, generation: u64) -> Hit {
    Hit {
        path: d.path,
        span: d.span,
        name: Some(d.name),
        kind: Some(d.kind),
        text: String::new(),
        source: Source::Tags,
        stale: false,
        generation,
    }
}

fn match_name(
    name: &str,
    query: &str,
    q_lower: &[u8],
    mode: MatchMode,
    case_sensitive: bool,
) -> Option<i64> {
    let len_penalty = (name.len() as i64 - query.len() as i64).max(0);
    match mode {
        MatchMode::Exact => {
            let ok = if case_sensitive {
                name == query
            } else {
                name.eq_ignore_ascii_case(query)
            };
            ok.then_some(1000 - len_penalty)
        }
        MatchMode::Prefix => {
            let ok = if case_sensitive {
                name.starts_with(query)
            } else {
                name.len() >= query.len()
                    && name.as_bytes()[..query.len()].eq_ignore_ascii_case(query.as_bytes())
            };
            ok.then_some(1000 - len_penalty)
        }
        MatchMode::Fuzzy => fuzzy_score(name.as_bytes(), q_lower),
    }
}

/// Files an import resolves to: for a relative import, the files whose module stem is the one
/// recorded; else files whose dotted path ends with the longest prefix of its key that names a
/// file.
fn resolve_import(r: &dyn SymbolReader, row: &ImportRow) -> Result<Vec<String>> {
    if let Some(stem) = &row.target {
        let last = stem.rsplit('/').next().unwrap_or(stem);
        let mut found: Vec<String> = r
            .files_with_module(last)?
            .into_iter()
            .filter(|p| module_stem(p) == *stem && *p != row.path)
            .collect();
        found.sort();
        return Ok(found);
    }
    let parts: Vec<&str> = row.key.split('.').filter(|p| !p.is_empty()).collect();
    for len in (1..=parts.len()).rev() {
        let want = &parts[..len];
        let Some(last) = want.last() else { continue };
        let mut found: Vec<String> = r
            .files_with_module(last)?
            .into_iter()
            .filter(|p| {
                let dotted = dotted_path(p);
                let have: Vec<&str> = dotted.split('.').collect();
                have.len() >= want.len() && have[have.len() - want.len()..] == *want
            })
            .filter(|p| *p != row.path)
            .collect();
        if !found.is_empty() {
            found.sort();
            return Ok(found);
        }
    }
    Ok(Vec::new())
}

/// The verifying regex and the trigram query for a grep.
pub fn compile_grep(q: &GrepQuery) -> Result<(regex::bytes::Regex, TrigramQuery)> {
    let pattern = if q.regex {
        q.pattern.clone()
    } else {
        regex::escape(&q.pattern)
    };
    let re = regex::bytes::RegexBuilder::new(&pattern)
        .case_insensitive(q.case_insensitive)
        .multi_line(true)
        .build()
        .with_context(|| format!("invalid pattern {:?}", q.pattern))?;
    let tq = if q.regex {
        let hir = regex_syntax::ParserBuilder::new()
            .case_insensitive(q.case_insensitive)
            .multi_line(true)
            .build()
            .parse(&pattern)
            .with_context(|| format!("invalid pattern {:?}", q.pattern))?;
        TrigramQuery::regex(&hir)
    } else {
        TrigramQuery::literal(&q.pattern)
    };
    Ok((re, tq))
}

/// The first match on each matching line of `bytes`, up to `max` lines.
pub fn grep_bytes(re: &regex::bytes::Regex, bytes: &[u8], max: usize) -> Vec<(Span, String)> {
    let mut out = Vec::new();
    let mut line = 0u32;
    let mut line_start = 0usize;
    let mut scanned = 0usize;
    let mut last_line = u32::MAX;
    for m in re.find_iter(bytes) {
        for (i, &b) in bytes[scanned..m.start()].iter().enumerate() {
            if b == b'\n' {
                line += 1;
                line_start = scanned + i + 1;
            }
        }
        scanned = m.start();
        if line == last_line {
            continue;
        }
        last_line = line;
        let line_end = bytes[line_start..]
            .iter()
            .position(|&b| b == b'\n')
            .map_or(bytes.len(), |p| line_start + p);
        let end = m.end().min(line_end);
        let text = display_text(&bytes[line_start..line_end]);
        out.push((
            Span {
                line,
                col: (m.start() - line_start) as u32,
                end_line: line,
                end_col: (end - line_start) as u32,
            },
            text,
        ));
        if out.len() >= max {
            break;
        }
    }
    out
}

impl IndexHandle {
    /// The stored index as sorted lines without ids, plus a check that the trigram store holds
    /// exactly the indexed files (for tests).
    #[doc(hidden)]
    pub fn dump(&self) -> Result<Vec<String>> {
        let live = self.shared.text.live_files();
        self.shared.with_reader(|r| {
            let mut lines = r.dump()?;
            let mut ids = roaring::RoaringBitmap::new();
            for line in r.file_ids()? {
                ids.insert(line);
            }
            if ids != live {
                lines.push(format!(
                    "trigram files differ: index {ids:?} trigram {live:?}"
                ));
            }
            Ok(lines)
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn grep_reports_each_line_once() {
        let re = regex::bytes::Regex::new("ab").unwrap();
        let got = grep_bytes(&re, b"xx ab ab\nno\r\n ab\r\n", 10);
        assert_eq!(got.len(), 2);
        assert_eq!(
            (got[0].0.line, got[0].0.col, got[0].1.as_str()),
            (0, 3, "xx ab ab")
        );
        assert_eq!(
            (got[1].0.line, got[1].0.col, got[1].1.as_str()),
            (2, 1, " ab")
        );
    }

    #[test]
    fn merge_prefers_trusted_sources() {
        let hit = |source, stale, line| Hit {
            path: "a.rs".into(),
            span: Span {
                line,
                col: 0,
                end_line: line,
                end_col: 1,
            },
            name: None,
            kind: None,
            text: String::new(),
            source,
            stale,
            generation: 0,
        };
        let merged = merge(vec![
            vec![hit(Source::Tags, false, 1), hit(Source::Tags, false, 2)],
            vec![hit(Source::Edge, true, 1), hit(Source::Edge, false, 3)],
            vec![hit(Source::Lsp, false, 3)],
        ]);
        let got: Vec<(Source, u32)> = merged.iter().map(|h| (h.source, h.span.line)).collect();
        assert_eq!(
            got,
            vec![(Source::Lsp, 3), (Source::Edge, 1), (Source::Tags, 2)]
        );
    }
}
