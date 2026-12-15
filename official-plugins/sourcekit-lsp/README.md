# SourceKit-LSP Language Server

Official Pilobolus LSP tool plugin for Swift support through Apple's SourceKit-LSP.

- Registers the `sourcekit-lsp` tool (`sourcekit-lsp`).
- Select it for `swift` in `init.lua`: `lsp = { servers = { swift = "sourcekit-lsp" } }`.
- Install the server with Xcode or the Swift toolchain, which ships `sourcekit-lsp`.

## Build & Install

```sh
zig build-exe official-plugins/sourcekit-lsp/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/sourcekit-lsp/plugin.wasm

pb plugin install official-plugins/sourcekit-lsp
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
