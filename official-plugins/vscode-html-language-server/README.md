# HTML Language Server

Official Pilobolus LSP tool plugin for HTML support from VS Code Language Servers.

- Registers the `vscode-html-language-server` tool (`vscode-html-language-server --stdio`).
- Select it for `html` in `init.lua`: `lsp = { servers = { html = "vscode-html-language-server" } }`.
- Install the server with `npm install -g vscode-langservers-extracted`.

## Build & Install

```sh
zig build-exe official-plugins/vscode-html-language-server/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/vscode-html-language-server/plugin.wasm

pb plugin install official-plugins/vscode-html-language-server
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
