//! `gx` — Galaxy Editor CLI client and headless workspace server binary.

use anyhow::{Context, Result, bail};
use editor_protocol::{ServerMessage, ViewportSize, WriterEndpoint, read_frame};
use editor_server::{UnixSocketServer, WorkspaceServer};
use editor_tui::{ClientAction, RawTerminalGuard, TuiClient};
use galaxy::{connect_or_spawn_unix_stream, default_socket_path};
use std::io::{self, BufReader, Read};
use std::path::{Path, PathBuf};
use std::sync::mpsc;
use std::thread;
use std::time::Duration;

enum ModeArg {
    Client { file: Option<PathBuf> },
    Server,
}

struct CliArgs {
    mode: ModeArg,
    socket_path: Option<PathBuf>,
}

fn parse_args() -> Result<Option<CliArgs>> {
    let mut args = std::env::args().skip(1);
    let mut is_server = false;
    let mut socket_path: Option<PathBuf> = None;
    let mut file: Option<PathBuf> = None;

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "-h" | "--help" => {
                print_usage();
                return Ok(None);
            }
            "-V" | "--version" => {
                println!("gx {}", env!("CARGO_PKG_VERSION"));
                return Ok(None);
            }
            "--server" => {
                is_server = true;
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

    let mode = if is_server {
        ModeArg::Server
    } else {
        ModeArg::Client { file }
    };
    Ok(Some(CliArgs { mode, socket_path }))
}

fn print_usage() {
    println!(
        "gx — Galaxy Editor\n\n\
         USAGE:\n    \
         gx [--socket <path>] [file]\n    \
         gx --server [--socket <path>]\n\n\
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
    client.start_session("gx", file.as_deref().map(absolutize), current_size)?;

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
    let server = UnixSocketServer::bind(socket_path, WorkspaceServer::new())?;
    server.run()
}

fn main() -> Result<()> {
    let Some(cli) = parse_args()? else {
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
    }
}
