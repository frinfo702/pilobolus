use criterion::{BatchSize, Criterion, criterion_group, criterion_main};
use editor_core::LanguageId;
use editor_protocol::{
    ClientMessage, InputEvent, KeyEvent, MemoryEndpoint, StreamEndpoint, ViewportSize,
};
use editor_server::{
    ConfigPaths, EditorConfig, ServerConnection, SyntaxSectionConfig, WorkspaceServer,
    eval_lua_config, load_config_with_cache,
};
use editor_tui::{ClientAction, TuiClient, VirtualTerminal};
use pilobolus::MultiPaneHarness;
use std::hint::black_box;
use std::os::unix::net::UnixStream;
use tempfile::TempDir;

fn make_rust_source(approx_bytes: usize) -> String {
    let block = "/// Computes a weighted score.\nfn score_item(idx: usize, label: &str) -> usize {\n    let base = idx * 2;\n    base + label.len()\n}\n\n";
    let repeats = (approx_bytes / block.len()).max(1);
    block.repeat(repeats)
}

type BenchEndpoint = StreamEndpoint<UnixStream, UnixStream>;
type BenchPair = (ServerConnection<BenchEndpoint>, TuiClient<BenchEndpoint>);

fn new_unix_pair() -> BenchPair {
    let (s_srv, s_cli) = UnixStream::pair().expect("UnixStream::pair");
    let srv_ep = StreamEndpoint::new(s_srv.try_clone().expect("clone srv"), s_srv);
    let cli_ep = StreamEndpoint::new(s_cli.try_clone().expect("clone cli"), s_cli);
    (ServerConnection::new(srv_ep), TuiClient::new(cli_ep))
}

fn bench_cold_open_rust_100kb(c: &mut Criterion) {
    let dir = TempDir::new().expect("tempdir");
    let file_path = dir.path().join("sample_100kb.rs");
    std::fs::write(&file_path, make_rust_source(100 * 1024)).expect("write sample");
    let doc_arg = file_path.to_string_lossy().into_owned();

    let (work_tx, work_rx) =
        std::sync::mpsc::channel::<(WorkspaceServer, ServerConnection<BenchEndpoint>)>();
    let (done_tx, done_rx) = std::sync::mpsc::channel::<usize>();
    let worker = std::thread::spawn(move || {
        while let Ok((mut server, mut conn)) = work_rx.recv() {
            conn.step_one(&mut server).expect("Hello");
            conn.step_one(&mut server).expect("AttachView");
            conn.step_one(&mut server).expect("DetachView");
            let _ = done_tx.send(server.active_view_count());
        }
    });

    c.bench_function("cold_open_100kb_rs_treesitter_enabled", |b| {
        b.iter_batched(
            || {
                (
                    WorkspaceServer::new(),
                    new_unix_pair(),
                    VirtualTerminal::new(100, 36),
                )
            },
            |(server, (conn, mut client), mut vt)| {
                work_tx.send((server, conn)).expect("send work");
                client
                    .start_session(
                        "bench-ts-on",
                        Some(doc_arg.clone()),
                        ViewportSize::new(100, 36),
                    )
                    .expect("start_session");
                assert_eq!(
                    client.recv_until_rendered(&mut vt).expect("first frame"),
                    ClientAction::Rendered
                );
                black_box(vt.grid().cursor_pos);
                client.send_detach().expect("detach");
                assert_eq!(done_rx.recv().expect("done"), 0);
            },
            BatchSize::PerIteration,
        );
    });

    let cfg_disabled = EditorConfig {
        syntax: SyntaxSectionConfig {
            enabled: false,
            highlight: false,
            selection: false,
        },
        ..EditorConfig::default()
    };
    c.bench_function("cold_open_100kb_rs_treesitter_disabled", |b| {
        b.iter_batched(
            || {
                (
                    WorkspaceServer::with_config(cfg_disabled.clone(), None),
                    new_unix_pair(),
                    VirtualTerminal::new(100, 36),
                )
            },
            |(server, (conn, mut client), mut vt)| {
                work_tx.send((server, conn)).expect("send work");
                client
                    .start_session(
                        "bench-ts-off",
                        Some(doc_arg.clone()),
                        ViewportSize::new(100, 36),
                    )
                    .expect("start_session");
                assert_eq!(
                    client.recv_until_rendered(&mut vt).expect("first frame"),
                    ClientAction::Rendered
                );
                black_box(vt.grid().cursor_pos);
                client.send_detach().expect("detach");
                assert_eq!(done_rx.recv().expect("done"), 0);
            },
            BatchSize::PerIteration,
        );
    });
    drop(work_tx);
    worker.join().expect("worker join");
}

fn bench_warm_second_pane_attach_100kb_rs(c: &mut Criterion) {
    let dir = TempDir::new().expect("tempdir");
    let file_path = dir.path().join("sample_100kb.rs");
    std::fs::write(&file_path, make_rust_source(100 * 1024)).expect("write sample");
    let doc_arg = file_path.to_string_lossy().into_owned();

    let mut server = WorkspaceServer::new();
    let (mut c1_conn, mut c1_client) = new_unix_pair();
    let mut c1_vt = VirtualTerminal::new(100, 36);
    std::thread::scope(|s| {
        let srv_handle = s.spawn(|| {
            c1_conn.step_one(&mut server).expect("Hello");
            c1_conn.step_one(&mut server).expect("Attach");
        });
        c1_client
            .start_session("pane-1", Some(doc_arg.clone()), ViewportSize::new(100, 36))
            .expect("pane1");
        c1_client.recv_until_rendered(&mut c1_vt).expect("render1");
        srv_handle.join().expect("pane1 server join");
    });

    let (conn_tx, conn_rx) = std::sync::mpsc::channel::<ServerConnection<BenchEndpoint>>();
    let (done_tx, done_rx) = std::sync::mpsc::channel::<usize>();
    let worker = std::thread::spawn(move || {
        while let Ok(mut conn) = conn_rx.recv() {
            conn.step_one(&mut server).expect("Hello");
            conn.step_one(&mut server).expect("AttachView");
            conn.step_one(&mut server).expect("DetachView");
            let _ = done_tx.send(server.active_view_count());
        }
    });

    c.bench_function("warm_attach_second_pane_100kb_rs_unix_socket", |b| {
        b.iter_batched(
            || (new_unix_pair(), VirtualTerminal::new(100, 36)),
            |((conn, mut client), mut vt)| {
                conn_tx.send(conn).expect("send conn");
                client
                    .start_session("pane-2", Some(doc_arg.clone()), ViewportSize::new(100, 36))
                    .expect("start_session");
                assert_eq!(
                    client.recv_until_rendered(&mut vt).expect("first frame"),
                    ClientAction::Rendered
                );
                black_box(vt.grid().cursor_pos);
                client.send_detach().expect("detach");
                assert_eq!(done_rx.recv().expect("done"), 1);
            },
            BatchSize::PerIteration,
        );
    });
    drop(conn_tx);
    worker.join().expect("worker join");
    drop(c1_client);
    drop(c1_conn);
}

fn bench_multipane_keystroke_broadcast_100kb_rs(c: &mut Criterion) {
    let mut h = MultiPaneHarness::new();
    let doc_id = h.open_scratch_document(&make_rust_source(100 * 1024));
    h.set_document_language(doc_id, Some(LanguageId::Rust));
    let p0 = h.add_pane(None, 100, 36).expect("p0");
    let _p1 = h.add_pane(None, 100, 36).expect("p1");

    h.press_keys(p0, "i").expect("insert");
    let mut toggle = false;
    c.bench_function("multipane_keystroke_broadcast_100kb_rs", |b| {
        b.iter(|| {
            toggle = !toggle;
            if toggle {
                h.send_key(p0, KeyEvent::char('x')).expect("insert x");
            } else {
                h.send_key(p0, KeyEvent::key(editor_core::KeyCode::Backspace))
                    .expect("backspace");
            }
            black_box(h.pane_screen(1).cursor_pos);
        });
    });

    // Silence unused imports if MemoryEndpoint/InputEvent not directly named in bench body
    let _: Option<InputEvent> = None;
    let _: Option<MemoryEndpoint> = None;
}

fn bench_lua_eval_vs_json_cache(c: &mut Criterion) {
    let dir = TempDir::new().expect("tempdir");
    let cfg_path = dir.path().join("init.lua");
    let cache_dir = dir.path().join("cache");
    let lua_src = r##"
        return {
            dialect = "vim",
            editor = { tab_width = 2, insert_spaces = true },
            syntax = { enabled = true, highlight = true, selection = true },
            ui = { line_numbers = true, relative_line_numbers = true, statusline = true },
            theme = { keyword = { fg = "#ff55aa", bold = true }, comment = "bright_black" },
        }
    "##;
    std::fs::write(&cfg_path, lua_src).expect("write init.lua");
    let paths = ConfigPaths::from_explicit(cfg_path, cache_dir);
    let _ = load_config_with_cache(&paths).expect("warm cache");

    c.bench_function("config_cold_lua_vm_eval", |b| {
        b.iter(|| {
            let cfg = eval_lua_config(black_box(lua_src)).expect("eval");
            black_box(cfg);
        });
    });

    c.bench_function("config_warm_json_cache_hit", |b| {
        b.iter(|| {
            let res = load_config_with_cache(black_box(&paths)).expect("cache hit");
            black_box(res);
        });
    });
}

/// Keystroke cost on the server's input path for large Rust files. Edits only shift the
/// syntax tree; the reparse runs on the socket server's worker thread and is not measured here,
/// so these numbers must stay flat as the file grows.
fn bench_keystroke_input_path_large_rs(c: &mut Criterion) {
    for mb in [1usize, 10] {
        let mut server = WorkspaceServer::new();
        let doc_id = server.open_scratch_document(make_rust_source(mb << 20));
        server.set_document_language(doc_id, Some(LanguageId::Rust));
        server.parse_syntax_now();
        let view_id = server
            .handle_client_message(ClientMessage::AttachView {
                document: None,
                size: ViewportSize::new(100, 36),
            })
            .attached_view
            .expect("attached view");
        let mut seq = 0u64;
        let mut key = |server: &mut WorkspaceServer, event: KeyEvent| {
            seq += 1;
            server.handle_client_message(ClientMessage::Input {
                view_id,
                seq,
                event: InputEvent::Key(event),
            })
        };
        key(&mut server, KeyEvent::char('i'));
        let mut toggle = false;
        c.bench_function(&format!("keystroke_input_path_{mb}mb_rs"), |b| {
            b.iter(|| {
                toggle = !toggle;
                let event = if toggle {
                    KeyEvent::char('x')
                } else {
                    KeyEvent::key(editor_core::KeyCode::Backspace)
                };
                black_box(key(&mut server, event));
            });
        });
    }
}

criterion_group!(
    benches,
    bench_keystroke_input_path_large_rs,
    bench_cold_open_rust_100kb,
    bench_warm_second_pane_attach_100kb_rs,
    bench_multipane_keystroke_broadcast_100kb_rs,
    bench_lua_eval_vs_json_cache,
);
criterion_main!(benches);
