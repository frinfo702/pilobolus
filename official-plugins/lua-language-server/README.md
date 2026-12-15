# Lua Language Server

Official Pilobolus LSP tool plugin for Lua support with diagnostics, hints and formatting.

- Registers the `lua-language-server` tool (`lua-language-server`).
- Select it for `lua` in `init.lua`: `lsp = { servers = { lua = "lua-language-server" } }`.
- Install the server with `brew install lua-language-server` or the release binary from luals/lua-language-server.

## Build & Install

```sh
zig build-exe official-plugins/lua-language-server/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/lua-language-server/plugin.wasm

pb plugin install official-plugins/lua-language-server
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
