//! Generates the fixture the Zig server is tested against (`zig/testdata/server/server.jsonl`):
//! sessions of client messages, outside writes and outside undos driven through
//! `WorkspaceServer`, with everything each one produced. Regenerate with
//! `UPDATE_FIXTURES=1 cargo test -p editor_server --test zig_fixtures`.

use editor_core::LanguageId;
use editor_protocol::{
    ClientMessage, DocumentId, InputEvent, KeyCode, KeyEvent, Modifiers, PROTOCOL_VERSION,
    ServerMessage, ViewId, ViewportSize,
};
use editor_server::{HandleOutcome, WorkspaceServer};
use serde_json::{Value, json};
use std::fmt::Write as _;
use std::fs;
use std::path::Path;

fn check_or_write(name: &str, cases: impl IntoIterator<Item = Value>) {
    let mut out = String::new();
    for case in cases {
        writeln!(out, "{case}").unwrap();
    }
    let path = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../zig/testdata")
        .join(name);
    if std::env::var_os("UPDATE_FIXTURES").is_some_and(|v| v == "1") {
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, &out).unwrap();
        return;
    }
    assert!(
        fs::read_to_string(&path).is_ok_and(|current| current == out),
        "{} is out of date; run `UPDATE_FIXTURES=1 cargo test -p editor_server --test zig_fixtures`",
        path.display()
    );
}

/// Xorshift, as the other fixture generators use.
struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 >> 12;
        self.0 ^= self.0 << 25;
        self.0 ^= self.0 >> 27;
        self.0.wrapping_mul(0x2545_f491_4f6c_dd1d)
    }

    fn below(&mut self, n: usize) -> usize {
        usize::try_from(self.next() % u64::try_from(n).unwrap()).unwrap()
    }

    fn bool(&mut self) -> bool {
        self.next() & 1 == 1
    }

    fn pick<T: Copy>(&mut self, items: &[T]) -> T {
        items[self.below(items.len())]
    }
}

/// Pieces of text for every rule the core's boundaries and word classes depend on.
const PIECES: &[&str] = &[
    "a",
    "b",
    "xyz",
    "fn",
    "_x",
    "42",
    " ",
    "  ",
    "\t",
    "\n",
    "\n\n",
    "\r\n",
    "\r",
    " \n",
    "é",
    "e\u{301}",
    "e\u{301}\u{302}\u{303}\u{304}\u{305}\u{306}\u{307}\u{308}",
    "日本",
    "ｶ",
    "🏀",
    "👨\u{200D}👩\u{200D}👧",
    "🇯🇵",
    "🇯🇵🇺🇸🇫🇷",
    "🇦",
    "🏳\u{FE0F}\u{200D}🌈",
    "👍\u{1F3FD}",
    "\u{915}\u{94D}\u{937}",
    "\u{915}\u{94D}\u{200D}\u{924}",
    "ก\u{E31}",
    "\u{1100}\u{1161}\u{11A8}",
    "\u{200D}",
    "\u{3000}",
    "\u{85}",
    "\u{2028}",
    "\u{B}",
    "(",
    ")",
    "[",
    "]",
    "{",
    "}",
    "<",
    ">",
    "\"",
    "'",
    "\"x\" \"y\"",
    "'a'b'c'",
    ".",
    ",",
    "-",
    "::",
    "→",
    "½",
    "Ω",
];

fn random_text(rng: &mut Rng) -> String {
    let pieces = if rng.below(4) == 0 {
        rng.below(80)
    } else {
        rng.below(20)
    };
    (0..pieces).map(|_| rng.pick(PIECES)).collect()
}

/// `text` with a few lines removed, replaced or added.
fn rewrite_lines(rng: &mut Rng, text: &str) -> String {
    if rng.below(8) == 0 {
        return random_text(rng);
    }
    let mut lines: Vec<String> = text.split_inclusive('\n').map(str::to_owned).collect();
    for _ in 0..=rng.below(3) {
        let at = rng.below(lines.len() + 1);
        match rng.below(3) {
            0 if at < lines.len() => {
                lines.remove(at);
            }
            1 if at < lines.len() => {
                let mut line = random_text(rng);
                if lines[at].ends_with('\n') && !line.ends_with('\n') {
                    line.push('\n');
                }
                lines[at] = line;
            }
            _ => lines.insert(at, format!("{}\n", random_text(rng))),
        }
    }
    lines.concat()
}

const RUST_SAMPLE: &str = "//! Docs.\nuse std::fmt;\n\n/// A point.\npub struct Point { x: i32, y: i32 }\n\nfn main() {\n    let p = Point { x: 1, y: -2 };\n    println!(\"{}\", p.x + 42);\n}\n";

const COMMAND_CHARS: &str = "hjklwWbBeEggxX%G;,CsSoOiIaAvVcdyYpP><J~`uUrRfFtTnNmM.\"[]{}()0^$Kq*";
const TEXT_CHARS: &[char] = &[
    'a', 'z', ' ', 'é', '日', '🏀', '\'', '"', '<', '>', ':', '/',
];

fn key(code: KeyCode, modifiers: Modifiers) -> KeyEvent {
    KeyEvent::new(code, modifiers)
}

fn random_key(rng: &mut Rng) -> KeyEvent {
    match rng.below(20) {
        0..=10 => {
            let chars: Vec<char> = COMMAND_CHARS.chars().collect();
            key(KeyCode::Char(rng.pick(&chars)), Modifiers::NONE)
        }
        11 | 12 => key(
            KeyCode::Char(char::from(b'0' + u8::try_from(rng.below(10)).unwrap())),
            Modifiers::NONE,
        ),
        13 => key(KeyCode::Char(rng.pick(TEXT_CHARS)), Modifiers::NONE),
        14 | 15 => key(KeyCode::Escape, Modifiers::NONE),
        16 => key(
            rng.pick(&[
                KeyCode::Enter,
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
            ]),
            Modifiers::NONE,
        ),
        _ => {
            let chars: Vec<char> = "udfbwoircsxa".chars().collect();
            let mods = rng.pick(&[Modifiers::CTRL, Modifiers::ALT, Modifiers::SHIFT]);
            key(KeyCode::Char(rng.pick(&chars)), mods)
        }
    }
}

/// What a `:` prompt is given, as typed.
const COMMAND_LINES: &[&str] = &[
    "dialect vim",
    "dialect helix",
    "  dialect\u{3000}vim  ",
    "\u{3000}dialect helix\u{3000}",
    "dialect",
    "dialect emacs",
    "ext undo",
    "ext redo",
    "ext",
    "w",
    "write",
    "wq",
    "x",
    "q",
    "q!",
    "quit",
    "reload",
    "e",
    "nosuch",
    "plugin.cmd arg",
    "",
    "   ",
];

const SEARCHES: &[&str] = &["a", "xyz", "日本", "é", "fn", "", "zzz"];

fn chars_as_keys(text: &str) -> Vec<KeyEvent> {
    text.chars()
        .map(|c| key(KeyCode::Char(c), Modifiers::NONE))
        .collect()
}

#[derive(Clone)]
enum Step {
    Messages(Vec<ClientMessage>),
    /// An outside write: the document's disk text with lines rewritten (seeded).
    External(u64),
    ExternalUndo,
    ExternalRedo,
}

/// One step: mostly a message or a few keys, a whole prompt session for prompts.
fn random_step(rng: &mut Rng, views: &[ViewId], next_view: u64, seq: &mut u64) -> Step {
    let size = |rng: &mut Rng| {
        let w = u16::try_from(rng.below(60)).unwrap();
        let h = u16::try_from(rng.below(14)).unwrap();
        ViewportSize::new(w, h)
    };
    if views.is_empty() {
        // `:q` closed the last view.
        return Step::Messages(vec![ClientMessage::AttachView {
            document: None,
            size: size(rng),
        }]);
    }
    let view = if rng.below(40) == 0 {
        // An unknown view, for the error replies.
        ViewId(next_view + 7)
    } else {
        rng.pick(views)
    };
    let mut input = |event: InputEvent| {
        *seq += 1;
        ClientMessage::Input {
            view_id: view,
            seq: *seq,
            event,
        }
    };
    match rng.below(40) {
        0..=21 => Step::Messages(
            (0..=rng.below(3))
                .map(|_| input(InputEvent::Key(random_key(rng))))
                .collect(),
        ),
        22 if rng.below(4) == 0 => {
            // Backspace on an empty prompt closes it.
            let prefix = rng.pick(&[':', '/']);
            Step::Messages(vec![
                input(InputEvent::Key(key(KeyCode::Char(prefix), Modifiers::NONE))),
                input(InputEvent::Key(key(KeyCode::Backspace, Modifiers::NONE))),
            ])
        }
        22..=24 => {
            let mut keys = vec![key(KeyCode::Char(':'), Modifiers::NONE)];
            keys.extend(chars_as_keys(rng.pick(COMMAND_LINES)));
            if rng.below(4) == 0 {
                keys.push(key(
                    rng.pick(&[
                        KeyCode::Left,
                        KeyCode::Home,
                        KeyCode::End,
                        KeyCode::Backspace,
                        KeyCode::Delete,
                        KeyCode::Right,
                    ]),
                    Modifiers::NONE,
                ));
            }
            keys.push(key(
                if rng.below(6) == 0 {
                    KeyCode::Escape
                } else {
                    KeyCode::Enter
                },
                Modifiers::NONE,
            ));
            Step::Messages(
                keys.into_iter()
                    .map(|k| input(InputEvent::Key(k)))
                    .collect(),
            )
        }
        25 | 26 => {
            let mut msgs = vec![input(InputEvent::Key(key(
                KeyCode::Char('/'),
                Modifiers::NONE,
            )))];
            if rng.below(3) == 0 {
                msgs.push(input(InputEvent::Paste("x\r\ny".to_owned())));
            }
            for k in chars_as_keys(rng.pick(SEARCHES)) {
                msgs.push(input(InputEvent::Key(k)));
            }
            msgs.push(input(InputEvent::Key(key(KeyCode::Enter, Modifiers::NONE))));
            Step::Messages(msgs)
        }
        27 => Step::Messages(vec![input(InputEvent::Paste(random_text(rng)))]),
        28 => Step::Messages(vec![ClientMessage::Resize {
            view_id: view,
            size: size(rng),
        }]),
        29 => Step::Messages(vec![ClientMessage::RequestFullSync { view_id: view }]),
        30 if views.len() < 3 => Step::Messages(vec![ClientMessage::AttachView {
            document: None,
            size: size(rng),
        }]),
        31 if views.len() > 1 => Step::Messages(vec![ClientMessage::DetachView { view_id: view }]),
        32 => Step::Messages(vec![ClientMessage::Save { view_id: view }]),
        33 | 34 => Step::External(rng.next()),
        35 => Step::ExternalUndo,
        36 => Step::ExternalRedo,
        37 => Step::Messages(vec![ClientMessage::Hello {
            protocol_version: if rng.bool() { PROTOCOL_VERSION } else { 1 },
            client_name: "fixture".to_owned(),
        }]),
        _ => Step::Messages(vec![input(InputEvent::Key(random_key(rng)))]),
    }
}

const DOC: DocumentId = DocumentId(1);

fn new_server(text: &str, rust: bool) -> WorkspaceServer {
    let mut server = WorkspaceServer::new();
    let doc = server.open_scratch_document(text);
    assert_eq!(doc, DOC);
    if rust {
        server.set_document_language(doc, Some(LanguageId::Rust));
    }
    server.parse_syntax_now();
    server
}

fn sorted(mut updates: Vec<(ViewId, ServerMessage)>) -> Vec<(ViewId, ServerMessage)> {
    updates.sort_by_key(|(v, _)| v.0);
    updates
}

fn pairs_json(updates: &[(ViewId, ServerMessage)]) -> Value {
    Value::Array(updates.iter().map(|(v, m)| json!([v.0, m])).collect())
}

fn diffs_outcome(diffs: Vec<editor_protocol::ViewDiff>) -> HandleOutcome {
    HandleOutcome {
        broadcasts: diffs
            .into_iter()
            .map(|d| (d.view_id, ServerMessage::ViewUpdate(Box::new(d))))
            .collect(),
        ..HandleOutcome::default()
    }
}

/// The outside write `seed` makes of the disk text `disk`.
fn external_text(seed: u64, disk: &str) -> String {
    rewrite_lines(&mut Rng(seed | 1), disk)
}

/// Runs one step, returning what each of its messages produced, or `None` when it reached
/// what the Zig port leaves out so far: a picker or popup, or work for the index.
fn run_step(server: &mut WorkspaceServer, step: &Step) -> Option<Vec<Value>> {
    let outcomes: Vec<HandleOutcome> = match step {
        Step::Messages(msgs) => msgs
            .iter()
            .map(|m| server.handle_client_message(m.clone()))
            .collect(),
        Step::External(seed) => {
            let disk = server.document(DOC)?.disk_text();
            vec![diffs_outcome(
                server.apply_external_write(DOC, &external_text(*seed, &disk)),
            )]
        }
        Step::ExternalUndo => vec![diffs_outcome(server.undo_external(DOC))],
        Step::ExternalRedo => vec![diffs_outcome(server.redo_external(DOC))],
    };
    let left_out = |m: &ServerMessage| matches!(m, ServerMessage::ViewUpdate(d) if d.picker.is_some() || d.popup.is_some());
    let mut out = Vec::new();
    for o in outcomes {
        if !o.jobs.is_empty()
            || o.subscribe.is_some()
            || o.direct_replies.iter().any(left_out)
            || o.broadcasts.iter().any(|(_, m)| left_out(m))
        {
            return None;
        }
        out.push(json!({
            "replies": o.direct_replies,
            "broadcasts": pairs_json(&sorted(o.broadcasts)),
            "globals": o.global_broadcasts,
            "attached": o.attached_view.map(|v| v.0),
            "detached": o.detached_view.map(|v| v.0),
            "shutdown": o.should_shutdown,
        }));
    }
    out.push(json!({ "syntax": pairs_json(&sorted(server.parse_syntax_now())) }));
    Some(out)
}

fn step_json(step: &Step, disk_before: &str) -> Value {
    match step {
        Step::Messages(msgs) => json!({ "messages": msgs }),
        Step::External(seed) => json!({ "external": external_text(*seed, disk_before) }),
        Step::ExternalUndo => json!({ "ext": "undo" }),
        Step::ExternalRedo => json!({ "ext": "redo" }),
    }
}

#[test]
fn server_fixtures_are_current() {
    let mut rng = Rng(0x7365_7276_6572);
    let cases: Vec<Value> = (0..50)
        .map(|_| {
            let rust = rng.below(4) == 0;
            let text = if rust {
                RUST_SAMPLE.to_owned()
            } else {
                random_text(&mut rng)
            };
            let mut server = new_server(&text, rust);
            let mut seq = 0;
            let opening = Step::Messages(vec![
                ClientMessage::Hello {
                    protocol_version: PROTOCOL_VERSION,
                    client_name: "fixture".to_owned(),
                },
                ClientMessage::AttachView {
                    document: None,
                    size: ViewportSize::new(
                        u16::try_from(10 + rng.below(50)).unwrap(),
                        u16::try_from(2 + rng.below(12)).unwrap(),
                    ),
                },
            ]);
            let first = run_step(&mut server, &opening).unwrap();
            let mut recorded = vec![json!({ "step": step_json(&opening, &text), "out": first })];
            let mut accepted = vec![opening];
            let mut views = vec![ViewId(1)];
            let mut next_view = 2;
            while accepted.len() < 40 {
                let step = random_step(&mut rng, &views, next_view, &mut seq);
                let disk_before = server.document(DOC).unwrap().disk_text();
                if let Some(out) = run_step(&mut server, &step) {
                    for o in &out {
                        if let Some(v) = o["attached"].as_u64() {
                            views.push(ViewId(v));
                            next_view = v + 1;
                        }
                        if let Some(v) = o["detached"].as_u64() {
                            views.retain(|&x| x.0 != v);
                        }
                    }
                    recorded.push(json!({ "step": step_json(&step, &disk_before), "out": out }));
                    accepted.push(step);
                } else {
                    // Start over without the step: it may have changed state before the
                    // message that showed it was out of reach.
                    server = new_server(&text, rust);
                    for s in &accepted {
                        run_step(&mut server, s).unwrap();
                    }
                }
            }
            json!({ "text": text, "rust": rust, "steps": recorded })
        })
        .collect();
    check_or_write("server/server.jsonl", cases);
}
