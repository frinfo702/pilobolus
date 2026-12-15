# Ruby Language Server

Official Pilobolus LSP tool plugin for Ruby support through Shopify's ruby-lsp, with diagnostics, navigation and formatting.

- Registers the `ruby-lsp` tool (`ruby-lsp`).
- Select it for `ruby` in `init.lua`: `lsp = { servers = { ruby = "ruby-lsp" } }`.
- Install the server with `gem install ruby-lsp`.

## Build & Install

```sh
zig build-exe official-plugins/ruby-lsp/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/ruby-lsp/plugin.wasm

pb plugin install official-plugins/ruby-lsp
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
