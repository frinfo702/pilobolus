(table (bare_key) @name) @definition.module
(table (dotted_key) @name) @definition.module
(table_array_element (bare_key) @name) @definition.module
(table_array_element (dotted_key) @name) @definition.module
; Top-level keys only, as for JSON and YAML: a lockfile's tables hold thousands of keys.
(document (pair (bare_key) @name) @definition.constant)
(document (pair (quoted_key) @name) @definition.constant)
(document (pair (dotted_key) @name) @definition.constant)
