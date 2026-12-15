# JSON Language Server

Official Pilobolus LSP tool plugin for JSON support from VS Code Language Servers.

- Registers the `vscode-json-language-server` tool (`vscode-json-language-server --stdio`).
- Select it for `json` in `init.lua`: `lsp = { servers = { json = "vscode-json-language-server" } }`.
- Install the server with `npm install -g vscode-langservers-extracted`.

## Build & Install

```sh
zig build-exe official-plugins/vscode-json-language-server/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/vscode-json-language-server/plugin.wasm

pb plugin install official-plugins/vscode-json-language-server
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
