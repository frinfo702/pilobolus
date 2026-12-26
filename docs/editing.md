# Editing

The editing features both dialects share, with their keys in each. Ex commands work in both
dialects; `keymap` in `init.lua` can bind any of them to keys.

While you type a command name after `:`, a list above the prompt shows the commands it
could be. `Tab` puts the next one in the prompt and `Shift-Tab` the previous one.

## The space menu

In normal and visual mode, `space` waits for one more key, the same in both dialects:

| Key | What |
| --- | --- |
| `space f` | Pick a file of the workspace |
| `space b` | Pick an open buffer |
| `space s` / `space S` | Document / workspace symbols |
| `space /` | Search the workspace |
| `space k` | Hover documentation |
| `space y` | Yank to the system clipboard (`"+y`; in Vim's normal mode it waits for a motion) |
| `space p` / `space P` | Paste the system clipboard after / before the cursor (`"+p` / `"+P`) |

`space k` shows the language server's hover text under the cursor's line, or over it when
there is no room below. Its markdown is drawn without the markup, and its code blocks are
highlighted in their language (in the document's when the block names none):

![Hover text in a box under the cursor's line, its signature highlighted](images/hover.png)

`keymap` entries that start with `<space>` add to the menu, and override the entries
above for the same key; a key they leave unbound still reaches the menu:

```lua
keymap = { vim = { normal = { ['<space>w'] = 'write', ['<space>q'] = 'quit' } } }
```

While `space` (or any keymap prefix) waits, a box in the bottom-right corner lists the
keys that can follow and what they do. `ui = { key_hints = false }` in `init.lua` turns it
off; it does not depend on the dialect.

## Completion

In insert mode, typing an identifier (or `.` or `:`) asks the file's language server for
completions. The menu opens below the cursor with the selected entry's documentation beside
it: `Up` and `Down` choose an entry, `Enter` or `Tab` inserts it over the word being typed,
and `Escape` closes the menu without leaving insert mode.

## Files and buffers

| What | Helix | Vim / any |
| --- | --- | --- |
| Pick a file of the workspace | `space f` | `space f`, `:files` |
| Pick an open buffer | `space b` | `space b`, `:b`, `:ls` |
| Switch to a buffer by number, by name, or by a part of its name only it has | | `:b <n>`, `:b <name>` |
| Next / previous buffer | | `:bn`, `:bp` |
| Close the buffer (`!` drops unsaved changes) | | `:bd`, `:bd!` |
| Open a file | | `:e <path>` |
| Revert the buffer to its file, undoably | | `:e!` |
| Save every buffer / quit / both | | `:wa`, `:qa[!]`, `:wqa` (`:xa`) |

A file picker query or `:e` path ending in `:line` or `:line:col` (1-based, as compilers
and grep print them) opens the file there: `server.py:34` matches files by `server.py` and
opens the picked one at line 34, open already or not. `editor = { path_line = false }` in
`init.lua` turns this off, so the whole query is matched as typed.

A file without write permission opens with `[RO]` on the status line and a note saying so;
it can still be edited (the first change warns), and `:w` refuses with the reason, so
`:w <path>` saves it under another path, which the buffer then follows. `:e!` checks the
permission again. A failed open or save says why: permission denied, a directory, not UTF-8
text, no space left, a read-only file system. `:e` on a file that does not exist yet says
`[new file]`.

Buffers stay open when a view leaves them, saved or not, and each view comes back to a
buffer where it left it. `:q` still refuses to leave the last view on unsaved changes, and
`:qa` refuses while any buffer with a file has them.

The file picker lists what the index holds, or, with `index.enabled = false`, walks the
workspace with the same ignore rules (`.gitignore`, `.ignore`, hidden files). A file that is
already open switches to its buffer.

On a terminal 70 columns or wider, pickers show what the selected item points at, next to
the list: the start of a file, or the lines around a search result or symbol. A buffer that
is open shows as edited; other files are read from disk, up to their first 256 KiB.
The lines are syntax-highlighted when the file's language is one the editor knows.
`ui = { picker_preview = false }` in `init.lua` turns the preview off.

Pickers list up to 20 items at once (fewer on a short terminal); `ui = { picker_rows = 30 }`
in `init.lua` changes that. The box keeps its size while the query narrows the list, even
when nothing matches.

On terminals at least 40 columns wide and 12 rows tall, open buffers appear as tabs across
the top, with the current file's path on the breadcrumb row beneath it; switching buffers
highlights their tab. `ui = { tab_bar = false, breadcrumb = false }` in `init.lua` hides
them.

## Syntax highlighting

Buffers and picker previews are highlighted with Tree-sitter for Rust, Lua, TOML, JSON,
Python, Zig, JavaScript, TypeScript, TSX, Go, C, C++, C#, Java, Bash, HTML, CSS, YAML, Ruby,
Kotlin, Swift, PHP, Nix, Scala, Dart, R, Haskell, Elixir, Markdown, Typst, Dockerfile, OCaml,
Clojure, CMake, Svelte and Protocol Buffers. `syntax.highlight = false`
turns the highlighting off, and `theme.syntax_colors = false` leaves the text uncolored.
The style of each kind of span is set under `theme` (see
[docs/themes/README.md](themes/README.md)).

`:theme` switches themes while editing: `:theme light`, `:theme dark` and
`:theme system` choose how the configured themes are selected when `theme.light` or
`theme.dark` is configured, `:theme zed|quiet|bare` switches the preset, and `:theme`
alone opens a picker listing the available modes and presets. Mode and preset choices
are independent: choosing one keeps the other.

## Moving by lines and rows

| What | Helix | Vim / any |
| --- | --- | --- |
| Go to line 34 (first non-blank), or the last line | | `:34`, `:$` |
| Down / up a row of a wrapped line | | `gj`, `gk`, `:row-down [n]`, `:row-up [n]` |

`:34` always means the 34th line of the file, also with `ui.relative_line_numbers`, and
goes in the jump list (`Ctrl-o` comes back). `gj` and `gk` move by the rows a long line is
wrapped into on screen, keeping the column; with `soft_wrap` off they move by lines.
`:row-down` and `:row-up` do the same for `keymap`, extending the selection in visual mode.
To have `j` and `k` move by rows, while a count (`5j`) and operators (`dj`) still go by
lines:

```lua
keymap = { vim = {
  normal = { j = 'row-down', k = 'row-up' },
  select = { j = 'row-down', k = 'row-up' },
} }
```

`ui = { relative_line_numbers = true }` numbers the other lines by their distance from the
cursor's line, which keeps its own number; it is off by default.

## Search and replace

Patterns are regular expressions (the `regex/` engine, Rust `regex` syntax) with smart
case: they ignore case unless they contain an upper-case letter. `^` and `$` match at line
boundaries.

| What | Helix | Vim |
| --- | --- | --- |
| Search forward / backward | `/`, `?` | `/`, `?` |
| Next / previous match (in the last search's direction) | `n`, `N` | `n`, `N` |
| Search the selection / the word under the cursor | `*` | `*`, `#` |
| Select the matches inside the selections | `s` | |
| Split the selections at the matches | `S` | |
| Replace | | `:[range]s/pattern/replacement/[flags]` |

A search that matches nothing says `pattern not found`, one that goes round the end of the
buffer says `search hit BOTTOM, continuing at TOP` (or the reverse), and `n` before any
search says `no previous search pattern`. Likewise undo and redo with nothing left say
`already at oldest change` / `already at newest change`, a paste from an empty register says
`nothing in register x`, and a mistyped `:` command suggests the one it is likely a typo of
(`unknown command: wrte (did you mean :write?)`).

`:s` replaces on the cursor's line, or on `range`: `%` (every line), `.`, `$`, a line
number, `'<` and `'>` (the first and last line of the visual selection `:` was last
opened on), or `a,b` of any two. In Vim's visual
mode `:` starts the line with `'<,'>`. Any punctuation can delimit the parts (`s#a/b#c#`).
In the replacement, `&` and `\0` stand for the whole match; `\n`, `\t`, `\\` and `\&` are
literal. Flags: `g` replaces every match on a line instead of the first, `i` and `I` force
ignoring or respecting case. One `:s` is one undo step. Capture groups (`\1`) are not
supported yet.

## Indentation

With `editor.auto_indent` (on by default), Enter, `o` and `O` keep the line's indentation,
one level more after an opening bracket (`{`, `[`, `(`); Enter between a pair of brackets
puts the closing one on its own line. A closing bracket typed on a blank line takes one
level back. A level is `tab_width` spaces, or a tab with `insert_spaces = false`.

With `editor.auto_pairs` (on by default), typing `(`, `[` or `{` in insert mode also types
its closing bracket when the next character is a space, the end of the line or a closing
bracket. A quote (`"`, `'`, `` ` ``) is paired the same way unless it follows a letter or
digit, so `don't` stays as typed. Typing a closing bracket or quote that is already next
steps over it, and Backspace between an empty pair deletes both.

## Settings by language and `.editorconfig`

The `editor` settings apply to every file. `languages.<language>` overrides them for one
language, named as the editor knows it (`go`, `python`, `typescript`, `yaml`, …):

```lua
editor = {
  tab_width = 4,
  insert_final_newline = true,     -- a save ends the file with a newline (default on)
  trim_trailing_whitespace = false, -- a save drops spaces and tabs at line ends
  format_on_save = false,          -- a save runs `:format` first
  soft_wrap = true,                -- off: long lines stay one row and the view scrolls sideways
  rulers = { 80 },                 -- columns to draw a ruler at
},
languages = {
  go = { tab_width = 8, insert_spaces = false },
  yaml = { tab_width = 2, rulers = {} },
},
```

`languages.<language>` takes `tab_width`, `insert_spaces`, `auto_indent`, `auto_pairs`,
`insert_final_newline`, `trim_trailing_whitespace`, `format_on_save`, `soft_wrap` and
`rulers`. A trusted project config (`.pilobolus/init.lua`) merges its `languages` over
the user's, key by key.

A file's `.editorconfig` settings lay over both, unless `editor.editorconfig = false`. The
editor reads `indent_style`, `indent_size`, `tab_width`, `end_of_line` (`lf` or `crlf`),
`charset` (`utf-8` or `utf-8-bom`), `trim_trailing_whitespace` and `insert_final_newline`;
it looks for `.editorconfig` files from the file's directory up to one with `root = true`.
They are read when the file is opened.

A file is saved with the line ending its first line had (`\r\n` or `\n`), and with the UTF-8
byte order mark it had, unless `.editorconfig` says otherwise. A file that mixes endings is
saved with its first line's for every line.

`format_on_save` waits for the language server's answer before writing, and saves even when
the server cannot format the file. `:wa` saves without formatting.

## Display

```lua
editor = {
  scrolloff = 5,  -- rows kept between the cursor and the top or bottom edge
  mouse = true,   -- clicks move the cursor, drags select, the wheel scrolls
},
ui = {
  wrap_indicator = "↪ ",  -- drawn before a wrapped line's continuation; "" for none
  whitespace = { tab = "→", space = "·", trailing = "•", eol = "¬" },  -- all unset by default
},
```

`ui.wrap_indicator` takes up to 8 columns, and the continuation rows start after it. Each
`ui.whitespace` mark is one column: `tab` is drawn in a tab's first column, `space` for each
space, `trailing` for spaces and tabs after a line's last other character (in place of
`tab` and `space`), and `eol` after a line's last character. Their colors are the theme's
`wrap_indicator`, `whitespace` and `ruler` styles (see [docs/themes](themes/README.md)).

With `editor.mouse`, a click puts the cursor under the pointer, a drag extends the
selection to it, and the wheel scrolls three lines at a time, taking the cursor along when
it would leave the view. Over a picker the wheel moves its selection. Hold Shift (in most
terminals) to select text for the terminal's own copy instead.

## System clipboard

The `+` and `*` registers are the system clipboard: `"+y` and `"+p` in either dialect, and
`space y`, `space p` and `space P` in both.

A yank into them goes to the client that typed it, which writes an OSC 52 sequence to its
terminal; this works over SSH in terminals that support OSC 52 (in tmux, with
`set -g set-clipboard on`). When the server's machine has a clipboard command (`pbcopy` on
macOS, `wl-copy` under Wayland, `xclip` or `xsel` under X), the server runs it too, and a
paste from `+` or `*` reads the clipboard with it. Without one, those registers keep what
was last copied in the editor.

```lua
editor = {
  auto_indent = true,
  -- "auto": OSC 52 and the clipboard command; "osc52": OSC 52 only;
  -- "none": `+` and `*` are ordinary registers.
  clipboard = "auto",
}
```
