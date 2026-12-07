//! Streaming terminal input decoder supporting Kitty keyboard protocol (`CSI ... u`),
//! CSI cursor/editing keys, bracketed paste (`\x1b[200~...\x1b[201~`), and UTF-8 text.

use editor_protocol::{InputEvent, KeyCode, KeyEvent, Modifiers};

/// Result emitted by [`InputDecoder::feed`].
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum DecodedInput {
    Event(InputEvent),
    /// Kitty key-release (`:3u`) events are recognized and deliberately ignored.
    IgnoredRelease,
}

/// Stateful byte-stream decoder normalizing terminal escapes into [`InputEvent`]s.
#[derive(Debug, Default)]
pub struct InputDecoder {
    buf: Vec<u8>,
    in_paste: bool,
    paste_buf: Vec<u8>,
}

impl InputDecoder {
    pub fn new() -> Self {
        Self::default()
    }

    /// Feeds an arbitrary chunk of raw bytes from stdin / PTY and returns all complete events.
    pub fn feed(&mut self, bytes: &[u8]) -> Vec<DecodedInput> {
        self.buf.extend_from_slice(bytes);
        self.drain(false)
    }

    /// Feeds bytes and flushes a trailing standalone `ESC` byte at the end of the chunk.
    pub fn feed_complete(&mut self, bytes: &[u8]) -> Vec<DecodedInput> {
        self.buf.extend_from_slice(bytes);
        self.drain(true)
    }

    /// Flushes a buffered standalone `\x1b` byte as `KeyCode::Escape` if nothing followed it.
    pub fn flush_pending_escape(&mut self) -> Vec<DecodedInput> {
        self.drain(true)
    }

    fn drain(&mut self, flush_esc: bool) -> Vec<DecodedInput> {
        let mut out = Vec::new();
        loop {
            if self.in_paste {
                if let Some(end_pos) = find_subslice(&self.buf, b"\x1b[201~") {
                    self.paste_buf.extend_from_slice(&self.buf[..end_pos]);
                    self.buf.drain(..end_pos + 6);
                    self.in_paste = false;
                    let raw = String::from_utf8_lossy(&self.paste_buf).into_owned();
                    self.paste_buf.clear();
                    let normalized = raw.replace("\r\n", "\n").replace('\r', "\n");
                    out.push(DecodedInput::Event(InputEvent::Paste(normalized)));
                    continue;
                }
                // Keep up to 5 trailing bytes in `buf` in case `\x1b[201~` is split across reads.
                let safe_len = self.buf.len().saturating_sub(5);
                if safe_len > 0 {
                    self.paste_buf.extend_from_slice(&self.buf[..safe_len]);
                    self.buf.drain(..safe_len);
                }
                break;
            }

            if self.buf.is_empty() {
                break;
            }

            let b0 = self.buf[0];
            if b0 == 0x1b {
                match self.try_parse_escape(flush_esc) {
                    EscapeParse::Incomplete => break,
                    EscapeParse::EnterPaste => {
                        self.in_paste = true;
                        continue;
                    }
                    EscapeParse::Emit(item) => {
                        out.push(item);
                        continue;
                    }
                    EscapeParse::Discard => continue,
                }
            }

            if b0 < 0x80 {
                self.buf.remove(0);
                if let Some(ev) = decode_single_byte(b0) {
                    out.push(DecodedInput::Event(InputEvent::Key(ev)));
                }
                continue;
            }

            // UTF-8 multi-byte scalar
            let expected_len = utf8_expected_len(b0);
            if self.buf.len() < expected_len {
                break;
            }
            if let Ok(s) = std::str::from_utf8(&self.buf[..expected_len])
                && let Some(ch) = s.chars().next()
            {
                self.buf.drain(..expected_len);
                out.push(DecodedInput::Event(InputEvent::Key(KeyEvent::char(ch))));
                continue;
            }
            // Invalid UTF-8 leading byte: drop one byte and continue.
            self.buf.remove(0);
        }
        out
    }

    fn try_parse_escape(&mut self, flush_esc: bool) -> EscapeParse {
        if self.buf.len() == 1 {
            if flush_esc {
                self.buf.remove(0);
                return EscapeParse::Emit(DecodedInput::Event(InputEvent::Key(KeyEvent::key(
                    KeyCode::Escape,
                ))));
            }
            return EscapeParse::Incomplete;
        }

        let b1 = self.buf[1];
        if b1 == b'[' {
            // CSI sequence: `\x1b[` + parameter bytes `0x30..=0x3F` + intermediate `0x20..=0x2F` + final `0x40..=0x7E`
            let mut idx = 2usize;
            while idx < self.buf.len() {
                let b = self.buf[idx];
                if (0x40..=0x7E).contains(&b) {
                    if &self.buf[2..=idx] == b"200~" {
                        self.buf.drain(..=idx);
                        return EscapeParse::EnterPaste;
                    }
                    let params = String::from_utf8_lossy(&self.buf[2..idx]).into_owned();
                    let final_byte = b;
                    self.buf.drain(..=idx);
                    return match decode_csi(&params, final_byte) {
                        Some(item) => EscapeParse::Emit(item),
                        None => EscapeParse::Discard,
                    };
                }
                if !(0x20..=0x3F).contains(&b) {
                    self.buf.drain(..=idx);
                    return EscapeParse::Discard;
                }
                idx += 1;
            }
            return EscapeParse::Incomplete;
        }

        if b1 == b'O' {
            if self.buf.len() < 3 {
                return EscapeParse::Incomplete;
            }
            let b2 = self.buf[2];
            self.buf.drain(..3);
            let code = match b2 {
                b'A' => Some(KeyCode::Up),
                b'B' => Some(KeyCode::Down),
                b'C' => Some(KeyCode::Right),
                b'D' => Some(KeyCode::Left),
                b'H' => Some(KeyCode::Home),
                b'F' => Some(KeyCode::End),
                _ => None,
            };
            return match code {
                Some(c) => {
                    EscapeParse::Emit(DecodedInput::Event(InputEvent::Key(KeyEvent::key(c))))
                }
                None => EscapeParse::Discard,
            };
        }

        // Alt + key (`\x1b` followed by single ASCII or UTF-8 char)
        if b1 < 0x80 {
            self.buf.drain(..2);
            if let Some(ev) = decode_single_byte(b1) {
                return EscapeParse::Emit(DecodedInput::Event(InputEvent::Key(KeyEvent::new(
                    ev.code,
                    ev.modifiers | Modifiers::ALT,
                ))));
            }
            return EscapeParse::Discard;
        }

        let char_len = utf8_expected_len(b1);
        if self.buf.len() < 1 + char_len {
            return EscapeParse::Incomplete;
        }
        if let Ok(s) = std::str::from_utf8(&self.buf[1..1 + char_len])
            && let Some(ch) = s.chars().next()
        {
            self.buf.drain(..1 + char_len);
            return EscapeParse::Emit(DecodedInput::Event(InputEvent::Key(KeyEvent::alt(ch))));
        }
        self.buf.drain(..2);
        EscapeParse::Discard
    }
}

enum EscapeParse {
    Incomplete,
    EnterPaste,
    Emit(DecodedInput),
    Discard,
}

fn find_subslice(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack.windows(needle.len()).position(|w| w == needle)
}

fn utf8_expected_len(first: u8) -> usize {
    if first & 0b1110_0000 == 0b1100_0000 {
        2
    } else if first & 0b1111_0000 == 0b1110_0000 {
        3
    } else if first & 0b1111_1000 == 0b1111_0000 {
        4
    } else {
        1
    }
}

fn decode_single_byte(b: u8) -> Option<KeyEvent> {
    match b {
        b'\r' | b'\n' => Some(KeyEvent::key(KeyCode::Enter)),
        b'\t' => Some(KeyEvent::key(KeyCode::Tab)),
        0x7F | 0x08 => Some(KeyEvent::key(KeyCode::Backspace)),
        0x01..=0x1A => {
            let ch = (b'a' + (b - 1)) as char;
            Some(KeyEvent::ctrl(ch))
        }
        0x20..=0x7E => Some(KeyEvent::char(b as char)),
        _ => None,
    }
}

fn decode_kitty_mods(param: u32) -> Modifiers {
    let bits = param.saturating_sub(1);
    let mut mods = Modifiers::NONE;
    if bits & 1 != 0 {
        mods = mods | Modifiers::SHIFT;
    }
    if bits & 2 != 0 {
        mods = mods | Modifiers::ALT;
    }
    if bits & 4 != 0 {
        mods = mods | Modifiers::CTRL;
    }
    if bits & 8 != 0 {
        mods = mods | Modifiers::SUPER;
    }
    mods
}

fn parse_mods_and_event_type(part: Option<&str>) -> (Modifiers, u32) {
    let Some(s) = part.filter(|p| !p.is_empty()) else {
        return (Modifiers::NONE, 1);
    };
    let mut sub = s.split(':');
    let mod_num: u32 = sub.next().and_then(|v| v.parse().ok()).unwrap_or(1);
    let ev_type: u32 = sub.next().and_then(|v| v.parse().ok()).unwrap_or(1);
    (decode_kitty_mods(mod_num), ev_type)
}

fn decode_csi(params: &str, final_byte: u8) -> Option<DecodedInput> {
    let mut parts = params.split(';');
    let p0 = parts.next().unwrap_or("");
    let p1 = parts.next();

    if final_byte == b'u' {
        let mut key_subs = p0.split(':');
        let code_num: u32 = key_subs.next().and_then(|v| v.parse().ok())?;
        let shifted_num: Option<u32> = key_subs
            .next()
            .filter(|v| !v.is_empty())
            .and_then(|v| v.parse().ok());
        let (mut mods, ev_type) = parse_mods_and_event_type(p1);
        if ev_type == 3 {
            return Some(DecodedInput::IgnoredRelease);
        }

        let code = match code_num {
            27 | 57344 => KeyCode::Escape,
            13 | 57345 => KeyCode::Enter,
            9 | 57346 => KeyCode::Tab,
            127 | 8 | 57347 => KeyCode::Backspace,
            57349 => KeyCode::Delete,
            57350 => KeyCode::Left,
            57351 => KeyCode::Right,
            57352 => KeyCode::Up,
            57353 => KeyCode::Down,
            57354 => KeyCode::PageUp,
            57355 => KeyCode::PageDown,
            57356 => KeyCode::Home,
            57357 => KeyCode::End,
            _ => {
                let mut ch = char::from_u32(code_num)?;
                if mods.contains(Modifiers::SHIFT) {
                    if let Some(sh) = shifted_num.and_then(char::from_u32) {
                        ch = sh;
                        mods = mods.without(Modifiers::SHIFT);
                    } else if !mods.contains(Modifiers::CTRL) {
                        if ch.is_ascii_lowercase() {
                            ch = ch.to_ascii_uppercase();
                        }
                        mods = mods.without(Modifiers::SHIFT);
                    }
                }
                KeyCode::Char(ch)
            }
        };
        return Some(DecodedInput::Event(InputEvent::Key(KeyEvent::new(
            code, mods,
        ))));
    }

    let (mods, ev_type) = parse_mods_and_event_type(p1);
    if ev_type == 3 {
        return Some(DecodedInput::IgnoredRelease);
    }

    let code = match final_byte {
        b'A' => KeyCode::Up,
        b'B' => KeyCode::Down,
        b'C' => KeyCode::Right,
        b'D' => KeyCode::Left,
        b'H' => KeyCode::Home,
        b'F' => KeyCode::End,
        b'~' => match p0.split(':').next().unwrap_or("") {
            "3" => KeyCode::Delete,
            "5" => KeyCode::PageUp,
            "6" => KeyCode::PageDown,
            "1" | "7" => KeyCode::Home,
            "4" | "8" => KeyCode::End,
            _ => return None,
        },
        _ => return None,
    };

    Some(DecodedInput::Event(InputEvent::Key(KeyEvent::new(
        code, mods,
    ))))
}
