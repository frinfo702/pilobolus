# Kotlin Language Server

Official Pilobolus LSP tool plugin for Kotlin support with completion, diagnostics and navigation.

- Registers the `kotlin-language-server` tool (`kotlin-language-server`).
- Select it for `kotlin` in `init.lua`: `lsp = { servers = { kotlin = "kotlin-language-server" } }`.
- Install the server with the kotlin-language-server distribution from fwcd/kotlin-language-server.

## Build & Install

```sh
zig build-exe official-plugins/kotlin-language-server/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/kotlin-language-server/plugin.wasm

pb plugin install official-plugins/kotlin-language-server
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
