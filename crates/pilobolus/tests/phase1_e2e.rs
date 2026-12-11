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

fn apply_action(h: &mut E2eHarness, act: &FixtureAction) -> anyhow::Result<()> {
    match act {
        FixtureAction::Keys(k) => h.press_keys(k),
        FixtureAction::Stdin(raw) => h.feed_raw_terminal_input(raw.as_bytes()),
        FixtureAction::Paste(text) => h.send_paste(text.clone()),
        FixtureAction::Resize(w, ht) => h.resize(*w, *ht),
        FixtureAction::ExternalWrite(text) => h.external_write(text),
        FixtureAction::UndoExternal => h.undo_external(),
        FixtureAction::RedoExternal => h.redo_external(),
    }
}

fn run_fixture_case(case: &SnapshotCase) -> anyhow::Result<(String, String)> {
    let mut h = E2eHarness::new(&case.initial_text, case.width, case.height)?;
    h.assert_full_redraw_equivalence()?;
    for act in &case.actions {
        apply_action(&mut h, act)?;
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
fn test_e2e_style_invariants_multicursor_and_external_write() {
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

    // External writes merge without any highlight layer; WideContinuation cell invariants
    let mut ext = E2eHarness::new("a\u{0301} 日本語\nsecond line\n", 28, 6).unwrap();
    assert!(matches!(
        ext.screen().cell(0, 5).unwrap().kind,
        CellKind::WideContinuation
    ));
    ext.press_keys("jA // human<esc>").unwrap();
    ext.external_write("AGENT EDIT\nsecond line\n").unwrap();
    assert_eq!(ext.buffer_text(), "AGENT EDIT\nsecond line // human\n");
    assert_eq!(ext.screen().cell(0, 2).unwrap().style, theme.text);
    assert_eq!(
        ext.screen().cell(5, 0).unwrap().style,
        theme.statusline_normal
    );
    ext.assert_full_redraw_equivalence().unwrap();

    ext.undo_external().unwrap();
    assert_eq!(
        ext.buffer_text(),
        "a\u{0301} 日本語\nsecond line // human\n"
    );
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
        title: None,
        line_ops: vec![LinePatchOp::Splice {
            index: 999,
            delete_count: 1,
            insert: vec![VisibleLine::plain("corrupt")],
        }],
        selections: vec![],
        prompt: None,
        status_message: None,
        picker: None,
        popup: None,
        indicators: Vec::new(),
        read_only: false,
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
fn test_e2e_unix_socket_multi_view_broadcast_and_reattach_after_detach() {
    let dir = TempDir::new().unwrap();
    let file_path = dir.path().join("multi_view.txt");
    fs::write(&file_path, "first line\nsecond line\n").unwrap();
    let sock_path = dir.path().join("pb.sock");

    let srv = UnixSocketServer::bind(&sock_path, WorkspaceServer::new()).unwrap();
    let handle = srv.spawn();

    // Client 1 opens the file over Unix socket
    let mut c1 = TuiClient::new(connect_unix(&sock_path).unwrap());
    let mut vt1 = VirtualTerminal::new(36, 8);
    c1.start_session(
        "c1",
        Some(file_path.to_string_lossy().into_owned()),
        ViewportSize::new(36, 8),
    )
    .unwrap();
    assert_eq!(
        c1.recv_until_rendered(&mut vt1).unwrap(),
        ClientAction::Rendered
    );

    // Client 2 attaches to the SAME document concurrently (Phase 2 multi-pane support)
    let mut c2 = TuiClient::new(connect_unix(&sock_path).unwrap());
    let mut vt2 = VirtualTerminal::new(36, 8);
    c2.start_session(
        "c2",
        Some(file_path.to_string_lossy().into_owned()),
        ViewportSize::new(36, 8),
    )
    .unwrap();
    assert_eq!(
        c2.recv_until_rendered(&mut vt2).unwrap(),
        ClientAction::Rendered
    );

    // Client 1 inserts "ok " and exits Insert mode -> Client 2 receives live broadcast updates!
    c1.on_stdin(b"iok \x1b").unwrap();
    for _ in 0..5 {
        assert_eq!(
            c1.recv_until_rendered(&mut vt1).unwrap(),
            ClientAction::Rendered
        );
    }
    for _ in 0..3 {
        assert_eq!(
            c2.recv_until_rendered(&mut vt2).unwrap(),
            ClientAction::Rendered
        );
    }
    assert!(vt2.grid().plain_lines()[0].contains("ok first line"));
    assert!(c2.view_state().unwrap().dirty);

    // Client 1 saves with Ctrl+S -> both clients clear `[+]` dirty flag
    assert_eq!(c1.on_stdin(b"\x13").unwrap(), ClientAction::Continue);
    assert_eq!(
        c1.recv_until_rendered(&mut vt1).unwrap(),
        ClientAction::Rendered
    );
    assert_eq!(
        c2.recv_until_rendered(&mut vt2).unwrap(),
        ClientAction::Rendered
    );
    assert!(!c1.view_state().unwrap().dirty);
    assert!(!c2.view_state().unwrap().dirty);
    assert_eq!(
        fs::read_to_string(&file_path).unwrap(),
        "ok first line\nsecond line\n"
    );

    // Client 1 quits with Ctrl+Q; Client 2 remains attached and Client 3 can also attach
    assert_eq!(c1.on_stdin(b"\x11").unwrap(), ClientAction::Quit);
    drop(c1);

    let mut c3 = TuiClient::new(connect_unix(&sock_path).unwrap());
    let mut vt3 = VirtualTerminal::new(36, 8);
    c3.start_session(
        "c3",
        Some(file_path.to_string_lossy().into_owned()),
        ViewportSize::new(36, 8),
    )
    .unwrap();
    assert_eq!(
        c3.recv_until_rendered(&mut vt3).unwrap(),
        ClientAction::Rendered
    );
    assert!(vt3.grid().plain_lines()[0].contains("ok first line"));
    assert_eq!(vt3.cursor_shape(), CursorShape::Block);

    drop(c2);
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

/// Replays every snapshot case with the client's side recorded, for the Zig client to replay
/// without a server (`zig/tui/transcript.zig`): one JSON object per case and line.
#[test]
fn client_transcript_fixtures() {
    let fixtures_dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures");
    let mut paths: Vec<_> = fs::read_dir(&fixtures_dir)
        .unwrap()
        .filter_map(|e| e.ok().map(|ent| ent.path()))
        .filter(|p| p.extension().and_then(|s| s.to_str()) == Some("snap"))
        .collect();
    paths.sort();

    let mut out = String::new();
    for path in paths {
        let cases = parse_fixture_file(&fs::read_to_string(&path).unwrap()).unwrap();
        for case in cases {
            let mut h =
                E2eHarness::new_recording(&case.initial_text, case.width, case.height).unwrap();
            h.record_screen();
            for act in &case.actions {
                apply_action(&mut h, act).unwrap();
                h.record_screen();
            }
            let line = serde_json::json!({ "name": case.name, "events": h.take_transcript() });
            writeln!(out, "{line}").unwrap();
        }
    }
    for (name, text, (width, height), steps) in client_scenarios() {
        let mut h = E2eHarness::new_recording(text, width, height).unwrap();
        h.record_screen();
        for step in steps {
            match step {
                ScenarioStep::Keys(k) => h.press_keys(k).unwrap(),
                ScenarioStep::Server(json) => {
                    let msg: ServerMessage = serde_json::from_value(json).unwrap();
                    h.send_from_server(&msg).unwrap();
                }
            }
            h.record_screen();
        }
        let line = serde_json::json!({ "name": name, "events": h.take_transcript() });
        writeln!(out, "{line}").unwrap();
    }

    let path =
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../../zig/testdata/tui/transcripts.jsonl");
    if std::env::var_os("UPDATE_FIXTURES").is_some_and(|v| v == "1") {
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, &out).unwrap();
        return;
    }
    let current = fs::read_to_string(&path).unwrap_or_default();
    assert!(
        current == out,
        "{} is out of date; run `UPDATE_FIXTURES=1 cargo test -p pilobolus --test phase1_e2e client_transcript_fixtures`",
        path.display()
    );
}

enum ScenarioStep {
    Keys(&'static str),
    /// A message the client gets as if from the server, written as its JSON.
    Server(serde_json::Value),
}

/// A `ViewUpdate` for view 1 of document 1: `fields` over a full diff with no lines.
fn view_update(fields: serde_json::Value) -> ScenarioStep {
    let mut diff = serde_json::json!({
        "view_id": 1, "document_id": 1, "revision": 1, "ack_seq": 0, "is_full": true,
        "viewport": {"top_line": 0, "sub_line_row_offset": 0, "total_lines": 1,
                     "size": {"width": 40, "height": 12}},
        "mode": "Normal", "dirty": false, "title": null, "line_ops": [], "selections": [],
    });
    for (k, v) in fields.as_object().unwrap() {
        diff[k] = v.clone();
    }
    ScenarioStep::Server(serde_json::json!({ "ViewUpdate": diff }))
}

fn lines(lines: serde_json::Value) -> serde_json::Value {
    serde_json::json!([{"Splice": {"index": 0, "delete_count": 0, "insert": lines}}])
}

fn sel(start: (u32, u32), end: (u32, u32), cursor: (u32, u32), primary: bool) -> serde_json::Value {
    let p = |(line, column_byte): (u32, u32)| serde_json::json!({"line": line, "column_byte": column_byte});
    serde_json::json!({"start": p(start), "end": p(end), "cursor": p(cursor), "is_primary": primary})
}

/// What the snapshot cases do not reach: the picker, popups, prompts, syntax colors,
/// diagnostics, indicators, theme and layout settings, resyncs, errors and detaching.
#[allow(clippy::type_complexity, clippy::too_many_lines)]
fn client_scenarios() -> Vec<(&'static str, &'static str, (u16, u16), Vec<ScenarioStep>)> {
    use ScenarioStep::{Keys, Server};
    use serde_json::json;
    let config = |layout: serde_json::Value, syntax: bool, theme: serde_json::Value| {
        Server(json!({"ClientConfig": {"layout": layout, "syntax_colors": syntax, "theme": theme}}))
    };
    let layout = |relative: bool, tab: u8| json!({"line_numbers": true, "relative_line_numbers": relative, "statusline": true, "tab_width": tab});
    let viewport = |top: u32, offset: u16, total: u32, w: u16, h: u16| {
        json!({"top_line": top, "sub_line_row_offset": offset, "total_lines": total,
               "size": {"width": w, "height": h}})
    };
    vec![
        (
            "overlays_styles_and_theme",
            "x",
            (40, 12),
            vec![
                config(
                    layout(true, 4),
                    true,
                    json!({
                        "keyword": {"fg": {"Rgb": [200, 100, 0]}, "bold": true},
                        "gutter_active": {"bold": false, "underline": true},
                        "selection_primary": {"bg": {"Ansi256": 24}},
                        "comment": {"fg": "Default", "italic": false, "dim": true},
                    }),
                ),
                view_update(json!({
                    "revision": 10, "viewport": viewport(0, 0, 4, 40, 12), "mode": "Select",
                    "dirty": true, "read_only": true, "title": "src/main.rs",
                    "line_ops": lines(json!([
                        {"text": "fn main() {", "spans": [
                            {"start_byte": 0, "end_byte": 2, "kind": "Keyword"},
                            {"start_byte": 3, "end_byte": 7, "kind": "Function"},
                            {"start_byte": 10, "end_byte": 11, "kind": "Punctuation"}]},
                        {"text": "\tlet s = \"日本\"; // note", "spans": [
                            {"start_byte": 1, "end_byte": 4, "kind": "Keyword"},
                            {"start_byte": 9, "end_byte": 17, "kind": "String"},
                            {"start_byte": 19, "end_byte": 26, "kind": "Comment"}],
                         "marks": [
                            {"start_byte": 5, "end_byte": 6, "kind": {"diagnostic": "error"}},
                            {"start_byte": 9, "end_byte": 9, "kind": {"diagnostic": "warning"}}],
                         "gutter": "error"},
                        {"text": "    x.push(1);", "spans": [
                            {"start_byte": 4, "end_byte": 5, "kind": "Variable"},
                            {"start_byte": 6, "end_byte": 10, "kind": "Property"},
                            {"start_byte": 11, "end_byte": 12, "kind": "Number"},
                            {"start_byte": 0, "end_byte": 14, "kind": "Type"}],
                         "gutter": "hint"},
                        {"text": "}", "spans": [], "marks": [
                            {"start_byte": 1, "end_byte": 1, "kind": {"diagnostic": "info"}}]},
                    ])),
                    "selections": [
                        sel((1, 1), (2, 3), (2, 3), true),
                        sel((0, 3), (0, 4), (0, 3), false),
                        sel((3, 0), (3, 1), (3, 1), false),
                    ],
                    "indicators": [{"text": "idx 40%", "level": "busy"},
                                   {"text": "rust-analyzer", "level": "error"},
                                   {"text": "ok", "level": "normal"}],
                })),
                view_update(json!({
                    "revision": 11, "is_full": false, "viewport": viewport(0, 0, 4, 40, 12),
                    "dirty": true, "read_only": true,
                    "line_ops": [{"Splice": {"index": 1, "delete_count": 1, "insert": [
                        {"text": "\tlet s = \"日本語\";", "spans": []}]}}],
                    "selections": [sel((0, 3), (0, 4), (0, 3), true)],
                    "status_message": "Saved src/main.rs",
                    "popup": {"anchor": {"line": 0, "column_byte": 3}, "lines": [
                        "fn main()",
                        "A hover line far too long to fit in the box, so it is cut short …",
                        ""]},
                })),
                Server(json!({"Error": {"view_id": 1, "message": "cannot save: read only"}})),
                Server(json!({"Saved": {"document_id": 1}})),
                config(layout(false, 4), false, json!({})),
            ],
        ),
        (
            "picker_prompt_and_detach",
            "x",
            (30, 10),
            vec![
                view_update(json!({
                    "revision": 5, "viewport": viewport(0, 0, 2, 30, 10),
                    "line_ops": lines(json!([{"text": "alpha", "spans": []},
                                              {"text": "beta", "spans": []}])),
                    "selections": [sel((0, 0), (0, 1), (0, 0), true)],
                    "picker": {"title": "Files", "query": "rop 日本", "cursor_byte": 5,
                               "items": [
                                   {"label": "crates/rope/src/rope.rs", "detail": "12 KB"},
                                   {"label": "a/very/long/path/that/needs/truncating.rs",
                                    "detail": "a long detail"},
                                   {"label": "漢字.rs", "detail": ""}],
                               "offset": 0, "selected": 1, "total": 3, "loading": false},
                })),
                view_update(json!({
                    "revision": 6, "is_full": false, "viewport": viewport(0, 0, 2, 30, 10),
                    "selections": [sel((0, 0), (0, 1), (0, 0), true)],
                    "picker": {"title": "Symbols", "query": "", "cursor_byte": 0,
                               "items": [
                                   {"label": "search", "detail": "fn src/a.rs:40"},
                                   {"label": "select", "detail": "fn src/a.rs:41"},
                                   {"label": "send", "detail": "fn src/a.rs:42"},
                                   {"label": "serve", "detail": "fn src/a.rs:43"},
                                   {"label": "shutdown", "detail": "fn src/a.rs:44"}],
                               "offset": 40, "selected": 42, "total": 120, "loading": true},
                })),
                view_update(json!({
                    "revision": 7, "is_full": false, "viewport": viewport(0, 0, 2, 30, 10),
                    "selections": [sel((0, 0), (0, 1), (0, 0), true)],
                    "picker": {"title": "Grep", "query": "zzz", "cursor_byte": 3,
                               "items": [], "offset": 0, "selected": 0, "total": 0,
                               "loading": true},
                })),
                view_update(json!({
                    "revision": 8, "is_full": false, "viewport": viewport(0, 0, 2, 30, 10),
                    "selections": [sel((0, 0), (0, 1), (0, 0), true)],
                    "picker": {"title": "Grep", "query": "zzz", "cursor_byte": 3,
                               "items": [], "offset": 0, "selected": 0, "total": 0,
                               "loading": false},
                })),
                view_update(json!({
                    "revision": 9, "is_full": false, "viewport": viewport(0, 0, 2, 30, 10),
                    "selections": [sel((0, 0), (0, 1), (0, 0), true)],
                    "prompt": {"prefix": "/", "input": "be日本", "cursor_byte": 4},
                })),
                view_update(json!({
                    "revision": 10, "is_full": false, "viewport": viewport(0, 0, 2, 30, 10),
                    "mode": "Insert", "selections": [sel((1, 4), (1, 4), (1, 4), true)],
                    "prompt": {"prefix": ":", "input": "", "cursor_byte": 0},
                })),
                Server(json!({"ViewDetached": {"view_id": 1}})),
            ],
        ),
        (
            "wrapping_offset_and_tabs",
            "x",
            (12, 6),
            vec![
                config(layout(false, 3), true, json!({})),
                view_update(json!({
                    "revision": 3, "viewport": viewport(98, 1, 120, 12, 6),
                    "line_ops": lines(json!([
                        {"text": "a\tb\tc 日本語の文章 wrap", "spans": []},
                        {"text": "\t\t", "spans": []},
                        {"text": "emoji 👩\u{200d}💻 x", "spans": []}])),
                    "selections": [
                        sel((98, 2), (98, 3), (98, 2), true),
                        sel((99, 2), (99, 2), (99, 2), false),
                        sel((99, 1), (100, 2), (100, 2), false)],
                })),
                config(layout(true, 3), true, json!({})),
            ],
        ),
        (
            "resync_error_and_quit",
            "one\ntwo\nthree\n",
            (24, 6),
            vec![
                // A diff that skips a revision: the client asks for a full sync.
                view_update(json!({
                    "revision": 99, "is_full": false, "viewport": viewport(0, 0, 4, 24, 6),
                    "selections": [],
                })),
                Keys("j"),
                // Saving a scratch buffer fails; the error shows until the next diff.
                Keys("<C-s>"),
                Keys("j"),
                Keys("<C-q>"),
            ],
        ),
        (
            "server_prompts",
            "alpha beta\ngamma\n",
            (30, 6),
            vec![
                Keys(":"),
                Keys("wq"),
                Keys("<left>"),
                Keys("<esc>"),
                Keys("/gam"),
                Keys("<ret>"),
            ],
        ),
    ]
}
