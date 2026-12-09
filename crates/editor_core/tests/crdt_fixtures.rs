//! Writes the fixtures under `zig/testdata/crdt/` that the Zig port of the vendored Zed crates
//! (`clock`, `sum_tree`, `rope`, `text`) replays: what the Rust code returns for seeded
//! pseudo-random inputs. They live here, not in the vendored crates, to leave those as
//! upstream has them. Each test fails when its file is stale; regenerate with
//! `UPDATE_FIXTURES=1 cargo test -p editor_core --test crdt_fixtures`.

use clock::{Global, Lamport, ReplicaId};
use rope::{OffsetUtf16, Point, PointUtf16, Rope, TextSummary, Unclipped};
use serde_json::{Value, json};
use std::fmt::Write as _;
use std::fs;
use std::path::Path;
use std::time::Duration;
use sum_tree::Bias;
use text::{Anchor, Buffer, BufferId, BufferSnapshot, Operation};

/// xorshift64*, so the cases are the same on every run without a dependency.
struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 >> 12;
        self.0 ^= self.0 << 25;
        self.0 ^= self.0 >> 27;
        self.0.wrapping_mul(0x2545_f491_4f6c_dd1d)
    }

    fn below(&mut self, n: u64) -> u64 {
        self.next() % n
    }
}

fn check_or_write(name: &str, cases: impl IntoIterator<Item = Value>) {
    let mut out = String::new();
    for case in cases {
        writeln!(out, "{case}").unwrap();
    }
    let path = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../zig/testdata/crdt")
        .join(name);
    if std::env::var_os("UPDATE_FIXTURES").is_some_and(|v| v == "1") {
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, &out).unwrap();
        return;
    }
    assert!(
        fs::read_to_string(&path).is_ok_and(|current| current == out),
        "{} is out of date; run `UPDATE_FIXTURES=1 cargo test -p editor_core --test crdt_fixtures`",
        path.display()
    );
}

fn values(g: &Global) -> Vec<u32> {
    g.iter().map(|t| t.value).collect()
}

fn lamport_json(t: Lamport) -> Value {
    json!([t.replica_id.as_u16(), t.value])
}

fn random_lamport(rng: &mut Rng) -> Lamport {
    Lamport {
        // Mostly the inline replicas, sometimes past them.
        replica_id: ReplicaId::new(
            u16::try_from(if rng.below(4) == 0 {
                rng.below(12)
            } else {
                rng.below(4)
            })
            .unwrap(),
        ),
        value: u32::try_from(rng.below(6)).unwrap(),
    }
}

/// Versions built from observed timestamps, and what each `Global` query and merge returns.
#[test]
fn clock_fixtures_are_current() {
    let mut rng = Rng(0x2545_f491_4f6c_dd1d);
    let cases = (0..300).map(|_| {
        let a_ops: Vec<Lamport> = (0..rng.below(6))
            .map(|_| random_lamport(&mut rng))
            .collect();
        let b_ops: Vec<Lamport> = (0..rng.below(6))
            .map(|_| random_lamport(&mut rng))
            .collect();
        let a: Global = a_ops.iter().copied().collect();
        let b: Global = b_ops.iter().copied().collect();
        let mut joined = a.clone();
        joined.join(&b);
        let mut met = a.clone();
        met.meet(&b);
        // Meeting again from a trimmed result reaches the other branches of `meet`.
        let mut met_twice = b.clone();
        met_twice.meet(&met);
        let probe = random_lamport(&mut rng);
        let mut clock = Lamport::new(probe.replica_id);
        clock.observe(a_ops.first().copied().unwrap_or(Lamport::MIN));
        let ticked = clock.tick();
        json!({
            "a_ops": a_ops.iter().copied().map(lamport_json).collect::<Vec<_>>(),
            "b_ops": b_ops.iter().copied().map(lamport_json).collect::<Vec<_>>(),
            "a": values(&a),
            "b": values(&b),
            "join": values(&joined),
            "meet": values(&met),
            "meet_twice": values(&met_twice),
            "observed_any": a.observed_any(&b),
            "observed_all": a.observed_all(&b),
            "changed_since": a.changed_since(&b),
            "most_recent": a.most_recent().map(lamport_json),
            "eq": a == b,
            "debug": format!("{a:?}"),
            "probe": lamport_json(probe),
            "observed": a.observed(probe),
            "cmp": format!("{:?}", probe.cmp(&ticked)),
            "ticked": lamport_json(ticked),
            "clock": lamport_json(clock),
            "as_u64": ticked.as_u64(),
            "probe_debug": format!("{probe:?}"),
        })
    });
    check_or_write("clock.jsonl", cases);
}

/// Pieces of text that random ropes are made of: ASCII, whitespace and CRLF, multi-byte
/// characters, and grapheme clusters of several characters (a combining accent, a ZWJ family,
/// a flag, a rainbow flag, a skin tone, a Thai vowel sign, a Devanagari conjunct, a lone ZWJ).
const PIECES: &[&str] = &[
    "a",
    "b",
    "xyz",
    " ",
    "\t",
    "\n",
    "\r\n",
    "é",
    "e\u{301}",
    "日本",
    "🏀",
    "👨‍👩‍👧",
    "🇯🇵",
    "🏳️‍🌈",
    "👍\u{1F3FD}",
    "ก\u{E31}",
    "\u{915}\u{94D}\u{937}",
    "\u{200D}",
];

fn random_text(rng: &mut Rng) -> String {
    // Mostly short, sometimes long enough to span several of the 128-byte chunks.
    let pieces = if rng.below(4) == 0 {
        rng.below(200)
    } else {
        rng.below(12)
    };
    (0..pieces)
        .map(|_| PIECES[usize::try_from(rng.below(PIECES.len() as u64)).unwrap()])
        .collect()
}

fn below_usize(rng: &mut Rng, n: usize) -> usize {
    usize::try_from(rng.below(u64::try_from(n).unwrap())).unwrap()
}

fn below_u32(rng: &mut Rng, n: u32) -> u32 {
    u32::try_from(rng.below(u64::from(n))).unwrap()
}

fn point_json(p: Point) -> Value {
    json!([p.row, p.column])
}

fn point_utf16_json(p: PointUtf16) -> Value {
    json!([p.row, p.column])
}

fn summary_json(s: &TextSummary) -> Value {
    json!({
        "len": s.len,
        "chars": s.chars,
        "len_utf16": s.len_utf16.0,
        "lines": point_json(s.lines),
        "first_line_chars": s.first_line_chars,
        "last_line_chars": s.last_line_chars,
        "last_line_len_utf16": s.last_line_len_utf16,
        "longest_row": s.longest_row,
        "longest_row_chars": s.longest_row_chars,
    })
}

/// A rope built by random edits, and what its queries return at random positions: byte
/// offsets anywhere (inside characters and past the end), points and UTF-16 points past
/// their rows and inside characters and clusters, and summaries of random ranges.
#[test]
fn rope_fixtures_are_current() {
    let mut rng = Rng(0x9e37_79b9_7f4a_7c15);
    let cases = (0..120).map(|_| {
        let mut rope = Rope::new();
        let edits: Vec<Value> = (0..1 + rng.below(6))
            .map(|_| {
                let end = rope.clip_offset(below_usize(&mut rng, rope.len() + 1), Bias::Right);
                let start = rope.clip_offset(below_usize(&mut rng, end + 1), Bias::Left);
                let text = random_text(&mut rng);
                rope.replace(start..end, &text);
                json!([start, end, text])
            })
            .collect();
        let max = rope.max_point();
        let max_utf16 = rope.max_point_utf16();
        let len_utf16 = rope.summary().len_utf16.0;
        let bias = |rng: &mut Rng| {
            if rng.below(2) == 0 {
                Bias::Left
            } else {
                Bias::Right
            }
        };

        let offsets: Vec<Value> = (0..20)
            .map(|_| {
                let offset = below_usize(&mut rng, rope.len() + 3);
                json!([
                    offset,
                    rope.is_char_boundary(offset),
                    rope.clip_offset(offset, Bias::Left),
                    rope.clip_offset(offset, Bias::Right),
                    point_json(rope.offset_to_point(offset)),
                    point_utf16_json(rope.offset_to_point_utf16(offset)),
                    rope.offset_to_offset_utf16(offset).0,
                ])
            })
            .collect();
        let points: Vec<Value> = (0..20)
            .map(|_| {
                let point = Point::new(below_u32(&mut rng, max.row + 2), below_u32(&mut rng, 40));
                let left = rope.clip_point(point, Bias::Left);
                let right = rope.clip_point(point, Bias::Right);
                json!([
                    point_json(point),
                    point_json(left),
                    point_json(right),
                    rope.point_to_offset(left),
                    point_utf16_json(rope.point_to_point_utf16(right)),
                    rope.point_to_offset_utf16(left).0,
                ])
            })
            .collect();
        let points_utf16: Vec<Value> = (0..20)
            .map(|_| {
                let point = PointUtf16::new(
                    below_u32(&mut rng, max_utf16.row + 2),
                    below_u32(&mut rng, 40),
                );
                let b = bias(&mut rng);
                let clipped = rope.clip_point_utf16(Unclipped(point), b);
                json!([
                    point_utf16_json(point),
                    b == Bias::Left,
                    point_utf16_json(clipped),
                    rope.unclipped_point_utf16_to_offset(Unclipped(point)),
                    point_json(rope.unclipped_point_utf16_to_point(Unclipped(point))),
                    point_json(rope.point_utf16_to_point(clipped)),
                    rope.point_utf16_to_offset(clipped),
                    rope.point_utf16_to_offset_utf16(clipped).0,
                ])
            })
            .collect();
        let offsets_utf16: Vec<Value> = (0..20)
            .map(|_| {
                let offset = OffsetUtf16(below_usize(&mut rng, len_utf16 + 3));
                let b = bias(&mut rng);
                let clipped = rope.clip_offset_utf16(offset, b);
                json!([
                    offset.0,
                    b == Bias::Left,
                    clipped.0,
                    rope.offset_utf16_to_offset(clipped)
                ])
            })
            .collect();
        let ranges: Vec<Value> = (0..5)
            .map(|_| {
                let end = rope.clip_offset(below_usize(&mut rng, rope.len() + 1), Bias::Right);
                let start = rope.clip_offset(below_usize(&mut rng, end + 1), Bias::Left);
                json!([
                    start,
                    end,
                    summary_json(&rope.cursor(start).summary::<TextSummary>(end))
                ])
            })
            .collect();
        let line_lens: Vec<u32> = (0..=max.row).map(|row| rope.line_len(row)).collect();
        json!({
            "edits": edits,
            "text": rope.to_string(),
            "summary": summary_json(&rope.summary()),
            "line_lens": line_lens,
            "offsets": offsets,
            "points": points,
            "points_utf16": points_utf16,
            "offsets_utf16": offsets_utf16,
            "ranges": ranges,
        })
    });
    check_or_write("rope.jsonl", cases);
}

fn version_json(g: &Global) -> Value {
    Value::Array(g.iter().map(lamport_json).collect())
}

fn op_json(op: &Operation) -> Value {
    match op {
        Operation::Edit(e) => json!({"edit": {
            "timestamp": lamport_json(e.timestamp),
            "version": version_json(&e.version),
            "ranges": e.ranges.iter().map(|r| json!([r.start.0, r.end.0])).collect::<Vec<_>>(),
            "new_text": e.new_text.iter().map(|t| t.to_string()).collect::<Vec<_>>(),
        }}),
        Operation::Undo(u) => {
            let mut counts: Vec<(Lamport, u32)> =
                u.counts.iter().map(|(id, c)| (*id, *c)).collect();
            counts.sort();
            json!({"undo": {
                "timestamp": lamport_json(u.timestamp),
                "version": version_json(&u.version),
                "counts": counts.iter().map(|(id, c)| json!([lamport_json(*id), c])).collect::<Vec<_>>(),
            }})
        }
    }
}

fn anchor_json(a: &Anchor) -> Value {
    json!([lamport_json(a.timestamp()), a.offset, a.bias == Bias::Left])
}

/// Replicas of one buffer editing, undoing and redoing at random, with their operations
/// delivered to each other out of order and more than once, then all delivered everywhere:
/// each step's operation and text, the anchors and versions taken along the way, and what
/// they resolve to once the replicas converge.
#[test]
fn text_fixtures_are_current() {
    let mut rng = Rng(0x5851_f42d_4c95_7f2d);
    let cases = (0..60).map(|_| {
        let replica_count = 1 + below_usize(&mut rng, 3);
        let base = random_text(&mut rng);
        let buffer_id = BufferId::new(1).unwrap();
        let mut buffers: Vec<Buffer> = (0..replica_count)
            .map(|i| {
                let mut b = Buffer::new(ReplicaId::new(i as u16), buffer_id, base.clone());
                // Group by explicit transactions only, so the history does not depend on time.
                b.set_group_interval(Duration::ZERO);
                b
            })
            .collect();
        let mut ops: Vec<Operation> = Vec::new();
        let mut anchors: Vec<(usize, Anchor)> = Vec::new();
        let mut versions: Vec<(usize, BufferSnapshot)> = Vec::new();
        let mut steps = Vec::new();
        for _ in 0..1 + rng.below(25) {
            let r = below_usize(&mut rng, replica_count);
            let b = &mut buffers[r];
            let mut step = serde_json::Map::new();
            step.insert("replica".into(), json!(r));
            match rng.below(10) {
                0..=4 => {
                    let mut edits = Vec::new();
                    let mut last_end: Option<usize> = None;
                    for _ in 0..1 + rng.below(3) {
                        if last_end.is_some_and(|e| e >= b.len()) {
                            break;
                        }
                        let from = last_end.map_or(0, |e| e + 1);
                        let end = b.clip_offset(from + below_usize(&mut rng, b.len() - from + 1), Bias::Right);
                        let start = b.clip_offset(from + below_usize(&mut rng, end - from + 1), Bias::Right);
                        last_end = Some(end);
                        edits.push((start..end, random_text(&mut rng)));
                    }
                    let op = b.edit(edits.iter().cloned());
                    step.insert(
                        "edit".into(),
                        Value::Array(edits.iter().map(|(r, t)| json!([r.start, r.end, t])).collect()),
                    );
                    step.insert("op".into(), op_json(&op));
                    ops.push(op);
                }
                5 | 6 => {
                    let undo = rng.below(2) == 0;
                    let result = if undo { b.undo() } else { b.redo() };
                    step.insert((if undo { "undo" } else { "redo" }).into(), json!(true));
                    if let Some((_, op)) = result {
                        step.insert("op".into(), op_json(&op));
                        ops.push(op);
                    }
                }
                7 => {
                    let indices: Vec<usize> = (0..below_usize(&mut rng, ops.len() + 1))
                        .map(|_| below_usize(&mut rng, ops.len()))
                        .collect();
                    b.apply_ops(indices.iter().map(|&i| ops[i].clone()));
                    step.insert("deliver".into(), json!(indices));
                    step.insert("deferred".into(), json!(b.deferred_ops_len()));
                }
                8 => {
                    let offset = b.clip_offset(below_usize(&mut rng, b.len() + 1), Bias::Left);
                    let left = rng.below(2) == 0;
                    let anchor = b.anchor_at(offset, if left { Bias::Left } else { Bias::Right });
                    step.insert("anchor".into(), json!([offset, left]));
                    step.insert("result".into(), anchor_json(&anchor));
                    anchors.push((r, anchor));
                }
                _ => {
                    step.insert("version".into(), version_json(&b.version()));
                    versions.push((r, b.snapshot().clone()));
                }
            }
            step.insert("text".into(), json!(b.text()));
            steps.push(Value::Object(step));
        }

        for b in &mut buffers {
            b.apply_ops(ops.iter().cloned());
        }
        let text = buffers[0].text();
        for b in &buffers {
            assert_eq!(b.text(), text);
            assert_eq!(b.deferred_ops_len(), 0);
        }
        let anchors: Vec<Value> = anchors
            .iter()
            .map(|(_, a)| {
                let s = buffers[0].snapshot();
                json!([s.offset_for_anchor(a), point_json(s.summary_for_anchor::<Point>(a))])
            })
            .collect();
        let versions: Vec<Value> = versions
            .iter()
            .map(|(r, old)| {
                let b = &buffers[*r];
                let edits: Vec<Value> = b
                    .edits_since::<usize>(old.version())
                    .map(|e| json!([e.old.start, e.old.end, e.new.start, e.new.end]))
                    .collect();
                json!({
                    "edits": edits,
                    "points": b
                        .edits_since::<Point>(old.version())
                        .map(|e| json!([point_json(e.old.start), point_json(e.old.end), point_json(e.new.start), point_json(e.new.end)]))
                        .collect::<Vec<_>>(),
                    "has_edits": b.has_edits_since(old.version()),
                    "old_text": b.rope_for_version(old.version()).to_string(),
                })
            })
            .collect();
        json!({
            "replicas": replica_count,
            "base": base,
            "steps": steps,
            "text": text,
            "anchors": anchors,
            "versions": versions,
        })
    });
    check_or_write("text.jsonl", cases);
}
