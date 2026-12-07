//! Killing the process at any point of a build never leaves an index that fails to open, and
//! the index it ends up with matches a fresh build.
//!
//! The test re-runs its own binary as the indexing child (selected by an environment
//! variable), kills it with SIGKILL after a varying delay, changes some files, and repeats.

use editor_index::query::{GrepQuery, Overlay};
use editor_index::{Index, IndexOptions};
use std::io::{BufRead, BufReader};
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

const CHILD_ENV: &str = "PB_INDEX_SIGKILL_CHILD";

fn opts(root: &Path, cache: &Path) -> IndexOptions {
    let mut o = IndexOptions::new(root.to_path_buf(), cache.to_path_buf());
    o.threads = 2;
    o.segment_flush_files = Some(150);
    o
}

fn write_file(root: &Path, i: usize, round: usize) {
    let dir = root.join(format!("m{}", i % 17));
    std::fs::create_dir_all(&dir).unwrap();
    let mut s = String::new();
    for f in 0..20 {
        s.push_str(&format!(
            "pub fn item_{i}_{f}_r{round}(x: u32) -> u32 {{ helper_{f}(x) + {round} }}\nstruct Kind{f}_{i};\n"
        ));
    }
    std::fs::write(dir.join(format!("f{i}.rs")), s).unwrap();
}

/// The child: opens the index, says so, and waits to be killed.
#[test]
fn sigkill_child() {
    let Ok(spec) = std::env::var(CHILD_ENV) else {
        return;
    };
    let (root, cache) = spec.split_once('\n').unwrap();
    let index = Index::open(opts(Path::new(root), Path::new(cache))).expect("index opens");
    println!("OPENED");
    index.handle().sync();
    println!("SYNCED");
    std::thread::sleep(Duration::from_secs(60));
}

fn snapshot(index: &Index) -> Vec<String> {
    let h = index.handle();
    h.sync();
    let mut lines = h.dump().unwrap();
    for pat in ["helper_3", "Kind7_", "r0(x", "item_12_"] {
        let q = GrepQuery {
            pattern: pat.into(),
            regex: false,
            case_insensitive: false,
            limit: 100_000,
        };
        for hit in h.grep(&q, &Overlay::default()).unwrap() {
            lines.push(format!("grep {pat} {}:{}", hit.path, hit.span.line));
        }
    }
    lines
}

#[test]
fn a_hundred_kills_during_builds_never_break_a_restart() {
    if std::env::var(CHILD_ENV).is_ok() {
        return;
    }
    let kills: usize = std::env::var("PB_SIGKILL_ROUNDS")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(100);
    let tmp = tempfile::tempdir().unwrap();
    let base = std::fs::canonicalize(tmp.path()).unwrap();
    let root = base.join("ws");
    let cache = base.join("cache");
    for i in 0..1500 {
        write_file(&root, i, 0);
    }
    let exe = std::env::current_exe().unwrap();
    let mut seed: u64 = 0x9E37_79B9_7F4A_7C15;
    let mut next = || {
        seed ^= seed << 13;
        seed ^= seed >> 7;
        seed ^= seed << 17;
        seed
    };
    let mut synced_before_kill = 0;
    for round in 1..=kills {
        let mut child = Command::new(&exe)
            .args([
                "sigkill_child",
                "--exact",
                "--nocapture",
                "--test-threads=1",
            ])
            .env(
                CHILD_ENV,
                format!("{}\n{}", root.display(), cache.display()),
            )
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let stdout = child.stdout.take().unwrap();
        let (tx, rx) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            for line in BufReader::new(stdout).lines().map_while(Result::ok) {
                if tx.send(line).is_err() {
                    break;
                }
            }
        });
        // Every start must get as far as opening the index.
        let started = Instant::now();
        loop {
            match rx.recv_timeout(Duration::from_secs(30)) {
                Ok(line) if line.contains("OPENED") => break,
                Ok(_) => {}
                Err(_) => panic!(
                    "round {round}: the index failed to open (after {:?})",
                    started.elapsed()
                ),
            }
        }
        // Kill somewhere in the build: early, mid-commit, mid-flush, or after it finished.
        let delay = Duration::from_millis(if next() % 10 < 7 {
            next() % 400
        } else {
            400 + next() % 2500
        });
        let deadline = Instant::now() + delay;
        while Instant::now() < deadline {
            if let Ok(line) = rx.recv_timeout(deadline.saturating_duration_since(Instant::now()))
                && line.contains("SYNCED")
            {
                synced_before_kill += 1;
            }
        }
        child.kill().unwrap();
        let status = child.wait().unwrap();
        assert!(
            status.code().is_none(),
            "round {round}: the child exited by itself: {status:?}"
        );
        // Change a few files so the next start has work of both kinds to do.
        for _ in 0..(next() % 40) {
            let i = (next() % 1600) as usize;
            if next() % 5 == 0 {
                let _ = std::fs::remove_file(
                    root.join(format!("m{}", i % 17)).join(format!("f{i}.rs")),
                );
            } else {
                write_file(&root, i, round);
            }
        }
    }
    eprintln!("{kills} kills, {synced_before_kill} after a finished build");
    let index = Index::open(opts(&root, &cache)).unwrap();
    let survived = snapshot(&index);
    drop(index);
    let fresh = Index::open(opts(&root, &base.join("fresh"))).unwrap();
    assert_eq!(survived, snapshot(&fresh));
}
