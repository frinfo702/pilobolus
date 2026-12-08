//! `pb query` against a real socket server and against the index alone, through the `pb`
//! binary. Pins the output formats documented in `docs/pb-query.md`.

use editor_index::{Index, IndexOptions};
use editor_server::{EditorConfig, Services, UnixSocketServer, WorkspaceServer};
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

const LIB: &str = "mod geo;\nuse crate::geo::Circle;\n\npub fn total(c: &Circle) -> f64 {\n    c.area() + c.area()\n}\n";
const GEO: &str = "pub struct Circle {\n    pub r: f64,\n}\n\nimpl Circle {\n    pub fn area(&self) -> f64 {\n        3.14 * self.r * self.r\n    }\n}\n";
const APP: &str = "from shapes import Square\n\ndef main():\n    return Square().area()\n";
const SHAPES: &str = "class Square:\n    def area(self):\n        return 1\n";

struct Fixture {
    _tmp: tempfile::TempDir,
    root: PathBuf,
    /// `$XDG_CACHE_HOME` for the `pb` child processes.
    xdg_cache: PathBuf,
    socket: PathBuf,
}

impl Fixture {
    fn new() -> Self {
        let tmp = tempfile::tempdir().unwrap();
        let base = std::fs::canonicalize(tmp.path()).unwrap();
        let root = base.join("ws");
        for (rel, text) in [
            ("src/lib.rs", LIB),
            ("src/geo.rs", GEO),
            ("py/app.py", APP),
            ("py/shapes.py", SHAPES),
        ] {
            let p = root.join(rel);
            std::fs::create_dir_all(p.parent().unwrap()).unwrap();
            std::fs::write(p, text).unwrap();
        }
        std::fs::create_dir_all(root.join(".git")).unwrap();
        let xdg_cache = base.join("cache");
        // Build the index the way a previous server run would have left it.
        let dir = editor_index::paths::index_dir(&xdg_cache.join("pilobolus"), &root);
        let mut opts = IndexOptions::new(root.clone(), dir);
        opts.threads = 1;
        let index = Index::open(opts).unwrap();
        index.handle().sync();
        drop(index);
        Self {
            socket: base.join("pb.sock"),
            _tmp: tmp,
            root,
            xdg_cache,
        }
    }

    fn start_server(&self) -> editor_server::UnixSocketServerHandle {
        let mut services = Services::new(Some(self.root.clone()));
        services.set_cache_base(self.xdg_cache.join("pilobolus"));
        let server = WorkspaceServer::with_config(EditorConfig::default(), None);
        UnixSocketServer::bind_with_services(&self.socket, server, services)
            .unwrap()
            .spawn()
    }

    fn pb(&self, cwd: &Path, args: &[&str]) -> Output {
        Command::new(env!("CARGO_BIN_EXE_pb"))
            .arg("query")
            .arg("--socket")
            .arg(&self.socket)
            .args(args)
            .current_dir(cwd)
            .env("XDG_CACHE_HOME", &self.xdg_cache)
            .env_remove("RUST_LOG")
            .output()
            .unwrap()
    }

    fn stdout(&self, args: &[&str]) -> String {
        let out = self.pb(&self.root, args);
        assert!(
            out.status.code() == Some(0),
            "pb query {args:?}: {:?}\n{}",
            out.status,
            String::from_utf8_lossy(&out.stderr)
        );
        String::from_utf8(out.stdout).unwrap()
    }
}

/// Replaces `"generation":N` with `"generation":G` so outputs compare across runs.
fn normalize(s: &str) -> String {
    let mut out = String::new();
    let mut rest = s;
    while let Some(i) = rest.find("\"generation\":") {
        let (head, tail) = rest.split_at(i + "\"generation\":".len());
        out.push_str(head);
        out.push('G');
        rest = tail.trim_start_matches(|c: char| c.is_ascii_digit());
    }
    out.push_str(rest);
    out
}

fn check_formats(fx: &Fixture) {
    // Text: path:line:col: text, 1-based, paths relative to the working directory.
    assert_eq!(
        fx.stdout(&["def", "Circle"]),
        "src/geo.rs:1:12: pub struct Circle {\n"
    );
    assert_eq!(
        fx.stdout(&["grep", "self.r"]),
        "src/geo.rs:7:16:         3.14 * self.r * self.r\n"
    );
    // JSON Lines: one object per result, fields in a fixed order.
    assert_eq!(
        normalize(&fx.stdout(&["--json", "symbol", "Square", "--exact"])),
        concat!(
            r#"{"path":"py/shapes.py","line":1,"col":7,"end_line":1,"end_col":13,"text":"class Square:","name":"Square","kind":"class","source":"tags","stale":false,"generation":G}"#,
            "\n"
        )
    );
    assert_eq!(
        normalize(&fx.stdout(&["--json", "grep", "-e", "s[q]uare\\(", "-i"])),
        concat!(
            r#"{"path":"py/app.py","line":4,"col":12,"end_line":4,"end_col":19,"text":"    return Square().area()","source":"trigram","stale":false,"generation":G}"#,
            "\n"
        )
    );
    assert_eq!(
        normalize(&fx.stdout(&["--json", "deps", "src/lib.rs"])),
        concat!(
            r#"{"path":"src/lib.rs","line":1,"module":"geo","targets":["src/geo.rs"],"generation":G}"#,
            "\n",
            r#"{"path":"src/lib.rs","line":2,"module":"crate::geo::Circle","targets":["src/geo.rs"],"generation":G}"#,
            "\n"
        )
    );
    // References by position: `area` in `pub fn area` on line 6 of geo.rs.
    let refs = fx.stdout(&["refs", "src/geo.rs:6:12"]);
    assert_eq!(
        refs,
        "py/app.py:4:21:     return Square().area()\nsrc/lib.rs:5:7:     c.area() + c.area()\nsrc/lib.rs:5:18:     c.area() + c.area()\n"
    );
    // Paths are relative to wherever pb runs.
    let out = fx.pb(&fx.root.join("src"), &["def", "total"]);
    assert_eq!(
        String::from_utf8(out.stdout).unwrap(),
        "lib.rs:4:8: pub fn total(c: &Circle) -> f64 {\n"
    );
    // Status is one JSON object.
    let status: serde_json::Value =
        serde_json::from_str(fx.stdout(&["--json", "status"]).trim()).unwrap();
    assert_eq!(status["index"]["files"], 4);
    assert_eq!(status["index"]["state"], "idle");
    // No results: exit 1, nothing printed. Bad usage: exit 2.
    let none = fx.pb(&fx.root, &["def", "no_such_symbol"]);
    assert_eq!((none.status.code(), none.stdout.len()), (Some(1), 0));
    let bad = fx.pb(&fx.root, &["frobnicate"]);
    assert_eq!(bad.status.code(), Some(2));
}

#[test]
fn query_a_running_server() {
    let fx = Fixture::new();
    let server = fx.start_server();
    check_formats(&fx);

    // Messages go through the server's history.
    let mut conn = editor_server::connect_unix(&fx.socket).unwrap();
    use editor_protocol::{ClientMessage, MessageLevel, MessageSender};
    conn.send(&ClientMessage::PostMessage {
        level: MessageLevel::Warning,
        source: "test".into(),
        text: "hello from a plugin".into(),
    })
    .unwrap();
    drop(conn);
    // The connection is gone once the server has read everything it sent; a status query on
    // a fresh connection is answered after it.
    let msgs = loop {
        let out = fx.pb(&fx.root, &["--json", "messages", "--level", "warning"]);
        let s = String::from_utf8(out.stdout).unwrap();
        if s.contains("hello from a plugin") {
            break s;
        }
        std::thread::yield_now();
    };
    let line: serde_json::Value = serde_json::from_str(msgs.lines().last().unwrap()).unwrap();
    assert_eq!(line["level"], "warning");
    assert_eq!(line["source"], "client:test");
    // Fields come in a fixed order.
    let raw = msgs.lines().last().unwrap();
    assert!(raw.starts_with(r#"{"seq":"#), "{raw}");
    assert!(raw.contains(r#","level":"warning","source":"client:test","text":"hello from a plugin","timestamp_ms":"#), "{raw}");
    server.shutdown().unwrap();
}

#[test]
fn without_a_server_query_reads_the_index_and_starts_nothing() {
    let fx = Fixture::new();
    check_formats(&fx);
    assert!(!fx.socket.exists(), "pb query must never start a server");
    let out = fx.pb(&fx.root, &["messages"]);
    assert_eq!(out.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&out.stderr).contains("no server is running"));
}

#[test]
fn without_a_server_or_an_index_query_says_so() {
    let fx = Fixture::new();
    std::fs::remove_dir_all(&fx.xdg_cache).unwrap();
    let out = fx.pb(&fx.root, &["def", "Circle"]);
    assert_eq!(out.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&out.stderr).contains("has no index yet"));
    assert!(!fx.socket.exists());
    assert!(!fx.xdg_cache.exists(), "a read-only query creates nothing");
}
