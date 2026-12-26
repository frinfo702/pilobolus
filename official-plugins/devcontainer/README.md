# Dev containers

`:devcontainer` reopens the editor inside the workspace's dev container. The terminal client stays local while the workspace server, language servers, index, and plugins run inside the container with its toolchain.

## How it works

1. Runs `devcontainer up --workspace-folder <root>` to start or reuse the container.
2. Installs a matching Linux `pb` binary to `~/.cache/pilobolus/pb-<version>` inside the container (or copies your own binary via `settings.exe` to `pb-dev`).
3. Reconnects the client over `docker exec -i … pb proxy` (see `editor.reconnect` in [Plugin API](../../docs/plugins.md)).

## Requirements

- **Host**: `devcontainer` (`npm install -g @devcontainers/cli`), `docker`, and `sh` in `PATH` (`curl` and `tar` for release downloads).
- **Container**: glibc (prebuilt releases link glibc) and POSIX shell utilities (`sh`, `id`, `awk`, `uname`, `cat`, `rm`, `mkdir`, `chmod`, `mv`, `test`). Distroless images are not supported; on Alpine/musl, build a static binary with `zig build -Dtarget=x86_64-linux-musl` and point `settings.exe` to it.

## Limits

- **Save before switching**: `:devcontainer` refuses if the current buffer has unsaved changes.
- **Explicit confirmation**: the client asks you to type `yes` before running `docker exec`.
- **Host vs. container**: `pb run` / `pb shell` on the host still talk to the host server. Yanks reach the host clipboard via OSC 52, while `"+p` reads the container's clipboard.
- **Container config**: the container server reads `~/.config/pilobolus/init.lua` and plugins inside the container.
- **Stopping the container server**: detaching (`Ctrl+Q`) leaves the server running. Stop it with:

```sh
docker exec -u <remoteUser> -w <remoteWorkspaceFolder> -e HOME=<home> <container> \
  <home>/.cache/pilobolus/pb-<version> server stop
```

(Use `pb-dev` instead of `pb-<version>` when `settings.exe` is set.)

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
