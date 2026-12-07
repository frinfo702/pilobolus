use editor_core::LanguageId;
use editor_protocol::{
    ClientMessage, KeyCode, KeyEvent, MessageSender, SpanKind, TextPoint, ViewportSize,
};
use editor_server::{
    ConfigDialect, ConfigPaths, EditorConfig, SyntaxSectionConfig, ThemeSectionConfig,
    UiSectionConfig, UnixSocketServer, WorkspaceServer, connect_unix, eval_lua_config,
};
use editor_tui::{CellAttrs, Color, CursorShape, Theme, TuiClient, VirtualTerminal};
use pilobolus::{MultiPaneHarness, default_socket_path, detect_workspace_root};
use proptest::prelude::*;
use std::fs;
use tempfile::TempDir;

#[test]
fn test_e2e_multipane_same_file_concurrent_insert_and_cross_pane_yank() {
    let dir = TempDir::new().unwrap();
    let rs_path = dir.path().join("lib.rs");
    let other_path = dir.path().join("other.rs");
    fs::write(&rs_path, "fn one() {}\nfn two() {}\nfn three() {}\n").unwrap();
    fs::write(&other_path, "// target\n").unwrap();

    let mut h = MultiPaneHarness::new();
    let p1 = h
        .add_pane(Some(rs_path.to_string_lossy().into_owned()), 40, 8)
        .unwrap();
    let p2 = h
        .add_pane(Some(rs_path.to_string_lossy().into_owned()), 40, 8)
        .unwrap();
    let p3 = h
        .add_pane(Some(other_path.to_string_lossy().into_owned()), 40, 8)
        .unwrap();

    let doc_rs = h.pane_client_state(p1).document_id;
    assert_eq!(doc_rs, h.pane_client_state(p2).document_id);

    // Both panes enter Insert mode concurrently on different lines without interfering!
    h.press_keys(p1, "i// p1 ").unwrap();
    h.press_keys(p2, "jA // p2").unwrap();
    h.press_keys(p1, "<esc>").unwrap();
    h.press_keys(p2, "<esc>").unwrap();

    assert_eq!(
        h.buffer_text(doc_rs),
        "// p1 fn one() {}\nfn two() {} // p2\nfn three() {}\n"
    );
    assert!(h.pane_client_state(p1).dirty);
    assert!(h.pane_client_state(p2).dirty);
    assert_eq!(h.pane_client_state(p1).selections[0].cursor.line, 0);
    assert_eq!(h.pane_client_state(p2).selections[0].cursor.line, 1);

    // Undo in Pane 1 reverts Pane 2's whole Insert session atomically, then Pane 1's whole Insert session!
    h.press_keys(p1, "u").unwrap();
    assert_eq!(
        h.buffer_text(doc_rs),
        "// p1 fn one() {}\nfn two() {}\nfn three() {}\n"
    );
    h.press_keys(p1, "u").unwrap();
    assert_eq!(
        h.buffer_text(doc_rs),
        "fn one() {}\nfn two() {}\nfn three() {}\n"
    );

    // Pane 1 edits and saves via `:w` -> Pane 2 immediately updates and clears `[+]`
    h.press_keys(p1, "A // saved<esc>:w<ret>").unwrap();
    assert!(!h.pane_client_state(p1).dirty);
    assert!(!h.pane_client_state(p2).dirty);
    assert!(h.pane_screen(p2).plain_lines()[0].contains("// saved"));

    // Cross-pane yank in Pane 2 (`x` select line + `y`), paste into Pane 3 (`x` + `p`)!
    h.press_keys(p2, "ggxy").unwrap();
    h.press_keys(p3, "xp").unwrap();
    let doc_other = h.pane_client_state(p3).document_id;
    assert_eq!(
        h.buffer_text(doc_other),
        "// target\nfn one() {} // saved\n"
    );
    h.assert_all_full_redraw_equivalence().unwrap();
}

#[test]
fn test_e2e_unix_socket_highlights_arrive_from_the_syntax_worker() {
    let dir = TempDir::new().unwrap();
    let file_path = dir.path().join("worker.rs");
    fs::write(&file_path, "fn demo() {}\n").unwrap();
    let sock_path = dir.path().join("pb.sock");
    let handle = UnixSocketServer::bind(&sock_path, WorkspaceServer::new())
        .unwrap()
        .spawn();

    let mut c = TuiClient::new(connect_unix(&sock_path).unwrap());
    let mut vt = VirtualTerminal::new(36, 6);
    c.start_session(
        "c",
        Some(file_path.to_string_lossy().into_owned()),
        ViewportSize::new(36, 6),
    )
    .unwrap();
    let (keyword, comment) = (c.theme().keyword, c.theme().comment);
    let style_of = |vt: &VirtualTerminal, needle: &str| {
        let row0 = vt.grid().plain_lines()[0].clone();
        let col = u16::try_from(row0.find(needle)?).ok()?;
        Some(vt.grid().cell(0, col)?.style)
    };

    // Attaching never waits for a parse: the keyword color lands in a later update from the
    // worker thread. Each receive times out after 5 s, so a lost update fails instead of hanging.
    let mut renders = 0;
    while style_of(&vt, "fn") != Some(keyword) {
        c.recv_until_rendered(&mut vt).unwrap();
        renders += 1;
        assert!(renders < 50, "keyword highlight never arrived");
    }

    // Commenting the line out reparses it into a comment on the worker
    c.on_stdin(b"I// \x1b").unwrap();
    let mut renders = 0;
    while style_of(&vt, "// fn") != Some(comment) {
        c.recv_until_rendered(&mut vt).unwrap();
        renders += 1;
        assert!(renders < 50, "comment highlight never arrived");
    }

    c.endpoint_mut().send(&ClientMessage::Shutdown).unwrap();
    drop(c);
    handle.shutdown().unwrap();
}

#[test]
fn test_e2e_syntax_colors_on_virtual_terminal_and_disable_toggles() {
    let mut h = MultiPaneHarness::new();
    let doc_id = h.open_scratch_document("fn demo() -> &str { \"ok\" }\n// note\n");
    h.set_document_language(doc_id, Some(LanguageId::Rust));
    let p1 = h.add_pane(None, 44, 6).unwrap();
    let theme = Theme::default();

    // `fn` on row 0 col 2..4 (after 2-col gutter `"1 "`) has keyword color
    assert_eq!(h.pane_screen(p1).cell(0, 2).unwrap().style, theme.keyword);
    // `"ok"` string at row 0
    let row0 = h.pane_screen(p1).plain_lines()[0].clone();
    let str_col = row0.find("\"ok\"").unwrap() as u16;
    assert_eq!(
        h.pane_screen(p1).cell(0, str_col).unwrap().style,
        theme.string
    );
    // `// note` comment on row 1 has comment style (italic)
    assert_eq!(h.pane_screen(p1).cell(1, 2).unwrap().style, theme.comment);
    assert!(
        h.pane_screen(p1)
            .cell(1, 2)
            .unwrap()
            .style
            .attrs
            .contains(CellAttrs::ITALIC)
    );

    // External edit overrides syntax color on touched bytes
    h.external_write(doc_id, "pub fn demo() -> &str { \"ok\" }\n// note\n")
        .unwrap();
    assert_eq!(
        h.pane_screen(p1).cell(0, 2).unwrap().style,
        theme.external_edit
    );

    // Disabled syntax highlighting renders plain `theme.text` (while external_edit still shows)
    let cfg_no_syn = EditorConfig {
        syntax: SyntaxSectionConfig {
            enabled: false,
            highlight: false,
            selection: false,
        },
        ..EditorConfig::default()
    };
    let mut h_off = MultiPaneHarness::with_config(cfg_no_syn, None);
    let doc_off = h_off.open_scratch_document("fn demo() { let s = \"ok\"; }\n// note\n");
    h_off.set_document_language(doc_off, Some(LanguageId::Rust));
    let p_off = h_off.add_pane(None, 44, 6).unwrap();
    assert_eq!(
        h_off.pane_screen(p_off).cell(0, 2).unwrap().style,
        theme.text
    );
    assert_eq!(
        h_off.pane_screen(p_off).cell(1, 2).unwrap().style,
        theme.text
    );
    h_off.assert_all_full_redraw_equivalence().unwrap();
    let _ = SpanKind::Keyword;
}

#[test]
fn test_e2e_lua_config_live_reload_across_panes_and_error_recovery() {
    let dir = TempDir::new().unwrap();
    let init_lua = dir.path().join("init.lua");
    let cache_dir = dir.path().join("cache");
    let code_file = dir.path().join("main.rs");
    fs::write(
        &init_lua,
        r##"
        return {
            dialect = "helix",
            editor = { tab_width = 2 },
            ui = { line_numbers = true, relative_line_numbers = false, statusline = true },
            theme = { keyword = { fg = "red", bold = true } },
        }
        "##,
    )
    .unwrap();
    fs::write(&code_file, "fn a() {}\nfn b() {}\nfn c() {}\n").unwrap();

    let paths = ConfigPaths::from_explicit(init_lua.clone(), cache_dir);
    let (cfg, _) = editor_server::load_config_with_cache(&paths).unwrap();
    let mut h = MultiPaneHarness::with_config(cfg, Some(paths));

    let p_cfg = h
        .add_pane(Some(init_lua.to_string_lossy().into_owned()), 50, 10)
        .unwrap();
    let p_code = h
        .add_pane(Some(code_file.to_string_lossy().into_owned()), 50, 10)
        .unwrap();

    // Move p_code to line 2 (`fn b`), verify initial keyword style is red+bold
    h.press_keys(p_code, "j").unwrap();
    assert_eq!(
        h.pane_screen(p_code).cell(1, 2).unwrap().style.fg,
        Color::Ansi(1)
    );
    assert!(
        h.pane_screen(p_code)
            .cell(1, 2)
            .unwrap()
            .style
            .attrs
            .contains(CellAttrs::BOLD)
    );

    // Edit init.lua inside p_cfg to enable relative_line_numbers, vim dialect, and cyan keywords, then `:w`
    h.press_keys(
        p_cfg,
        "%creturn { dialect = 'vim', ui = { relative_line_numbers = true }, theme = { keyword = 'cyan' } }<esc>:w<ret>",
    )
    .unwrap();

    // Both panes live-updated!
    assert_eq!(
        h.server().view_dialect_kind(h.pane_view_id(p_code)),
        Some(editor_core::DialectKind::Vim)
    );
    assert!(h.pane_client_state(p_code).layout.relative_line_numbers);
    assert_eq!(
        h.pane_screen(p_code).cell(1, 2).unwrap().style.fg,
        Color::Ansi(6)
    );
    // Line 1 (relative distance 1 from cursor on line 2) displays `1 ` in gutter!
    assert_eq!(&h.pane_screen(p_code).plain_lines()[0][..2], "1 ");
    assert_eq!(&h.pane_screen(p_code).plain_lines()[1][..2], "2 ");
    h.assert_all_full_redraw_equivalence().unwrap();

    // Now break init.lua with an unknown key and save `:w`: old config stays active, p_cfg shows status error
    h.press_keys(p_cfg, "%dreturn { bogus = 1 }<esc>:w<ret>")
        .unwrap();
    assert!(h.pane_client_state(p_cfg).status_error.is_some());
    assert!(h.pane_client_state(p_code).layout.relative_line_numbers);
}

#[test]
fn test_e2e_prompts_command_search_and_non_hijack_in_pending_states() {
    let dir = TempDir::new().unwrap();
    let f1 = dir.path().join("first.rs");
    let f2 = dir.path().join("second.rs");
    fs::write(&f1, "let url = \"http://a:8080/x\";\nlet target = 1;\n").unwrap();
    fs::write(&f2, "fn second() {}\n").unwrap();

    let cfg = EditorConfig {
        dialect: ConfigDialect::Vim,
        ui: UiSectionConfig::default(),
        theme: ThemeSectionConfig::default(),
        ..EditorConfig::default()
    };
    let mut h = MultiPaneHarness::with_config(cfg, None);
    let p1 = h
        .add_pane(Some(f1.to_string_lossy().into_owned()), 48, 7)
        .unwrap();

    // `f:` and `f/` in Normal mode must NOT open prompts!
    h.press_keys(p1, "f:").unwrap();
    assert_eq!(h.pane_client_state(p1).prompt, None);
    assert_eq!(
        h.pane_client_state(p1).selections[0].cursor,
        TextPoint::new(0, 15)
    );
    h.press_keys(p1, "f/").unwrap();
    assert_eq!(h.pane_client_state(p1).prompt, None);
    assert_eq!(
        h.pane_client_state(p1).selections[0].cursor,
        TextPoint::new(0, 16)
    );

    // `/` opens search prompt with Bar cursor on bottom row; `<ret>` jumps to match, `n` repeats
    h.press_keys(p1, "/target").unwrap();
    assert!(h.pane_client_state(p1).prompt.is_some());
    assert_eq!(h.pane_vt(p1).cursor_shape(), CursorShape::Bar);
    assert!(h.pane_screen(p1).plain_lines()[6].starts_with("/target"));
    h.send_key(p1, KeyEvent::key(KeyCode::Enter)).unwrap();
    assert_eq!(h.pane_client_state(p1).prompt, None);
    assert_eq!(
        h.pane_client_state(p1).selections[0].cursor,
        TextPoint::new(1, 4)
    );

    // Dirty buffer blocks `:q`, `:e` opens `f2`, `:q!` or `:wq` detaches pane cleanly
    h.press_keys(p1, "iX<esc>:q<ret>").unwrap();
    assert!(!h.pane_closed(p1));
    assert!(
        h.pane_client_state(p1)
            .status_error
            .as_deref()
            .is_some_and(|e| e.contains("unsaved"))
    );

    // `:wq` saves `f1` and closes `p1`
    h.press_keys(p1, ":wq<ret>").unwrap();
    assert!(h.pane_closed(p1));
    assert!(fs::read_to_string(&f1).unwrap().contains("Xtarget"));

    // Open `f1` then `:e f2` switches buffer in same pane
    let p2 = h
        .add_pane(Some(f1.to_string_lossy().into_owned()), 48, 7)
        .unwrap();
    // A dirty buffer shown in no other pane blocks `:e`; `:e!` overrides
    h.press_keys(p2, "iY<esc>").unwrap();
    let cmd_open_f2 = format!(":e {}<ret>", f2.display());
    h.press_keys(p2, &cmd_open_f2).unwrap();
    assert!(!h.pane_screen(p2).plain_lines()[0].contains("fn second()"));
    assert!(
        h.pane_client_state(p2)
            .status_error
            .as_deref()
            .is_some_and(|e| e.contains("unsaved"))
    );
    let cmd_open_f2 = format!(":e! {}<ret>", f2.display());
    h.press_keys(p2, &cmd_open_f2).unwrap();
    // `:e!` discarded the edit: going back rereads `f1` from disk
    let cmd_open_f1 = format!(":e {}<ret>", f1.display());
    h.press_keys(p2, &cmd_open_f1).unwrap();
    assert!(h.pane_screen(p2).plain_lines()[1].contains("let Xtarget"));
    assert!(!h.pane_client_state(p2).dirty);
    h.press_keys(p2, &cmd_open_f2).unwrap();
    assert!(h.pane_screen(p2).plain_lines()[0].contains("fn second()"));
    h.press_keys(p2, ":q<ret>").unwrap();
    assert!(h.pane_closed(p2));
}

#[test]
fn test_workspace_root_detection_shares_socket_across_subdirectories() {
    let dir = TempDir::new().unwrap();
    let repo = dir.path().join("repo");
    let sub = repo.join("crates/app/src");
    fs::create_dir_all(repo.join(".git")).unwrap();
    fs::create_dir_all(&sub).unwrap();

    let root_from_repo = detect_workspace_root(&repo);
    let root_from_sub = detect_workspace_root(&sub);
    assert_eq!(root_from_repo, root_from_sub);
    assert_eq!(
        default_socket_path(&root_from_repo).unwrap(),
        default_socket_path(&root_from_sub).unwrap()
    );

    // Also verifies eval_lua_config import works
    assert_eq!(
        eval_lua_config("return {}").unwrap(),
        EditorConfig::default()
    );
}

#[derive(Clone, Debug)]
enum MultiStep {
    Keys(usize, String),
    Resize(usize, u16, u16),
    External(String),
    UndoExternal,
}

fn multi_step_strategy() -> impl Strategy<Value = MultiStep> {
    prop_oneof![
        (
            0usize..=1,
            prop_oneof![
                Just("h".to_owned()),
                Just("l".to_owned()),
                Just("j".to_owned()),
                Just("k".to_owned()),
                Just("w".to_owned()),
                Just("b".to_owned()),
                Just("dw".to_owned()),
                Just("iZ<esc>".to_owned()),
                Just("u".to_owned()),
                Just("<C-r>".to_owned()),
                Just("V".to_owned()),
                Just("<esc>".to_owned()),
            ]
        )
            .prop_map(|(p, k)| MultiStep::Keys(p, k)),
        (0usize..=1, 12u16..=44, 4u16..=12).prop_map(|(p, w, h)| MultiStep::Resize(p, w, h)),
        "[a-z]{1,6}".prop_map(MultiStep::External),
        Just(MultiStep::UndoExternal),
    ]
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(32))]
    #[test]
    fn prop_multipane_full_redraw_equivalence_under_concurrent_vim_syntax_edits(
        steps in prop::collection::vec(multi_step_strategy(), 1..30)
    ) {
        let cfg = EditorConfig {
            dialect: ConfigDialect::Vim,
            ..EditorConfig::default()
        };
        let mut h = MultiPaneHarness::with_config(cfg, None);
        let doc_id = h.open_scratch_document("fn one(a: i32) {\n    let x = a + 1;\n}\n// end\n");
        h.set_document_language(doc_id, Some(LanguageId::Rust));
        let _p0 = h.add_pane(None, 32, 8).unwrap();
        let _p1 = h.add_pane(None, 28, 7).unwrap();
        h.assert_all_full_redraw_equivalence().unwrap();

        for step in steps {
            match step {
                MultiStep::Keys(p, k) => h.press_keys(p, &k).unwrap(),
                MultiStep::Resize(p, w, ht) => h.resize(p, w, ht).unwrap(),
                MultiStep::External(s) => {
                    let next = format!("fn one(a: i32) {{\n    let {s} = a + 1;\n}}\n// end\n");
                    h.external_write(doc_id, &next).unwrap();
                }
                MultiStep::UndoExternal => h.undo_external(doc_id).unwrap(),
            }
            h.assert_all_full_redraw_equivalence().unwrap();
        }
    }
}
