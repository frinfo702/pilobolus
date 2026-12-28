# API coverage

Comparison of Neovim and Helix (Steel) extension APIs against the [Plugin API](plugins.md). APIs specific to one editor's language runtime (Vimscript, RPC, Lua utilities, Steel runtime, Helix built-in commands) are excluded.

- [x] Supported
- [~] Partial — subset supported, requires combining host calls, or static `init.lua` setting
- [ ] Missing

## Neovim

Version: v0.13.0

### Buffers

- [x] `nvim_get_current_buf` — editor.get_active_view → document_id
- [ ] `nvim_list_bufs`
- [~] `nvim_set_current_buf` — editor.open_file, by path only
- [~] `nvim_create_buf` — editor.open_virtual_buffer; always shown
- [x] `nvim_buf_get_lines` — editor.get_buffer_text with start_line/end_line
- [~] `nvim_buf_get_text` — editor.get_buffer_text; whole lines only
- [x] `nvim_buf_set_text` — editor.apply_edits
- [~] `nvim_buf_set_lines` — editor.apply_edits over a line range
- [~] `nvim_buf_line_count` — count lines from editor.get_buffer_text
- [ ] `nvim_buf_get_offset`
- [~] `nvim_buf_get_name` — editor.get_active_view → path; active view only
- [ ] `nvim_buf_set_name`
- [ ] `nvim_buf_is_valid`, `nvim_buf_is_loaded`
- [ ] `nvim_buf_delete`
- [ ] `nvim_buf_get_changedtick`
- [ ] `nvim_buf_attach`, `nvim_buf_detach`
- [~] `nvim_get_current_line` — editor.get_active_view + editor.get_buffer_text
- [~] `nvim_set_current_line`, `nvim_del_current_line` — editor.apply_edits
- [~] `nvim_paste`, `nvim_put` — editor.apply_edits at the cursor

### Windows and cursor

- [x] `nvim_get_current_win` — editor.get_active_view → view_id
- [ ] `nvim_list_wins`
- [ ] `nvim_set_current_win`
- [x] `nvim_win_get_buf` — editor.get_active_view({view_id}) → document_id
- [~] `nvim_win_set_buf` — editor.open_file, by path only
- [x] `nvim_win_get_cursor` — editor.get_active_view → line, column_byte
- [x] `nvim_win_set_cursor` — editor.set_cursor
- [~] `nvim_open_win` — ui.show_popup; splits and floats as other clients (`pb --beside`, `pb --float-of`)
- [~] `nvim_win_close`, `nvim_win_hide` — ui.close_popup; popups only
- [ ] `nvim_win_set_config`, `nvim_win_get_config`
- [ ] `nvim_win_get_height`, `nvim_win_get_width`, `nvim_win_get_position`, `nvim_win_text_height`, `nvim_win_resize`
- [ ] `nvim_win_is_valid`, `nvim_win_get_number`

### Commands

- [~] `nvim_create_user_command` — ui.register_command + command event; one string argument
- [ ] `nvim_del_user_command`
- [ ] `nvim_buf_create_user_command`, `nvim_buf_del_user_command`
- [ ] `nvim_get_commands`, `nvim_buf_get_commands`
- [ ] `nvim_cmd`, `nvim_command`, `vim.cmd`

### Keymaps and input

- [~] `vim.keymap.set`, `nvim_set_keymap` — ui.register_keymap in pb_init and keymap in init.lua; static
- [ ] `nvim_buf_set_keymap`
- [ ] `vim.keymap.del`, `nvim_del_keymap`, `nvim_buf_del_keymap`
- [ ] `nvim_get_keymap`, `nvim_buf_get_keymap`
- [ ] `nvim_feedkeys`, `nvim_input`
- [ ] `vim.on_key`
- [ ] `nvim_get_mode`

### Autocommands

- [~] `nvim_create_autocmd` — backend.watch_documents (document_changed, document_closed) plus command, picker_select, surface_open (picker, popup, image, split), image_closed and virtual_buffer_closed events
- [ ] `nvim_del_autocmd`, `nvim_clear_autocmds`, `nvim_get_autocmds`
- [ ] `nvim_exec_autocmds`
- [ ] `nvim_create_augroup`, `nvim_del_augroup_by_id`, `nvim_del_augroup_by_name`

### Messages and UI

- [x] `vim.notify` — ui.post_message
- [~] `vim.notify_once` — ui.post_message; dedupe in the plugin
- [x] `nvim_echo` — ui.set_status / ui.post_message / ui.set_indicator
- [~] `vim.log.new` — ui.post_message with level "log"
- [x] `vim.ui.select` — ui.open_picker + picker_select event
- [ ] `vim.ui.input`
- [ ] `vim.ui.open`
- [ ] `vim.ui.progress_status`
- [~] `vim.ui.img.set`, `vim.ui.img.get`, `vim.ui.img.del` — ui.show_image / ui.close_image and inline images in editor.set_block

### Highlights and decorations

- [~] `nvim_set_hl` — theme in init.lua; static
- [ ] `nvim_get_hl`
- [ ] `nvim_create_namespace`, `nvim_get_namespaces`
- [ ] `nvim_buf_set_extmark`
- [ ] `nvim_buf_get_extmarks`, `nvim_buf_get_extmark_by_id`, `nvim_buf_del_extmark`, `nvim_buf_clear_namespace`
- [ ] `nvim_set_decoration_provider`
- [ ] `vim.hl.range`

### Options

- [~] `nvim_set_option_value` — editor / ui / syntax in init.lua; static
- [ ] `nvim_get_option_value`

### Filetypes

- [~] `vim.filetype.add` — backend.register_language; extensions and filenames, in pb_init
- [ ] `vim.filetype.match`

### Processes and network

- [x] `vim.system` — backend.exec (sync) and backend.spawn (async); allow-listed commands
- [~] `SystemObj:wait` — backend.exec returns when the command exits; backend.spawn emits process_exit
- [~] `SystemObj:kill`, `SystemObj:write`, `SystemObj:close`, `SystemObj:is_closing` — backend.process_kill and backend.process_write
- [ ] `vim.net.request`
- [ ] `nvim_set_current_dir`

### Timers

- [ ] `vim.defer_fn`

### Diagnostics

- [~] `vim.diagnostic.set` — backend.set_diagnostics; replaces all diagnostics for the file
- [~] `vim.diagnostic.reset` — backend.set_diagnostics with no items
- [ ] `vim.diagnostic.get`, `vim.diagnostic.count`
- [~] `vim.diagnostic.config` — theme.diagnostic_text in init.lua; static
- [ ] `vim.diagnostic.enable`, `vim.diagnostic.is_enabled`, `vim.diagnostic.hide`, `vim.diagnostic.show`
- [ ] `vim.diagnostic.get_namespace`, `vim.diagnostic.get_namespaces`
- [ ] `vim.diagnostic.get_next`, `vim.diagnostic.get_prev`, `vim.diagnostic.jump`
- [~] `vim.diagnostic.open_float` — ui.show_popup
- [ ] `vim.diagnostic.status`

### LSP clients

- [~] `vim.lsp.config` — backend.register_lsp / register_lsp_tool in pb_init, lsp in init.lua
- [~] `vim.lsp.enable` — lsp.servers in init.lua; static
- [~] `vim.lsp.start` — backend.register_lsp in pb_init
- [ ] `vim.lsp.is_enabled`, `vim.lsp.get_configs`
- [ ] `vim.lsp.get_clients`, `vim.lsp.get_client_by_id`
- [ ] `vim.lsp.buf_attach_client`, `vim.lsp.buf_detach_client`, `vim.lsp.buf_is_attached`
- [~] `vim.lsp.buf_request_sync`, `Client:request`, `Client:request_sync` — backend.lsp_request; synchronous, one server per path
- [ ] `vim.lsp.buf_request_all`
- [ ] `vim.lsp.buf_notify`, `Client:notify`
- [ ] `Client:cancel_request`
- [ ] `Client:stop`, `Client:is_stopped`
- [ ] `Client:supports_method`
- [~] `Client:exec_cmd` — backend.lsp_request with workspace/executeCommand
- [ ] `vim.lsp.status`

### LSP features

- [~] `vim.lsp.buf.hover`, `vim.lsp.buf.signature_help` — backend.lsp_request + ui.show_popup; plain text
- [~] `vim.lsp.buf.definition`, `vim.lsp.buf.declaration`, `vim.lsp.buf.implementation`, `vim.lsp.buf.type_definition` — backend.lsp_request + editor.open_file
- [~] `vim.lsp.buf.references`, `vim.lsp.buf.document_symbol`, `vim.lsp.buf.workspace_symbol` — backend.lsp_request + ui.open_picker
- [~] `vim.lsp.buf.incoming_calls`, `vim.lsp.buf.outgoing_calls`, `vim.lsp.buf.typehierarchy` — backend.lsp_request + ui.open_picker
- [~] `vim.lsp.buf.format` — backend.lsp_request + editor.apply_edits
- [~] `vim.lsp.buf.rename`, `vim.lsp.buf.code_action` — backend.lsp_request + editor.apply_edits; open documents only
- [ ] `vim.lsp.buf.document_highlight`, `vim.lsp.buf.clear_references`
- [ ] `vim.lsp.buf.selection_range`
- [ ] `vim.lsp.buf.add_workspace_folder`, `vim.lsp.buf.remove_workspace_folder`, `vim.lsp.buf.list_workspace_folders`
- [~] `vim.lsp.buf.workspace_diagnostics` — backend.lsp_request + backend.set_diagnostics
- [ ] `vim.lsp.completion.enable`, `vim.lsp.completion.get`
- [ ] `vim.lsp.inlay_hint.enable`, `vim.lsp.inlay_hint.get`, `vim.lsp.inlay_hint.is_enabled`
- [ ] `vim.lsp.inline_completion.enable`, `vim.lsp.inline_completion.get`, `vim.lsp.inline_completion.is_enabled`, `vim.lsp.inline_completion.select`
- [ ] `vim.lsp.codelens.enable`, `vim.lsp.codelens.get`, `vim.lsp.codelens.is_enabled`, `vim.lsp.codelens.run`
- [ ] `vim.lsp.document_color.enable`, `vim.lsp.document_color.is_enabled`, `vim.lsp.document_color.color_presentation`
- [ ] `vim.lsp.linked_editing_range.enable`
- [ ] `vim.lsp.on_type_formatting.enable`
- [ ] `vim.lsp.semantic_tokens.enable`, `vim.lsp.semantic_tokens.is_enabled`, `vim.lsp.semantic_tokens.force_refresh`, `vim.lsp.semantic_tokens.get_at_pos`, `vim.lsp.semantic_tokens.highlight_token`
- [~] `vim.lsp.util.apply_text_edits`, `vim.lsp.util.apply_text_document_edit` — editor.apply_edits; convert LSP positions in the plugin
- [~] `vim.lsp.util.apply_workspace_edit` — editor.apply_edits; open documents only
- [~] `vim.lsp.util.open_floating_preview` — ui.show_popup; plain text
- [~] `vim.lsp.util.show_document` — editor.open_file

### Tree-sitter

- [ ] `vim.treesitter.get_parser`, `vim.treesitter.get_string_parser`
- [ ] `vim.treesitter.get_node`, `vim.treesitter.get_node_range`, `vim.treesitter.get_node_text`, `vim.treesitter.get_range`
- [ ] `vim.treesitter.is_ancestor`, `vim.treesitter.is_in_node_range`, `vim.treesitter.node_contains`
- [ ] `vim.treesitter.get_captures`, `vim.treesitter.get_captures_at_cursor`
- [ ] `vim.treesitter.query.parse`, `vim.treesitter.query.get`, `vim.treesitter.query.set`
- [ ] `vim.treesitter.query.add_directive`, `vim.treesitter.query.add_predicate`
- [ ] `vim.treesitter.language.add`, `vim.treesitter.language.register`
- [ ] `vim.treesitter.language.get_lang`, `vim.treesitter.language.get_filetypes`, `vim.treesitter.language.inspect`
- [~] `vim.treesitter.start`, `vim.treesitter.stop` — syntax.highlight in init.lua; global, static
- [ ] `vim.treesitter.select`
- [ ] LanguageTree:*: `LanguageTree:children`, `LanguageTree:contains`, `LanguageTree:destroy`, `LanguageTree:for_each_tree`, `LanguageTree:included_regions`, `LanguageTree:invalidate`, `LanguageTree:is_valid`, `LanguageTree:lang`, `LanguageTree:language_for_range`, `LanguageTree:named_node_for_range`, `LanguageTree:node_for_range`, `LanguageTree:parent`, `LanguageTree:parse`, `LanguageTree:register_cbs`, `LanguageTree:source`, `LanguageTree:tree_for_range`, `LanguageTree:trees`
- [ ] TSTree:*: `TSTree:copy`, `TSTree:root`
- [ ] TSNode:*: `TSNode:byte_length`, `TSNode:child`, `TSNode:child_count`, `TSNode:child_with_descendant`, `TSNode:descendant_for_range`, `TSNode:end_`, `TSNode:equal`, `TSNode:extra`, `TSNode:field`, `TSNode:has_changes`, `TSNode:has_error`, `TSNode:id`, `TSNode:iter_children`, `TSNode:missing`, `TSNode:named`, `TSNode:named_child`, `TSNode:named_child_count`, `TSNode:named_children`, `TSNode:named_descendant_for_range`, `TSNode:next_named_sibling`, `TSNode:next_sibling`, `TSNode:parent`, `TSNode:prev_named_sibling`, `TSNode:prev_sibling`, `TSNode:range`, `TSNode:sexpr`, `TSNode:start`, `TSNode:symbol`, `TSNode:tree`, `TSNode:type`
- [ ] Query:*: `Query:iter_captures`, `Query:iter_matches`, `TSQuery:disable_capture`, `TSQuery:disable_pattern`

### Snippets

- [ ] vim.snippet.*: `vim.snippet.expand`, `vim.snippet.jump`, `vim.snippet.active`, `vim.snippet.stop`

## Helix (Steel)

Version: steel-event-system @ 6be323a

### Documents and text

- [x] `editor->doc-id` — editor.get_active_view → document_id
- [x] `editor->text` — editor.get_buffer_text; a string, not a rope
- [ ] `editor-all-documents`, `editor-doc-exists?`
- [~] `editor-document->path`, `cx->current-file` — editor.get_active_view → path; active view only
- [~] `editor-document->language` — editor.get_active_view → language; active view only
- [ ] `editor-document-dirty?`, `editor-document-last-saved`
- [ ] `editor-document-reload`
- [~] `set-scratch-buffer-name!` — editor.open_virtual_buffer title, at creation
- [ ] `set-buffer-uri!`
- [~] `insert_char`, `insert_string` — editor.apply_edits at the cursor
- [ ] `helix-find-workspace`, `find-workspace`, `get-helix-cwd`

### Views and cursor

- [x] `editor-focus` — editor.get_active_view → view_id
- [x] `cursor-position`, `hx.cx->pos`, `get-current-line-number`, `get-current-column-number`, `get-current-line-character` — editor.get_active_view → line, column_byte
- [ ] `current-cursor`, `cx->cursor`
- [ ] `editor-focused-buffer-area`
- [~] `editor-switch!`, `load-buffer!`, `Action/Load`, `Action/Replace`, `Action/HorizontalSplit`, `Action/VerticalSplit` — editor.open_file in the current view; no splits
- [ ] `editor-set-focus!`, `editor-doc-in-view?`
- [ ] `move-window-far-left`, `move-window-far-right`

### Selections

- [ ] `current_selection`, `current-selection-object`, `selection->primary-index`, `selection->primary-range`, `selection->ranges`
- [ ] `current-selection->string`, `current-highlighted-text!`
- [ ] `set-current-selection-object!`, `push-range-to-selection!`, `set-current-selection-primary-index!`, `remove-current-selection-range!`
- [ ] `range`, `range-anchor`, `range-head`, `range->from`, `range->to`, `range->span`, `range->selection`
- [ ] `regex-selection`
- [ ] `replace-selection-with`

### Modes and registers

- [ ] `editor-mode`, `editor-set-mode!`
- [ ] `selected-register!`, `register->value`

### Commands

- [~] provided functions as commands: `provide` — ui.register_command + command event; one string argument
- [ ] call static commands: `static.scm` — 313 functions, e.g. move_char_left
- [ ] call typable commands: `commands.scm` — 91 functions, e.g. write, open

### Keymaps

- [~] `keymap`, `add-global-keybinding`, `set-keybindings!`, `keybindings` — keymap in init.lua; static, command lines only
- [ ] `set-global-buffer-or-extension-keymap`
- [ ] `query-global-keymap`, `query-keymap`

### Hooks

- [~] `register-hook!`, `register-hook` — backend.watch_documents (document_changed, document_closed) plus command, picker_select, surface_open (picker, popup, image, split), image_closed and virtual_buffer_closed events
- [ ] `on-mode-switch`, `mode-switch-old`, `mode-switch-new`
- [ ] `post-insert-char`
- [ ] `post-command`
- [ ] `selection-did-change`
- [ ] `document-opened`
- [ ] `document-changed`
- [ ] `document-saved`
- [ ] `document-closed`, `doc-closed-id`, `doc-closed-language`, `doc-closed-text`, `doc-closed-path`
- [ ] `document-focus-lost`
- [ ] `terminal-focus-gained`, `terminal-focus-lost`

### Messages and UI

- [x] `set-status!` — ui.set_status
- [x] `set-warning!`, `set-error!` — ui.post_message
- [~] `log::info!`, `log::debug!`, `log::warn!`, `log::error!`, `log::info`, `log::debug`, `log::warn`, `log::error` — ui.post_message with level "log"
- [x] `picker` — ui.open_picker + picker_select event
- [ ] `prompt`
- [~] `push-component!`, `pop-last-component!`, `pop-last-component-by-name!`, `overlaid` — ui.show_popup / ui.close_popup; text popups only
- [ ] `new-component!`, `SteelDynamicComponent?`, `Component::Text`, `render-native-component`, `native-component-required-size`
- [ ] drawing: `buffer-area`, `frame-set-string!`, `buffer/clear`, `buffer/clear-with`, `Buffer?`, `block`, `make-block`, `block/render`, `widget/list`, `widget/list/render`, `Widget/list?`, `Rect?`, `area`, `area-x`, `area-y`, `area-width`, `area-height`, `position`, `position-row`, `position-col`, `set-position-row!`, `set-position-col!`, `Position?`
- [ ] styles and colors: `style`, `style-fg`, `style-bg`, `set-style-fg!`, `set-style-bg!`, `style->fg`, `style->bg`, `style-with-italics`, `style-with-bold`, `style-with-dim`, `style-with-slow-blink`, `style-with-rapid-blink`, `style-with-reversed`, `style-with-hidden`, `style-with-crossed-out`, `style-underline-color`, `style-underline-style`, `Style?`, `UnderlineStyle?`, `Underline/Reset`, `Underline/Line`, `Underline/Curl`, `Underline/Dotted`, `Underline/Dashed`, `Underline/DoubleLine`, `Color?`, `Color/Reset`, `Color/Black`, `Color/Red`, `Color/White`, `Color/Green`, `Color/Yellow`, `Color/Blue`, `Color/Magenta`, `Color/Cyan`, `Color/Gray`, `Color/LightRed`, `Color/LightGreen`, `Color/LightYellow`, `Color/LightBlue`, `Color/LightMagenta`, `Color/LightCyan`, `Color/LightGray`, `Color/rgb`, `Color-red`, `Color-green`, `Color-blue`, `Color/Indexed`, `set-color-rgb!`, `set-color-indexed!`, `theme->bg`, `theme->fg`, `theme-scope`
- [ ] key and mouse events: `Event?`, `key-event?`, `string->key-event`, `event->key-event`, `key-event-char`, `key-event-modifier`, `key-modifier-ctrl`, `key-modifier-shift`, `key-modifier-alt`, `key-modifier-super`, `key-event-F?`, `key-event-escape?`, `key-event-backspace?`, `key-event-enter?`, `key-event-left?`, `key-event-right?`, `key-event-up?`, `key-event-down?`, `key-event-home?`, `key-event-end?`, `key-event-page-up?`, `key-event-page-down?`, `key-event-tab?`, `key-event-delete?`, `key-event-insert?`, `key-event-null?`, `key-event-caps-lock?`, `key-event-scroll-lock?`, `key-event-num-lock?`, `key-event-print-screen?`, `key-event-pause?`, `key-event-menu?`, `key-event-keypad-begin?`, `mouse-event?`, `event-mouse-kind`, `event-mouse-row`, `event-mouse-col`, `mouse-event-within-area?`, `paste-event?`, `paste-event-string`, `focus-gained-event?`, `focus-lost-event?`, `on-key-event-char`
- [ ] event-result/*: `SteelEventResult?`, `event-result/consume`, `event-result/consume-without-rerender`, `event-result/ignore`, `event-result/ignore-and-close`, `event-result/close`
- [ ] status-element: `StatusElement?`, `status-element`, `Span?`, `span`, `span-content`, `span-style`

### Themes

- [~] `register-theme`, `add-theme!`, `hashmap->theme`, `theme-style`, `theme-set-style!`, `theme-set-name!`, `string->color` — theme in init.lua; static
- [ ] `cx->themes`, `themes->list`

### Settings

- [~] `statusline` — ui.statusline in init.lua; on/off
- [~] `bufferline` — ui.tab_bar in init.lua
- [~] `line-number`, `gutters` — ui.line_numbers / ui.relative_line_numbers in init.lua
- [~] `cursorline` — theme.cursorline in init.lua
- [~] `indent-heuristic` — editor.auto_indent in init.lua
- [~] `file-picker` — index in init.lua
- [~] `lsp` — lsp in init.lua; different keys
- [~] inline-diagnostics-*: `inline-diagnostics-cursor-line-enable`, `inline-diagnostics-other-lines-enable`, `inline-diagnostics-end-of-line-enable`, `inline-diagnostics-min-diagnostics-width`, `inline-diagnostics-prefix-len`, `inline-diagnostics-max-wrap`, `inline-diagnostics-max-diagnostics` — theme.diagnostic_text in init.lua; on/off
- [ ] `cursorcolumn`
- [ ] `soft-wrap`
- [ ] `whitespace`
- [ ] `indent-guides`
- [ ] `rulers`, `text-width`
- [ ] `scrolloff`
- [ ] `mouse`
- [ ] `shell`
- [ ] `cursor-shape`
- [ ] `auto-pairs`
- [ ] `auto-save`
- [ ] `auto-format`
- [ ] `auto-completion`
- [ ] `search`
- [ ] `smart-tab`
- [ ] `insert-final-newline`, `default-line-ending`

### Languages and LSP

- [~] `set-language-config!` — backend.register_language / register_lsp in pb_init, lsp.servers in init.lua
- [ ] `get-language-config`
- [~] `define-lsp`, `set-lsp-config!` — backend.register_lsp_tool in pb_init, lsp.tools in init.lua
- [ ] `get-lsp-config`
- [~] `workspace-lsp-roots` — root_markers of backend.register_lsp
- [ ] `get-active-lsp-clients`, `lsp-client-initialized?`, `lsp-client-name`, `lsp-client-offset-encoding`
- [~] `send-lsp-command` — backend.lsp_request with workspace/executeCommand
- [ ] `send-lsp-notification`
- [ ] `register-lsp-notification-handler`, `register-lsp-call-handler`, `lsp-reply-ok`
- [ ] `add-inlay-hint`, `remove-inlay-hint`, `remove-inlay-hint-by-id`

### Tree-sitter

- [ ] tssyntax-*: `TSSyntax?`, `tssyntax->tree`, `tssyntax->tree-byte-range`, `tssyntax->layers-byte-range`
- [ ] tstree-*: `TSTree?`, `tstree->root`
- [ ] tsnode-*: `TSNode?`, `tsnode->tstree`, `tsnode-parent`, `tsnode-children`, `tsnode-named-children`, `tsnode-within-byte-range?`, `tsnode-descendant-byte-range`, `tsnode-named-descendant-byte-range`, `tsnode-kind`, `tsnode-named?`, `tsnode-extra?`, `tsnode-missing?`, `tsnode-visible?`, `tsnode-print-tree`, `tsnode-end-byte`, `tsnode-start-byte`
- [ ] tsquery-*: `TSQuery?`, `TSQueryLoader?`, `tsquery-loader`, `TSMatch?`, `tsmatch-captures`, `tsmatch-capture`

### Timers and async

- [ ] `enqueue-thread-local-callback-with-delay`
- [ ] `enqueue-thread-local-callback`
