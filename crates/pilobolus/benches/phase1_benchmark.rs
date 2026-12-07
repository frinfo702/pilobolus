use criterion::{BatchSize, Criterion, criterion_group, criterion_main};
use editor_protocol::{
    InputEvent, KeyEvent, MemoryEndpoint, StreamEndpoint, ViewportSize, memory_transport_pair,
};
use editor_server::{ServerConnection, WorkspaceServer};
use editor_tui::{ClientAction, TuiClient, VirtualTerminal};
use std::hint::black_box;
use std::os::unix::net::UnixStream;
use tempfile::TempDir;

fn make_sample_source(approx_bytes: usize) -> String {
    let line = "fn process_item(idx: usize, value: &str) -> usize { idx + value.len() }\n";
    let repeats = (approx_bytes / line.len()).max(1);
    line.repeat(repeats)
}

type BenchEndpoint = StreamEndpoint<UnixStream, UnixStream>;
type BenchPair = (ServerConnection<BenchEndpoint>, TuiClient<BenchEndpoint>);

fn new_unix_pair() -> BenchPair {
    let (s_srv, s_cli) = UnixStream::pair().expect("UnixStream::pair");
    let srv_ep = StreamEndpoint::new(s_srv.try_clone().expect("clone srv"), s_srv);
    let cli_ep = StreamEndpoint::new(s_cli.try_clone().expect("clone cli"), s_cli);
    (ServerConnection::new(srv_ep), TuiClient::new(cli_ep))
}

fn bench_cold_open_first_frame(c: &mut Criterion) {
    let dir = TempDir::new().expect("tempdir");
    let file_path = dir.path().join("sample_100kb.rs");
    std::fs::write(&file_path, make_sample_source(100 * 1024)).expect("write sample");
    let doc_arg = file_path.to_string_lossy().into_owned();

    // Uncached cold open: fresh WorkspaceServer opens the 100KB file from disk, builds the
    // initial full ViewDiff, sends it over a Unix domain stream, and renders to VirtualTerminal.
    // Run the server side on a worker thread because macOS AF_UNIX defaults to an 8 KB send
    // buffer while the initial syntax-highlighted frame exceeds 8 KB.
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

    c.bench_function("cold_open_first_frame_100kb_unix_socket", |b| {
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
                        "bench-cold",
                        Some(doc_arg.clone()),
                        ViewportSize::new(100, 36),
                    )
                    .expect("start_session");
                let action = client.recv_until_rendered(&mut vt).expect("first frame");
                assert_eq!(action, ClientAction::Rendered);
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

fn bench_warm_attach_cached_document(c: &mut Criterion) {
    let dir = TempDir::new().expect("tempdir");
    let file_path = dir.path().join("sample_100kb.rs");
    std::fs::write(&file_path, make_sample_source(100 * 1024)).expect("write sample");
    let doc_arg = file_path.to_string_lossy().into_owned();

    let mut server = WorkspaceServer::new();
    server.open_file(&file_path).expect("pre-warm 100KB doc");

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

    c.bench_function("warm_attach_cached_document_100kb_unix_socket", |b| {
        b.iter_batched(
            || (new_unix_pair(), VirtualTerminal::new(100, 36)),
            |((conn, mut client), mut vt)| {
                conn_tx.send(conn).expect("send conn");
                client
                    .start_session(
                        "bench-warm",
                        Some(doc_arg.clone()),
                        ViewportSize::new(100, 36),
                    )
                    .expect("start_session");
                let action = client.recv_until_rendered(&mut vt).expect("first frame");
                assert_eq!(action, ClientAction::Rendered);
                black_box(vt.grid().cursor_pos);
                client.send_detach().expect("detach");
                assert_eq!(done_rx.recv().expect("done"), 0);
            },
            BatchSize::PerIteration,
        );
    });
    drop(conn_tx);
    worker.join().expect("worker join");
}

fn bench_local_keystroke_roundtrip_unix_socket(c: &mut Criterion) {
    let mut server = WorkspaceServer::new();
    let _doc = server.open_scratch_document(make_sample_source(100 * 1024));
    let (mut conn, mut client) = new_unix_pair();
    let mut vt = VirtualTerminal::new(100, 36);

    client
        .start_session("bench-rt", None, ViewportSize::new(100, 36))
        .expect("start_session");
    conn.step_one(&mut server).expect("Hello");
    conn.step_one(&mut server).expect("AttachView");
    assert_eq!(
        client.recv_until_rendered(&mut vt).expect("first frame"),
        ClientAction::Rendered
    );

    let raw_kitty_w = b"\x1b[119u";

    c.bench_function("local_keystroke_roundtrip_100kb_unix_socket", |b| {
        b.iter(|| {
            client.on_stdin(black_box(raw_kitty_w)).expect("on_stdin");
            conn.step_one(&mut server).expect("Input");
            assert_eq!(
                client.recv_once(false, &mut vt).expect("recv_once"),
                Some(ClientAction::Rendered)
            );
            if client.view_state().expect("view_state").viewport.top_line > 1000 {
                client
                    .on_input_event(InputEvent::Key(KeyEvent::char('g')))
                    .expect("g");
                conn.step_one(&mut server).expect("g1");
                client.recv_once(false, &mut vt).expect("recv g1");
                client
                    .on_input_event(InputEvent::Key(KeyEvent::char('g')))
                    .expect("g");
                conn.step_one(&mut server).expect("g2");
                client.recv_once(false, &mut vt).expect("recv g2");
            }
        });
    });
}

fn bench_in_memory_e2e_keystroke_step(c: &mut Criterion) {
    let mut server = WorkspaceServer::new();
    let _doc = server.open_scratch_document(make_sample_source(100 * 1024));
    let (cli_end, srv_end) = memory_transport_pair();
    let mut conn: ServerConnection<MemoryEndpoint> = ServerConnection::new(srv_end);
    let mut client = TuiClient::new(cli_end);
    let mut vt = VirtualTerminal::new(100, 36);

    client
        .start_session("bench-mem", None, ViewportSize::new(100, 36))
        .expect("start_session");
    conn.process_pending(&mut server).expect("process_pending");
    client
        .drain_and_render(false, &mut vt)
        .expect("first frame");

    c.bench_function("in_memory_e2e_keystroke_100kb", |b| {
        b.iter(|| {
            client
                .on_input_event(InputEvent::Key(KeyEvent::char('w')))
                .expect("w");
            conn.process_pending(&mut server).expect("process_pending");
            client.drain_and_render(false, &mut vt).expect("render");
            if client.view_state().expect("view_state").viewport.top_line > 1000 {
                client
                    .on_input_event(InputEvent::Key(KeyEvent::char('g')))
                    .expect("g1");
                client
                    .on_input_event(InputEvent::Key(KeyEvent::char('g')))
                    .expect("g2");
                conn.process_pending(&mut server).expect("process gg");
                client.drain_and_render(false, &mut vt).expect("render gg");
            }
        });
    });
}

criterion_group!(
    benches,
    bench_cold_open_first_frame,
    bench_warm_attach_cached_document,
    bench_local_keystroke_roundtrip_unix_socket,
    bench_in_memory_e2e_keystroke_step,
);
criterion_main!(benches);
