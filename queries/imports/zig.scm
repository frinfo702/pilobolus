; A file path is relative to the importing file; anything else (`std`, a package) is a name.
((builtin_function
  (builtin_identifier) @_fn
  (arguments (string (string_content) @import.relative)))
 (#eq? @_fn "@import")
 (#match? @import.relative "\\.(zig|zon)$"))
((builtin_function
  (builtin_identifier) @_fn
  (arguments (string (string_content) @import)))
 (#eq? @_fn "@import")
 (#not-match? @import "\\.(zig|zon)$"))
