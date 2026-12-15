# Official Pilobolus Plugins

Official Wasm plugins. LSP tool plugins are per tool rather than per language, so each language can choose its preferred language server in `init.lua`.

| Plugin | What it provides | Command | Notes |
| --- | --- | --- | --- |
| [`clangd`](clangd/) | tool `clangd` | `clangd` | Select it for `c` and `cpp` in `init.lua` |
| [`zig`](zig/) | Zig language support | `zls` | Reference plugin: registers `zig`, configures `zls`, and adds `:zig-check` / `:zig-info` |

Rust, Lua and Python server defaults are built in. To choose a different server for any language, bind the language to a registered tool:

```lua
return {
  lsp = {
    servers = {
      c = "clangd",
      cpp = "clangd",
    },
    -- Optional per-tool overrides applied wherever the tool is selected.
    tools = {
      clangd = {
        command = "/path/to/clangd",
        args = { "--background-index" },
        root_markers = { "compile_commands.json", "CMakeLists.txt" },
      },
    },
  },
}
```

`lsp.servers.<language>` accepts either a tool name string as above or an inline server table (`{ command = "...", args = { ... } }`). `lsp.tools.<tool>` can override `command`, `args`, `root_markers`, `init_options` and `settings` for a plugin-registered tool; `args = {}` clears the tool's default arguments. The plugin's manifest grants LSP and `exec` permission for its registered command; the server binary must be installed in `PATH`. Language servers start lazily when a matching file is opened.

The only tool plugin currently prepared is `clangd`; users can add more tool plugins with `backend.register_lsp_tool` or configure servers directly in `init.lua`.

## Build & Install

Build and install all official plugins:

```sh
for dir in official-plugins/*/; do
    dir=${dir%/}
    zig build-exe "$dir/plugin.zig" \
        -target wasm32-freestanding \
        -fno-entry -rdynamic -O ReleaseSmall \
        -femit-bin="$dir/plugin.wasm"
    pb plugin install "$dir"
done
pb plugin list
```

Install one plugin at a time by passing its directory to `pb plugin install`, for example `pb plugin install official-plugins/clangd`. Restart any running workspace server (`pb server stop`, then `pb <file>`) to load newly installed plugins.
