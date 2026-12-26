# CLI & server

Pilobolus runs as a single `pb` binary that acts as both the terminal client and the headless workspace server. When you run `pb`, it connects to the workspace's server over a Unix socket, starting one automatically if needed.

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/frinfo702/pilobolus/main/install.sh | sh
```

Prebuilt binaries are published for Linux (`x86_64`, `aarch64`) and macOS (`aarch64`) and installed to `~/.local/bin`.

| Variable | Effect |
| --- | --- |
| `PB_INSTALL_DIR` | Target directory instead of `~/.local/bin` |
| `PB_VERSION` | Specific release tag, e.g. `v0.2.11` |
| `PB_REPO` | Alternative GitHub repository (`owner/repo`) |

## Updating

```sh
pb update           # install the latest release
pb update v0.2.11   # install a specific tag
pb update --check   # check for a newer release without installing
```

Running servers stay on their current version until restarted. After updating, stop the server and reconnect:

```sh
pb server stop && pb
```

## Commands

| Command | Description |
| --- | --- |
| `pb [file]` | Open the terminal editor (`Ctrl+S` saves, `Ctrl+Q` detaches). |
| `pb --server [--socket <path>]` | Start the headless workspace server directly. |
| `pb server status [--socket <path>]` | Check whether the workspace server is running. |
| `pb server stop [--socket <path>]` | Shut down the workspace server. |
| `pb query [--json] <command> [args]` | Query symbols, definitions, references, or grep. See [pb query API](pb-query.md). |
| `pb shell` | Start `$SHELL` under a pseudo-terminal and record commands into `*capture*`. See [Command capture](capture.md). |
| `pb run -- <cmd> [args]` | Run a single command under a pseudo-terminal and record its output. |
| `pb proxy` | Relay stdin/stdout to the workspace server (used by `editor.reconnect` and [Dev containers](../official-plugins/devcontainer/)). |
| `pb plugin install <path\|url>` | Install a Wasm plugin from a local directory, `.wasm` file, or URL. |
| `pb plugin list` | List installed plugins and their granted permissions. |
| `pb plugin remove <id>` | Uninstall a plugin. |
| `pb --version` | Print the binary version. |
| `pb --log-path` | Print the server log file path for the current workspace. |

## Options and environment variables

A workspace is detected by walking up from the current directory to the nearest `.git` or `.jj` directory. Each workspace gets its own socket and server.

| Flag | Environment variable | Purpose |
| --- | --- | --- |
| `--socket <path>` | `PB_SOCKET` | Override the workspace Unix socket path. |
| `--config <path>` | `PB_CONFIG` | Load an alternate `init.lua` file. |
| `--server-exe <path>` | `PB_SERVER_EXE` | Use a different binary when auto-starting the server. |

Configuration lives at `$XDG_CONFIG_HOME/pilobolus/init.lua` (`~/.config/pilobolus/init.lua`). For repository-local overrides, see [Project configuration](project-config.md).

## Building from source

The repository includes a Nix dev shell (`nix develop` or `direnv`) with the required Zig toolchain.

```sh
zig build                 # build zig-out/bin/pb
zig build run -- [file]   # build and attach to the workspace server
zig build test            # run unit and fixture tests
```

For local iteration without touching your main config or socket, use `scripts/dev`:

```sh
scripts/dev build
scripts/dev run [file]    # rebuild, restart dev server, open client
scripts/dev stop          # stop the dev server
```

`scripts/dev` keeps its config in `.pb/config/pilobolus/init.lua` and its socket/log under `.pb/`.
