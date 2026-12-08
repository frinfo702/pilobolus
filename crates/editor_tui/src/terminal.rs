//! Safe `rustix::termios` raw-mode guard and Kitty/bracketed-paste terminal setup.

use anyhow::{Context, Result};
use editor_protocol::ViewportSize;
use rustix::termios::{OptionalActions, Termios, tcgetattr, tcgetwinsize, tcsetattr};
use std::io::{self, Write};
use std::os::fd::AsFd;

const ENTER_SEQUENCES: &[u8] = b"\x1b[?1049h\x1b[?2004h\x1b[>1u";
const LEAVE_SEQUENCES: &[u8] = b"\x1b[<u\x1b[?2004l\x1b[?25h\x1b[0m\x1b[?1049l";

/// Enters raw mode, alternate screen, bracketed paste, and Kitty keyboard protocol,
/// restoring the original terminal state unconditionally on [`Drop`].
pub struct RawTerminalGuard {
    original_termios: Termios,
}

impl RawTerminalGuard {
    pub fn enter() -> Result<Self> {
        let stdin = io::stdin();
        let original_termios =
            tcgetattr(stdin.as_fd()).context("failed to read terminal termios attributes")?;
        let mut raw = original_termios.clone();
        raw.make_raw();
        tcsetattr(stdin.as_fd(), OptionalActions::Flush, &raw)
            .context("failed to switch terminal into raw mode")?;

        let mut stdout = io::stdout();
        stdout
            .write_all(ENTER_SEQUENCES)
            .context("failed to enable alternate screen and Kitty keyboard protocol")?;
        stdout.flush()?;

        Ok(Self { original_termios })
    }

    /// Queries the current terminal window size in character cells.
    pub fn current_size() -> Result<ViewportSize> {
        let stdout = io::stdout();
        let ws = tcgetwinsize(stdout.as_fd()).context("failed to query terminal window size")?;
        Ok(ViewportSize::new(ws.ws_col.max(1), ws.ws_row.max(1)))
    }
}

impl Drop for RawTerminalGuard {
    fn drop(&mut self) {
        let mut stdout = io::stdout();
        let _ = stdout.write_all(LEAVE_SEQUENCES);
        let _ = stdout.flush();
        let stdin = io::stdin();
        let _ = tcsetattr(
            stdin.as_fd(),
            OptionalActions::Drain,
            &self.original_termios,
        );
    }
}

/// Raw mode only, for passing a terminal through to a child (`pb shell`): the screen, paste
/// and keyboard modes stay as the child sets them. Restored on [`Drop`].
pub struct RawModeGuard {
    original_termios: Termios,
}

impl RawModeGuard {
    pub fn enter() -> Result<Self> {
        let stdin = io::stdin();
        let original_termios =
            tcgetattr(stdin.as_fd()).context("failed to read terminal termios attributes")?;
        let mut raw = original_termios.clone();
        raw.make_raw();
        tcsetattr(stdin.as_fd(), OptionalActions::Drain, &raw)
            .context("failed to switch terminal into raw mode")?;
        Ok(Self { original_termios })
    }
}

impl Drop for RawModeGuard {
    fn drop(&mut self) {
        let _ = tcsetattr(
            io::stdin().as_fd(),
            OptionalActions::Drain,
            &self.original_termios,
        );
    }
}
