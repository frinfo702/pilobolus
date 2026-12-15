# Eclipse JDT Language Server

Official Pilobolus LSP tool plugin for Java support through Eclipse JDT LS.

- Registers the `jdtls` tool (`jdtls`).
- Select it for `java` in `init.lua`: `lsp = { servers = { java = "jdtls" } }`.
- Install the server with the jdtls launcher from eclipse-jdtls/eclipse.jdt.ls or your package manager.

## Build & Install

```sh
zig build-exe official-plugins/jdtls/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/jdtls/plugin.wasm

pb plugin install official-plugins/jdtls
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
