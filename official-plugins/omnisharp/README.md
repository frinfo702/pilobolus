# OmniSharp C# Language Server

Official Pilobolus LSP tool plugin for C# support through OmniSharp, powered by Roslyn workspaces.

- Registers the `omnisharp` tool (`OmniSharp --languageserver`).
- Select it for `csharp` in `init.lua`: `lsp = { servers = { csharp = "omnisharp" } }`.
- Install the server with the OmniSharp release archive and put `OmniSharp` on `PATH`.

## Build & Install

```sh
zig build-exe official-plugins/omnisharp/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/omnisharp/plugin.wasm

pb plugin install official-plugins/omnisharp
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
