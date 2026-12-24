# Svelte Language Server

Official Pilobolus language plugin for Svelte through `svelteserver`.

- Registers the `svelte` language (`.svelte`) with `svelteserver --stdio` as its server. No `init.lua` binding is needed.
- Install the server with `npm install -g svelte-language-server`.

## Build & Install

```sh
zig build-exe official-plugins/svelteserver/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/svelteserver/plugin.wasm

pb plugin install official-plugins/svelteserver
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
