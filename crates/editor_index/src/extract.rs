//! Turning one file's bytes into what the stores record: content hash, size tier, tags,
//! imports with their lookup keys, and trigrams.

use crate::lang::{Extracted, LanguageRegistry};
use crate::store::Tier;
use crate::trigram::{Trigram, TrigramScratch};
use std::cell::RefCell;
use std::path::Path;

/// Files up to this size get tags, imports and trigrams.
pub const MAX_FULL_BYTES: u64 = 10 * 1024 * 1024;
/// Files up to this size get trigrams only; larger ones are not indexed.
pub const MAX_TRIGRAM_BYTES: u64 = 100 * 1024 * 1024;

/// Size limits of the tiers (configurable for tests).
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Limits {
    pub max_full_bytes: u64,
    pub max_trigram_bytes: u64,
}

impl Default for Limits {
    fn default() -> Self {
        Self {
            max_full_bytes: MAX_FULL_BYTES,
            max_trigram_bytes: MAX_TRIGRAM_BYTES,
        }
    }
}

impl Limits {
    pub fn tier(&self, size: u64) -> Option<Tier> {
        if size <= self.max_full_bytes {
            Some(Tier::Full)
        } else if size <= self.max_trigram_bytes {
            Some(Tier::TrigramOnly)
        } else {
            None
        }
    }
}

pub fn content_hash(bytes: &[u8]) -> u64 {
    xxhash_rust::xxh3::xxh3_64(bytes)
}

/// Whether `bytes` looks binary (a NUL in the first 8 KiB, as git and ripgrep decide).
pub fn is_binary(bytes: &[u8]) -> bool {
    bytes[..bytes.len().min(8192)].contains(&0)
}

/// Everything recorded about one version of a file.
#[derive(Clone, Debug, Default)]
pub struct FileData {
    pub hash: u64,
    pub size: u64,
    pub tier: Option<Tier>,
    pub lang: Option<String>,
    pub module: Option<String>,
    pub tags: Extracted,
    /// `(module as written, lookup key, resolved target)` per import, with its line.
    pub imports: Vec<(String, String, Option<String>, u32)>,
    pub trigrams: Vec<Trigram>,
}

/// Extracts what the index records for `bytes`, the content of `rel` (relative to `root`).
/// Binary content yields `tier: None` (not indexed).
pub fn extract_file(
    registry: &LanguageRegistry,
    limits: Limits,
    root: &Path,
    rel: &str,
    bytes: &[u8],
) -> FileData {
    thread_local! {
        static SCRATCH: RefCell<TrigramScratch> = RefCell::new(TrigramScratch::default());
    }
    let size = bytes.len() as u64;
    let mut data = FileData {
        hash: content_hash(bytes),
        size,
        tier: limits.tier(size),
        ..FileData::default()
    };
    if data.tier.is_none() || is_binary(bytes) {
        data.tier = None;
        return data;
    }
    data.trigrams = SCRATCH.with(|s| s.borrow_mut().extract(bytes).to_vec());
    if data.tier == Some(Tier::Full) {
        data.module = module_name(rel);
        if let Some(lang) = registry.for_path(Path::new(rel)) {
            data.lang = Some(lang.name().to_owned());
            data.tags = lang.extract(bytes);
            data.imports = data
                .tags
                .imports
                .iter()
                .map(|imp| {
                    let key = import_key(lang.name(), &imp.module);
                    let target =
                        resolve_relative(root, rel, lang.name(), &imp.module, imp.relative);
                    (imp.module.clone(), key, target, imp.line)
                })
                .collect();
        }
    }
    data
}

/// The name other files import `rel` by: its stem, or its directory's name for a package
/// entry file (`mod.rs`, `__init__.py`, `init.lua`).
pub fn module_name(rel: &str) -> Option<String> {
    let path = Path::new(rel);
    let stem = path.file_stem()?.to_str()?;
    if matches!(stem, "mod" | "__init__" | "init") {
        path.parent()?.file_name()?.to_str().map(str::to_owned)
    } else {
        Some(stem.to_owned())
    }
}

/// `rel` as a dotted module path (`src/a/b.rs` -> `src.a.b`, `pkg/__init__.py` -> `pkg`).
pub fn dotted_path(rel: &str) -> String {
    let no_ext = rel.rsplit_once('.').map_or(rel, |(head, _)| head);
    let trimmed = ["/mod", "/__init__", "/init"]
        .iter()
        .find_map(|suffix| no_ext.strip_suffix(suffix))
        .unwrap_or(no_ext);
    trimmed.replace('/', ".")
}

/// Normalizes an import as written into a dotted key: `crate::a::b::{C, D}` -> `a.b`,
/// `pkg.mod` stays, a Lua `pkg/mod` -> `pkg.mod`, a Python `..x` -> `x`.
pub fn import_key(lang: &str, module: &str) -> String {
    let m = module.trim();
    match lang {
        "rust" => {
            let m = m.split(" as ").next().unwrap_or(m);
            let m = m.split("::{").next().unwrap_or(m).trim_end_matches("::*");
            let mut rest = m.trim_start_matches("::");
            loop {
                let next = rest
                    .strip_prefix("crate::")
                    .or_else(|| rest.strip_prefix("self::"))
                    .or_else(|| rest.strip_prefix("super::"));
                match next {
                    Some(n) => rest = n,
                    None => break,
                }
            }
            rest.replace("::", ".")
        }
        "python" => m.trim_start_matches('.').to_owned(),
        _ => m.replace('/', "."),
    }
}

/// Resolves imports that name a file relative to the importer (Rust `mod x;`, Python
/// `from .x import y`) by checking which candidate exists.
fn resolve_relative(
    root: &Path,
    rel: &str,
    lang: &str,
    module: &str,
    relative: bool,
) -> Option<String> {
    let dir = Path::new(rel).parent().unwrap_or(Path::new(""));
    let exists = |cand: &Path| root.join(cand).is_file();
    let to_rel = |p: std::path::PathBuf| p.to_str().map(|s| s.replace('\\', "/"));
    match lang {
        "rust" if relative => {
            let stem = Path::new(rel).file_stem()?.to_str()?;
            let base = if matches!(stem, "mod" | "lib" | "main") {
                dir.to_path_buf()
            } else {
                dir.join(stem)
            };
            [
                base.join(format!("{module}.rs")),
                base.join(module).join("mod.rs"),
            ]
            .into_iter()
            .find(|c| exists(c))
            .and_then(to_rel)
        }
        "python" if module.starts_with('.') => {
            let dots = module.chars().take_while(|&c| c == '.').count();
            let mut base = dir.to_path_buf();
            for _ in 1..dots {
                base = base.parent()?.to_path_buf();
            }
            let tail = &module[dots..];
            if tail.is_empty() {
                let init = base.join("__init__.py");
                return exists(&init).then(|| to_rel(init)).flatten();
            }
            let sub: std::path::PathBuf = tail.split('.').collect();
            let joined = base.join(sub);
            [joined.with_extension("py"), joined.join("__init__.py")]
                .into_iter()
                .find(|c| exists(c))
                .and_then(to_rel)
        }
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keys_and_module_paths() {
        assert_eq!(
            import_key("rust", "crate::geo::shape::{Circle, Square}"),
            "geo.shape"
        );
        assert_eq!(import_key("rust", "super::super::util::*"), "util");
        assert_eq!(import_key("rust", "std::io::Write as _"), "std.io.Write");
        assert_eq!(import_key("python", "..pkg.mod"), "pkg.mod");
        assert_eq!(import_key("lua", "pb/util"), "pb.util");
        assert_eq!(dotted_path("src/geo/shape.rs"), "src.geo.shape");
        assert_eq!(dotted_path("pkg/sub/__init__.py"), "pkg.sub");
        assert_eq!(dotted_path("lua/pb/init.lua"), "lua.pb");
        assert_eq!(module_name("pkg/sub/__init__.py").as_deref(), Some("sub"));
        assert_eq!(module_name("src/geo/mod.rs").as_deref(), Some("geo"));
    }

    #[test]
    fn relative_imports_resolve_to_existing_files() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        for p in [
            "src/lib.rs",
            "src/geo.rs",
            "src/geo/shape.rs",
            "pkg/a.py",
            "pkg/b.py",
        ] {
            std::fs::create_dir_all(root.join(p).parent().unwrap()).unwrap();
            std::fs::write(root.join(p), "").unwrap();
        }
        let reg = LanguageRegistry::builtin();
        let lib = extract_file(
            &reg,
            Limits::default(),
            root,
            "src/lib.rs",
            b"mod geo;\nuse crate::geo::shape::Circle;\n",
        );
        assert_eq!(lib.imports[0].2.as_deref(), Some("src/geo.rs"));
        assert_eq!(lib.imports[1].1, "geo.shape.Circle");
        let geo = extract_file(&reg, Limits::default(), root, "src/geo.rs", b"mod shape;\n");
        assert_eq!(geo.imports[0].2.as_deref(), Some("src/geo/shape.rs"));
        let a = extract_file(
            &reg,
            Limits::default(),
            root,
            "pkg/a.py",
            b"from .b import thing\n",
        );
        assert_eq!(a.imports[0].2.as_deref(), Some("pkg/b.py"));
    }

    #[test]
    fn tiers_and_binary_files() {
        let reg = LanguageRegistry::builtin();
        let limits = Limits {
            max_full_bytes: 8,
            max_trigram_bytes: 16,
        };
        let root = Path::new("/nonexistent");
        let small = extract_file(&reg, limits, root, "a.rs", b"fn f(){}");
        assert_eq!(small.tier, Some(Tier::Full));
        assert_eq!(small.tags.defs.len(), 1);
        let mid = extract_file(&reg, limits, root, "a.rs", b"fn g(){} fn h(){}");
        assert_eq!(mid.tier, None);
        let mid = extract_file(&reg, limits, root, "a.rs", b"fn gg(){}  ");
        assert_eq!(mid.tier, Some(Tier::TrigramOnly));
        assert!(mid.tags.defs.is_empty() && !mid.trigrams.is_empty());
        assert_eq!(
            extract_file(&reg, limits, root, "a.bin", b"ab\0cd").tier,
            None
        );
    }
}
