use editor_protocol::{
    ClientMessage, LinePatchOp, Mode, ServerMessage, TextPoint, ViewDiff, ViewportSize, VisibleLine,
};
use editor_server::{UnixSocketServer, WorkspaceServer, connect_unix};
use editor_tui::{CellKind, ClientAction, CursorShape, Theme, TuiClient, VirtualTerminal};
use pilobolus::E2eHarness;
use proptest::prelude::*;
use std::fmt::Write as _;
use std::fs;
use std::path::Path;
use tempfile::TempDir;

#[derive(Clone, Debug, Eq, PartialEq)]
enum FixtureAction {
    Keys(String),
    Stdin(String),
    Paste(String),
    Resize(u16, u16),
    ExternalWrite(String),
    UndoExternal,
    RedoExternal,
}

#[derive(Clone, Debug, Eq, PartialEq)]
struct SnapshotCase {
    name: String,
    width: u16,
    height: u16,
    initial_text: String,
    actions: Vec<FixtureAction>,
    expect_buffer: String,
    expect_snapshot: String,
}

fn parse_size(raw: &str) -> anyhow::Result<(u16, u16)> {
    let (w_str, h_str) = raw
        .trim()
        .split_once('x')
        .ok_or_else(|| anyhow::anyhow!("invalid size {raw:?}, expected WxH"))?;
    let w: u16 = w_str.trim().parse()?;
    let h: u16 = h_str.trim().parse()?;
    Ok((w, h))
}

fn parse_fixture_file(src: &str) -> anyhow::Result<Vec<SnapshotCase>> {
    let lines: Vec<&str> = src.lines().collect();
    let mut i = 0usize;
    let mut cases = Vec::new();

    while i < lines.len() {
        let trimmed = lines[i].trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            i += 1;
            continue;
        }
        let Some(name_rest) = trimmed.strip_prefix("=== case:") else {
            anyhow::bail!("unexpected line {} in fixture: {:?}", i + 1, lines[i]);
        };
        let name = name_rest.trim().to_owned();
        i += 1;

        let mut size = None;
        while i < lines.len() && lines[i].trim() != "--- text ---" {
            let l = lines[i].trim();
            if let Some(s) = l.strip_prefix("size:") {
                size = Some(parse_size(s)?);
            } else if !l.is_empty() && !l.starts_with('#') {
                anyhow::bail!("unexpected header in case {name}: {:?}", lines[i]);
            }
            i += 1;
        }
        let (width, height) =
            size.ok_or_else(|| anyhow::anyhow!("case {name} missing `size: WxH`"))?;
        anyhow::ensure!(i < lines.len(), "case {name} missing `--- text ---`");
        i += 1;

        let text_line = lines
            .get(i)
            .ok_or_else(|| anyhow::anyhow!("case {name} missing initial text JSON literal"))?;
        let initial_text: String = serde_json::from_str(text_line.trim())?;
        i += 1;

        anyhow::ensure!(
            lines.get(i).map(|s| s.trim()) == Some("--- actions ---"),
            "case {name} expected `--- actions ---` at line {}",
            i + 1
        );
        i += 1;

        let mut actions = Vec::new();
        while i < lines.len() && lines[i].trim() != "--- expect buffer ---" {
            let lead_trimmed = lines[i].trim_start();
            let line = lead_trimmed.trim();
            if line.is_empty() || line.starts_with('#') {
                i += 1;
                continue;
            }
            let act = if let Some(rest) = lead_trimmed.strip_prefix("keys:") {
                let keys = rest.strip_prefix(' ').unwrap_or(rest);
                FixtureAction::Keys(keys.to_owned())
            } else if let Some(rest) = line.strip_prefix("stdin:") {
                FixtureAction::Stdin(serde_json::from_str(rest.trim())?)
            } else if let Some(rest) = line.strip_prefix("paste:") {
                FixtureAction::Paste(serde_json::from_str(rest.trim())?)
            } else if let Some(rest) = line.strip_prefix("resize:") {
                let (w, h) = parse_size(rest)?;
                FixtureAction::Resize(w, h)
            } else if let Some(rest) = line.strip_prefix("external_write:") {
                FixtureAction::ExternalWrite(serde_json::from_str(rest.trim())?)
            } else if line == "undo_external" {
                FixtureAction::UndoExternal
            } else if line == "redo_external" {
                FixtureAction::RedoExternal
            } else {
                anyhow::bail!("unknown action in case {name}: {line:?}");
            };
            actions.push(act);
            i += 1;
        }

        anyhow::ensure!(
            lines.get(i).map(|s| s.trim()) == Some("--- expect buffer ---"),
            "case {name} missing `--- expect buffer ---`"
        );
        i += 1;

        let buf_line = lines
            .get(i)
            .ok_or_else(|| anyhow::anyhow!("case {name} missing expected buffer JSON literal"))?;
        let expect_buffer: String = serde_json::from_str(buf_line.trim())?;
        i += 1;

        anyhow::ensure!(
            lines.get(i).map(|s| s.trim()) == Some("--- expect snapshot ---"),
            "case {name} expected `--- expect snapshot ---`"
        );
        i += 1;

        let snap_start = i;
        while i < lines.len() && lines[i].trim() != "=== end ===" {
            i += 1;
        }
        anyhow::ensure!(
            lines.get(i).map(|s| s.trim()) == Some("=== end ==="),
            "case {name} missing `=== end ===`"
        );
        let expect_snapshot = lines[snap_start..i].join("\n");
        i += 1;

        cases.push(SnapshotCase {
            name,
            width,
            height,
            initial_text,
            actions,
            expect_buffer,
            expect_snapshot,
        });
    }

    Ok(cases)
}

fn format_fixture_file(cases: &[SnapshotCase]) -> anyhow::Result<String> {
    let mut out = String::new();
    for (idx, c) in cases.iter().enumerate() {
        if idx > 0 {
            out.push('\n');
        }
        writeln!(out, "=== case: {}", c.name)?;
        writeln!(out, "size: {}x{}", c.width, c.height)?;
        writeln!(out, "--- text ---")?;
        writeln!(out, "{}", serde_json::to_string(&c.initial_text)?)?;
        writeln!(out, "--- actions ---")?;
        for act in &c.actions {
            match act {
                FixtureAction::Keys(k) => {
                    let trimmed = k.trim_end_matches(' ');
                    let trailing_spaces = k.len() - trimmed.len();
                    write!(out, "keys: {trimmed}")?;
                    for _ in 0..trailing_spaces {
                        out.push_str("<space>");
                    }
                    out.push('\n');
                }
                FixtureAction::Stdin(s) => {
                    writeln!(out, "stdin: {}", serde_json::to_string(s)?)?;
                }
                FixtureAction::Paste(p) => {
                    writeln!(out, "paste: {}", serde_json::to_string(p)?)?;
                }
                FixtureAction::Resize(w, h) => writeln!(out, "resize: {w}x{h}")?,
                FixtureAction::ExternalWrite(s) => {
                    writeln!(out, "external_write: {}", serde_json::to_string(s)?)?;
                }
                FixtureAction::UndoExternal => writeln!(out, "undo_external")?,
                FixtureAction::RedoExternal => writeln!(out, "redo_external")?,
            }
        }
        writeln!(out, "--- expect buffer ---")?;
        writeln!(out, "{}", serde_json::to_string(&c.expect_buffer)?)?;
        writeln!(out, "--- expect snapshot ---")?;
        writeln!(out, "{}", c.expect_snapshot)?;
        writeln!(out, "=== end ===")?;
    }
    Ok(out)
}

fn run_fixture_case(case: &SnapshotCase) -> anyhow::Result<(String, String)> {
    let mut h = E2eHarness::new(&case.initial_text, case.width, case.height)?;
    h.assert_full_redraw_equivalence()?;
    for act in &case.actions {
        match act {
            FixtureAction::Keys(k) => h.press_keys(k)?,
            FixtureAction::Stdin(raw) => h.feed_raw_terminal_input(raw.as_bytes())?,
            FixtureAction::Paste(text) => h.send_paste(text.clone())?,
            FixtureAction::Resize(w, ht) => h.resize(*w, *ht)?,
            FixtureAction::ExternalWrite(text) => h.external_write(text)?,
            FixtureAction::UndoExternal => h.undo_external()?,
            FixtureAction::RedoExternal => h.redo_external()?,
        }
        if h.status_error().is_none() {
            h.assert_full_redraw_equivalence()?;
        }
    }
    Ok((h.buffer_text(), h.snapshot()))
}

fn first_diff_line(expected: &str, actual: &str) -> (usize, String, String) {
    let mut exp_lines = expected.lines();
    let mut act_lines = actual.lines();
    let mut line_no = 1usize;
    loop {
        match (exp_lines.next(), act_lines.next()) {
            (Some(e), Some(a)) if e == a => line_no += 1,
            (e, a) => {
                return (
                    line_no,
                    e.unwrap_or("<EOF>").to_owned(),
                    a.unwrap_or("<EOF>").to_owned(),
                );
            }
        }
    }
}

fn run_fixture_dir(dir: &Path, update: bool) -> anyhow::Result<usize> {
    let mut paths: Vec<_> = fs::read_dir(dir)?
        .filter_map(|e| e.ok().map(|ent| ent.path()))
        .filter(|p| p.extension().and_then(|s| s.to_str()) == Some("snap"))
        .collect();
    paths.sort();

    let mut total_cases = 0usize;
    let mut mismatches = Vec::new();
    for path in paths {
        let src = fs::read_to_string(&path)?;
        let mut cases = parse_fixture_file(&src)?;
        let mut changed = false;

        for case in &mut cases {
            let (actual_buf, actual_snap) = run_fixture_case(case)?;
            if update {
                if case.expect_buffer != actual_buf || case.expect_snapshot != actual_snap {
                    case.expect_buffer = actual_buf;
                    case.expect_snapshot = actual_snap;
                    changed = true;
                }
            } else {
                if actual_buf != case.expect_buffer {
                    mismatches.push(format!(
                        "{}::{}: buffer mismatch (expected {:?}, got {:?})",
                        path.display(),
                        case.name,
                        case.expect_buffer,
                        actual_buf
                    ));
                }
                if actual_snap != case.expect_snapshot {
                    let (line, exp, act) = first_diff_line(&case.expect_snapshot, &actual_snap);
                    mismatches.push(format!(
                        "{}::{}: snapshot mismatch at line {line}\n  expected: {exp:?}\n  actual:   {act:?}",
                        path.display(),
                        case.name,
                    ));
                }
            }
            total_cases += 1;
        }

        if update && changed {
            fs::write(&path, format_fixture_file(&cases)?)?;
        }
    }

    if !mismatches.is_empty() {
        anyhow::bail!(
            "{} snapshot mismatch(es) across {total_cases} cases (run with UPDATE_SNAPSHOTS=1 to bless):\n{}",
            mismatches.len(),
            mismatches.join("\n")
        );
    }

    Ok(total_cases)
}

#[test]
fn test_e2e_snapshot_fixtures() {
    let fixtures_dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures");
    let update = std::env::var_os("UPDATE_SNAPSHOTS").is_some_and(|v| v == "1");
    let total = run_fixture_dir(&fixtures_dir, update).unwrap();
    assert!(
        total >= 50,
        "expected at least 50 regression snapshot cases, got {total}"
    );
}

#[test]
fn test_e2e_snapshot_bless_roundtrip() {
    let dir = TempDir::new().unwrap();
    let snap_path = dir.path().join("sample.snap");
    let stale_cases = vec![
        SnapshotCase {
            name: "trailing_space_preserved".to_owned(),
            width: 22,
            height: 5,
            initial_text: "hello".to_owned(),
            actions: vec![FixtureAction::Keys("ihi ".to_owned())],
            expect_buffer: "wrong".to_owned(),
            expect_snapshot: "wrong".to_owned(),
        },
        SnapshotCase {
            name: "bless_check_second".to_owned(),
            width: 20,
            height: 5,
            initial_text: "world".to_owned(),
            actions: vec![FixtureAction::Keys("A!<esc>".to_owned())],
            expect_buffer: "wrong".to_owned(),
            expect_snapshot: "wrong".to_owned(),
        },
    ];
    fs::write(&snap_path, format_fixture_file(&stale_cases).unwrap()).unwrap();

    // Non-bless mode collects all mismatches across cases in one error report.
    let err = run_fixture_dir(dir.path(), false).unwrap_err().to_string();
    assert!(err.contains("4 snapshot mismatch(es)"));
    assert!(err.contains("trailing_space_preserved"));
    assert!(err.contains("bless_check_second"));

    // Bless mode rewrites expectations and encodes trailing spaces as `<space>`.
    assert_eq!(run_fixture_dir(dir.path(), true).unwrap(), 2);
    assert_eq!(run_fixture_dir(dir.path(), false).unwrap(), 2);
    let raw_blessed = fs::read_to_string(&snap_path).unwrap();
    assert!(raw_blessed.contains("keys: ihi<space>\n"));
    assert!(!raw_blessed.lines().any(|l| l.ends_with(' ')));
    let parsed = parse_fixture_file(&raw_blessed).unwrap();
    assert_eq!(parsed[0].expect_buffer, "hi hello");
    assert_eq!(parsed[1].expect_buffer, "world!");
}

#[test]
fn test_default_socket_path_creates_private_runtime_dir() {
    use std::os::unix::fs::PermissionsExt;

    let dir = TempDir::new().unwrap();
    let xdg_sock = pilobolus::resolve_socket_path_with_xdg(dir.path(), Some(dir.path())).unwrap();
    let xdg_parent = xdg_sock.parent().unwrap();
    assert_eq!(xdg_parent, dir.path().join("pilobolus"));
    let xdg_meta = fs::symlink_metadata(xdg_parent).unwrap();
    assert!(!xdg_meta.file_type().is_symlink() && xdg_meta.is_dir());
    assert_eq!(xdg_meta.permissions().mode() & 0o777, 0o700);

    // Without XDG_RUNTIME_DIR the socket goes under /tmp whatever $TMPDIR says, so a shell
    // that rewrites $TMPDIR (a Nix dev shell, which CI runs in) reaches the same server.
    let fallback_sock = pilobolus::resolve_socket_path_with_xdg(dir.path(), None).unwrap();
    let fb_parent = fallback_sock.parent().unwrap();
    let uid = rustix::process::getuid().as_raw();
    assert_eq!(fb_parent, Path::new(&format!("/tmp/pilobolus-{uid}")));
    let fb_meta = fs::symlink_metadata(fb_parent).unwrap();
    assert!(!fb_meta.file_type().is_symlink() && fb_meta.is_dir());
    assert_eq!(fb_meta.permissions().mode() & 0o777, 0o700);
}

#[test]
fn test_e2e_kitty_keyboard_protocol_and_bracketed_paste() {
    let mut h = E2eHarness::new("alpha beta", 28, 5).unwrap();

    // Kitty CSI u: 'i', 'X' (with shifted codepoint), ignored key-release for 'X', Escape, 'w', 'd'
    h.feed_raw_terminal_input(b"\x1b[105u\x1b[120:88;2u\x1b[120;1:3u\x1b[27u\x1b[119u\x1b[100u")
        .unwrap();
    assert_eq!(h.buffer_text(), "Xbeta");
    h.assert_full_redraw_equivalence().unwrap();

    // Enter insert mode, feed bracketed paste with CRLF normalization, exit insert mode
    h.feed_raw_terminal_input(b"i\x1b[200~one\r\ntwo\x1b[201~\x1b[27u")
        .unwrap();
    assert_eq!(h.buffer_text(), "Xone\ntwobeta");
    h.assert_full_redraw_equivalence().unwrap();

    // Select all (`%`) + Alt+s via Kitty CSI 115;3u splits into 2 cursors
    h.feed_raw_terminal_input(b"\x1b[37u\x1b[115;3u").unwrap();
    assert_eq!(h.client_state().selections.len(), 2);
    h.assert_full_redraw_equivalence().unwrap();
}

#[test]
fn test_e2e_style_invariants_multicursor_and_external_edit() {
    let theme = Theme::default();

    // Multi-cursor primary vs secondary selection/cursor styles and statusline badges
    let mut mc = E2eHarness::new("foo\nbar\nbaz\n", 24, 6).unwrap();
    mc.press_keys("%<A-s>").unwrap();
    assert_eq!(mc.client_state().selections.len(), 3);
    assert_eq!(
        mc.screen().cell(0, 3).unwrap().style,
        theme.selection_primary
    );
    assert_eq!(
        mc.screen().cell(1, 2).unwrap().style,
        theme.selection_secondary
    );
    assert_eq!(
        mc.screen().cell(1, 4).unwrap().style,
        theme.cursor_secondary
    );
    mc.assert_full_redraw_equivalence().unwrap();

    // External edit highlighting and WideContinuation cell invariants
    let mut ext = E2eHarness::new("a\u{0301} 日本語\nsecond line\n", 28, 6).unwrap();
    assert!(matches!(
        ext.screen().cell(0, 5).unwrap().kind,
        CellKind::WideContinuation
    ));
    ext.press_keys("jA // human<esc>").unwrap();
    ext.external_write("AGENT EDIT\nsecond line\n").unwrap();
    assert_eq!(ext.screen().cell(0, 2).unwrap().style, theme.external_edit);
    assert_eq!(
        ext.screen().cell(5, 0).unwrap().style,
        theme.statusline_normal
    );
    ext.assert_full_redraw_equivalence().unwrap();

    ext.undo_external().unwrap();
    assert_ne!(ext.screen().cell(0, 2).unwrap().style, theme.external_edit);
    ext.assert_full_redraw_equivalence().unwrap();
}

#[test]
fn test_e2e_ctrl_s_save_recoverable_error_and_ctrl_q_exit() {
    let theme = Theme::default();

    // 1. Ctrl+S on an unbacked scratch buffer triggers a recoverable statusline error without exiting.
    let mut scratch = E2eHarness::new("hello", 36, 5).unwrap();
    scratch.feed_raw_terminal_input(b"\x1b[115;5u").unwrap(); // Ctrl+S via Kitty CSI u
    assert!(!scratch.has_exited());
    assert!(scratch.status_error().is_some());
    assert!(scratch.screen().plain_lines()[4].contains("error:"));
    assert_eq!(
        scratch.screen().cell(4, 6).unwrap().style,
        theme.statusline_error
    );

    // Subsequent edits clear the error and continue cleanly.
    scratch.press_keys("i!<esc>").unwrap();
    assert_eq!(scratch.status_error(), None);
    assert_eq!(scratch.buffer_text(), "!hello");
    scratch.assert_full_redraw_equivalence().unwrap();

    // 2. Ctrl+S on a file-backed buffer saves to disk and clears `[+]`; Ctrl+Q detaches and quits.
    let dir = TempDir::new().unwrap();
    let file_path = dir.path().join("saved.txt");
    fs::write(&file_path, "initial\n").unwrap();
    let mut backed = E2eHarness::open_file(&file_path, 36, 5).unwrap();
    backed.press_keys("iok <esc>").unwrap();
    assert!(backed.client_state().dirty);

    // Raw C0 Ctrl+S (`\x13`) saves cleanly
    backed.feed_raw_terminal_input(b"\x13").unwrap();
    assert!(!backed.has_exited());
    assert!(!backed.client_state().dirty);
    assert_eq!(fs::read_to_string(&file_path).unwrap(), "ok initial\n");

    // Raw C0 Ctrl+Q (`\x11`) detaches and frees the ViewSession on the server
    backed.feed_raw_terminal_input(b"\x11").unwrap();
    assert!(backed.has_exited());
    assert_eq!(backed.active_view_count(), 0);
}

#[test]
fn test_e2e_client_revision_gap_triggers_full_resync() {
    let mut h = E2eHarness::new("one\ntwo\nthree\n", 24, 6).unwrap();
    h.press_keys("iX<esc>").unwrap();
    let vid = h.view_id();
    let did = h.client_state().document_id;
    let cur_rev = h.client_state().revision;
    let viewport = h.client_state().viewport;

    // Inject an out-of-order incremental diff skipping ahead by 5 revisions with a bad splice.
    let skipped = ServerMessage::ViewUpdate(Box::new(ViewDiff {
        view_id: vid,
        document_id: did,
        revision: cur_rev + 5,
        ack_seq: 99,
        is_full: false,
        viewport,
        mode: Mode::Normal,
        dirty: true,
        has_external_edits: false,
        title: None,
        line_ops: vec![LinePatchOp::Splice {
            index: 999,
            delete_count: 1,
            insert: vec![VisibleLine::plain("corrupt")],
        }],
        selections: vec![],
        prompt: None,
        status_message: None,
    }));
    let action = h.inject_server_message(skipped).unwrap();
    assert_eq!(action, ClientAction::Continue);

    // Pump requests FullSync -> server replies with is_full=true restoring truth.
    h.pump().unwrap();
    assert_eq!(h.buffer_text(), "Xone\ntwo\nthree\n");
    assert_eq!(h.client_state().selections[0].cursor, TextPoint::new(0, 1));
    h.assert_full_redraw_equivalence().unwrap();
}

#[test]
fn test_e2e_unix_socket_single_view_guard_and_reattach_after_detach() {
    let dir = TempDir::new().unwrap();
    let file_path = dir.path().join("single_view.txt");
    fs::write(&file_path, "first line\nsecond line\n").unwrap();
    let sock_path = dir.path().join("pb.sock");

    let srv = UnixSocketServer::bind(&sock_path, WorkspaceServer::new()).unwrap();
    let handle = srv.spawn();

    // Client 1 opens the file over Unix socket using TuiClient::start_session + recv_until_rendered
    let mut c1 = TuiClient::new(connect_unix(&sock_path).unwrap());
    let mut vt1 = VirtualTerminal::new(32, 8);
    c1.start_session(
        "c1",
        Some(file_path.to_string_lossy().into_owned()),
        ViewportSize::new(32, 8),
    )
    .unwrap();
    assert_eq!(
        c1.recv_until_rendered(&mut vt1).unwrap(),
        ClientAction::Rendered
    );

    // Client 2 attempting to attach to the SAME document while c1 is active is rejected cleanly.
    let mut c2_rejected = TuiClient::new(connect_unix(&sock_path).unwrap());
    let mut vt2_rej = VirtualTerminal::new(32, 8);
    c2_rejected
        .start_session(
            "c2",
            Some(file_path.to_string_lossy().into_owned()),
            ViewportSize::new(32, 8),
        )
        .unwrap();
    let err = c2_rejected.recv_until_rendered(&mut vt2_rej).unwrap_err();
    assert!(err.to_string().contains("already has an active view"));
    drop(c2_rejected);

    // Client 1 inserts text, saves with Ctrl+S, and quits with Ctrl+Q (detaching view)
    c1.on_stdin(b"iok \x1b").unwrap();
    for _ in 0..5 {
        assert_eq!(
            c1.recv_until_rendered(&mut vt1).unwrap(),
            ClientAction::Rendered
        );
    }
    assert!(c1.view_state().unwrap().dirty);
    assert_eq!(vt1.cursor_shape(), CursorShape::Block);

    assert_eq!(c1.on_stdin(b"\x13").unwrap(), ClientAction::Continue);
    assert_eq!(
        c1.recv_until_rendered(&mut vt1).unwrap(),
        ClientAction::Rendered
    );
    assert!(!c1.view_state().unwrap().dirty);
    assert_eq!(
        fs::read_to_string(&file_path).unwrap(),
        "ok first line\nsecond line\n"
    );

    assert_eq!(c1.on_stdin(b"\x11").unwrap(), ClientAction::Quit);
    drop(c1);

    // Client 3 can now attach once client 1's disconnect/detach completes on the server thread.
    let mut c3 = None;
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
    while std::time::Instant::now() < deadline {
        let mut candidate = TuiClient::new(connect_unix(&sock_path).unwrap());
        let mut vt3 = VirtualTerminal::new(32, 8);
        candidate
            .start_session(
                "c3",
                Some(file_path.to_string_lossy().into_owned()),
                ViewportSize::new(32, 8),
            )
            .unwrap();
        if candidate.recv_until_rendered(&mut vt3).is_ok() {
            assert!(vt3.grid().plain_lines()[0].contains("ok first line"));
            assert_eq!(vt3.cursor_shape(), CursorShape::Block);
            c3 = Some((candidate, vt3));
            break;
        }
        std::thread::sleep(std::time::Duration::from_millis(5));
    }
    let (mut c3, _vt3) = c3.expect("c3 should attach after c1 detached");

    use editor_protocol::MessageSender;
    c3.endpoint_mut().send(&ClientMessage::Shutdown).unwrap();
    drop(c3);
    handle.shutdown().unwrap();
}

#[test]
fn test_e2e_duplicate_resize_preserves_screen() {
    let mut h = E2eHarness::new("alpha\nbeta\ngamma\n", 4, 3).unwrap();
    h.assert_full_redraw_equivalence().unwrap();
    h.resize(44, 12).unwrap();
    h.assert_full_redraw_equivalence().unwrap();
    h.resize(44, 12).unwrap();
    h.assert_full_redraw_equivalence().unwrap();
    assert!(h.screen().plain_lines()[0].contains("alpha"));
}

#[derive(Clone, Debug)]
enum UiFuzzStep {
    Keys(String),
    RawInput(Vec<u8>),
    Resize(u16, u16),
    ExternalRewrite(String),
    UndoExternal,
    RedoExternal,
}

fn ui_fuzz_step_strategy() -> impl Strategy<Value = UiFuzzStep> {
    prop_oneof![
        prop_oneof![
            Just("h".to_owned()),
            Just("l".to_owned()),
            Just("j".to_owned()),
            Just("k".to_owned()),
            Just("w".to_owned()),
            Just("b".to_owned()),
            Just("x".to_owned()),
            Just("d".to_owned()),
            Just("u".to_owned()),
            Just("U".to_owned()),
            Just("v".to_owned()),
            Just("%".to_owned()),
            Just("<A-s>".to_owned()),
            Just("C".to_owned()),
            Just("iZ<esc>".to_owned()),
            Just("aあ<esc>".to_owned()),
            Just("o🏳️‍🌈<esc>".to_owned()),
        ]
        .prop_map(UiFuzzStep::Keys),
        prop_oneof![
            Just(b"\x1b[105u\x1b[120:88;2u\x1b[27u".to_vec()),
            Just(b"\x1b[108u\x1b[108;1:3u".to_vec()),
            Just(b"i\x1b[200~pa\nst\x1b[201~\x1b[27u".to_vec()),
        ]
        .prop_map(UiFuzzStep::RawInput),
        (1u16..=45, 1u16..=16).prop_map(|(w, h)| UiFuzzStep::Resize(w, h)),
        "[a-z]{1,8}".prop_map(UiFuzzStep::ExternalRewrite),
        Just(UiFuzzStep::UndoExternal),
        Just(UiFuzzStep::RedoExternal),
    ]
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(48))]
    #[test]
    fn prop_e2e_full_redraw_equivalence_under_random_inputs_resize_and_external(
        init_w in 4u16..=36,
        init_h in 3u16..=12,
        steps in prop::collection::vec(ui_fuzz_step_strategy(), 1..30)
    ) {
        let mut h = E2eHarness::new(
            "alpha あいう\nbeta 🏳️‍🌈\ngamma delta\nepsilon\n",
            init_w,
            init_h,
        ).unwrap();
        h.assert_full_redraw_equivalence().unwrap();

        for step in steps {
            match step {
                UiFuzzStep::Keys(k) => h.press_keys(&k).unwrap(),
                UiFuzzStep::RawInput(bytes) => h.feed_raw_terminal_input(&bytes).unwrap(),
                UiFuzzStep::Resize(w, ht) => h.resize(w, ht).unwrap(),
                UiFuzzStep::ExternalRewrite(s) => {
                    let new_disk = format!("{s}\nbeta 🏳️‍🌈\ngamma delta\nepsilon\n");
                    h.external_write(&new_disk).unwrap();
                }
                UiFuzzStep::UndoExternal => h.undo_external().unwrap(),
                UiFuzzStep::RedoExternal => h.redo_external().unwrap(),
            }
            h.assert_full_redraw_equivalence().unwrap();
        }
    }
}
