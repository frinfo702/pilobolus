# rust-analyzer Language Server

Official Pilobolus LSP tool plugin for rust-analyzer, the Rust language server, with diagnostics, navigation and formatting.

- Registers the `rust-analyzer` tool (`rust-analyzer`).
- Select it for `rust` in `init.lua`: `lsp = { servers = { rust = "rust-analyzer" } }`.
- Install the server with `rustup component add rust-analyzer`.

## Build & Install

```sh
zig build-exe official-plugins/rust-analyzer/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/rust-analyzer/plugin.wasm

pb plugin install official-plugins/rust-analyzer
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
