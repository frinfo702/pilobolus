; Declarations at file or container level only: a `const` in a function body is local.
[
  (source_file (variable_declaration (identifier) @name
    [(struct_declaration) (enum_declaration) (union_declaration) (opaque_declaration)]) @definition.class)
  (struct_declaration (variable_declaration (identifier) @name
    [(struct_declaration) (enum_declaration) (union_declaration) (opaque_declaration)]) @definition.class)
  (union_declaration (variable_declaration (identifier) @name
    [(struct_declaration) (enum_declaration) (union_declaration) (opaque_declaration)]) @definition.class)
  (enum_declaration (variable_declaration (identifier) @name
    [(struct_declaration) (enum_declaration) (union_declaration) (opaque_declaration)]) @definition.class)
  (opaque_declaration (variable_declaration (identifier) @name
    [(struct_declaration) (enum_declaration) (union_declaration) (opaque_declaration)]) @definition.class)
]
[
  (source_file (variable_declaration (identifier) @name) @definition.constant)
  (struct_declaration (variable_declaration (identifier) @name) @definition.constant)
  (union_declaration (variable_declaration (identifier) @name) @definition.constant)
  (enum_declaration (variable_declaration (identifier) @name) @definition.constant)
  (opaque_declaration (variable_declaration (identifier) @name) @definition.constant)
]
(function_declaration name: (identifier) @name) @definition.function
(container_field name: (identifier) @name) @definition.constant
(test_declaration (string (string_content) @name)) @definition.function
(call_expression function: (identifier) @name) @reference.call
(call_expression function: (field_expression member: (identifier) @name)) @reference.call
