((import_statement
  source: (string (string_fragment) @import.relative))
 (#match? @import.relative "^\\.{1,2}/"))
((import_statement
  source: (string (string_fragment) @import))
 (#not-match? @import "^\\.{1,2}/"))
((export_statement
  source: (string (string_fragment) @import.relative))
 (#match? @import.relative "^\\.{1,2}/"))
((export_statement
  source: (string (string_fragment) @import))
 (#not-match? @import "^\\.{1,2}/"))
((call_expression
  function: (identifier) @_fn
  arguments: (arguments . (string (string_fragment) @import.relative)))
 (#eq? @_fn "require")
 (#match? @import.relative "^\\.{1,2}/"))
((call_expression
  function: (identifier) @_fn
  arguments: (arguments . (string (string_fragment) @import)))
 (#eq? @_fn "require")
 (#not-match? @import "^\\.{1,2}/"))
((call_expression
  function: (import)
  arguments: (arguments . (string (string_fragment) @import.relative)))
 (#match? @import.relative "^\\.{1,2}/"))
((call_expression
  function: (import)
  arguments: (arguments . (string (string_fragment) @import)))
 (#not-match? @import "^\\.{1,2}/"))
