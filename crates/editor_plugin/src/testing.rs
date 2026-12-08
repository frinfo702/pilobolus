//! A [`Host`] that keeps buffers in memory, for testing plugins without an editor.
//!
//! ```ignore
//! let host = Arc::new(MockHost::default());
//! let buffer = host.open("hello\n");
//! let runtime = Runtime::new(host.clone(), 0, Limits::default())?;
//! let plugin = runtime.load(dir, &[Permission::BufferRead, Permission::BufferEdit])?;
//! runtime.block_on(plugin.run("upper", MockHost::context(buffer)))?;
//! assert_eq!(host.text(buffer), "HELLO\n");
//! ```

use crate::{BufferInfo, CommandContext, EditError, Host, Level, TextEdit};
use rustc_hash::FxHashMap;
use std::sync::Mutex;

/// Buffers and the messages plugins posted.
#[derive(Default)]
pub struct MockHost {
    state: Mutex<MockState>,
}

#[derive(Default)]
struct MockState {
    next_id: u64,
    buffers: FxHashMap<u64, MockBuffer>,
    messages: Vec<(String, Level, String)>,
}

struct MockBuffer {
    text: String,
    version: u64,
}

impl MockHost {
    /// Opens a buffer holding `text` and returns its id.
    pub fn open(&self, text: &str) -> u64 {
        let mut s = self.state.lock().unwrap();
        s.next_id += 1;
        let id = s.next_id;
        s.buffers.insert(
            id,
            MockBuffer {
                text: text.to_owned(),
                version: 1,
            },
        );
        id
    }

    /// Replaces a buffer's text as if someone else typed, bumping its version.
    pub fn set_text(&self, buffer: u64, text: &str) {
        let mut s = self.state.lock().unwrap();
        let b = s.buffers.get_mut(&buffer).expect("no such buffer");
        b.text = text.to_owned();
        b.version += 1;
    }

    pub fn text(&self, buffer: u64) -> String {
        self.state.lock().unwrap().buffers[&buffer].text.clone()
    }

    /// Every `(plugin, level, text)` posted so far.
    pub fn messages(&self) -> Vec<(String, Level, String)> {
        self.state.lock().unwrap().messages.clone()
    }

    /// A context for running a command on `buffer` with the cursor at the start.
    pub fn context(buffer: u64) -> CommandContext {
        CommandContext {
            buffer,
            args: String::new(),
            cursor_line: 0,
            cursor_col: 0,
        }
    }
}

impl Host for MockHost {
    fn info(&self, buffer: u64) -> Result<BufferInfo, String> {
        let s = self.state.lock().unwrap();
        let b = s.buffers.get(&buffer).ok_or("no such buffer")?;
        Ok(BufferInfo {
            path: None,
            language: None,
            version: b.version,
            line_count: b.text.lines().count() as u32,
            dirty: b.version > 1,
        })
    }

    fn lines(&self, buffer: u64, start: u32, end: u32) -> Result<Vec<String>, String> {
        let s = self.state.lock().unwrap();
        let b = s.buffers.get(&buffer).ok_or("no such buffer")?;
        Ok(b.text
            .lines()
            .skip(start as usize)
            .take(end.saturating_sub(start) as usize)
            .map(str::to_owned)
            .collect())
    }

    fn apply(&self, buffer: u64, version: u64, edits: Vec<TextEdit>) -> Result<u64, EditError> {
        let mut s = self.state.lock().unwrap();
        let b = s
            .buffers
            .get_mut(&buffer)
            .ok_or_else(|| EditError::Unavailable("no such buffer".to_owned()))?;
        if b.version != version {
            return Err(EditError::Stale(b.version));
        }
        let mut ranges = edits
            .iter()
            .map(|e| {
                let start = offset(&b.text, e.start_line, e.start_col)?;
                let end = offset(&b.text, e.end_line, e.end_col)?;
                (start <= end)
                    .then_some((start, end, e.text.as_str()))
                    .ok_or_else(|| EditError::Invalid("range ends before it starts".to_owned()))
            })
            .collect::<Result<Vec<_>, _>>()?;
        // Like the editor: inserting nothing changes nothing and keeps the version.
        ranges.retain(|&(start, end, text)| start < end || !text.is_empty());
        if ranges.is_empty() {
            return Ok(b.version);
        }
        ranges.sort_by_key(|r| r.0);
        if ranges.windows(2).any(|w| w[0].1 > w[1].0) {
            return Err(EditError::Invalid("edits overlap".to_owned()));
        }
        for (start, end, text) in ranges.into_iter().rev() {
            b.text.replace_range(start..end, text);
        }
        b.version += 1;
        Ok(b.version)
    }

    fn message(&self, plugin: &str, level: Level, text: &str) {
        let mut s = self.state.lock().unwrap();
        s.messages.push((plugin.to_owned(), level, text.to_owned()));
    }
}

/// The byte offset of `line`:`col` in `text`.
fn offset(text: &str, line: u32, col: u32) -> Result<usize, EditError> {
    let mut start = 0;
    for _ in 0..line {
        start += text[start..]
            .find('\n')
            .map(|i| i + 1)
            .ok_or_else(|| EditError::Invalid(format!("line {line} is past the end")))?;
    }
    let len = text[start..].find('\n').unwrap_or(text.len() - start);
    let at = start + col as usize;
    if col as usize > len || !text.is_char_boundary(at) {
        return Err(EditError::Invalid(format!(
            "column {col} is not in line {line}"
        )));
    }
    Ok(at)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Limits, Permission, Runtime};
    use std::path::{Path, PathBuf};
    use std::sync::Arc;
    use std::time::Duration;

    const ALL: &[Permission] = &[Permission::BufferRead, Permission::BufferEdit];

    /// A copy of `plugin-example` under a temp dir, with `plugin.toml` edited by `manifest`.
    fn example(tag: &str, manifest: impl Fn(String) -> String) -> PathBuf {
        let src = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../plugin-example");
        let dir = std::env::temp_dir()
            .join(format!("pb-plugin-{tag}-{}", std::process::id()))
            .join("example");
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::copy(src.join("example.wasm"), dir.join("example.wasm")).unwrap();
        let toml = std::fs::read_to_string(src.join("plugin.toml")).unwrap();
        std::fs::write(dir.join("plugin.toml"), manifest(toml)).unwrap();
        dir
    }

    fn runtime(host: &Arc<MockHost>, limits: Limits) -> Runtime {
        Runtime::new(host.clone(), 0, limits).unwrap()
    }

    #[test]
    fn example_lists_commands_and_edits_with_the_version() {
        let host = Arc::new(MockHost::default());
        let rt = runtime(&host, Limits::default());
        let plugin = rt.load(&example("edit", |t| t), ALL).unwrap();
        assert_eq!(
            plugin.commands(),
            ["upper", "count", "nap", "spin", "crash"]
        );
        assert_eq!(plugin.granted(), ALL);

        let buf = host.open("hello world\nfoo\n");
        let out = rt.block_on(plugin.run("upper", MockHost::context(buf)));
        assert_eq!(out, Ok(Some("uppercased 2 line(s)".to_owned())));
        assert_eq!(host.text(buf), "HELLO WORLD\nFOO\n");

        let out = rt.block_on(plugin.run("count", MockHost::context(buf)));
        assert_eq!(out, Ok(Some("2 line(s), 3 word(s)".to_owned())));
        assert_eq!(
            host.messages(),
            [(
                "example".to_owned(),
                Level::Info,
                "2 line(s), 3 word(s)".to_owned()
            )]
        );
    }

    #[test]
    fn stale_version_is_refused() {
        let host = MockHost::default();
        let buf = host.open("a\n");
        host.set_text(buf, "b\n");
        let edit = TextEdit {
            start_line: 0,
            start_col: 0,
            end_line: 0,
            end_col: 1,
            text: "c".to_owned(),
        };
        assert!(matches!(
            host.apply(buf, 1, vec![edit.clone()]),
            Err(EditError::Stale(2))
        ));
        assert_eq!(host.apply(buf, 2, vec![edit]).ok(), Some(3));
        assert_eq!(host.text(buf), "c\n");
        assert_eq!(host.apply(buf, 3, Vec::new()).ok(), Some(3));
    }

    #[test]
    fn ungranted_or_undeclared_permission_refuses_the_load() {
        let host = Arc::new(MockHost::default());
        let rt = runtime(&host, Limits::default());
        let dir = example("deny", |t| t);
        let e = rt.load(&dir, &[Permission::BufferRead]).err().unwrap();
        assert!(format!("{e}").contains("buffer.edit"), "{e}");
        assert!(format!("{e}").contains("allow it in init.lua"), "{e}");

        let dir = example("undeclared", |t| t.replace(", \"buffer.edit\"", ""));
        let e = rt.load(&dir, ALL).err().unwrap();
        assert!(format!("{e}").contains("declare it in plugin.toml"), "{e}");
    }

    #[test]
    fn other_api_version_is_refused() {
        let host = Arc::new(MockHost::default());
        let rt = runtime(&host, Limits::default());
        let dir = example("api", |t| t.replace("api = \"0.1\"", "api = \"0.2\""));
        let e = rt.load(&dir, ALL).err().unwrap();
        assert!(format!("{e}").contains("host API"), "{e}");
    }

    #[test]
    fn runaway_call_is_stopped_and_the_plugin_recovers() {
        let host = Arc::new(MockHost::default());
        let limits = Limits {
            time: Duration::from_millis(200),
            ..Limits::default()
        };
        let rt = runtime(&host, limits);
        let plugin = rt.load(&example("spin", |t| t), ALL).unwrap();
        let buf = host.open("x\n");
        let ctx = |args: &str| CommandContext {
            args: args.to_owned(),
            ..MockHost::context(buf)
        };
        // A short sleep finishes; a long one, a busy loop and a trap are each stopped, and the
        // next call gets a fresh instance.
        assert_eq!(
            rt.block_on(plugin.run("nap", ctx("1"))),
            Ok(Some("slept 1 ms".to_owned()))
        );
        for (command, args, error) in [
            ("nap", "100000", "time limit"),
            ("spin", "", "time limit"),
            ("crash", "", "crashed"),
        ] {
            let out = rt.block_on(plugin.run(command, ctx(args)));
            assert!(out.as_ref().is_err_and(|e| e.contains(error)), "{out:?}");
            let out = rt.block_on(plugin.run("count", ctx("")));
            assert_eq!(out, Ok(Some("1 line(s), 1 word(s)".to_owned())));
        }
    }
}
