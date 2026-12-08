//! `pb` — Pilobolus CLI client and headless workspace server binary.

use anyhow::{Context, Result, bail};
use editor_protocol::{ServerMessage, ViewportSize, WriterEndpoint, read_frame};
use editor_server::{
    ConfigPaths, EditorConfig, LUACATS_DEFINITIONS, Services, UnixSocketServer, WorkspaceServer,
    load_config_with_cache,
};
use editor_tui::{ClientAction, RawTerminalGuard, TuiClient};
use pilobolus::{
    connect_or_spawn_unix_stream_with_config, default_socket_path, detect_workspace_root,
};
use std::io::{self, BufReader, Read};
use std::path::{Path, PathBuf};
use std::sync::mpsc;
use std::thread;
use std::time::Duration;

enum ModeArg {
    Client { file: Option<PathBuf> },
    Server,
    LogPath,
    PrintLuaCats,
}

struct CliArgs {
    mode: ModeArg,
    socket_path: Option<PathBuf>,
    config_path: Option<PathBuf>,
}

fn parse_args(mut args: impl Iterator<Item = String>) -> Result<Option<CliArgs>> {
    let mut is_server = false;
    let mut is_log_path = false;
    let mut is_print_luacats = false;
    let mut socket_path: Option<PathBuf> = None;
    let mut config_path: Option<PathBuf> = None;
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
            "--print-luacats" => {
                is_print_luacats = true;
            }
            "--socket" => {
                let val = args
                    .next()
                    .ok_or_else(|| anyhow::anyhow!("--socket requires a path argument"))?;
                socket_path = Some(PathBuf::from(val));
            }
            "--config" => {
                let val = args
                    .next()
                    .ok_or_else(|| anyhow::anyhow!("--config requires a path argument"))?;
                config_path = Some(PathBuf::from(val));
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

    let flag_count =
        usize::from(is_server) + usize::from(is_log_path) + usize::from(is_print_luacats);
    if flag_count > 1 {
        bail!("--server, --log-path, and --print-luacats cannot be combined");
    }

    let mode = match (is_server, is_log_path, is_print_luacats, file) {
        (false, false, false, file) => ModeArg::Client { file },
        (true, false, false, None) => ModeArg::Server,
        (false, true, false, None) => ModeArg::LogPath,
        (false, false, true, None) => ModeArg::PrintLuaCats,
        (_, _, _, Some(path)) => bail!(
            "--server, --log-path, and --print-luacats take no file, got {}",
            path.display()
        ),
        (_, _, _, None) => bail!("conflicting server/utility flags"),
    };
    Ok(Some(CliArgs {
        mode,
        socket_path,
        config_path,
    }))
}

fn print_usage() {
    println!(
        "pb — Pilobolus\n\n\
         USAGE:\n    \
         pb [--socket <path>] [--config <path>] [file]\n    \
         pb --server [--socket <path>] [--config <path>]\n    \
         pb --log-path [--socket <path>]\n    \
         pb --print-luacats\n    \
         pb query [--json] <symbol|def|refs|grep|deps|status|messages|...> (see pb query --help)\n    \
         pb shell                Run your shell, recording commands (OSC 133) into *capture*\n    \
         pb run -- <cmd> [args]  Run one command and record it\n\n\
         LOGGING:\n    \
         The server logs one line per protocol message. A server that pb starts\n    \
         writes to the file `pb --log-path` prints, so `tail -f \"$(pb --log-path)\"`\n    \
         follows it; `pb --server` writes to stderr. RUST_LOG sets the level\n    \
         (default info,editor_server=debug; trace adds full messages).\n\n\
         KEYBINDINGS:\n    \
         Helix / Vim modal bindings (`dialect = \"helix\" | \"vim\"` in init.lua)\n    \
         : /      Command and search prompts (in Normal mode)\n    \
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

fn run_client(socket_path: &Path, config_path: Option<&Path>, file: Option<PathBuf>) -> Result<()> {
    // Establish/spawn server connection before switching terminal to raw mode so startup
    // errors print normally.
    let stream = connect_or_spawn_unix_stream_with_config(socket_path, config_path)?;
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

fn run_server(socket_path: &Path, config_path: Option<&Path>, root: PathBuf) -> Result<()> {
    env_logger::Builder::from_env(
        env_logger::Env::default().default_filter_or("info,editor_server=debug"),
    )
    .format_timestamp_micros()
    .init();
    let paths = ConfigPaths::resolve(config_path)?;
    let config = match load_config_with_cache(&paths) {
        Ok((cfg, kind)) => {
            eprintln!(
                "pb-server: loaded config ({kind:?}) from {}",
                paths.config_path.display()
            );
            cfg
        }
        Err(err) => {
            eprintln!(
                "pb-server: warning: failed to load config {}: {err:#}; falling back to defaults",
                paths.config_path.display()
            );
            EditorConfig::default()
        }
    };
    let server = UnixSocketServer::bind_with_services(
        socket_path,
        WorkspaceServer::with_config(config, Some(paths)),
        Services::new(Some(root)),
    )?;
    server.run()
}

/// `pb query …`: exits 0 with results, 1 without, 2 on errors.
fn run_query_command(args: impl Iterator<Item = String>) -> ! {
    let cwd = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
    let code = match query_main(args, &cwd) {
        Ok(true) => 0,
        Ok(false) => 1,
        Err(e) => {
            eprintln!("pb query: {e:#}");
            2
        }
    };
    std::process::exit(code)
}

fn query_main(args: impl Iterator<Item = String>, cwd: &Path) -> Result<bool> {
    use pilobolus::query_cli::{QUERY_USAGE, parse_query_args, run_query, write_reply};
    let Some(q) = parse_query_args(args, cwd)? else {
        println!("{QUERY_USAGE}");
        return Ok(true);
    };
    let root = detect_workspace_root(cwd);
    let socket_path = match q.socket_path {
        Some(p) => p,
        None => default_socket_path(&root)?,
    };
    let cache_base = editor_index::paths::cache_base();
    let (reply, _) = run_query(&socket_path, &root, &cache_base, &q.query)?;
    let stdout = io::stdout();
    let mut out = io::BufWriter::new(stdout.lock());
    let n = write_reply(&mut out, &reply, q.json, cwd)?;
    std::io::Write::flush(&mut out)?;
    Ok(n > 0)
}

/// `pb shell` / `pb run [--socket p] [--config p] -- cmd…`: exits with the shell's (or the
/// command's) status.
fn run_shell_command(run: bool, mut args: impl Iterator<Item = String>) -> ! {
    let result = (|| -> Result<i32> {
        let mut socket: Option<PathBuf> = None;
        let mut config: Option<PathBuf> = None;
        let mut command = Vec::new();
        while let Some(a) = args.next() {
            match a.as_str() {
                "--socket" => {
                    socket = Some(args.next().context("--socket requires a path")?.into())
                }
                "--config" => {
                    config = Some(args.next().context("--config requires a path")?.into())
                }
                "--" => command.extend(args.by_ref()),
                "-h" | "--help" => {
                    println!(
                        "pb shell   run your shell, recording each command into the editor's *capture* buffer\npb run [--] <cmd> [args]   run one command and record it\n\nOptions: --socket <path>, --config <path>. See :output in the editor."
                    );
                    return Ok(0);
                }
                other if run && !other.starts_with('-') => {
                    command.push(a);
                    command.extend(args.by_ref());
                }
                other => bail!("unknown option: {other}"),
            }
        }
        if run && command.is_empty() {
            bail!("usage: pb run -- <command> [args]");
        }
        let cwd = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
        let root = detect_workspace_root(&cwd);
        let socket = match socket {
            Some(s) => s,
            None => default_socket_path(&root)?,
        };
        let runtime_dir = socket
            .parent()
            .map_or_else(std::env::temp_dir, Path::to_path_buf);
        let sink = pilobolus::shell::CaptureSink::connect(&socket, config.as_deref());
        pilobolus::shell::run(run.then_some(command), sink, &runtime_dir)
    })();
    match result {
        Ok(code) => std::process::exit(code),
        Err(e) => {
            eprintln!("pb: {e:#}");
            std::process::exit(2)
        }
    }
}

fn main() -> Result<()> {
    let mut args = std::env::args().skip(1).peekable();
    match args.peek().map(String::as_str) {
        Some("query") => {
            args.next();
            run_query_command(args);
        }
        Some("shell") => {
            args.next();
            run_shell_command(false, args);
        }
        Some("run") => {
            args.next();
            run_shell_command(true, args);
        }
        _ => {}
    }
    let Some(cli) = parse_args(args)? else {
        return Ok(());
    };
    if matches!(cli.mode, ModeArg::PrintLuaCats) {
        print!("{LUACATS_DEFINITIONS}");
        return Ok(());
    }

    let cwd = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
    let workspace_root = detect_workspace_root(&cwd);
    let socket_path = match cli.socket_path {
        Some(p) => p,
        None => default_socket_path(&workspace_root)?,
    };

    match cli.mode {
        ModeArg::Client { file } => run_client(&socket_path, cli.config_path.as_deref(), file),
        ModeArg::Server => run_server(&socket_path, cli.config_path.as_deref(), workspace_root),
        ModeArg::LogPath => {
            println!("{}", pilobolus::server_log_path(&socket_path).display());
            Ok(())
        }
        ModeArg::PrintLuaCats => unreachable!(),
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
        assert!(matches!(
            parse(&["--print-luacats"]).unwrap().unwrap().mode,
            ModeArg::PrintLuaCats
        ));
        let with_cfg = parse(&["--config", "/tmp/init.lua", "notes.txt"])
            .unwrap()
            .unwrap();
        assert_eq!(with_cfg.config_path, Some(PathBuf::from("/tmp/init.lua")));
        assert!(parse(&["--server", "--log-path"]).is_err());
        assert!(parse(&["--server", "--print-luacats"]).is_err());
        assert!(parse(&["--server", "notes.txt"]).is_err());
        assert!(parse(&["--log-path", "notes.txt"]).is_err());
        assert!(parse(&["--print-luacats", "notes.txt"]).is_err());
    }
}
