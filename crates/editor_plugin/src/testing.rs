//! A [`Host`] that keeps buffers in memory, for testing plugins without an editor.
//!
//! ```ignore
//! let host = Arc::new(MockHost::default());
//! let buffer = host.open("hello\n");
//! let runtime = Runtime::new(host.clone(), 0, Limits::default())?;
//! let plugin = runtime.load(dir, &[Permission::BufferRead, Permission::BufferEdit])?;
//! runtime.block_on(plugin.run("upper", host.context(buffer)))?;
//! assert_eq!(host.text(buffer), "HELLO\n");
//! ```
//!
//! Each buffer has one view with the same id. Queries and language server requests answer
//! what [`MockHost::reply`] set, and are recorded.

use crate::{BufferInfo, CommandContext, EditError, Host, Level, Position, Selection, TextEdit};
use rustc_hash::FxHashMap;
use std::sync::Mutex;

/// Buffers, their views' selections, and what plugins posted and asked.
#[derive(Default)]
pub struct MockHost {
    state: Mutex<MockState>,
}

#[derive(Default)]
struct MockState {
    next_id: u64,
    buffers: FxHashMap<u64, MockBuffer>,
    messages: Vec<(String, Level, String)>,
    /// Query and language server requests, in order: the query JSON, or `lsp <method> <path>
    /// <params>`.
    requests: Vec<String>,
    replies: FxHashMap<String, Result<String, String>>,
}

struct MockBuffer {
    text: String,
    version: u64,
    selections: (Vec<Selection>, u32),
}

impl MockHost {
    /// Opens a buffer holding `text`, with a view of the same id, and returns the id.
    pub fn open(&self, text: &str) -> u64 {
        let mut s = self.state.lock().unwrap();
        s.next_id += 1;
        let id = s.next_id;
        let start = Position { line: 0, col: 0 };
        s.buffers.insert(
            id,
            MockBuffer {
                text: text.to_owned(),
                version: 1,
                selections: (
                    vec![Selection {
                        anchor: start,
                        head: start,
                    }],
                    0,
                ),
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

    /// The selections of `view` (a buffer's id) and the primary one's index.
    pub fn selections(&self, view: u64) -> (Vec<Selection>, u32) {
        self.state.lock().unwrap().buffers[&view].selections.clone()
    }

    /// Every `(plugin, level, text)` posted so far.
    pub fn messages(&self) -> Vec<(String, Level, String)> {
        self.state.lock().unwrap().messages.clone()
    }

    /// Answers the query whose JSON has `"kind":"<kind>"`, or the language server `method`,
    /// with `reply` from now on.
    pub fn reply(&self, kind_or_method: &str, reply: Result<String, String>) {
        let mut s = self.state.lock().unwrap();
        s.replies.insert(kind_or_method.to_owned(), reply);
    }

    /// The queries and language server requests made so far.
    pub fn requests(&self) -> Vec<String> {
        self.state.lock().unwrap().requests.clone()
    }

    /// A context for running a command on `buffer` (and its view) with the view's selections.
    pub fn context(&self, buffer: u64) -> CommandContext {
        let (selections, primary) = self.selections(buffer);
        let head = selections[primary as usize].head;
        CommandContext {
            buffer,
            view: buffer,
            args: String::new(),
            version: self.state.lock().unwrap().buffers[&buffer].version,
            cursor: head,
            selections,
            primary,
        }
    }

    fn answer(&self, key: &str, request: String) -> Result<String, String> {
        let mut s = self.state.lock().unwrap();
        s.requests.push(request);
        s.replies
            .get(key)
            .cloned()
            .unwrap_or_else(|| Err(format!("no reply set for {key}")))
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
                let start = offset(&b.text, e.range.start)?;
                let end = offset(&b.text, e.range.end)?;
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

    fn select(
        &self,
        view: u64,
        buffer: u64,
        version: u64,
        selections: Vec<Selection>,
        primary: u32,
    ) -> Result<(), EditError> {
        if view != buffer {
            return Err(EditError::Unavailable(
                "the view shows another buffer".to_owned(),
            ));
        }
        let mut s = self.state.lock().unwrap();
        let b = s
            .buffers
            .get_mut(&view)
            .ok_or_else(|| EditError::Unavailable("no such view".to_owned()))?;
        if b.version != version {
            return Err(EditError::Stale(b.version));
        }
        if primary as usize >= selections.len() {
            return Err(EditError::Invalid("primary is not a selection".to_owned()));
        }
        for sel in &selections {
            offset(&b.text, sel.anchor)?;
            offset(&b.text, sel.head)?;
        }
        b.selections = (selections, primary);
        Ok(())
    }

    fn query(&self, request: &str) -> Result<String, String> {
        let kind = serde_json::from_str::<serde_json::Value>(request)
            .ok()
            .and_then(|v| Some(v.get("kind")?.as_str()?.to_owned()))
            .ok_or("a query is a JSON object with a \"kind\"")?;
        self.answer(&kind, request.to_owned())
    }

    fn lsp(&self, path: &str, method: &str, params: &str) -> Result<String, String> {
        self.answer(method, format!("lsp {method} {path} {params}"))
    }

    fn message(&self, plugin: &str, level: Level, text: &str) {
        let mut s = self.state.lock().unwrap();
        s.messages.push((plugin.to_owned(), level, text.to_owned()));
    }
}

/// The byte offset of `at` in `text`.
fn offset(text: &str, at: Position) -> Result<usize, EditError> {
    let Position { line, col } = at;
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
    use crate::{BufferEvent, EventKind, Limits, Permission, Range, Runtime};
    use std::path::{Path, PathBuf};
    use std::sync::Arc;
    use std::time::Duration;

    const READ_EDIT: &[Permission] = &[Permission::BufferRead, Permission::BufferEdit];

    /// A copy of the sample plugin `plugin-example/<name>` under a temp dir, with its
    /// `plugin.toml` edited by `manifest`.
    fn sample(name: &str, tag: &str, manifest: impl Fn(String) -> String) -> PathBuf {
        let src = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../plugin-example")
            .join(name);
        let dir = std::env::temp_dir()
            .join(format!("pb-plugin-{tag}-{}", std::process::id()))
            .join(name);
        std::fs::create_dir_all(&dir).unwrap();
        let wasm = format!("{name}.wasm");
        std::fs::copy(src.join(&wasm), dir.join(&wasm)).unwrap();
        let toml = std::fs::read_to_string(src.join("plugin.toml")).unwrap();
        std::fs::write(dir.join("plugin.toml"), manifest(toml)).unwrap();
        dir
    }

    fn runtime(host: &Arc<MockHost>, limits: Limits) -> Runtime {
        Runtime::new(host.clone(), 0, limits).unwrap()
    }

    fn pos(line: u32, col: u32) -> Position {
        Position { line, col }
    }

    #[test]
    fn example_lists_commands_and_edits_with_the_version() {
        let host = Arc::new(MockHost::default());
        let rt = runtime(&host, Limits::default());
        let plugin = rt
            .load(&sample("example", "edit", |t| t), READ_EDIT)
            .unwrap();
        assert_eq!(
            plugin.commands(),
            ["upper", "count", "events", "nap", "spin", "crash"]
        );
        assert_eq!(plugin.granted(), READ_EDIT);

        let buf = host.open("hello world\nfoo\n");
        let out = rt.block_on(plugin.run("upper", host.context(buf)));
        assert_eq!(out, Ok(Some("uppercased 2 line(s)".to_owned())));
        assert_eq!(host.text(buf), "HELLO WORLD\nFOO\n");

        let out = rt.block_on(plugin.run("count", host.context(buf)));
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
    fn case_sort_and_trim_plugins_edit() {
        let host = Arc::new(MockHost::default());
        let rt = runtime(&host, Limits::default());
        let case = rt.load(&sample("case", "case", |t| t), READ_EDIT).unwrap();
        assert_eq!(
            case.commands(),
            ["upper", "lower", "snake", "kebab", "camel"]
        );
        let buf = host.open("hello world\n");
        let out = rt.block_on(case.run("upper", host.context(buf)));
        assert_eq!(out, Ok(Some("cased 1 selection(s)".to_owned())));
        assert_eq!(host.text(buf), "HELLO world\n");
        // The selection stays on the transformed word.
        let (sel, _) = host.selections(buf);
        assert_eq!(sel[0].anchor, pos(0, 0));
        assert_eq!(sel[0].head, pos(0, 5));
        let out = rt.block_on(case.run("snake", host.context(buf)));
        assert_eq!(out, Ok(Some("cased 1 selection(s)".to_owned())));
        assert_eq!(host.text(buf), "hello world\n");

        let sort = rt.load(&sample("sort", "sort", |t| t), READ_EDIT).unwrap();
        let buf2 = host.open("b\na\nc\n");
        let out = rt.block_on(sort.run("asc", host.context(buf2)));
        assert_eq!(out, Ok(Some("sorted 3 line(s)".to_owned())));
        assert_eq!(host.text(buf2), "a\nb\nc\n");
        let out = rt.block_on(sort.run("desc", host.context(buf2)));
        assert_eq!(out, Ok(Some("sorted 3 line(s)".to_owned())));
        assert_eq!(host.text(buf2), "c\nb\na\n");
        let out = rt.block_on(sort.run("unique", host.context(buf2)));
        assert_eq!(out, Ok(Some("sorted 3 line(s)".to_owned())));
        assert_eq!(host.text(buf2), "a\nb\nc\n");
        let dup = host.open("b\na\nb\n");
        let out = rt.block_on(sort.run("unique", host.context(dup)));
        assert_eq!(out, Ok(Some("sorted 2 line(s)".to_owned())));
        assert_eq!(host.text(dup), "a\nb\n");

        let trim = rt.load(&sample("trim", "trim", |t| t), READ_EDIT).unwrap();
        let buf3 = host.open("a  \nb\t\n");
        let out = rt.block_on(trim.run("trailing", host.context(buf3)));
        assert_eq!(out, Ok(Some("trimmed 2 line(s)".to_owned())));
        assert_eq!(host.text(buf3), "a\nb\n");
    }

    #[test]
    fn events_reach_the_plugin_in_order() {
        let host = Arc::new(MockHost::default());
        let rt = runtime(&host, Limits::default());
        let plugin = rt
            .load(&sample("example", "events", |t| t), READ_EDIT)
            .unwrap();
        assert_eq!(plugin.events().len(), 5);
        assert!(plugin.events().contains(&EventKind::Saved));

        let buf = host.open("x\n");
        for event in [BufferEvent::Opened(buf), BufferEvent::Saved(buf)] {
            assert_eq!(rt.block_on(plugin.on_event(event)), Ok(()));
        }
        let out = rt.block_on(plugin.run("events", host.context(buf)));
        assert_eq!(out, Ok(Some(format!("opened {buf}, saved {buf}"))));

        // Events need buffer.read: a plugin that asks for them without it is refused.
        let dir = sample("example", "events-noread", |t| {
            t.replace("\"buffer.read\", ", "")
        });
        let e = rt.load(&dir, READ_EDIT).err().unwrap();
        assert!(format!("{e:#}").contains("buffer.read"), "{e:#}");
    }

    #[test]
    fn stale_version_is_refused() {
        let host = MockHost::default();
        let buf = host.open("a\n");
        host.set_text(buf, "b\n");
        let edit = TextEdit {
            range: Range {
                start: pos(0, 0),
                end: pos(0, 1),
            },
            text: "c".to_owned(),
        };
        assert!(matches!(
            host.apply(buf, 1, vec![edit.clone()]),
            Err(EditError::Stale(2))
        ));
        assert_eq!(host.apply(buf, 2, vec![edit]).ok(), Some(3));
        assert_eq!(host.text(buf), "c\n");
        assert_eq!(host.apply(buf, 3, Vec::new()).ok(), Some(3));
        let sel = Selection {
            anchor: pos(0, 0),
            head: pos(0, 1),
        };
        assert!(matches!(
            host.select(buf, buf, 2, vec![sel], 0),
            Err(EditError::Stale(3))
        ));
    }

    #[test]
    fn surround_adds_and_deletes_a_pair_around_each_selection() {
        let host = Arc::new(MockHost::default());
        let rt = runtime(&host, Limits::default());
        let plugin = rt
            .load(&sample("surround", "surround", |t| t), READ_EDIT)
            .unwrap();
        let buf = host.open("one two\n");
        let select = |a: Position, h: Position| Selection { anchor: a, head: h };
        // `one` forwards and `two` backwards.
        let sels = vec![select(pos(0, 0), pos(0, 3)), select(pos(0, 7), pos(0, 4))];
        host.select(buf, buf, 1, sels, 1).unwrap();

        let ctx = |args: &str| CommandContext {
            args: args.to_owned(),
            ..host.context(buf)
        };
        let out = rt.block_on(plugin.run("add", ctx("(")));
        assert_eq!(out, Ok(Some("surrounded 2 selection(s)".to_owned())));
        assert_eq!(host.text(buf), "(one) (two)\n");
        assert_eq!(
            host.selections(buf),
            (
                vec![select(pos(0, 0), pos(0, 5)), select(pos(0, 11), pos(0, 6))],
                1
            )
        );

        let out = rt.block_on(plugin.run("delete", ctx("")));
        assert_eq!(out, Ok(Some("removed 2 pair(s)".to_owned())));
        assert_eq!(host.text(buf), "one two\n");

        let out = rt.block_on(plugin.run("add", ctx("abc")));
        assert!(out.is_err_and(|e| e.contains("usage")));

        // Touching selections share a column: each keeps its own pair.
        let buf = host.open("helloworld\n");
        let sels = vec![select(pos(0, 0), pos(0, 5)), select(pos(0, 5), pos(0, 10))];
        host.select(buf, buf, 1, sels, 0).unwrap();
        let ctx = CommandContext {
            args: "(".to_owned(),
            ..host.context(buf)
        };
        rt.block_on(plugin.run("add", ctx)).unwrap();
        assert_eq!(host.text(buf), "(hello)(world)\n");
        assert_eq!(
            host.selections(buf).0,
            [select(pos(0, 0), pos(0, 7)), select(pos(0, 7), pos(0, 14))]
        );

        // Selections from a version the buffer has moved past are refused, not misapplied.
        let stale = host.context(buf);
        host.set_text(buf, "x(hello)(world)\n");
        let out = rt.block_on(plugin.run("delete", stale));
        assert!(out.is_err_and(|e| e.contains("changed")));
    }

    #[test]
    fn todo_lists_through_the_query_permission() {
        let host = Arc::new(MockHost::default());
        let rt = runtime(&host, Limits::default());
        let granted = [Permission::BufferRead, Permission::Query];
        let plugin = rt.load(&sample("todo", "todo", |t| t), &granted).unwrap();
        host.reply(
            "grep",
            Ok(
                r#"{"kind":"hits","items":[{"path":"a.rs","line":2,"text":"  // TODO: x"}]}"#
                    .to_owned(),
            ),
        );
        let buf = host.open("x\n");
        let out = rt.block_on(plugin.run("list", host.context(buf)));
        assert_eq!(
            out,
            Ok(Some("1 to-do(s); they are in the messages".to_owned()))
        );
        assert_eq!(host.messages()[0].2, "a.rs:3: // TODO: x");
        assert!(host.requests()[0].contains(r#""kind":"grep""#));

        host.set_text(buf, "// TODO one\n// FIXME two\nTODOS\n");
        assert_eq!(
            rt.block_on(plugin.on_event(BufferEvent::Saved(buf))),
            Ok(())
        );
        assert_eq!(host.messages()[1].2, ": 2 to-do(s)");

        // Without the query permission the plugin, which imports `query`, is not loaded.
        let e = rt
            .load(
                &sample("todo", "todo-deny", |t| t),
                &[Permission::BufferRead],
            )
            .err()
            .unwrap();
        assert!(format!("{e}").contains("query"), "{e}");
    }

    #[test]
    fn ungranted_or_undeclared_permission_refuses_the_load() {
        let host = Arc::new(MockHost::default());
        let rt = runtime(&host, Limits::default());
        let dir = sample("example", "deny", |t| t);
        let e = rt.load(&dir, &[Permission::BufferRead]).err().unwrap();
        assert!(format!("{e}").contains("buffer.edit"), "{e}");
        assert!(format!("{e}").contains("allow it in init.lua"), "{e}");

        let dir = sample("example", "undeclared", |t| {
            t.replace(", \"buffer.edit\"", "")
        });
        let e = rt.load(&dir, READ_EDIT).err().unwrap();
        assert!(format!("{e}").contains("declare it in plugin.toml"), "{e}");
    }

    #[test]
    fn other_api_version_is_refused() {
        let host = Arc::new(MockHost::default());
        let rt = runtime(&host, Limits::default());
        let dir = sample("example", "api", |t| {
            t.replace("api = \"0.1\"", "api = \"0.2\"")
        });
        let e = rt.load(&dir, READ_EDIT).err().unwrap();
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
        let plugin = rt
            .load(&sample("example", "spin", |t| t), READ_EDIT)
            .unwrap();
        let buf = host.open("x\n");
        let ctx = |args: &str| CommandContext {
            args: args.to_owned(),
            ..host.context(buf)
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
