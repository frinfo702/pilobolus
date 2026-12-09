//! Writes the fixtures under `zig/testdata/` that the Zig port of `editor_core` replays: what
//! the Rust code returns for the same inputs. Each test fails when its file is stale;
//! regenerate with `UPDATE_FIXTURES=1 cargo test -p editor_core --test zig_fixtures`.

use editor_core::grapheme::*;
use editor_core::{
    Actor, DialectKind, Direction, Document, DocumentSyntax, KeyCode, KeyEvent, LanguageId, Mode,
    Modifiers, RegisterBank, SelectionRange, SelectionSet, SyntaxNodeKind, SyntaxOptions,
    TextObjectScope, ViewContext, VimMotionOp, VimWordTarget, WordKind, create_dialect,
};
use rope::Rope;
use serde_json::{Value, json};
use smallvec::SmallVec;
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
        "{} is out of date; run `UPDATE_FIXTURES=1 cargo test -p editor_core --test zig_fixtures`",
        path.display()
    );
}

/// The `char` methods `editor_core` classifies and converts text with, over every code point:
/// runs of code points with the same properties (surrogates, which are not `char`s, count as
/// having none), then each code point whose case mappings are not itself.
#[test]
fn char_fixtures_are_current() {
    let props = |cp: u32| {
        char::from_u32(cp).map_or((false, false, false), |c| {
            (c.is_alphanumeric(), c.is_whitespace(), c.is_lowercase())
        })
    };
    let mut cases = Vec::new();
    let mut start = 0u32;
    for cp in 1..=0x11_0000u32 {
        if cp <= 0x10_FFFF && props(cp) == props(start) {
            continue;
        }
        let (alphanumeric, whitespace, lowercase) = props(start);
        cases.push(json!({
            "first": start,
            "last": cp - 1,
            "alphanumeric": alphanumeric,
            "whitespace": whitespace,
            "lowercase": lowercase,
        }));
        start = cp;
    }
    for c in (0..=0x10_FFFFu32).filter_map(char::from_u32) {
        let lower: Vec<u32> = c.to_lowercase().map(u32::from).collect();
        let upper: Vec<u32> = c.to_uppercase().map(u32::from).collect();
        if lower != [u32::from(c)] || upper != [u32::from(c)] {
            cases.push(json!({ "cp": u32::from(c), "lower": lower, "upper": upper }));
        }
    }
    assert_eq!(
        char::UNICODE_VERSION,
        (18, 0, 0),
        "bump zig/unicode/char_tables.zig with zig/tools/gen_char_tables.py"
    );
    check_or_write("unicode/chars.jsonl", cases);
}

/// xorshift64*, so the cases are the same on every run without a dependency.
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

fn char_offsets(text: &str) -> Vec<usize> {
    text.char_indices()
        .map(|(i, _)| i)
        .chain([text.len()])
        .collect()
}

fn range_json(r: Option<(usize, usize)>) -> Value {
    r.map_or(Value::Null, |(s, e)| json!([s, e]))
}

fn dir(forward: bool) -> Direction {
    if forward {
        Direction::Forward
    } else {
        Direction::Backward
    }
}

fn kind(long: bool) -> WordKind {
    if long {
        WordKind::LongWord
    } else {
        WordKind::Word
    }
}

fn scope(around: bool) -> TextObjectScope {
    if around {
        TextObjectScope::Around
    } else {
        TextObjectScope::Inside
    }
}

const VIM_TARGETS: [VimWordTarget; 4] = [
    VimWordTarget::NextStart,
    VimWordTarget::NextEnd,
    VimWordTarget::PrevStart,
    VimWordTarget::PrevEnd,
];
const VIM_OPS: [Option<VimMotionOp>; 4] = [
    None,
    Some(VimMotionOp::Delete),
    Some(VimMotionOp::Change),
    Some(VimMotionOp::Yank),
];
const MODES: [Mode; 3] = [Mode::Normal, Mode::Select, Mode::Insert];

fn sel_json(r: &SelectionRange) -> Value {
    json!([r.anchor, r.head, r.goal_column])
}

/// Texts of every kind of cluster and word class, and what each `grapheme` function and
/// `SelectionRange`/`SelectionSet` operation returns on them: boundaries at every byte offset,
/// the rest at random positions. Enums are written as their index in the Rust declaration
/// (`Direction`, `WordKind` and `TextObjectScope` as booleans: forward, long, around).
#[test]
fn grapheme_fixtures_are_current() {
    let mut rng = Rng(0x2545_f491_4f6c_dd1d);
    let cases = (0..150).map(|_| {
        let text = random_text(&mut rng);
        let rope = Rope::from(text.as_str());
        let len = text.len();
        let offs = char_offsets(&text);
        let all: Vec<usize> = (0..=len).collect();
        let pos = |rng: &mut Rng| offs[rng.below(offs.len())];

        let columns: Vec<Value> = offs
            .iter()
            .map(|&o| {
                json!([
                    grapheme_column(&rope, o),
                    display_column(&rope, o),
                    display_column_with_tab(&rope, o, 8)
                ])
            })
            .collect();
        let max_row = rope.max_point().row;
        let at_column: Vec<Value> = (0..20)
            .map(|_| {
                let row = u32::try_from(rng.below(max_row as usize + 2)).unwrap();
                let col = u32::try_from(rng.below(14)).unwrap();
                json!([
                    row,
                    col,
                    offset_at_grapheme_column(&rope, row, col),
                    offset_at_display_column_covering(&rope, row, col),
                    offset_at_display_column_covering_with_tab(&rope, row, col, 2)
                ])
            })
            .collect();
        let word_moves: Vec<Value> = (0..20)
            .map(|_| {
                let (a, h) = (pos(&mut rng), pos(&mut rng));
                let count = 1 + rng.below(3);
                let m = rng.below(4);
                let long = rng.bool();
                let k = kind(long);
                let motion = [
                    WordMotion::NextStart(k),
                    WordMotion::NextEnd(k),
                    WordMotion::PrevStart(k),
                    WordMotion::PrevEnd(k),
                ][m];
                let (a2, h2) = word_move_step(&rope, a, h, count, motion);
                json!([a, h, count, m, long, a2, h2])
            })
            .collect();
        let chars: Vec<char> = text.chars().collect();
        let find_chars: Vec<Value> = (0..20)
            .map(|_| {
                let o = pos(&mut rng);
                let target = if chars.is_empty() || rng.below(5) == 0 { 'q' } else { rng.pick(&chars) };
                let (fwd, inclusive, count) = (rng.bool(), rng.bool(), rng.below(3));
                json!([o, u32::from(target), fwd, inclusive, count,
                    find_char_offset(&rope, o, target, dir(fwd), inclusive, count)])
            })
            .collect();
        let brackets: Vec<Value> = offs
            .iter()
            .map(|&o| json!(find_matching_bracket(&rope, o)))
            .collect();
        let word_objects: Vec<Value> = (0..20)
            .map(|_| {
                let (o, long, around) = (pos(&mut rng), rng.bool(), rng.bool());
                json!([o, long, around, range_json(word_text_object(&rope, o, kind(long), scope(around)))])
            })
            .collect();
        let pairs: Vec<Value> = (0..20)
            .map(|_| {
                let (open, close) = rng.pick(&[('(', ')'), ('[', ']'), ('{', '}'), ('<', '>'), ('"', '"'), ('\'', '\'')]);
                let (o, around) = (pos(&mut rng), rng.bool());
                json!([o, u32::from(open), u32::from(close), around,
                    range_json(surrounding_pair_text_object(&rope, o, open, close, scope(around)))])
            })
            .collect();
        let paragraphs: Vec<Value> = (0..10)
            .map(|_| {
                let (o, around) = (pos(&mut rng), rng.bool());
                json!([o, around, range_json(paragraph_text_object(&rope, o, scope(around)))])
            })
            .collect();
        let vim_words: Vec<Value> = (0..40)
            .map(|_| {
                let o = pos(&mut rng);
                let (m, long, count, op) = (rng.below(4), rng.bool(), rng.below(4), rng.below(4));
                json!([o, m, long, count, op,
                    vim_word_motion_offset(&rope, o, VIM_TARGETS[m], kind(long), count, VIM_OPS[op])])
            })
            .collect();
        let move_paragraphs: Vec<Value> = (0..10)
            .map(|_| {
                let (o, fwd, count) = (rng.below(len + 3), rng.bool(), rng.below(3));
                json!([o, fwd, count, move_paragraph_offset(&rope, o, dir(fwd), count)])
            })
            .collect();
        let searches: Vec<Value> = (0..10)
            .map(|_| {
                let query = if offs.len() > 1 && rng.below(5) != 0 {
                    let s = rng.below(offs.len() - 1);
                    let e = s + 1 + rng.below((offs.len() - s - 1).min(3));
                    text[offs[s]..offs[e]].to_owned()
                } else {
                    "qq".to_owned()
                };
                let (o, fwd, count) = (pos(&mut rng), rng.bool(), rng.below(3));
                json!([o, query, fwd, count, range_json(search_literal_next(&rope, o, &query, dir(fwd), count))])
            })
            .collect();

        let range = |rng: &mut Rng| SelectionRange {
            anchor: pos(rng),
            head: pos(rng),
            goal_column: if rng.bool() { Some(u32::try_from(rng.below(9)).unwrap()) } else { None },
        };
        let ranges: Vec<Value> = (0..20)
            .map(|_| {
                let r = range(&mut rng);
                let other = range(&mut rng);
                let (to, extend) = (pos(&mut rng), rng.bool());
                json!([
                    sel_json(&r), sel_json(&other),
                    r.cursor(&rope), to, extend, sel_json(&r.put_cursor(&rope, to, extend)),
                    sel_json(&r.grapheme_aligned(&rope)), sel_json(&r.min_width_1(&rope)),
                    r.overlaps(&other), sel_json(&r.merge(other))
                ])
            })
            .collect();
        let sets: Vec<Value> = (0..10)
            .map(|_| {
                let rs: SmallVec<[SelectionRange; 1]> = (0..1 + rng.below(5)).map(|_| range(&mut rng)).collect();
                let primary = rng.below(rs.len() + 1);
                let mode = rng.below(3);
                let input: Vec<Value> = rs.iter().map(sel_json).collect();
                let set = SelectionSet::new(rs, primary);
                let ensured = set.clone().ensure_invariants(&rope, MODES[mode]);
                json!([
                    input, primary, mode,
                    set.ranges().iter().map(sel_json).collect::<Vec<_>>(), set.primary_index(),
                    ensured.ranges().iter().map(sel_json).collect::<Vec<_>>(), ensured.primary_index()
                ])
            })
            .collect();

        json!({
            "text": text,
            "next": all.iter().map(|&o| next_grapheme_boundary(&rope, o)).collect::<Vec<_>>(),
            "prev": all.iter().map(|&o| prev_grapheme_boundary(&rope, o)).collect::<Vec<_>>(),
            "ensure_prev": all.iter().map(|&o| ensure_grapheme_boundary_prev(&rope, o)).collect::<Vec<_>>(),
            "ensure_next": all.iter().map(|&o| ensure_grapheme_boundary_next(&rope, o)).collect::<Vec<_>>(),
            "nth": (0..5).map(|_| {
                let (o, n) = (pos(&mut rng), rng.below(4));
                json!([o, n, nth_next_grapheme_boundary(&rope, o, n), nth_prev_grapheme_boundary(&rope, o, n)])
            }).collect::<Vec<_>>(),
            "columns": columns,
            "at_column": at_column,
            "word_moves": word_moves,
            "find_chars": find_chars,
            "brackets": brackets,
            "word_objects": word_objects,
            "pairs": pairs,
            "paragraphs": paragraphs,
            "vim_words": vim_words,
            "move_paragraphs": move_paragraphs,
            "searches": searches,
            "ranges": ranges,
            "sets": sets,
        })
    });
    check_or_write("core/grapheme.jsonl", cases);
}

fn random_key(rng: &mut Rng) -> KeyEvent {
    const COMMAND_CHARS: &str =
        "hjklwWbBeEggxX%G;,CsSoOiIaAvVcdyYpP><J~`uUrRfFtTnNmM.\"[]{}()0^$ Kq";
    const TEXT_CHARS: &[char] = &['a', 'z', ' ', 'é', '日', '🏀', '\'', '"', '<', '>'];
    match rng.below(20) {
        0..=10 => {
            let chars: Vec<char> = COMMAND_CHARS.chars().collect();
            KeyEvent::new(KeyCode::Char(rng.pick(&chars)), Modifiers::NONE)
        }
        11 | 12 => KeyEvent::new(
            KeyCode::Char(char::from(b'0' + u8::try_from(rng.below(10)).unwrap())),
            Modifiers::NONE,
        ),
        13 => KeyEvent::new(KeyCode::Char(rng.pick(TEXT_CHARS)), Modifiers::NONE),
        14 | 15 => KeyEvent::new(KeyCode::Escape, Modifiers::NONE),
        16 => KeyEvent::new(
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
            if rng.below(4) == 0 {
                Modifiers::SHIFT
            } else {
                Modifiers::NONE
            },
        ),
        17 => KeyEvent::new(
            KeyCode::Char(rng.pick(&['b', 'f', 'u', 'd', 'o', 'i', 'r', 'x'])),
            Modifiers::CTRL,
        ),
        18 => KeyEvent::new(
            KeyCode::Char(rng.pick(&['.', ';', 'C', 's', 'o', 'i', 'c', 'd', '`', 'x'])),
            Modifiers::ALT,
        ),
        _ => KeyEvent::new(
            KeyCode::Char(rng.pick(&['W', 'G', 'A', 'J'])),
            Modifiers::SHIFT,
        ),
    }
}

/// The keys a spliced sequence spells: characters, with `⎋` `⏎` `←` `→` `↓` for Escape,
/// Enter and arrows, `⇓` for Shift+Down, and `⌃`/`⌥` adding Ctrl/Alt to the next character.
fn sequence_keys(s: &str) -> Vec<KeyEvent> {
    let mut keys = Vec::new();
    let mut mods = Modifiers::NONE;
    for c in s.chars() {
        let (code, extra) = match c {
            '⌃' => {
                mods = Modifiers::CTRL;
                continue;
            }
            '⌥' => {
                mods = Modifiers::ALT;
                continue;
            }
            '⎋' => (KeyCode::Escape, Modifiers::NONE),
            '⏎' => (KeyCode::Enter, Modifiers::NONE),
            '←' => (KeyCode::Left, Modifiers::NONE),
            '→' => (KeyCode::Right, Modifiers::NONE),
            '↓' => (KeyCode::Down, Modifiers::NONE),
            '⇓' => (KeyCode::Down, Modifiers::SHIFT),
            c => (KeyCode::Char(c), Modifiers::NONE),
        };
        keys.push(KeyEvent::new(code, mods | extra));
        mods = Modifiers::NONE;
    }
    keys
}

/// Multi-key commands spliced into random keys, so operators, text objects, prefixes and
/// repeats are reached often.
const DIALECT_SEQUENCES: &[&str] = &[
    "diw",
    "daW",
    "ci(",
    "ca\"",
    "yi{",
    "di'",
    "da`",
    "dib",
    "ciB",
    "dap",
    "dif",
    "cia",
    "mi(",
    "ma[",
    "mip",
    "mif",
    "mm",
    "viw",
    "va(",
    "vi\"",
    "grr",
    "gri",
    "grt",
    "gd",
    "gy",
    "gi",
    "gr",
    "gf",
    "gO",
    "gW",
    "g/",
    " s",
    " S",
    " /",
    " k",
    "[p",
    "]p",
    "dj",
    "dk",
    "cc",
    "dd",
    "yy",
    ">>",
    "<<",
    "g~~",
    "guu",
    "gUU",
    "g~w",
    "gUiw",
    "dgg",
    "dG",
    "cG",
    "dge",
    "cgE",
    "\"ayy",
    "\"bdw",
    "\"_x",
    "3dw",
    "2d3w",
    "d2w",
    "c3e",
    "3.",
    "x.",
    "dw..",
    "fxdfx",
    "tx;,",
    "Vjd",
    "Vkc",
    "vjy",
    "vj>",
    "v2wd",
    "V~",
    "vgg",
    "vge",
    "vfx",
    "vtx",
    "\"ay",
    "5G",
    "12gg",
    "3gg",
    "ge",
    "gE",
    "3r_",
    "rx",
    "R",
    // Special keys: an insert broken by a cursor key is not repeated by `.`.
    "ifoo←⎋.",
    "ab⎋.",
    "Abar↓⎋j.",
    "3ix⎋.",
    "cwnew⎋w.",
    "ox⏎y⎋.",
    "ix→⎋ab⎋.",
    // Linewise only without modifiers.
    "d⇓",
    "y⇓",
    "2d⇓",
    "d↓",
    "c↓",
    "d⌃d",
    "d⌥w",
    "v⇓d",
    "V↓y",
    "%d",
    "x⇓",
];

/// Random key sequences through each dialect: after each key, the commands it emitted (as
/// their `Debug` text), the mode, and whether input is pending; sometimes a `reset` instead.
#[test]
fn dialect_fixtures_are_current() {
    let mut rng = Rng(0x9e37_79b9_7f4a_7c15);
    let cases = (0..300).map(|i| {
        let kind = if i % 2 == 0 {
            DialectKind::Helix
        } else {
            DialectKind::Vim
        };
        let mut dialect = create_dialect(kind);
        let mut keys: Vec<KeyEvent> = Vec::new();
        while keys.len() < 60 {
            if rng.below(3) == 0 {
                keys.extend(sequence_keys(rng.pick(DIALECT_SEQUENCES)));
            } else {
                keys.push(random_key(&mut rng));
            }
        }
        let steps: Vec<Value> = keys
            .into_iter()
            .map(|key| {
                if rng.below(40) == 0 {
                    dialect.reset();
                    return json!({
                        "reset": true,
                        "mode": format!("{:?}", dialect.mode()),
                        "pending": dialect.has_pending_input(),
                    });
                }
                let cmds: Vec<String> = dialect
                    .on_key(key)
                    .iter()
                    .map(|c| format!("{c:?}"))
                    .collect();
                json!({
                    "key": serde_json::to_value(key).unwrap(),
                    "cmds": cmds,
                    "mode": format!("{:?}", dialect.mode()),
                    "pending": dialect.has_pending_input(),
                })
            })
            .collect();
        json!({ "dialect": format!("{kind:?}"), "steps": steps })
    });
    check_or_write("core/dialects.jsonl", cases);
}

/// What Rust's `regex` crate answers for the patterns tree-sitter queries' `#match?` uses
/// (and the syntax around them the Zig engine supports), on strings built from pieces those
/// patterns care about; then `\d` on every scalar, as runs.
#[test]
fn regex_fixtures_are_current() {
    const PATTERNS: &[&str] = &[
        "^[A-Z]",
        "^[A-Z][A-Z_0-9]*$",
        "^[A-Z][A-Z_]*$",
        "^[A-Z][A-Z\\d_]+$'",
        "^[A-Z][A-Z\\d_]+$",
        "^(abs|all|any|ascii|bin|bool|print|range|__import__)$",
        "b+c",
        "ab?c",
        "a(?:bc)*d",
        "x*",
        "$",
        "^$",
        "a.c",
        "[^a-c]",
        "[]x]",
        "[a-]",
        "\\D",
        "[\\D_]",
        "(a|)b",
        "(a*)*b",
        "x+?y",
        "\\.",
        "^_+[a-z]",
    ];
    const PIECES: &[&str] = &[
        "A",
        "Z",
        "M",
        "a",
        "b",
        "c",
        "d",
        "x",
        "y",
        "_",
        "0",
        "9",
        "\u{663}",
        "\u{2163}",
        "\u{FF11}",
        "\u{1D7CE}",
        "'",
        ".",
        "-",
        "]",
        "\n",
        "é",
        "日",
        "abs",
        "any",
        "print",
        "__import__",
        " ",
    ];
    let mut rng = Rng(0x5eed_1234_abcd_ef01);
    let mut cases: Vec<Value> = PATTERNS
        .iter()
        .map(|pattern| {
            let re = regex::Regex::new(pattern).unwrap();
            let checks: Vec<Value> = (0..120)
                .map(|_| {
                    let text: String = (0..rng.below(6)).map(|_| rng.pick(PIECES)).collect();
                    json!([text, re.is_match(&text)])
                })
                .collect();
            json!({ "pattern": pattern, "checks": checks })
        })
        .collect();
    let digit = regex::Regex::new("^\\d$").unwrap();
    let is_digit =
        |cp: u32| char::from_u32(cp).is_some_and(|c| digit.is_match(c.encode_utf8(&mut [0; 4])));
    let mut runs = Vec::new();
    let mut start = 0u32;
    for cp in 1..=0x11_0000u32 {
        if cp <= 0x10_FFFF && is_digit(cp) == is_digit(start) {
            continue;
        }
        if is_digit(start) {
            runs.push(json!([start, cp - 1]));
        }
        start = cp;
    }
    cases.push(json!({ "digit_runs": runs }));
    check_or_write("core/regex.jsonl", cases);
}

const SYNTAX_SAMPLES: &[(LanguageId, &str)] = &[
    (
        LanguageId::Rust,
        r#"//! Module docs.
use std::collections::{HashMap, HashSet};
mod nested;

/// A point.
#[derive(Debug, Clone)]
pub struct Point<'a, T: Copy> { x: i32, name: &'a str, extra: Option<T> }

enum Shape { Circle(f64), Rect { w: f64, h: f64 } }

const MAX_SIZE: usize = 0x10;
static GREETING: &str = "hi\n";

trait Area { fn area(&self) -> f64; }

impl Area for Shape {
    fn area(&self) -> f64 {
        match self {
            Shape::Circle(r) => 3.14 * r * r, // pi r^2
            Shape::Rect { w, h } => w * h,
        }
    }
}

fn main() {
    let mut v = vec![1, 2, 3];
    let add = |a: i32, b| a + b;
    for i in 0..v.len() { if i % 2 == 0 { v[i] += add(1, 2); } }
    while let Some(x) = v.pop() { println!("{x} {}", 'c'); }
    /* block
       comment */
    loop { break; }
    return;
}
"#,
    ),
    (
        LanguageId::Lua,
        r#"-- config
local util = require("util")
local M = {}
local MAX_ITEMS = 10

function M.setup(opts, ...)
  opts = opts or { enabled = true, count = 3 }
  for i = 1, #opts do
    print(i, opts[i], self)
  end
  while false do end
  repeat local x = 1 until x > 0
  if type(opts) == "table" then
    return setmetatable(opts, { __index = M })
  elseif opts == nil then
    error("missing")
  end
  local f = function(a, b) return a .. b end
  do local y <const> = 2 end
  return f("a", [[long
string]])
end

return M
"#,
    ),
    (
        LanguageId::Toml,
        r#"# Cargo manifest
[package]
name = "pilobolus"
version = "0.1.0"
authors = ["a", 'b']
edition = 2024

[dependencies]
serde = { version = "1", features = ["derive"] }
enabled = true
ratio = 0.5
when = 1979-05-27T07:32:00Z

[[bin]]
name = "pb"
path = "src/main.rs"
"#,
    ),
    (
        LanguageId::Json,
        r#"{
  "name": "pilobolus",
  "version": 1.5e3,
  "tags": ["editor", "zig", null, false],
  "nested": { "a": { "b": [1, 2, {"c": true}] } },
  "escaped": "line\nbreak é"
}
"#,
    ),
    (
        LanguageId::Python,
        r#"""Module docstring."""
import os
import numpy as np
from .sub import thing as other

MAX_RETRIES = 3

@dataclass
class Widget(Base):
    """A widget."""
    count: int = 0

    def __init__(self, name, *args, **kwargs):
        super().__init__()
        self.name = name  # the name

    @property
    def size(self) -> int:
        return len(self.name)

def main(argv=None):
    items = [x * 2 for x in range(10) if x % 2]
    data = {"a": 1, 'b': (2, 3), "c": {4, 5}}
    with open("f") as fh:
        try:
            print(fh.read(), f"{items!r}")
        except OSError as e:
            raise ValueError("bad") from e
    while True:
        break
    return lambda y: y + 1
"#,
    ),
];

/// Snippets spliced into samples to break and rebuild their syntax.
const SYNTAX_PIECES: &[&str] = &[
    "{",
    "}",
    "(",
    ")",
    "[",
    "]",
    "\"",
    "'",
    ",",
    ";",
    "\n",
    " ",
    "fn x() {}",
    "let",
    "=",
    "end",
    "def",
    ":",
    "#",
    "//",
    "/*",
    "-- c",
    "[[",
    "]]",
    "日本",
    "é",
    "🏀",
    "MAX",
    "self",
    "print",
    "\t",
    "x = 1\n",
    "a, b",
];

fn kind_name(kind: editor_protocol::SpanKind) -> String {
    format!("{kind:?}")
}

fn lines_json(syn: &DocumentSyntax, rope: &Rope, start: u32, end: u32) -> Value {
    let spans: Vec<Value> = syn
        .highlight_lines(rope, start, end)
        .iter()
        .map(|line| {
            line.iter()
                .map(|s| json!([s.start_byte, s.end_byte, kind_name(s.kind)]))
                .collect()
        })
        .collect();
    Value::Array(spans)
}

fn highlight_json(syn: &DocumentSyntax, rope: &Rope) -> Value {
    lines_json(syn, rope, 0, rope.max_point().row + 1)
}

fn parse_now(syn: &mut DocumentSyntax, rope: &Rope) {
    if let Some(job) = syn.take_parse_job(rope) {
        assert!(syn.finish_parse(job.run()));
    }
}

/// A random edit of `text` at character boundaries: the old range and the inserted text.
fn random_edit(rng: &mut Rng, text: &str) -> (std::ops::Range<usize>, String) {
    let offsets = char_offsets(text);
    let a = rng.pick(&offsets);
    let b = rng.pick(&offsets);
    let (start, mut end) = (a.min(b), a.max(b));
    if rng.below(3) > 0 {
        // Mostly short deletions.
        end = end.min(start + 6);
        while !text.is_char_boundary(end) {
            end += 1;
        }
    }
    let insert: String = (0..rng.below(3)).map(|_| rng.pick(SYNTAX_PIECES)).collect();
    (start..end, insert)
}

/// `text` with the sorted, disjoint `patch` applied: the new text and the edits, their new
/// ranges in new-text coordinates.
fn splice(
    text: &str,
    patch: &[(std::ops::Range<usize>, String)],
) -> (String, Vec<text::Edit<usize>>) {
    let mut out = String::new();
    let mut edits = Vec::new();
    let mut prev = 0;
    for (range, insert) in patch {
        out.push_str(&text[prev..range.start]);
        let new_start = out.len();
        out.push_str(insert);
        edits.push(text::Edit {
            old: range.clone(),
            new: new_start..out.len(),
        });
        prev = range.end;
    }
    out.push_str(&text[prev..]);
    (out, edits)
}

/// Each grammar on samples and damaged copies of them: the highlights of every line,
/// syntax text objects, expanding and shrinking selections, and the highlights through a
/// sequence of incremental edits (with the tree only shifted, then reparsed, and once with
/// an edit made while a parse job ran).
#[test]
fn syntax_fixtures_are_current() {
    let mut rng = Rng(0xfeed_face_cafe_beef);
    let kinds = [
        SyntaxNodeKind::Function,
        SyntaxNodeKind::Parameter,
        SyntaxNodeKind::Block,
        SyntaxNodeKind::Type,
        SyntaxNodeKind::Statement,
        SyntaxNodeKind::Comment,
    ];
    let mut cases = Vec::new();
    for &(lang, sample) in SYNTAX_SAMPLES {
        for variant in 0..8 {
            let mut text = sample.to_string();
            for _ in 0..variant {
                let (range, insert) = random_edit(&mut rng, &text);
                text.replace_range(range, &insert);
            }
            let rope = Rope::from(text.as_str());
            let mut syn = DocumentSyntax::new(SyntaxOptions::default());
            syn.set_language(Some(lang));
            parse_now(&mut syn, &rope);
            let offsets = char_offsets(&text);

            let objects: Vec<Value> = (0..40)
                .map(|_| {
                    let o = rng.pick(&offsets);
                    let k = rng.below(kinds.len());
                    let around = rng.bool();
                    let r = syn.syntax_object_range(&rope, o, kinds[k], scope(around));
                    json!([o, k, around, r.map(|r| json!([r.start, r.end]))])
                })
                .collect();
            let ranges = |rng: &mut Rng| {
                let a = rng.pick(&offsets);
                let b = rng.pick(&offsets);
                a.min(b)..a.max(b)
            };
            let expands: Vec<Value> = (0..15)
                .map(|_| {
                    let r = ranges(&mut rng);
                    let out = syn.expand_syntax_selection(r.clone());
                    json!([r.start, r.end, out.map(|r| json!([r.start, r.end]))])
                })
                .collect();
            let shrinks: Vec<Value> = (0..15)
                .map(|_| {
                    let r = ranges(&mut rng);
                    let out = syn.shrink_syntax_selection(r.clone());
                    json!([r.start, r.end, out.map(|r| json!([r.start, r.end]))])
                })
                .collect();
            let highlight = highlight_json(&syn, &rope);
            // Viewports: line windows, some past the end.
            let rows = rope.max_point().row + 1;
            let windows: Vec<Value> = (0..6)
                .map(|_| {
                    let start = u32::try_from(rng.below(rows as usize + 2)).unwrap();
                    let end = start + u32::try_from(rng.below(6)).unwrap();
                    json!([start, end, lines_json(&syn, &rope, start, end)])
                })
                .collect();

            // Incremental edits: patch (the tree only shifts), look, reparse, look. In step
            // 1 a job is taken after a first patch and a second lands while it runs; step 2
            // is one patch of two edits.
            let mut steps = Vec::new();
            let mut cur_text = text.clone();
            let mut cur = rope.clone();
            for step in 0..4 {
                let patches = if step == 1 { 2 } else { 1 };
                let mut job = None;
                let mut recorded = Vec::new();
                for p in 0..patches {
                    let mut patch = vec![random_edit(&mut rng, &cur_text)];
                    if step == 2 {
                        // A second edit after the first, in old coordinates.
                        let after = patch[0].0.end;
                        let (range, insert) = random_edit(&mut rng, &cur_text[after..]);
                        patch.push((range.start + after..range.end + after, insert));
                    }
                    let (next_text, edits) = splice(&cur_text, &patch);
                    let next = Rope::from(next_text.as_str());
                    syn.apply_patch(&cur, &next, &edits);
                    recorded.push(Value::Array(
                        patch
                            .iter()
                            .map(|(r, i)| json!([r.start, r.end, i]))
                            .collect(),
                    ));
                    cur_text = next_text;
                    cur = next;
                    if step == 1 && p == 0 {
                        job = Some(
                            syn.take_parse_job(&cur)
                                .expect("a job for the patched text"),
                        );
                    }
                }
                let shifted = highlight_json(&syn, &cur);
                if let Some(job) = job {
                    assert!(syn.finish_parse(job.run()));
                }
                let replayed = highlight_json(&syn, &cur);
                parse_now(&mut syn, &cur);
                steps.push(json!({
                    "patches": recorded,
                    "shifted": shifted,
                    "replayed": replayed,
                    "reparsed": highlight_json(&syn, &cur),
                }));
            }

            cases.push(json!({
                "lang": lang.name(),
                "text": text,
                "highlight": highlight,
                "windows": windows,
                "objects": objects,
                "expands": expands,
                "shrinks": shrinks,
                "steps": steps,
            }));
        }
    }
    check_or_write("core/syntax.jsonl", cases);
}

fn diff_ops_json(ops: &[similar::DiffOp]) -> Value {
    ops.iter()
        .map(|op| {
            let (tag, old, new) = op.as_tag_tuple();
            let tag = format!("{tag:?}").to_lowercase();
            json!([tag, old.start, old.len(), new.start, new.len()])
        })
        .collect()
}

/// Lines from a small set, so that texts share many of them.
const DIFF_LINES: &[&str] = &[
    "a\n",
    "b\n",
    "c\n",
    "fn x() {\n",
    "}\n",
    "\n",
    "a\r\n",
    "b\r",
    "  ok\n",
    "a",
];

fn random_lines(rng: &mut Rng, max: usize) -> Vec<&'static str> {
    (0..rng.below(max + 1))
        .map(|_| rng.pick(DIFF_LINES))
        .collect()
}

/// `old` with lines dropped, added and changed here and there, or something unrelated.
fn mutate_lines(rng: &mut Rng, old: &[&'static str], max: usize) -> Vec<&'static str> {
    if rng.below(6) == 0 {
        return random_lines(rng, max);
    }
    let mut new = old.to_vec();
    for _ in 0..rng.below(6) {
        let at = rng.below(new.len() + 1);
        match rng.below(3) {
            0 if at < new.len() => drop(new.drain(at..(at + 1 + rng.below(3)).min(new.len()))),
            1 if at < new.len() => new[at] = rng.pick(DIFF_LINES),
            _ => {
                for _ in 0..=rng.below(3) {
                    new.insert(at, rng.pick(DIFF_LINES));
                }
            }
        }
    }
    new
}

/// What `similar` (Myers, through its `Compact` and `Replace` hooks) answers for line diffs
/// (`TextDiff::from_lines`, past and below its 100-line switch to interned lines) and for
/// slices (`capture_diff_slices`).
#[test]
fn diff_fixtures_are_current() {
    let mut rng = Rng(0x6469_6666);
    let mut cases = vec![json!({
        "old": "ABCABBA",
        "new": "CBABAC",
        "slices": diff_ops_json(&similar::capture_diff_slices(
            similar::Algorithm::Myers,
            b"ABCABBA",
            b"CBABAC"
        )),
    })];
    for i in 0..400 {
        if i % 2 == 0 {
            let max = if i % 10 == 0 { 160 } else { 24 };
            let old = random_lines(&mut rng, max);
            let new = mutate_lines(&mut rng, &old, max);
            let (old, new) = (old.concat(), new.concat());
            let ops = similar::TextDiff::from_lines(&old, &new).ops().to_vec();
            cases.push(json!({ "old": old, "new": new, "lines": diff_ops_json(&ops) }));
        } else {
            let letters = |rng: &mut Rng| -> String {
                (0..rng.below(20))
                    .map(|_| char::from(b'a' + u8::try_from(rng.below(4)).unwrap()))
                    .collect()
            };
            let old = letters(&mut rng);
            let new = if rng.bool() {
                letters(&mut rng)
            } else {
                let mut s: Vec<u8> = old.clone().into_bytes();
                for _ in 0..rng.below(4) {
                    let at = rng.below(s.len() + 1);
                    if rng.bool() && at < s.len() {
                        s.remove(at);
                    } else {
                        s.insert(at, b'a' + u8::try_from(rng.below(4)).unwrap());
                    }
                }
                String::from_utf8(s).unwrap()
            };
            let ops = similar::capture_diff_slices(
                similar::Algorithm::Myers,
                old.as_bytes(),
                new.as_bytes(),
            );
            cases.push(json!({ "old": old, "new": new, "slices": diff_ops_json(&ops) }));
        }
    }
    check_or_write("core/diff.jsonl", cases);
}

/// The document's state after a step; `text`, `disk` and `regs` only when they changed
/// since `prev` (the last state with each).
fn doc_state(
    doc: &Document,
    ctx: &ViewContext,
    regs: &RegisterBank,
    prev: &mut [Value; 3],
) -> Value {
    let sel = doc.selections_for(ctx);
    let sels: Vec<Value> = sel
        .ranges()
        .iter()
        .map(|r| json!([r.anchor, r.head, r.goal_column]))
        .collect();
    let registers: Vec<Value> = ['"', 'a', 'b', '0', '/']
        .into_iter()
        .map(|reg| {
            regs.get(reg).map_or(
                Value::Null,
                |v| json!({ "values": v.values, "linewise": v.linewise }),
            )
        })
        .collect();
    let mut state = json!({
        "sels": sels,
        "primary": sel.primary_index(),
        "mode": format!("{:?}", ctx.mode()),
        "dirty": doc.is_dirty(),
        "ext": [doc.external_undo_depth(), doc.external_redo_depth(), doc.last_external_tx_id()],
        "deferred": doc.has_deferred_ops(),
    });
    let current = [
        json!(doc.text()),
        json!(doc.disk_text()),
        Value::Array(registers),
    ];
    for ((name, now), last) in ["text", "disk", "regs"].into_iter().zip(current).zip(prev) {
        if now != *last {
            state[name] = now.clone();
            *last = now;
        }
    }
    state
}

/// `text` with whole lines dropped, replaced and added at random, or something unrelated.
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

/// The document driven as the server drives it (a view and a register bank of its own)
/// through each dialect, with outside rewrites, disk writes, saves, raw outside edits and
/// each actor's undo and redo mixed in; the whole state after every step. Some cases have a
/// language, so syntax objects and the tree's edits come into play.
#[test]
fn document_fixtures_are_current() {
    let mut rng = Rng(0x646f_6375_6d65_6e74);
    let cases = (0..120).map(|i| {
        let kind = if i % 2 == 0 {
            DialectKind::Helix
        } else {
            DialectKind::Vim
        };
        let initial = if rng.below(3) == 0 {
            rng.pick(SYNTAX_SAMPLES).1.to_owned()
        } else {
            random_text(&mut rng)
        };
        let mut doc = Document::new(initial.clone());
        let language = match rng.below(4) {
            0 => Some(LanguageId::Rust),
            1 => Some(LanguageId::Lua),
            _ => None,
        };
        doc.set_language(language);
        doc.parse_syntax_now();
        let tab = if rng.below(3) == 0 {
            let width = rng.pick(&[0u8, 1, 2, 3, 8, 40]);
            let spaces = rng.bool();
            doc.set_tab_config(width, spaces);
            json!([width, spaces])
        } else {
            Value::Null
        };
        let mut dialect = create_dialect(kind);
        let mut ctx = doc.new_view_context();
        let mut regs = RegisterBank::new();
        let mut stale = doc.snapshot().clone();
        let mut steps = Vec::new();
        let mut prev = [json!(initial), json!(initial), Value::Null];
        for _ in 0..40 {
            let (step, result) = match rng.below(30) {
                0..=19 => {
                    let keys = if rng.below(3) == 0 {
                        sequence_keys(rng.pick(DIALECT_SEQUENCES))
                    } else {
                        (0..=rng.below(3)).map(|_| random_key(&mut rng)).collect()
                    };
                    for &key in &keys {
                        let cmds = dialect.on_key(key);
                        doc.execute_all_for(&mut ctx, &mut regs, cmds);
                    }
                    (
                        json!({ "keys": serde_json::to_value(&keys).unwrap() }),
                        Value::Null,
                    )
                }
                20 => {
                    let new = rewrite_lines(&mut rng, &stale.text());
                    let tx = doc.apply_external_text_diff(&stale, &new);
                    (json!({ "diff": new }), json!(tx))
                }
                21 => {
                    let new = rewrite_lines(&mut rng, &doc.disk_text());
                    let tx = doc.apply_external_disk_write(&new);
                    (json!({ "disk": new }), json!(tx))
                }
                22 => {
                    doc.reset_disk_snapshot_to_buffer();
                    (json!({ "save": true }), Value::Null)
                }
                23 | 24 => {
                    let actor = if rng.bool() {
                        Actor::Human
                    } else {
                        Actor::External
                    };
                    let undo = rng.below(3) != 0;
                    let done = if undo {
                        doc.undo_actor_for(&mut ctx, actor)
                    } else {
                        doc.redo_actor_for(&mut ctx, actor)
                    };
                    (
                        json!({ "undo": undo, "actor": format!("{actor:?}") }),
                        json!(done),
                    )
                }
                25 => {
                    stale = doc.snapshot().clone();
                    (json!({ "stale": true }), Value::Null)
                }
                26 => {
                    let len = stale.len();
                    let edits: Vec<(std::ops::Range<usize>, String)> = (0..=rng.below(2))
                        .map(|_| {
                            let a = rng.below(len + 2);
                            let b = if rng.below(4) == 0 {
                                a
                            } else {
                                rng.below(len + 2)
                            };
                            let (a, b) = if rng.below(8) == 0 {
                                (a, b)
                            } else {
                                (a.min(b), a.max(b))
                            };
                            let t = if rng.bool() {
                                String::new()
                            } else {
                                rng.pick(PIECES).to_owned()
                            };
                            (a..b, t)
                        })
                        .collect();
                    let result = match doc.apply_external_edits(&stale, edits.clone()) {
                        Ok(tx) => json!(tx),
                        Err(_) => json!("err"),
                    };
                    let edits: Vec<Value> = edits
                        .iter()
                        .map(|(r, t)| json!([r.start, r.end, t]))
                        .collect();
                    (json!({ "edits": edits }), result)
                }
                27 => {
                    let pattern = rng.pick(&["a", "xyz", "日本", "\n", "é", "", "fn"]);
                    regs.set_search_pattern(pattern);
                    (json!({ "search": pattern }), Value::Null)
                }
                28 => {
                    doc.close_view_context(&mut ctx);
                    ctx = doc.new_view_context();
                    (json!({ "reopen": true }), Value::Null)
                }
                _ => {
                    let offset = rng.below(doc.len() + 3);
                    doc.set_cursor_for(&mut ctx, offset);
                    (json!({ "cursor": offset }), Value::Null)
                }
            };
            doc.parse_syntax_now();
            steps.push(
                json!({ "step": step, "result": result, "state": doc_state(&doc, &ctx, &regs, &mut prev) }),
            );
        }
        let lines = doc.rope().max_point().row + 1;
        let highlight: Vec<Value> = doc
            .highlight_lines(0, lines)
            .iter()
            .map(|line| {
                line.iter()
                    .map(|s| json!([s.start_byte, s.end_byte, kind_name(s.kind)]))
                    .collect()
            })
            .collect();
        json!({
            "dialect": format!("{kind:?}"),
            "text": initial,
            "language": language.map(|l| format!("{l:?}")),
            "tab": tab,
            "steps": steps,
            "highlight": highlight,
        })
    });
    check_or_write("core/document.jsonl", cases);
}
