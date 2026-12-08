//! Where a workspace's index lives: `$XDG_CACHE_HOME/pilobolus/<workspace-hash>/`, readable by
//! the user alone. Nothing is ever written inside the workspace.

use anyhow::{Context, Result, ensure};
use std::os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};

/// FNV-1a of the canonical workspace path, as the socket path uses.
pub fn workspace_hash(root: &Path) -> String {
    let canonical = std::fs::canonicalize(root).unwrap_or_else(|_| root.to_path_buf());
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for b in canonical.as_os_str().as_encoded_bytes() {
        hash ^= u64::from(*b);
        hash = hash.wrapping_mul(0x0100_0000_01b3);
    }
    format!("{hash:016x}")
}

/// `$XDG_CACHE_HOME/pilobolus` (or `~/.cache/pilobolus`).
pub fn cache_base() -> PathBuf {
    std::env::var_os("XDG_CACHE_HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .or_else(|| {
            std::env::var_os("HOME")
                .filter(|v| !v.is_empty())
                .map(|h| PathBuf::from(h).join(".cache"))
        })
        .unwrap_or_else(|| PathBuf::from("/tmp"))
        .join("pilobolus")
}

/// The index directory of the workspace at `root` under `base` (see [`cache_base`]).
pub fn index_dir(base: &Path, root: &Path) -> PathBuf {
    base.join(workspace_hash(root))
}

/// Creates `dir` (and missing parents) with mode 0700, and makes sure an existing `dir` is a
/// real directory owned by this user and closed to everyone else.
pub fn create_private_dir(dir: &Path) -> Result<()> {
    if !dir.exists() {
        std::fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(dir)
            .with_context(|| format!("create {}", dir.display()))?;
    }
    let meta = std::fs::symlink_metadata(dir).with_context(|| format!("stat {}", dir.display()))?;
    ensure!(
        meta.is_dir() && !meta.file_type().is_symlink(),
        "{} must be a real directory",
        dir.display()
    );
    let uid = rustix::process::getuid().as_raw();
    ensure!(
        meta.uid() == uid,
        "{} is owned by uid {}, expected {uid}",
        dir.display(),
        meta.uid()
    );
    if meta.permissions().mode() & 0o077 != 0 {
        std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))
            .with_context(|| format!("restrict {}", dir.display()))?;
    }
    Ok(())
}
