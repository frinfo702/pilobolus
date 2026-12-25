# Dev containers

`:devcontainer` reopens the editor in the workspace's dev container: the client stays in your
terminal, and its server, language servers, the index and plugins run in the container, with
the container's toolchain.

1. `devcontainer up --workspace-folder <root>` starts (or reuses) the container. It reads
   `devcontainer.json`, features, Dockerfiles and compose files.
2. A Linux `pb` of the server's version is copied to `~/.cache/pilobolus/pb-<version>` in the
   container, under the home of its `remoteUser`. The first time, the release for the
   container's architecture is downloaded and streamed into the container; nothing is written
   on this machine. `settings.exe` copies a Linux `pb` of your own instead, every time, to
   `~/.cache/pilobolus/pb-dev`.
3. The client reconnects through `docker exec -i … pb proxy` (see `editor.reconnect` in
   [docs/plugins.md](../../docs/plugins.md)) to a server in the container, on the file it was
   showing when that file is in the workspace.

The commands `devcontainer` (`npm install -g @devcontainers/cli`), `docker` and `sh` must be
in the `PATH` of the workspace server; `curl` and `tar` too, for the release. Release builds
link glibc dynamically, so the container needs glibc, plus `sh`, `cat`, `awk` and `uname`. On
Alpine (musl) or distroless images, build a static `pb`
(`zig build -Dtarget=x86_64-linux-musl`) and set `settings.exe` to it.

## Limits

- The buffer must be saved first: the server in the container opens the file from disk, and
  unsaved changes would stay behind in the host's server. `:devcontainer` refuses until then.
- Once moved, the client trusts the container's server as it trusted the host's: a plugin
  installed in the container can reconnect the client again, through a command run on this
  machine, as far as that plugin's `permissions.exec` allows.

- `pb run` and `pb shell` from a host shell still run on the host and reach the host's server.
- Yanks reach the host clipboard through OSC 52, but `"+p`/`"*p` read the container's
  clipboard, which usually has none.
- The server in the container reads the container's configuration
  (`~/.config/pilobolus/init.lua` there), and the plugins installed there; a workspace's
  `.pilobolus/init.lua` is reviewed only by a client run inside the container.

Detaching (`Ctrl+Q`) leaves the server running in the container, as on the host. To stop it,
run the cached binary as the same user, from the same folder, with that user's home (`<home>`,
such as `/home/vscode`):

```sh
docker exec -u <remoteUser> -w <remoteWorkspaceFolder> -e HOME=<home> <container> \
  <home>/.cache/pilobolus/pb-<version> server stop
```

(`pb-dev` in place of `pb-<version>` when `settings.exe` is set.)

## Configuration

```lua
return {
  plugins = {
    devcontainer = {
      settings = {
        exe = "/path/to/linux/pb", -- optional: copied in instead of the release
      },
    },
  },
}
```

## Build & Install

```sh
zig build-exe official-plugins/devcontainer/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/devcontainer/plugin.wasm

pb plugin install official-plugins/devcontainer
```

Restart the workspace server (`pb server stop`, then `pb`) to load it.
