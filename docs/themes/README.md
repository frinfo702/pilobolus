# Themes

`pb` reads `init.lua` from `$XDG_CONFIG_HOME/pilobolus/init.lua`
(`~/.config/pilobolus/init.lua` by default). Each file here is a complete
`init.lua` body: copy one, or take its `theme` table into the file you already
have.

| File | Look |
| --- | --- |
| `zed.lua` | The default: a light editor after Zed's One Light theme, with tabs and a breadcrumb. |
| `quiet.lua` | Quiet's ANSI look, written out key by key. Start here to make your own. |
| `bare.lua` | Quiet's layout with nothing filled in: no bars, no boxes, no current-line band. |
| `midnight.lua` | Cool blues and violets on your terminal's dark background. |
| `gruvbox.lua` | Warm, low-contrast palette after gruvbox. |

## Light and dark themes

A theme can follow the terminal's dark or light color scheme, or pin one of them.
`theme.mode` chooses which: `"system"` follows the terminal, `"light"` and `"dark"`
always use that appearance, and `theme.light` / `theme.dark` are the two themes.
Each is a complete theme table, or the name of a preset:

```lua
return {
    theme = {
        mode = "system", -- "light", "dark" or "system"
        palette = { accent = "#89b4fa" },
        light = { preset = "zed" },
        dark = {
            preset = "quiet",
            keyword = "accent",
            -- the rest of a theme table
        },
    },
}
```

Without `mode`, configuring `light` or `dark` defaults it to `"system"`. A variant
builds on the same default preset as the top-level theme and can use the shared
`palette` (its own `palette` shadows it). If a variant is left out, the top-level
theme is used for that appearance. `theme.syntax_colors` applies to every theme.

With `mode = "system"`, the client asks the terminal: `CSI ? 996 n` (DEC mode 2031,
implemented by Ghostty, kitty, foot, VTE, tmux and iTerm2) and `OSC 11 ; ? ST` (the
background color, answered by xterm, Alacritty, WezTerm and others). It enables
`CSI ? 2031 h` as well, so a terminal that switches between dark and light tells
the client to switch themes without restarting. Terminals that answer neither fall
back to `COLORFGBG`; if the appearance is still unknown, the dark theme is shown
until the terminal answers.

In the editor, `:theme` without an argument opens a picker listing the available modes
and presets. `:theme light`, `:theme dark` and `:theme system` switch the mode when
`theme.light` or `theme.dark` is configured; `:theme zed`, `:theme quiet` and
`:theme bare` switch the preset for the session. Mode and preset choices are
independent: choosing one keeps the other. A runtime choice applies to every view
attached to the server.

## How a theme is built

A theme is three layers, each laid over the one before:

1. **`preset`**: `"zed"` (the default), `"quiet"` or `"bare"`. Zed's light surfaces
   and One Light colors sit over the same layout; Bare drops the filled surfaces and
   the diagnostic messages after lines.
2. **`palette`**: names for your colors. Any color in the theme can use a
   palette name, so changing one entry recolors everything that uses it. A
   palette name can shadow a built-in one: `red = "#f38ba8"` changes every
   `"red"` in the theme.
3. **Styles**: one key per part of the screen. Any key you leave out keeps the
   preset's style.

```lua
return {
    theme = {
        preset = "quiet",
        palette = { accent = "#89b4fa", surface = "#1e1e2e", muted = "#6c7086" },
        cursorline = { bg = "surface" },
        statusline = { fg = "#cdd6f4", bg = "surface" },
        statusline_normal = { fg = "surface", bg = "accent", bold = true },
        prompt = { fg = "accent", bold = true },
        picker_match = { fg = "accent", bold = true },
        gutter = "muted",
    },
}
```

### Colors and styles

A color is one of these:

- a palette name;
- `"#rrggbb"`;
- a named ANSI color (`"red"`, `"bright_blue"`, `"gray"`, …);
- `"ansi:N"` (0–15) or `"ansi256:N"`;
- `"default"`, the terminal's own foreground or background.

A style is a color, which sets the foreground, or a table:
`{ fg = "…", bg = "…", bold = true, dim = true, italic = true, underline = true, reverse = true }`.
A style overrides only the fields it names. To clear a preset's background,
name it: `cursorline = { bg = "default" }`.

### Parts laid over a surface

The statusline parts are laid over `statusline`. The picker and completion
parts are laid over `picker`, and `popup_border` is laid over `popup`. A part
whose color is unset or `"default"` shows its surface's color. So
`statusline_dirty = "yellow"` is yellow text on the statusline's background,
whatever that is. The mode style works the same way. With a `bg` it is a pill.
Without one (as in Bare) it is colored text on the bar.

## Keys

| Group | Keys |
| --- | --- |
| Theme | `preset`, `palette`, `syntax_colors` (false turns syntax coloring off), `diagnostic_text` (false hides the messages after lines), `mode`, `light`, `dark` |
| Editor | `text`, `gutter`, `gutter_active`, `cell_selected` (the frame of the cells a plugin mode such as `CELL` acts on), `eof_tilde`, `cursorline`, `selection_primary`, `selection_secondary`, `cursor_secondary`, `wrap_indicator` (the mark before a wrapped line's continuation), `whitespace` (the marks `ui.whitespace` draws), `ruler` (laid over the ruler columns) |
| Statusline | `statusline`, `statusline_normal`, `statusline_select`, `statusline_insert`, `statusline_error`, `statusline_path` (the directory), `statusline_title` (the file name), `statusline_dirty`, `statusline_info`, `statusline_position`, `prompt`, `indicator_busy`, `indicator_error` |
| Tabs | `tab_bar`, `tab_active`, `tab_inactive`, `breadcrumb` |
| Diagnostics | `diagnostic_error`, `diagnostic_warning`, `diagnostic_info`, `diagnostic_hint` (the mark under the text, and the line number's color); `diagnostic_text_error`, `diagnostic_text_warning`, `diagnostic_text_info`, `diagnostic_text_hint` (the message after the line) |
| Pickers | `picker`, `picker_border`, `picker_title`, `picker_selected`, `picker_match`, `picker_dir`, `picker_detail` |
| Popups | `popup`, `popup_border` |
| Syntax | `keyword`, `function`, `type_name`, `string`, `number`, `comment`, `constant`, `operator`, `variable`, `property`, `attribute`, `punctuation` |

`function` is a Lua keyword. Inside the table, write it as `["function"] = "…"`.
