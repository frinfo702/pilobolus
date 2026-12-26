# Themes

Pilobolus reads your configuration from `$XDG_CONFIG_HOME/pilobolus/init.lua` (`~/.config/pilobolus/init.lua`).

## Built-in presets and examples

Three presets are built into `pb`, and full example configs live in `docs/themes/` in the repository:

| Preset / File | Description |
| --- | --- |
| `zed` *(default)* | Light editor inspired by Zed's One Light, with tabs and breadcrumb. |
| `quiet` | Minimal ANSI palette with subtle surfaces. Good starting point for custom themes. |
| `bare` | Quiet's layout with no filled surfaces, boxes, or current-line highlight. |
| `midnight.lua` | Example config: cool blues and violets on a dark terminal background. |
| `gruvbox.lua` | Example config: warm, low-contrast gruvbox palette. |

## Light and dark mode

`theme.mode` controls how Pilobolus picks between `theme.light` and `theme.dark`:

- `"system"` — follows the terminal's appearance automatically (default when `light` or `dark` is configured).
- `"light"` / `"dark"` — pins one variant.

```lua
return {
  theme = {
    mode = "system",
    palette = { accent = "#89b4fa" },
    light = { preset = "zed" },
    dark = {
      preset = "quiet",
      keyword = "accent",
    },
  },
}
```

Both variants inherit the top-level `palette` (and can shadow entries with their own `palette`). If one variant is omitted, the top-level theme is used for that appearance.

In `"system"` mode, `pb` queries the terminal for its color scheme (supported by Ghostty, kitty, WezTerm, Alacritty, foot, iTerm2, tmux, and VTE) and switches live if the terminal changes between light and dark.

### Switching themes at runtime

- `:theme` — open a picker for modes and presets.
- `:theme light` / `:theme dark` / `:theme system` — switch appearance mode.
- `:theme zed` / `:theme quiet` / `:theme bare` — switch preset for the current session.

Mode and preset selections are independent and apply to every view attached to the server.

## Building a custom theme

A theme is composed of three layers:

1. **`preset`** — base styles (`"zed"`, `"quiet"`, or `"bare"`).
2. **`palette`** — named colors you can reference anywhere in the theme (can also shadow ANSI names like `red`).
3. **Style keys** — overrides for individual UI elements or syntax scopes.

```lua
return {
  theme = {
    preset = "quiet",
    palette = {
      accent = "#89b4fa",
      surface = "#1e1e2e",
      muted = "#6c7086",
    },
    cursorline = { bg = "surface" },
    statusline = { fg = "#cdd6f4", bg = "surface" },
    statusline_normal = { fg = "surface", bg = "accent", bold = true },
    prompt = { fg = "accent", bold = true },
    picker_match = { fg = "accent", bold = true },
    gutter = "muted",
  },
}
```

### Color and style values

A **color** can be:

- a palette name (`"accent"`)
- a hex string (`"#rrggbb"`)
- a named ANSI color (`"red"`, `"bright_blue"`, `"gray"`, …)
- an indexed color (`"ansi:0"`–`"ansi:15"`, `"ansi256:N"`)
- `"default"` (the terminal's default foreground or background)

A **style** is either a color string (sets `fg` only) or a table:

```lua
{ fg = "…", bg = "…", bold = true, dim = true, italic = true, underline = true, reverse = true }
```

Styles merge over the preset—only named fields change. To clear a preset's background, set `bg = "default"`.

### Surface inheritance

Overlay parts inherit their parent surface's background when `bg` is unset or `"default"`:

- `statusline_*` inherits from `statusline`
- `picker_*` inherits from `picker`
- `popup_border` inherits from `popup`

## Style keys reference

| Group | Keys |
| --- | --- |
| **Theme options** | `preset`, `palette`, `mode`, `light`, `dark`, `syntax_colors` (`false` disables), `diagnostic_text` (`false` hides inline messages) |
| **Editor** | `text`, `gutter`, `gutter_active`, `cursorline`, `eof_tilde`, `selection_primary`, `selection_secondary`, `cursor_secondary`, `cell_selected`, `wrap_indicator`, `whitespace`, `ruler` |
| **Statusline** | `statusline`, `statusline_normal`, `statusline_select`, `statusline_insert`, `statusline_error`, `statusline_path`, `statusline_title`, `statusline_dirty`, `statusline_info`, `statusline_position`, `prompt`, `indicator_busy`, `indicator_error` |
| **Tabs** | `tab_bar`, `tab_active`, `tab_inactive`, `breadcrumb` |
| **Diagnostics** | `diagnostic_error`, `diagnostic_warning`, `diagnostic_info`, `diagnostic_hint` (underlines & gutter); `diagnostic_text_error`, `diagnostic_text_warning`, `diagnostic_text_info`, `diagnostic_text_hint` (inline text) |
| **Pickers** | `picker`, `picker_border`, `picker_title`, `picker_selected`, `picker_match`, `picker_dir`, `picker_detail` |
| **Popups** | `popup`, `popup_border` |
| **Syntax** | `keyword`, `["function"]`, `type_name`, `string`, `number`, `comment`, `constant`, `operator`, `variable`, `property`, `attribute`, `punctuation` |

> Note: `function` is a Lua keyword, so write it as `["function"] = "…"` inside a Lua table.
