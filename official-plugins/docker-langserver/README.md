# Dockerfile Language Server

Official Pilobolus language plugin for Dockerfile through `docker-langserver`.

- Registers the `dockerfile` language (`.dockerfile`, `Dockerfile`, `Containerfile`) with `docker-langserver --stdio` as its server. No `init.lua` binding is needed.
- Install the server with `npm install -g dockerfile-language-server-nodejs`.

## Build & Install

```sh
zig build-exe official-plugins/docker-langserver/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/docker-langserver/plugin.wasm

pb plugin install official-plugins/docker-langserver
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
