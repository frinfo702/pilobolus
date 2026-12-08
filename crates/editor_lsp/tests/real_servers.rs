//! Checks against real language servers. Ignored by default (they must be installed and can
//! take seconds to index): `cargo test -p editor_lsp --test real_servers -- --ignored`.

use editor_lsp::{DocSync, FileDiagnostics, LspConfig, LspEvents, LspManager, ServerSpec};
use editor_protocol::MessageLevel;
use rope::Point;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};
use text::{Buffer, BufferId, ReplicaId};

#[derive(Default)]
struct Events {
    diags: Mutex<Vec<FileDiagnostics>>,
    cv: Condvar,
}

impl LspEvents for Events {
    fn diagnostics(&self, _: &str, d: FileDiagnostics) {
        self.diags.lock().unwrap().push(d);
        self.cv.notify_all();
    }
    fn message(&self, level: MessageLevel, source: &str, text: &str, _show: bool) {
        if level <= MessageLevel::Warning {
            eprintln!("{source}: {text}");
        }
    }
}

fn which(cmd: &str) -> bool {
    std::env::var_os("PATH")
        .is_some_and(|p| std::env::split_paths(&p).any(|d| d.join(cmd).is_file()))
}

struct Case {
    language: &'static str,
    command: &'static str,
    args: &'static [&'static str],
    files: &'static [(&'static str, &'static str)],
    /// File, then the byte point of a use whose definition is expected at `def`.
    open: &'static str,
    at: Point,
    def: (&'static str, Point),
    /// Text with an error the server should report, replacing the opened file's text.
    broken: &'static str,
}

fn check(case: &Case) {
    if !which(case.command) {
        eprintln!(
            "skipping {}: {} is not installed",
            case.language, case.command
        );
        return;
    }
    let tmp = tempfile::tempdir().unwrap();
    let root = std::fs::canonicalize(tmp.path()).unwrap();
    for (rel, text) in case.files {
        let p = root.join(rel);
        std::fs::create_dir_all(p.parent().unwrap()).unwrap();
        std::fs::write(p, text).unwrap();
    }
    let events = Arc::new(Events::default());
    let lang = case.language;
    let lsp = LspManager::new(
        LspConfig {
            root: root.clone(),
            timeout: Duration::from_secs(10),
            max_restarts: 1,
            servers: vec![ServerSpec {
                language: lang.into(),
                command: case.command.into(),
                args: case.args.iter().map(|s| (*s).to_owned()).collect(),
                root_markers: vec!["Cargo.toml".into(), ".git".into()],
                ..ServerSpec::default()
            }],
            language_of: Arc::new(move |_: &Path| Some(lang.to_owned())),
        },
        Arc::clone(&events) as Arc<dyn LspEvents>,
    );
    let path: PathBuf = root.join(case.open);
    let text = std::fs::read_to_string(&path).unwrap();
    let mut buf = Buffer::new(ReplicaId::LOCAL, BufferId::new(1).unwrap(), text.as_str());
    lsp.sync(vec![DocSync::Open {
        doc: 1,
        path: path.clone(),
        language: lang.into(),
        snapshot: buf.snapshot().clone(),
    }]);
    // Servers answer empty until they have indexed: ask again for up to a minute.
    let started = Instant::now();
    let defs = loop {
        match lsp.locations("textDocument/definition", &path, case.at) {
            Some(Ok(d)) if !d.is_empty() => break d,
            other => {
                assert!(
                    started.elapsed() < Duration::from_secs(60),
                    "{lang}: no definition: {other:?}"
                );
                std::thread::sleep(Duration::from_millis(250));
            }
        }
    };
    eprintln!("{lang}: definition after {:?}: {defs:?}", started.elapsed());
    assert!(
        defs.iter()
            .any(|d| d.path == root.join(case.def.0) && d.start.row == case.def.1.row),
        "{lang}: {defs:?}"
    );
    let hover = lsp.hover(&path, case.at).unwrap().unwrap();
    eprintln!("{lang}: hover {hover:?}");
    assert!(!hover.is_empty());
    let symbols = lsp
        .document_symbols(&root.join(case.def.0))
        .unwrap()
        .unwrap();
    assert!(!symbols.is_empty(), "{lang}: no document symbols");
    let refs = lsp
        .locations(
            "textDocument/references",
            &root.join(case.def.0),
            case.def.1,
        )
        .unwrap()
        .unwrap();
    eprintln!("{lang}: {} references", refs.len());
    assert!(!refs.is_empty());

    // An incremental edit that breaks the file brings an error diagnostic.
    let len = buf.len();
    buf.edit([(0..len, case.broken)]);
    lsp.sync(vec![DocSync::Change {
        doc: 1,
        snapshot: buf.snapshot().clone(),
    }]);
    let guard = events.diags.lock().unwrap();
    let (guard, _) = events
        .cv
        .wait_timeout_while(guard, Duration::from_secs(60), |d| {
            !d.iter().any(|f| {
                f.path == path
                    && f.basis
                        .as_ref()
                        .is_some_and(|b| *b.version() == buf.version())
                    && f.items
                        .iter()
                        .any(|i| i.severity == editor_protocol::Severity::Error)
            })
        })
        .unwrap();
    let last = guard
        .iter()
        .rev()
        .find(|f| f.path == path)
        .expect("diagnostics");
    eprintln!("{lang}: diagnostics {:?}", last.items);
    assert!(
        last.items
            .iter()
            .any(|i| i.severity == editor_protocol::Severity::Error),
        "{lang}"
    );
    drop(guard);
    lsp.shutdown();
    assert_eq!(lsp.status()[0].state, "stopped");
}

#[test]
#[ignore = "needs rust-analyzer"]
fn rust_analyzer() {
    check(&Case {
        language: "rust",
        command: "rust-analyzer",
        args: &[],
        files: &[
            (
                "Cargo.toml",
                "[package]\nname = \"demo\"\nversion = \"0.1.0\"\nedition = \"2021\"\n",
            ),
            (
                "src/lib.rs",
                "mod geo;\npub fn total() -> f64 { geo::área(2.0) }\n",
            ),
            (
                "src/geo.rs",
                "/// Area. é\npub fn área(r: f64) -> f64 { r * r }\n",
            ),
        ],
        open: "src/lib.rs",
        at: Point::new(1, 30),
        def: ("src/geo.rs", Point::new(1, 7)),
        broken: "mod geo;\npub fn total() -> f64 { geo::área(2.0) + }\n",
    });
}

#[test]
#[ignore = "needs lua-language-server"]
fn lua_language_server() {
    check(&Case {
        language: "lua",
        command: "lua-language-server",
        args: &[],
        files: &[(
            "main.lua",
            "local function área(r)\n  return r * r\nend\n\nprint(área(2))\n",
        )],
        open: "main.lua",
        at: Point::new(4, 7),
        def: ("main.lua", Point::new(0, 15)),
        broken: "local function área(r)\n  return r * \nend\n",
    });
}

#[test]
#[ignore = "needs pyright"]
fn pyright() {
    check(&Case {
        language: "python",
        command: "pyright-langserver",
        args: &["--stdio"],
        files: &[
            (
                "shapes.py",
                "def área(r: float) -> float:\n    return r * r\n",
            ),
            ("app.py", "from shapes import área\n\nprint(área(2.0))\n"),
        ],
        open: "app.py",
        at: Point::new(2, 7),
        def: ("shapes.py", Point::new(0, 4)),
        broken: "from shapes import área\n\nprint(área(2.0)\n",
    });
}
