# pilobolus-plugin

The Rust SDK for Pilobolus plugins: `wit-bindgen` bindings for the host API in
[`crates/editor_plugin/wit/plugin.wit`](../crates/editor_plugin/wit/plugin.wit) (through
`wit/deps/plugin`, a link to it), plus a few helpers:

- `Buffer`: `info`, `lines`, `read_all` (a whole snapshot at one version) and `update`.
  `update` plans edits from a snapshot and retries when the buffer changed in between.
- `TextEdit::replace` / `TextEdit::insert`, `pos`, `Selection::range`.
- `info` / `warn` / `error`, to post to the message history.
- `sleep_ms`, through `wasi:clocks`.

A plugin is a `cdylib` that implements `Guest` and exports it:

```rust
use pilobolus_plugin::*;

struct Hello;

impl Guest for Hello {
    fn register() -> Registration {
        Registration { commands: vec!["hi".into()], events: vec![] }
    }

    async fn run(_command: String, ctx: CommandContext) -> Result<Option<String>, String> {
        let info = Buffer(ctx.buffer).info().await?;
        Ok(Some(format!("{} lines", info.line_count)))
    }

    async fn on_event(_event: BufferEvent) -> Result<(), String> {
        Ok(())
    }
}

export_plugin!(Hello);
```

Build it with `cargo build --release --target wasm32-wasip3`, and ship the `.wasm` with a
`plugin.toml`. [`../plugin-example`](../plugin-example) has three plugins built this way.
