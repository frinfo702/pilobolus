# Typst Preview

Compiles the Typst file you are editing into PNG pages and shows them in a scrollable,
read-only virtual buffer beside its text, updating as the buffer changes, unsaved edits
included.

![A Typst file in the editor, with its first page in a Rex pane on the right](screenshot.png)

- `:typst-preview` opens the preview buffer (`*typst-preview: <file>*`) in a split pane
  (a [Rex](../rex/) pane on the right when the `rex` plugin is loaded, or in the current
  view otherwise), or closes it if already open.
- Each page is attached as an inline block image under its page heading (`── Page N/M ──`),
  so the preview behaves like any other buffer: scroll interactively with `j`/`k`,
  `Ctrl-d`/`Ctrl-u`, or the mouse wheel, resize or move the pane, and close it with `:q`
  or `:typst-preview`.
- Moving the cursor in any open `.typ` view automatically jumps the preview to the
  corresponding page (using compiled heading page locations from `typst eval`,
  `#pagebreak()` boundaries, and proportional interpolation), and moving the cursor in or
  switching to another `.typ` file updates the single preview buffer in place.
- `:typst-preview-page next`, `prev` or a page number jumps the preview buffer's cursor to
  that page (works from either the source buffer or the preview buffer; `next`/`prev` step
  relative to the last page selected by `:typst-preview-page`, independent of manual
  scrolling).
- When the document does not compile, the statusline shows the first error and the last
  rendered preview stays.

The pages are compiled by the `typst` CLI, which must be in the `PATH` of the workspace server
(`brew install typst`, or see [typst.app](https://github.com/typst/typst#installation)). Images
are drawn with the [kitty graphics protocol](https://sw.kovidgoyal.net/kitty/graphics-protocol/),
so the terminal must support it: kitty, Ghostty, WezTerm and Rex do. Inside tmux the images
fall back to `[page N]` labels.

The buffer is compiled as `typst compile` compiles the file: its directory is the project
root, so imports above that directory (`../lib.typ`) fail. Each change compiles each page
(up to 50 pages); unchanged pages keep their existing image id so they are not re-sent to
the terminal.

## Configuration

```lua
return {
  plugins = {
    ["typst-preview"] = {
      settings = {
        width = 50, -- the share of the terminal's columns the preview split takes, in percent
        ppi = 144, -- pixels per inch of each page image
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
