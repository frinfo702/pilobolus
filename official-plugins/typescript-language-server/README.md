# TypeScript Language Server

Official Pilobolus LSP tool plugin for JavaScript and TypeScript support through typescript-language-server and tsserver.

- Registers the `typescript-language-server` tool (`typescript-language-server --stdio`).
- Select it for `javascript`, `typescript`, `typescriptreact` in `init.lua`: `lsp = { servers = { javascript = "typescript-language-server" } }`.
- Install the server with `npm install -g typescript typescript-language-server`.

## Build & Install

```sh
zig build-exe official-plugins/typescript-language-server/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/typescript-language-server/plugin.wasm

pb plugin install official-plugins/typescript-language-server
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
