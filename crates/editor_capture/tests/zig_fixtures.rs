//! Writes `zig/testdata/capture/recorder.jsonl` for the Zig port: what a [`Recorder`] emits
//! after each step of scripted and pseudo-random sessions, so the port must match it event
//! for event, including how output is split. Fails when the file is stale; regenerate with
//! `UPDATE_FIXTURES=1 cargo test -p editor_capture --test zig_fixtures`.

use editor_capture::Recorder;
use editor_protocol::CaptureEvent;
use serde_json::{Value, json};
use std::fmt::Write as _;
use std::fs;
use std::path::Path;

enum Step {
    Feed(Vec<u8>),
    Start(&'static str, Option<&'static str>),
    End(Option<i32>),
    Width(u16),
}

fn run(name: &str, id_base: u64, steps: Vec<Step>) -> Value {
    let mut r = Recorder::new(id_base);
    let mut out = Vec::new();
    for step in steps {
        let mut events: Vec<CaptureEvent> = Vec::new();
        let op = match step {
            Step::Feed(bytes) => {
                events = r.feed(&bytes);
                json!({"feed": bytes})
            }
            Step::Start(command, cwd) => {
                r.start_command(command, cwd.map(str::to_owned), &mut events);
                json!({"start": {"command": command, "cwd": cwd}})
            }
            Step::End(code) => {
                r.end_command(code, &mut events);
                json!({"end": code})
            }
            Step::Width(w) => {
                r.set_width(w);
                json!({"width": w})
            }
        };
        out.push(json!({"op": op, "events": events, "cwd": r.cwd(), "alt": r.in_alt_screen()}));
    }
    json!({"name": name, "id_base": id_base, "steps": out})
}

fn feed(bytes: &[u8]) -> Step {
    Step::Feed(bytes.to_vec())
}

/// The scenarios of the unit tests, step by step.
fn scripted() -> Vec<Value> {
    use Step::{End, Start, Width};
    let mut cases = vec![
        run(
            "cleaning",
            0,
            vec![
                Start("x", None),
                feed(b"\x1b[1;31merror\x1b[0m: bad\r\n"),
                feed(b"[    ] 0%\r[==  ] 50%\r[====] 100%\ndone\n"),
                feed(b"Compiling foo v1.0\r\x1b[KFinished\n"),
                feed(b"abc\x08\x08X\n"),
                feed(b"a\tb\n"),
                feed(b"\x1b]8;;http://x\x1b\\link\x1b]8;;\x07 \x1b]0;title\x07\xc3\xa9\n"),
                feed(b"\x1bP1$r0m\x1b\\ok\n"),
                feed(b"long line\r\x1b[2Kshort   \n"),
                feed(b"x\x1b[1Kyz\x1b[3Gw\x1b[2Cv\x1b[9Du\n"),
                feed(b"\xe2\x82"),
                feed(b"\xac\n"),
                feed(b"bad \xc3A \x80 \xf5 \xe0\x80 \xed\xa0\x80 \xf0\x9f\x98\x80\n"),
                feed(b"\x9b31mcsi8\x1b(Bcharset\x1b]0;cut\x1bXstring\x9c\n"),
                feed(b"tail"),
                End(Some(0)),
            ],
        ),
        run(
            "osc_133_records",
            100,
            b"\x1b]7;file://host/home/u/my%20proj\x07\
              \x1b]133;A\x07$ \x1b]133;B\x07carg\x08go tset\x1b[4Dtest\x1b]133;C\x07\
              running 1 test\r\ntest ok\r\n\x1b]133;D;101\x07\
              \x1b]133;A\x07$ \x1b]133;B\x07ls\x1b]133;C;cmdline=ls -la\x07a b\n\x1b]133;D;0\x1b\\"
                .iter()
                .map(|b| feed(&[*b]))
                .collect(),
        ),
        run(
            "full_screen",
            0,
            vec![feed(
                b"\x1b]133;A\x07\x1b]133;B\x07vim\x1b]133;C\x07before\n\x1b[?1049hSECRET SCREEN\n\x1b[?1049lafter\n\x1b]133;D;0\x07",
            )],
        ),
        run(
            "prompt_without_end",
            0,
            vec![feed(b"\x1b]133;C\x07out\n\x1b]133;A\x07"), feed(b"user@host $ ")],
        ),
        run(
            "wrapped_rows",
            0,
            vec![
                Width(8),
                Start("x", Some("/w")),
                feed(b"0123456789ab\rXY\n"),
                feed(b"foo%       \r \r"),
                feed(b"hi\n%       \r \r"),
                feed(b"\t\tz\x1b[1G\x08q\n"),
                End(None),
            ],
        ),
        run(
            "explicit_command_lines",
            7,
            vec![
                feed(b"\x1b]133;C;cmdline=a; b\x07\x1b]133;C;cmdline=a; b\x07x\n\x1b]133;D;0\x07\x1b]133;D;0\x07"),
                feed(b"\x1b]633;E;echo a\\x3bb\\\\c\\xzz\x07\x1b]633;C\x07"),
                feed(b"\x1b]133;D; -7 \x07\x1b]133;C;cmdline_url=a%20b%zz%+1\x07\x1b]133;D;x\x07"),
                feed(b"\x1b]133;B\x07  multi \r\n line\xc2\xa0\x1b]133;C\x07\x1b]133;D\x07"),
                feed(b"\x1b]7;file://h\x07\x1b]7;file:///plain/%E6%97%A5\x07\x1b]7;http://x/y\x07"),
                Start("run", None),
                Start("again", Some("/c")),
                End(Some(-1)),
            ],
        ),
    ];
    cases.push(run(
        "empty",
        u64::MAX - 1,
        vec![feed(b""), End(None), Start("a", None), Start("b", None)],
    ));
    cases
}

/// xorshift64*, so the cases are the same on every run without a dependency.
struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 >> 12;
        self.0 ^= self.0 << 25;
        self.0 ^= self.0 >> 27;
        self.0.wrapping_mul(0x2545_f491_4f6c_dd1d)
    }

    fn below(&mut self, n: usize) -> usize {
        usize::try_from(self.next() % n as u64).unwrap()
    }
}

const PIECES: &[&[u8]] = &[
    b"abc",
    b"x y",
    "é😀日".as_bytes(),
    b" ",
    b"\r",
    b"\n",
    b"\r\n",
    b"\x08",
    b"\t",
    b"\x1b[K",
    b"\x1b[1K",
    b"\x1b[2K",
    b"\x1b[1;32m",
    b"\x1b[3D",
    b"\x1b[2C",
    b"\x1b[4G",
    b"\x1b]0;title\x07",
    b"\x1b]133;A\x07",
    b"\x1b]133;B\x07",
    b"\x1b]133;C\x07",
    b"\x1b]133;D;3\x1b\\",
    b"\x1b]133;D\x07",
    b"\x1b]133;C;cmdline=a; b\x07",
    b"\x1b]633;E;ls\\x20-l\x07",
    b"\x1b]633;C\x07",
    b"\x1b[?1049h",
    b"\x1b[?1049l",
    b"\x1b[?47h",
    b"\x1b[?1047l",
    b"\x1b]7;file://h/tmp/x\x07",
    b"\x1b(B",
    b"\x1bPq\x1b\\",
    b"\x1b]0;cut\x1bX",
    b"\x9b2K",
    b"\xc3",
    b"\xa9",
    b"\x80",
    b"\x07",
    b"\x1b",
    b"\x1b[",
];

fn random_cases() -> Vec<Value> {
    let mut rng = Rng(0x9e37_79b9_7f4a_7c15);
    (0..150)
        .map(|i| {
            let mut stream = Vec::new();
            for _ in 0..rng.below(40) {
                stream.extend_from_slice(PIECES[rng.below(PIECES.len())]);
            }
            let mut steps = Vec::new();
            if rng.below(3) == 0 {
                steps.push(Step::Width(u16::try_from(1 + rng.below(12)).unwrap()));
            }
            if rng.below(4) == 0 {
                steps.push(Step::Start("cmd", None));
            }
            let mut rest = &stream[..];
            while !rest.is_empty() {
                let n = (1 + rng.below(9)).min(rest.len());
                steps.push(Step::Feed(rest[..n].to_vec()));
                rest = &rest[n..];
            }
            steps.push(Step::End(None));
            run(&format!("random_{i}"), 0, steps)
        })
        .collect()
}

#[test]
fn recorder_fixtures_are_current() {
    let mut out = String::new();
    for case in scripted().into_iter().chain(random_cases()) {
        writeln!(out, "{case}").unwrap();
    }
    let path =
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../../zig/testdata/capture/recorder.jsonl");
    if std::env::var_os("UPDATE_FIXTURES").is_some_and(|v| v == "1") {
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, &out).unwrap();
        return;
    }
    assert!(
        fs::read_to_string(&path).is_ok_and(|current| current == out),
        "{} is out of date; run `UPDATE_FIXTURES=1 cargo test -p editor_capture --test zig_fixtures`",
        path.display()
    );
}
