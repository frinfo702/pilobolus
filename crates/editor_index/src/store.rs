//! Symbols, references, imports, file metadata and LSP edges in SQLite (WAL).
//!
//! Paths are stored relative to the workspace root with `/` separators. A file's row is
//! replaced (with a fresh id) whenever its content changes, so a file id names one version of a
//! file, and the trigram store can key postings on it.
//!
//! References are packed per file into one blob: there are several times more of them than
//! definitions, and they are looked up by name only after the trigram index has narrowed the
//! files down, so a row each (and an index) would cost far more disk than it saves time.

use crate::lang::{Span, SymbolKind};
use anyhow::{Context, Result, ensure};
use rusqlite::{Connection, OpenFlags, OptionalExtension, params};
use serde::{Deserialize, Serialize};
use std::path::Path;

/// Bumped whenever the schema changes; a mismatch rebuilds the index from scratch.
pub const SCHEMA_VERSION: i64 = 1;

/// How much of a file is indexed (size tiers).
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Tier {
    /// Up to 10 MB: tags, imports and trigrams.
    Full,
    /// 10–100 MB: trigrams only.
    TrigramOnly,
}

impl Tier {
    fn code(self) -> i64 {
        match self {
            Self::Full => 0,
            Self::TrigramOnly => 1,
        }
    }

    fn from_code(code: i64) -> Self {
        if code == 1 {
            Self::TrigramOnly
        } else {
            Self::Full
        }
    }
}

/// A file as the index last saw it.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct FileState {
    pub id: u32,
    pub path: String,
    pub mtime_ns: i64,
    pub size: u64,
    pub hash: u64,
    pub tier: Tier,
    pub lang: Option<String>,
}

/// A definition row.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct DefRow {
    pub file_id: u32,
    pub path: String,
    pub name: String,
    pub kind: SymbolKind,
    pub span: Span,
}

/// One reference decoded from a file's reference blob.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct RefEntry {
    pub name_id: u32,
    pub kind: SymbolKind,
    pub line: u32,
    pub col: u32,
}

/// An import recorded for a file.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct ImportRow {
    pub file_id: u32,
    pub path: String,
    pub module: String,
    pub key: String,
    pub target: Option<String>,
    pub line: u32,
}

/// What an LSP edge connects.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum EdgeKind {
    Definition,
    Reference,
    TypeDefinition,
    Implementation,
}

impl EdgeKind {
    fn code(self) -> i64 {
        match self {
            Self::Definition => 0,
            Self::Reference => 1,
            Self::TypeDefinition => 2,
            Self::Implementation => 3,
        }
    }

    fn from_code(code: i64) -> Self {
        match code {
            1 => Self::Reference,
            2 => Self::TypeDefinition,
            3 => Self::Implementation,
            _ => Self::Definition,
        }
    }
}

/// A position in a file of known content.
#[derive(Clone, Debug, Eq, PartialEq, Hash, Serialize, Deserialize)]
pub struct Site {
    pub path: String,
    pub span: Span,
    /// Content hash of the file when the LSP resolved the edge.
    pub hash: u64,
}

/// An LSP-resolved edge between the symbol defined at `def` and a `site` that uses it (or,
/// for [`EdgeKind::Definition`], the site the request was made from).
///
/// A symbol is identified by its definition's location, its name and the content hash of the
/// defining file: LSP results are locations, so that is what can be matched without a name
/// resolver of our own. `symbol` carries the same identity as a SCIP symbol string (scheme
/// `pilobolus`, the path as namespace descriptors, the name as a term), so a SCIP importer can
/// later fill the column with real SCIP symbols.
#[derive(Clone, Debug, Eq, PartialEq, Hash, Serialize, Deserialize)]
pub struct Edge {
    pub kind: EdgeKind,
    pub name: String,
    pub def: Site,
    pub site: Site,
}

impl Edge {
    /// The SCIP-compatible symbol string for `name` defined in `path`.
    pub fn scip_symbol(path: &str, name: &str) -> String {
        let mut s = String::from("pilobolus . . . ");
        for part in path.split('/').filter(|p| !p.is_empty()) {
            push_scip_name(&mut s, part);
            s.push('/');
        }
        push_scip_name(&mut s, name);
        s.push('.');
        s
    }
}

fn push_scip_name(out: &mut String, name: &str) {
    let simple = !name.is_empty()
        && name
            .chars()
            .all(|c| c.is_alphanumeric() || matches!(c, '_' | '+' | '-' | '$'));
    if simple {
        out.push_str(name);
    } else {
        out.push('`');
        out.push_str(&name.replace('`', "``"));
        out.push('`');
    }
}

/// One file's worth of writes.
#[derive(Clone, Debug, Default)]
pub struct FileWrite {
    pub path: String,
    pub mtime_ns: i64,
    pub size: u64,
    pub hash: u64,
    pub tier: Option<Tier>,
    pub lang: Option<String>,
    pub module: Option<String>,
    /// `(name id, kind, span)`
    pub defs: Vec<(u32, SymbolKind, Span)>,
    pub refs: Vec<RefEntry>,
    /// `(module as written, lookup key, resolved target)`
    pub imports: Vec<(String, String, Option<String>, u32)>,
}

/// One batch of changes, committed in one transaction.
#[derive(Clone, Debug, Default)]
pub struct WriteBatch {
    /// New names to intern, with the ids already assigned to them.
    pub names: Vec<(u32, String)>,
    /// Files whose content changed or that are new; any old version is removed.
    pub upserts: Vec<FileWrite>,
    /// Files whose content is unchanged but whose mtime moved.
    pub touches: Vec<(String, i64)>,
    pub removes: Vec<String>,
}

/// What a commit did, for the trigram store and the caller's path map.
#[derive(Clone, Debug, Default)]
pub struct CommitOutcome {
    pub generation: u64,
    /// `(path, new file id)` per upsert, in order.
    pub inserted: Vec<(String, u32)>,
    /// Ids of file versions that are gone.
    pub removed: Vec<u32>,
}

/// Write side of the symbol store.
pub trait SymbolStore: Send {
    fn generation(&self) -> Result<u64>;
    fn file_states(&self) -> Result<Vec<FileState>>;
    fn names(&self, after_id: u32) -> Result<Vec<(u32, String)>>;
    /// Every name, in no particular order, without collecting them.
    fn for_each_name(&self, f: &mut dyn FnMut(u32, &str)) -> Result<()>;
    fn commit(&mut self, batch: &WriteBatch) -> Result<CommitOutcome>;
    fn write_edges(&mut self, edges: &[Edge], replace_from: &[(EdgeKind, Site)]) -> Result<()>;
    fn clear(&mut self) -> Result<()>;
}

/// Read side of the symbol store; one per querying thread.
pub trait SymbolReader: Send {
    fn generation(&self) -> Result<u64>;
    fn defs_for_names(
        &self,
        name_ids: &[u32],
        kinds: &[SymbolKind],
        limit: usize,
    ) -> Result<Vec<DefRow>>;
    fn defs_in_file(&self, path: &str) -> Result<Vec<DefRow>>;
    fn refs_of_file(&self, file_id: u32) -> Result<Vec<RefEntry>>;
    fn file(&self, path: &str) -> Result<Option<FileState>>;
    fn file_by_id(&self, id: u32) -> Result<Option<FileState>>;
    fn files_with_module(&self, module: &str) -> Result<Vec<String>>;
    fn imports_of(&self, path: &str) -> Result<Vec<ImportRow>>;
    fn importers(&self, keys: &[String], target: &str) -> Result<Vec<ImportRow>>;
    fn edges_for_def(&self, path: &str, line: u32, col: u32, kind: EdgeKind) -> Result<Vec<Edge>>;
    fn edges_at_site(&self, path: &str, line: u32, col: u32, kind: EdgeKind) -> Result<Vec<Edge>>;
    fn name_id(&self, name: &str) -> Result<Option<u32>>;
    /// Names equal to (`prefix == false`) or starting with `query`, ignoring ASCII case; for
    /// when the in-memory name table is not loaded.
    fn names_like(&self, query: &str, prefix: bool, limit: usize) -> Result<Vec<(u32, String)>>;
    /// Every name, in id order (a fuzzy search without the in-memory table).
    fn all_names(&self, f: &mut dyn FnMut(u32, &str)) -> Result<()>;
    fn stats(&self) -> Result<StoreStats>;
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct StoreStats {
    pub files: u64,
    pub defs: u64,
    pub edges: u64,
}

const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value INTEGER NOT NULL) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS files(
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    path TEXT NOT NULL UNIQUE,
    mtime_ns INTEGER NOT NULL,
    size INTEGER NOT NULL,
    hash INTEGER NOT NULL,
    tier INTEGER NOT NULL,
    lang TEXT,
    module TEXT
);
CREATE INDEX IF NOT EXISTS files_module ON files(module);
CREATE TABLE IF NOT EXISTS names(id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE);
CREATE INDEX IF NOT EXISTS names_nocase ON names(name COLLATE NOCASE);
CREATE TABLE IF NOT EXISTS defs(
    file_id INTEGER NOT NULL,
    name_id INTEGER NOT NULL,
    kind INTEGER NOT NULL,
    line INTEGER NOT NULL,
    col INTEGER NOT NULL,
    end_line INTEGER NOT NULL,
    end_col INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS defs_name ON defs(name_id);
CREATE INDEX IF NOT EXISTS defs_file ON defs(file_id);
CREATE TABLE IF NOT EXISTS refs(file_id INTEGER PRIMARY KEY, data BLOB NOT NULL);
CREATE TABLE IF NOT EXISTS imports(
    file_id INTEGER NOT NULL,
    module TEXT NOT NULL,
    key TEXT NOT NULL,
    target TEXT,
    line INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS imports_file ON imports(file_id);
CREATE INDEX IF NOT EXISTS imports_key ON imports(key);
CREATE INDEX IF NOT EXISTS imports_target ON imports(target);
CREATE TABLE IF NOT EXISTS edges(
    kind INTEGER NOT NULL,
    symbol TEXT NOT NULL,
    name TEXT NOT NULL,
    def_path TEXT NOT NULL, def_line INTEGER NOT NULL, def_col INTEGER NOT NULL,
    def_end_line INTEGER NOT NULL, def_end_col INTEGER NOT NULL, def_hash INTEGER NOT NULL,
    site_path TEXT NOT NULL, site_line INTEGER NOT NULL, site_col INTEGER NOT NULL,
    site_end_line INTEGER NOT NULL, site_end_col INTEGER NOT NULL, site_hash INTEGER NOT NULL,
    UNIQUE(kind, def_path, def_line, def_col, site_path, site_line, site_col)
);
CREATE INDEX IF NOT EXISTS edges_def ON edges(def_path, def_line, def_col, kind);
CREATE INDEX IF NOT EXISTS edges_site ON edges(site_path, site_line, kind);
";

fn configure(conn: &Connection) -> Result<()> {
    conn.execute_batch(
        "PRAGMA journal_mode=WAL;
         PRAGMA synchronous=NORMAL;
         PRAGMA temp_store=MEMORY;
         PRAGMA mmap_size=268435456;
         PRAGMA cache_size=-16000;
         PRAGMA busy_timeout=5000;",
    )?;
    Ok(())
}

/// Opens the database file at `path` for writing, creating it (mode 0600) if needed.
///
/// Returns `Ok(None)` when the file is not a database or holds another schema version: the
/// caller deletes it and starts over.
pub fn open_writer(path: &Path) -> Result<Option<SqliteStore>> {
    if !path.exists() {
        use std::os::unix::fs::OpenOptionsExt;
        std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(path)
            .with_context(|| format!("create {}", path.display()))?;
    }
    let conn = match Connection::open(path) {
        Ok(c) => c,
        Err(e) => {
            log::warn!(
                "index database {} does not open ({e}); rebuilding",
                path.display()
            );
            return Ok(None);
        }
    };
    // Only the header here: opening must not read the whole database (the second launch
    // has to be fast at any size). The full check runs later, on the writer thread
    // ([`SqliteStore::quick_check`]).
    let healthy = configure(&conn).is_ok()
        && conn
            .query_row("PRAGMA schema_version", [], |r| r.get::<_, i64>(0))
            .is_ok();
    if !healthy {
        log::warn!(
            "index database {} failed its check; rebuilding",
            path.display()
        );
        return Ok(None);
    }
    let version = conn.execute_batch(SCHEMA).and_then(|()| {
        conn.query_row(
            "SELECT value FROM meta WHERE key='schema_version'",
            [],
            |r| r.get::<_, i64>(0),
        )
        .optional()
    });
    match version {
        Ok(Some(v)) if v == SCHEMA_VERSION => {}
        Ok(Some(v)) => {
            log::info!("index schema {v} != {SCHEMA_VERSION}; rebuilding");
            return Ok(None);
        }
        Ok(None) => {
            conn.execute(
                "INSERT INTO meta(key, value) VALUES('schema_version', ?1), ('generation', 0)",
                params![SCHEMA_VERSION],
            )?;
        }
        Err(e) => {
            log::warn!(
                "index database {} is damaged ({e}); rebuilding",
                path.display()
            );
            return Ok(None);
        }
    }
    Ok(Some(SqliteStore { conn }))
}

/// Opens a reader on an existing database. `read_only` also refuses writes at the SQLite
/// level (for `pb query` without a server).
pub fn open_reader(path: &Path, read_only: bool) -> Result<SqliteReader> {
    let flags = if read_only {
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX
    } else {
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX
    };
    let conn = Connection::open_with_flags(path, flags)
        .with_context(|| format!("open {}", path.display()))?;
    conn.execute_batch(
        "PRAGMA mmap_size=268435456; PRAGMA cache_size=-8000; PRAGMA busy_timeout=5000;",
    )?;
    let version: i64 = conn
        .query_row(
            "SELECT value FROM meta WHERE key='schema_version'",
            [],
            |r| r.get(0),
        )
        .context("index has no schema version")?;
    ensure!(
        version == SCHEMA_VERSION,
        "index schema {version} != {SCHEMA_VERSION}"
    );
    Ok(SqliteReader { conn })
}

/// [`SymbolStore`] on SQLite.
pub struct SqliteStore {
    conn: Connection,
}

impl SqliteStore {
    /// SQLite's `quick_check`: reads every page, so it runs off the open path.
    pub fn quick_check(&self) -> bool {
        self.conn
            .query_row("PRAGMA quick_check(1)", [], |r| r.get::<_, String>(0))
            .is_ok_and(|s| s == "ok")
    }
}

/// [`SymbolReader`] on SQLite.
pub struct SqliteReader {
    conn: Connection,
}

fn put_varint(out: &mut Vec<u8>, mut v: u64) {
    while v >= 0x80 {
        out.push((v as u8) | 0x80);
        v >>= 7;
    }
    out.push(v as u8);
}

fn get_varint(data: &[u8], pos: &mut usize) -> Option<u64> {
    let mut v: u64 = 0;
    let mut shift = 0;
    loop {
        let b = *data.get(*pos)?;
        *pos += 1;
        v |= u64::from(b & 0x7F) << shift;
        if b < 0x80 {
            return Some(v);
        }
        shift += 7;
        if shift > 63 {
            return None;
        }
    }
}

/// Packs references (sorted by position) into the blob format.
pub fn encode_refs(refs: &[RefEntry]) -> Vec<u8> {
    let mut out = Vec::with_capacity(refs.len() * 5);
    put_varint(&mut out, refs.len() as u64);
    let mut prev_line = 0u32;
    for r in refs {
        put_varint(&mut out, u64::from(r.name_id));
        put_varint(&mut out, u64::from(r.line.saturating_sub(prev_line)));
        put_varint(&mut out, u64::from(r.col));
        out.push(r.kind.code());
        prev_line = r.line;
    }
    out
}

pub fn decode_refs(data: &[u8]) -> Vec<RefEntry> {
    let mut pos = 0;
    let Some(n) = get_varint(data, &mut pos) else {
        return Vec::new();
    };
    let mut out = Vec::with_capacity(usize::try_from(n).unwrap_or(0).min(1 << 20));
    let mut line = 0u32;
    for _ in 0..n {
        let (Some(name_id), Some(dl), Some(col)) = (
            get_varint(data, &mut pos),
            get_varint(data, &mut pos),
            get_varint(data, &mut pos),
        ) else {
            break;
        };
        let Some(&kind) = data.get(pos) else { break };
        pos += 1;
        line += dl as u32;
        out.push(RefEntry {
            name_id: name_id as u32,
            kind: SymbolKind::from_code(i64::from(kind)),
            line,
            col: col as u32,
        });
    }
    out
}

fn hash_to_sql(h: u64) -> i64 {
    h as i64
}

fn hash_from_sql(h: i64) -> u64 {
    h as u64
}

fn row_to_file(r: &rusqlite::Row<'_>) -> rusqlite::Result<FileState> {
    Ok(FileState {
        id: r.get::<_, i64>(0)? as u32,
        path: r.get(1)?,
        mtime_ns: r.get(2)?,
        size: r.get::<_, i64>(3)? as u64,
        hash: hash_from_sql(r.get(4)?),
        tier: Tier::from_code(r.get(5)?),
        lang: r.get(6)?,
    })
}

const FILE_COLS: &str = "id, path, mtime_ns, size, hash, tier, lang";

fn row_to_edge(r: &rusqlite::Row<'_>) -> rusqlite::Result<Edge> {
    let span = |base: usize| -> rusqlite::Result<Span> {
        Ok(Span {
            line: r.get::<_, i64>(base)? as u32,
            col: r.get::<_, i64>(base + 1)? as u32,
            end_line: r.get::<_, i64>(base + 2)? as u32,
            end_col: r.get::<_, i64>(base + 3)? as u32,
        })
    };
    Ok(Edge {
        kind: EdgeKind::from_code(r.get(0)?),
        name: r.get(1)?,
        def: Site {
            path: r.get(2)?,
            span: span(3)?,
            hash: hash_from_sql(r.get(7)?),
        },
        site: Site {
            path: r.get(8)?,
            span: span(9)?,
            hash: hash_from_sql(r.get(13)?),
        },
    })
}

const EDGE_COLS: &str = "kind, name, def_path, def_line, def_col, def_end_line, def_end_col, def_hash, \
     site_path, site_line, site_col, site_end_line, site_end_col, site_hash";

impl SqliteStore {
    fn bump_generation(tx: &rusqlite::Transaction<'_>) -> Result<u64> {
        tx.execute(
            "UPDATE meta SET value = value + 1 WHERE key='generation'",
            [],
        )?;
        Ok(
            tx.query_row("SELECT value FROM meta WHERE key='generation'", [], |r| {
                r.get::<_, i64>(0)
            })? as u64,
        )
    }
}

impl SymbolStore for SqliteStore {
    fn generation(&self) -> Result<u64> {
        Ok(self
            .conn
            .query_row("SELECT value FROM meta WHERE key='generation'", [], |r| {
                r.get::<_, i64>(0)
            })? as u64)
    }

    fn file_states(&self) -> Result<Vec<FileState>> {
        let mut stmt = self
            .conn
            .prepare(&format!("SELECT {FILE_COLS} FROM files"))?;
        let rows = stmt.query_map([], row_to_file)?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    fn names(&self, after_id: u32) -> Result<Vec<(u32, String)>> {
        let mut stmt = self
            .conn
            .prepare("SELECT id, name FROM names WHERE id > ?1")?;
        let rows = stmt.query_map([i64::from(after_id)], |r| {
            Ok((r.get::<_, i64>(0)? as u32, r.get(1)?))
        })?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    fn for_each_name(&self, f: &mut dyn FnMut(u32, &str)) -> Result<()> {
        let mut stmt = self.conn.prepare("SELECT id, name FROM names")?;
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            f(r.get::<_, i64>(0)? as u32, r.get_ref(1)?.as_str()?);
        }
        Ok(())
    }

    fn commit(&mut self, batch: &WriteBatch) -> Result<CommitOutcome> {
        let tx = self.conn.transaction()?;
        let mut outcome = CommitOutcome::default();
        {
            let mut ins_name =
                tx.prepare_cached("INSERT OR IGNORE INTO names(id, name) VALUES(?1, ?2)")?;
            for (id, name) in &batch.names {
                ins_name.execute(params![i64::from(*id), name])?;
            }
            let mut find = tx.prepare_cached("SELECT id FROM files WHERE path = ?1")?;
            let mut del_file = tx.prepare_cached("DELETE FROM files WHERE id = ?1")?;
            let mut del_defs = tx.prepare_cached("DELETE FROM defs WHERE file_id = ?1")?;
            let mut del_refs = tx.prepare_cached("DELETE FROM refs WHERE file_id = ?1")?;
            let mut del_imports = tx.prepare_cached("DELETE FROM imports WHERE file_id = ?1")?;
            let mut remove = |path: &str, outcome: &mut CommitOutcome| -> Result<()> {
                let old: Option<i64> = find.query_row([path], |r| r.get(0)).optional()?;
                if let Some(id) = old {
                    del_file.execute([id])?;
                    del_defs.execute([id])?;
                    del_refs.execute([id])?;
                    del_imports.execute([id])?;
                    outcome.removed.push(id as u32);
                }
                Ok(())
            };
            for path in &batch.removes {
                remove(path, &mut outcome)?;
            }
            let mut ins_file = tx.prepare_cached(
                "INSERT INTO files(path, mtime_ns, size, hash, tier, lang, module) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            )?;
            let mut ins_def = tx.prepare_cached(
                "INSERT INTO defs(file_id, name_id, kind, line, col, end_line, end_col) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            )?;
            let mut ins_refs =
                tx.prepare_cached("INSERT INTO refs(file_id, data) VALUES(?1, ?2)")?;
            let mut ins_import = tx.prepare_cached(
                "INSERT INTO imports(file_id, module, key, target, line) VALUES(?1, ?2, ?3, ?4, ?5)",
            )?;
            for w in &batch.upserts {
                remove(&w.path, &mut outcome)?;
                let Some(tier) = w.tier else { continue };
                ins_file.execute(params![
                    w.path,
                    w.mtime_ns,
                    w.size as i64,
                    hash_to_sql(w.hash),
                    tier.code(),
                    w.lang,
                    w.module
                ])?;
                let id = tx.last_insert_rowid();
                for (name_id, kind, span) in &w.defs {
                    ins_def.execute(params![
                        id,
                        i64::from(*name_id),
                        i64::from(kind.code()),
                        i64::from(span.line),
                        i64::from(span.col),
                        i64::from(span.end_line),
                        i64::from(span.end_col)
                    ])?;
                }
                if !w.refs.is_empty() {
                    ins_refs.execute(params![id, encode_refs(&w.refs)])?;
                }
                for (module, key, target, line) in &w.imports {
                    ins_import.execute(params![id, module, key, target, i64::from(*line)])?;
                }
                outcome.inserted.push((w.path.clone(), id as u32));
            }
            let mut touch = tx.prepare_cached("UPDATE files SET mtime_ns = ?2 WHERE path = ?1")?;
            for (path, mtime) in &batch.touches {
                touch.execute(params![path, mtime])?;
            }
        }
        outcome.generation = Self::bump_generation(&tx)?;
        tx.commit()?;
        Ok(outcome)
    }

    fn write_edges(&mut self, edges: &[Edge], replace_from: &[(EdgeKind, Site)]) -> Result<()> {
        let tx = self.conn.transaction()?;
        {
            // A fresh answer for a query replaces the previous one.
            let mut del_def = tx.prepare_cached(
                "DELETE FROM edges WHERE kind = ?1 AND def_path = ?2 AND def_line = ?3 AND def_col = ?4",
            )?;
            let mut del_site = tx.prepare_cached(
                "DELETE FROM edges WHERE kind = ?1 AND site_path = ?2 AND site_line = ?3 AND site_col = ?4",
            )?;
            for (kind, site) in replace_from {
                let args = params![
                    kind.code(),
                    site.path,
                    i64::from(site.span.line),
                    i64::from(site.span.col)
                ];
                match kind {
                    EdgeKind::Reference | EdgeKind::Implementation => del_def.execute(args)?,
                    EdgeKind::Definition | EdgeKind::TypeDefinition => del_site.execute(args)?,
                };
            }
            let mut ins = tx.prepare_cached(&format!(
                "INSERT OR REPLACE INTO edges(symbol, {EDGE_COLS}) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15)"
            ))?;
            for e in edges {
                ins.execute(params![
                    Edge::scip_symbol(&e.def.path, &e.name),
                    e.kind.code(),
                    e.name,
                    e.def.path,
                    i64::from(e.def.span.line),
                    i64::from(e.def.span.col),
                    i64::from(e.def.span.end_line),
                    i64::from(e.def.span.end_col),
                    hash_to_sql(e.def.hash),
                    e.site.path,
                    i64::from(e.site.span.line),
                    i64::from(e.site.span.col),
                    i64::from(e.site.span.end_line),
                    i64::from(e.site.span.end_col),
                    hash_to_sql(e.site.hash),
                ])?;
            }
        }
        Self::bump_generation(&tx)?;
        tx.commit()?;
        Ok(())
    }

    fn clear(&mut self) -> Result<()> {
        self.conn.execute_batch(
            "DELETE FROM files; DELETE FROM names; DELETE FROM defs; DELETE FROM refs; DELETE FROM imports; DELETE FROM edges;",
        )?;
        Ok(())
    }
}

impl SymbolReader for SqliteReader {
    fn generation(&self) -> Result<u64> {
        Ok(self
            .conn
            .prepare_cached("SELECT value FROM meta WHERE key='generation'")?
            .query_row([], |r| r.get::<_, i64>(0))? as u64)
    }

    fn defs_for_names(
        &self,
        name_ids: &[u32],
        kinds: &[SymbolKind],
        limit: usize,
    ) -> Result<Vec<DefRow>> {
        let mut stmt = self.conn.prepare_cached(
            "SELECT d.file_id, f.path, n.name, d.kind, d.line, d.col, d.end_line, d.end_col
             FROM defs d JOIN files f ON f.id = d.file_id JOIN names n ON n.id = d.name_id
             WHERE d.name_id = ?1",
        )?;
        let mut out = Vec::new();
        for &id in name_ids {
            let rows = stmt.query_map([i64::from(id)], |r| {
                Ok(DefRow {
                    file_id: r.get::<_, i64>(0)? as u32,
                    path: r.get(1)?,
                    name: r.get(2)?,
                    kind: SymbolKind::from_code(r.get(3)?),
                    span: Span {
                        line: r.get::<_, i64>(4)? as u32,
                        col: r.get::<_, i64>(5)? as u32,
                        end_line: r.get::<_, i64>(6)? as u32,
                        end_col: r.get::<_, i64>(7)? as u32,
                    },
                })
            })?;
            for row in rows {
                let row = row?;
                if kinds.is_empty() || kinds.contains(&row.kind) {
                    out.push(row);
                    if out.len() >= limit {
                        return Ok(out);
                    }
                }
            }
        }
        Ok(out)
    }

    fn defs_in_file(&self, path: &str) -> Result<Vec<DefRow>> {
        let mut stmt = self.conn.prepare_cached(
            "SELECT d.file_id, f.path, n.name, d.kind, d.line, d.col, d.end_line, d.end_col
             FROM files f JOIN defs d ON d.file_id = f.id JOIN names n ON n.id = d.name_id
             WHERE f.path = ?1 ORDER BY d.line, d.col",
        )?;
        let rows = stmt.query_map([path], |r| {
            Ok(DefRow {
                file_id: r.get::<_, i64>(0)? as u32,
                path: r.get(1)?,
                name: r.get(2)?,
                kind: SymbolKind::from_code(r.get(3)?),
                span: Span {
                    line: r.get::<_, i64>(4)? as u32,
                    col: r.get::<_, i64>(5)? as u32,
                    end_line: r.get::<_, i64>(6)? as u32,
                    end_col: r.get::<_, i64>(7)? as u32,
                },
            })
        })?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    fn refs_of_file(&self, file_id: u32) -> Result<Vec<RefEntry>> {
        let data: Option<Vec<u8>> = self
            .conn
            .prepare_cached("SELECT data FROM refs WHERE file_id = ?1")?
            .query_row([i64::from(file_id)], |r| r.get(0))
            .optional()?;
        Ok(data.map(|d| decode_refs(&d)).unwrap_or_default())
    }

    fn file(&self, path: &str) -> Result<Option<FileState>> {
        Ok(self
            .conn
            .prepare_cached(&format!("SELECT {FILE_COLS} FROM files WHERE path = ?1"))?
            .query_row([path], row_to_file)
            .optional()?)
    }

    fn file_by_id(&self, id: u32) -> Result<Option<FileState>> {
        Ok(self
            .conn
            .prepare_cached(&format!("SELECT {FILE_COLS} FROM files WHERE id = ?1"))?
            .query_row([i64::from(id)], row_to_file)
            .optional()?)
    }

    fn files_with_module(&self, module: &str) -> Result<Vec<String>> {
        let mut stmt = self
            .conn
            .prepare_cached("SELECT path FROM files WHERE module = ?1")?;
        let rows = stmt.query_map([module], |r| r.get(0))?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    fn imports_of(&self, path: &str) -> Result<Vec<ImportRow>> {
        let mut stmt = self.conn.prepare_cached(
            "SELECT i.file_id, f.path, i.module, i.key, i.target, i.line FROM files f
             JOIN imports i ON i.file_id = f.id WHERE f.path = ?1 ORDER BY i.line",
        )?;
        let rows = stmt.query_map([path], row_to_import)?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    fn importers(&self, keys: &[String], target: &str) -> Result<Vec<ImportRow>> {
        let mut out = Vec::new();
        let mut by_target = self.conn.prepare_cached(
            "SELECT i.file_id, f.path, i.module, i.key, i.target, i.line FROM imports i
             JOIN files f ON f.id = i.file_id WHERE i.target = ?1",
        )?;
        for row in by_target.query_map([target], row_to_import)? {
            out.push(row?);
        }
        let mut by_key = self.conn.prepare_cached(
            "SELECT i.file_id, f.path, i.module, i.key, i.target, i.line FROM imports i
             JOIN files f ON f.id = i.file_id
             WHERE i.target IS NULL AND (i.key = ?1 OR (i.key > ?1 || '.' AND i.key < ?1 || '/'))",
        )?;
        for key in keys {
            for row in by_key.query_map([key], row_to_import)? {
                out.push(row?);
            }
        }
        out.sort_by(|a, b| (&a.path, a.line).cmp(&(&b.path, b.line)));
        out.dedup_by(|a, b| a.path == b.path && a.line == b.line);
        Ok(out)
    }

    fn edges_for_def(&self, path: &str, line: u32, col: u32, kind: EdgeKind) -> Result<Vec<Edge>> {
        let mut stmt = self.conn.prepare_cached(&format!(
            "SELECT {EDGE_COLS} FROM edges WHERE def_path = ?1 AND def_line = ?2 AND def_col = ?3 AND kind = ?4
             ORDER BY site_path, site_line, site_col"
        ))?;
        let rows = stmt.query_map(
            params![path, i64::from(line), i64::from(col), kind.code()],
            row_to_edge,
        )?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    fn edges_at_site(&self, path: &str, line: u32, col: u32, kind: EdgeKind) -> Result<Vec<Edge>> {
        let mut stmt = self.conn.prepare_cached(&format!(
            "SELECT {EDGE_COLS} FROM edges WHERE site_path = ?1 AND site_line = ?2 AND kind = ?4
             AND site_col <= ?3 AND (site_end_line > ?2 OR site_end_col >= ?3)"
        ))?;
        let rows = stmt.query_map(
            params![path, i64::from(line), i64::from(col), kind.code()],
            row_to_edge,
        )?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    fn name_id(&self, name: &str) -> Result<Option<u32>> {
        Ok(self
            .conn
            .prepare_cached("SELECT id FROM names WHERE name = ?1")?
            .query_row([name], |r| r.get::<_, i64>(0))
            .optional()?
            .map(|i| i as u32))
    }

    fn names_like(&self, query: &str, prefix: bool, limit: usize) -> Result<Vec<(u32, String)>> {
        let mut out = Vec::new();
        if prefix {
            let escaped = query
                .replace('\\', "\\\\")
                .replace('%', "\\%")
                .replace('_', "\\_");
            let mut stmt = self.conn.prepare_cached(
                "SELECT id, name FROM names WHERE name LIKE ?1 ESCAPE '\\' ORDER BY length(name) LIMIT ?2",
            )?;
            let rows = stmt.query_map(params![format!("{escaped}%"), limit as i64], |r| {
                Ok((r.get::<_, i64>(0)? as u32, r.get(1)?))
            })?;
            for row in rows {
                out.push(row?);
            }
        } else {
            let mut stmt = self.conn.prepare_cached(
                "SELECT id, name FROM names WHERE name = ?1 COLLATE NOCASE LIMIT ?2",
            )?;
            let rows = stmt.query_map(params![query, limit as i64], |r| {
                Ok((r.get::<_, i64>(0)? as u32, r.get(1)?))
            })?;
            for row in rows {
                out.push(row?);
            }
        }
        Ok(out)
    }

    fn all_names(&self, f: &mut dyn FnMut(u32, &str)) -> Result<()> {
        let mut stmt = self.conn.prepare_cached("SELECT id, name FROM names")?;
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            let name: &str = r.get_ref(1)?.as_str()?;
            f(r.get::<_, i64>(0)? as u32, name);
        }
        Ok(())
    }

    fn stats(&self) -> Result<StoreStats> {
        let count = |sql: &str| -> Result<u64> {
            Ok(self.conn.query_row(sql, [], |r| r.get::<_, i64>(0))? as u64)
        };
        Ok(StoreStats {
            files: count("SELECT count(*) FROM files")?,
            defs: count("SELECT max(rowid) FROM defs").unwrap_or(0),
            edges: count("SELECT count(*) FROM edges")?,
        })
    }
}

fn row_to_import(r: &rusqlite::Row<'_>) -> rusqlite::Result<ImportRow> {
    Ok(ImportRow {
        file_id: r.get::<_, i64>(0)? as u32,
        path: r.get(1)?,
        module: r.get(2)?,
        key: r.get(3)?,
        target: r.get(4)?,
        line: r.get::<_, i64>(5)? as u32,
    })
}

type DumpFile = (i64, String, i64, i64, i64, Option<String>, Option<String>);

impl SqliteReader {
    /// Every file id.
    pub fn file_ids(&self) -> Result<Vec<u32>> {
        let mut stmt = self.conn.prepare_cached("SELECT id FROM files")?;
        let rows = stmt.query_map([], |r| r.get::<_, i64>(0).map(|i| i as u32))?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// Everything stored about the files, as sorted lines with ids left out (tests compare an
    /// incrementally updated index with a rebuilt one).
    #[doc(hidden)]
    pub fn dump(&self) -> Result<Vec<String>> {
        let mut out = Vec::new();
        let mut names: rustc_hash::FxHashMap<u32, String> = rustc_hash::FxHashMap::default();
        self.all_names(&mut |id, n| {
            names.insert(id, n.to_owned());
        })?;
        let mut stmt = self
            .conn
            .prepare("SELECT id, path, size, hash, tier, lang, module FROM files")?;
        let files: Vec<DumpFile> = stmt
            .query_map([], |r| {
                Ok((
                    r.get(0)?,
                    r.get(1)?,
                    r.get(2)?,
                    r.get(3)?,
                    r.get(4)?,
                    r.get(5)?,
                    r.get(6)?,
                ))
            })?
            .collect::<rusqlite::Result<_>>()?;
        for (id, path, size, hash, tier, lang, module) in files {
            out.push(format!(
                "file {path} {size} {hash:x} {tier} {lang:?} {module:?}"
            ));
            for d in self.defs_in_file(&path)? {
                out.push(format!(
                    "def {path} {} {} {:?}",
                    d.name,
                    d.kind.as_str(),
                    d.span
                ));
            }
            for r in self.refs_of_file(id as u32)? {
                let name = names.get(&r.name_id).map_or("?", String::as_str);
                out.push(format!(
                    "ref {path} {name} {} {}:{}",
                    r.kind.as_str(),
                    r.line,
                    r.col
                ));
            }
            for i in self.imports_of(&path)? {
                out.push(format!(
                    "import {path} {} {} {:?} {}",
                    i.module, i.key, i.target, i.line
                ));
            }
        }
        out.sort();
        Ok(out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn refs_blob_round_trips() {
        let refs = vec![
            RefEntry {
                name_id: 7,
                kind: SymbolKind::Call,
                line: 3,
                col: 4,
            },
            RefEntry {
                name_id: 300,
                kind: SymbolKind::Implementation,
                line: 3,
                col: 90,
            },
            RefEntry {
                name_id: 1,
                kind: SymbolKind::Call,
                line: 1000,
                col: 0,
            },
        ];
        assert_eq!(decode_refs(&encode_refs(&refs)), refs);
    }

    #[test]
    fn scip_symbols_escape_odd_names() {
        assert_eq!(
            Edge::scip_symbol("src/lib.rs", "parse"),
            "pilobolus . . . src/`lib.rs`/parse."
        );
        assert_eq!(
            Edge::scip_symbol("a b/x.py", "f`g"),
            "pilobolus . . . `a b`/`x.py`/`f``g`."
        );
    }

    #[test]
    fn commit_replaces_a_changed_file_with_a_new_id() {
        let dir = tempfile::tempdir().unwrap();
        let db = dir.path().join("index.db");
        let mut store = open_writer(&db).unwrap().unwrap();
        let span = Span {
            line: 0,
            col: 3,
            end_line: 0,
            end_col: 8,
        };
        let batch = |hash| WriteBatch {
            names: vec![(1, "parse".into())],
            upserts: vec![FileWrite {
                path: "src/a.rs".into(),
                hash,
                tier: Some(Tier::Full),
                defs: vec![(1, SymbolKind::Function, span)],
                ..FileWrite::default()
            }],
            ..WriteBatch::default()
        };
        let first = store.commit(&batch(1)).unwrap();
        let second = store.commit(&batch(2)).unwrap();
        assert_eq!(second.removed, vec![first.inserted[0].1]);
        assert_ne!(second.inserted[0].1, first.inserted[0].1);
        let reader = open_reader(&db, true).unwrap();
        let defs = reader.defs_for_names(&[1], &[], 10).unwrap();
        assert_eq!(defs.len(), 1);
        assert_eq!(defs[0].file_id, second.inserted[0].1);
        assert_eq!(reader.generation().unwrap(), 2);
        let mode =
            std::os::unix::fs::PermissionsExt::mode(&std::fs::metadata(&db).unwrap().permissions());
        assert_eq!(mode & 0o777, 0o600);
    }
}
