//! Incremental Tree-sitter parsing, syntax text objects and viewport highlighting. Port of
//! `crates/editor_core/src/syntax.rs`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const oom = @import("../../sum_tree/sum_tree.zig").oom;
const rope_ = @import("../../rope/rope.zig");
const Rope = rope_.Rope;
const Point = rope_.Point;
const Edit = @import("../../text/patch.zig").Edit;
const view = @import("../../protocol/view.zig");
const SemanticSpan = view.SemanticSpan;
const SpanKind = view.SpanKind;
const chars = @import("../../unicode/chars.zig");
const command = @import("../command.zig");
const ByteRange = command.ByteRange;
const SyntaxNodeKind = command.SyntaxNodeKind;
const TextObjectScope = command.TextObjectScope;
const lineContentRange = @import("../grapheme.zig").lineContentRange;
const queries = @import("tree_sitter_queries");
const ts = @import("ts.zig");
const query_ = @import("query.zig");
const Query = query_.Query;

/// The built-in Tree-sitter languages.
pub const LanguageId = enum {
    rust,
    lua,
    toml,
    json,
    python,
    zig,
    javascript,
    typescript,
    tsx,
    go,
    c,
    cpp,
    csharp,
    java,
    bash,
    html,
    css,
    yaml,
    ruby,
    kotlin,
    swift,
    php,
    nix,
    scala,
    dart,
    r,
    haskell,
    elixir,
    markdown,
    typst,
    dockerfile,
    ocaml,
    ocaml_interface,
    clojure,
    cmake,
    svelte,
    proto,

    /// Every built-in language, in a stable order.
    pub const all = [_]LanguageId{
        .rust,            .lua,     .toml,    .json,   .python,   .zig,   .javascript, .typescript,
        .tsx,             .go,      .c,       .cpp,    .csharp,   .java,  .bash,       .html,
        .css,             .yaml,    .ruby,    .kotlin, .swift,    .php,   .nix,        .scala,
        .dart,            .r,       .haskell, .elixir, .markdown, .typst, .dockerfile, .ocaml,
        .ocaml_interface, .clojure, .cmake,   .svelte, .proto,
    };

    /// The language of a file path's extension (case-insensitive).
    pub fn fromPath(path: []const u8) ?LanguageId {
        const base = std.fs.path.basename(path);
        if (matchName(base, &.{ .{ "Dockerfile", .dockerfile }, .{ "Containerfile", .dockerfile }, .{ "CMakeLists.txt", .cmake } })) |l| return l;
        // Like Rust's `Path::extension`: none for a dotfile such as `.rs`.
        const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return null;
        if (dot == 0) return null;
        const ext = base[dot + 1 ..];
        return matchName(ext, &.{
            .{ "rs", .rust },               .{ "lua", .lua },           .{ "toml", .toml },      .{ "json", .json },
            .{ "jsonl", .json },            .{ "py", .python },         .{ "pyi", .python },     .{ "zig", .zig },
            .{ "zon", .zig },               .{ "js", .javascript },     .{ "jsx", .javascript }, .{ "mjs", .javascript },
            .{ "cjs", .javascript },        .{ "ts", .typescript },     .{ "mts", .typescript }, .{ "cts", .typescript },
            .{ "tsx", .tsx },               .{ "go", .go },             .{ "c", .c },            .{ "h", .c },
            .{ "cpp", .cpp },               .{ "cc", .cpp },            .{ "cxx", .cpp },        .{ "c++", .cpp },
            .{ "hpp", .cpp },               .{ "hh", .cpp },            .{ "hxx", .cpp },        .{ "h++", .cpp },
            .{ "cs", .csharp },             .{ "java", .java },         .{ "sh", .bash },        .{ "bash", .bash },
            .{ "zsh", .bash },              .{ "html", .html },         .{ "htm", .html },       .{ "css", .css },
            .{ "yaml", .yaml },             .{ "yml", .yaml },          .{ "rb", .ruby },        .{ "kt", .kotlin },
            .{ "kts", .kotlin },            .{ "swift", .swift },       .{ "php", .php },        .{ "phtml", .php },
            .{ "nix", .nix },               .{ "scala", .scala },       .{ "sc", .scala },       .{ "dart", .dart },
            .{ "r", .r },                   .{ "hs", .haskell },        .{ "ex", .elixir },      .{ "exs", .elixir },
            .{ "md", .markdown },           .{ "markdown", .markdown }, .{ "typ", .typst },      .{ "ml", .ocaml },
            .{ "mli", .ocaml_interface },   .{ "clj", .clojure },       .{ "cljs", .clojure },   .{ "cljc", .clojure },
            .{ "edn", .clojure },           .{ "cmake", .cmake },       .{ "svelte", .svelte },  .{ "proto", .proto },
            .{ "dockerfile", .dockerfile },
        });
    }

    /// The language a name (`"rust"`, `"zig"`, `"typescript"`, or `"rs"`, `"py"`, …) stands
    /// for, ignoring case and surrounding whitespace.
    pub fn fromName(name_: []const u8) ?LanguageId {
        return matchName(chars.trimWhitespace(name_), &.{
            .{ "rust", .rust },         .{ "rs", .rust },         .{ "lua", .lua },
            .{ "toml", .toml },         .{ "json", .json },       .{ "python", .python },
            .{ "py", .python },         .{ "zig", .zig },         .{ "javascript", .javascript },
            .{ "js", .javascript },     .{ "jsx", .javascript },  .{ "typescript", .typescript },
            .{ "ts", .typescript },     .{ "tsx", .tsx },         .{ "typescriptreact", .tsx },
            .{ "go", .go },             .{ "golang", .go },       .{ "c", .c },
            .{ "cpp", .cpp },           .{ "c++", .cpp },         .{ "cxx", .cpp },
            .{ "csharp", .csharp },     .{ "c_sharp", .csharp },  .{ "c-sharp", .csharp },
            .{ "cs", .csharp },         .{ "java", .java },       .{ "bash", .bash },
            .{ "sh", .bash },           .{ "shell", .bash },      .{ "shellscript", .bash },
            .{ "html", .html },         .{ "css", .css },         .{ "yaml", .yaml },
            .{ "yml", .yaml },          .{ "ruby", .ruby },       .{ "rb", .ruby },
            .{ "kotlin", .kotlin },     .{ "kt", .kotlin },       .{ "swift", .swift },
            .{ "php", .php },           .{ "nix", .nix },         .{ "scala", .scala },
            .{ "dart", .dart },         .{ "r", .r },             .{ "haskell", .haskell },
            .{ "hs", .haskell },        .{ "elixir", .elixir },   .{ "ex", .elixir },
            .{ "markdown", .markdown }, .{ "typst", .typst },     .{ "dockerfile", .dockerfile },
            .{ "ocaml", .ocaml },       .{ "clojure", .clojure }, .{ "cmake", .cmake },
            .{ "svelte", .svelte },     .{ "proto", .proto },     .{ "ocaml.interface", .ocaml_interface },
        });
    }

    fn matchName(s: []const u8, table: []const struct { []const u8, LanguageId }) ?LanguageId {
        for (table) |entry| if (std.ascii.eqlIgnoreCase(s, entry[0])) return entry[1];
        return null;
    }

    /// The lowercase name configuration (`lsp.servers.<name>`) and query output use, matching
    /// the LSP language IDs.
    pub fn name(l: LanguageId) []const u8 {
        return switch (l) {
            .bash => "shellscript",
            .tsx => "typescriptreact",
            .ocaml_interface => "ocaml.interface",
            else => @tagName(l),
        };
    }

    /// The LSP `languageId` for `textDocument/didOpen`.
    pub fn lspLanguageId(l: LanguageId) []const u8 {
        return l.name();
    }

    pub fn treeSitterLanguage(l: LanguageId) *const ts.Language {
        return switch (l) {
            .rust => ts.tree_sitter_rust(),
            .lua => ts.tree_sitter_lua(),
            .toml => ts.tree_sitter_toml(),
            .json => ts.tree_sitter_json(),
            .python => ts.tree_sitter_python(),
            .zig => ts.tree_sitter_zig(),
            .javascript => ts.tree_sitter_javascript(),
            .typescript => ts.tree_sitter_typescript(),
            .tsx => ts.tree_sitter_tsx(),
            .go => ts.tree_sitter_go(),
            .c => ts.tree_sitter_c(),
            .cpp => ts.tree_sitter_cpp(),
            .csharp => ts.tree_sitter_c_sharp(),
            .java => ts.tree_sitter_java(),
            .bash => ts.tree_sitter_bash(),
            .html => ts.tree_sitter_html(),
            .css => ts.tree_sitter_css(),
            .yaml => ts.tree_sitter_yaml(),
            .ruby => ts.tree_sitter_ruby(),
            .kotlin => ts.tree_sitter_kotlin(),
            .swift => ts.tree_sitter_swift(),
            .php => ts.tree_sitter_php(),
            .nix => ts.tree_sitter_nix(),
            .scala => ts.tree_sitter_scala(),
            .dart => ts.tree_sitter_dart(),
            .r => ts.tree_sitter_r(),
            .haskell => ts.tree_sitter_haskell(),
            .elixir => ts.tree_sitter_elixir(),
            .markdown => ts.tree_sitter_markdown(),
            .typst => ts.tree_sitter_typst(),
            .dockerfile => ts.tree_sitter_containerfile(),
            .ocaml => ts.tree_sitter_ocaml(),
            .ocaml_interface => ts.tree_sitter_ocaml_interface(),
            .clojure => ts.tree_sitter_clojure_orchard(),
            .cmake => ts.tree_sitter_cmake(),
            .svelte => ts.tree_sitter_svelte(),
            .proto => ts.tree_sitter_proto(),
        };
    }

    /// The `tags.scm` query: `@definition.*` / `@reference.*` captures around a `@name`.
    /// Rust's upstream query leaves out constants, statics and trait method signatures, so
    /// a few patterns are appended.
    pub fn tagsQuery(l: LanguageId) []const u8 {
        return switch (l) {
            .rust => rust_tags_query,
            .lua => queries.lua_tags,
            .toml => queries.toml_tags,
            .json => queries.json_tags,
            .python => python_tags_query,
            .zig => queries.zig_tags,
            .javascript => queries.javascript_tags,
            .typescript => typescript_tags_query,
            .tsx => typescript_tags_query,
            .go => go_tags_query,
            .c => queries.c_tags,
            .cpp => queries.cpp_tags,
            .csharp => queries.c_sharp_tags,
            .java => queries.java_tags,
            .bash => queries.bash_tags,
            .html => queries.html_tags,
            .css => queries.css_tags,
            .yaml => queries.yaml_tags,
            .ruby => queries.ruby_tags,
            .kotlin => queries.kotlin_tags,
            .swift => queries.swift_tags,
            .php => queries.php_tags,
            .nix => nix_tags_query,
            .scala => queries.scala_tags,
            .dart => queries.dart_tags,
            .r => queries.r_tags,
            .haskell => queries.haskell_tags,
            .elixir => queries.elixir_tags,
            .markdown => "",
            .typst => "",
            .dockerfile => "",
            .ocaml => "",
            .ocaml_interface => "",
            .clojure => "",
            .cmake => "",
            .svelte => "",
            .proto => queries.proto_tags,
        };
    }

    /// A query whose `@import` captures name the modules a file depends on (`use`, `mod`,
    /// `require`, `import`). The capture's text is the module path as written;
    /// `@import.relative` marks one that resolves against the importing file (Rust's
    /// `mod x;`).
    pub fn importsQuery(l: LanguageId) ?[]const u8 {
        return switch (l) {
            .rust => rust_imports_query,
            .lua => lua_imports_query,
            .python => python_imports_query,
            .toml => null,
            .json => null,
            .zig => queries.zig_imports,
            .javascript => queries.javascript_imports,
            .typescript => queries.typescript_imports,
            .tsx => queries.tsx_imports,
            .go => queries.go_imports,
            .c => queries.c_imports,
            .cpp => queries.cpp_imports,
            .csharp => queries.c_sharp_imports,
            .java => queries.java_imports,
            .bash => queries.bash_imports,
            .html => queries.html_imports,
            .css => queries.css_imports,
            .yaml => null,
            .ruby => queries.ruby_imports,
            .kotlin => queries.kotlin_imports,
            .swift => queries.swift_imports,
            .php => queries.php_imports,
            .nix => queries.nix_imports,
            .scala => queries.scala_imports,
            .dart => queries.dart_imports,
            .r => queries.r_imports,
            .haskell => queries.haskell_imports,
            .elixir => queries.elixir_imports,
            .markdown, .typst, .dockerfile, .ocaml, .ocaml_interface, .clojure, .cmake, .svelte, .proto => null,
        };
    }

    fn highlightsQuery(l: LanguageId) []const u8 {
        return switch (l) {
            .rust => queries.rust_highlights,
            .lua => queries.lua_highlights,
            .toml => queries.toml_highlights,
            .json => queries.json_highlights,
            .python => queries.python_highlights,
            .zig => queries.zig_highlights,
            .javascript => queries.javascript_highlights ++ "\n" ++ queries.javascript_highlights_params ++ "\n" ++ queries.javascript_highlights_jsx,
            .typescript => queries.javascript_highlights ++ "\n" ++ queries.typescript_highlights,
            .tsx => queries.javascript_highlights ++ "\n" ++ queries.typescript_highlights ++ "\n" ++ queries.javascript_highlights_jsx,
            .go => queries.go_highlights,
            .c => queries.c_highlights,
            .cpp => queries.cpp_highlights,
            .csharp => queries.c_sharp_highlights,
            .java => queries.java_highlights,
            .bash => queries.bash_highlights,
            .html => queries.html_highlights,
            .css => queries.css_highlights,
            .yaml => queries.yaml_highlights,
            .ruby => queries.ruby_highlights,
            .kotlin => queries.kotlin_highlights,
            .swift => queries.swift_highlights,
            .php => queries.php_highlights,
            .nix => queries.nix_highlights,
            .scala => queries.scala_highlights,
            .dart => queries.dart_highlights,
            .r => queries.r_highlights,
            .haskell => queries.haskell_highlights,
            .elixir => queries.elixir_highlights,
            .markdown => queries.markdown_highlights,
            .typst => queries.typst_highlights,
            .dockerfile => queries.containerfile_highlights,
            .ocaml => queries.ocaml_highlights,
            .ocaml_interface => queries.ocaml_interface_highlights,
            .clojure => queries.clojure_orchard_highlights,
            .cmake => queries.cmake_highlights,
            .svelte => queries.html_highlights ++ "\n" ++ queries.svelte_highlights,
            .proto => queries.proto_highlights,
        };
    }

    /// The compiled highlight query, built on first use and kept for the process's life.
    fn grammar(l: LanguageId) *const Grammar {
        const slot = &grammar_slots[@backingInt(l)];
        if (slot.load(.acquire)) |g| return g;
        const gpa = std.heap.c_allocator;
        const g = gpa.create(Grammar) catch oom();
        g.* = Grammar.init(gpa, l);
        if (slot.cmpxchgStrong(null, g, .acq_rel, .acquire)) |winner| {
            // Another thread got there first: keep its grammar.
            g.deinit(gpa);
            gpa.destroy(g);
            return winner.?;
        }
        return g;
    }
};

var grammar_slots: [LanguageId.all.len]std.atomic.Value(?*const Grammar) = @splat(.init(null));

/// Switches for parsing, highlighting and syntax selection. With `enabled` off, nothing is
/// parsed and no tree is kept.
pub const SyntaxOptions = struct {
    enabled: bool = true,
    highlight: bool = true,
    selection: bool = true,
};

const Grammar = struct {
    language: *const ts.Language,
    query: Query,
    capture_kinds: []const ?SpanKind,

    fn init(gpa: Allocator, l: LanguageId) Grammar {
        const language = l.treeSitterLanguage();
        var diag: query_.Diagnostic = .{};
        const q = Query.init(gpa, language, l.highlightsQuery(), &diag) catch |err|
            std.debug.panic("built-in tree-sitter highlight query failed to compile for {t}: {t} (at byte {d})", .{ l, err, diag.offset });
        const kinds = gpa.alloc(?SpanKind, q.capture_names.len) catch oom();
        // The five ported languages keep the original capture map so the Rust highlight
        // fixtures stay unchanged; newer grammars also map the additional standard captures.
        const extended = switch (l) {
            .rust, .lua, .toml, .json, .python => false,
            else => true,
        };
        for (q.capture_names, kinds) |n, *k| k.* = mapCaptureName(n, extended);
        return .{ .language = language, .query = q, .capture_kinds = kinds };
    }

    fn deinit(g: *Grammar, gpa: Allocator) void {
        gpa.free(g.capture_kinds);
        g.query.deinit(gpa);
    }
};

fn mapCaptureName(n: []const u8, extended: bool) ?SpanKind {
    const base = n[0 .. std.mem.indexOfScalar(u8, n, '.') orelse n.len];
    const eql = std.mem.eql;
    if (eql(u8, n, "variable.parameter") or eql(u8, n, "parameter")) return .variable;
    if (eql(u8, n, "variable.builtin") or eql(u8, n, "constant.builtin")) return .constant;
    if (eql(u8, n, "punctuation.special")) return .operator;
    if (extended) {
        if (eql(u8, n, "variable.member")) return .property;
        // nvim's older markup names, as the upstream Markdown query uses them.
        if (eql(u8, n, "text.title")) return .keyword;
        if (eql(u8, n, "text.literal")) return .string;
        if (eql(u8, n, "text.uri") or eql(u8, n, "text.reference")) return .attribute;
        const aliases = [_]struct { []const u8, SpanKind }{
            .{ "module", .type },          .{ "namespace", .type },        .{ "tag", .function },
            .{ "selector", .function },    .{ "conditional", .keyword },   .{ "repeat", .keyword },
            .{ "preproc", .keyword },      .{ "include", .keyword },       .{ "exception", .keyword },
            .{ "storageclass", .keyword }, .{ "directive", .keyword },     .{ "charset", .keyword },
            .{ "import", .keyword },       .{ "keyframes", .keyword },     .{ "media", .keyword },
            .{ "supports", .keyword },     .{ "delimiter", .punctuation }, .{ "unit", .number },
            .{ "color", .constant },       .{ "macro", .function },
        };
        for (aliases) |entry| if (eql(u8, base, entry[0])) return entry[1];
    }
    const table = [_]struct { []const u8, SpanKind }{
        .{ "keyword", .keyword },   .{ "function", .function },       .{ "method", .function },
        .{ "type", .type },         .{ "constructor", .type },        .{ "string", .string },
        .{ "escape", .string },     .{ "character", .string },        .{ "number", .number },
        .{ "float", .number },      .{ "comment", .comment },         .{ "constant", .constant },
        .{ "boolean", .constant },  .{ "operator", .operator },       .{ "variable", .variable },
        .{ "property", .property }, .{ "field", .property },          .{ "attribute", .attribute },
        .{ "label", .attribute },   .{ "punctuation", .punctuation },
    };
    for (table) |entry| if (eql(u8, base, entry[0])) return entry[1];
    return null;
}

const rust_tags_query = queries.rust_tags ++ "\n" ++
    \\
    \\(const_item name: (identifier) @name) @definition.constant
    \\(static_item name: (identifier) @name) @definition.constant
    \\(trait_item body: (declaration_list
    \\    (function_signature_item name: (identifier) @name) @definition.method))
    \\(enum_variant name: (identifier) @name) @definition.variant
    \\
;

/// Functions directly in a class body are methods; these patterns come first so that they
/// win over the upstream query's `@definition.function` for the same name.
const python_tags_query =
    \\
    \\(class_definition body: (block
    \\    (function_definition name: (identifier) @name) @definition.method))
    \\(class_definition body: (block
    \\    (decorated_definition definition: (function_definition name: (identifier) @name) @definition.method)))
    \\
++ "\n" ++ queries.python_tags;

/// Functions, classes, methods, enums and type aliases; the upstream query only names
/// signatures and interfaces.
const typescript_tags_query = queries.typescript_tags ++ "\n" ++
    \\(class_declaration name: (type_identifier) @name) @definition.class
    \\(method_definition name: (property_identifier) @name) @definition.method
    \\(function_declaration name: (identifier) @name) @definition.function
    \\(generator_function_declaration name: (identifier) @name) @definition.function
    \\(enum_declaration name: (identifier) @name) @definition.class
    \\(type_alias_declaration name: (type_identifier) @name) @definition.class
    \\(lexical_declaration
    \\  (variable_declarator name: (identifier) @name value: (arrow_function))) @definition.function
    \\(variable_declaration
    \\  (variable_declarator name: (identifier) @name value: (arrow_function))) @definition.function
;

/// Package, variables and constants; the upstream query captures those names without a
/// definition role. Only top-level declarations, single or grouped (`var ( ... )`): those
/// inside a function are locals.
const go_tags_query = queries.go_tags ++ "\n" ++
    \\(source_file (package_clause (package_identifier) @name) @definition.module)
    \\(source_file (var_declaration (var_spec name: (identifier) @name) @definition.constant))
    \\(source_file (var_declaration (var_spec_list (var_spec name: (identifier) @name) @definition.constant)))
    \\(source_file (const_declaration (const_spec name: (identifier) @name) @definition.constant))
;

/// Every attribute binding is a constant unless the upstream function pattern already
/// names it.
const nix_tags_query = queries.nix_tags ++ "\n" ++
    \\(binding attrpath: (attrpath attr: (identifier) @name)) @definition.constant
;

const rust_imports_query =
    \\
    \\(use_declaration argument: (_) @import)
    \\(mod_item name: (identifier) @import.relative !body)
    \\
;

const lua_imports_query =
    \\
    \\(function_call
    \\  name: (identifier) @_fn
    \\  arguments: (arguments . (string content: (string_content) @import))
    \\  (#eq? @_fn "require"))
    \\
;

const python_imports_query =
    \\
    \\(import_statement name: (dotted_name) @import)
    \\(import_statement name: (aliased_import name: (dotted_name) @import))
    \\(import_from_statement module_name: (_) @import)
    \\
;

/// Buffers larger than this skip Tree-sitter entirely.
pub const max_syntax_bytes: usize = 10 * 1024 * 1024;

/// A reparse of one document's text, detached from the document so it can run off the
/// input path. Parsing a large file can take seconds, so edits never parse inline: they only
/// shift the existing tree, and the document hands out a job. The document waits for it
/// until `DocumentSyntax.finishParse` or `cancelParse` gets it back.
pub const ParseJob = struct {
    generation: u64,
    language: LanguageId,
    rope: Rope,
    old_tree: ?*ts.Tree,

    /// Parses the job's snapshot, reusing the shifted old tree, and frees the job.
    pub fn run(job: ParseJob, gpa: Allocator) ParsedTree {
        var j = job;
        defer j.deinit(gpa);
        const parser = ts.ts_parser_new() orelse oom();
        defer ts.ts_parser_delete(parser);
        const tree = if (ts.ts_parser_set_language(parser, job.language.grammar().language))
            parseRope(parser, &j.rope, j.old_tree)
        else
            null;
        return .{ .generation = job.generation, .tree = tree };
    }

    pub fn deinit(job: *ParseJob, gpa: Allocator) void {
        job.rope.deinit(gpa);
        if (job.old_tree) |t| ts.ts_tree_delete(t);
    }
};

/// What `ParseJob.run` produced, for `DocumentSyntax.finishParse`.
pub const ParsedTree = struct {
    generation: u64,
    tree: ?*ts.Tree,
};

/// Per-document Tree-sitter state: the last parsed tree, kept aligned with every edit since.
pub const DocumentSyntax = struct {
    language: ?LanguageId = null,
    options: SyntaxOptions = .{},
    /// The last parsed tree, shifted by every edit since so its positions match the text.
    tree: ?*ts.Tree = null,
    /// The text changed since `tree` was parsed (or nothing has been parsed yet).
    stale: bool = false,
    /// The generation of the job being parsed, if any.
    in_flight: ?u64 = null,
    next_generation: u64 = 0,
    /// Edits made after the in-flight job's snapshot; replayed onto its result.
    edits_since_job: std.ArrayList(ts.InputEdit) = .empty,

    pub fn init(options: SyntaxOptions) DocumentSyntax {
        return .{ .options = options };
    }

    pub fn deinit(s: *DocumentSyntax, gpa: Allocator) void {
        s.setTree(null);
        s.edits_since_job.deinit(gpa);
    }

    fn setTree(s: *DocumentSyntax, tree: ?*ts.Tree) void {
        if (s.tree) |t| ts.ts_tree_delete(t);
        s.tree = tree;
    }

    /// The root of the current tree.
    pub fn rootNode(s: *const DocumentSyntax) ?ts.Node {
        return if (s.tree) |t| ts.ts_tree_root_node(t) else null;
    }

    fn isActive(s: *const DocumentSyntax, len: usize) bool {
        return s.options.enabled and s.language != null and len <= max_syntax_bytes;
    }

    /// Drops the tree and any in-flight job; the next `takeParseJob` parses from scratch.
    fn reset(s: *DocumentSyntax) void {
        s.setTree(null);
        s.in_flight = null;
        s.edits_since_job.clearRetainingCapacity();
        s.stale = true;
    }

    /// Sets the language; the next parse job rebuilds the tree.
    pub fn setLanguage(s: *DocumentSyntax, language: ?LanguageId) void {
        if (s.language != language) {
            s.language = language;
            s.reset();
        }
    }

    /// Sets the switches; turning parsing on or off drops the tree.
    pub fn setOptions(s: *DocumentSyntax, options: SyntaxOptions) void {
        const was_enabled = s.options.enabled;
        s.options = options;
        if (was_enabled != options.enabled) s.reset();
    }

    /// Shifts the tree by `edits` (`old_rope` to `new_rope`) and marks it for reparsing.
    /// Never parses: it only keeps node positions aligned with the text until the next
    /// `ParsedTree` lands. Does nothing when syntax is off or no language is set.
    pub fn applyPatch(s: *DocumentSyntax, gpa: Allocator, old_rope: *const Rope, new_rope: *const Rope, edits: []const Edit(usize)) void {
        if (edits.len == 0 or !s.options.enabled or s.language == null) return;
        s.stale = true;
        if (new_rope.len() > max_syntax_bytes) {
            s.setTree(null);
            s.in_flight = null;
            s.edits_since_job.clearRetainingCapacity();
            return;
        }
        if (s.tree == null and s.in_flight == null) return;
        // In reverse, so `old_rope` coordinates stay unshifted for each edit.
        var i = edits.len;
        while (i > 0) {
            i -= 1;
            const edit = edits[i];
            const start_pt = old_rope.offsetToPoint(edit.old.start);
            const old_end_pt = old_rope.offsetToPoint(edit.old.end);
            const new_end_pt = advancePointByRopeRange(start_pt, new_rope, edit.new.start, edit.new.end);
            const input_edit: ts.InputEdit = .{
                .start_byte = @intCast(edit.old.start),
                .old_end_byte = @intCast(edit.old.end),
                .new_end_byte = @intCast(edit.old.start + (edit.new.end - edit.new.start)),
                .start_point = toTsPoint(start_pt),
                .old_end_point = toTsPoint(old_end_pt),
                .new_end_point = toTsPoint(new_end_pt),
            };
            if (s.tree) |t| ts.ts_tree_edit(t, &input_edit);
            if (s.in_flight != null) s.edits_since_job.append(gpa, input_edit) catch oom();
        }
    }

    /// A reparse of `rope` when the tree is stale and no job is running.
    pub fn takeParseJob(s: *DocumentSyntax, gpa: Allocator, rope: *const Rope) ?ParseJob {
        if (!s.stale or s.in_flight != null) return null;
        const language = (if (s.isActive(rope.len())) s.language else null) orelse {
            s.setTree(null);
            s.stale = false;
            return null;
        };
        const generation = s.next_generation;
        s.next_generation += 1;
        s.in_flight = generation;
        s.stale = false;
        s.edits_since_job.clearRetainingCapacity();
        return .{
            .generation = generation,
            .language = language,
            .rope = rope.clone(gpa),
            .old_tree = if (s.tree) |t| ts.ts_tree_copy(t) orelse oom() else null,
        };
    }

    /// Installs a finished parse, replaying the edits made while it ran. False (and the tree
    /// dropped) when the result is obsolete: the language or options changed after the job
    /// was handed out.
    pub fn finishParse(s: *DocumentSyntax, parsed: ParsedTree) bool {
        if (s.in_flight != parsed.generation) {
            if (parsed.tree) |t| ts.ts_tree_delete(t);
            return false;
        }
        s.in_flight = null;
        if (parsed.tree) |tree| {
            for (s.edits_since_job.items) |*edit| ts.ts_tree_edit(tree, edit);
            s.setTree(tree);
        }
        s.edits_since_job.clearRetainingCapacity();
        return true;
    }

    /// Takes back (and frees) a job that will never run, so the next `takeParseJob` hands
    /// out a fresh one instead of the document waiting forever.
    pub fn cancelParse(s: *DocumentSyntax, gpa: Allocator, job: ParseJob) void {
        var j = job;
        defer j.deinit(gpa);
        if (s.in_flight == job.generation) {
            s.in_flight = null;
            s.edits_since_job.clearRetainingCapacity();
            s.stale = true;
        }
    }

    /// Highlight spans for lines `[start_line, end_line)` (the viewport), one list per line,
    /// in byte columns of the line. Free with `freeLines`.
    pub fn highlightLines(s: *const DocumentSyntax, gpa: Allocator, rope: *const Rope, start_line: u32, end_line: u32) [][]SemanticSpan {
        const total_lines = rope.maxPoint().row + 1;
        const clamped_start = @min(start_line, total_lines);
        const clamped_end = @min(end_line, total_lines);
        const line_count = clamped_end -| clamped_start;
        const per_line = gpa.alloc(std.ArrayList(SemanticSpan), line_count) catch oom();
        defer gpa.free(per_line);
        @memset(per_line, .empty);

        collect: {
            if (line_count == 0 or !s.options.enabled or !s.options.highlight) break :collect;
            const lang = s.language orelse break :collect;
            const root = s.rootNode() orelse break :collect;
            const g = lang.grammar();
            const start_byte = rope.pointToOffset(.init(clamped_start, 0));
            const end_byte = if (clamped_end >= total_lines) rope.len() else rope.pointToOffset(.init(clamped_end, 0));

            var cursor: query_.QueryCursor = .init(gpa);
            defer cursor.deinit();
            cursor.setByteRange(start_byte, end_byte);
            var captures = cursor.captures(&g.query, root, .{ .rope = rope });
            while (captures.next()) |c| {
                const cap = c.capture();
                const kind = g.capture_kinds[cap.index] orelse continue;
                const s_byte = @max(cap.node.startByte(), start_byte);
                const e_byte = @min(cap.node.endByte(), end_byte);
                if (s_byte >= e_byte) continue;
                const s_pt = rope.offsetToPoint(s_byte);
                const e_pt = rope.offsetToPoint(e_byte);
                var row = s_pt.row;
                while (row <= e_pt.row) : (row += 1) {
                    if (row < clamped_start or row >= clamped_end) continue;
                    const line = lineContentRange(rope, row);
                    const line_len: u32 = @intCast(line.end - line.start);
                    const col_start = if (row == s_pt.row) @min(s_pt.column, line_len) else 0;
                    const col_end = if (row == e_pt.row) @min(e_pt.column, line_len) else line_len;
                    if (col_start < col_end) {
                        per_line[row - clamped_start].append(gpa, .{ .start_byte = col_start, .end_byte = col_end, .kind = kind }) catch oom();
                    }
                }
            }
        }

        const out = gpa.alloc([]SemanticSpan, line_count) catch oom();
        for (per_line, out) |*spans, *o| {
            normalizeLineSpans(gpa, spans);
            o.* = spans.toOwnedSlice(gpa) catch oom();
        }
        return out;
    }

    /// The range of a syntax text object (`mif`/`maf`, `mia`/`maa`, ...) at `byte_offset`.
    pub fn syntaxObjectRange(s: *const DocumentSyntax, rope: *const Rope, byte_offset: usize, kind: SyntaxNodeKind, scope: TextObjectScope) ?ByteRange {
        if (!s.options.enabled or !s.options.selection) return null;
        const lang = s.language orelse return null;
        const root = s.rootNode() orelse return null;
        const offset: u32 = @intCast(@min(byte_offset, rope.len()));
        var node = root.descendantForByteRange(offset, offset) orelse
            root.namedDescendantForByteRange(offset, offset) orelse return null;
        while (true) {
            if (isSyntaxKind(lang, node, kind)) return applyObjectScope(lang, rope, node, kind, scope);
            node = node.parent() orelse return null;
        }
    }

    /// The smallest enclosing named node strictly larger than `range`.
    pub fn expandSyntaxSelection(s: *const DocumentSyntax, range: ByteRange) ?ByteRange {
        if (!s.options.enabled or !s.options.selection) return null;
        const root = s.rootNode() orelse return null;
        var node = root.namedDescendantForByteRange(@intCast(range.start), @intCast(range.end)) orelse return null;
        while (true) {
            const nr = nodeRange(node);
            if (nr.start <= range.start and nr.end >= range.end and !eqlRange(nr, range)) return nr;
            node = node.parent() orelse return null;
        }
    }

    /// A named child node strictly smaller than `range`.
    pub fn shrinkSyntaxSelection(s: *const DocumentSyntax, range: ByteRange) ?ByteRange {
        if (!s.options.enabled or !s.options.selection) return null;
        const root = s.rootNode() orelse return null;
        var node = root.namedDescendantForByteRange(@intCast(range.start), @intCast(range.end)) orelse return null;
        while (true) {
            // The first strictly smaller named child.
            var i: u32 = 0;
            while (i < node.namedChildCount()) : (i += 1) {
                const cr = nodeRange(node.namedChild(i) orelse continue);
                if (cr.start >= range.start and cr.end <= range.end and !eqlRange(cr, range)) return cr;
            }
            // `node` itself is `range`: nothing inside it is smaller.
            if (eqlRange(nodeRange(node), range)) return null;
            node = node.parent() orelse return null;
        }
    }

    /// The `SyntaxProvider` the document's selection transforms use.
    pub fn provider(s: *const DocumentSyntax) command.SyntaxProvider {
        return .{ .ptr = s, .vtable = &provider_vtable };
    }

    const provider_vtable: command.SyntaxProvider.VTable = .{
        .syntaxObjectRange = struct {
            fn f(ptr: *const anyopaque, rope: *const Rope, byte_offset: usize, kind: SyntaxNodeKind, scope: TextObjectScope) ?ByteRange {
                return cast(ptr).syntaxObjectRange(rope, byte_offset, kind, scope);
            }
        }.f,
        .expandSyntaxSelection = struct {
            fn f(ptr: *const anyopaque, _: *const Rope, range: ByteRange) ?ByteRange {
                return cast(ptr).expandSyntaxSelection(range);
            }
        }.f,
        .shrinkSyntaxSelection = struct {
            fn f(ptr: *const anyopaque, _: *const Rope, range: ByteRange) ?ByteRange {
                return cast(ptr).shrinkSyntaxSelection(range);
            }
        }.f,
    };

    fn cast(ptr: *const anyopaque) *const DocumentSyntax {
        return @ptrCast(@alignCast(ptr));
    }
};

/// Frees what `highlightLines` returned.
pub fn freeLines(gpa: Allocator, lines: [][]SemanticSpan) void {
    for (lines) |l| gpa.free(l);
    gpa.free(lines);
}

fn nodeRange(n: ts.Node) ByteRange {
    return .{ .start = n.startByte(), .end = n.endByte() };
}

fn eqlRange(a: ByteRange, b: ByteRange) bool {
    return a.start == b.start and a.end == b.end;
}

const RopeInput = struct {
    rope: *const Rope,

    fn read(payload: ?*anyopaque, byte_index: u32, _: ts.Point, bytes_read: *u32) callconv(.c) [*]const u8 {
        const in: *const RopeInput = @ptrCast(@alignCast(payload.?));
        const total = in.rope.len();
        if (byte_index >= total) {
            bytes_read.* = 0;
            return "";
        }
        var chunks = in.rope.chunksInRange(byte_index, total);
        const chunk = chunks.next() orelse "";
        bytes_read.* = @intCast(chunk.len);
        return chunk.ptr;
    }
};

fn parseRope(parser: *ts.Parser, rope: *const Rope, old_tree: ?*const ts.Tree) ?*ts.Tree {
    var input: RopeInput = .{ .rope = rope };
    return ts.ts_parser_parse_with_options(parser, old_tree, .{
        .payload = &input,
        .read = RopeInput.read,
        .encoding = .utf8,
        .decode = null,
    }, .{});
}

fn toTsPoint(p: Point) ts.Point {
    return .{ .row = p.row, .column = p.column };
}

fn advancePointByRopeRange(start: Point, rope: *const Rope, range_start: usize, range_end: usize) Point {
    var row = start.row;
    var col = start.column;
    var chunks = rope.chunksInRange(range_start, range_end);
    while (chunks.next()) |chunk| {
        if (std.mem.lastIndexOfScalar(u8, chunk, '\n')) |last_nl| {
            row += @intCast(std.mem.count(u8, chunk, "\n"));
            col = @intCast(chunk.len - last_nl - 1);
        } else col += @intCast(chunk.len);
    }
    return .init(row, col);
}

/// Resolves overlapping captures on one line: at each point the last span covering it
/// wins (later captures are more specific), and adjacent pieces of one kind merge.
fn normalizeLineSpans(gpa: Allocator, spans: *std.ArrayList(SemanticSpan)) void {
    if (spans.items.len <= 1) return;
    var boundaries: std.ArrayList(u32) = .empty;
    defer boundaries.deinit(gpa);
    boundaries.ensureTotalCapacity(gpa, spans.items.len * 2) catch oom();
    for (spans.items) |s| boundaries.appendSliceAssumeCapacity(&.{ s.start_byte, s.end_byte });
    std.mem.sort(u32, boundaries.items, {}, std.sort.asc(u32));
    const unique = dedup(boundaries.items);

    var resolved: std.ArrayList(SemanticSpan) = .empty;
    resolved.ensureTotalCapacity(gpa, spans.items.len) catch oom();
    if (unique.len >= 2) for (unique[0 .. unique.len - 1], unique[1..]) |seg_start, seg_end| {
        if (seg_start >= seg_end) continue;
        const winner = for (0..spans.items.len) |k| {
            const s = spans.items[spans.items.len - 1 - k];
            if (s.start_byte <= seg_start and s.end_byte >= seg_end) break s;
        } else continue;
        if (resolved.items.len > 0) {
            const last = &resolved.items[resolved.items.len - 1];
            if (last.end_byte == seg_start and last.kind == winner.kind) {
                last.end_byte = seg_end;
                continue;
            }
        }
        resolved.append(gpa, .{ .start_byte = seg_start, .end_byte = seg_end, .kind = winner.kind }) catch oom();
    };
    spans.deinit(gpa);
    spans.* = resolved;
}

fn dedup(sorted: []u32) []u32 {
    if (sorted.len == 0) return sorted;
    var n: usize = 1;
    for (sorted[1..]) |v| if (v != sorted[n - 1]) {
        sorted[n] = v;
        n += 1;
    };
    return sorted[0..n];
}

fn kindIn(k: []const u8, options: []const []const u8) bool {
    for (options) |o| if (std.mem.eql(u8, k, o)) return true;
    return false;
}

fn parentKindIn(node: ts.Node, options: []const []const u8) bool {
    const p = node.parent() orelse return false;
    return kindIn(p.kind(), options);
}

fn isSyntaxKind(lang: LanguageId, node: ts.Node, kind: SyntaxNodeKind) bool {
    const k = node.kind();
    return switch (lang) {
        .rust => switch (kind) {
            .function => kindIn(k, &.{ "function_item", "closure_expression", "function_signature_item" }),
            .parameter => kindIn(k, &.{ "parameter", "self_parameter", "type_parameter", "lifetime_parameter" }) or
                (parentKindIn(node, &.{ "arguments", "closure_parameters" }) and node.isNamed()),
            .block => kindIn(k, &.{ "block", "match_block", "field_declaration_list", "enum_variant_list", "array_expression" }),
            .type => kindIn(k, &.{ "struct_item", "enum_item", "trait_item", "impl_item", "type_item", "union_item", "type_identifier", "generic_type", "scoped_type_identifier", "reference_type", "tuple_type" }),
            .statement => kindIn(k, &.{ "let_declaration", "expression_statement", "return_expression", "if_expression", "for_expression", "while_expression", "loop_expression", "match_expression", "use_declaration", "const_item", "static_item", "macro_invocation" }),
            .comment => kindIn(k, &.{ "line_comment", "block_comment" }),
        },
        .lua => switch (kind) {
            .function => kindIn(k, &.{ "function_declaration", "function_definition" }),
            .parameter => node.isNamed() and parentKindIn(node, &.{ "parameters", "arguments" }),
            .block => kindIn(k, &.{ "block", "table_constructor", "do_statement" }),
            .type => kindIn(k, &.{"table_constructor"}),
            .statement => kindIn(k, &.{ "variable_declaration", "assignment_statement", "return_statement", "if_statement", "for_statement", "while_statement", "repeat_statement", "do_statement", "function_call" }),
            .comment => kindIn(k, &.{"comment"}),
        },
        .python => switch (kind) {
            .function => kindIn(k, &.{ "function_definition", "lambda" }),
            .parameter => node.isNamed() and parentKindIn(node, &.{ "parameters", "argument_list" }),
            .block => kindIn(k, &.{ "block", "dictionary", "list", "tuple", "set" }),
            .type => kindIn(k, &.{"class_definition"}),
            .statement => kindIn(k, &.{ "expression_statement", "return_statement", "if_statement", "for_statement", "while_statement", "with_statement", "try_statement", "import_statement", "import_from_statement" }),
            .comment => kindIn(k, &.{"comment"}),
        },
        .toml => switch (kind) {
            .block => kindIn(k, &.{ "table", "table_array_element", "inline_table", "array" }),
            .statement => kindIn(k, &.{"pair"}),
            .parameter => node.isNamed() and parentKindIn(node, &.{"array"}),
            .comment => kindIn(k, &.{"comment"}),
            .function, .type => false,
        },
        .json => switch (kind) {
            .block => kindIn(k, &.{ "object", "array" }),
            .statement => kindIn(k, &.{"pair"}),
            .parameter => node.isNamed() and parentKindIn(node, &.{"array"}),
            .function, .type, .comment => false,
        },
        .zig => switch (kind) {
            .function => kindIn(k, &.{ "function_declaration", "function_signature" }),
            .parameter => node.isNamed() and parentKindIn(node, &.{"parameter_list"}),
            .block => kindIn(k, &.{ "block", "initializer_list", "struct_declaration", "enum_declaration", "union_declaration", "opaque_declaration" }),
            .type => kindIn(k, &.{ "struct_declaration", "enum_declaration", "union_declaration", "opaque_declaration", "error_union_expression", "type_identifier", "builtin_type" }),
            .statement => kindIn(k, &.{ "variable_declaration", "const_declaration", "return_expression", "if_statement", "for_statement", "while_statement", "switch_expression" }),
            .comment => kindIn(k, &.{"comment"}),
        },
        else => false,
    };
}

/// Whether the bytes of `[start, end)` are `want`.
fn bytesEql(rope: *const Rope, start: usize, end: usize, want: []const u8) bool {
    if (end - start != want.len) return false;
    var bytes = rope.bytesInRange(start, end);
    var i: usize = 0;
    while (bytes.next()) |slice| {
        if (!std.mem.eql(u8, slice, want[i .. i + slice.len])) return false;
        i += slice.len;
    }
    return true;
}

/// Whether the text of `range` starts with `prefix`.
fn rangeStartsWith(rope: *const Rope, range: ByteRange, prefix: []const u8) bool {
    return range.end - range.start >= prefix.len and bytesEql(rope, range.start, range.start + prefix.len, prefix);
}

/// Whether the text of `range` ends with `suffix`.
fn rangeEndsWith(rope: *const Rope, range: ByteRange, suffix: []const u8) bool {
    return range.end - range.start >= suffix.len and bytesEql(rope, range.end - suffix.len, range.end, suffix);
}

/// The offset of the last `byte` in `[start, end)`.
fn lastIndexOfByte(rope: *const Rope, start: usize, end: usize, byte: u8) ?usize {
    // Reversed, the slices come last first, each still in forward order.
    var bytes = rope.reversedBytesInRange(start, end);
    var slice_end = end;
    while (bytes.next()) |slice| {
        const slice_start = slice_end - slice.len;
        if (std.mem.lastIndexOfScalar(u8, slice, byte)) |i| return slice_start + i;
        slice_end = slice_start;
    }
    return null;
}

fn applyObjectScope(lang: LanguageId, rope: *const Rope, node: ts.Node, kind: SyntaxNodeKind, scope: TextObjectScope) ByteRange {
    const range = nodeRange(node);
    switch (kind) {
        .function => if (scope == .inside) {
            if (node.childByFieldName("body")) |body| return stripOuterDelimiters(rope, nodeRange(body), '{', '}');
            if (lang == .lua) {
                var i: u32 = 0;
                while (i < node.namedChildCount()) : (i += 1) {
                    const c = node.namedChild(i) orelse continue;
                    if (std.mem.eql(u8, c.kind(), "block")) return nodeRange(c);
                }
            }
        },
        .block => if (scope == .inside) {
            if (rangeStartsWith(rope, range, "{") and rangeEndsWith(rope, range, "}")) return stripOuterDelimiters(rope, range, '{', '}');
            if (rangeStartsWith(rope, range, "[") and rangeEndsWith(rope, range, "]")) return stripOuterDelimiters(rope, range, '[', ']');
        },
        .parameter => if (scope == .around) {
            // A comma and blanks after the parameter, read from the next two chunks.
            var chunks = rope.chunksInRange(range.end, rope.len());
            var after: usize = 0;
            var saw_comma = false;
            scan: for (0..2) |_| {
                const chunk = chunks.next() orelse break;
                for (chunk) |b| {
                    if (b == ',' and !saw_comma) {
                        saw_comma = true;
                    } else if (b != ' ' and b != '\t') break :scan;
                    after += 1;
                }
            }
            if (saw_comma) return .{ .start = range.start, .end = range.end + after };
            // Else the comma before it, back to its parent's start.
            if (node.parent()) |parent| {
                if (lastIndexOfByte(rope, parent.startByte(), range.start, ',')) |comma| {
                    return .{ .start = comma, .end = range.end };
                }
            }
        },
        .comment => if (scope == .inside) {
            for ([_][]const u8{ "///", "//!", "//", "--", "#" }) |prefix| {
                if (!rangeStartsWith(rope, range, prefix)) continue;
                const after_prefix = range.start + prefix.len;
                const lead_space = @intFromBool(rangeStartsWith(rope, .{ .start = after_prefix, .end = range.end }, " "));
                const inner_start = after_prefix + lead_space;
                return .{ .start = inner_start, .end = @max(range.end, inner_start) };
            }
            if (range.end - range.start >= 4 and rangeStartsWith(rope, range, "/*") and rangeEndsWith(rope, range, "*/")) {
                return .{ .start = range.start + 2, .end = range.end - 2 };
            }
        },
        .type, .statement => {},
    }
    return range;
}

fn stripOuterDelimiters(rope: *const Rope, range: ByteRange, open: u8, close: u8) ByteRange {
    if (range.end - range.start >= 2 and rangeStartsWith(rope, range, &.{open}) and rangeEndsWith(rope, range, &.{close})) {
        return .{ .start = range.start + 1, .end = range.end - 1 };
    }
    return range;
}
