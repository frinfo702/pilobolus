//! Finding the files to index: a parallel walk of the workspace that honors `.gitignore`,
//! `.ignore`, the global gitignore and `index.exclude`, and the same rules for one path at a
//! time when the file watcher reports a change.

use anyhow::{Context, Result};
use ignore::gitignore::{Gitignore, GitignoreBuilder};
use ignore::overrides::{Override, OverrideBuilder};
use ignore::{Match, WalkBuilder, WalkState};
use rustc_hash::FxHashMap;
use std::path::{Component, Path, PathBuf};

/// A file found by [`walk`].
#[derive(Clone, Debug)]
pub struct Found {
    pub abs: PathBuf,
    /// Relative to the root, `/`-separated.
    pub rel: String,
    pub mtime_ns: i64,
    pub size: u64,
}

/// `path` relative to `root` with `/` separators, if it is inside `root`.
pub fn rel_path(root: &Path, path: &Path) -> Option<String> {
    let rel = path.strip_prefix(root).ok()?;
    let mut out = String::new();
    for comp in rel.components() {
        let Component::Normal(part) = comp else {
            return None;
        };
        if !out.is_empty() {
            out.push('/');
        }
        out.push_str(part.to_str()?);
    }
    (!out.is_empty()).then_some(out)
}

pub fn mtime_ns(meta: &std::fs::Metadata) -> i64 {
    meta.modified()
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map_or(0, |d| i64::try_from(d.as_nanos()).unwrap_or(i64::MAX))
}

fn excludes(root: &Path, patterns: &[String]) -> Result<Override> {
    let mut b = OverrideBuilder::new(root);
    for p in patterns {
        b.add(&format!("!{p}"))
            .with_context(|| format!("invalid index.exclude pattern {p:?}"))?;
    }
    Ok(b.build()?)
}

/// Every indexable file under `root`, using `threads` walker threads.
pub fn walk(root: &Path, exclude: &[String], threads: usize) -> Result<Vec<Found>> {
    let overrides = excludes(root, exclude)?;
    let (tx, rx) = std::sync::mpsc::channel::<Found>();
    WalkBuilder::new(root)
        .hidden(true)
        .git_ignore(true)
        .git_global(true)
        .git_exclude(true)
        .require_git(false)
        .parents(false)
        .follow_links(false)
        .overrides(overrides)
        .threads(threads.max(1))
        .build_parallel()
        .run(|| {
            let tx = tx.clone();
            Box::new(move |entry| {
                let Ok(entry) = entry else {
                    return WalkState::Continue;
                };
                if entry.file_type().is_some_and(|t| t.is_file())
                    && let Some(rel) = rel_path(root, entry.path())
                    && let Ok(meta) = entry.metadata()
                {
                    let _ = tx.send(Found {
                        abs: entry.path().to_path_buf(),
                        rel,
                        mtime_ns: mtime_ns(&meta),
                        size: meta.len(),
                    });
                }
                WalkState::Continue
            })
        });
    drop(tx);
    let mut out: Vec<Found> = rx.into_iter().collect();
    out.sort_by(|a, b| a.rel.cmp(&b.rel));
    out.dedup_by(|a, b| a.rel == b.rel);
    Ok(out)
}

/// Decides whether one path is indexed, as [`walk`] would, for watcher events.
pub struct IgnoreRules {
    root: PathBuf,
    overrides: Override,
    global: Gitignore,
    per_dir: FxHashMap<PathBuf, Gitignore>,
}

impl IgnoreRules {
    pub fn new(root: &Path, exclude: &[String]) -> Result<Self> {
        let mut global_builder = GitignoreBuilder::new(root);
        if let Some(path) = global_gitignore_path() {
            let _ = global_builder.add(path);
        }
        let _ = global_builder.add(root.join(".git").join("info").join("exclude"));
        Ok(Self {
            root: root.to_path_buf(),
            overrides: excludes(root, exclude)?,
            global: global_builder
                .build()
                .unwrap_or_else(|_| Gitignore::empty()),
            per_dir: FxHashMap::default(),
        })
    }

    /// Forgets cached `.gitignore` files (one of them changed).
    pub fn reset(&mut self) {
        self.per_dir.clear();
    }

    fn dir_rules(&mut self, dir: &Path) -> &Gitignore {
        self.per_dir.entry(dir.to_path_buf()).or_insert_with(|| {
            let mut b = GitignoreBuilder::new(dir);
            let _ = b.add(dir.join(".gitignore"));
            let _ = b.add(dir.join(".ignore"));
            b.build().unwrap_or_else(|_| Gitignore::empty())
        })
    }

    /// Whether `path` (inside the root) is excluded from the index.
    pub fn is_ignored(&mut self, path: &Path, is_dir: bool) -> bool {
        let Ok(rel) = path.strip_prefix(&self.root) else {
            return true;
        };
        if rel
            .components()
            .any(|c| matches!(c, Component::Normal(p) if p.to_string_lossy().starts_with('.')))
        {
            return true;
        }
        // Excludes match the path or any directory above it, as they prune the walk.
        let mut probe = Some((path, is_dir));
        while let Some((p, dir)) = probe {
            if p == self.root {
                break;
            }
            if matches!(self.overrides.matched(p, dir), Match::Ignore(_)) {
                return true;
            }
            probe = p.parent().map(|parent| (parent, true));
        }
        // Deeper ignore files take precedence; within each, the path or any of its parents.
        let mut dirs: Vec<PathBuf> = path
            .ancestors()
            .skip(1)
            .take_while(|d| d.starts_with(&self.root))
            .map(Path::to_path_buf)
            .collect();
        dirs.reverse();
        let mut decided: Option<bool> = None;
        for dir in &dirs {
            match self
                .dir_rules(dir)
                .matched_path_or_any_parents(path, is_dir)
            {
                Match::Ignore(_) => decided = Some(true),
                Match::Whitelist(_) => decided = Some(false),
                Match::None => {}
            }
        }
        if let Some(d) = decided {
            return d;
        }
        matches!(
            self.global.matched_path_or_any_parents(path, is_dir),
            Match::Ignore(_)
        )
    }
}

fn global_gitignore_path() -> Option<PathBuf> {
    let base = std::env::var_os("XDG_CONFIG_HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".config")))?;
    Some(base.join("git").join("ignore"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn walk_and_single_path_rules_agree() {
        let dir = tempfile::tempdir().unwrap();
        let root = std::fs::canonicalize(dir.path()).unwrap();
        let w = |p: &str| {
            let path = root.join(p);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(path, "x").unwrap();
        };
        std::fs::write(root.join(".gitignore"), "target/\n*.log\n").unwrap();
        std::fs::create_dir_all(root.join("sub")).unwrap();
        std::fs::write(root.join("sub/.gitignore"), "!keep.log\n").unwrap();
        for p in [
            "src/lib.rs",
            "target/debug/x.rs",
            "a.log",
            "sub/keep.log",
            "sub/drop.log",
            ".hidden/x.rs",
            "vendor/big.rs",
            "docs/a.md",
        ] {
            w(p);
        }
        let exclude = vec!["vendor/".to_string()];
        let found: Vec<String> = walk(&root, &exclude, 2)
            .unwrap()
            .into_iter()
            .map(|f| f.rel)
            .collect();
        assert_eq!(
            found,
            vec![
                ".gitignore",
                "docs/a.md",
                "src/lib.rs",
                "sub/.gitignore",
                "sub/keep.log"
            ]
            .into_iter()
            .filter(|p| !p.starts_with('.') && !p.contains("/."))
            .collect::<Vec<_>>()
        );
        let mut rules = IgnoreRules::new(&root, &exclude).unwrap();
        for p in ["src/lib.rs", "docs/a.md", "sub/keep.log"] {
            assert!(!rules.is_ignored(&root.join(p), false), "{p}");
        }
        for p in [
            "target/debug/x.rs",
            "a.log",
            "sub/drop.log",
            ".hidden/x.rs",
            "vendor/big.rs",
            ".gitignore",
        ] {
            assert!(rules.is_ignored(&root.join(p), false), "{p}");
        }
    }
}
