//! Wire fixtures for the Zig port (see `zig/README.md`).
//!
//! Writes one JSON line per sample message to `zig/testdata/protocol/`, exactly as
//! `serde_json` puts it on the wire. The Zig protocol module decodes every line, encodes it
//! again, and must get the same bytes back. This test fails when the checked-in files drift
//! from what the Rust types produce; run it with `UPDATE_FIXTURES=1` to rewrite them.

use editor_protocol::{
    CaptureEvent, CaptureRecord, CaptureStatusReport, ClientConfigSpec, ClientMessage, DepRecord,
    DepsDirection, DiagnosticItem, DocumentId, EditorMessage, Event, FileEdits, IndexStatusReport,
    IndicatorLevel, InputEvent, KeyCode, KeyEvent, LayoutOptions, LinePatchOp, LspStatusReport,
    MarkKind, MarkSpan, MessageLevel, Mode, Modifiers, NameMatch, PROTOCOL_VERSION, PickerItem,
    PickerView, PopupView, PromptView, Query, QueryHit, QueryReply, QueryTarget, ResultSource,
    SemanticSpan, ServerMessage, Severity, SpanKind, StatusIndicator, StatusReport, TextEdit,
    TextPoint, ThemeWireSpec, Topic, ViewDiff, ViewId, ViewSelection, ViewportSize, ViewportState,
    VisibleLine, WireCellStyle, WireColor, parse_key_binding, parse_key_notation,
};
use serde::{Serialize, de::DeserializeOwned};
use std::collections::BTreeSet;
use std::fmt::Debug;

mod common;

/// Strings that exercise JSON escaping: quotes, backslashes, every kind of control character
/// serde escapes, and multi-byte UTF-8 that it leaves alone.
const TRICKY: &str = "q\"b\\s/ \n\r\t\u{8}\u{c}\u{0}\u{1b}[1m\u{7f} é 漢字 🦀 👩‍💻";

fn client_variant(msg: &ClientMessage) -> &'static str {
    // No wildcard arm: a new variant does not compile until it is named here, and the
    // coverage check below then fails until it also has a sample.
    match msg {
        ClientMessage::Hello { .. } => "Hello",
        ClientMessage::AttachView { .. } => "AttachView",
        ClientMessage::Input { .. } => "Input",
        ClientMessage::Resize { .. } => "Resize",
        ClientMessage::RequestFullSync { .. } => "RequestFullSync",
        ClientMessage::Save { .. } => "Save",
        ClientMessage::DetachView { .. } => "DetachView",
        ClientMessage::Shutdown => "Shutdown",
        ClientMessage::Query { .. } => "Query",
        ClientMessage::Subscribe { .. } => "Subscribe",
        ClientMessage::PostMessage { .. } => "PostMessage",
        ClientMessage::Capture(_) => "Capture",
        ClientMessage::LspRequest { .. } => "LspRequest",
        ClientMessage::ApplyEdits { .. } => "ApplyEdits",
    }
}

const CLIENT_VARIANTS: &[&str] = &[
    "Hello",
    "AttachView",
    "Input",
    "Resize",
    "RequestFullSync",
    "Save",
    "DetachView",
    "Shutdown",
    "Query",
    "Subscribe",
    "PostMessage",
    "Capture",
    "LspRequest",
    "ApplyEdits",
];

fn server_variant(msg: &ServerMessage) -> &'static str {
    match msg {
        ServerMessage::Welcome { .. } => "Welcome",
        ServerMessage::ClientConfig(_) => "ClientConfig",
        ServerMessage::ViewAttached { .. } => "ViewAttached",
        ServerMessage::ViewDetached { .. } => "ViewDetached",
        ServerMessage::ViewUpdate(_) => "ViewUpdate",
        ServerMessage::Saved { .. } => "Saved",
        ServerMessage::Error { .. } => "Error",
        ServerMessage::ShutdownAck => "ShutdownAck",
        ServerMessage::QueryResult { .. } => "QueryResult",
        ServerMessage::QueryError { .. } => "QueryError",
        ServerMessage::Event(_) => "Event",
        ServerMessage::LspResponse { .. } => "LspResponse",
        ServerMessage::EditsApplied { .. } => "EditsApplied",
    }
}

const SERVER_VARIANTS: &[&str] = &[
    "Welcome",
    "ClientConfig",
    "ViewAttached",
    "ViewDetached",
    "ViewUpdate",
    "Saved",
    "Error",
    "ShutdownAck",
    "QueryResult",
    "QueryError",
    "Event",
    "LspResponse",
    "EditsApplied",
];

const ALL_KEY_CODES: &[KeyCode] = &[
    KeyCode::Char('a'),
    KeyCode::Char('"'),
    KeyCode::Char('\\'),
    KeyCode::Char('漢'),
    KeyCode::Char('🦀'),
    KeyCode::Enter,
    KeyCode::Escape,
    KeyCode::Backspace,
    KeyCode::Delete,
    KeyCode::Tab,
    KeyCode::Up,
    KeyCode::Down,
    KeyCode::Left,
    KeyCode::Right,
    KeyCode::Home,
    KeyCode::End,
    KeyCode::PageUp,
    KeyCode::PageDown,
];

const ALL_SPAN_KINDS: &[SpanKind] = &[
    SpanKind::Keyword,
    SpanKind::Function,
    SpanKind::Type,
    SpanKind::String,
    SpanKind::Number,
    SpanKind::Comment,
    SpanKind::Constant,
    SpanKind::Operator,
    SpanKind::Variable,
    SpanKind::Property,
    SpanKind::Attribute,
    SpanKind::Punctuation,
];

const ALL_SEVERITIES: &[Severity] = &[
    Severity::Error,
    Severity::Warning,
    Severity::Info,
    Severity::Hint,
];

const ALL_LEVELS: &[MessageLevel] = &[
    MessageLevel::Error,
    MessageLevel::Warning,
    MessageLevel::Info,
    MessageLevel::Log,
];

fn view(id: u64) -> ViewId {
    ViewId(id)
}

fn size(width: u16, height: u16) -> ViewportSize {
    ViewportSize::new(width, height)
}

fn position_target() -> QueryTarget {
    QueryTarget::Position {
        path: "src/main.rs".to_owned(),
        line: 12,
        col: 4,
    }
}

fn queries() -> Vec<Query> {
    vec![
        Query::Symbol {
            query: "parse".to_owned(),
            mode: NameMatch::Fuzzy,
            kinds: Vec::new(),
            limit: 50,
        },
        Query::Symbol {
            query: TRICKY.to_owned(),
            mode: NameMatch::Exact,
            kinds: vec!["function".to_owned(), "method".to_owned()],
            limit: 1,
        },
        Query::Symbol {
            query: "Pa".to_owned(),
            mode: NameMatch::Prefix,
            kinds: Vec::new(),
            limit: u32::MAX,
        },
        Query::Definition {
            target: QueryTarget::Name("Rope".to_owned()),
            kinds: vec!["struct".to_owned()],
        },
        Query::Definition {
            target: position_target(),
            kinds: Vec::new(),
        },
        Query::References {
            target: position_target(),
            limit: 100,
        },
        Query::TypeDefinition {
            target: position_target(),
        },
        Query::Implementation {
            target: QueryTarget::Name("Item".to_owned()),
        },
        Query::DocumentSymbols {
            path: "crates/rope/src/rope.rs".to_owned(),
        },
        Query::Grep {
            pattern: "fn \\w+\\(".to_owned(),
            regex: true,
            case_insensitive: true,
            limit: 10,
        },
        Query::Grep {
            pattern: "TODO".to_owned(),
            regex: false,
            case_insensitive: false,
            limit: 0,
        },
        Query::Deps {
            path: "src/lib.rs".to_owned(),
            direction: DepsDirection::Imports,
        },
        Query::Deps {
            path: "src/lib.rs".to_owned(),
            direction: DepsDirection::Importers,
        },
        Query::Status,
        Query::Messages {
            after_seq: None,
            min_level: None,
            limit: 20,
        },
        Query::Messages {
            after_seq: Some(u64::MAX),
            min_level: Some(MessageLevel::Warning),
            limit: 1,
        },
    ]
}

fn client_messages() -> Vec<ClientMessage> {
    let mut out = vec![
        ClientMessage::Hello {
            protocol_version: PROTOCOL_VERSION,
            client_name: "pb-tui".to_owned(),
        },
        ClientMessage::Hello {
            protocol_version: 0,
            client_name: TRICKY.to_owned(),
        },
        ClientMessage::AttachView {
            document: None,
            size: size(80, 24),
        },
        ClientMessage::AttachView {
            document: Some("/tmp/a file/漢字.rs".to_owned()),
            size: size(u16::MAX, 1),
        },
    ];
    let modifier_sets = [
        Modifiers::NONE,
        Modifiers::SHIFT,
        Modifiers::CTRL,
        Modifiers::ALT,
        Modifiers::SUPER,
        Modifiers::CTRL | Modifiers::ALT | Modifiers::SHIFT | Modifiers::SUPER,
    ];
    for (i, code) in ALL_KEY_CODES.iter().enumerate() {
        out.push(ClientMessage::Input {
            view_id: view(1),
            seq: i as u64,
            event: InputEvent::Key(KeyEvent::new(*code, modifier_sets[i % modifier_sets.len()])),
        });
    }
    out.extend([
        ClientMessage::Input {
            view_id: view(1),
            seq: u64::MAX,
            event: InputEvent::Paste(TRICKY.to_owned()),
        },
        ClientMessage::Input {
            view_id: view(1),
            seq: 7,
            event: InputEvent::Paste(String::new()),
        },
        ClientMessage::Resize {
            view_id: view(u64::MAX),
            size: size(0, 0),
        },
        ClientMessage::RequestFullSync { view_id: view(2) },
        ClientMessage::Save { view_id: view(3) },
        ClientMessage::DetachView { view_id: view(4) },
        ClientMessage::Shutdown,
    ]);
    for (id, query) in queries().into_iter().enumerate() {
        out.push(ClientMessage::Query {
            id: id as u64,
            query,
        });
    }
    out.extend([
        ClientMessage::Subscribe { topics: Vec::new() },
        ClientMessage::Subscribe {
            topics: vec![Topic::Messages, Topic::Diagnostics, Topic::Capture],
        },
    ]);
    for level in ALL_LEVELS {
        out.push(ClientMessage::PostMessage {
            level: *level,
            source: "plugin:todo".to_owned(),
            text: TRICKY.to_owned(),
        });
    }
    out.extend([
        ClientMessage::Capture(CaptureEvent::Start {
            id: (42 << 32) | 1,
            command: "cargo test".to_owned(),
            cwd: None,
        }),
        ClientMessage::Capture(CaptureEvent::Start {
            id: 2,
            command: TRICKY.to_owned(),
            cwd: Some("/home/u/proj".to_owned()),
        }),
        ClientMessage::Capture(CaptureEvent::Output {
            id: 2,
            text: TRICKY.to_owned(),
        }),
        ClientMessage::Capture(CaptureEvent::End {
            id: 2,
            exit_code: Some(-1),
        }),
        ClientMessage::Capture(CaptureEvent::End {
            id: 3,
            exit_code: None,
        }),
        ClientMessage::LspRequest {
            id: 9,
            path: "src/main.rs".to_owned(),
            method: "textDocument/hover".to_owned(),
            params: serde_json::json!({
                "position": { "line": 3, "character": 7 },
                "textDocument": { "uri": "file:///src/main.rs" },
                "z": [null, true, false, 1.5, -2, 18446744073709551615u64, "é"],
            }),
        },
        ClientMessage::LspRequest {
            id: 10,
            path: String::new(),
            method: "workspace/symbol".to_owned(),
            params: serde_json::Value::Null,
        },
        ClientMessage::ApplyEdits {
            id: 11,
            edits: Vec::new(),
        },
        ClientMessage::ApplyEdits {
            id: 12,
            edits: vec![FileEdits {
                path: "src/lib.rs".to_owned(),
                edits: vec![
                    TextEdit {
                        line: 0,
                        col: 0,
                        end_line: 0,
                        end_col: 0,
                        text: TRICKY.to_owned(),
                    },
                    TextEdit {
                        line: 4,
                        col: 2,
                        end_line: 6,
                        end_col: 0,
                        text: String::new(),
                    },
                ],
            }],
        },
    ]);
    out
}

fn full_style() -> WireCellStyle {
    WireCellStyle {
        fg: Some(WireColor::Rgb(255, 0, 128)),
        bg: Some(WireColor::Ansi256(236)),
        bold: Some(true),
        dim: Some(false),
        italic: Some(true),
        underline: Some(false),
        reverse: Some(true),
    }
}

fn full_theme() -> ThemeWireSpec {
    let s = |fg| {
        Some(WireCellStyle {
            fg: Some(fg),
            ..WireCellStyle::default()
        })
    };
    ThemeWireSpec {
        text: Some(full_style()),
        gutter: s(WireColor::Default),
        gutter_active: s(WireColor::Ansi(3)),
        eof_tilde: s(WireColor::Ansi256(0)),
        selection_primary: s(WireColor::Rgb(0, 0, 0)),
        selection_secondary: Some(WireCellStyle::default()),
        cursor_secondary: s(WireColor::Ansi(15)),
        statusline: s(WireColor::Ansi(1)),
        statusline_normal: s(WireColor::Ansi(2)),
        statusline_select: s(WireColor::Ansi(4)),
        statusline_insert: s(WireColor::Ansi(5)),
        statusline_error: s(WireColor::Ansi(9)),
        keyword: s(WireColor::Ansi256(1)),
        function: s(WireColor::Ansi256(2)),
        type_name: s(WireColor::Ansi256(3)),
        string: s(WireColor::Ansi256(4)),
        number: s(WireColor::Ansi256(5)),
        comment: s(WireColor::Ansi256(6)),
        constant: s(WireColor::Ansi256(7)),
        operator: s(WireColor::Ansi256(8)),
        variable: s(WireColor::Ansi256(9)),
        property: s(WireColor::Ansi256(10)),
        attribute: s(WireColor::Ansi256(11)),
        punctuation: s(WireColor::Ansi256(255)),
    }
}

fn point(line: u32, column_byte: u32) -> TextPoint {
    TextPoint::new(line, column_byte)
}

fn minimal_diff() -> ViewDiff {
    ViewDiff {
        view_id: view(1),
        document_id: DocumentId(1),
        revision: 0,
        ack_seq: 0,
        is_full: false,
        viewport: ViewportState {
            top_line: 0,
            sub_line_row_offset: 0,
            total_lines: 1,
            size: size(80, 24),
        },
        mode: Mode::Normal,
        dirty: false,
        title: None,
        line_ops: Vec::new(),
        selections: Vec::new(),
        prompt: None,
        status_message: None,
        picker: None,
        popup: None,
        indicators: Vec::new(),
        read_only: false,
    }
}

fn full_diff() -> ViewDiff {
    let spans = ALL_SPAN_KINDS
        .iter()
        .enumerate()
        .map(|(i, kind)| SemanticSpan {
            start_byte: i as u32,
            end_byte: i as u32 + 1,
            kind: *kind,
        })
        .collect();
    let marks = ALL_SEVERITIES
        .iter()
        .enumerate()
        .map(|(i, sev)| MarkSpan {
            start_byte: i as u32,
            end_byte: u32::MAX,
            kind: MarkKind::Diagnostic(*sev),
        })
        .collect();
    let mut lines = vec![
        VisibleLine::plain(""),
        VisibleLine::plain(TRICKY),
        VisibleLine {
            text: "fn main() { let s = \"x\"; } // 12".to_owned(),
            spans,
            marks,
            gutter: Some(Severity::Error),
        },
    ];
    lines.extend(ALL_SEVERITIES.iter().map(|sev| VisibleLine {
        text: "x".to_owned(),
        spans: Vec::new(),
        marks: Vec::new(),
        gutter: Some(*sev),
    }));
    ViewDiff {
        view_id: view(u64::MAX),
        document_id: DocumentId(u64::MAX),
        revision: u64::MAX,
        ack_seq: 99,
        is_full: true,
        viewport: ViewportState {
            top_line: 10,
            sub_line_row_offset: 2,
            total_lines: u32::MAX,
            size: size(120, 40),
        },
        mode: Mode::Insert,
        dirty: true,
        title: Some(TRICKY.to_owned()),
        line_ops: vec![
            LinePatchOp::Splice {
                index: 0,
                delete_count: 0,
                insert: lines,
            },
            LinePatchOp::Splice {
                index: 3,
                delete_count: 5,
                insert: Vec::new(),
            },
        ],
        selections: vec![
            ViewSelection {
                start: point(0, 0),
                end: point(0, 4),
                cursor: point(0, 3),
                is_primary: true,
            },
            ViewSelection {
                start: point(2, 1),
                end: point(1, 0),
                cursor: point(1, 0),
                is_primary: false,
            },
        ],
        prompt: Some(PromptView {
            prefix: ':',
            input: TRICKY.to_owned(),
            cursor_byte: 3,
        }),
        status_message: Some("written".to_owned()),
        picker: Some(PickerView {
            title: "Files".to_owned(),
            query: "rop".to_owned(),
            cursor_byte: 3,
            items: vec![
                PickerItem {
                    label: "crates/rope/src/rope.rs".to_owned(),
                    detail: String::new(),
                },
                PickerItem {
                    label: TRICKY.to_owned(),
                    detail: "detail".to_owned(),
                },
            ],
            offset: 0,
            selected: 1,
            total: 2,
            loading: true,
        }),
        popup: Some(PopupView {
            anchor: point(5, 8),
            lines: vec!["fn parse(s: &str)".to_owned(), String::new()],
        }),
        indicators: vec![
            StatusIndicator {
                text: "rust-analyzer".to_owned(),
                level: IndicatorLevel::Busy,
            },
            StatusIndicator {
                text: "index".to_owned(),
                level: IndicatorLevel::Normal,
            },
            StatusIndicator {
                text: TRICKY.to_owned(),
                level: IndicatorLevel::Error,
            },
        ],
        read_only: true,
    }
}

fn hit(source: ResultSource, named: bool) -> QueryHit {
    QueryHit {
        path: "crates/rope/src/rope.rs".to_owned(),
        line: 10,
        col: 4,
        end_line: 10,
        end_col: 8,
        text: TRICKY.to_owned(),
        name: named.then(|| "Rope".to_owned()),
        symbol_kind: named.then(|| "struct".to_owned()),
        source,
        stale: !named,
        generation: 3,
    }
}

fn editor_message(level: MessageLevel, show: bool) -> EditorMessage {
    EditorMessage {
        seq: 5,
        level,
        source: "lsp:rust".to_owned(),
        text: TRICKY.to_owned(),
        timestamp_ms: 1_765_000_000_000,
        show,
    }
}

fn server_messages() -> Vec<ServerMessage> {
    let mut out = vec![
        ServerMessage::Welcome {
            protocol_version: PROTOCOL_VERSION,
        },
        ServerMessage::ClientConfig(Box::default()),
        ServerMessage::ClientConfig(Box::new(ClientConfigSpec {
            layout: LayoutOptions {
                line_numbers: false,
                relative_line_numbers: true,
                statusline: false,
                tab_width: 16,
            },
            syntax_colors: false,
            theme: full_theme(),
        })),
        ServerMessage::ViewAttached {
            view_id: view(1),
            document_id: DocumentId(7),
        },
        ServerMessage::ViewDetached { view_id: view(1) },
        ServerMessage::ViewUpdate(Box::new(minimal_diff())),
        ServerMessage::ViewUpdate(Box::new(full_diff())),
    ];
    for mode in [Mode::Normal, Mode::Select, Mode::Insert] {
        out.push(ServerMessage::ViewUpdate(Box::new(ViewDiff {
            mode,
            ..minimal_diff()
        })));
    }
    out.extend([
        ServerMessage::Saved {
            document_id: DocumentId(0),
        },
        ServerMessage::Error {
            view_id: None,
            message: TRICKY.to_owned(),
        },
        ServerMessage::Error {
            view_id: Some(view(2)),
            message: "no such file".to_owned(),
        },
        ServerMessage::ShutdownAck,
        ServerMessage::QueryResult {
            id: 1,
            reply: QueryReply::Hits(Vec::new()),
        },
        ServerMessage::QueryResult {
            id: 2,
            reply: QueryReply::Hits(vec![
                hit(ResultSource::Lsp, true),
                hit(ResultSource::Edge, false),
                hit(ResultSource::Tags, true),
                hit(ResultSource::Trigram, false),
            ]),
        },
        ServerMessage::QueryResult {
            id: 3,
            reply: QueryReply::Deps(vec![DepRecord {
                path: "src/lib.rs".to_owned(),
                line: 1,
                module: "std::fmt".to_owned(),
                targets: vec!["a.rs".to_owned(), TRICKY.to_owned()],
                generation: 0,
            }]),
        },
        ServerMessage::QueryResult {
            id: 4,
            reply: QueryReply::Status(Box::default()),
        },
        ServerMessage::QueryResult {
            id: 5,
            reply: QueryReply::Status(Box::new(StatusReport {
                root: Some("/home/u/proj".to_owned()),
                index: Some(IndexStatusReport {
                    state: "ready".to_owned(),
                    done: 10,
                    total: 10,
                    files: 10,
                    definitions: 200,
                    edges: 50,
                    generation: 2,
                    disk_bytes: u64::MAX,
                    last_error: Some(TRICKY.to_owned()),
                }),
                lsp: vec![
                    LspStatusReport {
                        language: "rust".to_owned(),
                        command: "rust-analyzer".to_owned(),
                        state: "running".to_owned(),
                        restarts: 0,
                        pending_requests: 2,
                        last_error: None,
                    },
                    LspStatusReport::default(),
                ],
                capture: Some(CaptureStatusReport {
                    records: 3,
                    bytes: 4096,
                }),
            })),
        },
        ServerMessage::QueryResult {
            id: 6,
            reply: QueryReply::Messages(
                ALL_LEVELS
                    .iter()
                    .enumerate()
                    .map(|(i, level)| editor_message(*level, i % 2 == 0))
                    .collect(),
            ),
        },
        ServerMessage::QueryError {
            id: 7,
            message: TRICKY.to_owned(),
        },
        ServerMessage::Event(Box::new(Event::Message(editor_message(
            MessageLevel::Info,
            true,
        )))),
        ServerMessage::Event(Box::new(Event::Diagnostics {
            path: "src/main.rs".to_owned(),
            items: Vec::new(),
        })),
        ServerMessage::Event(Box::new(Event::Diagnostics {
            path: "src/main.rs".to_owned(),
            items: ALL_SEVERITIES
                .iter()
                .enumerate()
                .map(|(i, sev)| DiagnosticItem {
                    line: i as u32,
                    col: 0,
                    end_line: i as u32,
                    end_col: 3,
                    severity: *sev,
                    message: TRICKY.to_owned(),
                    code: (i % 2 == 0).then(|| format!("E{i:04}")),
                    source: "rustc".to_owned(),
                })
                .collect(),
        })),
        ServerMessage::Event(Box::new(Event::Capture(CaptureRecord::default()))),
        ServerMessage::Event(Box::new(Event::Capture(CaptureRecord {
            id: u64::MAX,
            command: "make".to_owned(),
            output: TRICKY.to_owned(),
            exit_code: Some(i32::MIN),
            cwd: Some("/".to_owned()),
            started_ms: 1,
            finished_ms: 2,
        }))),
        ServerMessage::LspResponse {
            id: 8,
            result: None,
            error: None,
        },
        ServerMessage::LspResponse {
            id: 9,
            result: Some(
                serde_json::json!({ "contents": { "kind": "markdown", "value": TRICKY } }),
            ),
            error: None,
        },
        ServerMessage::LspResponse {
            id: 10,
            result: None,
            error: Some("request timed out".to_owned()),
        },
        ServerMessage::EditsApplied {
            id: 11,
            error: None,
        },
        ServerMessage::EditsApplied {
            id: 12,
            error: Some(TRICKY.to_owned()),
        },
    ]);
    out
}

/// Serializes `samples` one per line, checking each line decodes back to the same value.
fn render<T: Serialize + DeserializeOwned + PartialEq + Debug>(samples: &[T]) -> String {
    let mut out = String::new();
    for sample in samples {
        let line = serde_json::to_string(sample).unwrap();
        let back: T = serde_json::from_str(&line).unwrap();
        assert_eq!(&back, sample, "sample does not round-trip: {line}");
        out.push_str(&line);
        out.push('\n');
    }
    out
}

fn check_coverage(kind: &str, seen: BTreeSet<&'static str>, all: &[&'static str]) {
    let missing: Vec<_> = all.iter().filter(|v| !seen.contains(*v)).collect();
    assert!(
        missing.is_empty(),
        "{kind} variants without a sample: {missing:?}"
    );
    assert_eq!(seen.len(), all.len(), "{kind}: variant list out of date");
}

/// Key notation inputs: the lenient and the strict (binding) parser, and how the keys format.
const NOTATIONS: &[&str] = &[
    "",
    "ix<esc>",
    "3wd",
    "<C-s><a-O><M-x>",
    "<C-S-Left><PageDown><pageup><lt><gt><space>",
    "<Esc><ESC><ret><Enter><CR><bs><BackSpace><del><Delete><tab>",
    "<up><down><left><right><home><end>",
    "<x",
    "<foo>",
    "<<esc>",
    "<>",
    "a<b>c",
    "<C->",
    "<C-<>",
    "<-x>",
    "<S->",
    "<C-C-c>",
    "<C-ab>",
    "<A-漢>",
    "あ<漢>",
    "<🦀><C-🦀>",
    "<C-space><S-tab><A-lt>",
    "\t\u{1b}x",
    "<C-\u{1}>",
    ">><<",
];

fn notation_fixture() -> String {
    let keys_json = |r: anyhow::Result<Vec<KeyEvent>>| match r {
        Ok(keys) => serde_json::to_value(&keys).unwrap(),
        Err(_) => serde_json::Value::Null,
    };
    let mut out = String::new();
    for input in NOTATIONS {
        let display: Vec<String> = parse_key_notation(input)
            .unwrap()
            .iter()
            .map(ToString::to_string)
            .collect();
        let line = serde_json::json!({
            "input": input,
            "keys": keys_json(parse_key_notation(input)),
            "binding": keys_json(parse_key_binding(input)),
            "display": display,
        });
        out.push_str(&line.to_string());
        out.push('\n');
    }
    out
}

#[test]
fn protocol_wire_fixtures_are_current() {
    let client = client_messages();
    let server = server_messages();
    check_coverage(
        "ClientMessage",
        client.iter().map(client_variant).collect(),
        CLIENT_VARIANTS,
    );
    check_coverage(
        "ServerMessage",
        server.iter().map(server_variant).collect(),
        SERVER_VARIANTS,
    );

    common::assert_current(
        "wire_fixtures",
        [
            common::check_or_update("client_messages.jsonl", &render(&client)),
            common::check_or_update("server_messages.jsonl", &render(&server)),
            common::check_or_update("key_notation.jsonl", &notation_fixture()),
        ],
    );
}
