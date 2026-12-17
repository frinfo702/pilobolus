((command
  name: (command_name) @_cmd
  argument: (word) @import.relative)
 (#match? @_cmd "^(source|\\.)$")
 (#match? @import.relative "^\\.{1,2}/"))
((command
  name: (command_name) @_cmd
  argument: (word) @import)
 (#match? @_cmd "^(source|\\.)$")
 (#not-match? @import "^\\.{1,2}/"))
; A quoted path (`source "./lib/util.sh"`) is a string, not a word; only one with no
; expansion in it names a file.
((command
  name: (command_name) @_cmd
  argument: (string . (string_content) @import.relative .))
 (#match? @_cmd "^(source|\\.)$")
 (#match? @import.relative "^\\.{1,2}/"))
((command
  name: (command_name) @_cmd
  argument: (string . (string_content) @import .))
 (#match? @_cmd "^(source|\\.)$")
 (#not-match? @import "^\\.{1,2}/"))
