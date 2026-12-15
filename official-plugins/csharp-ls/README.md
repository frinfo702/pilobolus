# C# Language Server

Official Pilobolus LSP tool plugin for C# support through csharp-ls, a lightweight Roslyn-based language server.

- Registers the `csharp-ls` tool (`csharp-ls`).
- Select it for `csharp` in `init.lua`: `lsp = { servers = { csharp = "csharp-ls" } }`.
- Install the server with `dotnet tool install --global csharp-ls`.

## Build & Install

```sh
zig build-exe official-plugins/csharp-ls/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/csharp-ls/plugin.wasm

pb plugin install official-plugins/csharp-ls
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
