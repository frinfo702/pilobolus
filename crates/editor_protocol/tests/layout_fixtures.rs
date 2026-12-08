//! Width and soft-wrap fixtures for the Zig port (see `zig/README.md`).
//!
//! The Zig `width` and `layout` modules replay these and must agree cell for cell: the
//! server wraps lines with this code and the client draws them, so the two can never
//! disagree about where a cursor is. Run with `UPDATE_FIXTURES=1` to rewrite them.

use editor_protocol::{
    byte_col_to_visual_pos_with_tab, grapheme_clusters, gutter_width_for,
    sanitize_grapheme_for_display, str_display_width_with_tab, text_area_width_for,
    wrap_line_with_tab,
};
use serde_json::{Value, json};

mod common;

/// Lines that exercise every branch of the width rules and the wrapper.
const LINES: &[&str] = &[
    "",
    "abc",
    "a\tb\t\tc",
    "\t",
    "日本語のテキスト",
    "aあいうえお",
    "👩‍💻🦀🇯🇵🇺🇸🇫",
    "e\u{301}\u{301} x\u{20e3}",
    "\u{301}a",
    "\u{1}\u{7f}\u{85}\u{9b}[1m",
    "a\rb",
    "\u{200b}\u{feff}\u{ad}x",
    "☺\u{fe0e}☺\u{fe0f}♥#\u{fe0f}\u{20e3}",
    "\u{1100}\u{1161}\u{11a8}각",
    "क्षि नमस्ते",
    "ｆｕｌｌ ﾊﾝｶｸ",
    "\u{1f3fb}\u{1f44d}\u{1f3fd}",
    "a\u{e0100}b",
];

const TEXT_WIDTHS: &[u16] = &[1, 2, 3, 5, 8, 80];
const TAB_SIZES: &[u32] = &[1, 3, 4, 8, 16];

fn wrap_case(line: &str, text_width: u16, tab_size: u32) -> Value {
    let rows: Vec<Value> = wrap_line_with_tab(line, text_width, tab_size)
        .iter()
        .map(|row| {
            let cells: Vec<Value> = row
                .cells
                .iter()
                .map(|c| json!([c.byte_start, c.byte_end, c.col, c.width, c.display]))
                .collect();
            json!([
                row.byte_start,
                row.byte_end,
                row.has_eol_slot,
                row.eol_col,
                cells
            ])
        })
        .collect();
    // One past the end too: positions clamp to the line length.
    let positions: Vec<Value> = (0..=line.len() as u32 + 1)
        .map(|b| {
            let (row, col) = byte_col_to_visual_pos_with_tab(line, b, text_width, tab_size);
            json!([row, col])
        })
        .collect();
    json!({
        "line": line,
        "text_width": text_width,
        "tab_size": tab_size,
        "rows": rows,
        "positions": positions,
    })
}

fn layout_fixture() -> String {
    let mut out = String::new();
    let mut push = |v: Value| {
        out.push_str(&v.to_string());
        out.push('\n');
    };
    for line in LINES {
        for &w in TEXT_WIDTHS {
            for &t in TAB_SIZES {
                push(wrap_case(line, w, t));
            }
        }
    }
    // Wide rows, where the clamp of a wrapped tab used to wrap at 256.
    let long = format!("{}\t{}\tあ", "a".repeat(255), "b".repeat(250));
    for &w in &[255u16, 256, 257, 300] {
        push(wrap_case(&long, w, 3));
    }
    out
}

fn width_fixture() -> String {
    let mut out = String::new();
    let mut push = |v: Value| {
        out.push_str(&v.to_string());
        out.push('\n');
    };

    // Every scalar on its own at column 0, as runs of equal results:
    // [first, last, width, replaced by U+FFFD].
    let mut runs: Vec<(u32, u32, u8, bool)> = Vec::new();
    for ch in (0..=0x10FFFFu32).filter_map(char::from_u32) {
        let mut buf = [0u8; 4];
        let s = ch.encode_utf8(&mut buf);
        let (display, width) = sanitize_grapheme_for_display(s, 0, 4);
        let replaced = display == "\u{FFFD}" && ch != '\u{FFFD}';
        let cp = u32::from(ch);
        match runs.last_mut() {
            Some(r) if r.1 + 1 == cp && r.2 == width && r.3 == replaced => r.1 = cp,
            // Surrogates are not scalars; a run spans the gap when the results agree.
            Some(r) if cp == 0xE000 && r.1 == 0xD7FF && r.2 == width && r.3 == replaced => {
                r.1 = cp;
            }
            _ => runs.push((cp, cp, width, replaced)),
        }
    }
    push(json!({ "scalars": runs }));

    // Whole lines at each tab size: every cluster with its column, rendering and width.
    for line in LINES {
        for &t in TAB_SIZES {
            let mut col = 0u32;
            let clusters: Vec<Value> = grapheme_clusters(line)
                .map(|g| {
                    let (display, width) = sanitize_grapheme_for_display(g, col, t);
                    let v = json!([g, col, display, width]);
                    col += u32::from(width);
                    v
                })
                .collect();
            push(json!({
                "line": line,
                "tab_size": t,
                "clusters": clusters,
                "width": str_display_width_with_tab(line, t),
            }));
        }
    }

    // Gutter and text-area widths: [total_lines, viewport_width, line_numbers, gutter, text].
    let mut gutters = Vec::new();
    for &lines in &[0u32, 1, 9, 10, 99, 100, 99_999, u32::MAX] {
        for &vw in &[0u16, 1, 2, 3, 4, 5, 6, 12, 80, u16::MAX] {
            for numbers in [false, true] {
                gutters.push(json!([
                    lines,
                    vw,
                    numbers,
                    gutter_width_for(lines, vw, numbers),
                    text_area_width_for(lines, vw, numbers),
                ]));
            }
        }
    }
    push(json!({ "gutters": gutters }));
    out
}

#[test]
fn layout_fixtures_are_current() {
    common::assert_current(
        "layout_fixtures",
        [
            common::check_or_update("width.jsonl", &width_fixture()),
            common::check_or_update("layout.jsonl", &layout_fixture()),
        ],
    );
}
