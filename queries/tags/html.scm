((element
  (start_tag
    (attribute
      (attribute_name) @_attr
      [(quoted_attribute_value (attribute_value) @name)
       (attribute_value) @name])))
 @definition.constant
 (#eq? @_attr "id"))
((self_closing_tag
  (attribute
    (attribute_name) @_attr
    [(quoted_attribute_value (attribute_value) @name)
     (attribute_value) @name]))
 @definition.constant
 (#eq? @_attr "id"))
