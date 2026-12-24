# TexLab LaTeX Language Server

Official Pilobolus language plugin for LaTeX through `texlab`.

- Registers the `latex` language (`.tex`, `.sty`, `.cls`) with `texlab` as its server. No `init.lua` binding is needed.
- Install the server with `brew install texlab`.

## Build & Install

```sh
zig build-exe official-plugins/texlab/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/texlab/plugin.wasm

pb plugin install official-plugins/texlab
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
