# CSS Language Server

Official Pilobolus LSP tool plugin for CSS support from VS Code Language Servers.

- Registers the `vscode-css-language-server` tool (`vscode-css-language-server --stdio`).
- Select it for `css` in `init.lua`: `lsp = { servers = { css = "vscode-css-language-server" } }`.
- Install the server with `npm install -g vscode-langservers-extracted`.

## Build & Install

```sh
zig build-exe official-plugins/vscode-css-language-server/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/vscode-css-language-server/plugin.wasm

pb plugin install official-plugins/vscode-css-language-server
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
