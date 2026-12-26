# Pilobolus

A terminal text editor with a headless workspace server, written in Zig. The client and the
server speak a framed protocol over a Unix socket: one server per workspace owns the
documents, views, index, language servers and captured commands, and any number of clients
attach to it.

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/frinfo702/pilobolus/main/install.sh | sh
```

The script downloads the `pb` release binary for Linux x86_64, Linux aarch64 or macOS aarch64
and puts it in `~/.local/bin`. `PB_INSTALL_DIR` and `PB_VERSION` (a tag such as `v0.1.0`)
override the install directory and the release, and `PB_REPO` points the script at a fork.

`pb update` replaces the installed binary with the latest release (`pb update v0.1.0` installs
that one instead; `pb update --check` only looks). It leaves running servers alone: each keeps
its version until it restarts, so run `pb server stop`, then `pb`, to switch to the new one.
`pb --version` prints the binary's version.

Pushing a `v*` tag runs the `Release` workflow, which builds the three binaries and attaches
them to the release.

## Build and run

The dev shell (`direnv`, or `nix develop`) provides Zig 0.17.1, the version `build.zig.zon`
requires.

```sh
zig build                 # zig-out/bin/pb
zig build run -- [file]   # attach to the workspace's server, starting it when needed
```

For local development, `scripts/dev build` builds `zig-out/bin/pb`, `scripts/dev run [file]`
rebuilds, restarts the dev server and runs the client, and `scripts/dev stop` stops the dev
server. `scripts/dev` keeps only the dev config under `.pb/config/pilobolus/init.lua` and
the dev socket and log under `.pb/`, passed with `PB_CONFIG` and `PB_SOCKET`; plugins, cache
and data use your normal user directories. Edit `.pb/config/pilobolus/init.lua` for
development settings. `scripts/dev plugin <args>` runs the same `pb plugin` CLI, so
`scripts/dev plugin install official-plugins/zig` installs into the normal plugin directory;
restart with `scripts/dev run` after installing. Build an official plugin's `plugin.wasm`
first when it is missing (`official-plugins/README.md`).

`pb` starts its own binary as `pb --server` when no server listens on the workspace's socket.
`--socket` and `--config` choose another socket or `init.lua`; `PB_SOCKET` and `PB_CONFIG`
do the same when those options are not given, and `PB_SERVER_EXE` or `--server-exe` chooses
another server binary for tests.

## Commands

| Command | What it does |
| --- | --- |
| `pb [file]` | The editor client. `Ctrl+S` saves, `Ctrl+Q` detaches. |
| `pb --server [--socket <path>]` | The headless workspace server. |
| `pb server stop\|status [--socket <path>]` | Stops or checks the server over its socket. |
| `pb query [--json] <command> [args]` | Asks the server (or a read-only index) about the code. See [docs/pb-query.md](docs/pb-query.md). |
| `pb proxy` | The workspace's server on stdin and stdout, for a client a plugin moved there (`editor.reconnect`); the [`devcontainer`](official-plugins/devcontainer/) plugin runs it in a dev container. |
| `pb run -- <cmd> [args]` | Runs one command under a pseudo-terminal and records it. |
| `pb shell` | Runs `$SHELL` under a pseudo-terminal, recording each command. |
| `pb update [--check] [<tag>]` | Replaces this binary with a release; servers switch when they restart. |
| `pb --version` | Prints the version. |
| `pb --log-path` | Prints where a started server logs. |

Files, buffers, search and replace, indentation and the system clipboard are described in
[docs/editing.md](docs/editing.md). Captured commands go to the read-only `*capture*` buffer
(`:output`); see [docs/capture.md](docs/capture.md). Configuration lives in `init.lua` (see
[docs/themes](docs/themes) for complete examples): dialect, editor and syntax settings, the
index, language servers, capture limits, theme, keymap and outside-write behavior. With
`project_config = true` there, a workspace's `.pilobolus/init.lua` is merged over it once you
trust it; see [docs/project-config.md](docs/project-config.md).

## Test

```sh
zig build test                       # all tests, including the fixtures in testdata/ (needs python3
                                     # for the notebook bridge's check; the Nix shell has it)
zig build test -Dtest-filter=<text>  # only tests whose names contain <text>
PB_UPDATE_FIXTURES=1 zig build test  # rewrite the fixtures (dialect, document, server, .snap, TUI)
zig fmt --check build.zig build.zig.zon *.zig app bench capture clock core diff index \
    lsp lua official-plugins protocol regex rope server shell sum_tree testdata text tools tui unicode
```

`testdata/` holds the protocol, CRDT, capture, TUI, server and index fixtures the tests
replay. The `.snap` files under `testdata/snap/` are whole rendered terminals for the
end-to-end client cases.

## Benchmarks

```sh
zig build bench -Doptimize=ReleaseFast > zig-bench.json
python3 bench/compare.py bench/baseline.json zig-bench.json
```

`bench/` times the rope, editor-core, server and socket paths. `bench/baseline.json` keeps the
numbers the Rust implementation recorded before the cutover for comparison; it is data, not
code. Build in release: the debug build is far slower.

## Layout

| Path | What lives there |
| --- | --- |
| `main.zig` | The `pb` binary: argument parsing, client and server dispatch. |
| `app/` | Workspace and socket paths, the query CLI, starting the server. |
| `official-plugins/` | Official Wasm plugins and LSP tool registrations. |
| `protocol/` | Wire messages, serde, input events, layouts and widths. |
| `tui/` | The client view state, rendering, input decoding and the terminal. |
| `server/` | Documents, views, diffs, prompts, capture, IPC, index/LSP services, config. |
| `core/` | The editing engine: commands, selections, dialects, syntax, undo. |
| `rope/`, `text/`, `sum_tree/` | The CRDT text buffer and its trees (the vendored Zed design). |
| `index/` | The SQLite workspace index and trigram search. |
| `lsp/` | Language-server clients and supervision. |
| `capture/` | OSC 133 command capture. |
| `shell/` | `pb run` and `pb shell` under a pseudo-terminal. |
| `lua/` | The sandboxed Lua 5.4 configuration VM. |
| `regex/`, `unicode/` | The regex engine and character tables the editor needs. |
| `site/` | Official website (Remix): documentation and plugin marketplace. |
| `testdata/`, `bench/`, `tools/` | Fixtures, benchmarks and table generators. |

## License

GPL-3.0-or-later; see [LICENSE](LICENSE) and [LICENSE-APACHE](LICENSE-APACHE).
