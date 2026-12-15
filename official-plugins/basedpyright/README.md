# basedpyright Language Server

Official Pilobolus LSP tool plugin for basedpyright, a Python type checker and language server with stricter defaults than pyright.

- Registers the `basedpyright` tool (`basedpyright-langserver --stdio`).
- Select it for `python` in `init.lua`: `lsp = { servers = { python = "basedpyright" } }`.
- Install the server with `npm install -g basedpyright` or `pip install basedpyright`.

## Build & Install

```sh
zig build-exe official-plugins/basedpyright/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/basedpyright/plugin.wasm

pb plugin install official-plugins/basedpyright
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
