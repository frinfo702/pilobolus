//! Turns a shell's terminal output into command records, from the OSC 133 marks shells (or
//! the terminals running them) put around prompts and commands:
//!
//! ```text
//! OSC 133;A ST  prompt starts        OSC 133;C ST  command output starts
//! OSC 133;B ST  command input starts OSC 133;D;<exit> ST  command finished
//! ```
//!
//! The bytes themselves pass through untouched elsewhere (`pb shell` writes them to the
//! terminal as they come); [`Recorder`] only watches them. Output is cleaned the way a
//! terminal would leave it: escape sequences are dropped, and carriage returns, backspaces
//! and erase-line sequences overwrite, so a progress bar leaves only its final state.
//! Full-screen programs (the alternate screen) are not recorded.
//!
//! The result is a stream of [`CaptureEvent`]s, the same messages a host terminal can send
//! to the server directly.

use editor_protocol::CaptureEvent;

/// A line being written, with a cursor, as a terminal row.
#[derive(Clone, Debug, Default)]
pub struct LineCleaner {
    done: String,
    line: Vec<char>,
    col: usize,
    utf8: Vec<u8>,
}

impl LineCleaner {
    /// Writes a printable char at the cursor (overwriting) and moves right.
    fn put(&mut self, c: char) {
        if self.col < self.line.len() {
            self.line[self.col] = c;
        } else {
            self.line.resize(self.col, ' ');
            self.line.push(c);
        }
        self.col += 1;
    }

    /// Feeds bytes of text (no escape sequences: [`Recorder`] takes those out).
    pub fn feed(&mut self, bytes: &[u8]) {
        for &b in bytes {
            if !self.utf8.is_empty() || b >= 0x80 {
                self.utf8.push(b);
                match std::str::from_utf8(&self.utf8) {
                    Ok(s) => {
                        let c = s.chars().next().unwrap_or('\u{fffd}');
                        self.utf8.clear();
                        self.put(c);
                    }
                    Err(e) if e.error_len().is_some() || self.utf8.len() >= 4 => {
                        self.utf8.clear();
                        self.put('\u{fffd}');
                    }
                    Err(_) => {}
                }
                continue;
            }
            match b {
                b'\n' => self.newline(),
                b'\r' => self.col = 0,
                0x08 => self.col = self.col.saturating_sub(1),
                b'\t' => {
                    let next = (self.col / 8 + 1) * 8;
                    while self.col < next {
                        self.put(' ');
                    }
                }
                0x20..=0x7e => self.put(b as char),
                _ => {}
            }
        }
    }

    fn newline(&mut self) {
        let text: String = self.line.iter().collect();
        self.done.push_str(text.trim_end_matches(' '));
        self.done.push('\n');
        self.line.clear();
        self.col = 0;
    }

    /// CSI `n` K: 0 erases to the end of the line, 1 to the cursor, 2 all of it.
    pub fn erase_in_line(&mut self, n: u16) {
        match n {
            0 => self.line.truncate(self.col),
            1 => {
                for c in self.line.iter_mut().take(self.col + 1) {
                    *c = ' ';
                }
            }
            _ => self.line.clear(),
        }
    }

    /// CSI C / D / G.
    pub fn cursor_right(&mut self, n: usize) {
        self.col += n.max(1);
    }

    pub fn cursor_left(&mut self, n: usize) {
        self.col = self.col.saturating_sub(n.max(1));
    }

    pub fn cursor_to(&mut self, col1: usize) {
        self.col = col1.saturating_sub(1);
    }

    /// Ends the current line, if it has anything.
    pub fn end_line(&mut self) {
        if !self.line.is_empty() {
            self.newline();
        }
    }

    /// Lines finished so far (each ending in `\n`), leaving the current one.
    pub fn take_lines(&mut self) -> String {
        std::mem::take(&mut self.done)
    }

    /// Everything, the current line included.
    pub fn finish(&mut self) -> String {
        if !self.line.is_empty() {
            self.newline();
        }
        self.col = 0;
        self.take_lines()
    }

    /// The final state of everything written, without consuming it (command lines).
    pub fn text(&self) -> String {
        let mut s = self.done.clone();
        s.extend(self.line.iter());
        s
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Phase {
    Idle,
    Prompt,
    Input,
    Output,
}

#[derive(Clone, Debug, Eq, PartialEq)]
enum Lex {
    Ground,
    Esc,
    Csi(Vec<u8>),
    /// OSC, or another string (DCS, APC, PM, SOS) when `keep` is false.
    Str {
        buf: Vec<u8>,
        keep: bool,
        esc: bool,
    },
    /// The byte after `ESC (`, `ESC )`, … (charset designation).
    EscArg,
}

/// Watches a shell's output and reports commands as [`CaptureEvent`]s.
#[derive(Debug)]
pub struct Recorder {
    lex: Lex,
    phase: Phase,
    alt_screen: bool,
    input: LineCleaner,
    output: LineCleaner,
    cmdline: Option<String>,
    cwd: Option<String>,
    id_base: u64,
    next: u64,
    current: Option<u64>,
    skipped_alt: bool,
    /// Pending text bytes of the current run (fed to a cleaner in one call).
    text: Vec<u8>,
}

/// Longest OSC / string accepted before it is dropped.
const MAX_STRING: usize = 64 << 10;

impl Recorder {
    /// Ids are `id_base + n`: give each producer its own base (`pb shell` uses its pid).
    pub fn new(id_base: u64) -> Self {
        Self {
            lex: Lex::Ground,
            phase: Phase::Idle,
            alt_screen: false,
            input: LineCleaner::default(),
            output: LineCleaner::default(),
            cmdline: None,
            cwd: None,
            id_base,
            next: 0,
            current: None,
            skipped_alt: false,
            text: Vec::new(),
        }
    }

    /// The working directory last reported (OSC 7).
    pub fn cwd(&self) -> Option<&str> {
        self.cwd.as_deref()
    }

    /// Whether a full-screen program is running.
    pub fn in_alt_screen(&self) -> bool {
        self.alt_screen
    }

    /// Opens a record for a command not marked by the shell (`pb run`).
    pub fn start_command(
        &mut self,
        command: &str,
        cwd: Option<String>,
        out: &mut Vec<CaptureEvent>,
    ) {
        self.end_command(None, out);
        self.cwd = cwd.or_else(|| self.cwd.clone());
        let id = self.id_base + self.next;
        self.next += 1;
        self.current = Some(id);
        self.phase = Phase::Output;
        self.output = LineCleaner::default();
        self.skipped_alt = false;
        out.push(CaptureEvent::Start {
            id,
            command: command.to_owned(),
            cwd: self.cwd.clone(),
        });
    }

    /// Closes the open record, if any.
    pub fn end_command(&mut self, exit_code: Option<i32>, out: &mut Vec<CaptureEvent>) {
        self.flush_text();
        let Some(id) = self.current.take() else {
            return;
        };
        let rest = self.output.finish();
        if !rest.is_empty() {
            out.push(CaptureEvent::Output { id, text: rest });
        }
        out.push(CaptureEvent::End { id, exit_code });
        self.phase = Phase::Idle;
    }

    /// Feeds terminal output; returns the events it completes.
    pub fn feed(&mut self, bytes: &[u8]) -> Vec<CaptureEvent> {
        let mut out = Vec::new();
        for &b in bytes {
            self.byte(b, &mut out);
        }
        self.flush_text();
        if let Some(id) = self.current {
            let lines = self.output.take_lines();
            if !lines.is_empty() {
                out.push(CaptureEvent::Output { id, text: lines });
            }
        }
        out
    }

    fn flush_text(&mut self) {
        if self.text.is_empty() {
            return;
        }
        let text = std::mem::take(&mut self.text);
        if self.alt_screen {
            return;
        }
        match self.phase {
            Phase::Input => self.input.feed(&text),
            Phase::Output if self.current.is_some() => self.output.feed(&text),
            _ => {}
        }
    }

    fn byte(&mut self, b: u8, out: &mut Vec<CaptureEvent>) {
        match std::mem::replace(&mut self.lex, Lex::Ground) {
            Lex::Ground => match b {
                0x1b => {
                    self.flush_text();
                    self.lex = Lex::Esc;
                }
                0x9b => {
                    self.flush_text();
                    self.lex = Lex::Csi(Vec::new());
                }
                0x07 => {}
                _ => self.text.push(b),
            },
            Lex::Esc => match b {
                b'[' => self.lex = Lex::Csi(Vec::new()),
                b']' => {
                    self.lex = Lex::Str {
                        buf: Vec::new(),
                        keep: true,
                        esc: false,
                    }
                }
                b'P' | b'X' | b'^' | b'_' => {
                    self.lex = Lex::Str {
                        buf: Vec::new(),
                        keep: false,
                        esc: false,
                    }
                }
                b'(' | b')' | b'*' | b'+' | b'#' | b'%' => self.lex = Lex::EscArg,
                _ => {}
            },
            Lex::EscArg => {}
            Lex::Csi(mut params) => {
                if (0x40..=0x7e).contains(&b) {
                    self.csi(&params, b);
                } else if params.len() < 64 {
                    params.push(b);
                    self.lex = Lex::Csi(params);
                } else {
                    self.lex = Lex::Csi(params);
                }
            }
            Lex::Str { mut buf, keep, esc } => {
                if b == 0x07 || (esc && b == b'\\') || b == 0x9c {
                    if keep {
                        self.osc(&buf, out);
                    }
                } else if b == 0x1b {
                    self.lex = Lex::Str {
                        buf,
                        keep,
                        esc: true,
                    };
                } else if esc {
                    // ESC not followed by `\`: the string is cut short; start over.
                    self.lex = Lex::Esc;
                    self.byte(b, out);
                } else {
                    if keep && buf.len() < MAX_STRING {
                        buf.push(b);
                    }
                    self.lex = Lex::Str {
                        buf,
                        keep,
                        esc: false,
                    };
                }
            }
        }
    }

    fn csi(&mut self, params: &[u8], fin: u8) {
        let private = params.first() == Some(&b'?');
        let nums: Vec<u16> = params
            .iter()
            .skip(usize::from(private))
            .copied()
            .collect::<Vec<u8>>()
            .split(|&c| c == b';')
            .map(|p| {
                std::str::from_utf8(p)
                    .ok()
                    .and_then(|s| s.parse().ok())
                    .unwrap_or(0)
            })
            .collect();
        let n = nums.first().copied().unwrap_or(0);
        if private && (fin == b'h' || fin == b'l') {
            if nums.iter().any(|&m| matches!(m, 47 | 1047 | 1049)) {
                self.alt_screen = fin == b'h';
                if self.alt_screen && self.current.is_some() && !self.skipped_alt {
                    self.skipped_alt = true;
                    self.output.end_line();
                    let note = b"[full-screen program: output not recorded]\n";
                    self.output.feed(note);
                }
            }
            return;
        }
        if self.alt_screen {
            return;
        }
        let cleaner = match self.phase {
            Phase::Input => &mut self.input,
            Phase::Output if self.current.is_some() => &mut self.output,
            _ => return,
        };
        match fin {
            b'K' => cleaner.erase_in_line(n),
            b'C' => cleaner.cursor_right(usize::from(n)),
            b'D' => cleaner.cursor_left(usize::from(n)),
            b'G' => cleaner.cursor_to(usize::from(n.max(1))),
            _ => {}
        }
    }

    fn osc(&mut self, buf: &[u8], out: &mut Vec<CaptureEvent>) {
        let s = String::from_utf8_lossy(buf);
        let mut parts = s.splitn(2, ';');
        let code = parts.next().unwrap_or_default();
        let rest = parts.next().unwrap_or_default();
        match code {
            "7" => {
                if let Some(path) = file_url_path(rest) {
                    self.cwd = Some(path);
                }
            }
            "133" => self.mark(rest, out),
            // VS Code's explicit command line.
            "633" => {
                if let Some(cmd) = rest.strip_prefix("E;") {
                    let cmd = cmd.split(';').next().unwrap_or_default();
                    self.cmdline = Some(unescape_633(cmd));
                } else {
                    self.mark(rest, out);
                }
            }
            _ => {}
        }
    }

    fn mark(&mut self, rest: &str, out: &mut Vec<CaptureEvent>) {
        let mut fields = rest.split(';');
        let kind = fields.next().unwrap_or_default();
        match kind {
            "A" => {
                if self.current.is_some() {
                    // A prompt without D: the command's end went unreported.
                    self.end_command(None, out);
                }
                self.phase = Phase::Prompt;
            }
            "B" => {
                self.phase = Phase::Input;
                self.input = LineCleaner::default();
            }
            "C" => {
                let explicit = fields.find_map(|f| {
                    f.strip_prefix("cmdline=")
                        .map(str::to_owned)
                        .or_else(|| f.strip_prefix("cmdline_url=").map(percent_decode))
                });
                let typed = self.input.text();
                let command = explicit.or_else(|| self.cmdline.take()).unwrap_or_else(|| {
                    typed
                        .lines()
                        .map(str::trim)
                        .filter(|l| !l.is_empty())
                        .collect::<Vec<_>>()
                        .join(" ")
                });
                self.cmdline = None;
                let cwd = self.cwd.clone();
                self.start_command(&command, cwd, out);
            }
            "D" => {
                let exit = fields.next().and_then(|f| f.trim().parse().ok());
                if self.current.is_some() {
                    self.end_command(exit, out);
                }
                self.phase = Phase::Idle;
            }
            _ => {}
        }
    }
}

/// The path of an OSC 7 `file://host/path` URL.
fn file_url_path(url: &str) -> Option<String> {
    let rest = url.strip_prefix("file://")?;
    let slash = rest.find('/')?;
    Some(percent_decode(&rest[slash..]))
}

fn percent_decode(s: &str) -> String {
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'%'
            && i + 2 < b.len() + 1
            && let Some(v) = s
                .get(i + 1..i + 3)
                .and_then(|h| u8::from_str_radix(h, 16).ok())
        {
            out.push(v);
            i += 3;
        } else {
            out.push(b[i]);
            i += 1;
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// VS Code escapes `\` as `\\` and bytes as `\xHH` in OSC 633;E.
fn unescape_633(s: &str) -> String {
    let mut out = Vec::new();
    let b = s.as_bytes();
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'\\' && b.get(i + 1) == Some(&b'\\') {
            out.push(b'\\');
            i += 2;
        } else if b[i] == b'\\'
            && b.get(i + 1) == Some(&b'x')
            && let Some(v) = s
                .get(i + 2..i + 4)
                .and_then(|h| u8::from_str_radix(h, 16).ok())
        {
            out.push(v);
            i += 4;
        } else {
            out.push(b[i]);
            i += 1;
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn clean(bytes: &[u8]) -> String {
        let mut r = Recorder::new(0);
        let mut out = Vec::new();
        r.start_command("x", None, &mut out);
        out.extend(r.feed(bytes));
        r.end_command(Some(0), &mut out);
        out.iter()
            .filter_map(|e| match e {
                CaptureEvent::Output { text, .. } => Some(text.as_str()),
                _ => None,
            })
            .collect()
    }

    #[test]
    fn escapes_are_stripped_and_overwrites_resolved() {
        assert_eq!(clean(b"\x1b[1;31merror\x1b[0m: bad\r\n"), "error: bad\n");
        // A progress bar redrawn with \r keeps only its last state.
        assert_eq!(
            clean(b"[    ] 0%\r[==  ] 50%\r[====] 100%\ndone\n"),
            "[====] 100%\ndone\n"
        );
        // \r then erase-line, shorter text.
        assert_eq!(clean(b"Compiling foo v1.0\r\x1b[KFinished\n"), "Finished\n");
        assert_eq!(clean(b"abc\x08\x08X\n"), "aXc\n");
        assert_eq!(clean(b"a\tb\n"), "a       b\n");
        // OSC hyperlinks, titles and DCS strings vanish; UTF-8 split across feeds survives.
        assert_eq!(
            clean(b"\x1b]8;;http://x\x1b\\link\x1b]8;;\x07 \x1b]0;title\x07\xc3\xa9\n"),
            "link \u{e9}\n"
        );
        assert_eq!(clean(b"\x1bP1$r0m\x1b\\ok\n"), "ok\n");
        // No trailing newline: the last line still counts.
        assert_eq!(clean(b"tail"), "tail\n");
        // Trailing spaces left by overwrites go.
        assert_eq!(clean(b"long line\r\x1b[2Kshort   \n"), "short\n");
    }

    #[test]
    fn utf8_split_across_feeds() {
        let mut r = Recorder::new(0);
        let mut out = Vec::new();
        r.start_command("x", None, &mut out);
        out.extend(r.feed(b"\xe2\x82"));
        out.extend(r.feed(b"\xac\n"));
        assert!(
            out.contains(&CaptureEvent::Output {
                id: 0,
                text: "\u{20ac}\n".into()
            }),
            "{out:?}"
        );
    }

    #[test]
    fn osc_133_marks_make_records() {
        let mut r = Recorder::new(100);
        let stream: &[u8] = b"\x1b]7;file://host/home/u/my%20proj\x07\
            \x1b]133;A\x07$ \x1b]133;B\x07carg\x08go tset\x1b[4Dtest\x1b]133;C\x07\
            running 1 test\r\ntest ok\r\n\x1b]133;D;101\x07\
            \x1b]133;A\x07$ \x1b]133;B\x07ls\x1b]133;C;cmdline=ls -la\x07a b\n\x1b]133;D;0\x1b\\";
        let mut ev = Vec::new();
        // Byte by byte: the parser must not care how output is chunked.
        for b in stream {
            ev.extend(r.feed(&[*b]));
        }
        let starts: Vec<(u64, String, Option<String>)> = ev
            .iter()
            .filter_map(|e| match e {
                CaptureEvent::Start { id, command, cwd } => {
                    Some((*id, command.clone(), cwd.clone()))
                }
                _ => None,
            })
            .collect();
        assert_eq!(
            starts,
            vec![
                (100, "cargo test".into(), Some("/home/u/my proj".into())),
                (101, "ls -la".into(), Some("/home/u/my proj".into())),
            ]
        );
        let output: String = ev
            .iter()
            .filter_map(|e| match e {
                CaptureEvent::Output { id: 100, text } => Some(text.as_str()),
                _ => None,
            })
            .collect();
        assert_eq!(output, "running 1 test\ntest ok\n");
        assert!(ev.contains(&CaptureEvent::End {
            id: 100,
            exit_code: Some(101)
        }));
        assert!(ev.contains(&CaptureEvent::End {
            id: 101,
            exit_code: Some(0)
        }));
    }

    #[test]
    fn full_screen_programs_are_not_recorded() {
        let mut r = Recorder::new(0);
        let mut ev = r.feed(b"\x1b]133;A\x07\x1b]133;B\x07vim\x1b]133;C\x07before\n\x1b[?1049hSECRET SCREEN\n\x1b[?1049lafter\n\x1b]133;D;0\x07");
        ev.retain(|e| matches!(e, CaptureEvent::Output { .. }));
        let text: String = ev
            .iter()
            .map(|e| match e {
                CaptureEvent::Output { text, .. } => text.as_str(),
                _ => "",
            })
            .collect();
        assert_eq!(
            text,
            "before\n[full-screen program: output not recorded]\nafter\n"
        );
        assert!(!text.contains("SECRET"));
    }

    #[test]
    fn a_prompt_without_an_end_closes_the_record() {
        let mut r = Recorder::new(0);
        let ev = r.feed(b"\x1b]133;C\x07out\n\x1b]133;A\x07");
        assert_eq!(
            ev.last(),
            Some(&CaptureEvent::End {
                id: 0,
                exit_code: None
            })
        );
        // Output outside a command (the prompt itself) is not recorded.
        let ev = r.feed(b"user@host $ ");
        assert!(ev.is_empty());
    }

    #[test]
    fn vscode_command_lines() {
        let mut r = Recorder::new(0);
        let ev = r.feed(b"\x1b]633;E;echo a\\x3bb\x07\x1b]633;C\x07");
        assert_eq!(
            ev,
            vec![CaptureEvent::Start {
                id: 0,
                command: "echo a;b".into(),
                cwd: None
            }]
        );
    }
}
