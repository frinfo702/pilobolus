//! Incremental Tree-sitter syntax parsing, AST text-object selection, and viewport highlighting.

use crate::command::{SyntaxNodeKind, TextObjectScope};
use crate::grapheme::line_content_range;
use editor_protocol::{SemanticSpan, SpanKind};
use rope::{Point, Rope};
use std::ops::Range;
use std::path::Path;
use std::sync::LazyLock;
use text::Edit;
use tree_sitter::{
    InputEdit, Language, Node, Parser, Point as TsPoint, Query, QueryCursor, StreamingIterator,
    TextProvider, Tree,
};

/// Supported built-in Tree-sitter languages.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash, Ord, PartialOrd)]
pub enum LanguageId {
    Rust,
    Lua,
    Toml,
    Json,
    Python,
}

impl LanguageId {
    /// Detects the language from a file path's extension.
    pub fn from_path(path: &Path) -> Option<Self> {
        let ext = path.extension()?.to_str()?.to_ascii_lowercase();
        match ext.as_str() {
            "rs" => Some(Self::Rust),
            "lua" => Some(Self::Lua),
            "toml" => Some(Self::Toml),
            "json" | "jsonl" => Some(Self::Json),
            "py" | "pyi" => Some(Self::Python),
            _ => None,
        }
    }

    /// Parses a language identifier by name (`"rust"`, `"lua"`, `"toml"`, `"json"`, `"python"`).
    pub fn from_name(name: &str) -> Option<Self> {
        match name.trim().to_ascii_lowercase().as_str() {
            "rust" | "rs" => Some(Self::Rust),
            "lua" => Some(Self::Lua),
            "toml" => Some(Self::Toml),
            "json" => Some(Self::Json),
            "python" | "py" => Some(Self::Python),
            _ => None,
        }
    }

    /// Every built-in language, in a stable order.
    pub const ALL: [Self; 5] = [Self::Rust, Self::Lua, Self::Toml, Self::Json, Self::Python];

    /// The lowercase name used in configuration (`lsp.servers.<name>`) and query output.
    pub fn name(self) -> &'static str {
        match self {
            Self::Rust => "rust",
            Self::Lua => "lua",
            Self::Toml => "toml",
            Self::Json => "json",
            Self::Python => "python",
        }
    }

    /// The LSP `languageId` for `textDocument/didOpen`.
    pub fn lsp_language_id(self) -> &'static str {
        self.name()
    }

    /// The Tree-sitter grammar.
    pub fn tree_sitter_language(self) -> Language {
        self.grammar().language.clone()
    }

    /// The `tags.scm` query: `@definition.*` / `@reference.*` captures around a `@name`.
    ///
    /// `None` for languages without symbols (TOML, JSON). Rust's upstream query leaves out
    /// constants, statics and trait method signatures, so a few patterns are appended.
    pub fn tags_query(self) -> Option<&'static str> {
        match self {
            Self::Rust => Some(RUST_TAGS_QUERY.as_str()),
            Self::Lua => Some(tree_sitter_lua::TAGS_QUERY),
            Self::Python => Some(PYTHON_TAGS_QUERY.as_str()),
            Self::Toml | Self::Json => None,
        }
    }

    /// A query whose `@import` captures name the modules a file depends on (`use`, `mod`,
    /// `require`, `import`). The capture's text is the module path as written;
    /// `@import.relative` marks one that resolves against the importing file (Rust's `mod x;`).
    pub fn imports_query(self) -> Option<&'static str> {
        match self {
            Self::Rust => Some(RUST_IMPORTS_QUERY),
            Self::Lua => Some(LUA_IMPORTS_QUERY),
            Self::Python => Some(PYTHON_IMPORTS_QUERY),
            Self::Toml | Self::Json => None,
        }
    }

    fn grammar(self) -> &'static LanguageGrammar {
        match self {
            Self::Rust => &RUST_GRAMMAR,
            Self::Lua => &LUA_GRAMMAR,
            Self::Toml => &TOML_GRAMMAR,
            Self::Json => &JSON_GRAMMAR,
            Self::Python => &PYTHON_GRAMMAR,
        }
    }
}

/// Enable/disable toggles for Tree-sitter parsing, highlighting, and syntax selection.
///
/// When `enabled == false`, all Tree-sitter parsing and incremental tree updates are skipped.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
pub struct SyntaxOptions {
    pub enabled: bool,
    pub highlight: bool,
    pub selection: bool,
}

impl Default for SyntaxOptions {
    fn default() -> Self {
        Self {
            enabled: true,
            highlight: true,
            selection: true,
        }
    }
}

struct LanguageGrammar {
    language: Language,
    query: Query,
    capture_kinds: Vec<Option<SpanKind>>,
}

impl LanguageGrammar {
    fn new(language: Language, query_src: &str) -> Self {
        let query = Query::new(&language, query_src).unwrap_or_else(|err| {
            panic!("built-in tree-sitter highlight query failed to compile: {err}")
        });
        let capture_kinds = query
            .capture_names()
            .iter()
            .map(|name| map_capture_name(name))
            .collect();
        Self {
            language,
            query,
            capture_kinds,
        }
    }
}

fn map_capture_name(name: &str) -> Option<SpanKind> {
    let base = name.split('.').next().unwrap_or(name);
    match name {
        "variable.parameter" | "parameter" => Some(SpanKind::Variable),
        "variable.builtin" | "constant.builtin" => Some(SpanKind::Constant),
        "punctuation.special" => Some(SpanKind::Operator),
        _ => match base {
            "keyword" => Some(SpanKind::Keyword),
            "function" | "method" => Some(SpanKind::Function),
            "type" | "constructor" => Some(SpanKind::Type),
            "string" | "escape" | "character" => Some(SpanKind::String),
            "number" | "float" => Some(SpanKind::Number),
            "comment" => Some(SpanKind::Comment),
            "constant" | "boolean" => Some(SpanKind::Constant),
            "operator" => Some(SpanKind::Operator),
            "variable" => Some(SpanKind::Variable),
            "property" | "field" => Some(SpanKind::Property),
            "attribute" | "label" => Some(SpanKind::Attribute),
            "punctuation" => Some(SpanKind::Punctuation),
            _ => None,
        },
    }
}

static RUST_GRAMMAR: LazyLock<LanguageGrammar> = LazyLock::new(|| {
    LanguageGrammar::new(
        tree_sitter_rust::LANGUAGE.into(),
        tree_sitter_rust::HIGHLIGHTS_QUERY,
    )
});

static LUA_GRAMMAR: LazyLock<LanguageGrammar> = LazyLock::new(|| {
    LanguageGrammar::new(
        tree_sitter_lua::LANGUAGE.into(),
        tree_sitter_lua::HIGHLIGHTS_QUERY,
    )
});

static TOML_GRAMMAR: LazyLock<LanguageGrammar> = LazyLock::new(|| {
    LanguageGrammar::new(
        tree_sitter_toml_ng::LANGUAGE.into(),
        tree_sitter_toml_ng::HIGHLIGHTS_QUERY,
    )
});

static JSON_GRAMMAR: LazyLock<LanguageGrammar> = LazyLock::new(|| {
    LanguageGrammar::new(
        tree_sitter_json::LANGUAGE.into(),
        tree_sitter_json::HIGHLIGHTS_QUERY,
    )
});

static PYTHON_GRAMMAR: LazyLock<LanguageGrammar> = LazyLock::new(|| {
    LanguageGrammar::new(
        tree_sitter_python::LANGUAGE.into(),
        tree_sitter_python::HIGHLIGHTS_QUERY,
    )
});

static RUST_TAGS_QUERY: LazyLock<String> = LazyLock::new(|| {
    format!(
        "{}\n{}",
        tree_sitter_rust::TAGS_QUERY,
        r#"
(const_item name: (identifier) @name) @definition.constant
(static_item name: (identifier) @name) @definition.constant
(trait_item body: (declaration_list
    (function_signature_item name: (identifier) @name) @definition.method))
(enum_variant name: (identifier) @name) @definition.variant
"#
    )
});

/// Functions directly in a class body are methods; these patterns come first so that they win
/// over the upstream query's `@definition.function` for the same name.
static PYTHON_TAGS_QUERY: LazyLock<String> = LazyLock::new(|| {
    format!(
        "{}\n{}",
        r#"
(class_definition body: (block
    (function_definition name: (identifier) @name) @definition.method))
(class_definition body: (block
    (decorated_definition definition: (function_definition name: (identifier) @name) @definition.method)))
"#,
        tree_sitter_python::TAGS_QUERY,
    )
});

const RUST_IMPORTS_QUERY: &str = r#"
(use_declaration argument: (_) @import)
(mod_item name: (identifier) @import.relative !body)
"#;

const LUA_IMPORTS_QUERY: &str = r#"
(function_call
  name: (identifier) @_fn
  arguments: (arguments . (string content: (string_content) @import))
  (#eq? @_fn "require"))
"#;

const PYTHON_IMPORTS_QUERY: &str = r#"
(import_statement name: (dotted_name) @import)
(import_statement name: (aliased_import name: (dotted_name) @import))
(import_from_statement module_name: (_) @import)
"#;

/// Buffers larger than this skip Tree-sitter entirely.
// ponytail: whole-file cutoff; the PRD's 10–100 MB tier wants viewport-only parsing instead.
pub const MAX_SYNTAX_BYTES: usize = 10 * 1024 * 1024;

/// A reparse of one document's text, detached from the document so it can run off the input path.
///
/// Parsing a large file (or recovering from a syntax error in one) can take seconds, so edits
/// never parse inline: they only shift the existing tree, and the document hands out a job.
/// The document waits for this job until [`DocumentSyntax::finish_parse`] or
/// [`DocumentSyntax::cancel_parse`] gets it back, so dropping it stops reparsing.
#[must_use = "pass the result to finish_parse, or the job to cancel_parse"]
pub struct ParseJob {
    generation: u64,
    language: LanguageId,
    rope: Rope,
    old_tree: Option<Tree>,
}

/// The tree produced by [`ParseJob::run`], to be handed back to [`DocumentSyntax::finish_parse`].
pub struct ParsedTree {
    generation: u64,
    tree: Option<Tree>,
}

impl ParseJob {
    /// Parses the job's text snapshot, reusing the shifted old tree for incremental parsing.
    pub fn run(self) -> ParsedTree {
        let mut parser = Parser::new();
        let tree = parser
            .set_language(&self.language.grammar().language)
            .ok()
            .and_then(|()| parse_rope(&mut parser, &self.rope, self.old_tree.as_ref()));
        ParsedTree {
            generation: self.generation,
            tree,
        }
    }
}

/// Per-document Tree-sitter state: the last parsed tree, kept aligned with every edit since.
#[derive(Default)]
pub struct DocumentSyntax {
    language: Option<LanguageId>,
    options: SyntaxOptions,
    /// Last parsed tree, shifted by every edit since so its positions match the current text.
    tree: Option<Tree>,
    /// The text changed since `tree` was parsed (or nothing has been parsed yet).
    stale: bool,
    /// Generation of the job currently being parsed, if any.
    in_flight: Option<u64>,
    next_generation: u64,
    /// Edits made after the in-flight job's snapshot; replayed onto its result.
    edits_since_job: Vec<InputEdit>,
}

impl DocumentSyntax {
    pub fn new(options: SyntaxOptions) -> Self {
        Self {
            options,
            ..Self::default()
        }
    }

    pub fn language(&self) -> Option<LanguageId> {
        self.language
    }

    pub fn options(&self) -> SyntaxOptions {
        self.options
    }

    pub fn tree(&self) -> Option<&Tree> {
        self.tree.as_ref()
    }

    /// Whether this document should have a syntax tree at all.
    fn is_active(&self, len: usize) -> bool {
        self.options.enabled && self.language.is_some() && len <= MAX_SYNTAX_BYTES
    }

    /// Drops the tree and any in-flight job; the next [`Self::take_parse_job`] parses from scratch.
    fn reset(&mut self) {
        self.tree = None;
        self.in_flight = None;
        self.edits_since_job.clear();
        self.stale = true;
    }

    /// Updates the configured language; the tree is rebuilt by the next parse job.
    pub fn set_language(&mut self, language: Option<LanguageId>) {
        if self.language != language {
            self.language = language;
            self.reset();
        }
    }

    /// Updates syntax enable/disable toggles; disabling drops the cached tree immediately.
    pub fn set_options(&mut self, options: SyntaxOptions) {
        let was_enabled = self.options.enabled;
        self.options = options;
        if was_enabled != options.enabled {
            self.reset();
        }
    }

    /// Shifts the tree by `edits` (`old_rope` -> `new_rope`) and marks it for reparsing.
    ///
    /// This never parses: it only keeps node positions aligned with the text until the next
    /// [`ParsedTree`] lands. Does nothing when syntax is disabled or no language is set.
    pub fn apply_patch(&mut self, old_rope: &Rope, new_rope: &Rope, edits: &[Edit<usize>]) {
        if edits.is_empty() || !self.options.enabled || self.language.is_none() {
            return;
        }
        self.stale = true;
        if new_rope.len() > MAX_SYNTAX_BYTES {
            self.tree = None;
            self.in_flight = None;
            self.edits_since_job.clear();
            return;
        }
        if self.tree.is_none() && self.in_flight.is_none() {
            return;
        }
        // Iterate in reverse order so `old_rope` coordinates remain unshifted for each edit.
        for edit in edits.iter().rev() {
            let start_pt = old_rope.offset_to_point(edit.old.start);
            let old_end_pt = old_rope.offset_to_point(edit.old.end);
            let new_end_pt = advance_point_by_rope_range(start_pt, new_rope, edit.new.clone());
            let input_edit = InputEdit {
                start_byte: edit.old.start,
                old_end_byte: edit.old.end,
                new_end_byte: edit.old.start + edit.new.len(),
                start_position: to_ts_point(start_pt),
                old_end_position: to_ts_point(old_end_pt),
                new_end_position: to_ts_point(new_end_pt),
            };
            if let Some(tree) = self.tree.as_mut() {
                tree.edit(&input_edit);
            }
            if self.in_flight.is_some() {
                self.edits_since_job.push(input_edit);
            }
        }
    }

    /// Hands out a reparse of `rope` when the tree is stale and no job is already running.
    pub fn take_parse_job(&mut self, rope: &Rope) -> Option<ParseJob> {
        if !self.stale || self.in_flight.is_some() {
            return None;
        }
        let language = self.language.filter(|_| self.is_active(rope.len()));
        let Some(language) = language else {
            self.tree = None;
            self.stale = false;
            return None;
        };
        let generation = self.next_generation;
        self.next_generation += 1;
        self.in_flight = Some(generation);
        self.stale = false;
        self.edits_since_job.clear();
        Some(ParseJob {
            generation,
            language,
            rope: rope.clone(),
            old_tree: self.tree.clone(),
        })
    }

    /// Installs a finished parse, replaying edits made while it ran. Returns `false` when the
    /// result is obsolete (the language or options changed after the job was handed out).
    pub fn finish_parse(&mut self, parsed: ParsedTree) -> bool {
        if self.in_flight != Some(parsed.generation) {
            return false;
        }
        self.in_flight = None;
        let edits = std::mem::take(&mut self.edits_since_job);
        if let Some(mut tree) = parsed.tree {
            for edit in &edits {
                tree.edit(edit);
            }
            self.tree = Some(tree);
        }
        true
    }

    /// Takes back a job that will never run, so the next [`Self::take_parse_job`] hands out a
    /// fresh one instead of the document waiting forever (and queueing edits for it).
    pub fn cancel_parse(&mut self, job: ParseJob) {
        if self.in_flight == Some(job.generation) {
            self.in_flight = None;
            self.edits_since_job.clear();
            self.stale = true;
        }
    }

    /// Computes syntax highlight spans for logical lines `start_line..end_line` (viewport-scoped).
    pub fn highlight_lines(
        &self,
        rope: &Rope,
        start_line: u32,
        end_line: u32,
    ) -> Vec<Vec<SemanticSpan>> {
        let total_lines = rope.max_point().row + 1;
        let clamped_start = start_line.min(total_lines);
        let clamped_end = end_line.min(total_lines);
        let line_count = clamped_end.saturating_sub(clamped_start) as usize;
        let mut per_line = vec![Vec::new(); line_count];

        if line_count == 0 || !self.options.enabled || !self.options.highlight {
            return per_line;
        }
        let Some(lang) = self.language else {
            return per_line;
        };
        let Some(tree) = self.tree.as_ref() else {
            return per_line;
        };

        let grammar = lang.grammar();
        let start_byte = rope.point_to_offset(Point::new(clamped_start, 0));
        let end_byte = if clamped_end >= total_lines {
            rope.len()
        } else {
            rope.point_to_offset(Point::new(clamped_end, 0))
        };

        let mut cursor = QueryCursor::new();
        cursor.set_byte_range(start_byte..end_byte);
        let provider = RopeTextProvider(rope);
        let mut captures = cursor.captures(&grammar.query, tree.root_node(), provider);

        while let Some((mat, cap_idx)) = captures.next() {
            let cap = mat.captures[*cap_idx];
            let Some(kind) = grammar
                .capture_kinds
                .get(cap.index as usize)
                .copied()
                .flatten()
            else {
                continue;
            };
            let range = cap.node.byte_range();
            let s = range.start.max(start_byte);
            let e = range.end.min(end_byte);
            if s >= e {
                continue;
            }
            let s_pt = rope.offset_to_point(s);
            let e_pt = rope.offset_to_point(e);
            for row in s_pt.row..=e_pt.row {
                if row < clamped_start || row >= clamped_end {
                    continue;
                }
                let (_, line_len) = {
                    let (ls, le) = line_content_range(rope, row);
                    (ls, (le - ls) as u32)
                };
                let col_start = if row == s_pt.row {
                    s_pt.column.min(line_len)
                } else {
                    0
                };
                let col_end = if row == e_pt.row {
                    e_pt.column.min(line_len)
                } else {
                    line_len
                };
                if col_start < col_end {
                    let line_idx = (row - clamped_start) as usize;
                    per_line[line_idx].push(SemanticSpan {
                        start_byte: col_start,
                        end_byte: col_end,
                        kind,
                    });
                }
            }
        }

        for spans in &mut per_line {
            normalize_line_spans(spans);
        }
        per_line
    }

    /// Resolves a Tree-sitter syntax text object (`mif`/`maf`, `mia`/`maa`, etc.) at `byte_offset`.
    pub fn syntax_object_range(
        &self,
        rope: &Rope,
        byte_offset: usize,
        kind: SyntaxNodeKind,
        scope: TextObjectScope,
    ) -> Option<Range<usize>> {
        if !self.options.enabled || !self.options.selection {
            return None;
        }
        let lang = self.language?;
        let tree = self.tree.as_ref()?;
        let root = tree.root_node();
        let offset = byte_offset.min(rope.len());
        let mut node = root
            .descendant_for_byte_range(offset, offset)
            .or_else(|| root.named_descendant_for_byte_range(offset, offset))?;

        loop {
            if is_syntax_kind(lang, node, kind) {
                return Some(apply_object_scope(lang, rope, node, kind, scope));
            }
            node = node.parent()?;
        }
    }

    /// Expands `range` to the smallest enclosing named AST node strictly larger than `range`.
    pub fn expand_syntax_selection(&self, range: Range<usize>) -> Option<Range<usize>> {
        if !self.options.enabled || !self.options.selection {
            return None;
        }
        let tree = self.tree.as_ref()?;
        let root = tree.root_node();
        let mut node = root.named_descendant_for_byte_range(range.start, range.end)?;
        loop {
            let nr = node.byte_range();
            if nr.start <= range.start && nr.end >= range.end && nr != range {
                return Some(nr);
            }
            node = node.parent()?;
        }
    }

    /// Shrinks `range` to a named child AST node strictly smaller than `range`.
    pub fn shrink_syntax_selection(&self, range: Range<usize>) -> Option<Range<usize>> {
        if !self.options.enabled || !self.options.selection {
            return None;
        }
        let tree = self.tree.as_ref()?;
        let root = tree.root_node();
        let mut node = root.named_descendant_for_byte_range(range.start, range.end)?;
        // Step down into the first strictly smaller named descendant.
        loop {
            let mut found_child = None;
            let mut cursor = node.walk();
            for child in node.named_children(&mut cursor) {
                let cr = child.byte_range();
                if cr.start >= range.start && cr.end <= range.end && cr != range {
                    found_child = Some(child);
                    break;
                }
            }
            if let Some(child) = found_child {
                return Some(child.byte_range());
            }
            // If `node` itself is strictly larger than `range`, there is no smaller child.
            if node.byte_range() == range {
                return None;
            }
            node = node.parent()?;
        }
    }
}

fn parse_rope(parser: &mut Parser, rope: &Rope, old_tree: Option<&Tree>) -> Option<Tree> {
    let total_len = rope.len();
    parser.parse_with_options(
        &mut |byte_offset, _pos| {
            if byte_offset >= total_len {
                &[]
            } else {
                match rope.chunks_in_range(byte_offset..total_len).next() {
                    Some(c) => c.as_bytes(),
                    None => &[],
                }
            }
        },
        old_tree,
        None,
    )
}

#[inline]
fn to_ts_point(pt: Point) -> TsPoint {
    TsPoint::new(pt.row as usize, pt.column as usize)
}

fn advance_point_by_rope_range(start: Point, rope: &Rope, range: Range<usize>) -> Point {
    let mut row = start.row;
    let mut col = start.column;
    for chunk in rope.chunks_in_range(range) {
        if let Some(last_nl) = chunk.rfind('\n') {
            row += chunk.bytes().filter(|&b| b == b'\n').count() as u32;
            col = (chunk.len() - last_nl - 1) as u32;
        } else {
            col += chunk.len() as u32;
        }
    }
    Point::new(row, col)
}

struct RopeTextProvider<'a>(&'a Rope);

struct RopeByteChunks<'a>(rope::Chunks<'a>);

impl<'a> Iterator for RopeByteChunks<'a> {
    type Item = &'a [u8];

    fn next(&mut self) -> Option<Self::Item> {
        self.0.next().map(str::as_bytes)
    }
}

impl<'a> TextProvider<&'a [u8]> for RopeTextProvider<'a> {
    type I = RopeByteChunks<'a>;

    fn text(&mut self, node: Node<'_>) -> Self::I {
        RopeByteChunks(self.0.chunks_in_range(node.byte_range()))
    }
}

/// Resolves overlapping captures on one line so later (more specific) spans win without duplicates.
fn normalize_line_spans(spans: &mut Vec<SemanticSpan>) {
    if spans.len() <= 1 {
        return;
    }
    let mut boundaries: Vec<u32> = Vec::with_capacity(spans.len() * 2);
    for s in spans.iter() {
        boundaries.push(s.start_byte);
        boundaries.push(s.end_byte);
    }
    boundaries.sort_unstable();
    boundaries.dedup();

    let mut resolved: Vec<SemanticSpan> = Vec::with_capacity(spans.len());
    for pair in boundaries.windows(2) {
        let seg_start = pair[0];
        let seg_end = pair[1];
        if seg_start >= seg_end {
            continue;
        }
        let winner = spans
            .iter()
            .rev()
            .find(|s| s.start_byte <= seg_start && s.end_byte >= seg_end);
        let Some(winner) = winner else {
            continue;
        };
        if let Some(last) = resolved.last_mut()
            && last.end_byte == seg_start
            && last.kind == winner.kind
        {
            last.end_byte = seg_end;
        } else {
            resolved.push(SemanticSpan {
                start_byte: seg_start,
                end_byte: seg_end,
                kind: winner.kind,
            });
        }
    }
    *spans = resolved;
}

fn is_syntax_kind(lang: LanguageId, node: Node<'_>, kind: SyntaxNodeKind) -> bool {
    let k = node.kind();
    match (lang, kind) {
        (LanguageId::Rust, SyntaxNodeKind::Function) => {
            matches!(
                k,
                "function_item" | "closure_expression" | "function_signature_item"
            )
        }
        (LanguageId::Rust, SyntaxNodeKind::Parameter) => {
            if matches!(
                k,
                "parameter" | "self_parameter" | "type_parameter" | "lifetime_parameter"
            ) {
                return true;
            }
            node.parent().is_some_and(|p| {
                matches!(p.kind(), "arguments" | "closure_parameters") && node.is_named()
            })
        }
        (LanguageId::Rust, SyntaxNodeKind::Block) => matches!(
            k,
            "block"
                | "match_block"
                | "field_declaration_list"
                | "enum_variant_list"
                | "array_expression"
        ),
        (LanguageId::Rust, SyntaxNodeKind::Type) => matches!(
            k,
            "struct_item"
                | "enum_item"
                | "trait_item"
                | "impl_item"
                | "type_item"
                | "union_item"
                | "type_identifier"
                | "generic_type"
                | "scoped_type_identifier"
                | "reference_type"
                | "tuple_type"
        ),
        (LanguageId::Rust, SyntaxNodeKind::Statement) => matches!(
            k,
            "let_declaration"
                | "expression_statement"
                | "return_expression"
                | "if_expression"
                | "for_expression"
                | "while_expression"
                | "loop_expression"
                | "match_expression"
                | "use_declaration"
                | "const_item"
                | "static_item"
                | "macro_invocation"
        ),
        (LanguageId::Rust, SyntaxNodeKind::Comment) => {
            matches!(k, "line_comment" | "block_comment")
        }

        (LanguageId::Lua, SyntaxNodeKind::Function) => {
            matches!(k, "function_declaration" | "function_definition")
        }
        (LanguageId::Lua, SyntaxNodeKind::Parameter) => {
            node.is_named()
                && node
                    .parent()
                    .is_some_and(|p| matches!(p.kind(), "parameters" | "arguments"))
        }
        (LanguageId::Lua, SyntaxNodeKind::Block) => {
            matches!(k, "block" | "table_constructor" | "do_statement")
        }
        (LanguageId::Lua, SyntaxNodeKind::Type) => matches!(k, "table_constructor"),
        (LanguageId::Lua, SyntaxNodeKind::Statement) => matches!(
            k,
            "variable_declaration"
                | "assignment_statement"
                | "return_statement"
                | "if_statement"
                | "for_statement"
                | "while_statement"
                | "repeat_statement"
                | "do_statement"
                | "function_call"
        ),
        (LanguageId::Lua, SyntaxNodeKind::Comment) => k == "comment",

        (LanguageId::Python, SyntaxNodeKind::Function) => {
            matches!(k, "function_definition" | "lambda")
        }
        (LanguageId::Python, SyntaxNodeKind::Parameter) => {
            node.is_named()
                && node
                    .parent()
                    .is_some_and(|p| matches!(p.kind(), "parameters" | "argument_list"))
        }
        (LanguageId::Python, SyntaxNodeKind::Block) => {
            matches!(k, "block" | "dictionary" | "list" | "tuple" | "set")
        }
        (LanguageId::Python, SyntaxNodeKind::Type) => k == "class_definition",
        (LanguageId::Python, SyntaxNodeKind::Statement) => matches!(
            k,
            "expression_statement"
                | "return_statement"
                | "if_statement"
                | "for_statement"
                | "while_statement"
                | "with_statement"
                | "try_statement"
                | "import_statement"
                | "import_from_statement"
        ),
        (LanguageId::Python, SyntaxNodeKind::Comment) => k == "comment",

        (LanguageId::Toml, SyntaxNodeKind::Block) => {
            matches!(
                k,
                "table" | "table_array_element" | "inline_table" | "array"
            )
        }
        (LanguageId::Toml, SyntaxNodeKind::Statement) => k == "pair",
        (LanguageId::Toml, SyntaxNodeKind::Parameter) => {
            node.is_named() && node.parent().is_some_and(|p| p.kind() == "array")
        }
        (LanguageId::Toml, SyntaxNodeKind::Comment) => k == "comment",

        (LanguageId::Json, SyntaxNodeKind::Block) => matches!(k, "object" | "array"),
        (LanguageId::Json, SyntaxNodeKind::Statement) => k == "pair",
        (LanguageId::Json, SyntaxNodeKind::Parameter) => {
            node.is_named() && node.parent().is_some_and(|p| p.kind() == "array")
        }

        _ => false,
    }
}

fn apply_object_scope(
    lang: LanguageId,
    rope: &Rope,
    node: Node<'_>,
    kind: SyntaxNodeKind,
    scope: TextObjectScope,
) -> Range<usize> {
    let range = node.byte_range();
    match (kind, scope) {
        (SyntaxNodeKind::Function, TextObjectScope::Inside) => {
            if let Some(body) = node.child_by_field_name("body") {
                return strip_outer_delimiters(rope, body.byte_range(), '{', '}');
            }
            if lang == LanguageId::Lua {
                let mut cursor = node.walk();
                for child in node.named_children(&mut cursor) {
                    if child.kind() == "block" {
                        return child.byte_range();
                    }
                }
            }
            range
        }
        (SyntaxNodeKind::Block, TextObjectScope::Inside) => {
            let text: String = rope.chunks_in_range(range.clone()).collect();
            if text.starts_with('{') && text.ends_with('}') {
                strip_outer_delimiters(rope, range, '{', '}')
            } else if text.starts_with('[') && text.ends_with(']') {
                strip_outer_delimiters(rope, range, '[', ']')
            } else {
                range
            }
        }
        (SyntaxNodeKind::Parameter, TextObjectScope::Around) => {
            let mut start = range.start;
            let mut end = range.end;
            let after: String = rope.chunks_in_range(end..rope.len()).take(2).collect();
            if let Some(ws_comma) = eat_leading_comma_ws(&after) {
                end += ws_comma;
                return start..end;
            }
            if let Some(parent) = node.parent() {
                let p_start = parent.start_byte();
                let before: String = rope.chunks_in_range(p_start..start).collect();
                if let Some(comma_idx) = before.rfind(',') {
                    start = p_start + comma_idx;
                }
            }
            start..end
        }
        (SyntaxNodeKind::Comment, TextObjectScope::Inside) => {
            let text: String = rope.chunks_in_range(range.clone()).collect();
            if let Some(stripped) = text
                .strip_prefix("///")
                .or_else(|| text.strip_prefix("//!"))
                .or_else(|| text.strip_prefix("//"))
                .or_else(|| text.strip_prefix("--"))
                .or_else(|| text.strip_prefix('#'))
            {
                let prefix_len = text.len() - stripped.len();
                let lead_space = usize::from(stripped.starts_with(' '));
                let inner_start = range.start + prefix_len + lead_space;
                let inner_end = range.end.max(inner_start);
                return inner_start..inner_end;
            }
            if text.starts_with("/*") && text.ends_with("*/") && text.len() >= 4 {
                return (range.start + 2)..(range.end - 2);
            }
            range
        }
        _ => range,
    }
}

fn strip_outer_delimiters(
    rope: &Rope,
    range: Range<usize>,
    open: char,
    close: char,
) -> Range<usize> {
    let first = rope.chars_at(range.start).next();
    let last = rope.reversed_chars_at(range.end).next();
    if first == Some(open)
        && last == Some(close)
        && range.end - range.start >= open.len_utf8() + close.len_utf8()
    {
        (range.start + open.len_utf8())..(range.end - close.len_utf8())
    } else {
        range
    }
}

fn eat_leading_comma_ws(after: &str) -> Option<usize> {
    let mut idx = 0usize;
    let mut saw_comma = false;
    for ch in after.chars() {
        if ch == ',' && !saw_comma {
            saw_comma = true;
            idx += 1;
        } else if ch == ' ' || ch == '\t' {
            idx += 1;
        } else {
            break;
        }
    }
    saw_comma.then_some(idx)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn all_four_language_grammars_compile_and_highlight() {
        for (lang, src) in [
            (LanguageId::Rust, "fn main() { let x: i32 = 42; }\n"),
            (LanguageId::Lua, "local function f(x) return x + 1 end\n"),
            (LanguageId::Toml, "[package]\nname = \"pilobolus\"\n"),
            (LanguageId::Json, "{\"enabled\": true, \"count\": 3}\n"),
        ] {
            let rope = Rope::from(src);
            let mut syn = DocumentSyntax::new(SyntaxOptions::default());
            syn.set_language(Some(lang));
            let job = syn.take_parse_job(&rope).expect("first parse job");
            assert!(syn.finish_parse(job.run()));
            let lines = syn.highlight_lines(&rope, 0, 1);
            assert!(!lines.is_empty());
            assert!(
                !lines[0].is_empty(),
                "expected non-empty highlight spans for {lang:?}"
            );
        }
    }

    #[test]
    fn edits_made_while_a_parse_job_runs_are_replayed_onto_its_result() {
        let v0 = Rope::from("fn a() {}\n");
        let mut syn = DocumentSyntax::new(SyntaxOptions::default());
        syn.set_language(Some(LanguageId::Rust));
        let job = syn.take_parse_job(&v0).expect("initial job");

        // The user keeps typing while the job is parsing `v0`.
        let v1 = Rope::from("fn b() {}\nfn a() {}\n");
        syn.apply_patch(
            &v0,
            &v1,
            &[Edit {
                old: 0..0,
                new: 0..10,
            }],
        );
        assert!(
            syn.take_parse_job(&v1).is_none(),
            "one job in flight at a time"
        );

        assert!(syn.finish_parse(job.run()));
        let shifted = syn.tree().expect("installed tree").root_node();
        assert_eq!(shifted.child(0).map(|n| n.byte_range()), Some(10..19));

        // The replayed edit leaves the tree stale, so a follow-up job brings it up to date.
        let job = syn.take_parse_job(&v1).expect("follow-up job");
        assert!(syn.finish_parse(job.run()));
        let root = syn.tree().expect("reparsed tree").root_node();
        assert_eq!(root.named_child_count(), 2);
        assert_eq!(root.child(1).map(|n| n.byte_range()), Some(10..19));
        assert!(syn.take_parse_job(&v1).is_none(), "nothing left to parse");
    }

    #[test]
    fn oversized_buffers_never_get_a_parse_job() {
        let big = Rope::from("x".repeat(MAX_SYNTAX_BYTES + 1).as_str());
        let mut syn = DocumentSyntax::new(SyntaxOptions::default());
        syn.set_language(Some(LanguageId::Json));
        assert!(syn.take_parse_job(&big).is_none());
        assert!(syn.tree().is_none());
    }

    #[test]
    fn a_cancelled_parse_job_is_handed_out_again() {
        let rope = Rope::from("{}");
        let mut syn = DocumentSyntax::new(SyntaxOptions::default());
        syn.set_language(Some(LanguageId::Json));
        let job = syn.take_parse_job(&rope).unwrap();
        assert!(syn.take_parse_job(&rope).is_none(), "one job at a time");
        syn.cancel_parse(job);
        let job = syn.take_parse_job(&rope).unwrap();
        assert!(syn.finish_parse(job.run()));
        assert!(syn.tree().is_some());
    }
}

#[cfg(test)]
mod query_tests {
    use super::*;

    #[test]
    fn every_tags_and_imports_query_compiles_against_its_grammar() {
        for lang in LanguageId::ALL {
            let ts = lang.tree_sitter_language();
            for src in [lang.tags_query(), lang.imports_query()]
                .into_iter()
                .flatten()
            {
                if let Err(e) = Query::new(&ts, src) {
                    panic!("{} query failed: {e}", lang.name());
                }
            }
        }
        assert_eq!(
            LanguageId::from_path(Path::new("a/b.py")),
            Some(LanguageId::Python)
        );
        assert_eq!(LanguageId::from_name("python"), Some(LanguageId::Python));
    }
}
