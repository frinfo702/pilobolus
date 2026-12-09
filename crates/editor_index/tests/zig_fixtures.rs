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
