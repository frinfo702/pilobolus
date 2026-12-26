# Editing

Pilobolus supports both **Helix** and **Vim** editing dialects. Ex commands (`:`) work in both dialects, with tab completion above the prompt (`Tab` / `Shift-Tab`), typo suggestions for unknown commands, and custom bindings via `keymap` in `init.lua`.

## Space menu

Press `space` in normal or visual mode to open the workspace menu:

| Key | Action |
| --- | --- |
| `space f` | Find file in workspace |
| `space b` | Switch open buffer |
| `space s` / `space S` | Document / workspace symbols |
| `space /` | Search workspace text |
| `space k` | Show LSP hover documentation |
| `space y` | Yank to system clipboard (`"+y`) |
| `space p` / `space P` | Paste system clipboard after / before cursor (`"+p` / `"+P`) |

Hover documentation (`space k`) renders formatted markdown with syntax-highlighted code blocks:

![Hover popup showing a highlighted Zig signature and doc comment](images/hover.png)

### Customizing the space menu

Any `keymap` entry starting with `<space>` adds to or overrides the menu:

```lua
keymap = {
  vim = {
    normal = {
      ['<space>w'] = 'write',
      ['<space>q'] = 'quit',
    },
  },
}
```

While waiting for the next key in a prefix sequence, a hint box lists available follow-up keys. Disable it with `ui = { key_hints = false }`.

## Completion

In insert mode, typing an identifier, `.`, or `:` requests completions from the active language server.

- `Up` / `Down` — select a candidate
- `Enter` / `Tab` — insert the selected candidate
- `Escape` — close the menu without leaving insert mode

## Files and buffers

Buffers live in the workspace server and keep their unsaved state when you switch away or detach.

| Action | Keys / Commands |
| --- | --- |
| Pick a workspace file | `space f`, `:files` |
| Pick an open buffer | `space b`, `:b`, `:ls` |
| Jump to buffer by number or unique substring | `:b <n>`, `:b <name>` |
| Next / previous buffer | `:bn`, `:bp` |
| Close buffer (`!` discards unsaved changes) | `:bd`, `:bd!` |
| Open file / revert from disk (undoable) | `:e <path>`, `:e!` |
| Save all / quit all / save and quit | `:wa`, `:qa[!]`, `:wqa` (`:xa`) |

- **`path:line[:col]` opening**: appending `:line` or `:line:col` (1-based) to a file picker query or `:e` path opens directly at that position (e.g. `server.py:34`). Disable with `editor = { path_line = false }`.
- **Read-only files**: files without write permission open with `[RO]` on the statusline and warn on the first edit. `:w` refuses with the reason; use `:w <path>` to save elsewhere, or `:e!` to re-check permissions.
- **File picker**: reads from the workspace index (or walks the workspace respecting `.gitignore` and `.ignore` when `index.enabled = false`).
- **Picker preview**: shown beside the list on terminals at least 70 columns wide, with syntax highlighting for known languages. Configure with `ui.picker_preview` (`true`) and `ui.picker_rows` (`20`).
- **Tab bar & breadcrumb**: shown on terminals at least 40×12. Hide with `ui = { tab_bar = false, breadcrumb = false }`.

## Moving by lines and rows

| Action | Keys / Commands |
| --- | --- |
| Jump to absolute line or last line | `:<n>` (e.g. `:34`), `:$` |
| Move down / up one wrapped display row | `gj`, `gk`, `:row-down [n]`, `:row-up [n]` |

`:<n>` always jumps to the absolute line's first non-blank character (even with `ui.relative_line_numbers = true`) and records a jump (`Ctrl-o` returns).

`gj` and `gk` move by wrapped display rows while preserving column; without `soft_wrap`, they move by lines. To bind `j`/`k` to display rows while keeping counts (`5j`) and operators (`dj`) linewise:

```lua
keymap = {
  vim = {
    normal = { j = 'row-down', k = 'row-up' },
    select = { j = 'row-down', k = 'row-up' },
  },
}
```

## Syntax highlighting

Tree-sitter highlighting is built in for 36 languages, including Zig, Rust, Go, C, C++, C#, Java, Python, JavaScript, TypeScript, TSX, Lua, Bash, HTML, CSS, Svelte, JSON, YAML, TOML, Markdown, Typst, Dockerfile, Nix, Ruby, Kotlin, Swift, PHP, Scala, Dart, R, Haskell, Elixir, OCaml, Clojure, CMake, and Protocol Buffers.

- Turn off Tree-sitter parsing with `syntax = { highlight = false }`.
- Keep parsing but disable colors with `theme = { syntax_colors = false }`.
- Switch themes at runtime with `:theme` (or `:theme light|dark|system` / `:theme zed|quiet|bare`). See [Themes](themes/README.md).

## Search and replace

Search uses regular expressions with smart case (case-insensitive unless the pattern contains an uppercase letter). `^` and `$` match line boundaries. Status messages report `pattern not found`, wrap-around (`search hit BOTTOM, continuing at TOP`), undo/redo limits, and empty registers.

| Action | Helix | Vim |
| --- | --- | --- |
| Search forward / backward | `/`, `?` | `/`, `?` |
| Next / previous match | `n`, `N` | `n`, `N` |
| Search selection or word under cursor | `*` | `*`, `#` |
| Select matches inside selections | `s` | — |
| Split selections at matches | `S` | — |
| Substitute | — | `:[range]s/pattern/replacement/[flags]` |

### Substitute syntax

- **Ranges**: current line (default), `%` (whole file), `.`, `$`, line numbers, `'<,'>` (last visual selection), or `a,b`.
- **Delimiters**: any punctuation character works (`:s#a/b#c#`).
- **Replacement tokens**: `&` and `\0` insert the full match; `\n`, `\t`, `\\`, and `\&` insert literals. Capture groups (`\1`) are not supported yet.
- **Flags**: `g` (all matches on each line), `i` (ignore case), `I` (case-sensitive).

Each `:s` command is recorded as a single undo step.

## Indentation and auto-pairs

- **`editor.auto_indent`** *(default `true`)* — preserves indentation on `Enter`, `o`, and `O`, indents after `{`, `[`, `(`, expands between empty bracket pairs, and dedents a closing bracket on a blank line.
- **`editor.auto_pairs`** *(default `true`)* — auto-closes `(`, `[`, `{`, `"`, `'`, and `` ` `` (skipping quotes after letters/digits like `don't`), steps over existing closing delimiters, and deletes empty pairs on Backspace.

## Per-language settings and `.editorconfig`

Settings apply in three layers, from lowest to highest priority:

1. Global `editor` settings in `init.lua`
2. Per-language `languages.<lang>` overrides (merged with trusted [project config](project-config.md))
3. `.editorconfig` files from the file's directory up to `root = true` (unless `editor.editorconfig = false`)

```lua
return {
  editor = {
    tab_width = 4,
    insert_spaces = true,
    insert_final_newline = true,
    trim_trailing_whitespace = false,
    format_on_save = false,
    soft_wrap = true,
    rulers = { 80 },
  },
  languages = {
    go = { tab_width = 8, insert_spaces = false },
    yaml = { tab_width = 2, rulers = {} },
  },
}
```

Supported `.editorconfig` properties: `indent_style`, `indent_size`, `tab_width`, `end_of_line` (`lf`/`crlf`), `charset` (`utf-8`/`utf-8-bom`), `trim_trailing_whitespace`, and `insert_final_newline`.

Line endings (`\n` vs `\r\n`) and UTF-8 BOM are preserved from the file unless `.editorconfig` overrides them. `format_on_save` runs LSP formatting before writing (`:wa` saves without formatting).

## Display and mouse

```lua
return {
  editor = {
    scrolloff = 5,
    mouse = true,
  },
  ui = {
    relative_line_numbers = false,
    wrap_indicator = "↪ ",
    whitespace = { tab = "→", space = "·", trailing = "•", eol = "¬" },
  },
}
```

- **`ui.wrap_indicator`** — drawn before wrapped continuation lines (up to 8 columns; `""` to disable).
- **`ui.whitespace`** — all unset by default. Colors come from `theme.wrap_indicator`, `theme.whitespace`, and `theme.ruler` (see [Themes](themes/README.md)).
- **`editor.mouse`** — click places the cursor, drag selects, wheel scrolls 3 lines (or moves picker selection). Hold `Shift` for native terminal selection.

## System clipboard

The `+` and `*` registers map to the system clipboard (`"+y` / `"+p`, or `space y` / `space p` / `space P`).

- **Yanking** sends an OSC 52 sequence from the client (works over SSH and in tmux with `set -g set-clipboard on`) and also invokes the local clipboard tool when available (`pbcopy`, `wl-copy`, `xclip`, `xsel`).
- **Pasting** reads from the server's clipboard tool when available, or falls back to the last in-editor yank.

```lua
editor = {
  clipboard = "auto", -- "auto" | "osc52" | "none"
}
```
