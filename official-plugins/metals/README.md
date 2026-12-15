# Metals Scala Language Server

Official Pilobolus LSP tool plugin for Scala support through Metals from the Scalameta project.

- Registers the `metals` tool (`metals`).
- Select it for `scala` in `init.lua`: `lsp = { servers = { scala = "metals" } }`.
- Install the server with `cs install metals`.

## Build & Install

```sh
zig build-exe official-plugins/metals/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/metals/plugin.wasm

pb plugin install official-plugins/metals
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
