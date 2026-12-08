# plugin-example

A sample Pilobolus plugin: a WASI 0.3 component built from Rust with `wit-bindgen`, against
the host API in [`crates/editor_plugin/wit/plugin.wit`](../crates/editor_plugin/wit/plugin.wit).
It is its own Cargo project, outside the editor's workspace.

| Command | What it does | Needs |
| --- | --- | --- |
| `:example.upper` | Uppercases the buffer, one edit per changed line; reads again and retries if the buffer changed in between | `buffer.read`, `buffer.edit` |
| `:example.count` | Shows the line and word count, and records it in the message history under `plugin:example` | `buffer.read` |
| `:example.nap [ms]` | Sleeps through `wasi:clocks` (100 ms by default) | none |
| `:example.spin` | Loops forever, to show the host stopping a call that runs past its time limit | none |
| `:example.crash` | Traps, to show the host starting a fresh instance on the next call | none |

## Build

```sh
./build.sh   # cargo build --release --target wasm32-wasip3, then copies the component to example.wasm
```

`rust-toolchain.toml` pins Rust 1.100.0 with the `wasm32-wasip3` target. `wit/example.wit`
is the editor's `plugin` world (`wit/deps/plugin`, a link to `crates/editor_plugin/wit`) plus
the WASI monotonic clock.

`example.wasm` is committed, since the editor's tests load it: rebuild it after changing
`src/` or the WIT.

## Install

Copy `plugin.toml` and `example.wasm` to `plugins/example/` next to your `init.lua`
(`$XDG_CONFIG_HOME/pilobolus/plugins/example/`), and allow what it asks for:

```lua
pb.setup({
  plugins = {
    example = { allow = { "buffer.read", "buffer.edit" } },
  },
})
```

A plugin gets only the permissions that both its `plugin.toml` asks for and `allow` lists. If
the component imports an interface it was not granted, it is not loaded, and the reason is
recorded in the message history. Plugins load in the background when the server starts:
until one has loaded, or if it failed to, its commands say why they are not there. Changes to
`plugins` take effect on the next start, not on `:reload`.

## Limits

Each call may take 5 s, time spent in host calls and sleeping included, and a plugin may use
one linear memory of up to 64 MiB (a composition of several modules with their own memories
is refused). A call that fails, traps or runs past the limit is stopped, and the plugin
starts fresh on its next call. A call's messages are cut at 4 KiB, and only its first 100 are
kept. WASI filesystem and sockets are never linked.
