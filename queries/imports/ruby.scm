((call
  method: (identifier) @_fn
  arguments: (argument_list . (string (string_content) @import)))
 (#eq? @_fn "require"))
((call
  method: (identifier) @_fn
  arguments: (argument_list . (string (string_content) @import.relative)))
 (#any-of? @_fn "require_relative" "load"))
