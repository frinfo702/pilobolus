//! Phase 3: writes from other programs merge into open buffers as they happen.

use editor_protocol::{ClientMessage, MessageSender, ViewportSize};
use editor_server::{EditorConfig, UnixSocketServer, WorkspaceServer, connect_unix};
use editor_tui::{TuiClient, VirtualTerminal};
use pilobolus::MultiPaneHarness;
use proptest::prelude::*;
use std::fs;
use std::path::Path;
use tempfile::TempDir;

fn path_arg(path: &Path) -> Option<String> {
    Some(path.to_string_lossy().into_owned())
}

#[test]
fn test_e2e_outside_write_merges_into_unsaved_edits_on_every_pane() {
    let dir = TempDir::new().unwrap();
    let path = dir.path().join("lib.rs");
    fs::write(&path, "fn one() {}\nfn two() {}\n").unwrap();

    let mut h = MultiPaneHarness::new();
    let p1 = h.add_pane(path_arg(&path), 32, 6).unwrap();
    let p2 = h.add_pane(path_arg(&path), 32, 6).unwrap();
    let doc_id = h.pane_client_state(p1).document_id;

    h.press_keys(p1, "jA // mine<esc>").unwrap();
    fs::write(&path, "// agent\nfn one() {}\nfn two() {}\n").unwrap();
    assert!(h.ingest_file(&path).unwrap());

    let merged = "// agent\nfn one() {}\nfn two() {} // mine\n";
    assert_eq!(h.buffer_text(doc_id), merged);
    for pane in [p1, p2] {
        let lines = h.pane_screen(pane).plain_lines();
        assert!(lines[0].contains("// agent"), "pane {pane}: {lines:?}");
        assert!(lines[2].contains("// mine"), "pane {pane}: {lines:?}");
        assert!(h.pane_client_state(pane).dirty);
    }
    h.assert_all_full_redraw_equivalence().unwrap();

    // The human's `u` takes back only the human's edit.
    h.press_keys(p2, "u").unwrap();
    assert_eq!(
        h.buffer_text(doc_id),
        "// agent\nfn one() {}\nfn two() {}\n"
    );
    h.press_keys(p2, "U").unwrap();

    // `:ext undo` takes back only the agent's write; `:ext redo` restores it.
    h.press_keys(p1, ":ext undo<ret>").unwrap();
    assert_eq!(h.buffer_text(doc_id), "fn one() {}\nfn two() {} // mine\n");
    assert_eq!(
        h.pane_client_state(p1).status_message.as_deref(),
        Some("undid an outside write")
    );
    assert!(!h.pane_screen(p2).plain_lines()[0].contains("// agent"));
    h.press_keys(p1, ":ext redo<ret>").unwrap();
    assert_eq!(h.buffer_text(doc_id), merged);
    h.press_keys(p1, ":ext undo<ret>:ext undo<ret>").unwrap();
    assert_eq!(
        h.pane_client_state(p1).status_message.as_deref(),
        Some("no outside write to undo")
    );
    h.press_keys(p1, ":ext redo<ret>").unwrap();

    // Saving writes both; the watcher then sees our own write and merges nothing.
    h.save(p1).unwrap();
    assert_eq!(fs::read_to_string(&path).unwrap(), merged);
    assert!(!h.pane_client_state(p2).dirty);
    assert!(!h.ingest_file(&path).unwrap());
    h.assert_all_full_redraw_equivalence().unwrap();
}

#[test]
fn test_e2e_save_keeps_a_write_the_watcher_has_not_delivered() {
    let dir = TempDir::new().unwrap();
    let path = dir.path().join("notes.txt");
    fs::write(&path, "alpha\nbeta\n").unwrap();

    let mut h = MultiPaneHarness::new();
    let p1 = h.add_pane(path_arg(&path), 32, 6).unwrap();
    h.press_keys(p1, "jA!<esc>").unwrap();
    fs::write(&path, "alpha\nbeta\ngamma\n").unwrap();

    h.save(p1).unwrap();
    assert_eq!(fs::read_to_string(&path).unwrap(), "alpha\nbeta!\ngamma\n");
    assert!(h.pane_screen(p1).plain_lines()[2].contains("gamma"));
    h.assert_all_full_redraw_equivalence().unwrap();
}

/// Waits for the client to render until `done` holds; each receive fails after 5 s.
fn render_until(
    c: &mut TuiClient<
        editor_protocol::StreamEndpoint<
            std::os::unix::net::UnixStream,
            std::os::unix::net::UnixStream,
        >,
    >,
    vt: &mut VirtualTerminal,
    what: &str,
    done: impl Fn(&VirtualTerminal) -> bool,
) {
    let mut renders = 0;
    while !done(vt) {
        c.recv_until_rendered(vt)
            .unwrap_or_else(|e| panic!("{what} never arrived: {e:#}"));
        renders += 1;
        assert!(renders < 50, "{what} never arrived");
    }
}

#[test]
fn test_e2e_unix_socket_watcher_merges_writes_and_renames() {
    let dir = TempDir::new().unwrap();
    let path = dir.path().join("watched.txt");
    fs::write(&path, "one\ntwo\nthree\n").unwrap();
    let sock_path = dir.path().join("pb.sock");
    let handle = UnixSocketServer::bind(&sock_path, WorkspaceServer::new())
        .unwrap()
        .spawn();

    let mut c = TuiClient::new(connect_unix(&sock_path).unwrap());
    let mut vt = VirtualTerminal::new(32, 6);
    c.start_session("c", path_arg(&path), ViewportSize::new(32, 6))
        .unwrap();
    render_until(&mut c, &mut vt, "the file", |vt| {
        vt.grid().plain_lines()[0].contains("one")
    });

    // An unsaved edit on the last line, then an in-place write to the first.
    c.on_stdin(b"2jA mine\x1b").unwrap();
    render_until(&mut c, &mut vt, "the edit", |vt| {
        vt.grid().plain_lines()[2].contains("three mine")
    });
    fs::write(&path, "ONE\ntwo\nthree\n").unwrap();
    render_until(&mut c, &mut vt, "the in-place write", |vt| {
        vt.grid().plain_lines()[0].contains("ONE")
    });
    assert!(vt.grid().plain_lines()[2].contains("three mine"));

    // Editors and agents often write a temporary file and rename it over the original.
    let tmp = dir.path().join(".watched.txt.tmp");
    fs::write(&tmp, "ONE\nTWO\nthree\n").unwrap();
    fs::rename(&tmp, &path).unwrap();
    render_until(&mut c, &mut vt, "the renamed write", |vt| {
        vt.grid().plain_lines()[1].contains("TWO")
    });
    assert!(vt.grid().plain_lines()[2].contains("three mine"));

    c.endpoint_mut().send(&ClientMessage::Shutdown).unwrap();
    drop(c);
    handle.shutdown().unwrap();
}

#[test]
fn test_e2e_unix_socket_watch_off_starts_no_watcher() {
    let dir = TempDir::new().unwrap();
    let path = dir.path().join("quiet.txt");
    fs::write(&path, "one\n").unwrap();
    let sock_path = dir.path().join("pb.sock");
    let mut config = EditorConfig::default();
    config.external.watch = false;
    let handle = UnixSocketServer::bind(&sock_path, WorkspaceServer::with_config(config, None))
        .unwrap()
        .spawn();

    let mut c = TuiClient::new(connect_unix(&sock_path).unwrap());
    let mut vt = VirtualTerminal::new(32, 6);
    c.start_session("c", path_arg(&path), ViewportSize::new(32, 6))
        .unwrap();
    render_until(&mut c, &mut vt, "the file", |vt| {
        vt.grid().plain_lines()[0].contains("one")
    });

    // Nothing merges the write, so saving is the first time the server looks at the file
    // again, and it merges the write then instead of overwriting it.
    fs::write(&path, "one\noutside\n").unwrap();
    c.on_stdin(b"A!\x1b").unwrap();
    render_until(&mut c, &mut vt, "the edit", |vt| {
        vt.grid().plain_lines()[0].contains("one!")
    });
    assert!(!vt.grid().plain_lines()[1].contains("outside"));
    c.send_save().unwrap();
    render_until(&mut c, &mut vt, "the save", |vt| {
        vt.grid().plain_lines()[1].contains("outside")
    });
    assert_eq!(fs::read_to_string(&path).unwrap(), "one!\noutside\n");

    c.endpoint_mut().send(&ClientMessage::Shutdown).unwrap();
    drop(c);
    handle.shutdown().unwrap();
}

#[derive(Clone, Debug)]
enum Step {
    Keys(usize, &'static str),
    DiskWrite(String),
    Save(usize),
    ExtUndo(usize),
    ExtRedo(usize),
}

fn step_strategy() -> impl Strategy<Value = Step> {
    let keys = prop::sample::select(vec![
        "j",
        "k",
        "w",
        "b",
        "x",
        "d",
        "u",
        "U",
        "iab<esc>",
        "A;<esc>",
        "o new<esc>",
        "ggdd",
    ]);
    prop_oneof![
        (0..2usize, keys).prop_map(|(p, k)| Step::Keys(p, k)),
        "[a-z]{0,8}".prop_map(Step::DiskWrite),
        (0..2usize).prop_map(Step::Save),
        (0..2usize).prop_map(Step::ExtUndo),
        (0..2usize).prop_map(Step::ExtRedo),
    ]
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(64))]
    #[test]
    fn prop_outside_writes_keep_panes_consistent(
        steps in prop::collection::vec(step_strategy(), 1..30)
    ) {
        let dir = TempDir::new().unwrap();
        let path = dir.path().join("prop.txt");
        fs::write(&path, "alpha\nbeta\ngamma\n").unwrap();
        let mut h = MultiPaneHarness::new();
        let panes = [
            h.add_pane(path_arg(&path), 24, 6).unwrap(),
            h.add_pane(path_arg(&path), 24, 6).unwrap(),
        ];
        let doc_id = h.pane_client_state(panes[0]).document_id;

        for step in steps {
            match step {
                Step::Keys(p, keys) => h.press_keys(panes[p], keys).unwrap(),
                Step::DiskWrite(line) => {
                    // An agent rewrites the first line of whatever is on disk.
                    let disk = fs::read_to_string(&path).unwrap();
                    let rest = disk.find('\n').map_or("", |i| &disk[i..]);
                    fs::write(&path, format!("{line}{rest}")).unwrap();
                    h.ingest_file(&path).unwrap();
                }
                Step::Save(p) => {
                    h.save(panes[p]).unwrap();
                    prop_assert_eq!(fs::read_to_string(&path).unwrap(), h.buffer_text(doc_id));
                }
                Step::ExtUndo(p) => h.press_keys(panes[p], ":ext undo<ret>").unwrap(),
                Step::ExtRedo(p) => h.press_keys(panes[p], ":ext redo<ret>").unwrap(),
            }
            let doc = h.server().document(doc_id).unwrap();
            prop_assert!(!doc.has_deferred_ops());
            h.assert_all_full_redraw_equivalence().unwrap();
        }
    }
}
