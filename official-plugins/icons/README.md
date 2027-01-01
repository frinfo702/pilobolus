# File Icons Plugin for Pilobolus

Shows [Zed](https://zed.dev)-style file icons in the file picker and buffer picker. The plugin registers a Zed-style
icon theme family during `pb_init` through `ui.register_icon_theme`, and the picker draws the icon for each path:
first the whole file name, then each suffix after a dot, then the extension, then the theme's `default` icon.

- **Theme:** `Zed (Default)`, a dark-appearance theme whose associations are based on Zed's default icon theme
  (`file_stems` for `Dockerfile`, `Containerfile`, `.dockerignore`, `Podfile`, `Procfile` and `file_suffixes`
  for the extensions Zed maps, such as `rs`, `js`, `ts`, `tsx`, `css`, `html`, `yaml`, `json`, `toml`, `md`, `go`,
  `zig`, `py`, `nix`, `tf`, `lua`, `swift`, `kt`, `rb`, `php`, `java`, `ex`, `hs`, `ml`, `zig`).
- **Extras for Pilobolus:** common project files and languages are added on top of Zed's set: `Makefile`,
  `CMakeLists.txt`, `build.zig`, `build.zig.zon`, `README`, `LICENSE`, `package.json`, `package-lock.json`,
  `tsconfig.json`, `.env`, `Cargo.toml`, `go.mod`, `pyproject.toml`, `.gitignore`, `flake.nix`, `Justfile`,
  `compose.yml`, `vite.config.*`, `eslint.config.*`, `.prettierrc`, `bun.lock`, plus `typ` (Typst),
  `proto`, `tex`/`bib` (LaTeX), `clj` (Clojure), `el`/`lisp` (Emacs Lisp), archives and a few more.
- **Icons:** Nerd Font v3 glyphs with a hex color per icon key, taken from nvim-web-devicons and adjusted to stay
  legible on Pilobolus's light One Light picker and on dark terminals. No emoji are used. Unknown files use the
  generic `default` icon.

## Requirements

- A [Nerd Font v3](https://www.nerdfonts.com) installed and selected as the terminal's font, such as
  `Iosevka Nerd Font` or `JetBrainsMono Nerd Font`. Without it the glyphs show as missing-glyph boxes.
- Pilobolus built with the icon-theme host API (Core Wasm ABI v1).

## Build & Install

```sh
zig build-exe official-plugins/icons/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/icons/plugin.wasm

pb plugin install official-plugins/icons
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
`plugin.wasm` is a build artifact and is not committed.

## Using it

Once the plugin is installed, the first theme it registers becomes the active icon theme. Pick another registered
theme at runtime with the `:icons` picker, or pin one in config (Lua config, `return { ... }`):

```lua
return {
  icon_theme = "Zed (Default)",
}
```

`icon_theme = nil` (the default) uses the first registered theme.

Picker rows look roughly like this in a Nerd Font terminal:

```text
   zed.rs
   page-toc.js
   general.css
   docs.yml
   build.zig.zon
   scripts/release.py
  󰡨 Dockerfile
   NOTES.unknown
```

## Writing another icon theme

Any plugin can register a theme family with `ui.register_icon_theme` during `pb_init`. The payload is a JSON object
with the same shape as [theme.json](theme.json):

```json
{
  "name": "My Icons",
  "author": "you",
  "themes": [
    {
      "name": "My Icons (Dark)",
      "appearance": "dark",
      "file_stems": { "Dockerfile": "docker", ".env": "env" },
      "file_suffixes": { "rs": "rust", "zig": "zig", "typ": "typst" },
      "file_icons": {
        "rust": { "glyph": "", "color": "#c4632a" },
        "zig": { "glyph": "", "color": "#d9820b" },
        "typst": { "glyph": "", "color": "#0d9ea6" },
        "env": { "glyph": "", "color": "#a08a1a" },
        "docker": { "glyph": "󰡨", "color": "#2f7fd1" },
        "default": { "glyph": "", "color": "#7d8590" }
      }
    }
  ]
}
```

From Zig, embed the JSON and send it in `pb_init`:

```zig
const theme_json = @embedFile("theme.json");

export fn pb_init(_: u32, _: u32) u64 {
    _ = hostCall("ui.register_icon_theme", theme_json);
    return 0;
}
```

- `name` and an optional `author` name the family. `themes` holds one or more themes.
- Each theme has `name`, an optional `appearance` (`"dark"` or `"light"`), `file_stems` and `file_suffixes` mapping
  a file name or suffix to an icon key, and `file_icons` mapping each icon key to
  `{ "glyph": "…", "color": "#rrggbb" }`.
  Every association should name an icon key that exists in the same theme's `file_icons`, and the theme should
  include a `default` icon for files that match nothing. An association with a missing key is not rejected: it
  falls through to the next suffix, like Zed.
- A glyph is one or two terminal cells of UTF-8 (Nerd Font PUA code points count as one cell each). Hex colors are
  `#rrggbb`; the host also accepts named ANSI colors, `ansi:N`, `ansi256:N`, and omitting the color.
- Keys are matched exactly as written: `file_stems` and `file_suffixes` are looked up with the file name and the
  suffixes after each dot, so list lower-case extensions (`rs`, not `.rs`).

The host registers the family in `pb_init` and removes a plugin's themes when the plugin is unloaded.
