# nixd Nix Language Server

Official Pilobolus LSP tool plugin for Nix support through nixd, with option completion and evaluation.

- Registers the `nixd` tool (`nixd`).
- Select it for `nix` in `init.lua`: `lsp = { servers = { nix = "nixd" } }`.
- Install the server with the nixd package from nix-community/nixd.

## Build & Install

```sh
zig build-exe official-plugins/nixd/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/nixd/plugin.wasm

pb plugin install official-plugins/nixd
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
