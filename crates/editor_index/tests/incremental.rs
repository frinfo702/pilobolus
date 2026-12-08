//! An index kept up to date through file events and restarts holds exactly what a fresh
//! build of the same files holds.

use editor_index::query::{DepDirection, GrepQuery, Overlay};
use editor_index::{Index, IndexOptions};
use proptest::prelude::*;
use std::path::{Path, PathBuf};

const PATHS: [&str; 6] = [
    "a.rs",
    "src/b.rs",
    "src/deep/c.py",
    "d.lua",
    "src/deep/e.rs",
    "notes.txt",
];
const WORDS: [&str; 8] = [
    "alpha", "beta_fn", "Gamma", "delta", "parse", "render", "Shape", "load",
];

#[derive(Clone, Debug)]
enum Op {
    Write {
        file: usize,
        words: Vec<usize>,
    },
    Delete {
        file: usize,
    },
    DeleteDir,
    /// Restart without having told the index about the pending changes.
    Restart,
    /// Report the pending changes.
    Notify,
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        5 => (0..PATHS.len(), prop::collection::vec(0..WORDS.len(), 0..6)).prop_map(|(file, words)| Op::Write { file, words }),
        2 => (0..PATHS.len()).prop_map(|file| Op::Delete { file }),
        1 => Just(Op::DeleteDir),
        1 => Just(Op::Restart),
        3 => Just(Op::Notify),
    ]
}

fn content(file: &str, words: &[usize]) -> String {
    let mut s = String::new();
    for (i, &w) in words.iter().enumerate() {
        let w = WORDS[w];
        let line = if file.ends_with(".rs") {
            match i % 3 {
                0 => format!("pub fn {w}() {{ {}(); }}\n", WORDS[(i + 1) % WORDS.len()]),
                1 => format!("struct {w};\nuse crate::deep::{w};\n"),
                _ => format!("mod {w};\n"),
            }
        } else if file.ends_with(".py") {
            format!(
                "class {w}:\n    def m_{w}(self):\n        return {w}()\nimport {w}\nfrom .{w} import x\n"
            )
        } else if file.ends_with(".lua") {
            format!("local x = require('{w}')\nfunction {w}() return x end\n")
        } else {
            format!("{w} words {w}\n")
        };
        s.push_str(&line);
    }
    s
}

fn opts(root: &Path, cache: &Path) -> IndexOptions {
    let mut o = IndexOptions::new(root.to_path_buf(), cache.to_path_buf());
    o.threads = 2;
    o
}

fn snapshot(index: &Index) -> Vec<String> {
    let h = index.handle();
    h.sync();
    let mut lines = h.dump().unwrap();
    let none = Overlay::default();
    for p in PATHS {
        for dir in [DepDirection::Imports, DepDirection::Importers] {
            for d in h.deps(p, dir, &none).unwrap() {
                lines.push(format!(
                    "dep {p} {dir:?} {}:{} {} {:?}",
                    d.from, d.line, d.module, d.to
                ));
            }
        }
    }
    for w in WORDS {
        for case_insensitive in [false, true] {
            let q = GrepQuery {
                pattern: w.into(),
                regex: false,
                case_insensitive,
                limit: 1000,
            };
            for hit in h.grep(&q, &none).unwrap() {
                lines.push(format!(
                    "grep {w} {case_insensitive} {}:{}:{}",
                    hit.path, hit.span.line, hit.span.col
                ));
            }
        }
        let q = GrepQuery {
            pattern: format!("{w}\\(\\)"),
            regex: true,
            case_insensitive: false,
            limit: 1000,
        };
        for hit in h.grep(&q, &none).unwrap() {
            lines.push(format!("regex {w} {}:{}", hit.path, hit.span.line));
        }
    }
    lines
}

fn run(ops: &[Op]) -> Result<(), TestCaseError> {
    let tmp = tempfile::tempdir().unwrap();
    let base = std::fs::canonicalize(tmp.path()).unwrap();
    let root = base.join("ws");
    std::fs::create_dir_all(&root).unwrap();
    let mut index = Some(Index::open(opts(&root, &base.join("cache"))).unwrap());
    let mut pending: Vec<PathBuf> = Vec::new();
    for op in ops {
        match op {
            Op::Write { file, words } => {
                let p = root.join(PATHS[*file]);
                std::fs::create_dir_all(p.parent().unwrap()).unwrap();
                std::fs::write(&p, content(PATHS[*file], words)).unwrap();
                pending.push(p);
            }
            Op::Delete { file } => {
                let p = root.join(PATHS[*file]);
                let _ = std::fs::remove_file(&p);
                pending.push(p);
            }
            Op::DeleteDir => {
                let p = root.join("src/deep");
                let _ = std::fs::remove_dir_all(&p);
                pending.push(p);
            }
            Op::Restart => {
                drop(index.take());
                pending.clear();
                index = Some(Index::open(opts(&root, &base.join("cache"))).unwrap());
            }
            Op::Notify => {
                if let Some(i) = &index {
                    i.handle().notify_paths(std::mem::take(&mut pending));
                }
            }
        }
    }
    let index = index.unwrap();
    index.handle().notify_paths(pending);
    let incremental = snapshot(&index);
    drop(index);
    let fresh = Index::open(opts(&root, &base.join("fresh"))).unwrap();
    let rebuilt = snapshot(&fresh);
    prop_assert_eq!(incremental, rebuilt);
    Ok(())
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 64, ..ProptestConfig::default() })]

    #[test]
    fn incremental_updates_equal_a_rebuild(ops in prop::collection::vec(op(), 1..24)) {
        run(&ops)?;
    }
}
