//! Writes the fixtures under `zig/testdata/crdt/` that the Zig port of the vendored Zed crates
//! (`clock`, `sum_tree`, `rope`, `text`) replays: what the Rust code returns for seeded
//! pseudo-random inputs. They live here, not in the vendored crates, to leave those as
//! upstream has them. Each test fails when its file is stale; regenerate with
//! `UPDATE_FIXTURES=1 cargo test -p editor_core --test crdt_fixtures`.

use clock::{Global, Lamport, ReplicaId};
use serde_json::{Value, json};
use std::fmt::Write as _;
use std::fs;
use std::path::Path;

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
