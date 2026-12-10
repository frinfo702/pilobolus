//! Writes what the index extracts from files, for the Zig port (`zig/index/`) to check itself
//! against. `UPDATE_FIXTURES=1 cargo test -p editor_index --test zig_fixtures` rewrites them;
//! otherwise this test fails when they are out of date.

use editor_index::extract::{Limits, dotted_path, extract_file, import_key, module_stem};
use editor_index::lang::{LanguageRegistry, Tag};
use editor_index::store::Tier;
use serde_json::{Value, json};
use std::fmt::Write as _;
use std::fs;
use std::path::Path;

fn check_or_write(name: &str, cases: impl IntoIterator<Item = Value>) {
    let mut out = String::new();
    for case in cases {
        writeln!(out, "{case}").unwrap();
    }
    let path = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../zig/testdata")
        .join(name);
    if std::env::var_os("UPDATE_FIXTURES").is_some_and(|v| v == "1") {
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, &out).unwrap();
        return;
    }
    assert!(
        fs::read_to_string(&path).is_ok_and(|current| current == out),
        "{} is out of date; run `UPDATE_FIXTURES=1 cargo test -p editor_index --test zig_fixtures`",
        path.display()
    );
}

/// Xorshift, as the other fixture generators use.
struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 >> 12;
        self.0 ^= self.0 << 25;
        self.0 ^= self.0 >> 27;
        self.0.wrapping_mul(0x2545_f491_4f6c_dd1d)
    }

    fn below(&mut self, n: usize) -> usize {
        (self.next() % n as u64) as usize
    }
}

fn tags_json(tags: &[Tag]) -> Value {
    tags.iter()
        .map(|t| {
            json!([
                t.name,
                t.kind.as_str(),
                [t.span.line, t.span.col, t.span.end_line, t.span.end_col]
            ])
        })
        .collect()
}

fn case(registry: &LanguageRegistry, limits: Limits, rel: &str, bytes: &[u8]) -> Value {
    let d = extract_file(registry, limits, rel, bytes);
    let tri_bytes: Vec<u8> = d.trigrams.iter().flat_map(|t| t.to_le_bytes()).collect();
    json!({
        "rel": rel,
        "text": String::from_utf8_lossy(bytes),
        "limits": [limits.max_full_bytes, limits.max_trigram_bytes],
        "hash": d.hash.to_string(),
        "size": d.size,
        "tier": d.tier.map(|t| match t { Tier::Full => "full", Tier::TrigramOnly => "trigram_only" }),
        "lang": d.lang,
        "module": d.module,
        "defs": tags_json(&d.tags.defs),
        "refs": tags_json(&d.tags.refs),
        "imports": d.tags.imports.iter().map(|i| json!([i.module, i.line, i.relative])).collect::<Vec<_>>(),
        "keys": d.imports.iter().map(|(m, k, stem, line)| json!([m, k, stem, line])).collect::<Vec<_>>(),
        "trigram_count": d.trigrams.len(),
        "trigram_hash": editor_index::extract::content_hash(&tri_bytes).to_string(),
        "trigrams": if d.trigrams.len() <= 64 { json!(d.trigrams) } else { Value::Null },
        "dotted": dotted_path(rel),
        "stem": module_stem(rel),
    })
}

const LUA: &[&str] = &[
    "local M = require('pb.util')\nfunction M.setup(opts) return check(opts) end\nreturn M\n",
    "local a = require \"x/y\"\nlocal function helper(n)\n  return n + 1\nend\nfunction global_fn() helper(2) end\nlocal t = { f = function() end }\nt.f()\nM:method(1)\n",
    "function obj:meth(x) self:other(x) end\nlocal ok, mod = pcall(require, 'opt')\nrequire('pb')\n",
    "outer(inner(x)):after(y.z(w))\nfunction a() local function b() c() end function d.e() end end\nlocal f = function() g() end\n",
];

const PYTHON: &[&str] = &[
    "import os.path\nfrom .sub import thing\nclass Box:\n    def area(self):\n        return calc(self)\n",
    "from .. import up\nfrom ...deep.mod import x as y\nimport a, b.c\n\ndef top(a, b=1):\n    return a.method(b)\n\n@decorator\nclass K(Base):\n    X = 1\n    async def run(self):\n        await go()\n",
    "def f():\n    def inner():\n        pass\n    return inner()\nlambda_ = lambda: g()\n",
    "x.a().b().c()\nouter(inner(y)).after()\n",
];

/// Pieces of Rust, put together at random (broken syntax included, for error recovery).
const RUST_PIECES: &[&str] = &[
    "fn a() {}\n",
    "pub fn b(x: i32) -> i32 { a(); x }\n",
    "struct S { f: u8 }\n",
    "enum E { One, Two(u8) }\n",
    "trait T { fn req(&self); fn prov(&self) {} }\n",
    "impl T for S { fn req(&self) { self.prov() } }\n",
    "impl S { pub fn new() -> Self { S { f: 0 } } }\n",
    "const LIMIT: usize = 3;\n",
    "static NAME: &str = \"n\";\n",
    "mod util;\n",
    "mod inline { fn hidden() {} }\n",
    "use crate::geo::shape::{Circle, Square};\n",
    "use super::super::x::*;\n",
    "use std::io::Write as _;\n",
    "macro_rules! m { () => {} }\n",
    "m!();\n",
    "type Alias = Vec<u8>;\n",
    "fn broken( {\n",
    "let x = S::new().f;\n",
    "union U { a: u32 }\n",
    "fn generic<T: T>(t: T) { t.req(); helper::<T>(); }\n",
    "/* 日本語 コメント */ fn ユニ() {}\n",
    "fn chain() { a.b().c().d(); outer(inner(x)).after(); }\n",
];

const REPO_FILES: &[&str] = &[
    "crates/editor_index/src/extract.rs",
    "crates/editor_index/src/lang.rs",
    "crates/editor_index/src/paths.rs",
    "crates/editor_core/src/selection.rs",
    "crates/editor_protocol/src/codec.rs",
    "zig/tools/gen_regex_tables.py",
    "zig/tools/pty_smoke.py",
];

#[test]
fn extract_fixtures() {
    let registry = LanguageRegistry::builtin();
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let mut cases = Vec::new();
    let full = Limits::default();
    for rel in REPO_FILES {
        let bytes = fs::read(root.join(rel)).unwrap();
        cases.push(case(&registry, full, rel, &bytes));
    }
    for (i, src) in LUA.iter().enumerate() {
        cases.push(case(
            &registry,
            full,
            &format!("lua/pb/m{i}.lua"),
            src.as_bytes(),
        ));
    }
    cases.push(case(&registry, full, "lua/pb/init.lua", LUA[0].as_bytes()));
    for (i, src) in PYTHON.iter().enumerate() {
        cases.push(case(
            &registry,
            full,
            &format!("pkg/sub/m{i}.py"),
            src.as_bytes(),
        ));
    }
    cases.push(case(
        &registry,
        full,
        "pkg/__init__.pyi",
        PYTHON[1].as_bytes(),
    ));
    cases.push(case(&registry, full, "TOP.PY", PYTHON[0].as_bytes()));

    let mut rng = Rng(0x69_6e64_6578);
    for i in 0..60 {
        let mut src = String::new();
        for _ in 0..1 + rng.below(12) {
            src.push_str(RUST_PIECES[rng.below(RUST_PIECES.len())]);
        }
        let rel = match i % 4 {
            0 => "src/lib.rs".to_owned(),
            1 => "src/geo/mod.rs".to_owned(),
            2 => format!("src/geo/f{i}.rs"),
            _ => "crates/c/src/main.rs".to_owned(),
        };
        cases.push(case(&registry, full, &rel, src.as_bytes()));
    }

    // Tiers, binary content, files without a language, short texts.
    let small = Limits {
        max_full_bytes: 8,
        max_trigram_bytes: 16,
    };
    cases.push(case(&registry, small, "a.rs", b"fn f(){}"));
    cases.push(case(&registry, small, "a.rs", b"fn g(){} fn h(){}"));
    cases.push(case(&registry, small, "a.rs", b"fn gg(){}  "));
    cases.push(case(&registry, full, "a.bin", b"ab\0cd"));
    cases.push(case(
        &registry,
        full,
        "notes.txt",
        b"Hello\nWORLD\r\nab\nabc",
    ));
    cases.push(case(&registry, full, "x", b""));
    cases.push(case(&registry, full, "x", b"\nab"));
    cases.push(case(&registry, full, "dir.d/noext", "Ünï €x\n".as_bytes()));
    check_or_write("index/extract.jsonl", cases);
}

#[test]
fn import_key_fixtures() {
    let modules = [
        "crate::geo::shape::{Circle, Square}",
        "super::super::util::*",
        "std::io::Write as _",
        "::std::fmt",
        "self::a::b",
        "  crate::x  ",
        "a::{b::{c, d}}",
        "..pkg.mod",
        ".",
        "pb/util",
        "pb.util",
        "",
    ];
    let mut cases = Vec::new();
    for lang in ["rust", "python", "lua"] {
        for m in modules {
            cases.push(json!({ "lang": lang, "module": m, "key": import_key(lang, m) }));
        }
    }
    check_or_write("index/import_keys.jsonl", cases);
}

/// Pieces of gitignore lines, put together at random: globs of every kind, escapes,
/// negations, anchors, directory markers, comments and broken syntax.
const GLOB_PIECES: &[&str] = &[
    "a",
    "b",
    "ab",
    ".rs",
    ".log",
    "dir",
    "x",
    "日本",
    "*",
    "?",
    "**",
    "/",
    "[ab]",
    "[!a]",
    "[^b]",
    "[a-c]",
    "[]a]",
    "[-x]",
    "[x-]",
    "[[:digit:]]",
    "[[:bogus:]]",
    "[/]",
    "[",
    "{a,b}",
    "{,x}",
    "{a,{b,c}}",
    "}",
    ",",
    "\\*",
    "\\",
    "\\ ",
    " ",
    ".",
    "..",
    "#",
];

const PATH_PIECES: &[&str] = &[
    "a", "b", "ab", "ab.rs", "x.log", "dir", ".hidden", "日本", "a b", "[x]", "{a,b}", "*", "x",
    "1", "-", "a\\b", "#c",
];

fn random_line(rng: &mut Rng) -> String {
    let mut line = String::new();
    match rng.below(8) {
        0 => line.push('!'),
        1 => line.push('/'),
        2 => line.push_str("\\!"),
        3 => line.push_str("**/"),
        _ => {}
    }
    for _ in 0..1 + rng.below(4) {
        line.push_str(GLOB_PIECES[rng.below(GLOB_PIECES.len())]);
    }
    match rng.below(6) {
        0 => line.push('/'),
        1 => line.push_str("/**"),
        2 => line.push_str("  "),
        _ => {}
    }
    line
}

fn random_rel(rng: &mut Rng) -> String {
    let n = 1 + rng.below(4);
    (0..n)
        .map(|_| PATH_PIECES[rng.below(PATH_PIECES.len())])
        .collect::<Vec<_>>()
        .join("/")
}

fn match_name<T>(m: ignore::Match<T>) -> &'static str {
    match m {
        ignore::Match::None => "none",
        ignore::Match::Ignore(_) => "ignore",
        ignore::Match::Whitelist(_) => "whitelist",
    }
}

/// Gitignore files and `index.exclude` overrides, each line built at random, matched
/// against random paths under the root (and the root itself).
#[test]
fn gitignore_fixtures() {
    use ignore::gitignore::GitignoreBuilder;
    use ignore::overrides::OverrideBuilder;
    let mut rng = Rng(0x67_6974_6967);
    let root = Path::new("/r");
    let mut cases = Vec::new();
    for _ in 0..300 {
        let lines: Vec<String> = (0..1 + rng.below(5))
            .map(|_| random_line(&mut rng))
            .collect();
        let mut queries: Vec<(String, bool)> = (0..12)
            .map(|_| (random_rel(&mut rng), rng.below(2) == 0))
            .collect();
        queries.push((String::new(), true));

        let mut gb = GitignoreBuilder::new(root);
        for l in &lines {
            let _ = gb.add_line(None, l);
        }
        let gi = gb.build().unwrap();
        let mut ob = OverrideBuilder::new(root);
        let overrides_ok = lines.iter().all(|l| ob.add(l).is_ok());
        let ov = overrides_ok.then(|| ob.build().unwrap());

        let results: Vec<Value> = queries
            .iter()
            .map(|(rel, is_dir)| {
                let path = if rel.is_empty() {
                    root.to_path_buf()
                } else {
                    root.join(rel)
                };
                json!({
                    "rel": rel,
                    "is_dir": is_dir,
                    "matched": match_name(gi.matched(&path, *is_dir)),
                    "any_parents": match_name(gi.matched_path_or_any_parents(&path, *is_dir)),
                    "override": ov.as_ref().map(|o| match_name(o.matched(&path, *is_dir))),
                })
            })
            .collect();
        cases.push(json!({ "lines": lines, "queries": results }));
    }
    check_or_write("index/gitignore.jsonl", cases);
}

const TREE_FILES: &[&str] = &[
    "a.rs",
    "b.txt",
    "c.log",
    "d.md",
    ".hidden.rs",
    "keep.log",
    "x",
    "日本.rs",
];
const TREE_DIRS: &[&str] = &["src", "target", "sub", "vendor", ".hidden", "docs", "deep"];
const TREE_RULES: &[&str] = &[
    "*.log",
    "!keep.log",
    "target/",
    "/docs",
    "sub/*.txt",
    "vendor",
    "!.hidden",
    "**/deep/**",
    "*.md",
    "!*.md",
    "src/",
    "!src/a.rs",
    "a.*",
    "日本*",
    "/x",
    "d*/",
    "# c",
    "!/target",
];

/// Random workspaces: nested directories, `.gitignore` and `.ignore` files, a repository's
/// `info/exclude`, hidden entries and symlinks. Records the files `walk` finds and what
/// `IgnoreRules` says of every path, for given `index.exclude` patterns.
#[test]
fn walk_fixtures() {
    use editor_index::scan::{IgnoreRules, walk};
    let mut rng = Rng(0x7761_6c6b);
    let mut cases = Vec::new();
    for _ in 0..40 {
        let dir = tempfile::tempdir().unwrap();
        let root = fs::canonicalize(dir.path()).unwrap();
        // Entries as (kind, rel, content): kinds are dir, file, link (to a file or dir).
        let mut entries: Vec<(String, String, String)> = Vec::new();
        let mut dirs = vec![String::new()];
        for _ in 0..2 + rng.below(4) {
            let parent = dirs[rng.below(dirs.len())].clone();
            let name = TREE_DIRS[rng.below(TREE_DIRS.len())];
            let rel = if parent.is_empty() {
                name.to_owned()
            } else {
                format!("{parent}/{name}")
            };
            if !dirs.contains(&rel) {
                entries.push(("dir".into(), rel.clone(), String::new()));
                dirs.push(rel);
            }
        }
        for _ in 0..4 + rng.below(10) {
            let parent = &dirs[rng.below(dirs.len())];
            let name = TREE_FILES[rng.below(TREE_FILES.len())];
            let rel = if parent.is_empty() {
                name.to_owned()
            } else {
                format!("{parent}/{name}")
            };
            entries.push(("file".into(), rel, "x".into()));
        }
        for _ in 0..rng.below(4) {
            let parent = &dirs[rng.below(dirs.len())];
            let name = [".gitignore", ".ignore"][rng.below(2)];
            let rel = if parent.is_empty() {
                name.to_owned()
            } else {
                format!("{parent}/{name}")
            };
            let content: Vec<&str> = (0..1 + rng.below(4))
                .map(|_| TREE_RULES[rng.below(TREE_RULES.len())])
                .collect();
            entries.push(("file".into(), rel, content.join("\n") + "\n"));
        }
        if rng.below(3) == 0 {
            let parent = &dirs[rng.below(dirs.len())];
            let git = if parent.is_empty() {
                ".git".to_owned()
            } else {
                format!("{parent}/.git")
            };
            entries.push(("dir".into(), git.clone(), String::new()));
            entries.push(("dir".into(), format!("{git}/info"), String::new()));
            let rule = TREE_RULES[rng.below(TREE_RULES.len())];
            entries.push((
                "file".into(),
                format!("{git}/info/exclude"),
                format!("{rule}\n"),
            ));
        }
        if rng.below(3) == 0 {
            let target = entries[rng.below(entries.len())].1.clone();
            let parent = &dirs[rng.below(dirs.len())];
            let rel = if parent.is_empty() {
                "link".to_owned()
            } else {
                format!("{parent}/link")
            };
            entries.push(("link".into(), rel, target));
        }
        for (kind, rel, content) in &entries {
            let path = root.join(rel);
            match kind.as_str() {
                "dir" => fs::create_dir_all(&path).unwrap(),
                "file" => {
                    fs::create_dir_all(path.parent().unwrap()).unwrap();
                    fs::write(&path, content).unwrap();
                }
                _ => {
                    let _ = std::os::unix::fs::symlink(root.join(content), &path);
                }
            }
        }
        let exclude: Vec<String> = match rng.below(3) {
            0 => vec![],
            1 => vec!["vendor/".into()],
            _ => vec!["*.txt".into(), "deep".into()],
        };
        let found: Vec<String> = walk(&root, &exclude, 2)
            .unwrap()
            .into_iter()
            .map(|f| f.rel)
            .collect();
        let mut rules = IgnoreRules::new(&root, &exclude).unwrap();
        let mut probes: Vec<(String, bool)> = entries
            .iter()
            .map(|(kind, rel, _)| (rel.clone(), kind == "dir"))
            .collect();
        probes.sort();
        probes.dedup();
        let ignored: Vec<Value> = probes
            .iter()
            .map(|(rel, is_dir)| json!([rel, is_dir, rules.is_ignored(&root.join(rel), *is_dir)]))
            .collect();
        cases.push(json!({
            "entries": entries.iter().map(|(k, r, c)| json!([k, r, c])).collect::<Vec<_>>(),
            "exclude": exclude,
            "found": found,
            "ignored": ignored,
        }));
    }
    check_or_write("index/walk.jsonl", cases);
}

fn span_json(s: &editor_index::Span) -> Value {
    json!([s.line, s.col, s.end_line, s.end_col])
}

fn file_json(f: &editor_index::store::FileState) -> Value {
    let tier = match f.tier {
        Tier::Full => "full",
        Tier::TrigramOnly => "trigram_only",
    };
    json!([
        f.id,
        f.path,
        f.mtime_ns,
        f.size,
        f.hash.to_string(),
        tier,
        f.lang
    ])
}

fn def_json(d: &editor_index::store::DefRow) -> Value {
    json!([
        d.file_id,
        d.path,
        d.name,
        d.kind.as_str(),
        span_json(&d.span)
    ])
}

fn import_json(i: &editor_index::store::ImportRow) -> Value {
    json!([i.file_id, i.path, i.module, i.key, i.target, i.line])
}

fn edge_kind_name(k: editor_index::EdgeKind) -> &'static str {
    use editor_index::EdgeKind;
    match k {
        EdgeKind::Definition => "definition",
        EdgeKind::Reference => "reference",
        EdgeKind::TypeDefinition => "type_definition",
        EdgeKind::Implementation => "implementation",
    }
}

fn site_json(s: &editor_index::Site) -> Value {
    json!([s.path, span_json(&s.span), s.hash.to_string()])
}

fn edge_json(e: &editor_index::Edge) -> Value {
    json!([
        edge_kind_name(e.kind),
        e.name,
        site_json(&e.def),
        site_json(&e.site)
    ])
}

/// Random batches, edge writes and clears through the SQLite store, each followed by the
/// outcome and by the answer to every read the index makes.
#[test]
fn store_fixtures() {
    use editor_index::store::{
        FileWrite, RefEntry, SymbolReader, SymbolStore, WriteBatch, open_reader, open_writer,
    };
    use editor_index::{Edge, EdgeKind, Site, Span, SymbolKind};
    const PATHS: &[&str] = &[
        "src/a.rs",
        "src/b.rs",
        "lib/c.py",
        "d.lua",
        "src/a b.rs",
        "日本.rs",
        "my-dir/e.rs",
    ];
    const NAMES: &[&str] = &[
        "parse",
        "Parse",
        "parse_all",
        "run",
        "x",
        "a%b",
        "a_b",
        "a\\b",
        "名前",
        "ab",
        "f`g",
        "a.b",
        "a-b$",
    ];
    const MODULES: &[&str] = &["a", "b", "c", "geo"];
    const KEYS: &[&str] = &[
        "geo",
        "geo.shape",
        "geo.shape.Circle",
        "geox",
        "geo/x",
        "a.b",
    ];
    const KINDS: [EdgeKind; 4] = [
        EdgeKind::Definition,
        EdgeKind::Reference,
        EdgeKind::TypeDefinition,
        EdgeKind::Implementation,
    ];
    let mut rng = Rng(0x73_746f_7265);
    let mut cases = Vec::new();
    for _ in 0..12 {
        let dir = tempfile::tempdir().unwrap();
        let db = dir.path().join("index.db");
        let mut store = open_writer(&db).unwrap().unwrap();
        let reader = open_reader(&db, false).unwrap();
        let mut next_name = 0u32;
        let mut named: Vec<(u32, &str)> = Vec::new();
        let mut written: Vec<Edge> = Vec::new();
        let mut file_ids: Vec<u32> = Vec::new();
        let mut steps = Vec::new();
        let span = |rng: &mut Rng| {
            let line = rng.below(5) as u32;
            let col = rng.below(9) as u32;
            Span {
                line,
                col,
                end_line: line + rng.below(2) as u32,
                end_col: col + rng.below(6) as u32,
            }
        };
        let site = |rng: &mut Rng| Site {
            path: PATHS[rng.below(PATHS.len())].to_owned(),
            span: span(rng),
            hash: rng.next(),
        };
        for _ in 0..25 {
            let op = match rng.below(10) {
                0 => {
                    store.clear().unwrap();
                    named.clear();
                    json!({ "clear": true })
                }
                1 | 2 => {
                    let edges: Vec<Edge> = (0..rng.below(4))
                        .map(|_| Edge {
                            kind: KINDS[rng.below(4)],
                            name: NAMES[rng.below(NAMES.len())].to_owned(),
                            def: site(&mut rng),
                            site: site(&mut rng),
                        })
                        .collect();
                    // Mostly queries some recorded edge answered: its definition for the
                    // reference-like kinds, its site for the others (and now and then the
                    // wrong one of the two, which must delete nothing of that edge).
                    let replace: Vec<(EdgeKind, Site)> = (0..rng.below(3))
                        .map(|_| {
                            if written.is_empty() || rng.below(4) == 0 {
                                return (KINDS[rng.below(4)], site(&mut rng));
                            }
                            let e = &written[rng.below(written.len())];
                            let by_def =
                                matches!(e.kind, EdgeKind::Reference | EdgeKind::Implementation);
                            let s = if by_def != (rng.below(5) == 0) {
                                &e.def
                            } else {
                                &e.site
                            };
                            (e.kind, s.clone())
                        })
                        .collect();
                    store.write_edges(&edges, &replace).unwrap();
                    written.extend(edges.iter().cloned());
                    json!({ "edges": {
                        "edges": edges.iter().map(edge_json).collect::<Vec<_>>(),
                        "symbols": edges.iter().map(|e| Edge::scip_symbol(&e.def.path, &e.name)).collect::<Vec<_>>(),
                        "replace": replace.iter().map(|(k, s)| json!([edge_kind_name(*k), site_json(s)])).collect::<Vec<_>>(),
                    }})
                }
                _ => {
                    let mut batch = WriteBatch::default();
                    for _ in 0..rng.below(3) {
                        let name = NAMES[rng.below(NAMES.len())];
                        if !named.iter().any(|(_, n)| *n == name) {
                            next_name += 1;
                            named.push((next_name, name));
                            batch.names.push((next_name, name.to_owned()));
                        }
                    }
                    for _ in 0..rng.below(3) {
                        let name_id = |rng: &mut Rng| {
                            if named.is_empty() {
                                999
                            } else {
                                named[rng.below(named.len())].0
                            }
                        };
                        let mut refs: Vec<RefEntry> = (0..rng.below(4))
                            .map(|_| RefEntry {
                                name_id: name_id(&mut rng),
                                kind: SymbolKind::ALL[rng.below(SymbolKind::ALL.len())],
                                line: rng.below(300) as u32,
                                col: rng.below(200) as u32,
                            })
                            .collect();
                        refs.sort_by_key(|r| (r.line, r.col));
                        batch.upserts.push(FileWrite {
                            path: PATHS[rng.below(PATHS.len())].to_owned(),
                            mtime_ns: rng.next() as i64 >> 8,
                            size: rng.below(5000) as u64,
                            hash: rng.next(),
                            tier: [Some(Tier::Full), Some(Tier::TrigramOnly), None][rng.below(3)],
                            lang: (rng.below(2) == 0).then(|| "rust".to_owned()),
                            module: (rng.below(2) == 0)
                                .then(|| MODULES[rng.below(MODULES.len())].to_owned()),
                            defs: (0..rng.below(4))
                                .map(|_| {
                                    (
                                        name_id(&mut rng),
                                        SymbolKind::ALL[rng.below(11)],
                                        span(&mut rng),
                                    )
                                })
                                .collect(),
                            refs,
                            imports: (0..rng.below(3))
                                .map(|_| {
                                    let key = KEYS[rng.below(KEYS.len())];
                                    let target = (rng.below(2) == 0).then(|| "src/geo".to_owned());
                                    (
                                        format!("m:{key}"),
                                        key.to_owned(),
                                        target,
                                        rng.below(50) as u32,
                                    )
                                })
                                .collect(),
                        });
                    }
                    for _ in 0..rng.below(2) {
                        batch.touches.push((
                            PATHS[rng.below(PATHS.len())].to_owned(),
                            rng.below(1000) as i64,
                        ));
                    }
                    for _ in 0..rng.below(2) {
                        batch.removes.push(PATHS[rng.below(PATHS.len())].to_owned());
                    }
                    let out = store.commit(&batch).unwrap();
                    file_ids.extend(out.inserted.iter().map(|(_, id)| *id));
                    json!({
                        "commit": {
                            "names": batch.names.iter().map(|(i, n)| json!([i, n])).collect::<Vec<_>>(),
                            "upserts": batch.upserts.iter().map(|w| json!({
                                "path": w.path, "mtime_ns": w.mtime_ns, "size": w.size,
                                "hash": w.hash.to_string(),
                                "tier": w.tier.map(|t| match t { Tier::Full => "full", Tier::TrigramOnly => "trigram_only" }),
                                "lang": w.lang, "module": w.module,
                                "defs": w.defs.iter().map(|(n, k, s)| json!([n, k.as_str(), span_json(s)])).collect::<Vec<_>>(),
                                "refs": w.refs.iter().map(|r| json!([r.name_id, r.kind.as_str(), r.line, r.col])).collect::<Vec<_>>(),
                                "imports": w.imports.iter().map(|(m, k, t, l)| json!([m, k, t, l])).collect::<Vec<_>>(),
                            })).collect::<Vec<_>>(),
                            "touches": batch.touches.iter().map(|(p, m)| json!([p, m])).collect::<Vec<_>>(),
                            "removes": batch.removes,
                        },
                        "outcome": {
                            "generation": out.generation,
                            "inserted": out.inserted.iter().map(|(p, i)| json!([p, i])).collect::<Vec<_>>(),
                            "removed": out.removed,
                        },
                    })
                }
            };
            // Every read, on paths, names and positions the step may have touched.
            let mut states = store.file_states().unwrap();
            states.sort_by(|a, b| a.path.cmp(&b.path));
            let mut names = Vec::new();
            store
                .for_each_name(&mut |i, n| names.push(json!([i, n])))
                .unwrap();
            let ids: Vec<u32> = (0..4).map(|_| rng.below(12) as u32).collect();
            let kinds: Vec<SymbolKind> = (0..rng.below(3))
                .map(|_| SymbolKind::ALL[rng.below(11)])
                .collect();
            let limit = 1 + rng.below(6);
            let path = PATHS[rng.below(PATHS.len())];
            let file_id = if file_ids.is_empty() || rng.below(4) == 0 {
                rng.below(30) as u32
            } else {
                file_ids[rng.below(file_ids.len())]
            };
            let module = MODULES[rng.below(MODULES.len())];
            let keys: Vec<String> = (0..rng.below(3))
                .map(|_| KEYS[rng.below(KEYS.len())].to_owned())
                .collect();
            let target = ["src/geo", "src/a"][rng.below(2)];
            let (probe, kind) = if written.is_empty() || rng.below(4) == 0 {
                (site(&mut rng), KINDS[rng.below(4)])
            } else {
                let e = &written[rng.below(written.len())];
                let mut s = if rng.below(2) == 0 {
                    e.def.clone()
                } else {
                    e.site.clone()
                };
                // Inside the span too, for edges_at_site.
                s.span.col += rng.below(3) as u32;
                (
                    s,
                    if rng.below(4) == 0 {
                        KINDS[rng.below(4)]
                    } else {
                        e.kind
                    },
                )
            };
            let name = NAMES[rng.below(NAMES.len())];
            let like = ["pa", "PA", "a%", "a_", "a\\", "", "名"][rng.below(7)];
            let prefix = rng.below(2) == 0;
            let mut all = Vec::new();
            reader
                .all_names(&mut |i, n| all.push(json!([i, n])))
                .unwrap();
            let stats = reader.stats().unwrap();
            let reads = json!({
                "generation": reader.generation().unwrap(),
                "file_states": states.iter().map(file_json).collect::<Vec<_>>(),
                "for_each_name": names,
                "defs_for_names": [ids, kinds.iter().map(|k| k.as_str()).collect::<Vec<_>>(), limit,
                    reader.defs_for_names(&ids, &kinds, limit).unwrap().iter().map(def_json).collect::<Vec<_>>()],
                "defs_in_file": [path, reader.defs_in_file(path).unwrap().iter().map(def_json).collect::<Vec<_>>()],
                "refs_of_file": [file_id, reader.refs_of_file(file_id).unwrap().iter()
                    .map(|r| json!([r.name_id, r.kind.as_str(), r.line, r.col])).collect::<Vec<_>>()],
                "file": [path, reader.file(path).unwrap().as_ref().map(file_json)],
                "file_by_id": [file_id, reader.file_by_id(file_id).unwrap().as_ref().map(file_json)],
                "files_with_module": [module, reader.files_with_module(module).unwrap()],
                "imports_of": [path, reader.imports_of(path).unwrap().iter().map(import_json).collect::<Vec<_>>()],
                "importers": [keys, target, reader.importers(&keys, target).unwrap().iter().map(import_json).collect::<Vec<_>>()],
                "edges_for_def": [site_json(&probe), edge_kind_name(kind), reader
                    .edges_for_def(&probe.path, probe.span.line, probe.span.col, kind).unwrap().iter().map(edge_json).collect::<Vec<_>>()],
                "edges_at_site": [site_json(&probe), edge_kind_name(kind), reader
                    .edges_at_site(&probe.path, probe.span.line, probe.span.col, kind).unwrap().iter().map(edge_json).collect::<Vec<_>>()],
                "name_id": [name, reader.name_id(name).unwrap()],
                "names_like": [like, prefix, limit, reader.names_like(like, prefix, limit).unwrap()
                    .iter().map(|(i, n)| json!([i, n])).collect::<Vec<_>>()],
                "all_names": all,
                "stats": [stats.files, stats.defs, stats.edges],
            });
            steps.push(json!({ "op": op, "reads": reads }));
        }
        cases.push(json!({ "steps": steps }));
    }
    check_or_write("index/store.jsonl", cases);
}

/// Random name tables (built in bulk, then grown through the delta with compactions along
/// the way) and the hits of exact, prefix and fuzzy searches on them.
#[test]
fn names_fixtures() {
    use editor_index::MatchMode;
    use editor_index::names::{NameTable, NameTableBuilder};
    const PIECES: &[&str] = &[
        "parse",
        "Parse",
        "PARSE",
        "config",
        "Config",
        "_",
        "-",
        ".",
        ":",
        "/",
        "get",
        "Get",
        "user",
        "name",
        "x",
        "X",
        "9",
        "é",
        "名",
        "a",
        "A",
        "b",
        "load",
        "Load",
        "ab",
        "abcdefghijklmnop",
        "Wordy",
    ];
    const MODES: [MatchMode; 3] = [MatchMode::Exact, MatchMode::Prefix, MatchMode::Fuzzy];
    let mut rng = Rng(0x6e_616d_6573);
    let mut cases = Vec::new();
    let random_name = |rng: &mut Rng| -> String {
        (0..1 + rng.below(4))
            .map(|_| PIECES[rng.below(PIECES.len())])
            .collect()
    };
    for _ in 0..60 {
        let mut next_id = 1u32;
        let mut builder = NameTableBuilder::default();
        let mut base = Vec::new();
        let mut seen = std::collections::HashSet::new();
        for _ in 0..rng.below(80) {
            let n = random_name(&mut rng);
            if seen.insert(n.clone()) {
                builder.push(next_id, &n);
                base.push(json!([next_id, n]));
                next_id += 1;
            }
        }
        let mut table: NameTable = builder.finish();
        let mut steps = Vec::new();
        for _ in 0..12 {
            let op = match rng.below(4) {
                0 => {
                    table.compact();
                    json!("compact")
                }
                1 => {
                    let n = random_name(&mut rng);
                    let id = next_id + rng.below(3) as u32;
                    next_id = id + 1;
                    json!({ "insert": [n, id], "got": table.insert(&n, id) })
                }
                _ => {
                    let query = if rng.below(3) == 0 {
                        PIECES[rng.below(PIECES.len())].to_owned()
                    } else if rng.below(2) == 0 {
                        // Scattered characters of some name: long gaps for the fuzzy score.
                        let n = random_name(&mut rng);
                        n.chars().filter(|_| rng.below(4) == 0).take(4).collect()
                    } else {
                        let n = random_name(&mut rng);
                        let cut = rng.below(n.len() + 1);
                        if n.is_char_boundary(cut) {
                            n[..cut].to_owned()
                        } else {
                            n
                        }
                    };
                    let mode = MODES[rng.below(3)];
                    let case_sensitive = rng.below(3) == 0;
                    let limit = [0, 1, 3, 10, 100][rng.below(5)];
                    let hits = table.search(&query, mode, case_sensitive, limit);
                    let mode_name = match mode {
                        MatchMode::Exact => "exact",
                        MatchMode::Prefix => "prefix",
                        MatchMode::Fuzzy => "fuzzy",
                    };
                    json!({
                        "search": [query, mode_name, case_sensitive, limit],
                        "hits": hits.iter().map(|h| json!([h.id, h.name, h.score])).collect::<Vec<_>>(),
                        "get": [query.clone(), table.get(&query)],
                    })
                }
            };
            steps.push(op);
        }
        cases.push(
            json!({ "base": base, "steps": steps, "len": table.len(), "max_id": table.max_id() }),
        );
    }
    check_or_write("index/names.jsonl", cases);
}

/// Random inserts, removals, flushes, merges, clears and reopenings of the trigram store,
/// each followed by the candidates of a few literal searches, the live files and the counts.
#[test]
fn segment_fixtures() {
    use editor_index::segment::{SegmentStore, TextIndex};
    use editor_index::trigram::{TrigramQuery, TrigramScratch};
    const WORDS: &[&str] = &[
        "parse", "config", "Parse", "shared", "text", "fn", "let", "x", "load_all", "名前", "\n",
        "  ", "tree", "sitter", "segment", "merge",
    ];
    const QUERIES: &[&str] = &[
        "parse",
        "PARSE",
        "config",
        "shared text",
        "load_all",
        "名前",
        "tree\nsitter",
        "merge",
        "nothing here",
        "fn",
        "parse config",
    ];
    // Queries as regex searches build them: alternatives, nesting, and `All` parts.
    let lit = |s: &str| TrigramQuery::literal(s);
    let composite = [
        TrigramQuery::Or(vec![lit("parse"), lit("merge")]),
        TrigramQuery::And(vec![
            lit("shared"),
            TrigramQuery::Or(vec![lit("text"), lit("config")]),
        ]),
        TrigramQuery::And(vec![TrigramQuery::All, lit("tree")]),
        TrigramQuery::Or(vec![lit("sitter"), TrigramQuery::All]),
        TrigramQuery::And(vec![]),
        TrigramQuery::Or(vec![]),
    ];
    let mut rng = Rng(0x7365_676d);
    let mut cases = Vec::new();
    for _ in 0..30 {
        let dir = tempfile::tempdir().unwrap();
        let flush_files = 1 + rng.below(6) as u64;
        let open = |dir: &Path| {
            let mut s = SegmentStore::open(dir).unwrap();
            s.set_flush_files(flush_files);
            s
        };
        let mut store = open(dir.path());
        let mut scratch = TrigramScratch::default();
        let mut next_id = 0u32;
        let mut steps = Vec::new();
        for _ in 0..90 {
            let op = match rng.below(40) {
                0..=17 => {
                    let text: String = (0..1 + rng.below(8))
                        .map(|_| WORDS[rng.below(WORDS.len())])
                        .collect::<Vec<_>>()
                        .join(" ");
                    next_id += 1 + rng.below(2) as u32;
                    store.insert(next_id, scratch.extract(text.as_bytes()), text.len() as u64);
                    json!({ "insert": [next_id, text] })
                }
                18..=23 => {
                    let id = rng.below(next_id as usize + 2) as u32;
                    store.remove(id);
                    json!({ "remove": id })
                }
                24..=30 => {
                    let should = store.should_flush();
                    store.flush().unwrap();
                    json!({ "flush": should })
                }
                31..=35 => json!({ "merge": store.merge_step().unwrap() }),
                36 => {
                    store.clear().unwrap();
                    json!("clear")
                }
                _ => {
                    drop(store);
                    store = open(dir.path());
                    json!("reopen")
                }
            };
            let candidates: Vec<Value> = QUERIES
                .iter()
                .map(|q| TrigramQuery::literal(q))
                .chain(composite.iter().cloned())
                .map(|q| {
                    let ids: Vec<u32> = store.candidates(&q).unwrap().iter().collect();
                    json!(ids)
                })
                .collect();
            let stats = store.stats();
            steps.push(json!({
                "op": op,
                "candidates": candidates,
                "live": store.live_files().iter().collect::<Vec<_>>(),
                "stats": [stats.segments, stats.delta_files, stats.tombstones],
            }));
        }
        store.verify().unwrap();
        cases.push(json!({
            "flush_files": flush_files,
            "queries": QUERIES,
            "composite": composite.iter().map(query_json).collect::<Vec<_>>(),
            "steps": steps,
        }));
    }
    check_or_write("index/segment.jsonl", cases);
}

fn query_json(q: &editor_index::trigram::TrigramQuery) -> Value {
    use editor_index::trigram::TrigramQuery;
    match q {
        TrigramQuery::All => json!("all"),
        TrigramQuery::Tri(t) => json!({ "tri": t }),
        TrigramQuery::And(parts) => {
            json!({ "and": parts.iter().map(query_json).collect::<Vec<_>>() })
        }
        TrigramQuery::Or(parts) => {
            json!({ "or": parts.iter().map(query_json).collect::<Vec<_>>() })
        }
    }
}

/// A text as JSON: a string when it is UTF-8, its bytes otherwise.
fn bytes_json(b: &[u8]) -> Value {
    match std::str::from_utf8(b) {
        Ok(s) => json!(s),
        Err(_) => json!(b),
    }
}

const REGEX_ATOMS: &[&str] = &[
    "a",
    "b",
    "c",
    "x",
    "k",
    "K",
    "s",
    "S",
    "é",
    "日",
    "ſ",
    "Ⅳ",
    "٣",
    "1",
    "_",
    " ",
    "#",
    ".",
    "\\d",
    "\\D",
    "\\w",
    "\\W",
    "\\s",
    "\\S",
    "\\b",
    "\\B",
    "^",
    "$",
    "\\A",
    "\\z",
    "\\<",
    "\\>",
    "\\b{start}",
    "\\b{end}",
    "\\b{start-half}",
    "\\b{end-half}",
    "[a-c]",
    "[^ab]",
    "[]a]",
    "[-a]",
    "[a-]",
    "[^\\n]",
    "[é-ê]",
    "[[:alpha:]]",
    "[[:^digit:]]",
    "[[:word:][:space:]]",
    "[a-z&&[^aeiou]]",
    "[\\w--\\d]",
    "[a-c~~b-d]",
    "[k&&K]",
    "[\\W\\s]",
    "[^\\W]",
    "\\x41",
    "\\u{e9}",
    "\\x{212A}",
    "\\n",
    "\\.",
    "\\*",
    "\\-",
    "\\ ",
    "\\#",
    "(?i)",
    "(?-i)",
    "(?s)",
    "(?m)",
    "(?-m)",
    "(?U)",
    "(?x)",
    "(?ix)",
];
const REGEX_QUANTS: &[&str] = &[
    "*", "+", "?", "{2}", "{1,2}", "{0,}", "{0}", "*?", "+?", "??", "{1,3}?", "{ 2 }",
];
const REGEX_GROUPS: &[&str] = &[
    "(", "(?:", "(?i:", "(?-i:", "(?s:", "(?m:", "(?U:", "(?P<n>", "(?<m>",
];
const REGEX_SOUP: &[&str] = &[
    "(",
    ")",
    "|",
    "[",
    "]",
    "-",
    "{",
    "}",
    "\\",
    "&&",
    "--",
    "~~",
    "\\1",
    "\\e",
    "\\x",
    "\\x{}",
    "\\x{D800}",
    "[:alpha:]",
    "[[:foo:]]",
    "(?)",
    "(?-)",
    "(?ii)",
    "{,3}",
    "{3,1}",
    "[z-a]",
    "[a-\\d]",
    "\\b{x}",
    "(?P<>",
];
const REGEX_TEXT: &[&[u8]] = &[
    b"a",
    b"b",
    b"c",
    b"x",
    b"A",
    b"k",
    b"K",
    b"s",
    b"S",
    b"1",
    b"_",
    b" ",
    b"\n",
    b"\t",
    b"-",
    b"#",
    b"]",
    b"ab",
    b"\xff",
    b"\xc3",
    b"\xe6\x97",
    "é".as_bytes(),
    "É".as_bytes(),
    "\u{212A}".as_bytes(),
    "ſ".as_bytes(),
    "日".as_bytes(),
    "٣".as_bytes(),
    "Ⅳ".as_bytes(),
    "ⅳ".as_bytes(),
    "ê".as_bytes(),
    "\u{1D7CE}".as_bytes(),
];

/// A pattern built from the grammar: concatenations of atoms and groups, with alternation and
/// repetition.
fn random_regex(rng: &mut Rng, depth: usize) -> String {
    let mut s = String::new();
    for _ in 0..1 + rng.below(4) {
        if depth < 3 && rng.below(5) == 0 {
            let open = REGEX_GROUPS[rng.below(REGEX_GROUPS.len())];
            let open = if open.contains('<') { "(" } else { open }; // One name of each at most.
            write!(s, "{open}{})", random_regex(rng, depth + 1)).unwrap();
        } else {
            s.push_str(REGEX_ATOMS[rng.below(REGEX_ATOMS.len())]);
        }
        if rng.below(3) == 0 {
            s.push_str(REGEX_QUANTS[rng.below(REGEX_QUANTS.len())]);
        }
        if rng.below(7) == 0 {
            s.push('|');
        }
    }
    s
}

/// What `regex::bytes::Regex` (the index's grep) answers: whether a pattern compiles under
/// the builder's options, and where `find_iter` matches in texts.
#[test]
fn regex_fixtures() {
    const PATTERNS: &[&str] = &[
        "",
        "a**",
        "a*?",
        "a*??",
        "a+*",
        "a{2}*",
        "a{2}{3}",
        "^*",
        "$+",
        "\\b*",
        "(?:)*",
        "()",
        "*a",
        "a|*",
        "{",
        "a{",
        "a{}",
        "a{,3}",
        "a{2,1}",
        "a{ 2 }",
        "a{2 ,3}",
        "x{1,2}?",
        "a{4294967296}",
        "\\b{x}",
        "\\Q",
        "\\e",
        "\\0",
        "\\8",
        "\\%",
        "\\@",
        "\\_",
        "\\é",
        "\\x7",
        "\\x7F",
        "\\x{}",
        "\\x{110000}",
        "\\x{D800}",
        "\\u0041",
        "\\U00000041",
        "\\U{41}",
        "\\cA",
        "\\v",
        "\\f",
        "\\a",
        "[]a]",
        "[]",
        "[^]a]",
        "[a-b-c]",
        "[z-a]",
        "[a-\\d]",
        "[\\d-z]",
        "[:alpha:]",
        "[[:foo:]]",
        "[&&a]",
        "[a&&]",
        "[a--]",
        "[[]]",
        "[\\]]",
        "[\\[]",
        "[a\\-z]",
        "(?i)",
        "(?)",
        "(?-)",
        "(?ii)",
        "(?i-i)",
        "(?i-s:a)",
        "(?x) a # c",
        "(?P<n>a)(?P<n>b)",
        "(?P<1a>x)",
        "(?P<a.b[1]>x)",
        "(?P<>x)",
        "(?u)a",
        "a)",
        "(a",
        "(?:a",
        "a|",
        "|",
        "x{0}",
        "(?x)a{ 2 }",
        "(?x)[ a ]",
        "(?x)\\ ",
        "(?s).",
        "[\\x00-\\x{10FFFF}]",
        "(?i)[^k]",
        "a{,}",
        "a{1,}",
        "a{0,0}",
        "(?i)ǅ",
        "(?i)[a-z]",
        "(?i)\\x{1F0}",
        "\\b{start}*",
        "(?i)(?-i:K)k",
        "a(?i)*",
        "(?x)[a - c]",
        "(?x)a{2, 3}",
        "(?x)# x\na",
        "[\\x{FF}-\\x{100}]",
        "(?i)[[:upper:]]",
        "(?i)[^[:lower:]]",
        "(?U)a+",
        "(?U)a+?",
        "a|ab",
        "ab|a",
        "(a|ab)(c|bcd)",
        "(?m)^$",
        "(?m)$^",
        "\\B",
        "é|\\B",
        "\\b{start-half}",
        "$|\\b{end-half}",
        "\\x{0000000041}",
        "\\x{FFFFFFFFF}",
        "\\x{ 41}",
        "(?x)\\x{ 4 1 }",
        "(?x)\\x 4 1",
        "(?x)\\u 0 0 e 9",
        "(?x)\\x{#c\n41}",
        "\\x{10FFFF}",
        "\\x{110000}",
        "\\x{-1}",
        "[-]",
        "[^-]",
        "[-]a]",
        "(?i)[[:^upper:]]",
        "(?i)[[:^lower:]]",
    ];
    let mut rng = Rng(0x72_6567_6578);
    let mut patterns: Vec<String> = PATTERNS.iter().map(|p| (*p).to_owned()).collect();
    for _ in 0..1200 {
        let p = if rng.below(5) == 0 {
            // A soup of tokens, mostly invalid.
            (0..1 + rng.below(6))
                .map(|_| match rng.below(3) {
                    0 => REGEX_SOUP[rng.below(REGEX_SOUP.len())],
                    1 => REGEX_QUANTS[rng.below(REGEX_QUANTS.len())],
                    _ => REGEX_ATOMS[rng.below(REGEX_ATOMS.len())],
                })
                .collect()
        } else {
            random_regex(&mut rng, 0)
        };
        patterns.push(p);
    }
    let mut cases = Vec::new();
    let mut compiled = 0;
    for pattern in patterns {
        let opts = [
            rng.below(2) == 0,
            rng.below(4) != 0,
            rng.below(6) == 0,
            rng.below(8) == 0,
            rng.below(8) == 0,
        ];
        let re = regex::bytes::RegexBuilder::new(&pattern)
            .case_insensitive(opts[0])
            .multi_line(opts[1])
            .dot_matches_new_line(opts[2])
            .swap_greed(opts[3])
            .ignore_whitespace(opts[4])
            .build();
        let Ok(re) = re else {
            cases.push(json!({ "pattern": pattern, "opts": opts, "ok": false }));
            continue;
        };
        compiled += 1;
        let texts: Vec<Value> = (0..6)
            .map(|_| {
                let text: Vec<u8> = (0..rng.below(9))
                    .flat_map(|_| REGEX_TEXT[rng.below(REGEX_TEXT.len())].iter().copied())
                    .collect();
                let spans: Vec<[usize; 2]> =
                    re.find_iter(&text).map(|m| [m.start(), m.end()]).collect();
                json!([bytes_json(&text), spans])
            })
            .collect();
        cases.push(json!({ "pattern": pattern, "opts": opts, "ok": true, "texts": texts }));
    }
    assert!(compiled > 800, "{compiled} patterns compiled");
    check_or_write("index/regex.jsonl", cases);
}
