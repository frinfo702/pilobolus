# Theme presets

`pb` reads `init.lua` from `$XDG_CONFIG_HOME/pilobolus/init.lua`
(`~/.config/pilobolus/init.lua` by default). Each file here is a complete
`init.lua` body: copy one, or take its `theme` table into the file you already
have.

Colors are `"#rrggbb"`, a named ANSI color (`"red"`, `"bright_blue"`, …),
`"ansi:N"`, `"ansi256:N"`, or `"default"`. A style may also be a table:
`{ fg = "…", bg = "…", bold = true, dim = true, italic = true, underline = true, reverse = true }`.
Sections not named keep the defaults; `syntax_colors = false` turns syntax
coloring off while keeping the rest.

| Preset | Look |
| --- | --- |
| `midnight.lua` | Cool blues and violets on your terminal's dark background. |
| `gruvbox.lua` | Warm, low-contrast palette after gruvbox. |

Both keep the terminal's own background (`default`), so they sit on whatever
color scheme the terminal already has. `function` is a Lua keyword: write it
`["function"] = "…"` inside the table.
