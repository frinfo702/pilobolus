(function_definition name: (word) @name) @definition.function
; Top-level assignments only: those in a function body or a loop are local.
(program (variable_assignment name: (variable_name) @name) @definition.constant)
(program (declaration_command (variable_assignment name: (variable_name) @name) @definition.constant))
(command name: (command_name) @name) @reference.call
