//! Grapheme cluster, word, bracket, and text-object boundary primitives over [`rope::Rope`].
//!
//! All offsets in `editor_core` are UTF-8 byte offsets aligned to extended grapheme cluster
//! boundaries. Fast paths avoid heap allocation for ASCII text while falling back to
//! `unicode_segmentation::GraphemeCursor` for multi-byte sequences, combining marks, and ZWJ emoji.

use crate::command::{Direction, TextObjectScope, VimMotionOp, VimWordTarget, WordKind};
use editor_protocol::{TAB_WIDTH, grapheme_display_width_with_tab};
use rope::{Point, Rope};
use sum_tree::Bias;
use unicode_segmentation::{GraphemeCursor, GraphemeIncomplete};

/// Character category used by word motions and word text objects.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum CharClass {
    LineBreak,
    Whitespace,
    Word,
    Punctuation,
}

#[inline]
pub fn char_is_line_ending(ch: char) -> bool {
    matches!(
        ch,
        '\n' | '\r' | '\u{000B}' | '\u{000C}' | '\u{0085}' | '\u{2028}' | '\u{2029}'
    )
}

#[inline]
pub fn categorize_char(ch: char) -> CharClass {
    if char_is_line_ending(ch) {
        CharClass::LineBreak
    } else if ch.is_whitespace() {
        CharClass::Whitespace
    } else if ch.is_alphanumeric() || ch == '_' {
        CharClass::Word
    } else {
        CharClass::Punctuation
    }
}

/// Returns the byte offset of the next extended grapheme cluster boundary strictly after `offset`
/// (or `rope.len()` if already at the end).
pub fn next_grapheme_boundary(rope: &Rope, offset: usize) -> usize {
    let len = rope.len();
    if offset >= len {
        return len;
    }
    let offset = rope.clip_offset(offset, Bias::Left);

    // ASCII fast path: two consecutive ASCII bytes that aren't CRLF are always a boundary.
    if let Some((b0, b1)) = two_bytes_at(rope, offset)
        && b0 < 0x80
        && !(b0 == b'\r' && b1 == Some(b'\n'))
        && b1.is_none_or(|b| b < 0x80)
    {
        return offset + 1;
    }

    let mut cursor = GraphemeCursor::new(offset, len, true);
    let mut chunks = rope.chunks_in_range(offset..len);
    let mut chunk_start = offset;
    let mut current_chunk = chunks.next().unwrap_or("");

    loop {
        match cursor.next_boundary(current_chunk, chunk_start) {
            Ok(Some(pos)) => return pos,
            Ok(None) => return len,
            Err(GraphemeIncomplete::NextChunk) => {
                chunk_start += current_chunk.len();
                current_chunk = match chunks.next() {
                    Some(c) => c,
                    None => return len,
                };
            }
            Err(GraphemeIncomplete::PreContext(ctx_end)) => {
                provide_pre_context(&mut cursor, rope, ctx_end);
            }
            Err(_) => {
                // Fallback: advance by one UTF-8 scalar if offset was misaligned.
                let ch_len = rope.chars_at(offset).next().map_or(0, char::len_utf8);
                return (offset + ch_len).min(len);
            }
        }
    }
}

/// Returns the byte offset of the previous extended grapheme cluster boundary strictly before
/// `offset` (or `0` if already at `0`).
pub fn prev_grapheme_boundary(rope: &Rope, offset: usize) -> usize {
    if offset == 0 {
        return 0;
    }
    let offset = rope.clip_offset(offset.min(rope.len()), Bias::Right);
    if offset == 0 {
        return 0;
    }

    // ASCII fast path: if the byte before and the byte at offset are ASCII (and not CRLF), step 1.
    if let Some((prev_b, prev2_b)) = prev_two_bytes_at(rope, offset)
        && prev_b < 0x80
        && prev2_b.is_none_or(|b| b < 0x80 && !(b == b'\r' && prev_b == b'\n'))
    {
        return offset - 1;
    }

    let len = rope.len();
    let mut cursor = GraphemeCursor::new(offset, len, true);
    let mut rev_chunks = rope.reversed_chunks_in_range(0..offset);
    let mut chunk_end = offset;
    let mut current_chunk = rev_chunks.next().unwrap_or("");

    loop {
        let chunk_start = chunk_end - current_chunk.len();
        match cursor.prev_boundary(current_chunk, chunk_start) {
            Ok(Some(pos)) => return pos,
            Ok(None) => return 0,
            Err(GraphemeIncomplete::PrevChunk) => {
                chunk_end = chunk_start;
                current_chunk = match rev_chunks.next() {
                    Some(c) => c,
                    None => return 0,
                };
            }
            Err(GraphemeIncomplete::PreContext(ctx_end)) => {
                provide_pre_context(&mut cursor, rope, ctx_end);
            }
            Err(_) => {
                let ch_len = rope
                    .reversed_chars_at(offset)
                    .next()
                    .map_or(0, char::len_utf8);
                return offset.saturating_sub(ch_len);
            }
        }
    }
}

fn provide_pre_context(cursor: &mut GraphemeCursor, rope: &Rope, ctx_end: usize) {
    let mut rev = rope.reversed_chunks_in_range(0..ctx_end);
    let chunk = rev.next().unwrap_or("");
    cursor.provide_context(chunk, ctx_end - chunk.len());
}

fn two_bytes_at(rope: &Rope, offset: usize) -> Option<(u8, Option<u8>)> {
    let end = (offset + 2).min(rope.len());
    let mut bytes = rope.bytes_in_range(offset..end).flatten().copied();
    let b0 = bytes.next()?;
    let b1 = bytes.next();
    Some((b0, b1))
}

/// The byte before `offset` and the one before it. Reads forward: `reversed_bytes_in_range`
/// yields chunks last-first but each chunk's bytes in order, so flattening it would swap two
/// bytes that share a chunk.
fn prev_two_bytes_at(rope: &Rope, offset: usize) -> Option<(u8, Option<u8>)> {
    let start = offset.saturating_sub(2);
    let mut prev = None;
    let mut prev2 = None;
    for &b in rope.bytes_in_range(start..offset).flatten() {
        prev2 = prev;
        prev = Some(b);
    }
    Some((prev?, prev2))
}

pub fn nth_next_grapheme_boundary(rope: &Rope, mut offset: usize, count: usize) -> usize {
    for _ in 0..count {
        let next = next_grapheme_boundary(rope, offset);
        if next == offset {
            break;
        }
        offset = next;
    }
    offset
}

pub fn nth_prev_grapheme_boundary(rope: &Rope, mut offset: usize, count: usize) -> usize {
    for _ in 0..count {
        let prev = prev_grapheme_boundary(rope, offset);
        if prev == offset {
            break;
        }
        offset = prev;
    }
    offset
}

pub fn ensure_grapheme_boundary_prev(rope: &Rope, offset: usize) -> usize {
    let offset = rope.clip_offset(offset.min(rope.len()), Bias::Left);
    if offset == 0 || offset == rope.len() {
        return offset;
    }
    let prev = prev_grapheme_boundary(rope, offset);
    let next = next_grapheme_boundary(rope, prev);
    if next == offset { offset } else { prev }
}

pub fn ensure_grapheme_boundary_next(rope: &Rope, offset: usize) -> usize {
    let offset = rope.clip_offset(offset.min(rope.len()), Bias::Right);
    if offset == 0 || offset == rope.len() {
        return offset;
    }
    let prev = prev_grapheme_boundary(rope, offset);
    let next = next_grapheme_boundary(rope, prev);
    if next == offset { offset } else { next }
}

/// Returns the byte range of the line at `row` excluding its trailing `\n`.
pub fn line_content_range(rope: &Rope, row: u32) -> (usize, usize) {
    let row = row.min(rope.max_point().row);
    let start = rope.point_to_offset(Point::new(row, 0));
    let len = rope.line_len(row) as usize;
    (start, start + len)
}

/// Returns the column of `offset` within its line, counted in extended grapheme clusters.
pub fn grapheme_column(rope: &Rope, offset: usize) -> u32 {
    let line_start = offset - rope.offset_to_point(offset).column as usize;
    let mut col = 0;
    let mut pos = line_start;
    while pos < offset {
        pos = next_grapheme_boundary(rope, pos);
        col += 1;
    }
    col
}

/// Returns the byte offset `col` grapheme clusters into line `row`, or `None` if the line
/// is shorter than that. `col` equal to the line's grapheme count yields the line end.
pub fn offset_at_grapheme_column(rope: &Rope, row: u32, col: u32) -> Option<usize> {
    let (mut pos, end) = line_content_range(rope, row);
    for _ in 0..col {
        if pos >= end {
            return None;
        }
        pos = next_grapheme_boundary(rope, pos);
    }
    Some(pos)
}

fn grapheme_width_at_range(
    rope: &Rope,
    range: std::ops::Range<usize>,
    col: u32,
    tab_size: u32,
    scratch: &mut String,
) -> u32 {
    let mut chunks = rope.chunks_in_range(range);
    let first = chunks.next().unwrap_or("");
    if let Some(second) = chunks.next() {
        scratch.clear();
        scratch.push_str(first);
        scratch.push_str(second);
        for rest in chunks {
            scratch.push_str(rest);
        }
        grapheme_display_width_with_tab(scratch, col, tab_size)
    } else {
        grapheme_display_width_with_tab(first, col, tab_size)
    }
}

/// Returns the terminal display-cell column of `offset` within its line using `tab_size`.
pub fn display_column_with_tab(rope: &Rope, offset: usize, tab_size: u32) -> u32 {
    let line_start = offset - rope.offset_to_point(offset).column as usize;
    let mut col = 0u32;
    let mut pos = line_start;
    let mut scratch = String::new();
    while pos < offset {
        let next = next_grapheme_boundary(rope, pos).min(offset);
        let w = grapheme_width_at_range(rope, pos..next, col, tab_size, &mut scratch);
        col = col.saturating_add(w);
        pos = next;
    }
    col
}

/// Returns the terminal display-cell column of `offset` within its line.
pub fn display_column(rope: &Rope, offset: usize) -> u32 {
    display_column_with_tab(rope, offset, TAB_WIDTH)
}

/// Returns the byte offset on `row` whose grapheme covers display-cell `target_col` with
/// `tab_size`, returning `Some(line_end)` when `target_col` equals the line's total display width,
/// or `None` when the line is strictly narrower than `target_col`.
pub fn offset_at_display_column_covering_with_tab(
    rope: &Rope,
    row: u32,
    target_col: u32,
    tab_size: u32,
) -> Option<usize> {
    let (mut pos, end) = line_content_range(rope, row);
    let mut col = 0u32;
    let mut scratch = String::new();
    while pos < end {
        let next = next_grapheme_boundary(rope, pos).min(end);
        let w = grapheme_width_at_range(rope, pos..next, col, tab_size, &mut scratch);
        if target_col < col.saturating_add(w) {
            return Some(pos);
        }
        col = col.saturating_add(w);
        pos = next;
    }
    if target_col == col { Some(end) } else { None }
}

/// Returns the byte offset on `row` whose grapheme covers display-cell `target_col`,
/// returning `Some(line_end)` when `target_col` equals the line's total display width,
/// or `None` when the line is strictly narrower than `target_col`.
pub fn offset_at_display_column_covering(rope: &Rope, row: u32, target_col: u32) -> Option<usize> {
    offset_at_display_column_covering_with_tab(rope, row, target_col, TAB_WIDTH)
}

/// Target mode for Helix-style word movement.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum WordMotion {
    NextStart(WordKind),
    NextEnd(WordKind),
    PrevStart(WordKind),
    PrevEnd(WordKind),
}

impl WordMotion {
    fn is_prev(self) -> bool {
        matches!(self, Self::PrevStart(_) | Self::PrevEnd(_))
    }

    fn kind(self) -> WordKind {
        match self {
            Self::NextStart(k) | Self::NextEnd(k) | Self::PrevStart(k) | Self::PrevEnd(k) => k,
        }
    }
}

fn is_boundary(kind: WordKind, a: char, b: char) -> bool {
    match kind {
        WordKind::Word => categorize_char(a) != categorize_char(b),
        WordKind::LongWord => match (categorize_char(a), categorize_char(b)) {
            (CharClass::Word, CharClass::Punctuation)
            | (CharClass::Punctuation, CharClass::Word) => false,
            (ca, cb) => ca != cb,
        },
    }
}

fn reached_word_target(motion: WordMotion, prev_ch: char, next_ch: char) -> bool {
    let kind = motion.kind();
    if !is_boundary(kind, prev_ch, next_ch) {
        return false;
    }
    match motion {
        WordMotion::NextStart(_) | WordMotion::PrevEnd(_) => {
            char_is_line_ending(next_ch) || !next_ch.is_whitespace()
        }
        WordMotion::NextEnd(_) | WordMotion::PrevStart(_) => {
            !prev_ch.is_whitespace() || char_is_line_ending(next_ch)
        }
    }
}

/// Computes the `(anchor, head)` byte range produced by a Helix word motion (`w`/`W`/`e`/`E`/`b`/`B`).
pub fn word_move_step(
    rope: &Rope,
    origin_anchor: usize,
    origin_head: usize,
    count: usize,
    motion: WordMotion,
) -> (usize, usize) {
    let is_prev = motion.is_prev();
    let len = rope.len();
    if (is_prev && origin_head == 0) || (!is_prev && origin_head == len) {
        return (origin_anchor, origin_head);
    }

    let (mut anchor, mut head) = if is_prev {
        if origin_anchor < origin_head {
            (origin_head, prev_grapheme_boundary(rope, origin_head))
        } else {
            (next_grapheme_boundary(rope, origin_head), origin_head)
        }
    } else if origin_anchor < origin_head {
        (prev_grapheme_boundary(rope, origin_head), origin_head)
    } else {
        (origin_head, next_grapheme_boundary(rope, origin_head))
    };

    for _ in 0..count {
        let (next_a, next_h) = step_single_word(rope, anchor, head, motion);
        if next_a == anchor && next_h == head {
            break;
        }
        anchor = next_a;
        head = next_h;
    }

    (anchor, head)
}

fn step_single_word(
    rope: &Rope,
    mut anchor: usize,
    mut head: usize,
    motion: WordMotion,
) -> (usize, usize) {
    if motion.is_prev() {
        let mut prev_ch = rope.chars_at(head).next();
        let mut chars = rope.reversed_chars_at(head).peekable();

        // Skip initial line endings.
        while let Some(&ch) = chars.peek() {
            if char_is_line_ending(ch) {
                chars.next();
                prev_ch = Some(ch);
                head -= ch.len_utf8();
            } else {
                break;
            }
        }
        if prev_ch.is_some_and(char_is_line_ending) {
            anchor = head;
        }

        let head_start = head;
        for next_ch in chars {
            if prev_ch.is_none_or(|p| reached_word_target(motion, p, next_ch)) {
                if head == head_start {
                    anchor = head;
                } else {
                    break;
                }
            }
            prev_ch = Some(next_ch);
            head -= next_ch.len_utf8();
        }
    } else {
        let mut prev_ch = rope.reversed_chars_at(head).next();
        let mut chars = rope.chars_at(head).peekable();

        // Skip initial line endings.
        while let Some(&ch) = chars.peek() {
            if char_is_line_ending(ch) {
                chars.next();
                prev_ch = Some(ch);
                head += ch.len_utf8();
            } else {
                break;
            }
        }
        if prev_ch.is_some_and(char_is_line_ending) {
            anchor = head;
        }

        let head_start = head;
        for next_ch in chars {
            if prev_ch.is_none_or(|p| reached_word_target(motion, p, next_ch)) {
                if head == head_start {
                    anchor = head;
                } else {
                    break;
                }
            }
            prev_ch = Some(next_ch);
            head += next_ch.len_utf8();
        }
    }

    (anchor, head)
}

/// Finds the `count`-th occurrence of `target` from `cursor_offset` (not starting on `cursor_offset`).
/// Returns the byte offset of the matched character's start (or the character before it when `!inclusive` forward).
pub fn find_char_offset(
    rope: &Rope,
    cursor_offset: usize,
    target: char,
    dir: Direction,
    inclusive: bool,
    count: usize,
) -> Option<usize> {
    let mut remaining = count.max(1);
    match dir {
        Direction::Forward => {
            let start = next_grapheme_boundary(rope, cursor_offset);
            let mut pos = start;
            for ch in rope.chars_at(start) {
                let ch_start = pos;
                pos += ch.len_utf8();
                if ch == target {
                    remaining -= 1;
                    if remaining == 0 {
                        return Some(if inclusive {
                            ch_start
                        } else {
                            prev_grapheme_boundary(rope, ch_start)
                        });
                    }
                }
            }
            None
        }
        Direction::Backward => {
            let mut pos = cursor_offset;
            for ch in rope.reversed_chars_at(cursor_offset) {
                pos -= ch.len_utf8();
                if ch == target {
                    remaining -= 1;
                    if remaining == 0 {
                        return Some(if inclusive {
                            pos
                        } else {
                            next_grapheme_boundary(rope, pos)
                        });
                    }
                }
            }
            None
        }
    }
}

const BRACKET_PAIRS: [(char, char); 4] = [('(', ')'), ('[', ']'), ('{', '}'), ('<', '>')];

/// Finds the matching bracket byte offset for the bracket at `cursor_offset` (if any).
pub fn find_matching_bracket(rope: &Rope, cursor_offset: usize) -> Option<usize> {
    let ch = rope.chars_at(cursor_offset).next()?;
    if let Some((_, close)) = BRACKET_PAIRS.iter().find(|(o, _)| *o == ch) {
        let mut depth = 0usize;
        let mut pos = cursor_offset;
        for c in rope.chars_at(cursor_offset) {
            if c == ch {
                depth += 1;
            } else if c == *close {
                depth -= 1;
                if depth == 0 {
                    return Some(pos);
                }
            }
            pos += c.len_utf8();
        }
        None
    } else if let Some((open, _)) = BRACKET_PAIRS.iter().find(|(_, c)| *c == ch) {
        let mut depth = 1usize;
        let mut pos = cursor_offset;
        for c in rope.reversed_chars_at(cursor_offset) {
            pos -= c.len_utf8();
            if c == ch {
                depth += 1;
            } else if c == *open {
                depth -= 1;
                if depth == 0 {
                    return Some(pos);
                }
            }
        }
        None
    } else {
        None
    }
}

/// Resolves a word text object (`miw`, `maw`, `miW`, `maW`) around `cursor_offset`.
pub fn word_text_object(
    rope: &Rope,
    cursor_offset: usize,
    kind: WordKind,
    scope: TextObjectScope,
) -> Option<(usize, usize)> {
    let len = rope.len();
    if cursor_offset >= len {
        return None;
    }
    let ch = rope.chars_at(cursor_offset).next()?;
    let target_class = categorize_char(ch);

    let matches_class = |c: char| -> bool {
        let cls = categorize_char(c);
        match kind {
            WordKind::Word => cls == target_class,
            WordKind::LongWord => match (target_class, cls) {
                (
                    CharClass::Word | CharClass::Punctuation,
                    CharClass::Word | CharClass::Punctuation,
                ) => true,
                _ => cls == target_class,
            },
        }
    };

    let mut start = cursor_offset;
    for prev_ch in rope.reversed_chars_at(cursor_offset) {
        if matches_class(prev_ch) {
            start -= prev_ch.len_utf8();
        } else {
            break;
        }
    }

    let mut end = cursor_offset;
    for next_ch in rope.chars_at(cursor_offset) {
        if matches_class(next_ch) {
            end += next_ch.len_utf8();
        } else {
            break;
        }
    }

    if scope == TextObjectScope::Around && target_class != CharClass::Whitespace {
        let mut expanded_end = end;
        for c in rope.chars_at(end) {
            if c.is_whitespace() && !char_is_line_ending(c) {
                expanded_end += c.len_utf8();
            } else {
                break;
            }
        }
        if expanded_end > end {
            end = expanded_end;
        } else {
            let mut expanded_start = start;
            for c in rope.reversed_chars_at(start) {
                if c.is_whitespace() && !char_is_line_ending(c) {
                    expanded_start -= c.len_utf8();
                } else {
                    break;
                }
            }
            start = expanded_start;
        }
    }

    Some((start, end))
}

/// Resolves a paired delimiter text object (`mi(`, `ma{`, `mi"`, etc.) around `cursor_offset`.
pub fn surrounding_pair_text_object(
    rope: &Rope,
    cursor_offset: usize,
    open: char,
    close: char,
    scope: TextObjectScope,
) -> Option<(usize, usize)> {
    if open == close {
        return symmetric_pair_text_object(rope, cursor_offset, open, scope);
    }

    // Check if cursor is right on the opening or closing delimiter.
    let char_at_cursor = rope.chars_at(cursor_offset).next();
    let (search_left_from, start_depth) = if char_at_cursor == Some(open) {
        (cursor_offset, 0usize)
    } else {
        (cursor_offset, 1usize)
    };

    let open_pos = if char_at_cursor == Some(open) {
        cursor_offset
    } else {
        let mut depth = start_depth;
        let mut pos = search_left_from;
        let mut found = None;
        for c in rope.reversed_chars_at(search_left_from) {
            pos -= c.len_utf8();
            if c == close {
                depth += 1;
            } else if c == open {
                depth -= 1;
                if depth == 0 {
                    found = Some(pos);
                    break;
                }
            }
        }
        found?
    };

    let mut depth = 1usize;
    let mut pos = open_pos + open.len_utf8();
    let mut close_pos = None;
    for c in rope.chars_at(pos) {
        if c == open {
            depth += 1;
        } else if c == close {
            depth -= 1;
            if depth == 0 {
                close_pos = Some(pos);
                break;
            }
        }
        pos += c.len_utf8();
    }
    let close_pos = close_pos?;

    match scope {
        TextObjectScope::Inside => Some((open_pos + open.len_utf8(), close_pos)),
        TextObjectScope::Around => Some((open_pos, close_pos + close.len_utf8())),
    }
}

fn symmetric_pair_text_object(
    rope: &Rope,
    cursor_offset: usize,
    quote: char,
    scope: TextObjectScope,
) -> Option<(usize, usize)> {
    // Search on the current line first (standard quote text object behavior).
    let point = rope.offset_to_point(cursor_offset);
    let (line_start, line_end) = line_content_range(rope, point.row);

    let mut quote_positions = Vec::new();
    let mut pos = line_start;
    for c in rope.chars_at(line_start) {
        if pos >= line_end {
            break;
        }
        if c == quote {
            quote_positions.push(pos);
        }
        pos += c.len_utf8();
    }

    for pair in quote_positions.as_chunks::<2>().0 {
        let open_pos = pair[0];
        let close_pos = pair[1];
        if cursor_offset >= open_pos && cursor_offset <= close_pos {
            return Some(match scope {
                TextObjectScope::Inside => (open_pos + quote.len_utf8(), close_pos),
                TextObjectScope::Around => (open_pos, close_pos + quote.len_utf8()),
            });
        }
    }
    None
}

/// Resolves a paragraph text object (`mip`, `map`) around `cursor_offset`.
pub fn paragraph_text_object(
    rope: &Rope,
    cursor_offset: usize,
    scope: TextObjectScope,
) -> Option<(usize, usize)> {
    let max_row = rope.max_point().row;
    let mut row = rope.offset_to_point(cursor_offset).row;

    let is_blank = |r: u32| -> bool {
        let (s, e) = line_content_range(rope, r);
        rope.chunks_in_range(s..e)
            .flat_map(str::chars)
            .all(|c| c.is_whitespace() && !char_is_line_ending(c))
    };

    if is_blank(row) {
        while row < max_row && is_blank(row) {
            row += 1;
        }
        if is_blank(row) {
            return None;
        }
    }

    let mut start_row = row;
    while start_row > 0 && !is_blank(start_row - 1) {
        start_row -= 1;
    }

    let mut end_row = row;
    while end_row < max_row && !is_blank(end_row + 1) {
        end_row += 1;
    }

    let start = line_content_range(rope, start_row).0;
    let mut end = if end_row < max_row {
        rope.point_to_offset(Point::new(end_row + 1, 0))
    } else {
        rope.len()
    };

    if scope == TextObjectScope::Around {
        let mut trail_row = end_row + 1;
        while trail_row <= max_row && is_blank(trail_row) {
            end = if trail_row < max_row {
                rope.point_to_offset(Point::new(trail_row + 1, 0))
            } else {
                rope.len()
            };
            trail_row += 1;
        }
    }

    Some((start, end))
}

#[inline]
fn vim_same_word_group(kind: WordKind, ch: char) -> u8 {
    match categorize_char(ch) {
        CharClass::LineBreak => 0,
        CharClass::Whitespace => 1,
        CharClass::Word => 2,
        CharClass::Punctuation => match kind {
            WordKind::Word => 3,
            WordKind::LongWord => 2,
        },
    }
}

/// Computes the destination byte offset for Vim word motions (`w`/`W`/`e`/`E`/`b`/`B`/`ge`/`gE`).
///
/// When `op_scope` is `Some(_)`, returns the exclusive end byte offset (for forward motions) or
/// inclusive start byte offset (for backward motions) covering the operated text range:
/// - `dw` stops at the end of the current line instead of deleting `\n` into the next line.
/// - `cw` on non-whitespace behaves like `ce` (preserving trailing spaces).
/// - `de`/`ce`/`ye` include the target word-end grapheme.
pub fn vim_word_motion_offset(
    rope: &Rope,
    cursor_offset: usize,
    motion: VimWordTarget,
    kind: WordKind,
    count: usize,
    op_scope: Option<VimMotionOp>,
) -> usize {
    let count = count.max(1);
    let len = rope.len();
    if len == 0 {
        return 0;
    }
    let mut pos = cursor_offset.min(len);

    // Vim `cw` / `cW` on non-whitespace maps to `ce` / `cE`.
    if op_scope == Some(VimMotionOp::Change)
        && motion == VimWordTarget::NextStart
        && let Some(ch) = rope.chars_at(pos).next()
        && !ch.is_whitespace()
    {
        return vim_word_motion_offset(rope, pos, VimWordTarget::NextEnd, kind, count, op_scope);
    }

    match motion {
        VimWordTarget::NextStart => {
            for step in 0..count {
                if pos >= len {
                    break;
                }
                let start_row = rope.offset_to_point(pos).row;
                let mut cur = pos;
                let mut chars = rope.chars_at(cur);
                let Some(first) = chars.next() else {
                    break;
                };
                if first == '\n' {
                    cur += 1;
                    // On a blank line, `dw` stops at `\n` if this is the final step; otherwise enter next line.
                    if op_scope.is_some() && step + 1 == count {
                        pos = cur;
                        break;
                    }
                    // Skip leading horizontal whitespace on the new line (stop if new line is empty).
                    for c in rope.chars_at(cur) {
                        if c.is_whitespace() && !char_is_line_ending(c) {
                            cur += c.len_utf8();
                        } else {
                            break;
                        }
                    }
                    pos = cur;
                    continue;
                }

                let first_group = vim_same_word_group(kind, first);
                if first_group >= 2 {
                    for c in rope.chars_at(cur) {
                        if vim_same_word_group(kind, c) == first_group {
                            cur += c.len_utf8();
                        } else {
                            break;
                        }
                    }
                }
                // Skip horizontal whitespace on the current line.
                for c in rope.chars_at(cur) {
                    if c.is_whitespace() && !char_is_line_ending(c) {
                        cur += c.len_utf8();
                    } else {
                        break;
                    }
                }

                let is_eol = rope.chars_at(cur).next().is_some_and(char_is_line_ending);
                if is_eol {
                    // For `dw` / `yw` / `cw` on the last word of a line, stop before the newline.
                    if op_scope.is_some() && step + 1 == count {
                        let (_, line_end) = line_content_range(rope, start_row);
                        pos = line_end;
                        break;
                    }
                    // Cross line boundary and skip leading horizontal whitespace (unless empty line).
                    if let Some(nl) = rope.chars_at(cur).next() {
                        cur += nl.len_utf8();
                        for c in rope.chars_at(cur) {
                            if c.is_whitespace() && !char_is_line_ending(c) {
                                cur += c.len_utf8();
                            } else {
                                break;
                            }
                        }
                    }
                }
                pos = cur;
            }
            if op_scope.is_none() && pos == len && len > 0 {
                pos = prev_grapheme_boundary(rope, len);
            }
            pos
        }
        VimWordTarget::NextEnd => {
            for _ in 0..count {
                if pos >= len {
                    break;
                }
                // Always advance at least one grapheme past current position to locate next word end.
                let mut cur = next_grapheme_boundary(rope, pos);
                while cur < len {
                    let Some(c) = rope.chars_at(cur).next() else {
                        break;
                    };
                    if c.is_whitespace() {
                        cur += c.len_utf8();
                    } else {
                        break;
                    }
                }
                if cur >= len {
                    pos = prev_grapheme_boundary(rope, len);
                    break;
                }
                let group = rope
                    .chars_at(cur)
                    .next()
                    .map_or(0, |c| vim_same_word_group(kind, c));
                let mut end_of_word = cur;
                for c in rope.chars_at(cur) {
                    if vim_same_word_group(kind, c) == group {
                        end_of_word += c.len_utf8();
                    } else {
                        break;
                    }
                }
                pos = prev_grapheme_boundary(rope, end_of_word);
            }
            if op_scope.is_some() && pos < len {
                next_grapheme_boundary(rope, pos)
            } else {
                pos
            }
        }
        VimWordTarget::PrevStart => {
            for _ in 0..count {
                if pos == 0 {
                    break;
                }
                let mut cur = pos;
                // Skip whitespace backward (staying at empty line if we hit `\n\n`? Standard Vim skips whitespace).
                while cur > 0 {
                    let Some(c) = rope.reversed_chars_at(cur).next() else {
                        break;
                    };
                    if c.is_whitespace() {
                        cur -= c.len_utf8();
                    } else {
                        break;
                    }
                }
                if cur == 0 {
                    pos = 0;
                    break;
                }
                let group = rope
                    .reversed_chars_at(cur)
                    .next()
                    .map_or(0, |c| vim_same_word_group(kind, c));
                for c in rope.reversed_chars_at(cur) {
                    if vim_same_word_group(kind, c) == group {
                        cur -= c.len_utf8();
                    } else {
                        break;
                    }
                }
                pos = cur;
            }
            pos
        }
        VimWordTarget::PrevEnd => {
            for _ in 0..count {
                if pos == 0 {
                    break;
                }
                let mut cur = pos;
                // If inside a word (previous char has same group as current char), skip to start of current word first.
                if let (Some(prev_c), Some(cur_c)) = (
                    rope.reversed_chars_at(cur).next(),
                    rope.chars_at(cur).next(),
                ) && !prev_c.is_whitespace()
                    && !cur_c.is_whitespace()
                    && vim_same_word_group(kind, prev_c) == vim_same_word_group(kind, cur_c)
                {
                    let group = vim_same_word_group(kind, cur_c);
                    for c in rope.reversed_chars_at(cur) {
                        if vim_same_word_group(kind, c) == group {
                            cur -= c.len_utf8();
                        } else {
                            break;
                        }
                    }
                }
                // Skip any whitespace before that word.
                while cur > 0 {
                    let Some(c) = rope.reversed_chars_at(cur).next() else {
                        break;
                    };
                    if c.is_whitespace() {
                        cur -= c.len_utf8();
                    } else {
                        break;
                    }
                }
                pos = if cur == 0 {
                    0
                } else {
                    prev_grapheme_boundary(rope, cur)
                };
            }
            pos
        }
    }
}

/// Moves backward or forward by `count` paragraph (blank-line) boundaries (`{` / `}`).
pub fn move_paragraph_offset(
    rope: &Rope,
    cursor_offset: usize,
    dir: Direction,
    count: usize,
) -> usize {
    let max_row = rope.max_point().row;
    let is_blank = |r: u32| -> bool {
        let (s, e) = line_content_range(rope, r);
        rope.chunks_in_range(s..e)
            .flat_map(str::chars)
            .all(|c| c.is_whitespace() && !char_is_line_ending(c))
    };

    let mut row = rope.offset_to_point(cursor_offset.min(rope.len())).row;
    for _ in 0..count.max(1) {
        match dir {
            Direction::Forward => {
                while row < max_row && is_blank(row) {
                    row += 1;
                }
                while row < max_row && !is_blank(row) {
                    row += 1;
                }
                if row == max_row && !is_blank(row) {
                    return rope.len();
                }
            }
            Direction::Backward => {
                if row == 0 {
                    return 0;
                }
                while row > 0 && is_blank(row) {
                    row -= 1;
                }
                while row > 0 && !is_blank(row) {
                    row -= 1;
                }
                if row == 0 && !is_blank(0) {
                    return 0;
                }
            }
        }
    }
    line_content_range(rope, row).0
}

/// Finds the `count`-th literal occurrence of `query` from `cursor_offset` with wrap-around.
pub fn search_literal_next(
    rope: &Rope,
    cursor_offset: usize,
    query: &str,
    dir: Direction,
    count: usize,
) -> Option<(usize, usize)> {
    if query.is_empty() || rope.is_empty() {
        return None;
    }
    // ponytail: copies the rope per search (O(n), ~ms at 10 MB, same order as the scan itself);
    // search rope chunks with a query-length overlap if this shows up in profiles.
    let text = rope.to_string();
    let count = count.max(1);
    let mut pos = cursor_offset.min(text.len());

    match dir {
        Direction::Forward => {
            let mut found = None;
            for _ in 0..count {
                let start = if pos < text.len() {
                    next_grapheme_boundary(rope, pos)
                } else {
                    0
                };
                let rel = text[start..]
                    .find(query)
                    .map(|idx| start + idx)
                    .or_else(|| text.find(query));
                let idx = rel?;
                found = Some((idx, idx + query.len()));
                pos = idx;
            }
            found
        }
        Direction::Backward => {
            let mut found = None;
            for _ in 0..count {
                let search_end = pos.min(text.len());
                let rel = text[..search_end]
                    .rfind(query)
                    .or_else(|| text.rfind(query));
                let idx = rel?;
                found = Some((idx, idx + query.len()));
                pos = idx;
            }
            found
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn prev_boundary_does_not_split_crlf() {
        // `\r\n` in one chunk: the ASCII fast path must see `\n` as the nearer byte.
        let rope = Rope::from("x\r\na");
        assert_eq!(prev_grapheme_boundary(&rope, 4), 3);
        assert_eq!(prev_grapheme_boundary(&rope, 3), 1);
        assert_eq!(next_grapheme_boundary(&rope, 1), 3);
        assert_eq!(prev_grapheme_boundary(&rope, 1), 0);
    }
}
