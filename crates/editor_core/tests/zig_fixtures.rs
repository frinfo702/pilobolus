//! Writes the fixtures under `zig/testdata/` that the Zig port of `editor_core` replays: what
//! the Rust code returns for the same inputs. Each test fails when its file is stale;
//! regenerate with `UPDATE_FIXTURES=1 cargo test -p editor_core --test zig_fixtures`.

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
