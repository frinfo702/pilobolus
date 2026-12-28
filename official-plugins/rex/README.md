# Rex panes for Pilobolus

Opens the editor's windows as [Rex](https://www.superlogical.com/rex/docs) panes:

- `:split [file]` / `:sp` and `:vsplit [file]` / `:vs` open a pane below or on the right, on the
  same buffer and cursor or on `file`. `:q` closes it.
- `:term` opens a shell in the workspace root, floating or as a split (`term_position`); `exit`
  closes it. `:term <command>` runs a command instead and keeps its output on screen.
- `:pane-left`, `:pane-down`, `:pane-up` and `:pane-right` move between panes.
- Pickers (files, buffers, grep, symbols, references, plugin pickers) and popups (hover) open in
  floating panes. A popup opens where the editor would draw it: under the cursor's line, or over
  it when there is no room below. In a popup, `j`/`k`, `d`/`u` and the wheel scroll; `q`, `Esc`
  or `Enter` closes.
- Virtual buffers plugins open in a split (such as [`typst-preview`](../typst-preview/)) and
  images shown beside the text open in a pane on the right, taking the share they ask for;
  resize, scroll, move, or close (`:q`) the pane like any other.

![Hover text in a floating Rex pane, just above the cursor's line](hover.png)

The completion menu, the key hints and the `:` line stay in the editor: they follow the cursor
while you type. Outside Rex or when a Rex call fails, pickers, popups and images are drawn in
the editor as without the plugin; so are pickers and popups when another Rex window is active
by the time they open. An image, which does not take the focus, still opens as a pane.

The `rex` command must be in the `PATH` of the workspace server.

## Configuration

Everything is optional. Bounds are `{ x, y, width, height }`, as fractions of the Rex window.

```lua
return {
  plugins = {
    rex = {
      settings = {
        float_pickers = true,
        float_popups = true,
        split_images = true,
        split_buffers = true,
        picker_bounds = { 0.1, 0.1, 0.8, 0.75 },
        popup_bounds = { 0.5, 0.6, 0.48, 0.36 }, -- when the cursor is off screen
        term_position = "float", -- or "below", "above", "left", "right"
        term_bounds = { 0.1, 0.1, 0.8, 0.75 }, -- when floating
        term_size = 0.35, -- otherwise: the terminal's share of the pane it splits
      },
    },
  },
  keymap = {
    vim = {
      normal = {
        ["<C-w>s"] = "split",
        ["<C-w>v"] = "vsplit",
        ["<C-w>h"] = "pane-left",
        ["<C-w>j"] = "pane-down",
        ["<C-w>k"] = "pane-up",
        ["<C-w>l"] = "pane-right",
      },
    },
  },
}
```

## Build & Install

```sh
zig build-exe official-plugins/rex/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/rex/plugin.wasm

pb plugin install official-plugins/rex
```

Restart the workspace server (`pb server stop`, then `pb`) to load it.
