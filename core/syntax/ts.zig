//! Bindings for the part of tree-sitter's C API (`tree_sitter/api.h`, 0.25) the port uses,
//! and the grammars `build.zig` links. Declared by hand, from the header of the version
//! `build.zig.zon` pins.

const std = @import("std");

pub const Language = opaque {};
pub const Parser = opaque {};
pub const Tree = opaque {};
pub const Query = opaque {};
pub const QueryCursor = opaque {};

pub const Point = extern struct {
    row: u32,
    column: u32,
};

pub const InputEdit = extern struct {
    start_byte: u32,
    old_end_byte: u32,
    new_end_byte: u32,
    start_point: Point,
    old_end_point: Point,
    new_end_point: Point,
};

pub const InputEncoding = enum(c_uint) { utf8, utf16le, utf16be, custom };

/// Where a parse reads its text: `read` returns the text at `byte_index`, any length, and
/// none (length 0) at the end.
pub const Input = extern struct {
    payload: ?*anyopaque,
    read: *const fn (payload: ?*anyopaque, byte_index: u32, position: Point, bytes_read: *u32) callconv(.c) [*]const u8,
    encoding: InputEncoding,
    decode: ?*const fn (string: [*]const u8, length: u32, code_point: *i32) callconv(.c) u32,
};

pub const ParseState = extern struct {
    payload: ?*anyopaque,
    current_byte_offset: u32,
    has_error: bool,
};

pub const ParseOptions = extern struct {
    payload: ?*anyopaque = null,
    progress_callback: ?*const fn (state: *ParseState) callconv(.c) bool = null,
};

/// A node of a tree: a plain value, valid while its tree is unchanged. The null node (what
/// the C API returns for "none") becomes `null` in the methods below.
pub const Node = extern struct {
    context: [4]u32,
    id: ?*const anyopaque,
    tree: ?*const Tree,

    fn orNull(n: Node) ?Node {
        return if (ts_node_is_null(n)) null else n;
    }

    pub fn startByte(n: Node) u32 {
        return ts_node_start_byte(n);
    }

    pub fn endByte(n: Node) u32 {
        return ts_node_end_byte(n);
    }

    pub fn startPoint(n: Node) Point {
        return ts_node_start_point(n);
    }

    pub fn endPoint(n: Node) Point {
        return ts_node_end_point(n);
    }

    /// The node's type name (`"function_item"`), as the grammar spells it.
    pub fn kind(n: Node) [:0]const u8 {
        return std.mem.span(ts_node_type(n));
    }

    pub fn isNamed(n: Node) bool {
        return ts_node_is_named(n);
    }

    pub fn parent(n: Node) ?Node {
        return orNull(ts_node_parent(n));
    }

    pub fn child(n: Node, index: u32) ?Node {
        return orNull(ts_node_child(n, index));
    }

    pub fn childCount(n: Node) u32 {
        return ts_node_child_count(n);
    }

    pub fn namedChild(n: Node, index: u32) ?Node {
        return orNull(ts_node_named_child(n, index));
    }

    pub fn namedChildCount(n: Node) u32 {
        return ts_node_named_child_count(n);
    }

    pub fn childByFieldName(n: Node, name: []const u8) ?Node {
        return orNull(ts_node_child_by_field_name(n, name.ptr, @intCast(name.len)));
    }

    pub fn descendantForByteRange(n: Node, start: u32, end: u32) ?Node {
        return orNull(ts_node_descendant_for_byte_range(n, start, end));
    }

    pub fn namedDescendantForByteRange(n: Node, start: u32, end: u32) ?Node {
        return orNull(ts_node_named_descendant_for_byte_range(n, start, end));
    }
};

pub const QueryCapture = extern struct {
    node: Node,
    index: u32,
};

pub const QueryMatch = extern struct {
    id: u32,
    pattern_index: u16,
    capture_count: u16,
    captures: [*]const QueryCapture,

    pub fn items(m: *const QueryMatch) []const QueryCapture {
        return m.captures[0..m.capture_count];
    }
};

pub const QueryPredicateStepType = enum(c_uint) { done, capture, string };

pub const QueryPredicateStep = extern struct {
    type: QueryPredicateStepType,
    value_id: u32,
};

pub const QueryError = enum(c_uint) { none, syntax, node_type, field, capture, structure, language };

pub extern fn ts_parser_new() ?*Parser;
pub extern fn ts_parser_delete(self: *Parser) void;
pub extern fn ts_parser_set_language(self: *Parser, language: *const Language) bool;
pub extern fn ts_parser_parse_with_options(self: *Parser, old_tree: ?*const Tree, input: Input, options: ParseOptions) ?*Tree;

pub extern fn ts_tree_copy(self: *const Tree) ?*Tree;
pub extern fn ts_parser_parse_string(self: *Parser, old_tree: ?*const Tree, string: [*]const u8, length: u32) ?*Tree;
pub extern fn ts_tree_delete(self: *Tree) void;
pub extern fn ts_tree_root_node(self: *const Tree) Node;
pub extern fn ts_tree_edit(self: *Tree, edit: *const InputEdit) void;

pub extern fn ts_node_start_byte(self: Node) u32;
pub extern fn ts_node_end_byte(self: Node) u32;
pub extern fn ts_node_start_point(self: Node) Point;
pub extern fn ts_node_end_point(self: Node) Point;
pub extern fn ts_node_type(self: Node) [*:0]const u8;
pub extern fn ts_node_is_null(self: Node) bool;
pub extern fn ts_node_is_named(self: Node) bool;
pub extern fn ts_node_parent(self: Node) Node;
pub extern fn ts_node_child(self: Node, child_index: u32) Node;
pub extern fn ts_node_child_count(self: Node) u32;
pub extern fn ts_node_named_child(self: Node, child_index: u32) Node;
pub extern fn ts_node_named_child_count(self: Node) u32;
pub extern fn ts_node_child_by_field_name(self: Node, name: [*]const u8, name_length: u32) Node;
pub extern fn ts_node_descendant_for_byte_range(self: Node, start: u32, end: u32) Node;
pub extern fn ts_node_named_descendant_for_byte_range(self: Node, start: u32, end: u32) Node;

pub extern fn ts_query_new(language: *const Language, source: [*]const u8, source_len: u32, error_offset: *u32, error_type: *QueryError) ?*Query;
pub extern fn ts_query_delete(self: *Query) void;
pub extern fn ts_query_pattern_count(self: *const Query) u32;
pub extern fn ts_query_capture_count(self: *const Query) u32;
pub extern fn ts_query_capture_name_for_id(self: *const Query, index: u32, length: *u32) [*]const u8;
pub extern fn ts_query_string_value_for_id(self: *const Query, index: u32, length: *u32) [*]const u8;
pub extern fn ts_query_predicates_for_pattern(self: *const Query, pattern_index: u32, step_count: *u32) [*]const QueryPredicateStep;

pub extern fn ts_query_cursor_new() ?*QueryCursor;
pub extern fn ts_query_cursor_delete(self: *QueryCursor) void;
pub extern fn ts_query_cursor_exec(self: *QueryCursor, query: *const Query, node: Node) void;
pub extern fn ts_query_cursor_set_byte_range(self: *QueryCursor, start_byte: u32, end_byte: u32) bool;
pub extern fn ts_query_cursor_next_capture(self: *QueryCursor, match: *QueryMatch, capture_index: *u32) bool;
pub extern fn ts_query_cursor_next_match(self: *QueryCursor, match: *QueryMatch) bool;
pub extern fn ts_query_cursor_remove_match(self: *QueryCursor, match_id: u32) void;

pub extern fn tree_sitter_rust() *const Language;
pub extern fn tree_sitter_lua() *const Language;
pub extern fn tree_sitter_toml() *const Language;
pub extern fn tree_sitter_json() *const Language;
pub extern fn tree_sitter_python() *const Language;
pub extern fn tree_sitter_zig() *const Language;
pub extern fn tree_sitter_javascript() *const Language;
pub extern fn tree_sitter_typescript() *const Language;
pub extern fn tree_sitter_tsx() *const Language;
pub extern fn tree_sitter_go() *const Language;
pub extern fn tree_sitter_c() *const Language;
pub extern fn tree_sitter_cpp() *const Language;
pub extern fn tree_sitter_java() *const Language;
pub extern fn tree_sitter_bash() *const Language;
pub extern fn tree_sitter_html() *const Language;
pub extern fn tree_sitter_css() *const Language;
pub extern fn tree_sitter_yaml() *const Language;
pub extern fn tree_sitter_ruby() *const Language;
pub extern fn tree_sitter_c_sharp() *const Language;
pub extern fn tree_sitter_kotlin() *const Language;
pub extern fn tree_sitter_swift() *const Language;
pub extern fn tree_sitter_php() *const Language;
pub extern fn tree_sitter_nix() *const Language;
pub extern fn tree_sitter_scala() *const Language;
pub extern fn tree_sitter_dart() *const Language;
pub extern fn tree_sitter_r() *const Language;
pub extern fn tree_sitter_haskell() *const Language;
pub extern fn tree_sitter_elixir() *const Language;
pub extern fn tree_sitter_markdown() *const Language;
pub extern fn tree_sitter_typst() *const Language;
pub extern fn tree_sitter_containerfile() *const Language;
pub extern fn tree_sitter_ocaml() *const Language;
pub extern fn tree_sitter_ocaml_interface() *const Language;
pub extern fn tree_sitter_clojure_orchard() *const Language;
pub extern fn tree_sitter_cmake() *const Language;
pub extern fn tree_sitter_svelte() *const Language;
pub extern fn tree_sitter_proto() *const Language;
