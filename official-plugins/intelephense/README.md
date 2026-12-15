# Intelephense Language Server

Official Pilobolus LSP tool plugin for PHP support through Intelephense, with completion, diagnostics and navigation.

- Registers the `intelephense` tool (`intelephense --stdio`).
- Select it for `php` in `init.lua`: `lsp = { servers = { php = "intelephense" } }`.
- Install the server with `npm install -g intelephense`.

## Build & Install

```sh
zig build-exe official-plugins/intelephense/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/intelephense/plugin.wasm

pb plugin install official-plugins/intelephense
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
