# Elixir Language Server

Official Pilobolus LSP tool plugin for Elixir support through ElixirLS, with compilation diagnostics and debugging.

- Registers the `elixir-ls` tool (`elixir-ls`).
- Select it for `elixir` in `init.lua`: `lsp = { servers = { elixir = "elixir-ls" } }`.
- Install the server with the ElixirLS release and put `elixir-ls` on `PATH`.

## Build & Install

```sh
zig build-exe official-plugins/elixir-ls/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/elixir-ls/plugin.wasm

pb plugin install official-plugins/elixir-ls
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
