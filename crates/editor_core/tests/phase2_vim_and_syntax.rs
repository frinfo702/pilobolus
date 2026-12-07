use editor_core::{
    Actor, Dialect, Document, HelixDialect, LanguageId, Mode, SyntaxOptions, VimDialect,
    parse_key_notation,
};
use proptest::prelude::*;
use std::ops::Range;
use std::sync::Arc;
use tree_sitter::Parser;

/// Feeds `keys` one at a time, letting the syntax tree catch up after each key as an idle
/// editor would.
fn run_keys<D: Dialect>(doc: &mut Document, dialect: &mut D, keys: &str) {
    let events = parse_key_notation(keys).expect("valid key notation");
    for ev in events {
        let cmds = dialect.on_key(ev);
        doc.execute_all(cmds);
        doc.parse_syntax_now();
    }
}

type NodeShape = (String, Range<usize>, tree_sitter::Point, tree_sitter::Point);

/// Every node's kind and position, so a wrong `InputEdit` shows up even when the s-expression
/// (which carries no positions) still matches.
fn tree_shape(tree: &tree_sitter::Tree) -> Vec<NodeShape> {
    let mut out = Vec::new();
    let mut cursor = tree.walk();
    loop {
        let node = cursor.node();
        out.push((
            node.kind().to_owned(),
            node.byte_range(),
            node.start_position(),
            node.end_position(),
        ));
        if cursor.goto_first_child() || cursor.goto_next_sibling() {
            continue;
        }
        loop {
            if !cursor.goto_parent() {
                return out;
            }
            if cursor.goto_next_sibling() {
                break;
            }
        }
    }
}

fn assert_tree_matches_fresh_parse(doc: &mut Document, lang: LanguageId) {
    doc.parse_syntax_now();
    let incremental = tree_shape(doc.syntax_tree().expect("syntax tree"));
    assert_eq!(
        incremental,
        tree_shape(&fresh_parse(lang, &doc.text())),
        "incremental tree diverged for {lang:?}"
    );
}

fn fresh_parse(lang: LanguageId, src: &str) -> tree_sitter::Tree {
    let mut parser = Parser::new();
    let ts_lang: tree_sitter::Language = match lang {
        LanguageId::Rust => tree_sitter_rust::LANGUAGE.into(),
        LanguageId::Lua => tree_sitter_lua::LANGUAGE.into(),
        LanguageId::Toml => tree_sitter_toml_ng::LANGUAGE.into(),
        LanguageId::Json => tree_sitter_json::LANGUAGE.into(),
        LanguageId::Python => tree_sitter_python::LANGUAGE.into(),
    };
    parser.set_language(&ts_lang).unwrap();
    parser.parse(src, None).unwrap()
}

#[test]
fn incremental_treesitter_matches_fresh_parse_across_edits_multicursor_undo_and_external() {
    // 1. Rust single-cursor + multicursor + undo/redo + external CRDT merge
    let initial =
        "fn alpha(x: i32) -> i32 {\n    let a = x + 1;\n    let b = x + 2;\n    a + b\n}\n";
    let mut doc = Document::new(initial);
    doc.set_language(Some(LanguageId::Rust));
    let base_snap = doc.snapshot().clone();
    let mut helix = HelixDialect::new();

    assert_tree_matches_fresh_parse(&mut doc, LanguageId::Rust);

    // Multi-cursor edit on lines 2 & 3 (`let a` / `let b` -> `let mut a` / `let mut b`)
    run_keys(&mut doc, &mut helix, "jwCimut <esc>");
    assert_tree_matches_fresh_parse(&mut doc, LanguageId::Rust);

    // External agent adds another function concurrently at the top
    let agent_src = format!("fn helper() -> bool {{ true }}\n{initial}");
    doc.apply_external_text_diff(&base_snap, &agent_src)
        .expect("external diff applied");
    assert_tree_matches_fresh_parse(&mut doc, LanguageId::Rust);

    // Undo human multicursor edit, then undo external edit, then redo both
    assert!(doc.undo_actor(Actor::Human));
    assert_tree_matches_fresh_parse(&mut doc, LanguageId::Rust);
    assert!(doc.undo_actor(Actor::External));
    assert_tree_matches_fresh_parse(&mut doc, LanguageId::Rust);
    assert!(doc.redo_actor(Actor::Human));
    assert_tree_matches_fresh_parse(&mut doc, LanguageId::Rust);

    // 2. Lua, TOML, JSON, Python incremental edits
    for (lang, src, keys) in [
        (
            LanguageId::Lua,
            "local function add(a, b)\n  return a + b\nend\n",
            "jwwi1 + <esc>",
        ),
        (
            LanguageId::Toml,
            "[package]\nname = \"demo\"\nversion = \"0.1.0\"\n",
            "jjf0r2",
        ),
        (
            LanguageId::Json,
            "{\"items\": [1, 2, 3], \"ok\": true}\n",
            "f1a, 9<esc>",
        ),
        (
            LanguageId::Python,
            "def add(a, b):\n    return a + b\n",
            "jwwi1 + <esc>",
        ),
    ] {
        let mut d = Document::new(src);
        d.set_language(Some(lang));
        let mut h = HelixDialect::new();
        run_keys(&mut d, &mut h, keys);
        assert_tree_matches_fresh_parse(&mut d, lang);
    }
}

#[test]
fn treesitter_text_objects_expand_shrink_and_feature_toggles() {
    let src = "// greeting helper\nfn greet(name: &str, times: usize) {\n    let msg = name;\n}\n";
    let mut doc = Document::new(src);
    doc.set_language(Some(LanguageId::Rust));
    let mut helix = HelixDialect::new();

    // `mic` inside comment trims "// "
    run_keys(&mut doc, &mut helix, "mic");
    let sel = doc.selections().primary();
    assert_eq!(&doc.text()[sel.from()..sel.to()], "greeting helper");

    // Jump to `name: &str` parameter (`j2fn`): `mia` and `maa` (around includes `, `)
    run_keys(&mut doc, &mut helix, "ggj2fnmia");
    let p_in = doc.selections().primary();
    assert_eq!(&doc.text()[p_in.from()..p_in.to()], "name: &str");
    run_keys(&mut doc, &mut helix, "maa");
    let p_ar = doc.selections().primary();
    assert_eq!(&doc.text()[p_ar.from()..p_ar.to()], "name: &str, ");

    // Inside statement (`mis`), inside block (`mib`), around function (`maf`)
    run_keys(&mut doc, &mut helix, "gg2jfmmis");
    let stmt = doc.selections().primary();
    assert_eq!(&doc.text()[stmt.from()..stmt.to()], "let msg = name;");
    run_keys(&mut doc, &mut helix, "mib");
    let blk = doc.selections().primary();
    assert!(doc.text()[blk.from()..blk.to()].contains("let msg = name;"));
    run_keys(&mut doc, &mut helix, "maf");
    let func = doc.selections().primary();
    assert!(doc.text()[func.from()..func.to()].starts_with("fn greet("));

    // `<A-o>` expand & `<A-i>` shrink stack round-trip
    run_keys(&mut doc, &mut helix, "gg2jfm;");
    let orig = doc.selections().primary();
    assert_eq!(&doc.text()[orig.from()..orig.to()], "m");
    run_keys(&mut doc, &mut helix, "<A-o><A-o><A-i><A-i>");
    let restored = doc.selections().primary();
    assert_eq!((restored.from(), restored.to()), (orig.from(), orig.to()));

    // The round-trip restores every cursor, not just the primary one
    let mut doc2 = Document::new("fn a() { let x = 1; }\nfn b() { let y = 2; }\n");
    doc2.set_language(Some(LanguageId::Rust));
    run_keys(&mut doc2, &mut helix, "gg2wC");
    let cursors = doc2.selections();
    assert_eq!(cursors.len(), 2);
    // One expand selects each function item: still two selections
    run_keys(&mut doc2, &mut helix, "<A-o>");
    assert_eq!(doc2.selections().len(), 2);
    assert_ne!(doc2.selections(), cursors);
    run_keys(&mut doc2, &mut helix, "<A-i>");
    assert_eq!(doc2.selections(), cursors);

    // Toggle syntax.highlight = false -> highlights empty, selection still works
    doc.set_syntax_options(SyntaxOptions {
        enabled: true,
        highlight: false,
        selection: true,
    });
    assert!(doc.highlight_lines(0, 4).iter().all(Vec::is_empty));
    run_keys(&mut doc, &mut helix, "ggj2fnmia");
    let p_in2 = doc.selections().primary();
    assert_eq!(&doc.text()[p_in2.from()..p_in2.to()], "name: &str");

    // Toggle syntax.selection = false -> highlights work, selection returns no AST change
    doc.set_syntax_options(SyntaxOptions {
        enabled: true,
        highlight: true,
        selection: false,
    });
    assert!(doc.highlight_lines(0, 4).iter().any(|v| !v.is_empty()));
    run_keys(&mut doc, &mut helix, "gg;");
    let before = doc.selections().primary();
    run_keys(&mut doc, &mut helix, "mic");
    assert_eq!(doc.selections().primary(), before);

    // Toggle syntax.enabled = false -> drops AST tree completely
    doc.set_syntax_options(SyntaxOptions {
        enabled: false,
        highlight: true,
        selection: true,
    });
    assert!(doc.syntax_tree().is_none());
    assert!(doc.highlight_lines(0, 4).iter().all(Vec::is_empty));
}

#[test]
fn vim_dialect_operators_motions_text_objects_visual_and_dot_repeat() {
    // 1. Word motions: `dw` stops at EOL, `cw` preserves trailing space, `de`, `db`
    let mut doc = Document::new("alpha beta\ngamma delta\n");
    let mut vim = VimDialect::new();
    run_keys(&mut doc, &mut vim, "cwONE<esc>");
    assert_eq!(doc.text(), "ONE beta\ngamma delta\n");
    run_keys(&mut doc, &mut vim, "wdw");
    assert_eq!(doc.text(), "ONE \ngamma delta\n");

    // 2. `dd` + `p` + `yy` + `P` linewise register & dot repeat
    let mut doc = Document::new("one\ntwo\nthree");
    let mut vim = VimDialect::new();
    run_keys(&mut doc, &mut vim, "ddp");
    assert_eq!(doc.text(), "two\none\nthree");
    run_keys(&mut doc, &mut vim, "yyP");
    assert_eq!(doc.text(), "two\none\none\nthree");

    // `dd` on final line without trailing newline removes preceding `\n` cleanly
    run_keys(&mut doc, &mut vim, "Gdd");
    assert_eq!(doc.text(), "two\none\none");

    // 3. Out-of-bounds `dj` on last line and failed `dfz` do not delete or clobber register `"`
    run_keys(&mut doc, &mut vim, "ggyyG");
    assert_eq!(doc.register_values('"'), Some(&["two\n".to_owned()][..]));
    run_keys(&mut doc, &mut vim, "djdfz");
    assert_eq!(doc.text(), "two\none\none");
    assert_eq!(doc.register_values('"'), Some(&["two\n".to_owned()][..]));

    // 4. `2d2w` count multiplication, `gUw`, `ci(`, `>`/`<`, Visual `v`/`V`, `.` repeat, `u`/`<C-r>`
    let mut doc = Document::new("a b c d e\nfn call(old_arg) {\n    x\n}\n");
    let mut vim = VimDialect::new();
    run_keys(&mut doc, &mut vim, "2d2w");
    assert_eq!(doc.text(), "e\nfn call(old_arg) {\n    x\n}\n");
    run_keys(&mut doc, &mut vim, "gUw");
    assert_eq!(doc.text(), "E\nfn call(old_arg) {\n    x\n}\n");

    run_keys(&mut doc, &mut vim, "jfoci(new_arg<esc>");
    assert_eq!(doc.text(), "E\nfn call(new_arg) {\n    x\n}\n");

    // Dot repeat on Insert session (`A!<esc>` then `.`)
    run_keys(&mut doc, &mut vim, "A!<esc>j.");
    assert_eq!(doc.text(), "E\nfn call(new_arg) {!\n    x!\n}\n");

    // Visual linewise `Vk` + `>` indents two lines, `u` undoes, `<C-r>` redoes
    run_keys(&mut doc, &mut vim, "Vk>");
    assert_eq!(doc.text(), "E\n    fn call(new_arg) {!\n        x!\n}\n");
    run_keys(&mut doc, &mut vim, "u");
    assert_eq!(doc.text(), "E\nfn call(new_arg) {!\n    x!\n}\n");
    run_keys(&mut doc, &mut vim, "<C-r>");
    assert_eq!(doc.text(), "E\n    fn call(new_arg) {!\n        x!\n}\n");
    assert_eq!(vim.mode(), Mode::Normal);

    // 5. `SyntaxProvider` compatibility check in `VimDialect` (`daf` via Tree-sitter)
    let mut rust_doc = Document::new("fn drop_me() { let a = 1; }\nfn keep() {}\n");
    rust_doc.set_language(Some(LanguageId::Rust));
    let mut vim = VimDialect::new();
    run_keys(&mut rust_doc, &mut vim, "lldaf");
    assert_eq!(rust_doc.text(), "\nfn keep() {}\n");
    let _ = Arc::new(0);
}

fn vim(text: &str, keys: &str) -> Document {
    let mut doc = Document::new(text);
    let mut dialect = VimDialect::new();
    run_keys(&mut doc, &mut dialect, keys);
    doc
}

#[test]
fn vim_linewise_change_keeps_an_empty_line_and_yanks_linewise() {
    assert_eq!(vim("aaa\nbbb\nccc\n", "Vcx<esc>").text(), "x\nbbb\nccc\n");
    assert_eq!(vim("aaa\nbbb\nccc\n", "Vjcx<esc>").text(), "x\nccc\n");
    assert_eq!(vim("aaa\nbbb\nccc\n", "cjx<esc>").text(), "x\nccc\n");
    assert_eq!(vim("aaa\nbbb\nccc\n", "jckx<esc>").text(), "x\nccc\n");
    assert_eq!(vim("aaa\nbbb\nccc\n", "ccx<esc>").text(), "x\nbbb\nccc\n");
    assert_eq!(vim("aaa\nbbb\nccc\n", "2ccx<esc>").text(), "x\nccc\n");
    assert_eq!(vim("aaa\n\nccc\n", "jccx<esc>").text(), "aaa\nx\nccc\n");
    // The last line has no line break to keep.
    assert_eq!(vim("aaa\nbbb", "jccx<esc>").text(), "aaa\nx");

    let doc = vim("aaa\nbbb\n", "ccx<esc>");
    assert_eq!(doc.register_values('"'), Some(&["aaa\n".to_owned()][..]));
}

#[test]
fn vim_replace_char_takes_a_count_and_skips_short_lines() {
    let doc = vim("abcdef\n", "3rx");
    assert_eq!(doc.text(), "xxxdef\n");
    assert_eq!(
        doc.selections().primary().from(),
        2,
        "cursor on last replaced char"
    );

    assert_eq!(vim("abc\n", "l5rx").text(), "abc\n");
    assert_eq!(vim("\nabc\n", "rx").text(), "\nabc\n");
    assert_eq!(vim("aあc\n", "2rx").text(), "xxc\n");
}

#[test]
fn vim_dot_count_replaces_the_original_count() {
    assert_eq!(vim("a b c d e f g h i\n", "3dw").text(), "d e f g h i\n");
    assert_eq!(vim("a b c d e f g h i\n", "3dw2.").text(), "f g h i\n");
    // The new count sticks for the next plain `.`.
    assert_eq!(vim("a b c d e f g h i\n", "3dw2..").text(), "h i\n");
    // `d2w` (count after the operator) is replaced the same way.
    assert_eq!(vim("a b c d e f g h i\n", "d2w.").text(), "e f g h i\n");
    assert_eq!(vim("a b c d e f g h i\n", "d2w3.").text(), "f g h i\n");
    // A motion between the change and `3.` is not part of the repeated change.
    assert_eq!(vim("a b c\nd e f g\n", "dwj03.").text(), "b c\ng\n");
    // Insert sessions repeat, including digits typed as text.
    assert_eq!(vim("x\ny\n", "A12<esc>j.").text(), "x12\ny12\n");
}

#[test]
fn insert_mode_tab_follows_the_document_tab_settings() {
    for (spaces, expected) in [(true, "ab  \n"), (false, "ab\t\n")] {
        let mut doc = Document::new("ab\n");
        doc.set_tab_config(4, spaces);
        let mut dialect = VimDialect::new();
        run_keys(&mut doc, &mut dialect, "A<tab><esc>");
        assert_eq!(doc.text(), expected);

        let mut doc = Document::new("ab\n");
        doc.set_tab_config(4, spaces);
        let mut dialect = HelixDialect::new();
        run_keys(&mut doc, &mut dialect, "A<tab><esc>");
        assert_eq!(doc.text(), expected);
    }
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(48))]
    #[test]
    fn prop_vim_dialect_preserves_utf8_and_selection_invariants(
        steps in prop::collection::vec(
            prop_oneof![
                Just("h".to_owned()),
                Just("l".to_owned()),
                Just("j".to_owned()),
                Just("k".to_owned()),
                Just("w".to_owned()),
                Just("b".to_owned()),
                Just("e".to_owned()),
                Just("ge".to_owned()),
                Just("0".to_owned()),
                Just("$".to_owned()),
                Just("dw".to_owned()),
                Just("dd".to_owned()),
                Just("dj".to_owned()),
                Just("dk".to_owned()),
                Just("x".to_owned()),
                Just("p".to_owned()),
                Just("v".to_owned()),
                Just("V".to_owned()),
                Just("iA<esc>".to_owned()),
                Just("cwB<esc>".to_owned()),
                Just(".".to_owned()),
                Just("u".to_owned()),
                Just("<C-r>".to_owned()),
            ],
            1..40,
        )
    ) {
        let mut doc = Document::new("alpha あいう\nbeta gamma\ndelta 🏳️‍🌈\n");
        let mut vim = VimDialect::new();
        for step in steps {
            run_keys(&mut doc, &mut vim, &step);
            let text = doc.text();
            let sel = doc.selections();
            prop_assert!(!sel.ranges().is_empty());
            for r in sel.ranges() {
                prop_assert!(r.from() <= r.to());
                prop_assert!(r.to() <= text.len());
                prop_assert!(text.is_char_boundary(r.from()));
                prop_assert!(text.is_char_boundary(r.to()));
            }
        }
    }
}
