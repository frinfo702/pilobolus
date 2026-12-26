# Typst Preview

Shows a page of the Typst file you are editing beside its text, and draws it again as the
buffer changes, unsaved edits included.

![A Typst file in the editor, with its first page in a Rex pane on the right](screenshot.png)

- `:typst-preview` shows the preview of the current `.typ` file on the right of the
  terminal, or hides it. With the [`rex`](../rex/) plugin the page opens in a Rex pane on the
  right instead, which can be resized and moved as any other; closing the pane hides the
  preview.
- `:typst-preview-page next`, `prev` or a page number turns the page. A page past the end
  shows the last one.
- When the document does not compile, the statusline shows the first error and the last
  page drawn stays.

The page is compiled by the `typst` CLI, which must be in the `PATH` of the workspace server
(`brew install typst`, or see [typst.app](https://github.com/typst/typst#installation)). It is
drawn with the [kitty graphics protocol](https://sw.kovidgoyal.net/kitty/graphics-protocol/),
so the terminal must support it: kitty, Ghostty, WezTerm and Rex do. Inside tmux the image does
not show.

The buffer is compiled as `typst compile` compiles the file: its directory is the project
root, so imports above that directory (`../lib.typ`) fail. Each change runs `typst` once,
which takes about 0.1 s for a short document, most of it finding the system's fonts; edits
made meanwhile are drawn together after it.

## Configuration

```lua
return {
  plugins = {
    ["typst-preview"] = {
      settings = {
        width = 50, -- the share of the terminal's columns the page takes, in percent
        ppi = 144, -- pixels per inch of the page image
        system_fonts = true, -- false: only typst's own fonts, about 60 ms faster per page
      },
    },
  },
  keymap = {
    vim = {
      normal = {
        ["<space>tp"] = "typst-preview",
        ["<space>tj"] = "typst-preview-page next",
        ["<space>tk"] = "typst-preview-page prev",
      },
    },
  },
}
```

## Build & Install

```sh
zig build-exe official-plugins/typst-preview/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/typst-preview/plugin.wasm

pb plugin install official-plugins/typst-preview
```

Restart the workspace server (`pb server stop`, then `pb`) to load it.
