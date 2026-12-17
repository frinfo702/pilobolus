((call
  function: (identifier) @_fn
  arguments: (arguments (argument value: (identifier) @import)))
 (#any-of? @_fn "library" "require"))
((call
  function: (identifier) @_fn
  arguments: (arguments (argument value: (string (string_content) @import))))
 (#any-of? @_fn "library" "require"))
((call
  function: (identifier) @_fn
  arguments: (arguments (argument value: (string (string_content) @import.relative))))
 (#any-of? @_fn "source" "sys.source"))
