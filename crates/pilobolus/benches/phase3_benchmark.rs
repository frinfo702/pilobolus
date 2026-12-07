use criterion::{BatchSize, Criterion, criterion_group, criterion_main};
use editor_core::LanguageId;
use editor_protocol::{ClientMessage, InputEvent, KeyCode, KeyEvent, ViewId, ViewportSize};
use editor_server::WorkspaceServer;
use std::hint::black_box;

fn make_rust_source(approx_bytes: usize) -> String {
    let block = "/// Computes a weighted score.\nfn score_item(idx: usize, label: &str) -> usize {\n    let base = idx * 2;\n    base + label.len()\n}\n\n";
    let repeats = (approx_bytes / block.len()).max(1);
    block.repeat(repeats)
}

/// `text` with every `stride`-th line from `offset` suffixed, as an agent touching many places.
fn touch_lines(text: &str, stride: usize, offset: usize, suffix: &str) -> String {
    let mut out = String::with_capacity(text.len() + text.len() / stride * suffix.len());
    for (i, line) in text.split_inclusive('\n').enumerate() {
        if i % stride == offset {
            out.push_str(line.trim_end_matches('\n'));
            out.push_str(suffix);
            out.push('\n');
        } else {
            out.push_str(line);
        }
    }
    out
}

fn attach(server: &mut WorkspaceServer) -> ViewId {
    server
        .handle_client_message(ClientMessage::AttachView {
            document: None,
            size: ViewportSize::new(100, 36),
        })
        .attached_view
        .expect("attached view")
}

/// Merging one outside write of 50 scattered hunks into a 20 KB buffer that has an unsaved
/// edit, including the view diff for the attached pane. Each iteration starts from a fresh
/// document, so the number is one write's cost and not that of a growing history.
fn bench_ingest_disk_write(c: &mut Criterion) {
    let base = make_rust_source(20 * 1024);
    let stride = base.lines().count() / 50;
    let agent = touch_lines(&base, stride, 1, " // agent");
    let fresh = || {
        let mut server = WorkspaceServer::new();
        let doc_id = server.open_scratch_document(base.clone());
        let view_id = attach(&mut server);
        for (seq, key) in [
            KeyEvent::char('i'),
            KeyEvent::char('!'),
            KeyEvent::key(KeyCode::Escape),
        ]
        .into_iter()
        .enumerate()
        {
            server.handle_client_message(ClientMessage::Input {
                view_id,
                seq: seq as u64 + 1,
                event: InputEvent::Key(key),
            });
        }
        (server, doc_id)
    };

    c.bench_function("ingest_disk_write_20kb_50_hunks", |b| {
        b.iter_batched(
            fresh,
            |(mut server, doc_id)| {
                let diffs = server.apply_external_write(doc_id, &agent);
                assert_eq!(diffs.len(), 1);
                black_box(diffs)
            },
            BatchSize::SmallInput,
        );
    });
}

/// Keystroke cost on the input path of a 1 MB Rust buffer after 200 outside writes, to
/// compare with `keystroke_input_path_1mb_rs` in the Phase 2 bench: the agent's history must
/// not make typing slower.
fn bench_keystroke_after_outside_writes(c: &mut Criterion) {
    let base = make_rust_source(1 << 20);
    let mut server = WorkspaceServer::new();
    let doc_id = server.open_scratch_document(base.clone());
    server.set_document_language(doc_id, Some(LanguageId::Rust));
    let mut disk = base;
    for round in 0..200 {
        disk = touch_lines(&disk, 997, round % 997, " //");
        server.apply_external_write(doc_id, &disk);
    }
    server.parse_syntax_now();
    let view_id = attach(&mut server);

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
    c.bench_function("keystroke_after_200_outside_writes_1mb_rs", |b| {
        b.iter(|| {
            toggle = !toggle;
            let event = if toggle {
                KeyEvent::char('x')
            } else {
                KeyEvent::key(KeyCode::Backspace)
            };
            black_box(key(&mut server, event));
        });
    });
}

criterion_group!(
    benches,
    bench_ingest_disk_write,
    bench_keystroke_after_outside_writes,
);
criterion_main!(benches);
