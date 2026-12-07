//! `pb` — Pilobolus CLI client and headless workspace server binary.

use anyhow::{Context, Result, bail};
use editor_protocol::{ServerMessage, ViewportSize, WriterEndpoint, read_frame};
use editor_server::{UnixSocketServer, WorkspaceServer};
use editor_tui::{ClientAction, RawTerminalGuard, TuiClient};
use pilobolus::{connect_or_spawn_unix_stream, default_socket_path};
use std::io::{self, BufReader, Read};
use std::path::{Path, PathBuf};
use std::sync::mpsc;
use std::thread;
use std::time::Duration;

enum ModeArg {
    Client { file: Option<PathBuf> },
    Server,
    LogPath,
}

struct CliArgs {
    mode: ModeArg,
    socket_path: Option<PathBuf>,
}

fn parse_args(mut args: impl Iterator<Item = String>) -> Result<Option<CliArgs>> {
    let mut is_server = false;
    let mut is_log_path = false;
    let mut socket_path: Option<PathBuf> = None;
    let mut file: Option<PathBuf> = None;

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "-h" | "--help" => {
                print_usage();
                return Ok(None);
            }
            "-V" | "--version" => {
                println!("pb {}", env!("CARGO_PKG_VERSION"));
                return Ok(None);
            }
            "--server" => {
                is_server = true;
            }
            "--log-path" => {
                is_log_path = true;
            }
            "--socket" => {
                let val = args
                    .next()
                    .ok_or_else(|| anyhow::anyhow!("--socket requires a path argument"))?;
                socket_path = Some(PathBuf::from(val));
            }
            flag if flag.starts_with('-') => {
                bail!("unknown option: {flag}");
            }
            path => {
                if file.is_some() {
                    bail!("unexpected extra argument: {path}");
                }
                file = Some(PathBuf::from(path));
            }
        }
    }

    let mode = match (is_server, is_log_path, file) {
        (false, false, file) => ModeArg::Client { file },
        (true, false, None) => ModeArg::Server,
        (false, true, None) => ModeArg::LogPath,
        (true, true, _) => bail!("--server and --log-path cannot be combined"),
        (_, _, Some(path)) => bail!(
            "--server and --log-path take no file, got {}",
            path.display()
        ),
    };
    Ok(Some(CliArgs { mode, socket_path }))
}

fn print_usage() {
    println!(
        "pb — Pilobolus\n\n\
         USAGE:\n    \
         pb [--socket <path>] [file]\n    \
         pb --server [--socket <path>]\n    \
         pb --log-path [--socket <path>]\n\n\
         LOGGING:\n    \
         The server logs one line per protocol message. A server that pb starts\n    \
         writes to the file `pb --log-path` prints, so `tail -f \"$(pb --log-path)\"`\n    \
         follows it; `pb --server` writes to stderr. RUST_LOG sets the level\n    \
         (default info,editor_server=debug; trace adds full messages).\n\n\
         KEYBINDINGS:\n    \
         Helix modal bindings (Normal / Select / Insert)\n    \
         Ctrl+S   Save current file\n    \
         Ctrl+Q   Detach and exit"
    );
}

enum UiEvent {
    Stdin(Vec<u8>),
    StdinEof,
    Server(ServerMessage),
    ServerClosed,
}

fn absolutize(path: &Path) -> String {
    if path.is_absolute() {
        path.to_string_lossy().into_owned()
    } else if let Ok(cwd) = std::env::current_dir() {
        cwd.join(path).to_string_lossy().into_owned()
    } else {
        path.to_string_lossy().into_owned()
    }
}

fn run_client(socket_path: &Path, file: Option<PathBuf>) -> Result<()> {
    // Establish/spawn server connection before switching terminal to raw mode so startup
    // errors print normally.
    let stream = connect_or_spawn_unix_stream(socket_path)?;
    let reader_stream = stream.try_clone().context("failed to clone UnixStream")?;
    let mut client = TuiClient::new(WriterEndpoint::new(stream));

    let _raw_guard = RawTerminalGuard::enter()?;
    let mut current_size = RawTerminalGuard::current_size().unwrap_or(ViewportSize::new(80, 24));
    client.start_session("pb", file.as_deref().map(absolutize), current_size)?;

    let (tx, rx) = mpsc::channel::<UiEvent>();

    let tx_srv = tx.clone();
    thread::spawn(move || {
        let mut reader = BufReader::new(reader_stream);
        while let Ok(Some(msg)) = read_frame::<_, ServerMessage>(&mut reader) {
            if tx_srv.send(UiEvent::Server(msg)).is_err() {
                return;
            }
        }
        let _ = tx_srv.send(UiEvent::ServerClosed);
    });

    let tx_in = tx;
    thread::spawn(move || {
        let mut stdin = io::stdin();
        let mut buf = [0u8; 4096];
        loop {
            match stdin.read(&mut buf) {
                Ok(0) | Err(_) => {
                    let _ = tx_in.send(UiEvent::StdinEof);
                    break;
                }
                Ok(n) => {
                    if tx_in.send(UiEvent::Stdin(buf[..n].to_vec())).is_err() {
                        break;
                    }
                }
            }
        }
    });

    let mut stdout = io::stdout();

    loop {
        match rx.recv_timeout(Duration::from_millis(50)) {
            Ok(UiEvent::Server(msg)) => {
                if client.on_server(msg, false, &mut stdout)? == ClientAction::Quit {
                    break;
                }
            }
            Ok(UiEvent::Stdin(bytes)) => {
                if client.on_stdin(&bytes)? == ClientAction::Quit {
                    break;
                }
            }
            Ok(UiEvent::StdinEof | UiEvent::ServerClosed) => {
                let _ = client.send_detach();
                break;
            }
            Err(mpsc::RecvTimeoutError::Timeout) => {}
            Err(mpsc::RecvTimeoutError::Disconnected) => break,
        }

        if let Ok(new_size) = RawTerminalGuard::current_size()
            && new_size != current_size
        {
            current_size = new_size;
            client.on_resize(current_size)?;
        }
    }

    Ok(())
}

fn run_server(socket_path: &Path) -> Result<()> {
    env_logger::Builder::from_env(
        env_logger::Env::default().default_filter_or("info,editor_server=debug"),
    )
    .format_timestamp_micros()
    .init();
    let server = UnixSocketServer::bind(socket_path, WorkspaceServer::new())?;
    server.run()
}

fn main() -> Result<()> {
    let Some(cli) = parse_args(std::env::args().skip(1))? else {
        return Ok(());
    };
    let cwd = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
    let socket_path = match cli.socket_path {
        Some(p) => p,
        None => default_socket_path(&cwd)?,
    };

    match cli.mode {
        ModeArg::Client { file } => run_client(&socket_path, file),
        ModeArg::Server => run_server(&socket_path),
        ModeArg::LogPath => {
            println!("{}", pilobolus::server_log_path(&socket_path).display());
            Ok(())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parse(args: &[&str]) -> Result<Option<CliArgs>> {
        parse_args(args.iter().map(|a| a.to_string()))
    }

    #[test]
    fn modes_that_take_no_file_reject_one() {
        assert!(matches!(
            parse(&["notes.txt"]).unwrap().unwrap().mode,
            ModeArg::Client { file: Some(_) }
        ));
        assert!(matches!(
            parse(&["--server"]).unwrap().unwrap().mode,
            ModeArg::Server
        ));
        assert!(matches!(
            parse(&["--log-path"]).unwrap().unwrap().mode,
            ModeArg::LogPath
        ));
        assert!(parse(&["--server", "--log-path"]).is_err());
        assert!(parse(&["--server", "notes.txt"]).is_err());
        assert!(parse(&["--log-path", "notes.txt"]).is_err());
    }
}
