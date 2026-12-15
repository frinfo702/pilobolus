# clangd Language Server

Official Pilobolus LSP tool plugin for clangd, the C and C++ language server from the LLVM project.

- Registers the `clangd` tool (`clangd`).
- Select it for `c` and `cpp` in `init.lua`: `lsp = { servers = { c = "clangd", cpp = "clangd" } }`.
- Install the server with your LLVM toolchain, `brew install llvm`, or your package manager.

## Build & Install

```sh
zig build-exe official-plugins/clangd/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/clangd/plugin.wasm

pb plugin install official-plugins/clangd
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
