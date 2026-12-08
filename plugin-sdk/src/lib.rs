//! The Rust SDK for Pilobolus plugins.
//!
//! A plugin implements [`Guest`] and exports it with [`export_plugin!`]:
//!
//! ```ignore
//! use pilobolus_plugin::*;
//!
//! struct Hello;
//!
//! impl Guest for Hello {
//!     fn register() -> Registration {
//!         Registration { commands: vec!["hi".into()], events: vec![] }
//!     }
//!
//!     async fn run(_command: String, ctx: CommandContext) -> Result<Option<String>, String> {
//!         let info = Buffer(ctx.buffer).info().await?;
//!         Ok(Some(format!("{} lines", info.line_count)))
//!     }
//!
//!     async fn on_event(_event: BufferEvent) -> Result<(), String> {
//!         Ok(())
//!     }
//! }
//!
//! export_plugin!(Hello);
//! ```
//!
//! The bindings follow `crates/editor_plugin/wit/plugin.wit` in the editor's repository: the
//! interfaces are under [`pilobolus::plugin`], their types re-exported here. Build with
//! `cargo build --release --target wasm32-wasip3` and ship the `.wasm` with a `plugin.toml`.

/// The generated bindings, re-exported below.
#[doc(hidden)]
pub mod bindings {
    wit_bindgen::generate!({
        path: "wit",
        world: "pilobolus:sdk/sdk",
        pub_export_macro: true,
        export_macro_name: "export_plugin",
        default_bindings_module: "pilobolus_plugin::bindings",
        generate_all,
    });
}

pub use bindings::{
    BufferEvent, CommandContext, Guest, Registration, export_plugin, pilobolus, wasi,
};
pub use pilobolus::plugin::types::{
    BufferChanged, BufferFocused, BufferId, BufferInfo, Change, EditError, EventKind, Position,
    Range, Selection, TextEdit, ViewId,
};
pub use pilobolus::plugin::ui::Level;
pub use pilobolus::plugin::{buffer_edit, buffer_read, lsp, query, ui};

/// Lines read per host call by [`Buffer::read_all`].
const READ_WINDOW: u32 = 1000;

/// `line`:`col`, 0-based, the column in UTF-8 bytes.
pub fn pos(line: u32, col: u32) -> Position {
    Position { line, col }
}

impl TextEdit {
    /// Replaces `range` with `text`.
    pub fn replace(range: Range, text: impl Into<String>) -> Self {
        Self {
            range,
            text: text.into(),
        }
    }

    /// Inserts `text` at `at`.
    pub fn insert(at: Position, text: impl Into<String>) -> Self {
        Self::replace(Range { start: at, end: at }, text)
    }
}

impl Selection {
    /// The selection as a range, start before end.
    pub fn range(&self) -> Range {
        let (a, h) = (self.anchor, self.head);
        if (a.line, a.col) <= (h.line, h.col) {
            Range { start: a, end: h }
        } else {
            Range { start: h, end: a }
        }
    }
}

/// A buffer, by its id. Reading needs `buffer.read`, editing `buffer.edit`.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Buffer(pub BufferId);

/// A buffer's lines at one version, as [`Buffer::read_all`] read them.
#[derive(Clone, Debug)]
pub struct Snapshot {
    pub info: BufferInfo,
    pub lines: Vec<String>,
}

impl Buffer {
    pub async fn info(self) -> Result<BufferInfo, String> {
        buffer_read::info(self.0).await
    }

    /// Lines `start..end`, clamped to the buffer.
    pub async fn lines(self, start: u32, end: u32) -> Result<Vec<String>, String> {
        buffer_read::lines(self.0, start, end).await
    }

    /// Every line, read a window at a time. The buffer may change between windows; a
    /// snapshot whose version moved is read again, a few times.
    pub async fn read_all(self) -> Result<Snapshot, String> {
        for _ in 0..3 {
            let info = self.info().await?;
            let mut lines = Vec::with_capacity(info.line_count as usize);
            let mut start = 0;
            while start < info.line_count {
                let end = start.saturating_add(READ_WINDOW).min(info.line_count);
                lines.extend(self.lines(start, end).await?);
                start = end;
            }
            if self.info().await?.version == info.version {
                return Ok(Snapshot { info, lines });
            }
        }
        Err("the buffer kept changing while it was read".into())
    }

    /// Applies the edits `plan` makes from a snapshot, as one undo step. If the buffer
    /// changed in between, reads it again and asks `plan` again, up to three times. Returns
    /// how many edits applied; `plan` returning none changes nothing.
    pub async fn update(
        self,
        mut plan: impl FnMut(&Snapshot) -> Vec<TextEdit>,
    ) -> Result<usize, String> {
        for _ in 0..3 {
            let snapshot = self.read_all().await?;
            let edits = plan(&snapshot);
            let count = edits.len();
            if count == 0 {
                return Ok(0);
            }
            match buffer_edit::apply(self.0, snapshot.info.version, edits).await {
                Ok(_) => return Ok(count),
                Err(EditError::Stale(_)) => continue,
                Err(EditError::Invalid(e) | EditError::Unavailable(e)) => return Err(e),
            }
        }
        Err("the buffer kept changing; try again".into())
    }
}

/// Posts to the message history, under `plugin:<name>`.
pub fn info(text: &str) {
    ui::message(Level::Info, text);
}

pub fn warn(text: &str) {
    ui::message(Level::Warning, text);
}

pub fn error(text: &str) {
    ui::message(Level::Error, text);
}

/// Waits `ms` milliseconds. Time spent waiting counts against the call's time limit.
pub async fn sleep_ms(ms: u64) {
    wasi::clocks::monotonic_clock::wait_for(ms.saturating_mul(1_000_000)).await;
}
