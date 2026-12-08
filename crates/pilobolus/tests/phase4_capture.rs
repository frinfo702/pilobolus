//! Captured commands in the editor: a read-only buffer that streams, moves by prompt, opens
//! `path:line:col` relative to the command's directory, and forgets the oldest records.

use editor_protocol::{CaptureEvent, Event};
use editor_server::{CaptureSectionConfig, ConfigDialect, EditorConfig, Services};
use pilobolus::E2eHarness;
use std::sync::{Arc, Mutex};

fn harness(
    dialect: ConfigDialect,
    capture: CaptureSectionConfig,
) -> (tempfile::TempDir, E2eHarness, Arc<Services>) {
    let tmp = tempfile::tempdir().unwrap();
    let root = std::fs::canonicalize(tmp.path()).unwrap();
    std::fs::create_dir_all(root.join("src")).unwrap();
    std::fs::write(root.join("src/lib.rs"), "fn a() {}\nfn b() {}\nfn c() {}\n").unwrap();
    std::fs::write(root.join("notes.txt"), "notes\n").unwrap();
    let services = Arc::new(Services::new(Some(root.clone())));
    let config = EditorConfig {
        dialect,
        capture,
        ..EditorConfig::default()
    };
    let h = E2eHarness::open_in_workspace(
        &root.join("notes.txt"),
        Arc::clone(&services),
        config,
        80,
        16,
    )
    .unwrap();
    (tmp, h, services)
}

fn command(
    h: &mut E2eHarness,
    id: u64,
    cmd: &str,
    cwd: Option<&str>,
    chunks: &[&str],
    exit: Option<i32>,
) {
    h.capture(CaptureEvent::Start {
        id,
        command: cmd.into(),
        cwd: cwd.map(str::to_owned),
    })
    .unwrap();
    for c in chunks {
        h.capture(CaptureEvent::Output {
            id,
            text: (*c).into(),
        })
        .unwrap();
    }
    h.capture(CaptureEvent::End {
        id,
        exit_code: exit,
    })
    .unwrap();
}

fn cursor_row(h: &E2eHarness) -> u32 {
    h.client_state()
        .selections
        .iter()
        .find(|s| s.is_primary)
        .unwrap()
        .cursor
        .line
}

#[test]
fn records_stream_into_a_read_only_buffer() {
    let (_tmp, mut h, _) = harness(ConfigDialect::Helix, CaptureSectionConfig::default());
    h.press_keys(":output<ret>").unwrap();
    assert_eq!(h.client_state().title, "*capture*");
    assert!(h.client_state().read_only);
    // Output shows up while the command still runs.
    h.capture(CaptureEvent::Start {
        id: 1,
        command: "cargo test".into(),
        cwd: None,
    })
    .unwrap();
    h.capture(CaptureEvent::Output {
        id: 1,
        text: "running 2 tests\n".into(),
    })
    .unwrap();
    assert!(h.snapshot().contains("running 2 tests"));
    h.capture(CaptureEvent::Output {
        id: 1,
        text: "test result: FAILED\n".into(),
    })
    .unwrap();
    h.capture(CaptureEvent::End {
        id: 1,
        exit_code: Some(101),
    })
    .unwrap();
    command(&mut h, 2, "ls", None, &["a\n", "b\n"], Some(0));
    assert_eq!(
        h.current_document_text(),
        "$ cargo test\nrunning 2 tests\ntest result: FAILED\n[exit 101]\n$ ls\na\nb\n"
    );
    // Edits are refused, in every form.
    let before = h.current_document_text();
    h.press_keys("ggihello<esc>").unwrap();
    h.press_keys("xd").unwrap();
    h.press_keys("u").unwrap();
    h.send_paste("pasted").unwrap();
    assert_eq!(h.current_document_text(), before);
    assert!(h.snapshot().contains("read-only"));
    assert!(h.snapshot().contains("[RO]"));
    // Search and yank work as in any buffer.
    h.press_keys("gg/FAILED<ret>").unwrap();
    assert_eq!(cursor_row(&h), 2);
    h.press_keys("xy").unwrap();
    assert_eq!(
        h.server().register_values('"').unwrap(),
        ["test result: FAILED\n"]
    );
    h.assert_full_redraw_equivalence().unwrap();
}

#[test]
fn prompts_move_and_paths_open_from_the_command_directory() {
    let (tmp, mut h, _) = harness(ConfigDialect::Vim, CaptureSectionConfig::default());
    let root = std::fs::canonicalize(tmp.path()).unwrap();
    let src = root.join("src").to_string_lossy().into_owned();
    command(&mut h, 1, "make", None, &["ok\n"], Some(0));
    // Run in src/, so `lib.rs:3:4` is relative to it.
    command(
        &mut h,
        2,
        "cargo check",
        Some(&src),
        &["warning: unused\n", "  --> lib.rs:3:4\n"],
        Some(0),
    );
    command(&mut h, 3, "true", None, &[], Some(0));
    h.press_keys(":output<ret>").unwrap();
    h.press_keys("gg").unwrap();
    h.press_keys("]p").unwrap();
    assert_eq!(cursor_row(&h), 2);
    h.press_keys("]p").unwrap();
    assert_eq!(cursor_row(&h), 5);
    h.press_keys("]p").unwrap();
    assert!(h.snapshot().contains("no later command"));
    h.press_keys("[p").unwrap();
    assert_eq!(cursor_row(&h), 2);
    h.press_keys("2j$").unwrap();
    h.press_keys("gf").unwrap();
    assert_eq!(h.client_state().title, "lib.rs");
    let sel = h.client_state().selections[0].cursor;
    assert_eq!((sel.line, sel.column_byte), (2, 3));
    h.press_keys("<C-o>").unwrap();
    assert_eq!(h.client_state().title, "*capture*");
}

#[test]
fn the_oldest_records_go_first() {
    let cfg = CaptureSectionConfig {
        enabled: true,
        max_records: 10,
        max_bytes: 4096,
    };
    let (_tmp, mut h, services) = harness(ConfigDialect::Helix, cfg);
    let finished = Arc::new(Mutex::new(Vec::new()));
    {
        let finished = Arc::clone(&finished);
        services.messages.set_sink(Box::new(move |e| {
            if let Event::Capture(r) = e {
                finished.lock().unwrap().push(r);
            }
        }));
    }
    h.press_keys(":output<ret>").unwrap();
    for id in 0..25u64 {
        command(
            &mut h,
            id,
            &format!("echo {id}"),
            None,
            &[&format!("out {id}\n")],
            Some(0),
        );
    }
    let text = h.current_document_text();
    assert!(!text.contains("$ echo 0\n"), "{text}");
    assert!(text.ends_with("$ echo 24\nout 24\n"), "{text}");
    let status = h.query(&editor_protocol::Query::Status).unwrap();
    let editor_protocol::QueryReply::Status(s) = status else {
        panic!()
    };
    let cap = s.capture.unwrap();
    assert!(cap.records <= 10 && cap.records >= 9, "{cap:?}");
    assert_eq!(cap.bytes, text.len() as u64);
    // Records past the byte cap: one big command keeps only its tail.
    let big: Vec<String> = (0..300).map(|i| format!("line {i:04}\n")).collect();
    let chunks: Vec<&str> = big.iter().map(String::as_str).collect();
    command(&mut h, 99, "big", None, &chunks, Some(0));
    let text = h.current_document_text();
    assert!(text.len() <= 4096, "{}", text.len());
    assert!(text.ends_with("line 0299\n"));
    assert!(
        text.starts_with("line ") || text.starts_with("$ "),
        "cut at a line start: {:?}",
        &text[..20]
    );
    // Subscribers get each finished record whole.
    let finished = finished.lock().unwrap();
    assert_eq!(finished.len(), 26);
    assert_eq!(finished[3].command, "echo 3");
    assert_eq!(finished[3].output, "out 3\n");
    assert_eq!(finished[25].output.lines().count(), 300);
    h.assert_full_redraw_equivalence().unwrap();
}

#[test]
fn with_capture_off_nothing_is_recorded() {
    let cfg = CaptureSectionConfig {
        enabled: false,
        ..CaptureSectionConfig::default()
    };
    let (_tmp, mut h, _) = harness(ConfigDialect::Helix, cfg);
    let err = h
        .capture(CaptureEvent::Start {
            id: 1,
            command: "x".into(),
            cwd: None,
        })
        .unwrap_err();
    assert!(format!("{err}").contains("capture.enabled = false"));
    h.press_keys(":output<ret>").unwrap();
    assert_eq!(h.client_state().title, "notes.txt");
    let editor_protocol::QueryReply::Status(s) = h.query(&editor_protocol::Query::Status).unwrap()
    else {
        panic!()
    };
    assert!(s.capture.is_none());
}
