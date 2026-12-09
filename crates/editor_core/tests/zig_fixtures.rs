//! Writes the fixtures under `zig/testdata/` that the Zig port of `editor_core` replays: what
//! the Rust code returns for the same inputs. Each test fails when its file is stale;
//! regenerate with `UPDATE_FIXTURES=1 cargo test -p editor_core --test zig_fixtures`.

use editor_core::grapheme::*;
use editor_core::{
    DialectKind, Direction, KeyCode, KeyEvent, Mode, Modifiers, SelectionRange, SelectionSet,
    TextObjectScope, VimMotionOp, VimWordTarget, WordKind, create_dialect,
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
        // Random keys, with multi-key commands spliced in so operators, text objects,
        // prefixes and repeats are reached often.
        const SEQUENCES: &[&str] = &[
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
        let mut keys: Vec<KeyEvent> = Vec::new();
        while keys.len() < 60 {
            if rng.below(3) == 0 {
                keys.extend(sequence_keys(rng.pick(SEQUENCES)));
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
