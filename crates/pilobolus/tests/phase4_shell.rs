//! `pb run` and `pb shell` against a real server: the records arrive whole, cleaned, with
//! exit codes, and the terminal output passes through untouched.

use editor_protocol::{
    CaptureRecord, ClientMessage, Event, MessageReceiver, MessageSender, PROTOCOL_VERSION,
    ServerMessage, Topic,
};
use editor_server::{EditorConfig, Services, UnixSocketServer, WorkspaceServer};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

struct Fixture {
    _tmp: tempfile::TempDir,
    base: PathBuf,
    socket: PathBuf,
    server: Option<editor_server::UnixSocketServerHandle>,
}

impl Fixture {
    fn new() -> Self {
        let tmp = tempfile::tempdir().unwrap();
        let base = std::fs::canonicalize(tmp.path()).unwrap();
        std::fs::create_dir_all(base.join("ws/.git")).unwrap();
        std::fs::create_dir_all(base.join("home")).unwrap();
        std::fs::write(base.join("home/.zshrc"), "PS1='$ '\n").unwrap();
        std::fs::write(base.join("home/.bashrc"), "PS1='$ '\n").unwrap();
        let socket = base.join("run/pb.sock");
        let mut services = Services::new(Some(base.join("ws")));
        services.set_cache_base(base.join("cache"));
        let server = UnixSocketServer::bind_with_services(
            &socket,
            WorkspaceServer::with_config(EditorConfig::default(), None),
            services,
        )
        .unwrap()
        .spawn();
        Self {
            _tmp: tmp,
            base,
            socket,
            server: Some(server),
        }
    }

    fn subscribe(
        &self,
    ) -> editor_protocol::StreamEndpoint<
        std::os::unix::net::UnixStream,
        std::os::unix::net::UnixStream,
    > {
        let mut conn = editor_server::connect_unix(&self.socket).unwrap();
        conn.send(&ClientMessage::Hello {
            protocol_version: PROTOCOL_VERSION,
            client_name: "test".into(),
        })
        .unwrap();
        conn.send(&ClientMessage::Subscribe {
            topics: vec![Topic::Capture],
        })
        .unwrap();
        conn
    }

    fn pb(&self, args: &[&str], shell: Option<&str>) -> Command {
        let mut c = Command::new(env!("CARGO_BIN_EXE_pb"));
        c.args(args)
            .arg("--socket")
            .arg(&self.socket)
            .current_dir(self.base.join("ws"))
            .env("HOME", self.base.join("home"))
            .env_remove("ZDOTDIR")
            .env_remove("PB_SHELL")
            .env_remove("BASH_ENV")
            .env("TERM", "xterm-256color");
        if let Some(sh) = shell {
            c.env("SHELL", sh);
        }
        c
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        if let Some(s) = self.server.take() {
            let _ = s.shutdown();
        }
    }
}

/// Finished records, until `n` arrived (10 s at most).
fn records(conn: &mut impl MessageReceiver<ServerMessage>, n: usize) -> Vec<CaptureRecord> {
    let deadline = Instant::now() + Duration::from_secs(10);
    let mut out = Vec::new();
    while out.len() < n && Instant::now() < deadline {
        match conn.recv() {
            Ok(Some(ServerMessage::Event(e))) => {
                if let Event::Capture(r) = *e {
                    out.push(r);
                }
            }
            Ok(Some(_)) => {}
            _ => break,
        }
    }
    out
}

fn which(cmd: &str) -> Option<PathBuf> {
    std::env::split_paths(&std::env::var_os("PATH")?)
        .map(|d| d.join(cmd))
        .find(|p| p.is_file())
}

#[test]
fn pb_run_records_one_command() {
    let fx = Fixture::new();
    let mut sub = fx.subscribe();
    let script = r#"printf '[  ] 0%%\r[==] 100%%\n'; printf '\033[31mred\033[0m\n'; exit 3"#;
    let out = fx
        .pb(&["run"], None)
        .args(["--", "sh", "-c", script])
        .stdin(Stdio::null())
        .output()
        .unwrap();
    assert_eq!(
        out.status.code(),
        Some(3),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    // The terminal sees the bytes as the command wrote them (colors included).
    let shown = String::from_utf8_lossy(&out.stdout);
    assert!(shown.contains("\x1b[31mred"), "{shown:?}");
    let recs = records(&mut sub, 1);
    assert_eq!(recs.len(), 1);
    assert_eq!(
        recs[0].command,
        format!("sh -c '{}'", script.replace('\'', r"'\''"))
    );
    assert_eq!(recs[0].output, "[==] 100%\nred\n");
    assert_eq!(recs[0].exit_code, Some(3));
    assert_eq!(
        recs[0].cwd.as_deref().map(Path::new),
        Some(fx.base.join("ws").as_path())
    );
}

fn shell_session(shell: &str) {
    let Some(path) = which(shell) else {
        eprintln!("skipping: no {shell}");
        return;
    };
    let fx = Fixture::new();
    let mut sub = fx.subscribe();
    let mut child = fx
        .pb(&["shell"], Some(path.to_str().unwrap()))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let mut stdin = child.stdin.take().unwrap();
    stdin
        .write_all(b"echo hi; false\nprintf 'a\\nb\\n'\nexit 4\n")
        .unwrap();
    drop(stdin);
    let recs = records(&mut sub, 3);
    let status = child.wait().unwrap();
    let mut err = String::new();
    std::io::Read::read_to_string(child.stderr.as_mut().unwrap(), &mut err).unwrap();
    let summary: Vec<(String, String, Option<i32>)> = recs
        .iter()
        .map(|r| (r.command.clone(), r.output.clone(), r.exit_code))
        .collect();
    assert_eq!(
        summary[..2],
        [
            ("echo hi; false".to_owned(), "hi\n".to_owned(), Some(1)),
            ("printf 'a\\nb\\n'".to_owned(), "a\nb\n".to_owned(), Some(0)),
        ],
        "{shell}: {summary:?}\n{err}"
    );
    assert_eq!(status.code(), Some(4), "{shell}: {err}");
    // The integration's scripts are gone, and nothing was written in the workspace.
    let left: Vec<_> = std::fs::read_dir(fx.socket.parent().unwrap())
        .unwrap()
        .filter_map(|e| e.ok().map(|e| e.file_name()))
        .filter(|n| n.to_string_lossy().starts_with("shell-"))
        .collect();
    assert!(left.is_empty(), "{left:?}");
    let ws: Vec<_> = std::fs::read_dir(fx.base.join("ws"))
        .unwrap()
        .map(|e| e.unwrap().file_name())
        .collect();
    assert_eq!(ws, [".git"]);
}

#[test]
fn pb_shell_records_zsh_commands() {
    shell_session("zsh");
}

#[test]
fn pb_shell_records_bash_commands() {
    // PS0 (bash 4.4+) marks where a command starts.
    let new_enough = which("bash").is_some_and(|b| {
        Command::new(b)
            .args(["-c", "[ ${BASH_VERSINFO[0]} -gt 4 ] || { [ ${BASH_VERSINFO[0]} -eq 4 ] && [ ${BASH_VERSINFO[1]} -ge 4 ]; }"])
            .status()
            .is_ok_and(|s| s.success())
    });
    if new_enough {
        shell_session("bash");
    } else {
        eprintln!("skipping: bash older than 4.4");
    }
}
