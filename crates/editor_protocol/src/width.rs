//! Unicode grapheme display-cell width calculation and terminal sanitization.
//!
//! Shared as the single source of truth across `editor_core` (vertical goal columns),
//! `editor_server` (soft-wrapped viewport scrolling), `editor_tui` (cell layout),
//! and `VirtualTerminal` (ANSI cell simulation) so cursor coordinates never drift.

use std::borrow::Cow;
use unicode_segmentation::UnicodeSegmentation;

/// Standard terminal tab stop interval used across core, server, and TUI.
pub const TAB_WIDTH: u32 = 4;

const SPACES: &str = "                ";

/// Computes the display-cell advance for a `\t` at 0-based `col` with `tab_size`.
#[inline]
pub fn tab_width_at(col: u32, tab_size: u32) -> u32 {
    let ts = tab_size.max(1);
    ts - (col % ts)
}

/// Returns `true` if `ch` has zero intrinsic cell width (combining marks, joiners,
/// variation selectors, bidi controls, emoji skin-tone modifiers).
#[inline]
pub fn is_zero_width_scalar(ch: char) -> bool {
    matches!(
        ch,
        '\u{00AD}'
            | '\u{0300}'..='\u{036F}'
            | '\u{1AB0}'..='\u{1AFF}'
            | '\u{1DC0}'..='\u{1DFF}'
            | '\u{200B}'..='\u{200F}'
            | '\u{202A}'..='\u{202E}'
            | '\u{2060}'..='\u{206F}'
            | '\u{20D0}'..='\u{20FF}'
            | '\u{FE00}'..='\u{FE0F}'
            | '\u{FE20}'..='\u{FE2F}'
            | '\u{FEFF}'
            | '\u{1F3FB}'..='\u{1F3FF}'
            | '\u{E0100}'..='\u{E01EF}'
    )
}

#[inline]
fn is_east_asian_wide(ch: char) -> bool {
    matches!(
        ch,
        '\u{1100}'..='\u{115F}'
            | '\u{2329}'..='\u{232A}'
            | '\u{2E80}'..='\u{303E}'
            | '\u{3040}'..='\u{33BF}'
            | '\u{3400}'..='\u{4DBF}'
            | '\u{4E00}'..='\u{A4CF}'
            | '\u{A960}'..='\u{A97C}'
            | '\u{AC00}'..='\u{D7A3}'
            | '\u{F900}'..='\u{FAFF}'
            | '\u{FE10}'..='\u{FE19}'
            | '\u{FE30}'..='\u{FE6F}'
            | '\u{FF01}'..='\u{FF60}'
            | '\u{FFE0}'..='\u{FFE6}'
            | '\u{1B000}'..='\u{1B12F}'
            | '\u{1F200}'..='\u{1F251}'
            | '\u{20000}'..='\u{2FFFD}'
            | '\u{30000}'..='\u{3FFFD}'
    )
}

#[inline]
fn is_emoji_presentation_default(ch: char) -> bool {
    matches!(
        ch,
        '\u{231A}'..='\u{231B}'
            | '\u{23E9}'..='\u{23F3}'
            | '\u{23F8}'..='\u{23FA}'
            | '\u{25FD}'..='\u{25FE}'
            | '\u{2614}'..='\u{2615}'
            | '\u{2648}'..='\u{2653}'
            | '\u{267F}'
            | '\u{2693}'
            | '\u{26A1}'
            | '\u{26AA}'..='\u{26AB}'
            | '\u{26BD}'..='\u{26BE}'
            | '\u{26C4}'..='\u{26C5}'
            | '\u{26CE}'
            | '\u{26D4}'
            | '\u{26EA}'
            | '\u{26F2}'..='\u{26F3}'
            | '\u{26F5}'
            | '\u{26FA}'
            | '\u{26FD}'
            | '\u{2705}'
            | '\u{270A}'..='\u{270B}'
            | '\u{2728}'
            | '\u{274C}'
            | '\u{274E}'
            | '\u{2753}'..='\u{2755}'
            | '\u{2757}'
            | '\u{2795}'..='\u{2797}'
            | '\u{27B0}'
            | '\u{27BF}'
            | '\u{2B1B}'..='\u{2B1C}'
            | '\u{2B50}'
            | '\u{2B55}'
            | '\u{1F004}'
            | '\u{1F0CF}'
            | '\u{1F18E}'
            | '\u{1F191}'..='\u{1F19A}'
            | '\u{1F201}'..='\u{1F251}'
            | '\u{1F300}'..='\u{1F9FF}'
            | '\u{1FA70}'..='\u{1FAFF}'
    )
}

/// Sanitizes an extended grapheme cluster for safe terminal rendering at 0-based `col`,
/// returning `(rendered_text, cell_width)`.
///
/// - Tabs expand to spaces up to the next `tab_size` stop.
/// - Line endings (`\n`, `\r`, `\r\n`) return `("", 0)`.
/// - Control characters (C0/C1/DEL) and standalone zero-width graphemes become `"\u{FFFD}"` (width 1),
///   preventing escape-sequence injection and ensuring every in-line grapheme occupies `>= 1` cell.
pub fn sanitize_grapheme_for_display(
    grapheme: &str,
    col: u32,
    tab_size: u32,
) -> (Cow<'_, str>, u8) {
    if grapheme == "\t" {
        let w = tab_width_at(col, tab_size).min(SPACES.len() as u32) as usize;
        return (Cow::Borrowed(&SPACES[..w]), w as u8);
    }
    if matches!(grapheme, "\n" | "\r" | "\r\n" | "") {
        return (Cow::Borrowed(""), 0);
    }

    let bytes = grapheme.as_bytes();
    if bytes.len() == 1 {
        let b = bytes[0];
        if (0x20..=0x7E).contains(&b) {
            return (Cow::Borrowed(grapheme), 1);
        }
        return (Cow::Borrowed("\u{FFFD}"), 1);
    }

    if grapheme.chars().any(char::is_control) {
        return (Cow::Borrowed("\u{FFFD}"), 1);
    }

    let first_base = grapheme.chars().find(|&c| !is_zero_width_scalar(c));
    let Some(base) = first_base else {
        return (Cow::Borrowed("\u{FFFD}"), 1);
    };

    let width = if grapheme.contains('\u{FE0F}')
        || grapheme
            .chars()
            .any(|c| ('\u{1F1E6}'..='\u{1F1FF}').contains(&c))
    {
        2
    } else if grapheme.contains('\u{FE0E}') {
        if is_east_asian_wide(base) { 2 } else { 1 }
    } else if is_east_asian_wide(base) || is_emoji_presentation_default(base) {
        2
    } else {
        1
    };

    (Cow::Borrowed(grapheme), width)
}

/// Returns the terminal display-cell width of a single extended grapheme cluster at 0-based
/// `col` using `tab_size` tab stops.
#[inline]
pub fn grapheme_display_width_with_tab(grapheme: &str, col: u32, tab_size: u32) -> u32 {
    u32::from(sanitize_grapheme_for_display(grapheme, col, tab_size).1)
}

/// Returns the terminal display-cell width of a single extended grapheme cluster at 0-based `col`.
#[inline]
pub fn grapheme_display_width(grapheme: &str, col: u32) -> u32 {
    grapheme_display_width_with_tab(grapheme, col, TAB_WIDTH)
}

/// Returns the total terminal display-cell width of `s` starting at column 0 using `tab_size`.
pub fn str_display_width_with_tab(s: &str, tab_size: u32) -> u32 {
    let mut col = 0u32;
    for g in UnicodeSegmentation::graphemes(s, true) {
        col = col.saturating_add(grapheme_display_width_with_tab(g, col, tab_size));
    }
    col
}

/// Returns the total terminal display-cell width of `s` starting at column 0.
pub fn str_display_width(s: &str) -> u32 {
    str_display_width_with_tab(s, TAB_WIDTH)
}

/// Iterates over extended grapheme clusters in `s`.
#[inline]
pub fn grapheme_clusters(s: &str) -> impl Iterator<Item = &str> {
    UnicodeSegmentation::graphemes(s, true)
}
