# Haskell Language Server

Official Pilobolus LSP tool plugin for Haskell support with diagnostics, completion and navigation.

- Registers the `haskell-language-server` tool (`haskell-language-server-wrapper --lsp`).
- Select it for `haskell` in `init.lua`: `lsp = { servers = { haskell = "haskell-language-server" } }`.
- Install the server with `ghcup install hls`.

## Build & Install

```sh
zig build-exe official-plugins/haskell-language-server/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/haskell-language-server/plugin.wasm

pb plugin install official-plugins/haskell-language-server
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
