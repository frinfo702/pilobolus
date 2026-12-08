//! The client against `pb_fake_lsp`: text sync in both encodings, diagnostics, navigation,
//! messages, crashes, hangs, backoff and giving up.

use editor_lsp::{
    DocSync, FileDiagnostics, LspConfig, LspEvents, LspManager, ServerSpec, wire::path_to_uri,
};
use editor_protocol::{MessageLevel, Severity};
use rope::Point;
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Condvar, Mutex};
use std::time::Duration;
use text::{Buffer, BufferId, ReplicaId};

#[derive(Default)]
struct Seen {
    diagnostics: Vec<FileDiagnostics>,
    messages: Vec<(MessageLevel, String, String, bool)>,
}

#[derive(Default)]
struct Recorder {
    seen: Mutex<Seen>,
    cv: Condvar,
}

impl LspEvents for Recorder {
    fn diagnostics(&self, _language: &str, d: FileDiagnostics) {
        self.seen.lock().unwrap().diagnostics.push(d);
        self.cv.notify_all();
    }
    fn message(&self, level: MessageLevel, source: &str, text: &str, show: bool) {
        self.seen
            .lock()
            .unwrap()
            .messages
            .push((level, source.into(), text.into(), show));
        self.cv.notify_all();
    }
}

impl Recorder {
    /// Waits (on events, not by sleeping) until `pred` holds; panics after 10 s.
    fn wait<T>(&self, what: &str, mut pred: impl FnMut(&Seen) -> Option<T>) -> T {
        let guard = self.seen.lock().unwrap();
        let (mut guard, _) = self
            .cv
            .wait_timeout_while(guard, Duration::from_secs(10), |s| pred(s).is_none())
            .unwrap();
        pred(&mut guard).unwrap_or_else(|| panic!("timed out waiting for {what}"))
    }

    fn has_message(&self, needle: &str) -> bool {
        self.seen
            .lock()
            .unwrap()
            .messages
            .iter()
            .any(|m| m.2.contains(needle))
    }
}

struct Fixture {
    _tmp: tempfile::TempDir,
    root: PathBuf,
    events: Arc<Recorder>,
    lsp: LspManager,
}

fn fixture(init: Value, args: &[&str], timeout_ms: u64, max_restarts: u32) -> Fixture {
    let tmp = tempfile::tempdir().unwrap();
    let root = std::fs::canonicalize(tmp.path()).unwrap();
    let events = Arc::new(Recorder::default());
    let spec = ServerSpec {
        language: "fake".into(),
        command: env!("CARGO_BIN_EXE_pb_fake_lsp").into(),
        args: args.iter().map(|s| (*s).to_owned()).collect(),
        root_markers: vec![".git".into()],
        init_options: Some(init),
        settings: Some(json!({ "fake": { "inner": { "x": 1 } } })),
    };
    let lsp = LspManager::new(
        LspConfig {
            root: root.clone(),
            timeout: Duration::from_millis(timeout_ms),
            max_restarts,
            servers: vec![spec],
            language_of: Arc::new(|p: &Path| (p.extension()? == "rs").then(|| "fake".to_owned())),
        },
        Arc::clone(&events) as Arc<dyn LspEvents>,
    );
    Fixture {
        _tmp: tmp,
        root,
        events,
        lsp,
    }
}

impl Fixture {
    fn open(&self, doc: u64, rel: &str, buffer: &Buffer) -> PathBuf {
        let path = self.root.join(rel);
        std::fs::write(&path, buffer.text()).unwrap();
        self.lsp.sync(vec![DocSync::Open {
            doc,
            path: path.clone(),
            language: "fake".into(),
            snapshot: buffer.snapshot().clone(),
        }]);
        path
    }

    fn server_text(&self, path: &Path) -> String {
        let v = self
            .lsp
            .raw_request(path, "fake/text", json!({ "uri": path_to_uri(path) }))
            .unwrap()
            .unwrap();
        v.as_str().unwrap_or_default().to_owned()
    }

    fn state(&self) -> String {
        self.lsp.status()[0].state.clone()
    }
}

fn buffer(text: &str) -> Buffer {
    Buffer::new(ReplicaId::LOCAL, BufferId::new(1).unwrap(), text)
}

/// A deterministic pseudo-random sequence (no dependency on a seed crate).
struct Lcg(u64);
impl Lcg {
    fn next(&mut self, n: usize) -> usize {
        self.0 = self
            .0
            .wrapping_mul(6_364_136_223_846_793_005)
            .wrapping_add(1_442_695_040_888_963_407);
        ((self.0 >> 33) as usize) % n.max(1)
    }
}

#[test]
fn incremental_sync_matches_the_buffer_in_both_encodings() {
    for encoding in ["utf-16", "utf-8"] {
        let fx = fixture(json!({ "encoding": encoding }), &[], 5000, 3);
        assert_eq!(fx.state(), "stopped", "servers start lazily");
        let mut buf = buffer("fn main() {\n    let é😀 = 1;\n}\n");
        let path = fx.open(1, "a.rs", &buf);
        let pieces = ["x", "é", "😀", "\n", "ab\ncd", "", "ẞ\u{301}"];
        let mut rng = Lcg(7);
        for step in 0..300 {
            let len = buf.len();
            // Edits on char boundaries only.
            let text = buf.text();
            let bounds: Vec<usize> = (0..=len).filter(|&i| text.is_char_boundary(i)).collect();
            let a = bounds[rng.next(bounds.len())];
            let b = bounds[rng.next(bounds.len())];
            let (s, e) = (a.min(b), a.max(b).min(a.min(b) + 6));
            let e = (s..=e).rev().find(|&i| text.is_char_boundary(i)).unwrap();
            match rng.next(10) {
                0 => {
                    buf.undo();
                }
                1 => {
                    // Several edits in one transaction (like a multi-cursor insert).
                    let mid = bounds[rng.next(bounds.len())];
                    let (x, y) = (s.min(mid), s.max(mid));
                    if x < y {
                        buf.edit([(x..x, "<"), (y..y, ">")]);
                    }
                }
                _ => {
                    buf.edit([(s..e, pieces[rng.next(pieces.len())])]);
                }
            }
            // Sync only sometimes: changes accumulate between syncs.
            if step % 3 == 0 {
                fx.lsp.sync(vec![DocSync::Change {
                    doc: 1,
                    snapshot: buf.snapshot().clone(),
                }]);
            }
        }
        fx.lsp.sync(vec![DocSync::Change {
            doc: 1,
            snapshot: buf.snapshot().clone(),
        }]);
        assert_eq!(fx.server_text(&path), buf.text(), "{encoding}");
        assert_eq!(fx.state(), "running");
        assert_eq!(
            fx.lsp.encoding_for(&path),
            Some(editor_lsp::Encoding::from_name(Some(encoding)))
        );
    }
}

#[test]
fn diagnostics_come_in_byte_points_of_the_version_they_describe() {
    let fx = fixture(json!({}), &[], 5000, 3);
    let mut buf = buffer("let 😀 = ERR;\n");
    let path = fx.open(1, "a.rs", &buf);
    let first = fx
        .events
        .wait("diagnostics", |s| s.diagnostics.last().cloned());
    assert_eq!(first.path, path);
    assert_eq!(first.items.len(), 1);
    assert_eq!(
        (first.items[0].start, first.items[0].end),
        (Point::new(0, 11), Point::new(0, 14))
    );
    assert_eq!(first.items[0].severity, Severity::Error);
    assert_eq!(first.basis.as_ref().unwrap().version(), &buf.version());
    buf.edit([(0..0, "WARN\n")]);
    fx.lsp.sync(vec![DocSync::Change {
        doc: 1,
        snapshot: buf.snapshot().clone(),
    }]);
    let second = fx.events.wait("new diagnostics", |s| {
        (s.diagnostics.len() >= 2).then(|| s.diagnostics[1].clone())
    });
    let mut got: Vec<(Point, Severity)> =
        second.items.iter().map(|d| (d.start, d.severity)).collect();
    got.sort_by_key(|g| g.0);
    assert_eq!(
        got,
        vec![
            (Point::new(0, 0), Severity::Warning),
            (Point::new(1, 11), Severity::Error)
        ]
    );
    assert_eq!(second.basis.as_ref().unwrap().version(), &buf.version());
}

#[test]
fn navigation_answers_in_byte_points() {
    let fx = fixture(json!({}), &[], 5000, 3);
    // `é` is 2 bytes and 1 UTF-16 unit, `😀` 4 bytes and 2 units.
    let a = buffer("fn éhelper() {}\nfn other() {}\n");
    let b = buffer("// é\nfn main() { /*😀*/ éhelper(); éhelper() }\n");
    let pa = fx.open(1, "a.rs", &a);
    let pb = fx.open(2, "b.rs", &b);
    // Cursor inside the second `éhelper` call of b.rs (it starts at byte 33).
    let at = Point::new(1, 35);
    let defs = fx
        .lsp
        .locations("textDocument/definition", &pb, at)
        .unwrap()
        .unwrap();
    assert_eq!(defs.len(), 1);
    assert_eq!(
        (defs[0].path.clone(), defs[0].start, defs[0].end),
        (pa.clone(), Point::new(0, 3), Point::new(0, 11))
    );
    let refs = fx
        .lsp
        .locations("textDocument/references", &pa, Point::new(0, 5))
        .unwrap()
        .unwrap();
    let mut spots: Vec<Point> = refs.iter().map(|l| l.start).collect();
    spots.sort();
    assert_eq!(spots, vec![Point::new(1, 21), Point::new(1, 33)]);
    let hover = fx.lsp.hover(&pb, at).unwrap().unwrap();
    assert_eq!(hover, vec!["```", "fn éhelper", "```"]);
    let symbols = fx.lsp.document_symbols(&pa).unwrap().unwrap();
    let names: Vec<(&str, &str, Point)> = symbols
        .iter()
        .map(|s| (s.name.as_str(), s.kind.as_str(), s.location.start))
        .collect();
    assert_eq!(
        names,
        vec![
            ("éhelper", "function", Point::new(0, 3)),
            ("other", "function", Point::new(1, 3))
        ]
    );
    let ws = fx.lsp.workspace_symbols("main").unwrap().unwrap();
    assert_eq!(ws.len(), 1);
    assert_eq!(
        (ws[0].location.path.clone(), ws[0].location.start),
        (pb, Point::new(1, 3))
    );
    // A file no server covers.
    assert!(
        fx.lsp
            .locations("textDocument/definition", &fx.root.join("x.py"), at)
            .is_none()
    );
}

#[test]
fn messages_and_configuration() {
    let fx = fixture(json!({}), &["--show-message"], 5000, 3);
    let path = fx.open(1, "a.rs", &buffer("fn a() {}\n"));
    let msgs = fx.events.wait("messages", |s| {
        (s.messages.len() >= 2).then(|| s.messages.clone())
    });
    assert!(
        msgs.contains(&(
            MessageLevel::Info,
            "lsp:fake".into(),
            "fake ready".into(),
            false
        )),
        "{msgs:?}"
    );
    assert!(
        msgs.contains(&(
            MessageLevel::Warning,
            "lsp:fake".into(),
            "fake says hi".into(),
            true
        )),
        "{msgs:?}"
    );
    // workspace/configuration answered from settings, by dotted section.
    let config = loop {
        let v = fx
            .lsp
            .raw_request(&path, "fake/config", json!({}))
            .unwrap()
            .unwrap();
        if !v.is_null() {
            break v;
        }
        std::thread::yield_now();
    };
    assert_eq!(config, json!([{ "x": 1 }]));
}

#[test]
fn a_crash_restarts_the_server_and_reopens_documents() {
    let fx = fixture(json!({ "crash_on": "boom" }), &[], 5000, 3);
    let mut buf = buffer("fn boom() {}\nboom();\n");
    let path = fx.open(1, "a.rs", &buf);
    let err = fx
        .lsp
        .locations("textDocument/definition", &path, Point::new(1, 1))
        .unwrap()
        .unwrap_err();
    assert!(format!("{err}").contains("exited"), "{err}");
    fx.events.wait("the exit", |s| {
        s.messages
            .iter()
            .any(|m| m.2.contains("restarting in"))
            .then_some(())
    });
    assert_eq!(fx.lsp.status()[0].restarts, 1);
    // Edits made while it is down reach the new process.
    buf.edit([(0..0, "// edited\n")]);
    fx.lsp.sync(vec![DocSync::Change {
        doc: 1,
        snapshot: buf.snapshot().clone(),
    }]);
    fx.events.wait("restart", |s| {
        s.messages
            .iter()
            .any(|m| m.2.ends_with("restarted"))
            .then_some(())
    });
    assert_eq!(fx.state(), "running");
    assert_eq!(fx.server_text(&path), buf.text());
    assert!(fx.events.has_message("exited"));
}

#[test]
fn a_hung_request_times_out_and_the_server_keeps_working() {
    // The budget is generous so that the answered request below cannot miss it on a loaded
    // machine: what this checks is that the hung one times out, not how fast the other answers.
    const BUDGET_MS: u64 = 2000;
    let fx = fixture(json!({ "hang_on": "slow" }), &[], BUDGET_MS, 3);
    let mut buf = buffer("fn slow() {}\nfn fast() {}\nslow(); fast();\n");
    let path = fx.open(1, "a.rs", &buf);
    let started = std::time::Instant::now();
    let err = fx
        .lsp
        .locations("textDocument/definition", &path, Point::new(2, 1))
        .unwrap()
        .unwrap_err();
    assert!(
        format!("{err}").contains(&format!("within {BUDGET_MS} ms")),
        "{err}"
    );
    assert!(started.elapsed() < Duration::from_secs(10));
    // Sync never waits on the server.
    let t = std::time::Instant::now();
    for i in 0..100 {
        buf.edit([(0..0, "x")]);
        fx.lsp.sync(vec![DocSync::Change {
            doc: 1,
            snapshot: buf.snapshot().clone(),
        }]);
        let _ = i;
    }
    // Well under the budget, with room for scheduling noise on a loaded machine.
    assert!(t.elapsed() < Duration::from_millis(500));
    // A request the server answers comes back well inside the budget, not near it.
    let t = std::time::Instant::now();
    let ok = fx
        .lsp
        .locations("textDocument/definition", &path, Point::new(2, 9))
        .unwrap()
        .unwrap();
    assert!(t.elapsed() < Duration::from_millis(BUDGET_MS / 4));
    assert_eq!(ok.len(), 1);
    assert_eq!(fx.lsp.status()[0].pending_requests, 0);
}

#[test]
fn a_server_that_keeps_failing_is_stopped_and_reported() {
    let fx = fixture(json!({}), &["--exit-at-start"], 5000, 2);
    fx.open(1, "a.rs", &buffer("fn a() {}\n"));
    fx.events.wait("giving up", |s| {
        s.messages
            .iter()
            .any(|m| m.0 == MessageLevel::Error)
            .then_some(())
    });
    let status = &fx.lsp.status()[0];
    assert_eq!((status.state.as_str(), status.restarts), ("failed", 2));
    assert!(
        status
            .last_error
            .as_deref()
            .unwrap()
            .contains("stopped after 2 restarts")
    );
    let path = fx.root.join("a.rs");
    let err = fx.lsp.hover(&path, Point::new(0, 3)).unwrap().unwrap_err();
    assert!(format!("{err}").contains("has stopped"), "{err}");
}

/// A server that answers `initialize` with an error is killed and reaped on each try: none is
/// left running, and none is left a zombie.
#[test]
fn servers_that_fail_to_initialize_are_killed_and_reaped() {
    let pids = tempfile::NamedTempFile::new().unwrap();
    let pid_file = pids.path().to_str().unwrap().to_owned();
    let fx = fixture(
        json!({}),
        &["--reject-init", "--pid-file", &pid_file],
        5000,
        2,
    );
    fx.open(1, "a.rs", &buffer("fn a() {}\n"));
    fx.events.wait("giving up", |s| {
        s.messages
            .iter()
            .any(|m| m.0 == MessageLevel::Error)
            .then_some(())
    });
    assert_eq!(fx.lsp.status()[0].state, "failed");
    let pids: Vec<String> = std::fs::read_to_string(pids.path())
        .unwrap()
        .lines()
        .map(str::to_owned)
        .collect();
    assert_eq!(pids.len(), 3, "the first start and two restarts: {pids:?}");
    for pid in &pids {
        // `ps` lists a zombie as well as a running process; a reaped one is gone.
        let out = std::process::Command::new("ps")
            .args(["-o", "stat=", "-p", pid])
            .output()
            .unwrap();
        assert!(
            !out.status.success(),
            "server {pid} is still there: {}",
            String::from_utf8_lossy(&out.stdout).trim()
        );
    }
}

#[test]
fn a_missing_command_fails_at_once() {
    let tmp = tempfile::tempdir().unwrap();
    let events = Arc::new(Recorder::default());
    let lsp = LspManager::new(
        LspConfig {
            root: tmp.path().to_path_buf(),
            timeout: Duration::from_millis(500),
            max_restarts: 5,
            servers: vec![ServerSpec {
                language: "fake".into(),
                command: "pb-no-such-language-server".into(),
                ..ServerSpec::default()
            }],
            language_of: Arc::new(|_: &Path| Some("fake".to_owned())),
        },
        Arc::clone(&events) as Arc<dyn LspEvents>,
    );
    let err = lsp
        .hover(&tmp.path().join("a.rs"), Point::new(0, 0))
        .unwrap()
        .unwrap_err();
    assert!(format!("{err}").contains("not installed"), "{err}");
    assert_eq!(lsp.status()[0].state, "failed");
    assert_eq!(lsp.status()[0].restarts, 0);
}

#[test]
fn shutdown_stops_the_process() {
    let fx = fixture(json!({}), &[], 5000, 3);
    fx.open(1, "a.rs", &buffer("fn a() {}\n"));
    fx.events
        .wait("start", |s| (!s.diagnostics.is_empty()).then_some(()));
    fx.lsp.shutdown();
    assert_eq!(fx.state(), "stopped");
}
