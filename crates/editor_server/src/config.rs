//! Lua configuration evaluator, schema validation, LuaCATS definitions, and JSON cache.
//!
//! Human-edited config lives in `init.lua`. On first load or modification, Pilobolus evaluates
//! `init.lua` inside a sandboxed Lua 5.4 VM (no `io`/`os`/`package`/`debug`, 16 MiB memory cap,
//! 1M-instruction limit), validates every field against the schema, and writes an internal JSON
//! snapshot. Subsequent startups hit the JSON cache without starting the Lua VM.

use anyhow::{Context, Result, bail};
use editor_core::{DialectKind, SyntaxOptions};
use editor_plugin::Permission;
use editor_protocol::{
    ClientConfigSpec, KeyCode, KeyEvent, LayoutOptions, Mode, Modifiers, ThemeWireSpec,
    WireCellStyle, WireColor, parse_key_notation,
};
use mlua::{HookTriggers, Lua, LuaOptions, LuaSerdeExt, StdLib, Value, VmState};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::UNIX_EPOCH;

const CONFIG_CACHE_SCHEMA_VERSION: u32 = 5;
const LUA_MEMORY_LIMIT_BYTES: usize = 16 * 1024 * 1024;
const LUA_INSTRUCTION_LIMIT: u64 = 1_000_000;

/// Longest the file watcher holds a batch of events back, and so the largest useful
/// `external.debounce_ms`.
pub(crate) const MAX_WATCH_BATCH_DELAY_MS: u16 = 250;

/// Built-in LuaCATS (`---@meta`) type definitions for `init.lua` autocompletion and diagnostics.
pub const LUACATS_DEFINITIONS: &str = r##"---@meta pilobolus

---@alias PilobolusDialect "helix" | "vim"

---@class PilobolusStyleTable
---@field fg? string Foreground color (`"default"`, `"red"`, `"bright_blue"`, `"ansi:4"`, `"ansi256:120"`, `"#rrggbb"`)
---@field bg? string Background color
---@field bold? boolean
---@field dim? boolean
---@field italic? boolean
---@field underline? boolean
---@field reverse? boolean

---@alias PilobolusStyle string | PilobolusStyleTable

---@class PilobolusEditorConfig
---@field tab_width? integer Tab stop width in `1..=16` (default `4`)
---@field insert_spaces? boolean Indent with spaces instead of tabs (default `true`)

---@class PilobolusSyntaxConfig
---@field enabled? boolean Master toggle for Tree-sitter parsing; `false` skips parsing completely (default `true`)
---@field highlight? boolean Enable viewport-scoped Tree-sitter syntax highlighting (default `true`)
---@field selection? boolean Enable Tree-sitter AST text objects and expand/shrink selection (default `true`)

---@class PilobolusUiConfig
---@field line_numbers? boolean Show line-number gutter (default `true`)
---@field relative_line_numbers? boolean Show relative line numbers on non-cursor lines (default `false`)
---@field statusline? boolean Show bottom statusline (default `true`)

---@class PilobolusExternalConfig
---@field watch? boolean Watch open files and merge writes from other programs into their buffers, keeping unsaved edits (default `true`; takes effect when the server starts)
---@field debounce_ms? integer Wait this long after a file event for more before reading the file, in `0..=250` (default `20`; takes effect when the server starts)

---@class PilobolusIndexConfig
---@field enabled? boolean Index the workspace for symbol, reference, grep and dependency queries; `false` means no scanning, no workspace-wide watching and no index writes (default `true`; takes effect when the server starts)
---@field exclude? string[] Gitignore-style globs left out of the index, on top of `.gitignore` (default `{}`)
---@field threads? integer Indexing threads; `0` uses logical cores minus one (default `0`)

---@class PilobolusLspServerConfig
---@field enabled? boolean Start this server for its language (default `true`)
---@field command? string Executable, looked up on `PATH` (default: the built-in choice for the language, if any)
---@field args? string[] Arguments (default: the built-in choice's)
---@field root_markers? string[] Files or directories that mark a project root, nearest first (default `{".git"}` plus the language's usual ones)
---@field init_options? table Sent as `initializationOptions`
---@field settings? table Answered to `workspace/configuration` and sent with `workspace/didChangeConfiguration`

---@class PilobolusLspConfig
---@field enabled? boolean Start language servers (default `true`)
---@field timeout_ms? integer Request timeout in `100..=60000` (default `2000`)
---@field max_restarts? integer Restarts after crashes before a server is given up on, in `0..=20` (default `5`)
---@field servers? table<string, PilobolusLspServerConfig> Per language (`rust`, `lua`, `python`, …); only commands from this file (or the built-in defaults) are ever run

---@class PilobolusCaptureConfig
---@field enabled? boolean Accept command captures from `pb shell`, `pb run` and host terminals (default `true`)
---@field max_records? integer Command records kept, oldest evicted first, in `1..=100000` (default `1000`)
---@field max_bytes? integer Total output bytes kept, oldest evicted first (default `67108864`)

---@class PilobolusThemeConfig
---@field syntax_colors? boolean Apply theme syntax colors in the terminal client (default `true`)
---@field text? PilobolusStyle
---@field gutter? PilobolusStyle
---@field gutter_active? PilobolusStyle
---@field eof_tilde? PilobolusStyle
---@field selection_primary? PilobolusStyle
---@field selection_secondary? PilobolusStyle
---@field cursor_secondary? PilobolusStyle
---@field statusline? PilobolusStyle
---@field statusline_normal? PilobolusStyle
---@field statusline_select? PilobolusStyle
---@field statusline_insert? PilobolusStyle
---@field statusline_error? PilobolusStyle
---@field keyword? PilobolusStyle
---@field function? PilobolusStyle
---@field type_name? PilobolusStyle
---@field string? PilobolusStyle
---@field number? PilobolusStyle
---@field comment? PilobolusStyle
---@field constant? PilobolusStyle
---@field operator? PilobolusStyle
---@field variable? PilobolusStyle
---@field property? PilobolusStyle
---@field attribute? PilobolusStyle
---@field punctuation? PilobolusStyle

---@alias PilobolusPermission "buffer.read" | "buffer.edit" | "query" | "lsp"

---@class PilobolusPluginConfig
---@field enabled? boolean Load it (default `true`)
---@field allow? PilobolusPermission[] Host APIs it may use, of those its `plugin.toml` asks for (default none)

---@class PilobolusModeKeymap
---@field normal? table<string, string> Key notation (`"<space>s"`, `"gx"`) to a command line run as if typed after `:`
---@field select? table<string, string>
---@field insert? table<string, string> Only single keys with Ctrl or Alt (`"<C-t>"`)

---@class PilobolusKeymap
---@field helix? PilobolusModeKeymap
---@field vim? PilobolusModeKeymap

---@class PilobolusConfig
---@field dialect? PilobolusDialect Active modal keybinding dialect (`"helix"` or `"vim"`, default `"helix"`)
---@field editor? PilobolusEditorConfig
---@field syntax? PilobolusSyntaxConfig
---@field ui? PilobolusUiConfig
---@field external? PilobolusExternalConfig
---@field index? PilobolusIndexConfig
---@field lsp? PilobolusLspConfig
---@field capture? PilobolusCaptureConfig
---@field theme? PilobolusThemeConfig
---@field plugins? table<string, PilobolusPluginConfig> WebAssembly plugins to load from `plugins/<name>/` next to this file, at server start (`:reload` does not reload them)
---@field plugin_workers? integer Threads plugins run on, in `1..=16` (default `2`)
---@field keymap? PilobolusKeymap Keys bound to commands, per dialect and mode. A binding may not be the start of another

---@class PilobolusApi
---@field config PilobolusConfig
---@field setup fun(opts: PilobolusConfig)

---@type PilobolusApi
pb = {}
"##;

/// Keybinding dialect choice in configuration.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ConfigDialect {
    #[default]
    Helix,
    Vim,
}

impl From<ConfigDialect> for DialectKind {
    fn from(value: ConfigDialect) -> Self {
        match value {
            ConfigDialect::Helix => Self::Helix,
            ConfigDialect::Vim => Self::Vim,
        }
    }
}

/// `[editor]` configuration section.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, default)]
pub struct EditorSectionConfig {
    pub tab_width: u8,
    pub insert_spaces: bool,
}

impl Default for EditorSectionConfig {
    fn default() -> Self {
        Self {
            tab_width: 4,
            insert_spaces: true,
        }
    }
}

/// `[syntax]` configuration section.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, default)]
pub struct SyntaxSectionConfig {
    pub enabled: bool,
    pub highlight: bool,
    pub selection: bool,
}

impl Default for SyntaxSectionConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            highlight: true,
            selection: true,
        }
    }
}

impl From<SyntaxSectionConfig> for SyntaxOptions {
    fn from(value: SyntaxSectionConfig) -> Self {
        Self {
            enabled: value.enabled,
            highlight: value.highlight,
            selection: value.selection,
        }
    }
}

/// `[ui]` configuration section.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, default)]
pub struct UiSectionConfig {
    pub line_numbers: bool,
    pub relative_line_numbers: bool,
    pub statusline: bool,
}

impl Default for UiSectionConfig {
    fn default() -> Self {
        Self {
            line_numbers: true,
            relative_line_numbers: false,
            statusline: true,
        }
    }
}

/// `[external]` configuration section: files changed by other programs.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, default)]
pub struct ExternalSectionConfig {
    /// Watch open files and merge outside writes into their buffers. Read once, when the
    /// server starts: with it off, the server never starts a watcher.
    pub watch: bool,
    /// How long to wait after a file event for more before reading the file, at most
    /// `MAX_WATCH_BATCH_DELAY_MS`. Read once, when the server starts.
    pub debounce_ms: u16,
}

impl Default for ExternalSectionConfig {
    fn default() -> Self {
        Self {
            watch: true,
            debounce_ms: 20,
        }
    }
}

/// `[index]` configuration section: the workspace index.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, default)]
pub struct IndexSectionConfig {
    /// Read once, when the server starts: with it off, nothing is scanned, watched or written.
    pub enabled: bool,
    pub exclude: Vec<String>,
    /// `0` means logical cores minus one.
    pub threads: u16,
}

impl Default for IndexSectionConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            exclude: Vec::new(),
            threads: 0,
        }
    }
}

/// One language server, under `lsp.servers.<language>`.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, default)]
pub struct LspServerConfig {
    pub enabled: bool,
    pub command: Option<String>,
    pub args: Option<Vec<String>>,
    pub root_markers: Option<Vec<String>>,
    pub init_options: Option<serde_json::Value>,
    pub settings: Option<serde_json::Value>,
}

impl Default for LspServerConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            command: None,
            args: None,
            root_markers: None,
            init_options: None,
            settings: None,
        }
    }
}

/// `[lsp]` configuration section: language servers.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, default)]
pub struct LspSectionConfig {
    pub enabled: bool,
    pub timeout_ms: u32,
    pub max_restarts: u32,
    pub servers: std::collections::BTreeMap<String, LspServerConfig>,
}

impl Default for LspSectionConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            timeout_ms: 2000,
            max_restarts: 5,
            servers: std::collections::BTreeMap::new(),
        }
    }
}

/// A language server to run: the user's settings over the built-in default for the language.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct ResolvedLspServer {
    pub language: String,
    pub command: String,
    pub args: Vec<String>,
    pub root_markers: Vec<String>,
    pub init_options: Option<serde_json::Value>,
    pub settings: Option<serde_json::Value>,
}

/// Built-in server choices: `(language, command, args, root markers)`.
const BUILTIN_LSP_SERVERS: &[(&str, &str, &[&str], &[&str])] = &[
    (
        "rust",
        "rust-analyzer",
        &[],
        &["Cargo.toml", "rust-project.json"],
    ),
    (
        "lua",
        "lua-language-server",
        &[],
        &[".luarc.json", ".luarc.jsonc", ".stylua.toml"],
    ),
    (
        "python",
        "pyright-langserver",
        &["--stdio"],
        &[
            "pyproject.toml",
            "setup.py",
            "setup.cfg",
            "requirements.txt",
            "pyrightconfig.json",
        ],
    ),
];

impl LspSectionConfig {
    /// Every server to run: the built-in ones and the user's, minus the disabled; none when
    /// `lsp.enabled` is off.
    pub fn resolved_servers(&self) -> Vec<ResolvedLspServer> {
        let mut languages: Vec<&str> = BUILTIN_LSP_SERVERS.iter().map(|(l, ..)| *l).collect();
        for l in self.servers.keys() {
            if !languages.contains(&l.as_str()) {
                languages.push(l);
            }
        }
        languages
            .into_iter()
            .filter_map(|l| self.server_for(l))
            .collect()
    }

    /// The server for `language`, if one is configured or built in and not disabled.
    pub fn server_for(&self, language: &str) -> Option<ResolvedLspServer> {
        if !self.enabled {
            return None;
        }
        let user = self.servers.get(language);
        if user.is_some_and(|u| !u.enabled) {
            return None;
        }
        let builtin = BUILTIN_LSP_SERVERS
            .iter()
            .find(|(lang, ..)| *lang == language);
        let user_command = user.and_then(|u| u.command.clone());
        let (command, default_args, default_markers): (String, Vec<String>, Vec<String>) =
            match (user_command, builtin) {
                (Some(cmd), Some((_, builtin_cmd, args, markers))) => {
                    // Keep the built-in arguments only when the command is the built-in one.
                    let args = if cmd == *builtin_cmd {
                        args.iter().map(|a| (*a).to_owned()).collect()
                    } else {
                        Vec::new()
                    };
                    (cmd, args, markers.iter().map(|m| (*m).to_owned()).collect())
                }
                (Some(cmd), None) => (cmd, Vec::new(), Vec::new()),
                (None, Some((_, cmd, args, markers))) => (
                    (*cmd).to_owned(),
                    args.iter().map(|a| (*a).to_owned()).collect(),
                    markers.iter().map(|m| (*m).to_owned()).collect(),
                ),
                (None, None) => return None,
            };
        let mut root_markers = user
            .and_then(|u| u.root_markers.clone())
            .unwrap_or(default_markers);
        if !root_markers.iter().any(|m| m == ".git") {
            root_markers.push(".git".to_owned());
        }
        Some(ResolvedLspServer {
            language: language.to_owned(),
            command,
            args: user.and_then(|u| u.args.clone()).unwrap_or(default_args),
            root_markers,
            init_options: user
                .and_then(|u| u.init_options.clone())
                .filter(|v| !is_empty_json(v)),
            settings: user
                .and_then(|u| u.settings.clone())
                .filter(|v| !is_empty_json(v)),
        })
    }
}

/// Lua's `{}` arrives as an empty array or object; either means "nothing".
fn is_empty_json(v: &serde_json::Value) -> bool {
    match v {
        serde_json::Value::Null => true,
        serde_json::Value::Array(a) => a.is_empty(),
        serde_json::Value::Object(o) => o.is_empty(),
        _ => false,
    }
}

/// `[capture]` configuration section: shell command records.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, default)]
pub struct CaptureSectionConfig {
    pub enabled: bool,
    pub max_records: u32,
    pub max_bytes: u64,
}

impl Default for CaptureSectionConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            max_records: 1000,
            max_bytes: 64 << 20,
        }
    }
}

/// Style table accepted by `theme.*` fields in `init.lua`.
#[derive(Clone, Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, default)]
pub struct StyleTableConfig {
    pub fg: Option<String>,
    pub bg: Option<String>,
    pub bold: Option<bool>,
    pub dim: Option<bool>,
    pub italic: Option<bool>,
    pub underline: Option<bool>,
    pub reverse: Option<bool>,
}

/// Either a shorthand color string (`"magenta"`, `"#ff8800"`) or a style table.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum StyleInput {
    Color(String),
    Table(StyleTableConfig),
}

impl StyleInput {
    fn to_wire(&self, field: &str) -> Result<WireCellStyle> {
        match self {
            Self::Color(c) => Ok(WireCellStyle {
                fg: Some(parse_color(c).with_context(|| format!("invalid theme.{field} color"))?),
                ..WireCellStyle::default()
            }),
            Self::Table(t) => Ok(WireCellStyle {
                fg: t
                    .fg
                    .as_deref()
                    .map(|c| {
                        parse_color(c).with_context(|| format!("invalid theme.{field}.fg color"))
                    })
                    .transpose()?,
                bg: t
                    .bg
                    .as_deref()
                    .map(|c| {
                        parse_color(c).with_context(|| format!("invalid theme.{field}.bg color"))
                    })
                    .transpose()?,
                bold: t.bold,
                dim: t.dim,
                italic: t.italic,
                underline: t.underline,
                reverse: t.reverse,
            }),
        }
    }
}

/// `[theme]` configuration section.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, default)]
pub struct ThemeSectionConfig {
    pub syntax_colors: bool,
    pub text: Option<StyleInput>,
    pub gutter: Option<StyleInput>,
    pub gutter_active: Option<StyleInput>,
    pub eof_tilde: Option<StyleInput>,
    pub selection_primary: Option<StyleInput>,
    pub selection_secondary: Option<StyleInput>,
    pub cursor_secondary: Option<StyleInput>,
    pub statusline: Option<StyleInput>,
    pub statusline_normal: Option<StyleInput>,
    pub statusline_select: Option<StyleInput>,
    pub statusline_insert: Option<StyleInput>,
    pub statusline_error: Option<StyleInput>,
    pub keyword: Option<StyleInput>,
    pub function: Option<StyleInput>,
    pub type_name: Option<StyleInput>,
    pub string: Option<StyleInput>,
    pub number: Option<StyleInput>,
    pub comment: Option<StyleInput>,
    pub constant: Option<StyleInput>,
    pub operator: Option<StyleInput>,
    pub variable: Option<StyleInput>,
    pub property: Option<StyleInput>,
    pub attribute: Option<StyleInput>,
    pub punctuation: Option<StyleInput>,
}

impl Default for ThemeSectionConfig {
    fn default() -> Self {
        Self {
            syntax_colors: true,
            text: None,
            gutter: None,
            gutter_active: None,
            eof_tilde: None,
            selection_primary: None,
            selection_secondary: None,
            cursor_secondary: None,
            statusline: None,
            statusline_normal: None,
            statusline_select: None,
            statusline_insert: None,
            statusline_error: None,
            keyword: None,
            function: None,
            type_name: None,
            string: None,
            number: None,
            comment: None,
            constant: None,
            operator: None,
            variable: None,
            property: None,
            attribute: None,
            punctuation: None,
        }
    }
}

impl ThemeSectionConfig {
    pub fn to_wire_spec(&self) -> Result<ThemeWireSpec> {
        let conv = |opt: &Option<StyleInput>, name: &str| -> Result<Option<WireCellStyle>> {
            opt.as_ref().map(|s| s.to_wire(name)).transpose()
        };
        Ok(ThemeWireSpec {
            text: conv(&self.text, "text")?,
            gutter: conv(&self.gutter, "gutter")?,
            gutter_active: conv(&self.gutter_active, "gutter_active")?,
            eof_tilde: conv(&self.eof_tilde, "eof_tilde")?,
            selection_primary: conv(&self.selection_primary, "selection_primary")?,
            selection_secondary: conv(&self.selection_secondary, "selection_secondary")?,
            cursor_secondary: conv(&self.cursor_secondary, "cursor_secondary")?,
            statusline: conv(&self.statusline, "statusline")?,
            statusline_normal: conv(&self.statusline_normal, "statusline_normal")?,
            statusline_select: conv(&self.statusline_select, "statusline_select")?,
            statusline_insert: conv(&self.statusline_insert, "statusline_insert")?,
            statusline_error: conv(&self.statusline_error, "statusline_error")?,
            keyword: conv(&self.keyword, "keyword")?,
            function: conv(&self.function, "function")?,
            type_name: conv(&self.type_name, "type_name")?,
            string: conv(&self.string, "string")?,
            number: conv(&self.number, "number")?,
            comment: conv(&self.comment, "comment")?,
            constant: conv(&self.constant, "constant")?,
            operator: conv(&self.operator, "operator")?,
            variable: conv(&self.variable, "variable")?,
            property: conv(&self.property, "property")?,
            attribute: conv(&self.attribute, "attribute")?,
            punctuation: conv(&self.punctuation, "punctuation")?,
        })
    }
}

/// `plugins.<name>`: one WebAssembly plugin.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, default)]
pub struct PluginConfig {
    pub enabled: bool,
    /// What it may use, of the permissions its manifest asks for.
    pub allow: Vec<Permission>,
}

impl Default for PluginConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            allow: Vec::new(),
        }
    }
}

/// `keymap`: keys bound to `:` command lines, per dialect and mode.
#[derive(Clone, Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, default)]
pub struct KeymapConfig {
    pub helix: ModeKeymap,
    pub vim: ModeKeymap,
}

/// One dialect's bindings: key notation (`"<space>s"`, `"<C-t>"`) to a command line run as if
/// typed after `:`.
#[derive(Clone, Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, default)]
pub struct ModeKeymap {
    pub normal: BTreeMap<String, String>,
    pub select: BTreeMap<String, String>,
    pub insert: BTreeMap<String, String>,
}

/// How the keys typed so far relate to a mode's bindings.
#[derive(Debug, Eq, PartialEq)]
pub enum KeyMatch<'a> {
    /// They are a binding: run this command line.
    Command(&'a str),
    /// They start one or more bindings: wait for the next key.
    Prefix,
    None,
}

impl KeymapConfig {
    pub fn bindings(&self, dialect: DialectKind, mode: Mode) -> &BTreeMap<String, String> {
        let modes = match dialect {
            DialectKind::Helix => &self.helix,
            DialectKind::Vim => &self.vim,
        };
        match mode {
            Mode::Normal => &modes.normal,
            Mode::Select => &modes.select,
            Mode::Insert => &modes.insert,
        }
    }

    /// Looks `keys` up in the bindings of `dialect` in `mode`.
    // ponytail: parses the notation of every binding per key press, which is nothing next to
    // a keystroke's render for tens of bindings; parse once per config load if keymaps grow.
    pub fn lookup(&self, dialect: DialectKind, mode: Mode, keys: &[KeyEvent]) -> KeyMatch<'_> {
        let mut prefix = false;
        for (notation, command) in self.bindings(dialect, mode) {
            let Ok(bound) = parse_key_notation(notation) else {
                continue;
            };
            if bound == keys {
                return KeyMatch::Command(command);
            }
            prefix |= bound.starts_with(keys);
        }
        if prefix {
            KeyMatch::Prefix
        } else {
            KeyMatch::None
        }
    }

    fn validate(&self) -> Result<()> {
        for (dialect, modes) in [("helix", &self.helix), ("vim", &self.vim)] {
            for (mode, bindings) in [
                ("normal", &modes.normal),
                ("select", &modes.select),
                ("insert", &modes.insert),
            ] {
                let mut parsed = Vec::new();
                for (notation, command) in bindings {
                    let at = format!("keymap.{dialect}.{mode}[{notation:?}]");
                    let keys = parse_key_notation(notation)
                        .ok()
                        .filter(|k| !k.is_empty())
                        .with_context(|| format!("{at}: not a key sequence"))?;
                    if command.trim().is_empty() {
                        bail!("{at}: the command must not be empty");
                    }
                    // The terminal sends Shift with a character as the character itself.
                    if keys.iter().any(|k| {
                        matches!(k.code, KeyCode::Char(_)) && k.modifiers.contains(Modifiers::SHIFT)
                    }) {
                        bail!("{at}: write the shifted character (`X`, not `<S-x>`)");
                    }
                    // An unknown `<name>` parses as its letters, starting with a literal `<`.
                    if notation.replace("<lt>", "").contains('<')
                        && keys.iter().any(|k| k.code == KeyCode::Char('<'))
                    {
                        bail!("{at}: unknown key name; write `<lt>` for `<`");
                    }
                    // Typing must stay typing: only a single key with Ctrl or Alt.
                    if mode == "insert"
                        && !(keys.len() == 1
                            && (keys[0].modifiers.contains(Modifiers::CTRL)
                                || keys[0].modifiers.contains(Modifiers::ALT)))
                    {
                        bail!("{at}: an insert-mode binding must be one key with Ctrl or Alt");
                    }
                    parsed.push((notation, keys));
                }
                for (a, keys_a) in &parsed {
                    if let Some((b, keys_b)) = parsed
                        .iter()
                        .find(|(b, keys_b)| b != a && keys_b.starts_with(keys_a))
                    {
                        if keys_b == keys_a {
                            bail!("keymap.{dialect}.{mode}: {a:?} and {b:?} are the same keys");
                        }
                        bail!(
                            "keymap.{dialect}.{mode}: {a:?} is the start of {b:?}, so it could never wait for the rest"
                        );
                    }
                }
            }
        }
        Ok(())
    }
}

/// Top-level validated Pilobolus configuration schema.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, default)]
pub struct EditorConfig {
    pub dialect: ConfigDialect,
    pub editor: EditorSectionConfig,
    pub syntax: SyntaxSectionConfig,
    pub ui: UiSectionConfig,
    pub external: ExternalSectionConfig,
    pub index: IndexSectionConfig,
    pub lsp: LspSectionConfig,
    pub capture: CaptureSectionConfig,
    pub theme: ThemeSectionConfig,
    pub plugins: BTreeMap<String, PluginConfig>,
    pub plugin_workers: u32,
    pub keymap: KeymapConfig,
}

impl Default for EditorConfig {
    fn default() -> Self {
        Self {
            dialect: ConfigDialect::default(),
            editor: EditorSectionConfig::default(),
            syntax: SyntaxSectionConfig::default(),
            ui: UiSectionConfig::default(),
            external: ExternalSectionConfig::default(),
            index: IndexSectionConfig::default(),
            lsp: LspSectionConfig::default(),
            capture: CaptureSectionConfig::default(),
            theme: ThemeSectionConfig::default(),
            plugins: BTreeMap::new(),
            plugin_workers: 2,
            keymap: KeymapConfig::default(),
        }
    }
}

impl EditorConfig {
    /// Validates semantic constraints not expressed by field types alone.
    pub fn validate(&self) -> Result<()> {
        if !(1..=16).contains(&self.editor.tab_width) {
            bail!(
                "editor.tab_width must be in 1..=16, got {}",
                self.editor.tab_width
            );
        }
        if self.external.debounce_ms > MAX_WATCH_BATCH_DELAY_MS {
            bail!(
                "external.debounce_ms must be in 0..={MAX_WATCH_BATCH_DELAY_MS}, got {}",
                self.external.debounce_ms
            );
        }
        if !(100..=60_000).contains(&self.lsp.timeout_ms) {
            bail!(
                "lsp.timeout_ms must be in 100..=60000, got {}",
                self.lsp.timeout_ms
            );
        }
        if self.lsp.max_restarts > 20 {
            bail!(
                "lsp.max_restarts must be in 0..=20, got {}",
                self.lsp.max_restarts
            );
        }
        for (lang, server) in &self.lsp.servers {
            if server
                .command
                .as_deref()
                .is_some_and(|c| c.trim().is_empty())
            {
                bail!("lsp.servers.{lang}.command must not be empty");
            }
        }
        if !(1..=100_000).contains(&self.capture.max_records) {
            bail!(
                "capture.max_records must be in 1..=100000, got {}",
                self.capture.max_records
            );
        }
        if self.capture.max_bytes < 4096 {
            bail!(
                "capture.max_bytes must be at least 4096, got {}",
                self.capture.max_bytes
            );
        }
        for pattern in &self.index.exclude {
            if pattern.trim().is_empty() {
                bail!("index.exclude patterns must not be empty");
            }
        }
        for name in self.plugins.keys() {
            if !editor_plugin::is_valid_name(name) {
                bail!("plugins.{name}: a plugin name must match [a-z0-9_-]+");
            }
        }
        if !(1..=16).contains(&self.plugin_workers) {
            bail!(
                "plugin_workers must be in 1..=16, got {}",
                self.plugin_workers
            );
        }
        self.keymap.validate()?;
        let _ = self.theme.to_wire_spec()?;
        Ok(())
    }

    /// Converts UI, tab-width, and theme settings into the client wire specification.
    pub fn to_client_spec(&self) -> Result<ClientConfigSpec> {
        Ok(ClientConfigSpec {
            layout: LayoutOptions {
                line_numbers: self.ui.line_numbers,
                relative_line_numbers: self.ui.relative_line_numbers,
                statusline: self.ui.statusline,
                tab_width: self.editor.tab_width,
            },
            syntax_colors: self.theme.syntax_colors,
            theme: self.theme.to_wire_spec()?,
        })
    }
}

/// Parses a color specification string (`"default"`, `"red"`, `"ansi:4"`, `"ansi256:120"`, `"#rrggbb"`).
pub fn parse_color(raw: &str) -> Result<WireColor> {
    let s = raw.trim();
    if s.eq_ignore_ascii_case("default") {
        return Ok(WireColor::Default);
    }
    if let Some(hex) = s.strip_prefix('#') {
        if hex.len() != 6 {
            bail!("hex color {s:?} must have 6 hex digits (#rrggbb)");
        }
        let r = u8::from_str_radix(&hex[0..2], 16)
            .with_context(|| format!("invalid hex color {s:?}"))?;
        let g = u8::from_str_radix(&hex[2..4], 16)
            .with_context(|| format!("invalid hex color {s:?}"))?;
        let b = u8::from_str_radix(&hex[4..6], 16)
            .with_context(|| format!("invalid hex color {s:?}"))?;
        return Ok(WireColor::Rgb(r, g, b));
    }
    if let Some(rest) = s.strip_prefix("ansi:") {
        let idx: u8 = rest
            .parse()
            .with_context(|| format!("invalid ansi color index {s:?}"))?;
        if idx > 15 {
            bail!("ansi color index must be 0..=15, got {idx}");
        }
        return Ok(WireColor::Ansi(idx));
    }
    if let Some(rest) = s.strip_prefix("ansi256:") {
        let idx: u8 = rest
            .parse()
            .with_context(|| format!("invalid ansi256 color index {s:?}"))?;
        return Ok(WireColor::Ansi256(idx));
    }
    let ansi = match s.to_ascii_lowercase().as_str() {
        "black" => 0,
        "red" => 1,
        "green" => 2,
        "yellow" => 3,
        "blue" => 4,
        "magenta" => 5,
        "cyan" => 6,
        "white" => 7,
        "bright_black" | "gray" | "grey" => 8,
        "bright_red" => 9,
        "bright_green" => 10,
        "bright_yellow" => 11,
        "bright_blue" => 12,
        "bright_magenta" => 13,
        "bright_cyan" => 14,
        "bright_white" => 15,
        _ => bail!("unknown color {s:?}"),
    };
    Ok(WireColor::Ansi(ansi))
}

/// Evaluates `init.lua` source inside a sandboxed Lua 5.4 VM and validates the resulting schema.
pub fn eval_lua_config(source: &str) -> Result<EditorConfig> {
    let stdlib = StdLib::TABLE | StdLib::STRING | StdLib::MATH | StdLib::UTF8;
    let lua = Lua::new_with(stdlib, LuaOptions::default())
        .map_err(|e| anyhow::anyhow!("failed to initialize sandboxed Lua VM: {e}"))?;
    lua.set_memory_limit(LUA_MEMORY_LIMIT_BYTES)
        .map_err(|e| anyhow::anyhow!("failed to set Lua memory limit: {e}"))?;

    let steps = AtomicU64::new(0);
    lua.set_hook(
        HookTriggers::new().every_nth_instruction(10_000),
        move |_lua, _debug| {
            let total = steps.fetch_add(10_000, Ordering::Relaxed) + 10_000;
            if total > LUA_INSTRUCTION_LIMIT {
                Err(mlua::Error::RuntimeError(format!(
                    "lua config exceeded instruction limit ({LUA_INSTRUCTION_LIMIT})"
                )))
            } else {
                Ok(VmState::Continue)
            }
        },
    )
    .map_err(|e| anyhow::anyhow!("failed to install Lua instruction hook: {e}"))?;

    // The base library is always loaded: its file loaders read arbitrary paths, and `print`
    // writes to the process's stdout, which may be the editor's terminal.
    for name in ["dofile", "loadfile", "load", "require", "print"] {
        lua.globals()
            .set(name, Value::Nil)
            .map_err(|e| anyhow::anyhow!("failed to remove {name} from Lua globals: {e}"))?;
    }

    // Expose `pb = { config = {}, setup = function(opts) pb.config = opts end }`
    let pb = lua
        .create_table()
        .map_err(|e| anyhow::anyhow!("failed to create pb table: {e}"))?;
    let initial_cfg = lua
        .create_table()
        .map_err(|e| anyhow::anyhow!("failed to create pb.config table: {e}"))?;
    pb.set("config", initial_cfg)
        .map_err(|e| anyhow::anyhow!("failed to set pb.config: {e}"))?;
    let setup_fn = lua
        .create_function(|lua_ctx, opts: Value| {
            let pb_tbl: mlua::Table = lua_ctx.globals().get("pb")?;
            pb_tbl.set("config", opts)?;
            Ok(())
        })
        .map_err(|e| anyhow::anyhow!("failed to create pb.setup: {e}"))?;
    pb.set("setup", setup_fn)
        .map_err(|e| anyhow::anyhow!("failed to set pb.setup: {e}"))?;
    lua.globals()
        .set("pb", pb)
        .map_err(|e| anyhow::anyhow!("failed to register pb global: {e}"))?;

    let ret: Value = lua
        .load(source)
        .set_name("init.lua")
        .eval()
        .map_err(|e| anyhow::anyhow!("lua config error: {e}"))?;

    let cfg_val = match ret {
        Value::Nil => {
            let pb_tbl: mlua::Table = lua
                .globals()
                .get("pb")
                .map_err(|e| anyhow::anyhow!("missing pb global: {e}"))?;
            pb_tbl
                .get::<Value>("config")
                .map_err(|e| anyhow::anyhow!("missing pb.config: {e}"))?
        }
        other => other,
    };

    let config = match cfg_val {
        Value::Nil => EditorConfig::default(),
        Value::Table(tbl) => {
            if tbl.is_empty() {
                EditorConfig::default()
            } else {
                lua.from_value::<EditorConfig>(Value::Table(tbl))
                    .map_err(|e| anyhow::anyhow!("invalid config schema: {e}"))?
            }
        }
        other => bail!("config must return a table, got {}", other.type_name()),
    };

    config.validate()?;
    Ok(config)
}

/// Resolved filesystem paths for config, JSON cache, and generated LuaCATS definitions.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct ConfigPaths {
    pub config_path: PathBuf,
    pub cache_file: PathBuf,
    pub luacats_file: PathBuf,
}

impl ConfigPaths {
    /// Resolves config and cache paths from `explicit_config` or XDG / `$HOME` defaults.
    pub fn resolve(explicit_config: Option<&Path>) -> Result<Self> {
        let config_path = match explicit_config {
            Some(p) => {
                if p.is_absolute() {
                    p.to_path_buf()
                } else {
                    std::env::current_dir()
                        .unwrap_or_else(|_| PathBuf::from("."))
                        .join(p)
                }
            }
            None => {
                let base = std::env::var_os("XDG_CONFIG_HOME")
                    .filter(|v| !v.is_empty())
                    .map(PathBuf::from)
                    .or_else(|| {
                        std::env::var_os("HOME")
                            .filter(|v| !v.is_empty())
                            .map(|h| PathBuf::from(h).join(".config"))
                    })
                    .unwrap_or_else(|| PathBuf::from("."));
                base.join("pilobolus").join("init.lua")
            }
        };

        let cache_dir = std::env::var_os("XDG_CACHE_HOME")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
            .or_else(|| {
                std::env::var_os("HOME")
                    .filter(|v| !v.is_empty())
                    .map(|h| PathBuf::from(h).join(".cache"))
            })
            .unwrap_or_else(|| PathBuf::from("/tmp"))
            .join("pilobolus");

        Ok(Self::from_explicit(config_path, cache_dir))
    }

    /// Builds deterministic paths from an explicit `config_path` and `cache_dir` (ideal for tests).
    pub fn from_explicit(config_path: PathBuf, cache_dir: PathBuf) -> Self {
        let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
        for b in config_path.as_os_str().as_encoded_bytes() {
            hash ^= u64::from(*b);
            hash = hash.wrapping_mul(0x0100_0000_01b3);
        }
        Self {
            config_path,
            cache_file: cache_dir.join(format!("config-{hash:016x}.json")),
            luacats_file: cache_dir.join("luacats").join("pilobolus.lua"),
        }
    }
}

/// How [`load_config_with_cache`] obtained the returned [`EditorConfig`].
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ConfigLoadKind {
    Default,
    CacheHit,
    EvaluatedLua,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct ConfigCacheEnvelope {
    schema_version: u32,
    source_path: String,
    mtime_sec: u64,
    mtime_nsec: u32,
    size_bytes: u64,
    config: EditorConfig,
}

fn file_fingerprint(meta: &std::fs::Metadata) -> Result<(u64, u32, u64)> {
    let modified = meta
        .modified()
        .context("failed to read config modification time")?;
    let dur = modified.duration_since(UNIX_EPOCH).unwrap_or_default();
    Ok((dur.as_secs(), dur.subsec_nanos(), meta.len()))
}

/// Loads config using the fast JSON snapshot cache when `init.lua` is unchanged, falling back
/// to sandboxed Lua evaluation and regenerating the JSON snapshot + LuaCATS file on cache miss.
pub fn load_config_with_cache(paths: &ConfigPaths) -> Result<(EditorConfig, ConfigLoadKind)> {
    let meta = match std::fs::metadata(&paths.config_path) {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            return Ok((EditorConfig::default(), ConfigLoadKind::Default));
        }
        Err(e) => {
            return Err(e)
                .with_context(|| format!("failed to stat {}", paths.config_path.display()));
        }
    };

    let source_path = paths.config_path.to_string_lossy().into_owned();
    let (mtime_sec, mtime_nsec, size_bytes) = file_fingerprint(&meta)?;

    if let Ok(raw_cache) = std::fs::read(&paths.cache_file)
        && let Ok(env) = serde_json::from_slice::<ConfigCacheEnvelope>(&raw_cache)
        && env.schema_version == CONFIG_CACHE_SCHEMA_VERSION
        && env.source_path == source_path
        && env.mtime_sec == mtime_sec
        && env.mtime_nsec == mtime_nsec
        && env.size_bytes == size_bytes
        && env.config.validate().is_ok()
    {
        return Ok((env.config, ConfigLoadKind::CacheHit));
    }

    let lua_src = std::fs::read_to_string(&paths.config_path)
        .with_context(|| format!("failed to read {}", paths.config_path.display()))?;
    let config = eval_lua_config(&lua_src)?;

    let env = ConfigCacheEnvelope {
        schema_version: CONFIG_CACHE_SCHEMA_VERSION,
        source_path,
        mtime_sec,
        mtime_nsec,
        size_bytes,
        config: config.clone(),
    };

    // Best-effort atomic cache & LuaCATS write (read-only cache dir shouldn't block editor startup).
    let _ = write_cache_and_luacats(paths, &env);

    Ok((config, ConfigLoadKind::EvaluatedLua))
}

fn write_cache_and_luacats(paths: &ConfigPaths, env: &ConfigCacheEnvelope) -> Result<()> {
    if let Some(parent) = paths.cache_file.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let json = serde_json::to_vec(env)?;
    let tmp_path = paths
        .cache_file
        .with_extension(format!("json.tmp.{}", std::process::id()));
    write_private_file(&tmp_path, &json)?;
    std::fs::rename(&tmp_path, &paths.cache_file)?;

    if let Some(lc_parent) = paths.luacats_file.parent() {
        std::fs::create_dir_all(lc_parent)?;
    }
    if std::fs::read_to_string(&paths.luacats_file).ok().as_deref() != Some(LUACATS_DEFINITIONS) {
        let lc_tmp = paths
            .luacats_file
            .with_extension(format!("lua.tmp.{}", std::process::id()));
        write_private_file(&lc_tmp, LUACATS_DEFINITIONS.as_bytes())?;
        std::fs::rename(&lc_tmp, &paths.luacats_file)?;
    }
    Ok(())
}

fn write_private_file(path: &Path, bytes: &[u8]) -> Result<()> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;

    let _ = std::fs::remove_file(path);
    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(path)?;
    file.write_all(bytes)?;
    file.flush()?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::TempDir;

    #[test]
    fn lua_config_supports_return_and_pb_setup_and_empty() {
        let empty = eval_lua_config("return {}").unwrap();
        assert_eq!(empty, EditorConfig::default());

        let returned = eval_lua_config(
            r##"
            return {
                dialect = "vim",
                editor = { tab_width = 2, insert_spaces = false },
                syntax = { enabled = true, highlight = false, selection = true },
                ui = { line_numbers = true, relative_line_numbers = true, statusline = true },
                theme = {
                    syntax_colors = true,
                    keyword = { fg = "#ff55aa", bold = true },
                    comment = "bright_black",
                },
            }
            "##,
        )
        .unwrap();
        assert_eq!(returned.dialect, ConfigDialect::Vim);
        assert_eq!(returned.editor.tab_width, 2);
        assert!(!returned.editor.insert_spaces);
        assert!(!returned.syntax.highlight);
        assert!(returned.ui.relative_line_numbers);

        let via_setup = eval_lua_config(
            r#"
            pb.setup({
                dialect = "vim",
                ui = { relative_line_numbers = true },
            })
            "#,
        )
        .unwrap();
        assert_eq!(via_setup.dialect, ConfigDialect::Vim);
        assert!(via_setup.ui.relative_line_numbers);
    }

    #[test]
    fn lua_sandbox_blocks_io_os_and_infinite_loops_and_unknown_fields() {
        assert!(eval_lua_config("io.open('/etc/passwd')").is_err());
        assert!(eval_lua_config("os.execute('echo hi')").is_err());
        assert!(eval_lua_config("return load('return {}')()").is_err());
        assert!(
            eval_lua_config(
                "assert(dofile == nil and loadfile == nil and require == nil and print == nil) return {}"
            )
            .is_ok()
        );
        assert!(eval_lua_config("while true do end").is_err());
        assert!(eval_lua_config("return { unknown_key = 123 }").is_err());
        let plugins = eval_lua_config(
            "return { plugins = { demo = { allow = { 'buffer.read' } }, off = { enabled = false } } }",
        )
        .unwrap();
        assert_eq!(plugins.plugins["demo"].allow, [Permission::BufferRead]);
        assert!(plugins.plugins["demo"].enabled && !plugins.plugins["off"].enabled);
        assert!(eval_lua_config("return { plugins = { Bad = {} } }").is_err());
        assert!(
            eval_lua_config("return { plugins = { demo = { allow = { 'fs.read' } } } }").is_err()
        );
        assert!(eval_lua_config("return { plugins = { demo = { allow = {} } } }").is_ok());
        assert!(eval_lua_config("return { plugin_workers = 0 }").is_err());

        let keys = eval_lua_config(
            "return { keymap = { helix = { normal = { ['<space>s'] = 'p.up (' }, insert = { ['<C-t>'] = 'w' } } } }",
        )
        .unwrap()
        .keymap;
        let typed = |k| parse_key_notation(k).unwrap();
        let (helix, normal) = (DialectKind::Helix, Mode::Normal);
        assert_eq!(
            keys.lookup(helix, normal, &typed("<space>")),
            KeyMatch::Prefix
        );
        assert_eq!(
            keys.lookup(helix, normal, &typed("<space>s")),
            KeyMatch::Command("p.up (")
        );
        assert_eq!(keys.lookup(helix, normal, &typed("x")), KeyMatch::None);
        assert_eq!(
            keys.lookup(DialectKind::Vim, normal, &typed("<space>")),
            KeyMatch::None
        );
        assert_eq!(
            keys.lookup(helix, Mode::Insert, &typed("<C-t>")),
            KeyMatch::Command("w")
        );
        for bad in [
            "{ helix = { insert = { x = 'w' } } }",
            "{ helix = { normal = { g = 'w', gx = 'w' } } }",
            "{ helix = { normal = { gx = ' ' } } }",
            "{ helix = { normal = { [''] = 'w' } } }",
            "{ helix = { visual = {} } }",
            "{ helix = { normal = { ['<S-x>'] = 'w' } } }",
            "{ helix = { normal = { ['<D-s>'] = 'w' } } }",
            "{ helix = { normal = { [' s'] = 'w', ['<space>s'] = 'w' } } }",
        ] {
            assert!(
                eval_lua_config(&format!("return {{ keymap = {bad} }}")).is_err(),
                "{bad}"
            );
        }
        assert!(eval_lua_config("return { editor = { tab_width = 99 } }").is_err());
        assert!(eval_lua_config("return { external = { debounce_ms = 251 } }").is_err());
        assert!(eval_lua_config("return { external = { debounce_ms = 250 } }").is_ok());
        assert!(eval_lua_config("return { theme = { external_edit = 'red' } }").is_err());
        let ext =
            eval_lua_config("return { external = { watch = false, debounce_ms = 50 } }").unwrap();
        assert_eq!(
            ext.external,
            ExternalSectionConfig {
                watch: false,
                debounce_ms: 50
            }
        );
        assert!(eval_lua_config("return { theme = { keyword = 'not_a_color' } }").is_err());
    }

    #[test]
    fn index_lsp_and_capture_sections() {
        let cfg = eval_lua_config(
            r#"
            return {
                index = { enabled = false, exclude = { "vendor/", "*.min.js" }, threads = 2 },
                lsp = {
                    timeout_ms = 500,
                    servers = {
                        rust = { command = "ra-wrapper", args = { "--log" } },
                        lua = { enabled = false },
                        zig = { command = "zls", root_markers = { "build.zig" }, init_options = { a = 1 } },
                    },
                },
                capture = { max_records = 10 },
            }
            "#,
        )
        .unwrap();
        assert!(!cfg.index.enabled);
        assert_eq!(cfg.index.exclude, vec!["vendor/", "*.min.js"]);
        let rust = cfg.lsp.server_for("rust").unwrap();
        assert_eq!(
            (rust.command.as_str(), rust.args.clone()),
            ("ra-wrapper", vec!["--log".to_owned()])
        );
        assert!(rust.root_markers.contains(&"Cargo.toml".to_owned()));
        assert!(cfg.lsp.server_for("lua").is_none());
        let py = cfg.lsp.server_for("python").unwrap();
        assert_eq!(
            (py.command.as_str(), py.args.clone()),
            ("pyright-langserver", vec!["--stdio".to_owned()])
        );
        let zig = cfg.lsp.server_for("zig").unwrap();
        assert_eq!(zig.root_markers, vec!["build.zig", ".git"]);
        assert_eq!(zig.init_options, Some(serde_json::json!({ "a": 1 })));
        assert!(cfg.lsp.server_for("cobol").is_none());
        assert_eq!(cfg.capture.max_records, 10);
        let off = eval_lua_config("return { lsp = { enabled = false } }").unwrap();
        assert!(off.lsp.server_for("rust").is_none());
        assert!(eval_lua_config("return { lsp = { timeout_ms = 5 } }").is_err());
        assert!(
            eval_lua_config("return { lsp = { servers = { rust = { cmd = 'x' } } } }").is_err()
        );
        assert!(eval_lua_config("return { capture = { max_records = 0 } }").is_err());
        assert!(eval_lua_config("return { index = { exclude = { '' } } }").is_err());
    }

    #[test]
    fn config_cache_hits_without_re_evaluating_lua_and_invalidates_on_change() {
        let dir = TempDir::new().unwrap();
        let config_path = dir.path().join("init.lua");
        let cache_dir = dir.path().join("cache");
        let paths = ConfigPaths::from_explicit(config_path.clone(), cache_dir);

        // Missing init.lua yields default
        let (cfg0, kind0) = load_config_with_cache(&paths).unwrap();
        assert_eq!(kind0, ConfigLoadKind::Default);
        assert_eq!(cfg0, EditorConfig::default());

        // Write valid init.lua -> EvaluatedLua, writes JSON cache + LuaCATS
        std::fs::write(&config_path, "return { dialect = 'vim' }").unwrap();
        let (cfg1, kind1) = load_config_with_cache(&paths).unwrap();
        assert_eq!(kind1, ConfigLoadKind::EvaluatedLua);
        assert_eq!(cfg1.dialect, ConfigDialect::Vim);
        assert!(paths.cache_file.exists());
        assert!(paths.luacats_file.exists());

        // Second load with unchanged mtime/size -> CacheHit
        let (cfg2, kind2) = load_config_with_cache(&paths).unwrap();
        assert_eq!(kind2, ConfigLoadKind::CacheHit);
        assert_eq!(cfg2.dialect, ConfigDialect::Vim);

        // Update init.lua (different length -> fingerprint invalidates immediately)
        std::fs::write(
            &config_path,
            "return { dialect = 'helix', editor = { tab_width = 8 } }",
        )
        .unwrap();
        let (cfg3, kind3) = load_config_with_cache(&paths).unwrap();
        assert_eq!(kind3, ConfigLoadKind::EvaluatedLua);
        assert_eq!(cfg3.dialect, ConfigDialect::Helix);
        assert_eq!(cfg3.editor.tab_width, 8);
    }
}
