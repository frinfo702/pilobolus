# plugin-example

Sample Pilobolus plugins: WASI 0.3 components written in Rust with the SDK in
[`../plugin-sdk`](../plugin-sdk), against the host API in
[`crates/editor_plugin/wit/plugin.wit`](../crates/editor_plugin/wit/plugin.wit). This is its
own Cargo workspace, outside the editor's: one crate per plugin, each directory holding the
source, the `plugin.toml` and the built `<name>.wasm`.

To use one, copy its directory to `~/.config/pilobolus/plugins/<name>/` and
enable it in `init.lua`:

```lua
pb.setup({
    plugins = {
        case = { allow = { "buffer.read", "buffer.edit" } },
        sort = { allow = { "buffer.read", "buffer.edit" } },
        trim = { allow = { "buffer.read", "buffer.edit" } },
    },
})
```

Then `:case.upper`, `:sort.asc`, `:trim.trailing` and the other commands are
there; save a buffer with `trim` enabled and its trailing whitespace goes too.

## example

Needs `buffer.read` and `buffer.edit`.

| Command | What it does |
| --- | --- |
| `:example.upper` | Uppercases the buffer, one edit per changed line. If the buffer changed in between, it reads it again and retries. |
| `:example.count` | Shows the line and word count, and records it in the message history under `plugin:example`. |
| `:example.events` | Shows the last 8 buffer events it received. It subscribes to all of them. |
| `:example.nap [ms]` | Sleeps through `wasi:clocks` (100 ms by default). |
| `:example.spin` | Loops forever, to show the host stopping a call that runs past its time limit. |
| `:example.crash` | Traps, to show the host starting a fresh instance on the next call. |

## surround

Needs `buffer.read` and `buffer.edit`.

| Command | What it does |
| --- | --- |
| `:surround.add <pair>` | Wraps every selection in a pair and keeps the selections on the wrapped text. A pair is `(`, `[`, `{`, `<`, a quote, or any two characters as `<open><close>`. |
| `:surround.delete` | Removes the pair from selections that start and end with one. |

For example, `e` on `word` followed by `:surround.add (` gives `(word)`, still selected.

## case

Needs `buffer.read` and `buffer.edit`.

| Command | What it does |
| --- | --- |
| `:case.upper` / `:case.lower` | Uppercases or lowercases each selection, or the word under the cursor. |
| `:case.snake` / `:case.kebab` / `:case.camel` | Rewrites each selection in snake_case, kebab-case or lowerCamelCase. |

Selections stay on the transformed text.

## sort

Needs `buffer.read` and `buffer.edit`.

| Command | What it does |
| --- | --- |
| `:sort.asc` / `:sort.desc` | Sorts the selected lines (the whole buffer when nothing is selected), byte order. |
| `:sort.unique` | Sorts and drops duplicate lines. |

## trim

Needs `buffer.read` and `buffer.edit`.

| Command | What it does |
| --- | --- |
| `:trim.trailing` | Removes spaces and tabs at the ends of lines. |

The plugin also subscribes to saves and trims the buffer on each save.

## todo

Needs `buffer.read` and `query`.

| Command | What it does |
| --- | --- |
| `:todo.list` | Finds `TODO` and `FIXME` across the workspace through the index (`pb query grep`), and lists them in the message history. |
| `:todo.count` | Counts them in the buffer. |

On save, it records how many to-dos the saved buffer has, if it has any.

## Build

```sh
./build.sh   # cargo build --release --target wasm32-wasip3, then copies each component next to its plugin.toml
```

`rust-toolchain.toml` pins Rust 1.100.0 with the `wasm32-wasip3` target. The `.wasm` files
are committed, because the editor's tests load them. Rebuild them after changing a plugin,
the SDK or the WIT.

## Install

Copy a plugin's `plugin.toml` and `.wasm` to `plugins/<name>/` next to your `init.lua`
(`$XDG_CONFIG_HOME/pilobolus/plugins/<name>/`), and allow what it asks for:

```lua
pb.setup({
  plugins = {
    example = { allow = { "buffer.read", "buffer.edit" } },
    surround = { allow = { "buffer.read", "buffer.edit" } },
    todo = { allow = { "buffer.read", "query" } },
  },
  -- Plugin commands can be bound to keys, per dialect and mode.
  keymap = {
    helix = { normal = { ["<space>s"] = "surround.add (" } },
  },
})
```

A plugin gets only the permissions that both its `plugin.toml` asks for and `allow` lists.
If the component imports an interface it was not granted, it is not loaded, and the reason is
recorded in the message history.

Plugins load in the background when the server starts. Until a plugin has loaded, or if it
failed to load, its commands say why they are not there. Changes to `plugins` take effect on
the next start, not on `:reload`.

## Limits

- **Time:** each call, buffer events included, may take 5 s. Time spent in host calls and
  sleeping counts.
- **Memory:** a plugin may use one linear memory of up to 64 MiB. A composition of several
  modules with their own memories is refused.
- **Failures:** a call that fails, traps or runs past the limit is stopped, and the plugin
  starts fresh on its next call.
- **Messages:** a call's messages are cut at 4 KiB each, and only its first 100 are kept.
- **Event queue:** up to 1024 buffer events wait per plugin. Past that, new ones are dropped.
  An event handler that runs out of time drops the events waiting behind it, and its errors
  are shown at most once every 10 s.
- **Host calls:** a plugin runs at most 2 queries or language server requests at once.
  `lsp` may not send lifecycle (`initialize`, `shutdown`, `exit`, `$/…`) or document sync
  (`…/did…`) methods.
- **WASI:** filesystem and sockets are never linked.
