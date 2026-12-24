# CMake Language Server

Official Pilobolus language plugin for CMake through `neocmakelsp`.

- Registers the `cmake` language (`.cmake`, `CMakeLists.txt`) with `neocmakelsp stdio` as its server. No `init.lua` binding is needed.
- Install the server with `cargo install neocmakelsp`.

## Build & Install

```sh
zig build-exe official-plugins/neocmakelsp/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/neocmakelsp/plugin.wasm

pb plugin install official-plugins/neocmakelsp
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
