; As in HTML, a URL with a scheme or a leading `/` does not name a file next to the sheet.
((import_statement (string_value (string_content) @import.relative))
 (#not-match? @import.relative "^([a-zA-Z][a-zA-Z0-9+.-]*:|/)"))
((import_statement
  (call_expression (arguments (string_value (string_content) @import.relative))))
 (#not-match? @import.relative "^([a-zA-Z][a-zA-Z0-9+.-]*:|/)"))
