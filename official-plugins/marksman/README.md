# Marksman Markdown Language Server

Official Pilobolus language plugin for Markdown through `marksman`.

- Registers the `markdown` language (`.md`, `.markdown`) with `marksman server` as its server. No `init.lua` binding is needed.
- Install the server with `brew install marksman`.

## Build & Install

```sh
zig build-exe official-plugins/marksman/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/marksman/plugin.wasm

pb plugin install official-plugins/marksman
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
