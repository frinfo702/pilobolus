//! `plugin.toml`: what a plugin is, which component to load, and what it asks for.

use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

/// The host API version this editor provides: the version of `wit/plugin.wit`, without the
/// patch number.
pub const API_VERSION: &str = "0.1";

/// A host API a plugin can ask for in its manifest and the user can allow in `init.lua`.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub enum Permission {
    /// The `buffer-read` interface.
    #[serde(rename = "buffer.read")]
    BufferRead,
    /// The `buffer-edit` interface.
    #[serde(rename = "buffer.edit")]
    BufferEdit,
    /// The `query` interface: the workspace index, which reads files in the workspace.
    #[serde(rename = "query")]
    Query,
    /// The `lsp` interface: any request to a language server.
    #[serde(rename = "lsp")]
    Lsp,
}

impl Permission {
    pub fn name(self) -> &'static str {
        match self {
            Self::BufferRead => "buffer.read",
            Self::BufferEdit => "buffer.edit",
            Self::Query => "query",
            Self::Lsp => "lsp",
        }
    }
}

/// A parsed and checked `plugin.toml`.
#[derive(Clone, Debug, Eq, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Manifest {
    pub name: String,
    pub version: String,
    /// The component, relative to the manifest's directory until [`Manifest::load`] resolves it.
    pub wasm: PathBuf,
    /// The host API version the plugin was built against.
    pub api: String,
    #[serde(default)]
    pub permissions: Vec<Permission>,
}

impl Manifest {
    /// Reads `<dir>/plugin.toml`. The plugin's name must match the directory's, and its API
    /// version this editor's; the returned `wasm` path is absolute.
    pub fn load(dir: &Path) -> Result<Self> {
        let path = dir.join("plugin.toml");
        let raw = std::fs::read_to_string(&path)
            .with_context(|| format!("cannot read {}", path.display()))?;
        let mut manifest: Self =
            toml::from_str(&raw).with_context(|| format!("invalid {}", path.display()))?;
        if !is_valid_name(&manifest.name) {
            bail!("plugin name {:?} must match [a-z0-9_-]+", manifest.name);
        }
        if dir.file_name().and_then(|n| n.to_str()) != Some(manifest.name.as_str()) {
            bail!(
                "plugin {:?} must live in a directory of the same name",
                manifest.name
            );
        }
        if manifest.api != API_VERSION {
            bail!(
                "plugin {} was built against host API {}, this editor provides {API_VERSION}",
                manifest.name,
                manifest.api
            );
        }
        if manifest.wasm.is_absolute() || manifest.wasm.components().any(|c| c.as_os_str() == "..")
        {
            bail!("wasm must be a path inside the plugin's directory");
        }
        manifest.wasm = dir.join(&manifest.wasm);
        Ok(manifest)
    }
}

/// Whether `name` is a valid plugin or command name: `[a-z0-9_-]+`.
pub fn is_valid_name(name: &str) -> bool {
    !name.is_empty()
        && name
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_' || b == b'-')
}

#[cfg(test)]
mod tests {
    use super::*;

    fn write(dir: &Path, body: &str) {
        std::fs::create_dir_all(dir).unwrap();
        std::fs::write(dir.join("plugin.toml"), body).unwrap();
    }

    #[test]
    fn manifest_checks_name_api_and_wasm_path() {
        let tmp = std::env::temp_dir().join(format!("pb-manifest-{}", std::process::id()));
        let dir = tmp.join("demo");
        let good = "name = 'demo'\nversion = '1.0.0'\nwasm = 'demo.wasm'\napi = '0.1'\npermissions = ['buffer.read']\n";
        write(&dir, good);
        let m = Manifest::load(&dir).unwrap();
        assert_eq!(m.permissions, vec![Permission::BufferRead]);
        assert_eq!(m.wasm, dir.join("demo.wasm"));

        for bad in [
            good.replace("name = 'demo'", "name = 'other'"),
            good.replace("api = '0.1'", "api = '0.2'"),
            good.replace("demo.wasm", "../x.wasm"),
            good.replace("buffer.read", "fs.read"),
            format!("{good}extra = 1\n"),
        ] {
            write(&dir, &bad);
            assert!(Manifest::load(&dir).is_err(), "{bad}");
        }
        std::fs::remove_dir_all(&tmp).unwrap();
    }
}
