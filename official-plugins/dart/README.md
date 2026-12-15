# Dart Language Server

Official Pilobolus LSP tool plugin for Dart support through the analysis server in the Dart SDK.

- Registers the `dart` tool (`dart language-server --protocol=lsp`).
- Select it for `dart` in `init.lua`: `lsp = { servers = { dart = "dart" } }`.
- Install the server with the Dart SDK, which ships `dart`.

## Build & Install

```sh
zig build-exe official-plugins/dart/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/dart/plugin.wasm

pb plugin install official-plugins/dart
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
