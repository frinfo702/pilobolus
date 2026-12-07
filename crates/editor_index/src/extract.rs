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
    /// `(module as written, lookup key, relative stem)` per import, with its line. The stem
    /// (see [`relative_stem`]) is set for imports that name a file next to the importer.
    pub imports: Vec<(String, String, Option<String>, u32)>,
    pub trigrams: Vec<Trigram>,
}

/// Extracts what the index records for `bytes`, the content of `rel`. Binary content yields
/// `tier: None` (not indexed). Depends on nothing but its arguments, so an incremental update
/// and a full rebuild record the same thing.
pub fn extract_file(
    registry: &LanguageRegistry,
    limits: Limits,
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
                    let target = relative_stem(rel, lang.name(), &imp.module, imp.relative);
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

/// For an import that names a file next to the importer (Rust `mod x;`, Python
/// `from .x import y`), the path of that module without extension (`src/geo/x`); it is matched
/// against [`module_stem`] of the indexed files when the import is resolved.
pub fn relative_stem(rel: &str, lang: &str, module: &str, relative: bool) -> Option<String> {
    let dir = Path::new(rel).parent().unwrap_or(Path::new(""));
    let join = |base: &Path, tail: &str| -> Option<String> {
        let mut out = base.to_str()?.to_owned();
        for part in tail.split(['.', '/']).filter(|p| !p.is_empty()) {
            if !out.is_empty() {
                out.push('/');
            }
            out.push_str(part);
        }
        Some(out)
    };
    match lang {
        "rust" if relative => {
            let stem = Path::new(rel).file_stem()?.to_str()?;
            if matches!(stem, "mod" | "lib" | "main") {
                join(dir, module)
            } else {
                join(&dir.join(stem), module)
            }
        }
        "python" if module.starts_with('.') => {
            let dots = module.chars().take_while(|&c| c == '.').count();
            let mut base = dir;
            for _ in 1..dots {
                base = base.parent()?;
            }
            join(base, &module[dots..]).filter(|s| !s.is_empty())
        }
        _ => None,
    }
}

/// `rel` without its extension, and without a package entry file name (`src/geo/mod.rs`,
/// `src/geo.rs` -> `src/geo`; `pkg/__init__.py` -> `pkg`).
pub fn module_stem(rel: &str) -> String {
    let no_ext = match rel.rsplit_once('.') {
        Some((head, ext)) if !ext.contains('/') => head,
        _ => rel,
    };
    ["/mod", "/__init__", "/init"]
        .iter()
        .find_map(|suffix| no_ext.strip_suffix(suffix))
        .unwrap_or(no_ext)
        .to_owned()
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
    fn relative_imports_name_a_module_stem() {
        let reg = LanguageRegistry::builtin();
        let lib = extract_file(
            &reg,
            Limits::default(),
            "src/lib.rs",
            b"mod geo;\nuse crate::geo::shape::Circle;\n",
        );
        assert_eq!(lib.imports[0].2.as_deref(), Some("src/geo"));
        assert_eq!(lib.imports[1].1, "geo.shape.Circle");
        let geo = extract_file(&reg, Limits::default(), "src/geo.rs", b"mod shape;\n");
        assert_eq!(geo.imports[0].2.as_deref(), Some("src/geo/shape"));
        let a = extract_file(
            &reg,
            Limits::default(),
            "pkg/a.py",
            b"from .b import thing\nfrom .. import up\n",
        );
        assert_eq!(a.imports[0].2.as_deref(), Some("pkg/b"));
        assert_eq!(a.imports[1].2, None, "the workspace root is no module");
        assert_eq!(module_stem("src/geo/mod.rs"), "src/geo");
        assert_eq!(module_stem("pkg/__init__.py"), "pkg");
        assert_eq!(module_stem("src/geo.rs"), "src/geo");
    }

    #[test]
    fn tiers_and_binary_files() {
        let reg = LanguageRegistry::builtin();
        let limits = Limits {
            max_full_bytes: 8,
            max_trigram_bytes: 16,
        };
        let small = extract_file(&reg, limits, "a.rs", b"fn f(){}");
        assert_eq!(small.tier, Some(Tier::Full));
        assert_eq!(small.tags.defs.len(), 1);
        let mid = extract_file(&reg, limits, "a.rs", b"fn g(){} fn h(){}");
        assert_eq!(mid.tier, None);
        let mid = extract_file(&reg, limits, "a.rs", b"fn gg(){}  ");
        assert_eq!(mid.tier, Some(Tier::TrigramOnly));
        assert!(mid.tags.defs.is_empty() && !mid.trigrams.is_empty());
        assert_eq!(extract_file(&reg, limits, "a.bin", b"ab\0cd").tier, None);
    }
}
