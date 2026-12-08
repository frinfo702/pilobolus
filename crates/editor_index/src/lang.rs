//! Languages the index understands, and the tag and import extraction they drive.
//!
//! A language is a Tree-sitter grammar plus a `tags.scm` query (`@definition.*` and
//! `@reference.*` captures around a `@name`) and, optionally, an imports query (`@import`
//! captures). Adding a language means registering one more [`LanguageSpec`] (IDX-09).

use anyhow::{Context, Result, bail};
use editor_core::LanguageId;
use rustc_hash::FxHashMap;
use serde::{Deserialize, Serialize};
use std::cell::RefCell;
use std::path::Path;
use std::sync::Arc;
use tree_sitter::{Language, Parser, Query, QueryCursor, StreamingIterator};

/// What a tag names, from the suffix of its `@definition.<kind>` / `@reference.<kind>` capture.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash, Ord, PartialOrd, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SymbolKind {
    Function,
    Method,
    Class,
    Interface,
    Module,
    Macro,
    Constant,
    Variant,
    Call,
    Implementation,
    Other,
}

impl SymbolKind {
    pub const ALL: [Self; 11] = [
        Self::Function,
        Self::Method,
        Self::Class,
        Self::Interface,
        Self::Module,
        Self::Macro,
        Self::Constant,
        Self::Variant,
        Self::Call,
        Self::Implementation,
        Self::Other,
    ];

    /// Maps a capture suffix (`class` in `@definition.class`) to a kind.
    pub fn from_capture_suffix(suffix: &str) -> Self {
        match suffix {
            "function" => Self::Function,
            "method" => Self::Method,
            "class" | "struct" | "enum" | "type" => Self::Class,
            "interface" | "trait" => Self::Interface,
            "module" | "namespace" => Self::Module,
            "macro" => Self::Macro,
            "constant" | "variable" | "static" => Self::Constant,
            "variant" => Self::Variant,
            "call" => Self::Call,
            "implementation" => Self::Implementation,
            _ => Self::Other,
        }
    }

    /// The name used in query filters and output.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Function => "function",
            Self::Method => "method",
            Self::Class => "class",
            Self::Interface => "interface",
            Self::Module => "module",
            Self::Macro => "macro",
            Self::Constant => "constant",
            Self::Variant => "variant",
            Self::Call => "call",
            Self::Implementation => "implementation",
            Self::Other => "other",
        }
    }

    /// Parses a kind name as [`Self::as_str`] prints it.
    pub fn from_name(name: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|k| k.as_str() == name)
    }

    pub(crate) fn code(self) -> u8 {
        self as u8
    }

    pub(crate) fn from_code(code: i64) -> Self {
        Self::ALL
            .get(usize::try_from(code).unwrap_or(usize::MAX))
            .copied()
            .unwrap_or(Self::Other)
    }
}

/// Whether a tag defines its name or refers to it.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
pub enum TagRole {
    Definition,
    Reference,
}

/// A 0-based `(line, byte column)` range of a tag's name.
#[derive(
    Clone, Copy, Debug, Default, Eq, PartialEq, Hash, Ord, PartialOrd, Serialize, Deserialize,
)]
pub struct Span {
    pub line: u32,
    pub col: u32,
    pub end_line: u32,
    pub end_col: u32,
}

/// One `@name` capture of a tags query.
#[derive(Clone, Debug, Eq, PartialEq, Hash)]
pub struct Tag {
    pub name: String,
    pub kind: SymbolKind,
    pub role: TagRole,
    pub span: Span,
}

/// One `@import` capture: a module path as written, with its line.
#[derive(Clone, Debug, Eq, PartialEq, Hash)]
pub struct Import {
    pub module: String,
    pub line: u32,
    /// Captured as `@import.relative`: names a module next to the importing file.
    pub relative: bool,
}

/// What [`LanguageRegistry`] needs to add a language.
pub struct LanguageSpec {
    pub name: String,
    pub extensions: Vec<String>,
    pub language: Language,
    pub tags_query: String,
    pub imports_query: Option<String>,
}

/// A registered language with its queries compiled.
pub struct TagLanguage {
    name: String,
    language: Language,
    tags: Query,
    name_capture: u32,
    /// Per capture index: the role and kind of `@definition.*` / `@reference.*` captures.
    roles: Vec<Option<(TagRole, SymbolKind)>>,
    /// The imports query and its `@import` / `@import.relative` capture indexes.
    imports: Option<(Query, Option<u32>, Option<u32>)>,
}

impl TagLanguage {
    fn compile(spec: LanguageSpec) -> Result<Self> {
        let tags = Query::new(&spec.language, &spec.tags_query)
            .with_context(|| format!("{} tags query does not compile", spec.name))?;
        let Some(name_capture) = tags.capture_index_for_name("name") else {
            bail!("{} tags query has no @name capture", spec.name);
        };
        let roles = tags
            .capture_names()
            .iter()
            .map(|cap| {
                if let Some(kind) = cap.strip_prefix("definition.") {
                    Some((TagRole::Definition, SymbolKind::from_capture_suffix(kind)))
                } else {
                    cap.strip_prefix("reference.")
                        .map(|kind| (TagRole::Reference, SymbolKind::from_capture_suffix(kind)))
                }
            })
            .collect();
        let imports = match &spec.imports_query {
            Some(src) => {
                let q = Query::new(&spec.language, src)
                    .with_context(|| format!("{} imports query does not compile", spec.name))?;
                let plain = q.capture_index_for_name("import");
                let relative = q.capture_index_for_name("import.relative");
                if plain.is_none() && relative.is_none() {
                    bail!("{} imports query has no @import capture", spec.name);
                }
                Some((q, plain, relative))
            }
            None => None,
        };
        Ok(Self {
            name: spec.name,
            language: spec.language,
            tags,
            name_capture,
            roles,
            imports,
        })
    }

    pub fn name(&self) -> &str {
        &self.name
    }

    /// Parses `text` and returns its tags and imports.
    ///
    /// A name captured by several patterns (Rust's methods match both the method and the
    /// function pattern) is kept once, with the kind of the first pattern in the query.
    pub fn extract(&self, text: &[u8]) -> Extracted {
        thread_local! {
            static PARSER: RefCell<Parser> = RefCell::new(Parser::new());
        }
        let tree = PARSER.with(|p| {
            let mut parser = p.borrow_mut();
            parser.set_language(&self.language).ok()?;
            parser.parse(text, None)
        });
        let Some(tree) = tree else {
            return Extracted::default();
        };
        let root = tree.root_node();
        let mut out = Extracted::default();

        // (name start byte, name end byte, role) -> pattern index of the kept tag
        let mut seen: FxHashMap<(usize, usize, bool), (usize, usize)> = FxHashMap::default();
        let mut cursor = QueryCursor::new();
        let mut matches = cursor.matches(&self.tags, root, text);
        while let Some(m) = matches.next() {
            let mut name_node = None;
            let mut role = None;
            for cap in m.captures {
                if cap.index == self.name_capture {
                    name_node = Some(cap.node);
                } else if let Some(Some(r)) = self.roles.get(cap.index as usize) {
                    role = Some(*r);
                }
            }
            let (Some(node), Some((role, kind))) = (name_node, role) else {
                continue;
            };
            let Ok(name) = node.utf8_text(text) else {
                continue;
            };
            if name.is_empty() || name.len() > MAX_NAME_BYTES {
                continue;
            }
            let start = node.start_position();
            let end = node.end_position();
            let tag = Tag {
                name: name.to_owned(),
                kind,
                role,
                span: Span {
                    line: start.row as u32,
                    col: start.column as u32,
                    end_line: end.row as u32,
                    end_col: end.column as u32,
                },
            };
            let key = (
                node.start_byte(),
                node.end_byte(),
                role == TagRole::Definition,
            );
            let list = match role {
                TagRole::Definition => &mut out.defs,
                TagRole::Reference => &mut out.refs,
            };
            match seen.get(&key) {
                Some(&(pattern, idx)) => {
                    if m.pattern_index < pattern {
                        list[idx] = tag;
                        seen.insert(key, (m.pattern_index, idx));
                    }
                }
                None => {
                    seen.insert(key, (m.pattern_index, list.len()));
                    list.push(tag);
                }
            }
        }

        if let Some((query, plain, relative)) = &self.imports {
            let mut cursor = QueryCursor::new();
            let mut matches = cursor.matches(query, root, text);
            while let Some(m) = matches.next() {
                for cap in m.captures {
                    let is_relative = Some(cap.index) == *relative;
                    if (Some(cap.index) == *plain || is_relative)
                        && let Ok(module) = cap.node.utf8_text(text)
                    {
                        out.imports.push(Import {
                            module: module.to_owned(),
                            line: cap.node.start_position().row as u32,
                            relative: is_relative,
                        });
                    }
                }
            }
        }
        out.defs.sort_by_key(|t| t.span);
        out.refs.sort_by_key(|t| t.span);
        out
    }
}

/// Names longer than this are not indexed (minified code, generated tables).
pub const MAX_NAME_BYTES: usize = 256;

/// Tags and imports of one file.
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct Extracted {
    pub defs: Vec<Tag>,
    pub refs: Vec<Tag>,
    pub imports: Vec<Import>,
}

/// The languages the index knows, by name and by file extension.
#[derive(Clone, Default)]
pub struct LanguageRegistry {
    langs: Vec<Arc<TagLanguage>>,
    by_ext: FxHashMap<String, usize>,
}

impl LanguageRegistry {
    /// Rust, Lua and Python: every built-in language that has a tags query.
    pub fn builtin() -> Self {
        let mut reg = Self::default();
        for id in LanguageId::ALL {
            let Some(tags_query) = id.tags_query() else {
                continue;
            };
            let extensions = match id {
                LanguageId::Rust => vec!["rs"],
                LanguageId::Lua => vec!["lua"],
                LanguageId::Python => vec!["py", "pyi"],
                LanguageId::Toml | LanguageId::Json => continue,
            };
            let spec = LanguageSpec {
                name: id.name().to_owned(),
                extensions: extensions.into_iter().map(str::to_owned).collect(),
                language: id.tree_sitter_language(),
                tags_query: tags_query.to_owned(),
                imports_query: id.imports_query().map(str::to_owned),
            };
            // Built-in queries are checked by editor_core's tests.
            if let Err(e) = reg.register(spec) {
                log::error!("built-in language {} failed to register: {e:#}", id.name());
            }
        }
        reg
    }

    /// Adds a language, or replaces the one registered under the same name.
    pub fn register(&mut self, spec: LanguageSpec) -> Result<()> {
        let extensions = spec.extensions.clone();
        let lang = Arc::new(TagLanguage::compile(spec)?);
        let idx = match self.langs.iter().position(|l| l.name == lang.name) {
            Some(i) => {
                self.langs[i] = lang;
                i
            }
            None => {
                self.langs.push(lang);
                self.langs.len() - 1
            }
        };
        for ext in extensions {
            self.by_ext.insert(ext.to_ascii_lowercase(), idx);
        }
        Ok(())
    }

    pub fn for_path(&self, path: &Path) -> Option<&Arc<TagLanguage>> {
        let ext = path.extension()?.to_str()?;
        let idx = self
            .by_ext
            .get(ext)
            .or_else(|| self.by_ext.get(&ext.to_ascii_lowercase()))?;
        self.langs.get(*idx)
    }

    pub fn by_name(&self, name: &str) -> Option<&Arc<TagLanguage>> {
        self.langs.iter().find(|l| l.name == name)
    }

    pub fn names(&self) -> impl Iterator<Item = &str> {
        self.langs.iter().map(|l| l.name.as_str())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn names(tags: &[Tag]) -> Vec<(&str, SymbolKind)> {
        tags.iter().map(|t| (t.name.as_str(), t.kind)).collect()
    }

    #[test]
    fn rust_tags_keep_methods_once_and_include_consts() {
        let reg = LanguageRegistry::builtin();
        let rust = reg.for_path(Path::new("a.rs")).unwrap();
        let src = "struct Point;\nimpl Point {\n    fn norm(&self) -> f64 { helper(1) }\n}\nfn helper(x: i32) -> i32 { x }\nconst LIMIT: usize = 3;\nuse crate::geo::Shape;\nmod util;\n";
        let out = rust.extract(src.as_bytes());
        assert_eq!(
            names(&out.defs),
            vec![
                ("Point", SymbolKind::Class),
                ("norm", SymbolKind::Method),
                ("helper", SymbolKind::Function),
                ("LIMIT", SymbolKind::Constant),
                ("util", SymbolKind::Module),
            ]
        );
        assert_eq!(
            out.defs[1].span,
            Span {
                line: 2,
                col: 7,
                end_line: 2,
                end_col: 11
            }
        );
        assert_eq!(
            names(&out.refs),
            vec![
                ("Point", SymbolKind::Implementation),
                ("helper", SymbolKind::Call)
            ]
        );
        let modules: Vec<&str> = out.imports.iter().map(|i| i.module.as_str()).collect();
        assert_eq!(modules, vec!["crate::geo::Shape", "util"]);
    }

    #[test]
    fn lua_and_python_tags_and_imports() {
        let reg = LanguageRegistry::builtin();
        let lua = reg.for_path(Path::new("init.lua")).unwrap();
        let out = lua.extract(
            b"local M = require('pb.util')\nfunction M.setup(opts) return check(opts) end\n",
        );
        assert_eq!(names(&out.defs), vec![("setup", SymbolKind::Function)]);
        assert!(names(&out.refs).contains(&("check", SymbolKind::Call)));
        assert_eq!(out.imports[0].module, "pb.util");

        let py = reg.for_path(Path::new("m.py")).unwrap();
        let out = py.extract(
            b"import os.path\nfrom .sub import thing\nclass Box:\n    def area(self):\n        return calc(self)\n",
        );
        assert_eq!(
            names(&out.defs),
            vec![("Box", SymbolKind::Class), ("area", SymbolKind::Method)]
        );
        let modules: Vec<&str> = out.imports.iter().map(|i| i.module.as_str()).collect();
        assert_eq!(modules, vec!["os.path", ".sub"]);
    }

    #[test]
    fn registering_a_language_adds_its_extensions() {
        let mut reg = LanguageRegistry::default();
        assert!(reg.for_path(Path::new("x.py")).is_none());
        reg.register(LanguageSpec {
            name: "py2".into(),
            extensions: vec!["PY".into()],
            language: LanguageId::Python.tree_sitter_language(),
            tags_query: "(function_definition name: (identifier) @name) @definition.function"
                .into(),
            imports_query: None,
        })
        .unwrap();
        let lang = reg.for_path(Path::new("x.py")).unwrap();
        assert_eq!(lang.name(), "py2");
        assert!(
            reg.register(LanguageSpec {
                name: "bad".into(),
                extensions: vec![],
                language: LanguageId::Python.tree_sitter_language(),
                tags_query: "(function_definition) @definition.function".into(),
                imports_query: None,
            })
            .is_err()
        );
    }
}
