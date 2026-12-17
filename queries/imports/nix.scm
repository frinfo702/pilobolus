((apply_expression
  function: (variable_expression name: (identifier) @_fn)
  argument: (path_expression (path_fragment) @import.relative))
 (#eq? @_fn "import"))
((apply_expression
  function: (select_expression
    expression: (variable_expression name: (identifier) @_ns)
    attrpath: (attrpath attr: (identifier) @_fn))
  argument: (path_expression (path_fragment) @import.relative))
 (#eq? @_ns "builtins")
 (#eq? @_fn "import"))
