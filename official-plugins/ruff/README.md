# ruff Language Server

Official Pilobolus LSP tool plugin for ruff, the fast Python linter and formatter language server.

- Registers the `ruff` tool (`ruff server`).
- Select it for `python` in `init.lua`: `lsp = { servers = { python = "ruff" } }`.
- Install the server with `pip install ruff` or `brew install ruff`.

## Build & Install

```sh
zig build-exe official-plugins/ruff/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/ruff/plugin.wasm

pb plugin install official-plugins/ruff
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
