use editor_core::{
    Actor, Command, Dialect, Document, EditCommand, HelixDialect, HistoryCommand, Mode,
    SelectionTransform, SyntaxNodeKind, SyntaxProvider, TextObjectScope, parse_key_notation,
};
use proptest::prelude::*;
use rope::Rope;
use std::ops::Range;
use std::sync::Arc;

fn run_keys(doc: &mut Document, dialect: &mut HelixDialect, keys: &str) {
    let events = parse_key_notation(keys).expect("valid key notation");
    for ev in events {
        let cmds = dialect.on_key(ev);
        doc.execute_all(cmds);
    }
}

struct MockSyntaxProvider;

impl SyntaxProvider for MockSyntaxProvider {
    fn syntax_object_range(
        &self,
        rope: &Rope,
        byte_offset: usize,
        kind: SyntaxNodeKind,
        scope: TextObjectScope,
    ) -> Option<Range<usize>> {
        if kind != SyntaxNodeKind::Function {
            return None;
        }
        let text = rope.to_string();
        let fn_start = text[..=byte_offset.min(text.len().saturating_sub(1))].rfind("fn ")?;
        let brace_open = fn_start + text[fn_start..].find('{')?;
        let brace_close = brace_open + text[brace_open..].find('}')?;
        if byte_offset < fn_start || byte_offset > brace_close {
            return None;
        }
        match scope {
            TextObjectScope::Around => Some(fn_start..brace_close + 1),
            TextObjectScope::Inside => Some(brace_open + 1..brace_close),
        }
    }

    fn expand_syntax_selection(&self, rope: &Rope, range: Range<usize>) -> Option<Range<usize>> {
        let text = rope.to_string();
        let fn_start = text.find("fn ")?;
        let brace_open = fn_start + text[fn_start..].find('{')?;
        let brace_close = brace_open + text[brace_open..].find('}')?;
        let inner = brace_open + 1..brace_close;
        let outer = fn_start..brace_close + 1;

        if range.start >= inner.start && range.end <= inner.end && range != inner {
            Some(inner)
        } else if range.start >= outer.start && range.end <= outer.end && range != outer {
            Some(outer)
        } else {
            None
        }
    }

    fn shrink_syntax_selection(&self, rope: &Rope, range: Range<usize>) -> Option<Range<usize>> {
        let text = rope.to_string();
        let fn_start = text.find("fn ")?;
        let brace_open = fn_start + text[fn_start..].find('{')?;
        let brace_close = brace_open + text[brace_open..].find('}')?;
        let inner = brace_open + 1..brace_close;
        if range.start <= inner.start && range.end >= inner.end && range != inner {
            Some(inner)
        } else {
            None
        }
    }
}

#[test]
fn test_helix_basic_motions_and_modal_undo() {
    let mut doc = Document::new("hello world\nsecond line");
    let mut helix = HelixDialect::new();

    // Move to "world" (`ww`), change word to "galaxy", escape back to Normal
    run_keys(&mut doc, &mut helix, "wwcgalaxy<esc>");
    assert_eq!(doc.text(), "hello galaxy\nsecond line");
    assert_eq!(doc.mode(), Mode::Normal);

    // Single 'u' reverts the entire `c` + insert session atomically
    run_keys(&mut doc, &mut helix, "u");
    assert_eq!(doc.text(), "hello world\nsecond line");

    // 'U' redoes it cleanly
    run_keys(&mut doc, &mut helix, "U");
    assert_eq!(doc.text(), "hello galaxy\nsecond line");
}

#[test]
fn test_helix_select_extend_yank_paste_and_lines() {
    let mut doc = Document::new("alpha beta gamma\n");
    let mut helix = HelixDialect::new();

    // Delete first word with `wd` (which yanks into default register `"`), move to end (`gl`) and paste
    run_keys(&mut doc, &mut helix, "wdglp");
    assert_eq!(doc.text(), "beta gammaalpha \n");

    // Select line with `x`, toggle case with `~`
    run_keys(&mut doc, &mut helix, "x~");
    assert_eq!(doc.text(), "BETA GAMMAALPHA \n");
}

#[test]
fn test_helix_text_objects_and_syntax_provider() {
    let mut doc = Document::new("fn greet() { let x = (1 + 2); }");
    doc.set_syntax_provider(Some(Arc::new(MockSyntaxProvider)));
    let mut helix = HelixDialect::new();

    // Jump to '1', select inside parens `mi(`, delete, insert "42"
    run_keys(&mut doc, &mut helix, "f1mi(c42<esc>");
    assert_eq!(doc.text(), "fn greet() { let x = (42); }");

    // Expand syntax selection `<A-o>` -> inside braces, then `<A-o>` -> whole function, shrink `<A-i>`
    run_keys(&mut doc, &mut helix, "<A-o>");
    let inner_sel = doc.selections().primary();
    assert_eq!(
        &doc.text()[inner_sel.from()..inner_sel.to()],
        " let x = (42); "
    );
    run_keys(&mut doc, &mut helix, "<A-o>");
    let fn_sel = doc.selections().primary();
    assert_eq!(
        &doc.text()[fn_sel.from()..fn_sel.to()],
        "fn greet() { let x = (42); }"
    );
    run_keys(&mut doc, &mut helix, "<A-i>");
    let shrunk_sel = doc.selections().primary();
    assert_eq!(
        &doc.text()[shrunk_sel.from()..shrunk_sel.to()],
        " let x = (42); "
    );

    // Direct `maf` deletes the entire function
    run_keys(&mut doc, &mut helix, "mafd");
    assert_eq!(doc.text(), "");
}

#[test]
fn test_grapheme_clusters_cjk_combining_and_zwj_emoji() {
    let text = "a\u{0301} 日本語 🏳️‍🌈 end";
    let mut doc = Document::new(text);
    let mut helix = HelixDialect::new();

    // Initial selection must cover the entire combining cluster "a\u{0301}" (3 bytes)
    let first = doc.selections().primary();
    assert_eq!(&doc.text()[first.from()..first.to()], "a\u{0301}");

    // Move right across spaces and CJK and ZWJ emoji without ever splitting a cluster
    run_keys(&mut doc, &mut helix, "ll");
    let cjk = doc.selections().primary();
    assert_eq!(&doc.text()[cjk.from()..cjk.to()], "日");

    // Move to the ZWJ flag emoji (4 steps right from '日') and delete it as one grapheme
    run_keys(&mut doc, &mut helix, "lllld");
    assert_eq!(doc.text(), "a\u{0301} 日本語  end");
}

#[test]
fn test_multicursor_spawn_split_and_simultaneous_edit() {
    let mut doc = Document::new("foo\nbar\nbaz");
    let mut helix = HelixDialect::new();

    // Select all lines (`%`), split on newlines (`<A-s>`), insert "let " at start of each
    run_keys(&mut doc, &mut helix, "%<A-s>ilet <esc>");
    assert_eq!(doc.text(), "let foo\nlet bar\nlet baz");
    assert_eq!(doc.selections().len(), 3);

    // Undo reverts all 3 cursors together atomically
    run_keys(&mut doc, &mut helix, "u");
    assert_eq!(doc.text(), "foo\nbar\nbaz");

    // Vertical copy cursor (`2C`) from line 0 and append "!"
    run_keys(&mut doc, &mut helix, "2CA!<esc>");
    assert_eq!(doc.text(), "foo!\nbar!\nbaz!");

    // Collapse to primary cursor with `,`
    run_keys(&mut doc, &mut helix, ",");
    assert_eq!(doc.selections().len(), 1);
}

#[test]
fn test_concurrent_external_diff_and_actor_isolated_undo() {
    // Initial shared state (also on disk)
    let mut doc = Document::new("line 1\nline 2\nline 3\nline 4\n");
    let disk_snapshot = doc.snapshot().clone();
    let mut helix = HelixDialect::new();

    // 1. Human moves to line 4 and inserts an unsaved human edit
    run_keys(&mut doc, &mut helix, "3jA // human<esc>");
    assert_eq!(doc.text(), "line 1\nline 2\nline 3\nline 4 // human\n");
    let human_cursor_before_ext = doc.selections().primary();

    // 2. External coding agent rewrites line 1 & inserts a line on the stale disk_snapshot
    let agent_disk_text = "line 1 [AGENT]\nline 1.5 [AGENT]\nline 2\nline 3\nline 4\n";
    let ext_tx = doc
        .apply_external_text_diff(&disk_snapshot, agent_disk_text)
        .expect("external diff should produce an operation");
    assert_eq!(ext_tx, 1);

    // 3. Both edits coexist conflict-free in the live CRDT buffer
    assert_eq!(
        doc.text(),
        "line 1 [AGENT]\nline 1.5 [AGENT]\nline 2\nline 3\nline 4 // human\n"
    );

    // Human cursor anchor stayed locked onto line 4's human edit despite lines inserted above!
    let human_cursor_after_ext = doc.selections().primary();
    assert!(human_cursor_after_ext.from() > human_cursor_before_ext.from());
    let line4_start = doc.text().find("line 4 // human").unwrap();
    assert!(human_cursor_after_ext.from() >= line4_start);

    // 4. Actor-isolated Undo: undoing Actor::External removes ONLY agent edits, keeping human edit!
    assert!(doc.undo_actor(Actor::External));
    assert_eq!(doc.text(), "line 1\nline 2\nline 3\nline 4 // human\n");

    // Redoing Actor::External brings back ONLY agent edits
    assert!(doc.redo_actor(Actor::External));
    assert_eq!(
        doc.text(),
        "line 1 [AGENT]\nline 1.5 [AGENT]\nline 2\nline 3\nline 4 // human\n"
    );

    // Undoing Actor::Human ('u') removes ONLY human edit, keeping agent edits!
    run_keys(&mut doc, &mut helix, "u");
    assert_eq!(
        doc.text(),
        "line 1 [AGENT]\nline 1.5 [AGENT]\nline 2\nline 3\nline 4\n"
    );

    // Redoing Actor::Human ('U') restores human edit alongside agent edits!
    run_keys(&mut doc, &mut helix, "U");
    assert_eq!(
        doc.text(),
        "line 1 [AGENT]\nline 1.5 [AGENT]\nline 2\nline 3\nline 4 // human\n"
    );
}

#[test]
fn test_direct_command_algebra_independent_of_dialect() {
    let mut doc = Document::new("one two three");
    doc.execute_all([
        Command::Select(SelectionTransform::MoveWordStart {
            dir: editor_core::Direction::Forward,
            kind: editor_core::WordKind::Word,
            count: 1,
            behavior: editor_core::MoveBehavior::Move,
        }),
        Command::History(HistoryCommand::BeginTransaction),
        Command::SetMode(Mode::Insert),
        Command::Edit(EditCommand::DeleteSelection { register: None }),
        Command::Edit(EditCommand::InsertText("ONE ".to_owned())),
        Command::SetMode(Mode::Normal),
        Command::History(HistoryCommand::CommitTransaction),
    ]);
    assert_eq!(doc.text(), "ONE two three");

    doc.execute(Command::History(HistoryCommand::Undo {
        actor: Actor::Human,
        count: 1,
    }));
    assert_eq!(doc.text(), "one two three");
}

#[test]
fn test_helix_extend_counts_brackets_indent_join_and_open_line() {
    let mut doc = Document::new("one two three four\n(abc [123])\n\npara two\nline two");
    let mut helix = HelixDialect::new();

    // `v` extend mode with `3w` selects across 3 words and `d` deletes them
    run_keys(&mut doc, &mut helix, "v3wd");
    assert_eq!(doc.text(), "four\n(abc [123])\n\npara two\nline two");
    assert_eq!(doc.mode(), Mode::Normal);

    // Move to line 2 (`j`), jump to `[` (`f[`), match bracket (`mm`), replace `]` with `}` (`r}`)
    run_keys(&mut doc, &mut helix, "jf[mmr}");
    assert_eq!(doc.text(), "four\n(abc [123})\n\npara two\nline two");

    // Indent line 2 (`>`), outdent (`<`)
    run_keys(&mut doc, &mut helix, ">");
    assert_eq!(doc.text(), "four\n    (abc [123})\n\npara two\nline two");
    run_keys(&mut doc, &mut helix, "<");
    assert_eq!(doc.text(), "four\n(abc [123})\n\npara two\nline two");

    // Goto paragraph (`3j`), select inside paragraph (`mip`), join lines (`J`)
    run_keys(&mut doc, &mut helix, "2jmipJ");
    assert_eq!(doc.text(), "four\n(abc [123})\n\npara two line two");

    // Open line below (`o`) and above (`O`), each atomic in undo
    run_keys(&mut doc, &mut helix, "obelow<esc>");
    assert_eq!(doc.text(), "four\n(abc [123})\n\npara two line two\nbelow");
    run_keys(&mut doc, &mut helix, "u");
    assert_eq!(doc.text(), "four\n(abc [123})\n\npara two line two");
    run_keys(&mut doc, &mut helix, "Oabove<esc>");
    assert_eq!(doc.text(), "four\n(abc [123})\n\nabove\npara two line two");
}

#[derive(Clone, Debug)]
enum FuzzStep {
    Keys(String),
    ExternalAppend(String),
    ExternalReplaceLine0(String),
    /// An agent rewrites the last line of the file on disk.
    DiskWriteLastLine(String),
    /// The human saves: the disk snapshot catches up with the buffer.
    Save,
    UndoHuman,
    RedoHuman,
    UndoExternal,
    RedoExternal,
}

fn fuzz_step_strategy() -> impl Strategy<Value = FuzzStep> {
    prop_oneof![
        prop_oneof![
            Just("h".to_owned()),
            Just("l".to_owned()),
            Just("j".to_owned()),
            Just("k".to_owned()),
            Just("w".to_owned()),
            Just("b".to_owned()),
            Just("e".to_owned()),
            Just("x".to_owned()),
            Just("d".to_owned()),
            Just("iX<esc>".to_owned()),
            Just("aY<esc>".to_owned()),
            Just("oZ<esc>".to_owned()),
            Just("v".to_owned()),
        ]
        .prop_map(FuzzStep::Keys),
        "[a-z]{1,6}".prop_map(FuzzStep::ExternalAppend),
        "[a-z]{1,6}".prop_map(FuzzStep::ExternalReplaceLine0),
        "[a-z]{1,6}".prop_map(FuzzStep::DiskWriteLastLine),
        Just(FuzzStep::Save),
        Just(FuzzStep::UndoHuman),
        Just(FuzzStep::RedoHuman),
        Just(FuzzStep::UndoExternal),
        Just(FuzzStep::RedoExternal),
    ]
}

proptest! {
    #[test]
    fn prop_interleaved_human_and_external_crdt_invariants(
        steps in prop::collection::vec(fuzz_step_strategy(), 1..40)
    ) {
        let mut doc = Document::new("alpha beta\ngamma delta\nepsilon");
        let mut helix = HelixDialect::new();
        let mut stale_snapshot = doc.snapshot().clone();

        for (idx, step) in steps.into_iter().enumerate() {
            match step {
                FuzzStep::Keys(keys) => run_keys(&mut doc, &mut helix, &keys),
                FuzzStep::ExternalAppend(s) => {
                    let mut text = stale_snapshot.text();
                    text.push('\n');
                    text.push_str(&s);
                    doc.apply_external_text_diff(&stale_snapshot, &text);
                }
                FuzzStep::ExternalReplaceLine0(s) => {
                    let old = stale_snapshot.text();
                    let rest = old.find('\n').map(|p| &old[p..]).unwrap_or("");
                    let new_text = format!("{s}{rest}");
                    doc.apply_external_text_diff(&stale_snapshot, &new_text);
                }
                FuzzStep::DiskWriteLastLine(s) => {
                    let disk = doc.disk_text();
                    let head = disk.rfind('\n').map_or("", |p| &disk[..=p]);
                    doc.apply_external_disk_write(&format!("{head}{s}"));
                }
                FuzzStep::Save => {
                    if helix.mode() == Mode::Insert {
                        run_keys(&mut doc, &mut helix, "<esc>");
                    }
                    doc.reset_disk_snapshot_to_buffer();
                    prop_assert!(!doc.is_dirty());
                }
                FuzzStep::UndoHuman => {
                    if helix.mode() == Mode::Insert {
                        run_keys(&mut doc, &mut helix, "<esc>");
                    }
                    doc.undo_actor(Actor::Human);
                }
                FuzzStep::RedoHuman => {
                    doc.redo_actor(Actor::Human);
                }
                FuzzStep::UndoExternal => {
                    doc.undo_actor(Actor::External);
                }
                FuzzStep::RedoExternal => {
                    doc.redo_actor(Actor::External);
                }
            }

            if idx % 5 == 0 {
                stale_snapshot = doc.snapshot().clone();
            }

            // Every external operation applies at once: none waits on a version it lacks.
            prop_assert!(!doc.has_deferred_ops());

            // Verify selection invariants on every step
            let text = doc.text();
            let sel = doc.selections();
            prop_assert!(!sel.ranges().is_empty());
            prop_assert!(sel.primary_index() < sel.len());
            let mut prev_to = 0usize;
            for (r_idx, r) in sel.ranges().iter().enumerate() {
                prop_assert!(r.from() <= r.to());
                prop_assert!(r.to() <= text.len());
                prop_assert!(text.is_char_boundary(r.from()));
                prop_assert!(text.is_char_boundary(r.to()));
                if r_idx > 0 {
                    prop_assert!(r.from() >= prev_to);
                }
                prev_to = r.to();
            }
        }
    }
}

fn ranges(doc: &Document) -> Vec<(usize, usize)> {
    doc.selections()
        .ranges()
        .iter()
        .map(|r| (r.anchor, r.head))
        .collect()
}

#[test]
fn test_replace_keeps_line_endings_and_counts_graphemes() {
    let mut doc = Document::new("ab\ncd\n");
    let mut helix = HelixDialect::new();
    run_keys(&mut doc, &mut helix, "%rz");
    assert_eq!(doc.text(), "zz\nzz\n");

    // Block cursor on a blank line: replacing the newline itself is a no-op.
    let mut doc = Document::new("a\n\nb");
    let mut helix = HelixDialect::new();
    run_keys(&mut doc, &mut helix, "jrz");
    assert_eq!(doc.text(), "a\n\nb");

    // One grapheme (base + combining mark, ZWJ emoji) becomes one replacement char.
    let mut doc = Document::new("a\u{0301}b");
    let mut helix = HelixDialect::new();
    run_keys(&mut doc, &mut helix, "rx");
    assert_eq!(doc.text(), "xb");
    let mut doc = Document::new("👨\u{200D}👩\u{200D}👧!");
    let mut helix = HelixDialect::new();
    run_keys(&mut doc, &mut helix, "rx");
    assert_eq!(doc.text(), "x!");
}

#[test]
fn test_repeated_x_extends_line_selection() {
    let mut doc = Document::new("one\ntwo\nthree\nfour\n");
    let mut helix = HelixDialect::new();
    run_keys(&mut doc, &mut helix, "x");
    assert_eq!(ranges(&doc), vec![(0, 4)]);
    run_keys(&mut doc, &mut helix, "x");
    assert_eq!(ranges(&doc), vec![(0, 8)]);
    run_keys(&mut doc, &mut helix, "d");
    assert_eq!(doc.text(), "three\nfour\n");

    // A count on an already line-wise selection extends by that many lines.
    let mut doc = Document::new("one\ntwo\nthree\nfour\n");
    let mut helix = HelixDialect::new();
    run_keys(&mut doc, &mut helix, "x2xd");
    assert_eq!(doc.text(), "four\n");

    // Extending past the last line clamps to the end of the document.
    let mut doc = Document::new("a\nb");
    doc.execute(Command::Select(SelectionTransform::SelectLine { count: 0 }));
    doc.execute(Command::Select(SelectionTransform::SelectLine {
        count: u32::MAX,
    }));
    assert_eq!(ranges(&doc), vec![(0, 3)]);
}

#[test]
fn test_vertical_motion_keeps_display_column_across_multibyte_lines() {
    let mut doc = Document::new("abcde\nあいう\nxyz12\n");
    let mut helix = HelixDialect::new();
    // From `c` (display col 2) down onto `い` (display cols 2..4), then down onto `z` (col 2).
    run_keys(&mut doc, &mut helix, "llj");
    let primary = doc.selections().primary();
    assert_eq!(&doc.text()[primary.from()..primary.to()], "い");
    run_keys(&mut doc, &mut helix, "j");
    let primary = doc.selections().primary();
    assert_eq!(&doc.text()[primary.from()..primary.to()], "z");

    // From `d` (display col 3) down onto `い` (which covers cols 2..4) preserves goal_column = 3
    // and lands on `1` (col 3) on the next line down.
    run_keys(&mut doc, &mut helix, "gglllj");
    let primary = doc.selections().primary();
    assert_eq!(&doc.text()[primary.from()..primary.to()], "い");
    run_keys(&mut doc, &mut helix, "j");
    let primary = doc.selections().primary();
    assert_eq!(&doc.text()[primary.from()..primary.to()], "1");
}

#[test]
fn test_consecutive_external_disk_writes_preserve_human_edits() {
    let mut doc = Document::new("one\ntwo\nthree\nfour\n");
    let mut helix = HelixDialect::new();
    assert!(!doc.is_dirty());

    // Human makes an unsaved edit on line 4
    run_keys(&mut doc, &mut helix, "3jA // local<esc>");
    assert!(doc.is_dirty());

    // External agent rewrites line 1 twice in a row on disk (unaware of human's unsaved edit)
    doc.apply_external_disk_write("ONE\ntwo\nthree\nfour\n")
        .expect("first write");
    doc.apply_external_disk_write("ONE\nTWO\nthree\nfour\n")
        .expect("second write");

    assert_eq!(doc.text(), "ONE\nTWO\nthree\nfour // local\n");
    assert_eq!(doc.disk_text(), "ONE\nTWO\nthree\nfour\n");
    assert!(doc.is_dirty());

    // Undoing external edits removes only agent's second write, then first write
    assert!(doc.undo_actor(Actor::External));
    assert_eq!(doc.text(), "ONE\ntwo\nthree\nfour // local\n");
    assert!(doc.undo_actor(Actor::External));
    assert_eq!(doc.text(), "one\ntwo\nthree\nfour // local\n");
}

#[test]
fn test_repeated_copy_selection_keeps_adding_cursors() {
    let mut doc = Document::new("a\nb\nc\nd\n");
    let mut helix = HelixDialect::new();
    run_keys(&mut doc, &mut helix, "CC");
    assert_eq!(ranges(&doc), vec![(0, 1), (2, 3), (4, 5)]);
    assert_eq!(doc.selections().primary_index(), 2);

    // Lines too short for the column are skipped, not clamped.
    let mut doc = Document::new("abc\nx\nxyz\n");
    let mut helix = HelixDialect::new();
    run_keys(&mut doc, &mut helix, "llC");
    assert_eq!(ranges(&doc), vec![(2, 3), (8, 9)]);
}

#[test]
fn test_delete_counts_larger_than_cursor_gap_coalesce() {
    // Three cursors at the end of each line; deleting 4 graphemes back from each
    // overlaps the neighbouring deletions, which must merge instead of panicking.
    let mut doc = Document::new("ab\ncd\nef");
    let mut helix = HelixDialect::new();
    run_keys(&mut doc, &mut helix, "CCA");
    assert_eq!(doc.selections().len(), 3);
    doc.execute(Command::Edit(EditCommand::DeleteBackward { count: 4 }));
    assert_eq!(doc.text(), "");
    assert_eq!(ranges(&doc), vec![(0, 0)]);

    let mut doc = Document::new("ab\ncd\nef");
    let mut helix = HelixDialect::new();
    run_keys(&mut doc, &mut helix, "CCi");
    // Cursors at 0, 3, 6 delete 0..4, 3..7, 6..8: one merged deletion of everything.
    doc.execute(Command::Edit(EditCommand::DeleteForward { count: 4 }));
    assert_eq!(doc.text(), "");
    assert_eq!(ranges(&doc), vec![(0, 0)]);
}

#[test]
fn test_external_edits_reject_invalid_ranges() {
    let mut doc = Document::new("héllo world");
    let base = doc.snapshot().clone();
    assert!(
        doc.apply_external_edits(&base, [(0..5, "A"), (3..8, "B")])
            .is_err()
    );
    assert!(doc.apply_external_edits(&base, [(3..99, "A")]).is_err());
    assert!(doc.apply_external_edits(&base, [(2..3, "A")]).is_err());
    assert_eq!(doc.text(), "héllo world");
    assert_eq!(doc.external_undo_depth(), 0);

    let tx = doc
        .apply_external_edits(&base, [(7..12, "there"), (0..6, "hi")])
        .expect("valid edits");
    assert!(tx.is_some());
    assert_eq!(doc.text(), "hi there");
    assert_eq!(doc.apply_external_edits(&base, [(0..0, "")]).unwrap(), None);
}

#[test]
fn test_pending_states_ignore_ctrl_and_alt_chords() {
    let mut doc = Document::new("abc");
    let mut helix = HelixDialect::new();
    for keys in ["f<C-c>", "r<A-x>", "\"<C-a>", "mi<C-w>"] {
        let cmds: Vec<Command> = parse_key_notation(keys)
            .unwrap()
            .into_iter()
            .flat_map(|ev| helix.on_key(ev))
            .collect();
        assert!(cmds.is_empty(), "{keys} produced {cmds:?}");
    }
    // The register prefix was aborted, so a plain yank still targets `"`.
    run_keys(&mut doc, &mut helix, "y");
    assert_eq!(doc.register_values('"'), Some(&["a".to_owned()][..]));
}

#[test]
fn test_human_undo_skips_external_disk_writes() {
    let mut doc = Document::new("one\ntwo\n");
    let mut helix = HelixDialect::new();
    run_keys(&mut doc, &mut helix, "jA // mine<esc>");
    doc.apply_external_disk_write("ONE\ntwo\n")
        .expect("agent write");
    assert_eq!(doc.text(), "ONE\ntwo // mine\n");

    // `u` takes back the human's edit and nothing else; a second `u` has nothing left.
    assert!(doc.undo_actor(Actor::Human));
    assert_eq!(doc.text(), "ONE\ntwo\n");
    assert!(!doc.undo_actor(Actor::Human));
    assert_eq!(doc.text(), "ONE\ntwo\n");
    assert!(doc.redo_actor(Actor::Human));
    assert_eq!(doc.text(), "ONE\ntwo // mine\n");
}

#[test]
fn test_disk_write_after_external_undo_applies_at_once() {
    let mut doc = Document::new("a\nb\n");
    doc.apply_external_disk_write("A\nb\n")
        .expect("first write");
    assert!(doc.undo_actor(Actor::External));
    assert_eq!(doc.text(), "a\nb\n");

    // The agent writes again on top of what it last wrote; its undone line stays undone.
    doc.apply_external_disk_write("A\nB\n")
        .expect("second write");
    assert!(!doc.has_deferred_ops());
    assert_eq!(doc.text(), "a\nB\n");
    assert_eq!(doc.disk_text(), "A\nB\n");
}

/// The line diff slides `a\n` deletions past an equal blank line, which leaves the
/// insertion after it claiming a position inside them; the write must still merge in order.
#[test]
fn test_disk_write_merges_a_line_diff_that_slid_its_edits() {
    for (first, second) in [
        ("a\na\n\n", "\n\n\n"),
        ("x\na\na\n\ny\n", "x\n\n\n\ny\n\na"),
    ] {
        let mut doc = Document::new("");
        assert!(doc.apply_external_disk_write(first).is_some());
        assert!(doc.apply_external_disk_write(second).is_some());
        assert_eq!(doc.text(), second);
        assert_eq!(doc.disk_text(), second);
        assert!(!doc.has_deferred_ops());
    }
}

#[test]
fn test_outside_edits_do_not_shift_later_disk_writes() {
    // An outside edit reaches the buffer but not the disk branch; the disk writes after it
    // must still delete what they deleted on disk.
    let mut doc = Document::new("ab\nc");
    let base = doc.snapshot().clone();
    doc.apply_external_edits(&base, [(0..0, "xyz\n")]).unwrap();
    doc.apply_external_disk_write("c").expect("first write");
    assert_eq!(doc.text(), "xyz\nc");
    doc.apply_external_disk_write("").expect("second write");
    assert_eq!(doc.text(), "xyz\n");
    assert_eq!(doc.disk_text(), "");

    // Placed off by the outside insertion, the second write used to split a character.
    let mut doc = Document::new("ab\n ");
    let base = doc.snapshot().clone();
    doc.apply_external_text_diff(&base, "日本\nab\n ");
    doc.apply_external_disk_write(" ").expect("first write");
    doc.apply_external_disk_write("").expect("second write");
    assert_eq!(doc.text(), "日本\n");
    assert!(!doc.has_deferred_ops());
}

#[test]
fn test_linewise_paste_gives_each_cursor_its_own_value() {
    let mut doc = Document::new("a\nb\nc\n");
    let mut helix = HelixDialect::new();
    run_keys(&mut doc, &mut helix, "C");
    assert_eq!(doc.selections().len(), 2);
    doc.execute_all(vec![
        Command::Edit(EditCommand::YankLinewise { register: 'a' }),
        Command::Edit(EditCommand::Paste {
            direction: editor_core::Direction::Forward,
            register: 'a',
            count: 1,
        }),
    ]);
    assert_eq!(doc.text(), "a\na\nb\nb\nc\n");
}
