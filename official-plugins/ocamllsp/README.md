# OCaml Language Server

Official Pilobolus language plugin for OCaml through `ocamllsp`.

- Registers the `ocaml` language (`.ml`, `.mli`) with `ocamllsp` as its server. No `init.lua` binding is needed.
- Install the server with `opam install ocaml-lsp-server`.

## Build & Install

```sh
zig build-exe official-plugins/ocamllsp/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/ocamllsp/plugin.wasm

pb plugin install official-plugins/ocamllsp
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
