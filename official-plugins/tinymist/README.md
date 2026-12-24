# Tinymist Typst Language Server

Official Pilobolus language plugin for Typst through `tinymist`.

- Registers the `typst` language (`.typ`) with `tinymist` as its server. No `init.lua` binding is needed.
- Install the server with `brew install tinymist` or `cargo install --git https://github.com/Myriad-Dreamin/tinymist --locked tinymist-cli`.

## Build & Install

```sh
zig build-exe official-plugins/tinymist/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/tinymist/plugin.wasm

pb plugin install official-plugins/tinymist
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
