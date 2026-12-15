# R Language Server

Official Pilobolus LSP tool plugin for R support through the languageserver package.

- Registers the `r-languageserver` tool (`R --no-echo -e languageserver::run()`).
- Select it for `r` in `init.lua`: `lsp = { servers = { r = "r-languageserver" } }`.
- Install the server with `install.packages("languageserver")` in R.

## Build & Install

```sh
zig build-exe official-plugins/r-languageserver/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/r-languageserver/plugin.wasm

pb plugin install official-plugins/r-languageserver
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
