# Zig Language Plugin for Pilobolus

A reference Wasm plugin implementing both Backend API and UI API features:

- Registers `.zig` / `.zon` under language `zig` and configures `zls` as its LSP server (enabling inline diagnostics, hover, goto definition, and `:format` when `zls` is installed).
- `:zig-check`: Runs `zig ast-check` on the current file via `backend.exec` and publishes syntax errors inline via `backend.set_diagnostics`.
- `:zig-info`: Displays the active file path, language, and cursor position in a popup via `ui.show_popup`.

## Build & Install

```sh
zig build-exe official-plugins/zig/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/zig/plugin.wasm

pb plugin install official-plugins/zig
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file.zig>`) to load the newly installed plugin.
