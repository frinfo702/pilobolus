# Taplo TOML Language Server

Official Pilobolus LSP tool plugin for TOML support through Taplo, with schema validation and formatting.

- Registers the `taplo` tool (`taplo lsp stdio`).
- Select it for `toml` in `init.lua`: `lsp = { servers = { toml = "taplo" } }`.
- Install the server with `cargo install taplo-cli --locked` or `brew install taplo`.

## Build & Install

```sh
zig build-exe official-plugins/taplo/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/taplo/plugin.wasm

pb plugin install official-plugins/taplo
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
