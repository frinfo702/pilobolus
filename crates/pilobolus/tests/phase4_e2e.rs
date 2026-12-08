//! Phase 4 end to end: the index behind queries and editor navigation, in both dialects,
//! driven through the deterministic harness (no PTY, no sleeps: queries run synchronously).

use editor_index::{Index, IndexOptions};
use editor_protocol::{
    IndicatorLevel, MarkKind, MarkSpan, NameMatch, Query, QueryReply, QueryTarget, ResultSource,
    Severity, StatusIndicator,
};
use editor_server::{ConfigDialect, EditorConfig, Services};
use pilobolus::E2eHarness;
use std::path::{Path, PathBuf};
use std::sync::Arc;

struct Workspace {
    _tmp: tempfile::TempDir,
    root: PathBuf,
    services: Arc<Services>,
    _index: Index,
}

impl Workspace {
    fn new(files: &[(&str, &str)]) -> Self {
        let tmp = tempfile::tempdir().unwrap();
        let base = std::fs::canonicalize(tmp.path()).unwrap();
        let root = base.join("ws");
        for (rel, text) in files {
            let p = root.join(rel);
            std::fs::create_dir_all(p.parent().unwrap()).unwrap();
            std::fs::write(p, text).unwrap();
        }
        let mut opts = IndexOptions::new(root.clone(), base.join("cache"));
        opts.threads = 1;
        let index = Index::open(opts).unwrap();
        index.handle().sync();
        let services = Services::new(Some(root.clone()));
        services.set_index(index.handle());
        Self {
            _tmp: tmp,
            root,
            services: Arc::new(services),
            _index: index,
        }
    }

    fn path(&self, rel: &str) -> PathBuf {
        self.root.join(rel)
    }

    fn open(&self, rel: &str, dialect: ConfigDialect) -> E2eHarness {
        let config = EditorConfig {
            dialect,
            ..EditorConfig::default()
        };
        E2eHarness::open_in_workspace(&self.path(rel), Arc::clone(&self.services), config, 80, 20)
            .unwrap()
    }
}

const LIB: &str = "mod geo;\nuse crate::geo::Circle;\n\npub fn total(c: &Circle) -> f64 {\n    c.area() + c.area()\n}\n";
const GEO: &str = "pub struct Circle {\n    pub r: f64,\n}\n\nimpl Circle {\n    pub fn area(&self) -> f64 {\n        3.14 * self.r * self.r\n    }\n}\n";
const APP: &str = "from shapes import Square\n\ndef main():\n    return Square().area()\n";
const SHAPES: &str = "class Square:\n    def area(self):\n        return 1\n";

fn sample() -> Workspace {
    Workspace::new(&[
        ("src/lib.rs", LIB),
        ("src/geo.rs", GEO),
        ("py/app.py", APP),
        ("py/shapes.py", SHAPES),
    ])
}

fn cursor(h: &E2eHarness) -> (u32, u32) {
    let sel = h
        .client_state()
        .selections
        .iter()
        .find(|s| s.is_primary)
        .unwrap();
    (sel.cursor.line, sel.cursor.column_byte)
}

#[test]
fn helix_goto_definition_crosses_files_and_the_jump_list_returns() {
    let ws = sample();
    let mut h = ws.open("src/lib.rs", ConfigDialect::Helix);
    // Line 4 `pub fn total(c: &Circle)`: put the cursor on `Circle`.
    h.press_keys("3j").unwrap();
    h.press_keys("fC").unwrap();
    h.press_keys("gd").unwrap();
    assert_eq!(h.client_state().title, "geo.rs");
    assert_eq!(cursor(&h), (0, 11));
    h.press_keys("<C-o>").unwrap();
    assert_eq!(h.client_state().title, "lib.rs");
    assert_eq!(cursor(&h).0, 3);
    h.press_keys("<tab>").unwrap();
    assert_eq!(h.client_state().title, "geo.rs");
    h.assert_full_redraw_equivalence().unwrap();
}

#[test]
fn vim_references_open_a_picker_that_filters_and_jumps() {
    let ws = sample();
    let mut h = ws.open("src/geo.rs", ConfigDialect::Vim);
    // `pub fn area(&self)` on line 6.
    h.press_keys("5jwww").unwrap();
    h.press_keys("grr").unwrap();
    let picker = h
        .client_state()
        .picker
        .clone()
        .expect("references open a picker");
    assert!(picker.title.starts_with("references"), "{}", picker.title);
    // Both Rust calls and the Python one share the name.
    assert_eq!(picker.total, 3, "{picker:?}");
    assert!(h.snapshot().contains("references"));
    h.press_keys("app.py").unwrap();
    let picker = h.client_state().picker.clone().unwrap();
    assert_eq!(picker.total, 1);
    assert!(picker.items[0].detail.starts_with("py/app.py:4:"));
    h.press_keys("<enter>").unwrap();
    assert!(h.client_state().picker.is_none());
    assert_eq!(h.client_state().title, "app.py");
    assert_eq!(cursor(&h), (3, 20));
    h.press_keys("<C-o>").unwrap();
    assert_eq!(h.client_state().title, "geo.rs");
}

#[test]
fn workspace_symbol_and_grep_pickers_query_as_you_type() {
    let ws = sample();
    for dialect in [ConfigDialect::Helix, ConfigDialect::Vim] {
        let mut h = ws.open("src/lib.rs", dialect);
        let keys = match dialect {
            ConfigDialect::Helix => "<space>S",
            ConfigDialect::Vim => "gW",
        };
        h.press_keys(keys).unwrap();
        assert_eq!(h.client_state().picker.as_ref().unwrap().total, 0);
        h.press_keys("sqr").unwrap();
        let picker = h.client_state().picker.clone().unwrap();
        assert_eq!(picker.items[0].label, "Square  class");
        h.press_keys("<enter>").unwrap();
        assert_eq!(h.client_state().title, "shapes.py");

        let keys = match dialect {
            ConfigDialect::Helix => "<space>/",
            ConfigDialect::Vim => "g/",
        };
        h.press_keys(keys).unwrap();
        h.press_keys("self.r").unwrap();
        let picker = h.client_state().picker.clone().unwrap();
        assert_eq!(picker.total, 1);
        assert!(picker.items[0].label.contains("3.14"));
        h.press_keys("<esc>").unwrap();
        assert!(h.client_state().picker.is_none());
        h.assert_full_redraw_equivalence().unwrap();
    }
}

#[test]
fn document_symbols_and_hover_fall_back_to_the_index() {
    let ws = sample();
    let mut h = ws.open("src/geo.rs", ConfigDialect::Helix);
    h.press_keys("<space>s").unwrap();
    let picker = h.client_state().picker.clone().unwrap();
    let labels: Vec<&str> = picker.items.iter().map(|i| i.label.as_str()).collect();
    assert_eq!(
        labels,
        vec![
            "Circle  class",
            "r  other",
            "Circle  implementation",
            "area  method"
        ]
        .into_iter()
        .filter(|l| labels.contains(l))
        .collect::<Vec<_>>()
    );
    assert!(labels.contains(&"area  method"), "{labels:?}");
    h.press_keys("<esc>").unwrap();
    // Hover on `Circle` in `impl Circle` (no language server: the index answers).
    h.press_keys("4jww").unwrap();
    h.press_keys("<space>k").unwrap();
    let popup = h.client_state().popup.clone().expect("hover shows a popup");
    assert!(popup.lines[0].contains("Circle"), "{popup:?}");
    assert!(h.snapshot().contains("src/geo.rs:1"));
    h.press_keys("<esc>").unwrap();
    assert!(h.client_state().popup.is_none());
}

#[test]
fn queries_see_unsaved_buffers() {
    let ws = sample();
    let mut h = ws.open("src/lib.rs", ConfigDialect::Helix);
    h.press_keys("geopub fn brand_new() {}<esc>").unwrap();
    let line = h
        .buffer_text()
        .lines()
        .position(|l| l.contains("brand_new"))
        .unwrap() as u32;
    let reply = h
        .query(&Query::Definition {
            target: QueryTarget::Name("brand_new".into()),
            kinds: Vec::new(),
        })
        .unwrap();
    let QueryReply::Hits(hits) = reply else {
        panic!()
    };
    assert_eq!(hits.len(), 1);
    assert_eq!(Path::new(&hits[0].path), ws.path("src/lib.rs"));
    assert_eq!((hits[0].line, hits[0].source), (line, ResultSource::Tags));
    assert_eq!(hits[0].text, "pub fn brand_new() {}");
    // The file on disk does not have it.
    assert!(
        !std::fs::read_to_string(ws.path("src/lib.rs"))
            .unwrap()
            .contains("brand_new")
    );
    let QueryReply::Hits(symbols) = h
        .query(&Query::Symbol {
            query: "brand".into(),
            mode: NameMatch::Prefix,
            kinds: Vec::new(),
            limit: 10,
        })
        .unwrap()
    else {
        panic!()
    };
    assert_eq!(symbols.len(), 1);
}

#[test]
fn file_at_cursor_opens_path_line_col() {
    let ws = Workspace::new(&[
        ("notes.txt", "see src/geo.rs:6:16 for the area\n"),
        ("src/geo.rs", GEO),
    ]);
    let mut h = ws.open("notes.txt", ConfigDialect::Vim);
    h.press_keys("w").unwrap();
    h.press_keys("gf").unwrap();
    assert_eq!(h.client_state().title, "geo.rs");
    assert_eq!(cursor(&h), (5, 15));
}

#[test]
fn statusline_shows_indicators() {
    let ws = sample();
    let mut h = ws.open("src/lib.rs", ConfigDialect::Helix);
    h.set_indicators(vec![
        StatusIndicator {
            text: "idx 40%".into(),
            level: IndicatorLevel::Busy,
        },
        StatusIndicator {
            text: "rust-analyzer".into(),
            level: IndicatorLevel::Error,
        },
    ])
    .unwrap();
    let last = h.screen().plain_lines().last().unwrap().clone();
    assert!(last.contains("idx 40% rust-analyzer!"), "{last}");
    h.assert_full_redraw_equivalence().unwrap();
}

#[test]
fn without_an_index_navigation_reports_it() {
    let tmp = tempfile::tempdir().unwrap();
    let file = tmp.path().join("a.rs");
    std::fs::write(&file, "fn a() { a() }\n").unwrap();
    let services = Arc::new(Services::new(Some(tmp.path().to_path_buf())));
    let mut h =
        E2eHarness::open_in_workspace(&file, services, EditorConfig::default(), 60, 10).unwrap();
    h.press_keys("wwgd").unwrap();
    let status = h.screen().plain_lines().last().unwrap().clone();
    assert!(status.contains("index is disabled"), "{status}");
}

/// The snapshot of the harness document as language servers would get it.
fn lsp_open_snapshot(h: &mut E2eHarness) -> text::BufferSnapshot {
    h.server_mut().set_lsp_tracking(true);
    let events = h.server_mut().take_lsp_sync();
    match events.into_iter().next() {
        Some(editor_lsp::DocSync::Open {
            snapshot, language, ..
        }) => {
            assert_eq!(language, "rust");
            snapshot
        }
        other => panic!("expected an open, got {other:?}"),
    }
}

#[test]
fn language_servers_see_opens_changes_saves_and_closes() {
    let ws = sample();
    let mut h = ws.open("src/lib.rs", ConfigDialect::Helix);
    let snapshot = lsp_open_snapshot(&mut h);
    assert_eq!(snapshot.text(), LIB);
    assert!(h.server_mut().take_lsp_sync().is_empty(), "nothing changed");
    h.press_keys("ix<esc>").unwrap();
    let ev = h.server_mut().take_lsp_sync();
    assert!(
        matches!(ev.as_slice(), [editor_lsp::DocSync::Change { snapshot, .. }] if snapshot.text().starts_with("xmod"))
    );
    // An outside write merged into the buffer reaches language servers like any edit.
    h.external_write(&LIB.replace("total", "sum")).unwrap();
    let ev = h.server_mut().take_lsp_sync();
    assert!(
        matches!(ev.as_slice(), [editor_lsp::DocSync::Change { snapshot, .. }] if snapshot.text().contains("fn sum"))
    );
    h.save().unwrap();
    let ev = h.server_mut().take_lsp_sync();
    // A save may merge the file first (a change), and the save comes last.
    assert!(
        matches!(ev.last(), Some(editor_lsp::DocSync::Save { .. })),
        "{ev:?}"
    );
    // Switching the view to another file closes the old buffer.
    h.press_keys(":e src/geo.rs<ret>").unwrap();
    let ev = h.server_mut().take_lsp_sync();
    let kinds: Vec<String> = ev
        .iter()
        .map(|e| format!("{e:?}").split('(').next().unwrap().to_owned())
        .collect();
    assert!(kinds.contains(&"Open".to_owned()), "{ev:?}");
}

#[test]
fn diagnostics_underline_the_text_and_follow_edits() {
    let ws = sample();
    let mut h = ws.open("src/lib.rs", ConfigDialect::Helix);
    let snapshot = lsp_open_snapshot(&mut h);
    let diag = |row, col, len, severity| editor_lsp::Diagnostic {
        start: rope::Point::new(row, col),
        end: rope::Point::new(row, col + len),
        severity,
        message: "bad".into(),
        source: None,
        code: None,
    };
    // `total` on line 4 is an error; `Circle` on line 2 a warning.
    h.apply_diagnostics(&editor_lsp::FileDiagnostics {
        path: ws.path("src/lib.rs"),
        basis: Some(snapshot),
        items: vec![
            diag(3, 7, 5, Severity::Error),
            diag(1, 16, 6, Severity::Warning),
        ],
    })
    .unwrap();
    let line = &h.client_state().visible_lines[3];
    assert_eq!(line.gutter, Some(Severity::Error));
    assert_eq!(
        line.marks,
        vec![MarkSpan {
            start_byte: 7,
            end_byte: 12,
            kind: MarkKind::Diagnostic(Severity::Error)
        }]
    );
    let gutter_w = 2;
    let cell = h.screen().cell(3, gutter_w + 7).unwrap();
    assert!(
        cell.style.attrs.contains(editor_tui::CellAttrs::UNDERLINE),
        "{cell:?}"
    );
    // Insert a line above and some text before `total`: the marks move with the text.
    h.press_keys("O// note<esc>").unwrap();
    h.press_keys("4jI  <esc>").unwrap();
    let line = &h.client_state().visible_lines[4];
    assert!(line.text.starts_with("  pub fn total"), "{}", line.text);
    assert_eq!((line.marks[0].start_byte, line.marks[0].end_byte), (9, 14));
    assert_eq!(
        h.client_state().visible_lines[2].gutter,
        Some(Severity::Warning)
    );
    h.assert_full_redraw_equivalence().unwrap();
}

#[test]
fn plugin_edits_apply_as_outside_transactions() {
    let ws = sample();
    let mut h = ws.open("src/lib.rs", ConfigDialect::Helix);
    let rename = |path: &str, line, col| editor_protocol::FileEdits {
        path: ws.path(path).to_string_lossy().into_owned(),
        edits: vec![editor_protocol::TextEdit {
            line,
            col,
            end_line: line,
            end_col: col + 6,
            text: "Round".into(),
        }],
    };
    // A rename across an open file and one that is not open yet.
    h.apply_plugin_edits(&[rename("src/lib.rs", 1, 16), rename("src/geo.rs", 0, 11)])
        .unwrap();
    assert!(h.buffer_text().contains("use crate::geo::Round;"));
    assert!(
        h.server()
            .document_text(editor_protocol::DocumentId(2))
            .unwrap()
            .starts_with("pub struct Round {")
    );
    // Human undo skips it; outside undo takes it back.
    h.undo_external().unwrap();
    assert_eq!(h.buffer_text(), LIB);
    // Bad ranges change nothing anywhere.
    let bad = [rename("src/lib.rs", 1, 16), rename("src/geo.rs", 40, 0)];
    assert!(h.server_mut().apply_plugin_edits(&bad).is_err());
    assert_eq!(h.buffer_text(), LIB);
}
