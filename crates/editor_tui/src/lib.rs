//! Minimal terminal view client, Kitty/CSI input decoder, incremental ANSI renderer,
//! and an in-memory [`VirtualTerminal`] for deterministic UI regression tests.

pub mod client;
pub mod grid;
pub mod input_decoder;
pub mod renderer;
pub mod style;
pub mod terminal;
pub mod vt;

pub use client::{ClientAction, ClientViewState, TuiClient};
pub use grid::{Cell, CellKind, ScreenGrid};
pub use input_decoder::{DecodedInput, InputDecoder};
pub use renderer::AnsiRenderer;
pub use style::{CellAttrs, CellStyle, Color, CursorShape, Theme};
pub use terminal::{RawModeGuard, RawTerminalGuard};
pub use vt::VirtualTerminal;
