//! Shared by the tests that write fixtures for the Zig port (see `zig/README.md`).

use std::fs;
use std::path::{Path, PathBuf};

fn fixtures_dir() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../zig/testdata/protocol")
}

/// Compares `content` with the checked-in fixture `name`, or rewrites it under
/// `UPDATE_FIXTURES=1`. Returns why the fixture is stale, if it is.
pub fn check_or_update(name: &str, content: &str) -> Option<String> {
    let path = fixtures_dir().join(name);
    if std::env::var_os("UPDATE_FIXTURES").is_some_and(|v| v == "1") {
        fs::create_dir_all(fixtures_dir()).unwrap();
        fs::write(&path, content).unwrap();
        return None;
    }
    match fs::read_to_string(&path) {
        Ok(existing) if existing == content => None,
        Ok(_) => Some(format!("{} is out of date", path.display())),
        Err(e) => Some(format!("cannot read {}: {e}", path.display())),
    }
}

/// Fails with every stale fixture and the command that regenerates them.
pub fn assert_current(test: &str, stale: impl IntoIterator<Item = Option<String>>) {
    let stale: Vec<_> = stale.into_iter().flatten().collect();
    assert!(
        stale.is_empty(),
        "{}; run `UPDATE_FIXTURES=1 cargo test -p editor_protocol --test {test}`",
        stale.join("; ")
    );
}
