//! Phase 4 end to end: the index behind queries and editor navigation, in both dialects,
//! driven through the deterministic harness (no PTY, no sleeps: queries run synchronously).

use editor_index::{Index, IndexOptions};
use editor_protocol::{
    IndicatorLevel, NameMatch, Query, QueryReply, QueryTarget, ResultSource, StatusIndicator,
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
