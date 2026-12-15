# pyright Language Server

Official Pilobolus LSP tool plugin for pyright, Microsoft's Python static type checker and language server.

- Registers the `pyright` tool (`pyright-langserver --stdio`).
- Select it for `python` in `init.lua`: `lsp = { servers = { python = "pyright" } }`.
- Install the server with `npm install -g pyright`.

## Build & Install

```sh
zig build-exe official-plugins/pyright/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/pyright/plugin.wasm

pb plugin install official-plugins/pyright
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
