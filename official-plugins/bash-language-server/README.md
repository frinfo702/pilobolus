# Bash Language Server

Official Pilobolus LSP tool plugin for Bash and POSIX shell support with diagnostics from ShellCheck.

- Registers the `bash-language-server` tool (`bash-language-server start`).
- Select it for `shellscript` in `init.lua`: `lsp = { servers = { shellscript = "bash-language-server" } }`.
- Install the server with `npm install -g bash-language-server`.

## Build & Install

```sh
zig build-exe official-plugins/bash-language-server/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/bash-language-server/plugin.wasm

pb plugin install official-plugins/bash-language-server
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
