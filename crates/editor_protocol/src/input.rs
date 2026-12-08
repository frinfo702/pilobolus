//! Normalized keyboard/paste input events, modal state, and key notation parser.
//!
//! Clients translate terminal/GUI events (e.g. Kitty keyboard protocol) into
//! [`InputEvent`] / [`KeyEvent`] values before sending them to the server or a dialect.

use anyhow::{Result, bail};
use serde::{Deserialize, Serialize};

/// Modal editing state of a document/dialect.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Hash, Serialize, Deserialize)]
pub enum Mode {
    #[default]
    Normal,
    Select,
    Insert,
}

/// Modifier key bitflags for normalized [`KeyEvent`] values.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Hash, Serialize, Deserialize)]
pub struct Modifiers(u8);

impl Modifiers {
    pub const NONE: Self = Self(0);
    pub const SHIFT: Self = Self(1 << 0);
    pub const CTRL: Self = Self(1 << 1);
    pub const ALT: Self = Self(1 << 2);
    pub const SUPER: Self = Self(1 << 3);

    #[inline]
    pub const fn empty() -> Self {
        Self::NONE
    }

    #[inline]
    pub const fn contains(self, other: Self) -> bool {
        (self.0 & other.0) == other.0
    }

    #[inline]
    pub const fn union(self, other: Self) -> Self {
        Self(self.0 | other.0)
    }

    #[inline]
    pub const fn without(self, other: Self) -> Self {
        Self(self.0 & !other.0)
    }

    #[inline]
    pub const fn is_empty(self) -> bool {
        self.0 == 0
    }
}

impl std::ops::BitOr for Modifiers {
    type Output = Self;

    fn bitor(self, rhs: Self) -> Self::Output {
        self.union(rhs)
    }
}

/// Logical key identifier independent of terminal escape encoding.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash, Serialize, Deserialize)]
pub enum KeyCode {
    Char(char),
    Enter,
    Escape,
    Backspace,
    Delete,
    Tab,
    Up,
    Down,
    Left,
    Right,
    Home,
    End,
    PageUp,
    PageDown,
}

/// A normalized keystroke consumed by the server and keymap dialect frontends.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash, Serialize, Deserialize)]
pub struct KeyEvent {
    pub code: KeyCode,
    pub modifiers: Modifiers,
}

impl KeyEvent {
    pub const fn new(code: KeyCode, modifiers: Modifiers) -> Self {
        Self { code, modifiers }
    }

    pub const fn key(code: KeyCode) -> Self {
        Self {
            code,
            modifiers: Modifiers::NONE,
        }
    }

    pub const fn char(ch: char) -> Self {
        Self {
            code: KeyCode::Char(ch),
            modifiers: Modifiers::NONE,
        }
    }

    pub const fn alt(ch: char) -> Self {
        Self {
            code: KeyCode::Char(ch),
            modifiers: Modifiers::ALT,
        }
    }

    pub const fn ctrl(ch: char) -> Self {
        Self {
            code: KeyCode::Char(ch),
            modifiers: Modifiers::CTRL,
        }
    }
}

/// Writes the key in [`parse_key_notation`] syntax (`a`, `<esc>`, `<C-s>`, `<lt>`), so a key
/// sequence copied from a server log can be pasted into a test. Two cases do not parse back:
/// `SUPER` is written as `D-`, and control characters are written escaped.
impl std::fmt::Display for KeyEvent {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let base = match self.code {
            KeyCode::Char('<') => "lt",
            KeyCode::Char('>') => "gt",
            KeyCode::Char(' ') => "space",
            KeyCode::Char(c) if self.modifiers.is_empty() => return write_key_char(f, c),
            KeyCode::Char(_) => "",
            KeyCode::Enter => "ret",
            KeyCode::Escape => "esc",
            KeyCode::Backspace => "bs",
            KeyCode::Delete => "del",
            KeyCode::Tab => "tab",
            KeyCode::Up => "up",
            KeyCode::Down => "down",
            KeyCode::Left => "left",
            KeyCode::Right => "right",
            KeyCode::Home => "home",
            KeyCode::End => "end",
            KeyCode::PageUp => "pageup",
            KeyCode::PageDown => "pagedown",
        };
        f.write_str("<")?;
        for (flag, prefix) in [
            (Modifiers::CTRL, "C-"),
            (Modifiers::ALT, "A-"),
            (Modifiers::SHIFT, "S-"),
            (Modifiers::SUPER, "D-"),
        ] {
            if self.modifiers.contains(flag) {
                f.write_str(prefix)?;
            }
        }
        match self.code {
            KeyCode::Char(c) if base.is_empty() => write_key_char(f, c)?,
            _ => f.write_str(base)?,
        }
        f.write_str(">")
    }
}

/// Writes `c` as is, or escaped if it is a control character, which would break the log line.
fn write_key_char(f: &mut std::fmt::Formatter<'_>, c: char) -> std::fmt::Result {
    if c.is_control() {
        write!(f, "{}", c.escape_default())
    } else {
        write!(f, "{c}")
    }
}

/// Normalized input event sent from view clients to the headless server.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub enum InputEvent {
    Key(KeyEvent),
    Paste(String),
}

/// Parses human-readable key sequences such as `"3wd"`, `"ihello<esc>"`, or `"<A-o>"`.
///
/// Primarily used in headless tests, benchmarks, and scripted macro inputs.
pub fn parse_key_notation(input: &str) -> Result<Vec<KeyEvent>> {
    parse_notation(input, false)
}

/// Like [`parse_key_notation`], for keys a user binds: a `<name>` that names no key is an error,
/// not the keys `<`, `n`, `a`, …
pub fn parse_key_binding(input: &str) -> Result<Vec<KeyEvent>> {
    parse_notation(input, true)
}

fn parse_notation(input: &str, strict: bool) -> Result<Vec<KeyEvent>> {
    let mut events = Vec::new();
    let mut chars = input.char_indices().peekable();

    while let Some((idx, ch)) = chars.next() {
        if ch == '<' {
            // Check whether there is a closing '>' forming a <...> token (not lone '<' outdent key).
            let rest = &input[idx + 1..];
            if let Some(close_rel) = rest.find('>') {
                let token = &rest[..close_rel];
                if !token.is_empty() && !token.contains('<') && is_bracket_key_token(token) {
                    events.push(parse_bracket_token(token)?);
                    let target_end = idx + 1 + close_rel + 1;
                    while let Some(&(next_idx, _)) = chars.peek() {
                        if next_idx < target_end {
                            chars.next();
                        } else {
                            break;
                        }
                    }
                    continue;
                }
                if strict && !token.is_empty() && !token.contains('<') {
                    return Err(anyhow::anyhow!("<{token}> names no key"));
                }
            }
        }
        events.push(KeyEvent::char(ch));
    }

    Ok(events)
}

fn is_bracket_key_token(token: &str) -> bool {
    let (_, base) = split_modifiers(token);
    matches!(
        base.to_ascii_lowercase().as_str(),
        "esc"
            | "escape"
            | "ret"
            | "enter"
            | "cr"
            | "bs"
            | "backspace"
            | "del"
            | "delete"
            | "tab"
            | "space"
            | "up"
            | "down"
            | "left"
            | "right"
            | "home"
            | "end"
            | "pageup"
            | "pagedown"
            | "lt"
            | "gt"
    ) || base.chars().count() == 1
}

fn split_modifiers(mut token: &str) -> (Modifiers, &str) {
    let mut mods = Modifiers::NONE;
    loop {
        if let Some(rest) = token
            .strip_prefix("C-")
            .or_else(|| token.strip_prefix("c-"))
        {
            mods = mods | Modifiers::CTRL;
            token = rest;
        } else if let Some(rest) = token
            .strip_prefix("A-")
            .or_else(|| token.strip_prefix("a-"))
            .or_else(|| token.strip_prefix("M-"))
            .or_else(|| token.strip_prefix("m-"))
        {
            mods = mods | Modifiers::ALT;
            token = rest;
        } else if let Some(rest) = token
            .strip_prefix("S-")
            .or_else(|| token.strip_prefix("s-"))
        {
            mods = mods | Modifiers::SHIFT;
            token = rest;
        } else {
            break;
        }
    }
    (mods, token)
}

fn parse_bracket_token(token: &str) -> Result<KeyEvent> {
    let (mods, base) = split_modifiers(token);
    let code = match base.to_ascii_lowercase().as_str() {
        "esc" | "escape" => KeyCode::Escape,
        "ret" | "enter" | "cr" => KeyCode::Enter,
        "bs" | "backspace" => KeyCode::Backspace,
        "del" | "delete" => KeyCode::Delete,
        "tab" => KeyCode::Tab,
        "space" => KeyCode::Char(' '),
        "up" => KeyCode::Up,
        "down" => KeyCode::Down,
        "left" => KeyCode::Left,
        "right" => KeyCode::Right,
        "home" => KeyCode::Home,
        "end" => KeyCode::End,
        "pageup" => KeyCode::PageUp,
        "pagedown" => KeyCode::PageDown,
        "lt" => KeyCode::Char('<'),
        "gt" => KeyCode::Char('>'),
        _ => {
            let mut it = base.chars();
            let ch = it
                .next()
                .ok_or_else(|| anyhow::anyhow!("empty key token"))?;
            if it.next().is_some() {
                bail!("unknown key token: <{token}>");
            }
            KeyCode::Char(ch)
        }
    };
    Ok(KeyEvent::new(code, mods))
}
