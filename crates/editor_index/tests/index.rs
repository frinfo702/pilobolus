//! The index end to end: scanning, queries, incremental updates, restarts, overlays, edges.

use editor_index::extract::Limits;
use editor_index::query::{DepDirection, GrepQuery, Overlay, OverlayFile};
use editor_index::{EdgeKind, Index, IndexOptions, MatchMode, Site, Source, Span, SymbolKind};
use std::path::{Path, PathBuf};
use std::sync::Arc;

struct Ws {
    _tmp: tempfile::TempDir,
    root: PathBuf,
    cache: PathBuf,
}

impl Ws {
    fn new() -> Self {
        let tmp = tempfile::tempdir().unwrap();
        let base = std::fs::canonicalize(tmp.path()).unwrap();
        let root = base.join("ws");
        let cache = base.join("cache");
        std::fs::create_dir_all(&root).unwrap();
        Self {
            _tmp: tmp,
            root,
            cache,
        }
    }

    fn write(&self, rel: &str, text: &str) -> PathBuf {
        let p = self.root.join(rel);
        std::fs::create_dir_all(p.parent().unwrap()).unwrap();
        std::fs::write(&p, text).unwrap();
        p
    }

    fn opts(&self) -> IndexOptions {
        let mut o = IndexOptions::new(self.root.clone(), self.cache.clone());
        o.threads = 2;
        o
    }

    fn open(&self) -> Index {
        let index = Index::open(self.opts()).unwrap();
        index.handle().sync();
        index
    }
}

fn sample(ws: &Ws) {
    ws.write(
        "src/lib.rs",
        "mod geo;\nuse crate::geo::Circle;\n\npub fn area_of(c: &Circle) -> f64 {\n    c.area()\n}\n",
    );
    ws.write(
        "src/geo.rs",
        "pub struct Circle { r: f64 }\n\nimpl Circle {\n    pub fn area(&self) -> f64 { 3.14 * self.r * self.r }\n}\n",
    );
    ws.write(
        "lua/pb/util.lua",
        "local M = {}\nfunction M.area_of(c) return c end\nreturn M\n",
    );
    ws.write(
        "lua/main.lua",
        "local util = require('pb.util')\nprint(util.area_of(1))\n",
    );
    ws.write("py/pkg/__init__.py", "");
    ws.write(
        "py/pkg/shapes.py",
        "class Square:\n    def area(self):\n        return 1\n",
    );
    ws.write(
        "py/app.py",
        "from pkg.shapes import Square\nprint(Square().area())\n",
    );
    ws.write(".gitignore", "target/\n");
    ws.write("target/gen.rs", "fn area_of() {}\n");
}

fn locs(hits: &[editor_index::Hit]) -> Vec<String> {
    hits.iter()
        .map(|h| format!("{}:{}:{}", h.path, h.span.line + 1, h.span.col + 1))
        .collect()
}

#[test]
fn symbols_definitions_references_grep_and_deps() {
    let ws = Ws::new();
    sample(&ws);
    let index = ws.open();
    let h = index.handle();
    let none = Overlay::default();

    let defs = h.definitions("area_of", &[], &none).unwrap();
    assert_eq!(locs(&defs), vec!["lua/pb/util.lua:2:12", "src/lib.rs:4:8"]);
    assert!(defs.iter().all(|d| d.source == Source::Tags));

    let methods = h
        .symbols("area", MatchMode::Exact, &[SymbolKind::Method], 10, &none)
        .unwrap();
    assert_eq!(
        locs(&methods),
        vec!["py/pkg/shapes.py:2:9", "src/geo.rs:4:12"]
    );

    let prefix = h.symbols("Ci", MatchMode::Prefix, &[], 10, &none).unwrap();
    assert_eq!(prefix[0].name.as_deref(), Some("Circle"));
    let fuzzy = h.symbols("sqr", MatchMode::Fuzzy, &[], 10, &none).unwrap();
    assert_eq!(fuzzy[0].name.as_deref(), Some("Square"));

    let refs = h.tag_references("area", 100, &none).unwrap();
    assert_eq!(locs(&refs), vec!["py/app.py:2:16", "src/lib.rs:5:7"]);

    let mut grep = h
        .grep(
            &GrepQuery {
                pattern: "self.r".into(),
                regex: false,
                case_insensitive: false,
                limit: 10,
            },
            &none,
        )
        .unwrap();
    h.fill_text(&mut grep, &none);
    assert_eq!(locs(&grep), vec!["src/geo.rs:4:40"]);
    assert!(grep[0].text.contains("3.14"));
    let re = h
        .grep(
            &GrepQuery {
                pattern: r"area\(\w*\)".into(),
                regex: true,
                case_insensitive: false,
                limit: 10,
            },
            &none,
        )
        .unwrap();
    assert_eq!(
        locs(&re),
        vec!["py/app.py:2:16", "py/pkg/shapes.py:2:9", "src/lib.rs:5:7"]
    );
    assert!(
        h.grep(
            &GrepQuery {
                pattern: "fn area_of()".into(),
                regex: false,
                case_insensitive: false,
                limit: 10
            },
            &none
        )
        .unwrap()
        .is_empty(),
        "ignored files stay out"
    );

    let deps = h.deps("src/lib.rs", DepDirection::Imports, &none).unwrap();
    assert_eq!(deps[0].to, vec!["src/geo.rs"]);
    assert_eq!(deps[1].to, vec!["src/geo.rs"]);
    let importers = h
        .deps("py/pkg/shapes.py", DepDirection::Importers, &none)
        .unwrap();
    assert_eq!(
        importers
            .iter()
            .map(|d| d.from.as_str())
            .collect::<Vec<_>>(),
        vec!["py/app.py"]
    );
    let lua = h
        .deps("lua/main.lua", DepDirection::Imports, &none)
        .unwrap();
    assert_eq!(lua[0].to, vec!["lua/pb/util.lua"]);

    let status = h.status();
    assert_eq!(status.files, 7, "hidden files stay out; empty files count");
    assert!(status.db_bytes > 0);
}

#[test]
fn changes_on_disk_apply_incrementally() {
    let ws = Ws::new();
    sample(&ws);
    let index = ws.open();
    let h = index.handle();
    let none = Overlay::default();
    let before = h.generation();

    let p = ws.write(
        "src/geo.rs",
        "pub struct Circle { r: f64 }\npub fn perimeter() {}\n",
    );
    let gone = ws.root.join("py/app.py");
    std::fs::remove_file(&gone).unwrap();
    let new = ws.write("src/extra/mod.rs", "pub fn perimeter_twice() {}\n");
    h.notify_paths(vec![p, gone, new.parent().unwrap().to_path_buf()]);
    h.sync();

    assert!(h.generation() > before);
    assert_eq!(
        locs(&h.definitions("perimeter", &[], &none).unwrap()),
        vec!["src/geo.rs:2:8"]
    );
    assert!(
        h.definitions("area", &[SymbolKind::Method], &none)
            .unwrap()
            .iter()
            .all(|d| d.path != "src/geo.rs")
    );
    assert_eq!(
        locs(&h.definitions("perimeter_twice", &[], &none).unwrap()),
        vec!["src/extra/mod.rs:1:8"]
    );
    assert!(
        h.tag_references("area", 10, &none)
            .unwrap()
            .iter()
            .all(|r| r.path != "py/app.py")
    );
    let grep = |pat: &str| {
        h.grep(
            &GrepQuery {
                pattern: pat.into(),
                regex: false,
                case_insensitive: false,
                limit: 10,
            },
            &none,
        )
        .unwrap()
    };
    assert!(grep("Square().area").is_empty());
    assert_eq!(locs(&grep("perimeter_twice")), vec!["src/extra/mod.rs:1:8"]);

    // A .gitignore change rescans: newly ignored files leave the index.
    let gi = ws.write(".gitignore", "target/\nlua/\n");
    h.notify_paths(vec![gi]);
    h.sync();
    assert!(
        h.definitions("area_of", &[], &none)
            .unwrap()
            .iter()
            .all(|d| !d.path.starts_with("lua/"))
    );
}

#[test]
fn a_restart_reuses_the_index_and_reindexes_only_what_changed() {
    let ws = Ws::new();
    sample(&ws);
    let gen1 = {
        let index = ws.open();
        index.handle().generation()
    };
    // Nothing changed: the startup pass commits nothing.
    {
        let index = ws.open();
        assert_eq!(index.handle().generation(), gen1);
    }
    // Changed while the editor was closed.
    ws.write("src/lib.rs", "pub fn renamed() {}\n");
    let index = ws.open();
    let h = index.handle();
    assert!(h.generation() > gen1);
    let none = Overlay::default();
    assert_eq!(
        locs(&h.definitions("renamed", &[], &none).unwrap()),
        vec!["src/lib.rs:1:8"]
    );
    assert_eq!(
        locs(&h.definitions("area_of", &[], &none).unwrap()),
        vec!["lua/pb/util.lua:2:12"]
    );
    assert!(
        h.dump()
            .unwrap()
            .iter()
            .all(|l| !l.starts_with("trigram files differ"))
    );
}

#[test]
fn queries_answer_from_the_previous_run_before_the_scan_finishes() {
    let ws = Ws::new();
    sample(&ws);
    drop(ws.open());
    // A read-only handle (as `pb query` uses without a server) sees the stored index.
    let ro = editor_index::IndexHandle::open_read_only(ws.root.clone(), &index_dir(&ws)).unwrap();
    let none = Overlay::default();
    assert_eq!(ro.definitions("Circle", &[], &none).unwrap().len(), 1);
    assert_eq!(
        ro.symbols("are", MatchMode::Prefix, &[], 10, &none)
            .unwrap()
            .len(),
        4
    );
    assert_eq!(
        ro.symbols("crcl", MatchMode::Fuzzy, &[], 10, &none)
            .unwrap()[0]
            .name
            .as_deref(),
        Some("Circle")
    );
    assert_eq!(
        locs(
            &ro.grep(
                &GrepQuery {
                    pattern: "SQUARE".into(),
                    regex: false,
                    case_insensitive: true,
                    limit: 5
                },
                &none
            )
            .unwrap()
        ),
        vec!["py/app.py:1:24", "py/app.py:2:7", "py/pkg/shapes.py:1:7"]
    );
}

fn index_dir(ws: &Ws) -> PathBuf {
    ws.cache.clone()
}

#[test]
fn unsaved_buffers_overlay_the_disk() {
    let ws = Ws::new();
    sample(&ws);
    let index = ws.open();
    let h = index.handle();
    let mut overlay = Overlay::default();
    overlay.insert(
        "src/geo.rs".into(),
        Arc::new(OverlayFile::new(
            b"pub struct Circle;\npub fn unsaved_fn() { area_of(); }\n".to_vec(),
        )),
    );
    assert_eq!(
        locs(&h.definitions("unsaved_fn", &[], &overlay).unwrap()),
        vec!["src/geo.rs:2:8"]
    );
    assert!(
        h.definitions("area", &[SymbolKind::Method], &overlay)
            .unwrap()
            .iter()
            .all(|d| d.path != "src/geo.rs")
    );
    assert_eq!(
        locs(&h.definitions("Circle", &[], &overlay).unwrap()),
        vec!["src/geo.rs:1:12"]
    );
    let refs = h.tag_references("area_of", 10, &overlay).unwrap();
    assert!(locs(&refs).contains(&"src/geo.rs:2:23".to_string()));
    let mut g = h
        .grep(
            &GrepQuery {
                pattern: "unsaved_fn".into(),
                regex: false,
                case_insensitive: false,
                limit: 5,
            },
            &overlay,
        )
        .unwrap();
    h.fill_text(&mut g, &overlay);
    assert_eq!(g[0].text, "pub fn unsaved_fn() { area_of(); }");
    assert!(
        h.grep(
            &GrepQuery {
                pattern: "3.14".into(),
                regex: false,
                case_insensitive: false,
                limit: 5
            },
            &overlay
        )
        .unwrap()
        .is_empty()
    );
}

#[test]
fn edges_go_stale_when_either_end_changes() {
    let ws = Ws::new();
    sample(&ws);
    let index = ws.open();
    let h = index.handle();
    let none = Overlay::default();
    let hash = |rel: &str| h.hash_of(rel, &none).unwrap();
    let def = Site {
        path: "src/geo.rs".into(),
        span: Span {
            line: 3,
            col: 11,
            end_line: 3,
            end_col: 15,
        },
        hash: hash("src/geo.rs"),
    };
    let site = Site {
        path: "src/lib.rs".into(),
        span: Span {
            line: 4,
            col: 6,
            end_line: 4,
            end_col: 10,
        },
        hash: hash("src/lib.rs"),
    };
    let edge = editor_index::Edge {
        kind: EdgeKind::Reference,
        name: "area".into(),
        def: def.clone(),
        site: site.clone(),
    };
    h.record_edges(vec![edge], vec![(EdgeKind::Reference, def.clone())]);
    h.sync();
    let refs = h
        .edges_from_def("src/geo.rs", 3, 11, EdgeKind::Reference, &none)
        .unwrap();
    assert_eq!(locs(&refs), vec!["src/lib.rs:5:7"]);
    assert_eq!((refs[0].source, refs[0].stale), (Source::Edge, false));
    let mut ov = Overlay::default();
    ov.insert(
        "src/lib.rs".into(),
        Arc::new(OverlayFile::new(b"changed".to_vec())),
    );
    assert!(
        h.edges_from_def("src/geo.rs", 3, 11, EdgeKind::Reference, &ov)
            .unwrap()[0]
            .stale
    );
    let p = ws.write("src/geo.rs", "pub struct Circle;\n");
    h.notify_paths(vec![p]);
    h.sync();
    assert!(
        h.edges_from_def("src/geo.rs", 3, 11, EdgeKind::Reference, &none)
            .unwrap()[0]
            .stale
    );
}

#[test]
fn size_tiers_and_permissions() {
    let ws = Ws::new();
    ws.write("small.rs", "fn tiny() {}\n");
    ws.write(
        "big.rs",
        &format!("fn huge() {{}}\n// {}\n", "x".repeat(200)),
    );
    ws.write(
        "bigger.rs",
        &format!("fn skipped() {{}}\n// {}\n", "y".repeat(2000)),
    );
    let mut opts = ws.opts();
    opts.limits = Limits {
        max_full_bytes: 100,
        max_trigram_bytes: 1000,
    };
    let index = Index::open(opts).unwrap();
    let h = index.handle();
    h.sync();
    let none = Overlay::default();
    assert_eq!(h.definitions("tiny", &[], &none).unwrap().len(), 1);
    assert!(h.definitions("huge", &[], &none).unwrap().is_empty());
    let g = |p: &str| {
        h.grep(
            &GrepQuery {
                pattern: p.into(),
                regex: false,
                case_insensitive: false,
                limit: 5,
            },
            &none,
        )
        .unwrap()
    };
    assert_eq!(g("fn huge").len(), 1);
    assert!(g("fn skipped").is_empty());
    use std::os::unix::fs::PermissionsExt;
    let mode = |p: &Path| std::fs::metadata(p).unwrap().permissions().mode() & 0o777;
    assert_eq!(mode(&ws.cache), 0o700);
    assert_eq!(mode(&ws.cache.join("trigram")), 0o700);
    for entry in std::fs::read_dir(&ws.cache).unwrap().flatten() {
        if entry.file_type().unwrap().is_file() {
            assert_eq!(mode(&entry.path()) & 0o077, 0, "{:?}", entry.path());
        }
    }
    // Nothing was written inside the workspace.
    let mut names: Vec<_> = std::fs::read_dir(&ws.root)
        .unwrap()
        .flatten()
        .map(|e| e.file_name())
        .collect();
    names.sort();
    assert_eq!(names, vec!["big.rs", "bigger.rs", "small.rs"]);
}

#[test]
fn a_restart_with_other_limits_reindexes_the_files_whose_tier_changed() {
    let ws = Ws::new();
    ws.write(
        "big.rs",
        &format!("fn huge() {{}}\n// {}\n", "x".repeat(200)),
    );
    let mut opts = ws.opts();
    opts.limits = Limits {
        max_full_bytes: 100,
        max_trigram_bytes: 1000,
    };
    let none = Overlay::default();
    {
        let index = Index::open(opts).unwrap();
        index.handle().sync();
        assert!(
            index
                .handle()
                .definitions("huge", &[], &none)
                .unwrap()
                .is_empty()
        );
    }
    let index = ws.open();
    assert_eq!(
        index
            .handle()
            .definitions("huge", &[], &none)
            .unwrap()
            .len(),
        1
    );
}

#[test]
fn a_second_open_of_the_same_index_is_refused() {
    let ws = Ws::new();
    sample(&ws);
    let _first = ws.open();
    assert!(Index::open(ws.opts()).is_err());
}

#[test]
fn a_schema_mismatch_or_damage_rebuilds() {
    let ws = Ws::new();
    sample(&ws);
    drop(ws.open());
    {
        let conn = rusqlite::Connection::open(ws.cache.join("index.db")).unwrap();
        conn.execute("UPDATE meta SET value = 999 WHERE key='schema_version'", [])
            .unwrap();
    }
    let index = ws.open();
    assert_eq!(
        index
            .handle()
            .definitions("Circle", &[], &Overlay::default())
            .unwrap()
            .len(),
        1
    );
    drop(index);
    // Damage a trigram segment.
    let seg_dir = ws.cache.join("trigram");
    for e in std::fs::read_dir(&seg_dir).unwrap().flatten() {
        let name = e.file_name().to_string_lossy().into_owned();
        if name.starts_with("seg-") {
            let mut bytes = std::fs::read(e.path()).unwrap();
            bytes[0] ^= 0xFF;
            std::fs::write(e.path(), bytes).unwrap();
        }
    }
    let index = ws.open();
    let h = index.handle();
    let g = h
        .grep(
            &GrepQuery {
                pattern: "self.r".into(),
                regex: false,
                case_insensitive: false,
                limit: 5,
            },
            &Overlay::default(),
        )
        .unwrap();
    assert_eq!(g.len(), 1);
    drop(index);
    // Damage pages in the middle of the database: only the full check, which runs after the
    // index has opened, finds them.
    let db = ws.cache.join("index.db");
    {
        // Move everything from the write-ahead log into the file first.
        let conn = rusqlite::Connection::open(&db).unwrap();
        conn.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |_| Ok(()))
            .unwrap();
    }
    let mut bytes = std::fs::read(&db).unwrap();
    let page = 4096;
    let pages = bytes.len() / page;
    assert!(pages > 4, "{pages} pages");
    // Page 1 is the schema and page 2 the `meta` table the open reads; the rest is data.
    for p in 2..pages {
        bytes[p * page..p * page + 8].fill(0xFF);
    }
    std::fs::write(&db, bytes).unwrap();
    let index = ws.open();
    let h = index.handle();
    assert_eq!(
        h.definitions("Circle", &[], &Overlay::default())
            .unwrap()
            .len(),
        1
    );
    assert_eq!(
        h.grep(
            &GrepQuery {
                pattern: "self.r".into(),
                regex: false,
                case_insensitive: false,
                limit: 5
            },
            &Overlay::default()
        )
        .unwrap()
        .len(),
        1
    );
}

#[test]
fn limited_results_are_the_first_by_path_whatever_the_file_ids() {
    let ws = Ws::new();
    // `b.rs` is indexed first, so it has the lower file id.
    ws.write(
        "b.rs",
        "fn shared_name() {}\nfn caller() { shared_name(); }\n",
    );
    let index = ws.open();
    let h = index.handle();
    let a = ws.write("a.rs", "fn other() { shared_name(); }\n");
    h.notify_paths(vec![a]);
    h.sync();
    let none = Overlay::default();
    let q = GrepQuery {
        pattern: "shared_name()".into(),
        regex: false,
        case_insensitive: false,
        limit: 1,
    };
    assert_eq!(locs(&h.grep(&q, &none).unwrap()), vec!["a.rs:1:14"]);
    assert_eq!(
        locs(&h.tag_references("shared_name", 1, &none).unwrap()),
        vec!["a.rs:1:14"]
    );
}

#[test]
fn grep_text_cut_inside_a_character_drops_its_remains() {
    let ws = Ws::new();
    // The 512-byte cut falls inside the second byte of `é`.
    ws.write("cut.txt", &format!("needle{}é tail\n", "x".repeat(505)));
    let index = ws.open();
    let h = index.handle();
    let q = GrepQuery {
        pattern: "needle".into(),
        regex: false,
        case_insensitive: false,
        limit: 10,
    };
    let hits = h.grep(&q, &Overlay::default()).unwrap();
    assert_eq!(hits.len(), 1);
    assert_eq!(hits[0].text, format!("needle{}", "x".repeat(505)));
}

#[test]
fn sync_waits_for_work_queued_behind_file_events() {
    let ws = Ws::new();
    for i in 0..300 {
        ws.write(&format!("src/f{i}.rs"), &format!("pub fn f{i}() {{}}\n"));
    }
    let index = ws.open();
    let h = index.handle();
    let none = Overlay::default();
    let site = |rel: &str, line| Site {
        path: rel.into(),
        span: Span {
            line,
            col: 7,
            end_line: line,
            end_col: 9,
        },
        hash: h.hash_of(rel, &none).unwrap(),
    };
    let def = site("src/f0.rs", 0);
    let edge = editor_index::Edge {
        kind: EdgeKind::Reference,
        name: "f0".into(),
        def: def.clone(),
        site: site("src/f1.rs", 0),
    };
    // The rescan keeps the writer busy while the rest queues up behind it: a file event,
    // then edges, then the barrier.
    h.rescan();
    h.notify_paths(vec![ws.root.join("src/f2.rs")]);
    h.record_edges(vec![edge], vec![(EdgeKind::Reference, def)]);
    h.sync();
    assert_eq!(
        locs(
            &h.edges_from_def("src/f0.rs", 0, 7, EdgeKind::Reference, &none)
                .unwrap()
        ),
        vec!["src/f1.rs:1:8"]
    );
}
