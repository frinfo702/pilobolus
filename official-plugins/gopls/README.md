# gopls Language Server

Official Pilobolus LSP tool plugin for gopls, the official Go language server from the Go team.

- Registers the `gopls` tool (`gopls`).
- Select it for `go` in `init.lua`: `lsp = { servers = { go = "gopls" } }`.
- Install the server with `go install golang.org/x/tools/gopls@latest`.

## Build & Install

```sh
zig build-exe official-plugins/gopls/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/gopls/plugin.wasm

pb plugin install official-plugins/gopls
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
