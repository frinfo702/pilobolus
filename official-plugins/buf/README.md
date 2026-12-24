# Buf Protobuf Language Server

Official Pilobolus language plugin for Protocol Buffers through `buf`.

- Registers the `proto` language (`.proto`) with `buf lsp serve` as its server. No `init.lua` binding is needed.
- Install the server with `brew install bufbuild/buf/buf`.

## Build & Install

```sh
zig build-exe official-plugins/buf/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/buf/plugin.wasm

pb plugin install official-plugins/buf
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
