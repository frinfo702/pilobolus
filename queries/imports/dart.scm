((uri (string_literal
  [(string_literal_single_quotes (template_chars_single_single) @import.relative)
   (string_literal_double_quotes (template_chars_double_single) @import.relative)]))
 (#match? @import.relative "^\\.{1,2}/"))
((uri (string_literal
  [(string_literal_single_quotes (template_chars_single_single) @import)
   (string_literal_double_quotes (template_chars_double_single) @import)]))
 (#not-match? @import "^\\.{1,2}/"))
