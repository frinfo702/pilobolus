# ty Language Server

Official Pilobolus LSP tool plugin for ty, Astral's type checker and language server for Python.

- Registers the `ty` tool (`ty server`).
- Select it for `python` in `init.lua`: `lsp = { servers = { python = "ty" } }`.
- Install the server with `pip install ty` or `uv tool install ty`.

## Build & Install

```sh
zig build-exe official-plugins/ty/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/ty/plugin.wasm

pb plugin install official-plugins/ty
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
