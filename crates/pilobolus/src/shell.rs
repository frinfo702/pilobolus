//! `pb shell` and `pb run`: run a shell (or one command) under a pseudo-terminal, pass every
//! byte through untouched, and send the commands it runs to the workspace server as capture
//! records.
//!
//! `pb shell` finds commands by their OSC 133 marks. For zsh and bash it adds the marks
//! itself: a small integration script, kept in a private runtime directory (never in the
//! workspace), runs before the user's own startup files hand over. `pb run -- <cmd>` needs
//! no marks: the command is the record.

use crate::connect_or_spawn_unix_stream_with_config;
use anyhow::{Context, Result, bail};
use editor_capture::Recorder;
use editor_protocol::{
    CaptureEvent, ClientMessage, PROTOCOL_VERSION, Query, QueryReply, ServerMessage, ViewportSize,
    read_frame, write_frame,
};
use editor_tui::{RawModeGuard, RawTerminalGuard};
use portable_pty::{CommandBuilder, PtySize, native_pty_system};
use std::io::{BufReader, BufWriter, IsTerminal, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::mpsc;
use std::thread;
use std::time::Duration;

/// Where capture events go: the server, on a thread of its own so the terminal never waits
/// on the socket.
pub struct CaptureSink {
    tx: Option<mpsc::Sender<CaptureEvent>>,
}

impl CaptureSink {
    /// A sink that drops everything.
    pub fn off() -> Self {
        Self { tx: None }
    }

    /// Connects to (or starts) the workspace server. Without a server, or with capture off
    /// there, the shell still runs; only nothing is recorded.
    pub fn connect(socket_path: &Path, config_path: Option<&Path>) -> Self {
        match Self::try_connect(socket_path, config_path) {
            Ok(Some(sink)) => sink,
            Ok(None) => {
                eprintln!(
                    "pb: capture is off (capture.enabled = false); commands are not recorded"
                );
                Self::off()
            }
            Err(e) => {
                eprintln!("pb: commands are not recorded: {e:#}");
                Self::off()
            }
        }
    }

    fn try_connect(socket_path: &Path, config_path: Option<&Path>) -> Result<Option<Self>> {
        let stream = connect_or_spawn_unix_stream_with_config(socket_path, config_path)?;
        stream.set_read_timeout(Some(Duration::from_secs(5)))?;
        let mut writer = BufWriter::new(stream.try_clone()?);
        write_frame(
            &mut writer,
            &ClientMessage::Hello {
                protocol_version: PROTOCOL_VERSION,
                client_name: "pb-shell".into(),
            },
        )?;
        write_frame(
            &mut writer,
            &ClientMessage::Query {
                id: 1,
                query: Query::Status,
            },
        )?;
        writer.flush()?;
        let mut reader = BufReader::new(stream.try_clone()?);
        let enabled = loop {
            match read_frame::<_, ServerMessage>(&mut reader)?
                .context("the server closed the connection")?
            {
                ServerMessage::QueryResult {
                    id: 1,
                    reply: QueryReply::Status(s),
                } => break s.capture.is_some(),
                ServerMessage::QueryError { message, .. }
                | ServerMessage::Error { message, .. } => bail!("{message}"),
                _ => {}
            }
        };
        if !enabled {
            return Ok(None);
        }
        stream.set_read_timeout(None)?;
        // Drain replies (errors are logged by the server) so the socket never fills up.
        thread::spawn(
            move || while let Ok(Some(_)) = read_frame::<_, ServerMessage>(&mut reader) {},
        );
        let (tx, rx) = mpsc::channel::<CaptureEvent>();
        thread::spawn(move || {
            while let Ok(ev) = rx.recv() {
                let mut batch = vec![ev];
                batch.extend(rx.try_iter());
                for ev in batch {
                    if write_frame(&mut writer, &ClientMessage::Capture(ev)).is_err() {
                        return;
                    }
                }
                if writer.flush().is_err() {
                    return;
                }
            }
        });
        Ok(Some(Self { tx: Some(tx) }))
    }

    pub fn send(&self, events: Vec<CaptureEvent>) {
        if let Some(tx) = &self.tx {
            for ev in events {
                let _ = tx.send(ev);
            }
        }
    }

    /// Waits (briefly) for queued events to be written.
    pub fn close(mut self) {
        if let Some(tx) = self.tx.take() {
            drop(tx);
            thread::sleep(Duration::from_millis(50));
        }
    }
}

const ZSH_ENV: &str = r#"# pilobolus: OSC 133 marks for `pb shell`, then the user's own startup files.
if [[ -n "${PB_ORIG_ZDOTDIR+x}" ]]; then ZDOTDIR="$PB_ORIG_ZDOTDIR"; unset PB_ORIG_ZDOTDIR; else unset ZDOTDIR; fi
[[ -f "${ZDOTDIR:-$HOME}/.zshenv" ]] && builtin source "${ZDOTDIR:-$HOME}/.zshenv"
_pb_precmd() {
  local s=$?
  builtin printf '\e]133;D;%s\a\e]7;file://%s%s\a\e]133;A\a' "$s" "$HOST" "${PWD// /%20}"
  [[ $PS1 == *'133;B'* ]] || PS1="$PS1%{"$'\e]133;B\a'"%}"
}
_pb_preexec() { builtin printf '\e]133;C;cmdline=%s\a' "${1//[[:cntrl:]]/ }"; }
autoload -Uz add-zsh-hook
add-zsh-hook precmd _pb_precmd
add-zsh-hook preexec _pb_preexec
"#;

const BASH_RC: &str = r#"# pilobolus: the user's ~/.bashrc, then OSC 133 marks for `pb shell`.
[ -f ~/.bashrc ] && . ~/.bashrc
_pb_prompt() {
  local s=$?
  builtin printf '\e]133;D;%s\a\e]7;file://%s%s\a\e]133;A\a' "$s" "$HOSTNAME" "${PWD// /%20}"
}
PROMPT_COMMAND="_pb_prompt${PROMPT_COMMAND:+;$PROMPT_COMMAND}"
case "$PS1" in *'133;B'*) ;; *) PS1="$PS1"'\[\e]133;B\a\]' ;; esac
PS0='$(builtin printf "\e]133;C;cmdline=%s\a" "$(HISTTIMEFORMAT= builtin history 1 | sed "s/^ *[0-9]* *//")")'
"#;

/// A private directory for the integration scripts, removed on drop.
struct ScriptDir(PathBuf);

impl ScriptDir {
    fn new(runtime_dir: &Path) -> Result<Self> {
        let dir = runtime_dir.join(format!("shell-{}", std::process::id()));
        editor_index::paths::create_private_dir(&dir)?;
        Ok(Self(dir))
    }

    fn write(&self, name: &str, text: &str) -> Result<PathBuf> {
        use std::os::unix::fs::OpenOptionsExt;
        let p = self.0.join(name);
        let mut f = std::fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .open(&p)?;
        f.write_all(text.as_bytes())?;
        Ok(p)
    }
}

impl Drop for ScriptDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// The user's shell with marks added (when it knows how), and the directory holding them.
fn shell_command(runtime_dir: &Path) -> Result<(CommandBuilder, Option<ScriptDir>)> {
    let shell = std::env::var("SHELL")
        .ok()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "/bin/sh".into());
    let name = Path::new(&shell)
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or_default()
        .to_owned();
    let mut cmd = CommandBuilder::new(&shell);
    let dir = match name.as_str() {
        "zsh" => {
            let dir = ScriptDir::new(runtime_dir)?;
            dir.write(".zshenv", ZSH_ENV)?;
            if let Some(orig) = std::env::var_os("ZDOTDIR") {
                cmd.env("PB_ORIG_ZDOTDIR", orig);
            }
            cmd.env("ZDOTDIR", &dir.0);
            Some(dir)
        }
        "bash" => {
            let dir = ScriptDir::new(runtime_dir)?;
            let rc = dir.write("bashrc", BASH_RC)?;
            cmd.arg("--rcfile");
            cmd.arg(rc);
            Some(dir)
        }
        _ => {
            eprintln!(
                "pb: no shell integration for {name}; commands are recorded only if the shell emits OSC 133 marks"
            );
            None
        }
    };
    Ok((cmd, dir))
}

/// Runs `pb shell` (`command` = None) or `pb run -- command`; returns the exit code.
pub fn run(command: Option<Vec<String>>, sink: CaptureSink, runtime_dir: &Path) -> Result<i32> {
    if command.is_none() && std::env::var_os("PB_SHELL").is_some() {
        bail!("already inside pb shell");
    }
    let cwd = std::env::current_dir()?;
    let interactive = std::io::stdin().is_terminal();
    let size = RawTerminalGuard::current_size().unwrap_or(ViewportSize::new(80, 24));
    let pair = native_pty_system().openpty(PtySize {
        rows: size.height,
        cols: size.width,
        pixel_width: 0,
        pixel_height: 0,
    })?;
    let mut recorder = Recorder::new(u64::from(std::process::id()) << 32);
    recorder.set_width(size.width);
    let (cmd, _scripts) = match &command {
        Some(argv) => {
            let mut cmd = CommandBuilder::new(&argv[0]);
            cmd.args(&argv[1..]);
            let mut events = Vec::new();
            recorder.start_command(
                &shell_join(argv),
                Some(cwd.to_string_lossy().into_owned()),
                &mut events,
            );
            sink.send(events);
            (cmd, None)
        }
        None => shell_command(runtime_dir)?,
    };
    let mut cmd = cmd;
    cmd.cwd(&cwd);
    cmd.env("PB_SHELL", "1");
    let mut child = pair
        .slave
        .spawn_command(cmd)
        .context("cannot start the command")?;
    drop(pair.slave);
    let mut pty_out = pair.master.try_clone_reader()?;
    let mut pty_in = pair.master.take_writer()?;
    let _raw = if interactive {
        RawModeGuard::enter().ok()
    } else {
        None
    };

    if !interactive {
        // Input from a pipe or a file is not typed: like any command reading it, the PTY
        // should not echo it back into the output.
        no_echo(pair.master.as_raw_fd());
    }
    let veof = pair.master.get_termios().map_or(4, |t| {
        t.control_chars[nix::sys::termios::SpecialCharacterIndices::VEOF as usize]
    });
    thread::spawn(move || {
        let mut stdin = std::io::stdin();
        let mut buf = [0u8; 4096];
        let mut at_line_start = true;
        loop {
            match stdin.read(&mut buf) {
                Ok(0) | Err(_) => break,
                Ok(n) => {
                    at_line_start = buf[n - 1] == b'\n';
                    if pty_in
                        .write_all(&buf[..n])
                        .and_then(|()| pty_in.flush())
                        .is_err()
                    {
                        return;
                    }
                }
            }
        }
        // End of input: what Ctrl-D does (twice after a partial line). Dropping the writer
        // would type a newline first, so it is kept until the process exits.
        let eof = if at_line_start {
            vec![veof]
        } else {
            vec![veof, veof]
        };
        let _ = pty_in.write_all(&eof).and_then(|()| pty_in.flush());
        std::mem::forget(pty_in);
    });
    let (out_tx, out_rx) = mpsc::channel::<Vec<u8>>();
    thread::spawn(move || {
        let mut buf = [0u8; 16384];
        loop {
            match pty_out.read(&mut buf) {
                Ok(0) | Err(_) => return,
                Ok(n) => {
                    if out_tx.send(buf[..n].to_vec()).is_err() {
                        return;
                    }
                }
            }
        }
    });

    let mut stdout = std::io::stdout();
    let mut current = size;
    loop {
        match out_rx.recv_timeout(Duration::from_millis(50)) {
            Ok(bytes) => {
                // The terminal gets the bytes as they are; the recorder only watches.
                stdout.write_all(&bytes)?;
                stdout.flush()?;
                sink.send(recorder.feed(&bytes));
            }
            Err(mpsc::RecvTimeoutError::Timeout) => {
                if let Ok(Some(_)) = child.try_wait() {
                    // Output still in flight drains below.
                    break;
                }
            }
            Err(mpsc::RecvTimeoutError::Disconnected) => break,
        }
        if interactive
            && let Ok(s) = RawTerminalGuard::current_size()
            && s != current
        {
            current = s;
            recorder.set_width(s.width);
            let _ = pair.master.resize(PtySize {
                rows: s.height,
                cols: s.width,
                pixel_width: 0,
                pixel_height: 0,
            });
        }
    }
    while let Ok(bytes) = out_rx.recv_timeout(Duration::from_millis(100)) {
        stdout.write_all(&bytes)?;
        sink.send(recorder.feed(&bytes));
    }
    stdout.flush()?;
    let status = child.wait()?;
    let code = i32::try_from(status.exit_code()).unwrap_or(1);
    let mut events = Vec::new();
    recorder.end_command(command.is_some().then_some(code), &mut events);
    sink.send(events);
    sink.close();
    Ok(code)
}

fn no_echo(fd: Option<std::os::unix::io::RawFd>) {
    use nix::sys::termios::{LocalFlags, SetArg, tcgetattr, tcsetattr};
    if let Some(fd) = fd
        && let Ok(mut t) = tcgetattr(fd)
    {
        t.local_flags.remove(LocalFlags::ECHO);
        let _ = tcsetattr(fd, SetArg::TCSANOW, &t);
    }
}

/// A command line as a shell would read it back.
fn shell_join(argv: &[String]) -> String {
    argv.iter()
        .map(|a| {
            if !a.is_empty()
                && a.chars()
                    .all(|c| c.is_ascii_alphanumeric() || "-_./=:,+@%".contains(c))
            {
                a.clone()
            } else {
                format!("'{}'", a.replace('\'', r"'\''"))
            }
        })
        .collect::<Vec<_>>()
        .join(" ")
}

#[cfg(test)]
mod tests {
    #[test]
    fn command_lines_quote_what_needs_it() {
        let argv: Vec<String> = ["cargo", "test", "--", "it's", "a b", ""]
            .iter()
            .map(|s| (*s).to_owned())
            .collect();
        assert_eq!(
            super::shell_join(&argv),
            r"cargo test -- 'it'\''s' 'a b' ''"
        );
    }
}
