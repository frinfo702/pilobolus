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
