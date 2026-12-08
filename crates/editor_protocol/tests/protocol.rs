use editor_protocol::parse_key_notation;
use editor_protocol::{
    ClientConfigSpec, ClientMessage, DocumentId, InputEvent, KeyCode, KeyEvent, LayoutOptions,
    LinePatchOp, MAX_FRAME_BYTES, MessageReceiver, MessageSender, Mode, Modifiers,
    PROTOCOL_VERSION, PromptView, ServerMessage, SpanKind, TextPoint, ThemeWireSpec, ViewDiff,
    ViewId, ViewSelection, ViewportSize, ViewportState, VisibleLine, WireCellStyle, WireColor,
    byte_col_to_visual_pos, grapheme_display_width, grapheme_display_width_with_tab,
    gutter_width_for, memory_transport_pair, read_frame, sanitize_grapheme_for_display,
    str_display_width, str_display_width_with_tab, text_area_width_for, wrap_line,
    wrap_line_with_tab, write_frame,
};
use proptest::prelude::*;
use std::io::Cursor;

#[test]
fn display_width_covers_unicode_tabs_and_controls() {
    assert_eq!(grapheme_display_width("a", 0), 1);
    assert_eq!(grapheme_display_width("a\u{0301}", 0), 1);
    assert_eq!(grapheme_display_width("日", 0), 2);
    assert_eq!(grapheme_display_width("🏳️‍🌈", 0), 2);
    assert_eq!(grapheme_display_width("👨\u{200D}👩\u{200D}👧", 0), 2);
    assert_eq!(grapheme_display_width("🇯🇵", 0), 2);

    // Tab stops every 4 cells
    assert_eq!(grapheme_display_width("\t", 0), 4);
    assert_eq!(grapheme_display_width("\t", 1), 3);
    assert_eq!(grapheme_display_width("\t", 3), 1);
    assert_eq!(grapheme_display_width("\t", 4), 4);

    // Control characters and standalone zero-width marks sanitize to U+FFFD with width 1
    let (esc_disp, esc_w) = sanitize_grapheme_for_display("\x1b", 0, 4);
    assert_eq!(esc_disp, "\u{FFFD}");
    assert_eq!(esc_w, 1);
    let (zw_disp, zw_w) = sanitize_grapheme_for_display("\u{200B}", 0, 4);
    assert_eq!(zw_disp, "\u{FFFD}");
    assert_eq!(zw_w, 1);

    assert_eq!(str_display_width("a\u{0301} 日本語 🏳️‍🌈"), 11);
}

#[test]
fn soft_wrap_handles_exact_width_wide_chars_and_width_one() {
    // Empty line still produces one row with EOL slot at col 0
    let empty_rows = wrap_line("", 4);
    assert_eq!(empty_rows.len(), 1);
    assert!(empty_rows[0].has_eol_slot);
    assert_eq!(empty_rows[0].eol_col, 0);

    // Exact width opens a trailing EOL slot row so cursor at EOL never overflows
    let exact_rows = wrap_line("abcd", 4);
    assert_eq!(exact_rows.len(), 2);
    assert!(!exact_rows[0].has_eol_slot);
    assert!(exact_rows[1].has_eol_slot);
    assert_eq!(exact_rows[1].eol_col, 0);
    assert_eq!(byte_col_to_visual_pos("abcd", 3, 4), (0, 3));
    assert_eq!(byte_col_to_visual_pos("abcd", 4, 4), (1, 0));

    // Wide char at col 1 of width-2 line wraps cleanly to row 1
    let wide_rows = wrap_line("aあ", 2);
    assert_eq!(wide_rows.len(), 3);
    assert_eq!(wide_rows[0].cells[0].display, "a");
    assert_eq!(wide_rows[1].cells[0].display, "あ");
    assert_eq!(wide_rows[1].cells[0].width, 2);
    assert!(wide_rows[2].has_eol_slot);

    // Width 1 substitutes wide char with single-cell ellipsis so progress is guaranteed
    let narrow_rows = wrap_line("あ", 1);
    assert_eq!(narrow_rows.len(), 2);
    assert_eq!(narrow_rows[0].cells[0].display, "\u{2026}");
    assert_eq!(narrow_rows[0].cells[0].width, 1);

    // Narrow tab wraps cleanly and matches clamped width
    let tab_rows = wrap_line("a\t", 2);
    assert_eq!(tab_rows.len(), 3);
    assert_eq!(tab_rows[1].cells[0].display, "  ");
    assert_eq!(tab_rows[1].cells[0].width, 2);
}

#[test]
fn soft_wrap_keeps_a_wrapped_tab_visible_on_rows_256_cells_or_wider() {
    // At col 255 of a 256-cell row a 3-wide tab does not fit and wraps to the next row,
    // where it must keep its full width.
    let line = format!("{}\t", "a".repeat(255));
    let rows = wrap_line_with_tab(&line, 256, 3);
    let tab = &rows[1].cells[0];
    assert_eq!((tab.col, tab.width, &*tab.display), (0, 3, "   "));
    assert_eq!(rows[1].eol_col, 3);
}

#[test]
fn frame_codec_round_trips_and_rejects_oversized_frames() {
    let (mut client_end, mut server_end) = memory_transport_pair();
    let hello = ClientMessage::Hello {
        protocol_version: PROTOCOL_VERSION,
        client_name: "test".to_owned(),
    };
    client_end.send(&hello).unwrap();
    let received: Option<ClientMessage> = server_end.recv().unwrap();
    assert_eq!(received, Some(hello));

    let diff = ServerMessage::ViewUpdate(Box::new(ViewDiff {
        view_id: ViewId(1),
        document_id: DocumentId(1),
        revision: 1,
        ack_seq: 42,
        is_full: true,
        viewport: ViewportState {
            top_line: 0,
            sub_line_row_offset: 0,
            total_lines: 1,
            size: ViewportSize::new(80, 24),
        },
        mode: Mode::Normal,
        dirty: false,
        title: Some("scratch".to_owned()),
        line_ops: vec![LinePatchOp::Splice {
            index: 0,
            delete_count: 0,
            insert: vec![VisibleLine::plain("hello")],
        }],
        selections: vec![ViewSelection {
            start: TextPoint::new(0, 0),
            end: TextPoint::new(0, 1),
            cursor: TextPoint::new(0, 0),
            is_primary: true,
        }],
        prompt: None,
        status_message: None,
        picker: None,
        popup: None,
        indicators: Vec::new(),
        read_only: false,
    }));

    let mut wire = Vec::new();
    write_frame(&mut wire, &diff).unwrap();
    let mut cur = Cursor::new(wire);
    let decoded: Option<ServerMessage> = read_frame(&mut cur).unwrap();
    assert_eq!(decoded, Some(diff));
    let eof: Option<ServerMessage> = read_frame(&mut cur).unwrap();
    assert_eq!(eof, None);

    // Reject oversized length header without allocating
    let bad_len = (MAX_FRAME_BYTES as u32 + 1).to_le_bytes();
    let mut bad_cur = Cursor::new(bad_len);
    let err = read_frame::<_, ClientMessage>(&mut bad_cur).unwrap_err();
    assert!(err.to_string().contains("exceeds MAX_FRAME_BYTES"));

    // Verify InputEvent serialization
    let key = InputEvent::Key(KeyEvent::new(KeyCode::Char('x'), Modifiers::CTRL));
    let mut key_wire = Vec::new();
    write_frame(&mut key_wire, &key).unwrap();
    let decoded_key: Option<InputEvent> = read_frame(&mut Cursor::new(key_wire)).unwrap();
    assert_eq!(decoded_key, Some(key));
}

fn key_code_strategy() -> impl Strategy<Value = KeyCode> {
    prop_oneof![
        any::<char>()
            .prop_filter("control chars are logged escaped", |c| !c.is_control())
            .prop_map(KeyCode::Char),
        prop::sample::select(vec![
            KeyCode::Enter,
            KeyCode::Escape,
            KeyCode::Backspace,
            KeyCode::Delete,
            KeyCode::Tab,
            KeyCode::Up,
            KeyCode::Down,
            KeyCode::Left,
            KeyCode::Right,
            KeyCode::Home,
            KeyCode::End,
            KeyCode::PageUp,
            KeyCode::PageDown,
        ]),
    ]
}

proptest! {
    /// A key sequence copied from a server log parses back to the same keys.
    #[test]
    fn key_display_round_trips_through_notation(
        keys in prop::collection::vec(
            (key_code_strategy(), any::<(bool, bool, bool)>()).prop_map(|(code, (c, a, s))| {
                let mut mods = Modifiers::NONE;
                if c { mods = mods | Modifiers::CTRL; }
                if a { mods = mods | Modifiers::ALT; }
                if s { mods = mods | Modifiers::SHIFT; }
                KeyEvent::new(code, mods)
            }),
            0..8,
        )
    ) {
        let logged: String = keys.iter().map(ToString::to_string).collect();
        prop_assert_eq!(parse_key_notation(&logged).unwrap(), keys, "logged as {:?}", logged);
    }
}

#[test]
fn messages_summarize_on_one_line() {
    let key = ClientMessage::Input {
        view_id: ViewId(1),
        seq: 7,
        event: InputEvent::Key(KeyEvent::ctrl('s')),
    };
    assert_eq!(key.to_string(), "key view-1 seq=7 <C-s>");

    let paste = ClientMessage::Input {
        view_id: ViewId(1),
        seq: 8,
        event: InputEvent::Paste("line one\nline two".into()),
    };
    assert_eq!(paste.to_string(), "paste view-1 seq=8 bytes=17");

    let error = ServerMessage::Error {
        view_id: None,
        message: "boom".into(),
    };
    assert_eq!(error.to_string(), "error: boom");

    // A control character keeps its modifiers and is escaped so the log line stays whole.
    let ctrl_control = KeyEvent::new(KeyCode::Char('\u{1}'), Modifiers::CTRL);
    assert_eq!(ctrl_control.to_string(), "<C-\\u{1}>");

    // Line counts add up across every splice in the update.
    let update = ServerMessage::ViewUpdate(Box::new(ViewDiff {
        view_id: ViewId(2),
        document_id: DocumentId(1),
        revision: 9,
        ack_seq: 4,
        is_full: false,
        viewport: ViewportState {
            top_line: 3,
            sub_line_row_offset: 0,
            total_lines: 40,
            size: ViewportSize::new(80, 24),
        },
        mode: Mode::Insert,
        dirty: true,
        title: None,
        line_ops: vec![
            LinePatchOp::Splice {
                index: 0,
                delete_count: 1,
                insert: vec![VisibleLine::plain("a"), VisibleLine::plain("b")],
            },
            LinePatchOp::Splice {
                index: 5,
                delete_count: 2,
                insert: vec![VisibleLine::plain("c")],
            },
        ],
        selections: Vec::new(),
        prompt: None,
        status_message: None,
        picker: None,
        popup: None,
        indicators: Vec::new(),
        read_only: false,
    }));
    assert_eq!(
        update.to_string(),
        "update view-2 rev=9 ack=4 delta lines=-3/+3 top=3 total=40 mode=Insert sels=0 dirty"
    );
}

#[test]
fn layout_options_and_tab_width_up_to_16() {
    let opts = LayoutOptions {
        line_numbers: false,
        relative_line_numbers: false,
        statusline: false,
        tab_width: 16,
    };
    assert_eq!(gutter_width_for(100, 40, opts.line_numbers), 0);
    assert_eq!(text_area_width_for(100, 40, opts.line_numbers), 40);
    assert_eq!(grapheme_display_width_with_tab("\t", 0, 16), 16);
    assert_eq!(grapheme_display_width_with_tab("\t", 3, 16), 13);
    assert_eq!(str_display_width_with_tab("\ta", 16), 17);

    let rows = wrap_line_with_tab("\ta", 18, 16);
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].cells[0].width, 16);
    assert_eq!(rows[0].cells[1].col, 16);

    let wrapped = wrap_line_with_tab("\tabc", 18, 16);
    assert_eq!(wrapped.len(), 2);
    assert_eq!(wrapped[1].cells[0].display, "c");
}

#[test]
fn phase2_protocol_messages_round_trip() {
    let cfg = ServerMessage::ClientConfig(Box::new(ClientConfigSpec {
        layout: LayoutOptions {
            line_numbers: true,
            relative_line_numbers: true,
            statusline: true,
            tab_width: 2,
        },
        syntax_colors: true,
        theme: ThemeWireSpec {
            keyword: Some(WireCellStyle {
                fg: Some(WireColor::Rgb(200, 100, 50)),
                bold: Some(true),
                ..WireCellStyle::default()
            }),
            ..ThemeWireSpec::default()
        },
    }));
    let detached = ServerMessage::ViewDetached { view_id: ViewId(9) };
    let prompt_diff = ServerMessage::ViewUpdate(Box::new(ViewDiff {
        view_id: ViewId(9),
        document_id: DocumentId(2),
        revision: 3,
        ack_seq: 1,
        is_full: false,
        viewport: ViewportState {
            top_line: 0,
            sub_line_row_offset: 0,
            total_lines: 1,
            size: ViewportSize::new(40, 10),
        },
        mode: Mode::Normal,
        dirty: false,
        title: None,
        line_ops: Vec::new(),
        selections: Vec::new(),
        prompt: Some(PromptView {
            prefix: ':',
            input: "wq".to_owned(),
            cursor_byte: 2,
        }),
        status_message: Some("written".to_owned()),
        picker: None,
        popup: None,
        indicators: Vec::new(),
        read_only: false,
    }));

    for msg in [cfg, detached, prompt_diff] {
        let mut wire = Vec::new();
        write_frame(&mut wire, &msg).unwrap();
        let decoded: Option<ServerMessage> = read_frame(&mut Cursor::new(wire)).unwrap();
        assert_eq!(decoded, Some(msg));
    }
    let _ = SpanKind::Keyword;
}
