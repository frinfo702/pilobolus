# Clojure Language Server

Official Pilobolus language plugin for Clojure through `clojure-lsp`.

- Registers the `clojure` language (`.clj`, `.cljs`, `.cljc`, `.edn`) with `clojure-lsp` as its server. No `init.lua` binding is needed.
- Install the server with `brew install clojure-lsp/brew/clojure-lsp-native`.

## Build & Install

```sh
zig build-exe official-plugins/clojure-lsp/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/clojure-lsp/plugin.wasm

pb plugin install official-plugins/clojure-lsp
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
