# YAML Language Server

Official Pilobolus LSP tool plugin for schema-aware YAML support through yaml-language-server.

- Registers the `yaml-language-server` tool (`yaml-language-server --stdio`).
- Select it for `yaml` in `init.lua`: `lsp = { servers = { yaml = "yaml-language-server" } }`.
- Install the server with `npm install -g yaml-language-server`.

## Build & Install

```sh
zig build-exe official-plugins/yaml-language-server/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/yaml-language-server/plugin.wasm

pb plugin install official-plugins/yaml-language-server
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
