; A URL with a scheme (`https:`, `data:`), protocol-relative (`//`) or site-absolute (`/`)
; does not name a file next to the page.
((script_element
  (start_tag
    (attribute
      (attribute_name) @_attr
      [(quoted_attribute_value (attribute_value) @import.relative)
       (attribute_value) @import.relative])))
 (#eq? @_attr "src")
 (#not-match? @import.relative "^([a-zA-Z][a-zA-Z0-9+.-]*:|/)"))
((element
  (start_tag
    (tag_name) @_tag
    (attribute
      (attribute_name) @_attr
      [(quoted_attribute_value (attribute_value) @import.relative)
       (attribute_value) @import.relative])))
 (#eq? @_tag "link")
 (#eq? @_attr "href")
 (#not-match? @import.relative "^([a-zA-Z][a-zA-Z0-9+.-]*:|/)"))
