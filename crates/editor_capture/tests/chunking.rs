//! However a stream is split into reads, the records come out the same, and recorded text
//! never carries escape sequences or control characters.

use editor_capture::Recorder;
use editor_protocol::CaptureEvent;
use proptest::prelude::*;

/// Start/End events, plus each record's whole output.
fn summarize(events: &[CaptureEvent]) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for e in events {
        match e {
            CaptureEvent::Output { id, text } => {
                let key = format!("out {id}: ");
                match out.last_mut() {
                    Some(last) if last.starts_with(&key) => last.push_str(text),
                    _ => out.push(format!("{key}{text}")),
                }
            }
            other => out.push(format!("{other:?}")),
        }
    }
    out
}

fn piece() -> impl Strategy<Value = Vec<u8>> {
    prop_oneof![
        "[a-z é😀]{0,12}".prop_map(String::into_bytes),
        Just(b"\r".to_vec()),
        Just(b"\n".to_vec()),
        Just(b"\x08".to_vec()),
        Just(b"\x1b[K".to_vec()),
        Just(b"\x1b[2K".to_vec()),
        Just(b"\x1b[1;32m".to_vec()),
        Just(b"\x1b[3D".to_vec()),
        Just(b"\x1b]0;title\x07".to_vec()),
        Just(b"\x1b]133;A\x07".to_vec()),
        Just(b"\x1b]133;B\x07".to_vec()),
        Just(b"\x1b]133;C\x07".to_vec()),
        Just(b"\x1b]133;D;3\x1b\\".to_vec()),
        Just(b"\x1b[?1049h".to_vec()),
        Just(b"\x1b[?1049l".to_vec()),
        Just(b"\x1b]7;file://h/tmp/x\x07".to_vec()),
    ]
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(512))]
    #[test]
    fn chunking_does_not_matter(pieces in proptest::collection::vec(piece(), 0..60), cuts in proptest::collection::vec(1usize..9, 1..40)) {
        let stream: Vec<u8> = pieces.concat();
        let mut whole = Recorder::new(0);
        let mut a = whole.feed(&stream);
        whole.end_command(None, &mut a);

        let mut split = Recorder::new(0);
        let mut b = Vec::new();
        let mut rest = &stream[..];
        let mut i = 0;
        while !rest.is_empty() {
            let n = cuts[i % cuts.len()].min(rest.len());
            b.extend(split.feed(&rest[..n]));
            rest = &rest[n..];
            i += 1;
        }
        split.end_command(None, &mut b);
        prop_assert_eq!(summarize(&a), summarize(&b));
        for e in &a {
            if let CaptureEvent::Output { text, .. } = e {
                prop_assert!(!text.chars().any(|c| c.is_control() && c != '\n'), "{:?}", text);
            }
        }
    }
}
