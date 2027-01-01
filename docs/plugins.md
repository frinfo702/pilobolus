# Pilobolus Wasm Plugins

Pilobolus runs WebAssembly (Wasm) plugins inside the headless workspace server via **WAMR** (WebAssembly Micro Runtime). Because the server owns all views, documents, and language servers, plugins can extend both the **UI** (commands, pickers, icons, popups, images, virtual buffers, modes) and the **backend** (languages, LSP servers, diagnostics, custom file formats, background processes).

![Pilobolus plugin sandbox and host call architecture](images/plugin-architecture.svg)

## Installing and configuring plugins

Installed plugins live under `$XDG_DATA_HOME/pilobolus/plugins/<id>/` (`~/.local/share/pilobolus/plugins/<id>/`), containing `plugin.toml` and `plugin.wasm`.

```sh
# Install from a local directory with plugin.toml
pb plugin install ./my-plugin-dir

# Install a single .wasm file (deny-all permissions)
pb plugin install ./my-plugin.wasm

# Download a .wasm binary (and adjacent plugin.toml if present)
pb plugin install https://.../plugin.wasm

pb plugin list
pb plugin remove <id>
```

Restart the workspace server (`pb server stop`, then `pb`) after installing a plugin. Browse official language servers and extensions in the [Extensions catalog](../official-plugins/README.md).

### `init.lua` configuration

```lua
return {
  plugins = {
    enabled = true,
    -- Configure or disable an installed plugin
    zig = {
      enabled = true,
      settings = { format_on_save = true },
    },
    -- Load a plugin directly from a local development directory or .wasm file
    my_dev = {
      path = "/path/to/my-plugin",
      settings = {},
    },
  },
}
```

### Selecting an LSP server per language

LSP tool plugins (such as `clangd` or `basedpyright`) register a reusable tool rather than binding directly to a language. Select which tool a language uses in `lsp.servers`:

```lua
return {
  lsp = {
    servers = {
      c = "clangd",
      cpp = "clangd",
      python = "basedpyright",
    },
    -- Optional per-tool overrides applied wherever the tool is selected
    tools = {
      clangd = {
        command = "/path/to/clangd",
        args = { "--background-index" },
        root_markers = { "compile_commands.json", "CMakeLists.txt" },
        init_options = {},
        settings = {},
      },
    },
  },
}
```

- `lsp.servers.<language>` accepts either a plugin tool name string or an inline server table (`{ command = "...", args = { ... } }`).
- `lsp.tools.<tool>` overrides `command`, `args`, `root_markers`, `init_options`, and `settings` (`args = {}` clears default arguments).
- Built-in defaults exist for Rust (`rust-analyzer`), Lua (`lua-language-server`), and Python (`pyright-langserver`) and are overridden when `lsp.servers.<language>` is set.

## Manifest (`plugin.toml`)

Permissions are **deny-by-default**. The manifest parser is a line-oriented TOML subset, so arrays like `exec = [...]` must stay on a single line:

```toml
id = "zig"
name = "Zig Language Support"
abi_version = 1
entry = "plugin.wasm"

[permissions]
lsp = true              # backend.register_lsp, register_lsp_tool, lsp_request
exec = ["zls", "zig"]   # command allow-list for backend.exec / spawn / reconnect
fs_read = false         # read files or set cwd outside the workspace root
client_env = []         # client environment variables readable via editor.get_client_env
```

`abi_version` is verified when the plugin loads. An optional `version` string may also be included for log messages.

## Core Wasm ABI v1

Plugins can be written in any language targeting `wasm32-freestanding` (Zig, Rust, TinyGo, AssemblyScript, etc.).

### Guest exports

| Export | Signature | Notes |
| --- | --- | --- |
| `pb_abi_version` | `() -> u32` | Required. Must return `1`. |
| `pb_alloc` | `(len: u32) -> u32` | Required. Allocates `len` bytes in linear memory for host writes. |
| `pb_dealloc` | `(ptr: u32, len: u32) -> void` | Required. Frees a buffer allocated by `pb_alloc`. |
| `pb_init` | `(ptr: u32, len: u32) -> u64` | Required. Called once on load with `settings` JSON; returns packed `(ptr << 32) \| len`. |
| `pb_handle` | `(ptr: u32, len: u32) -> u64` | Optional. Called asynchronously off the server lock for events. |

### Host imports

```zig
// Module: "pb", Symbol: "pb_host_call"
// Writes response JSON into out_ptr[0..out_cap].
// Returns:
//   >= 0  : bytes written
//   -1    : error (invalid pointers/args or payload exceeds 4 MiB)
//   <= -2 : response exceeded out_cap; `-ret` is the required size.
//           Allocate `-ret` bytes and fetch it with pb_host_take without
//           re-running side effects.
extern "pb" fn pb_host_call(
    op_ptr: u32, op_len: u32,
    req_ptr: u32, req_len: u32,
    out_ptr: u32, out_cap: u32,
) i32;

// Module: "pb", Symbol: "pb_host_take"
// Copies the stashed oversized response from the last pb_host_call and clears it.
extern "pb" fn pb_host_take(out_ptr: u32, out_cap: u32) i32;
```

## Events (`pb_handle`)

`pb_handle` receives a UTF-8 JSON object tagged by `"kind"`:

| `kind` | Payload | Trigger |
| --- | --- | --- |
| `command` | `{"kind":"command","name":"hello","args":"world","view_id":1,"document_id":1}` | Command registered via `ui.register_command` |
| `picker_select` | `{"kind":"picker_select","callback_id":42,"item_id":"a","view_id":1}` | Selection in `ui.open_picker` |
| `surface_open` | `{"kind":"surface_open","surface":"picker"\|"popup"\|"image"\|"split","title":"…","view_id":1,…}` | Claimed overlay or split opened (`ui.claim_surface`) |
| `document_changed` | `{"kind":"document_changed","document_id":1,"path":"/…/a.typ"}` | Watched document opened or edited (`backend.watch_documents`) |
| `cursor_moved` | `{"kind":"cursor_moved","view_id":1,"document_id":1,"path":"/…/a.typ","line":12}` | Cursor line or active watched document changed in a view (`backend.watch_documents`) |
| `document_closed` | `{"kind":"document_closed","document_id":1,"path":"/…/a.typ"}` | Watched document closed or saved elsewhere |
| `image_closed` | `{"kind":"image_closed","view_id":1}` | External image window closed (`ui.show_image`) |
| `virtual_buffer_closed` | `{"kind":"virtual_buffer_closed","document_id":2}` | Plugin-owned virtual buffer closed (`:bd`, or last view detached or switched to another buffer) |
| `process_output` | `{"kind":"process_output","process_id":1,"data":"…"}` | Stdout line from `backend.spawn` |
| `process_exit` | `{"kind":"process_exit","process_id":1}` | Spawned process exited |

### Surface placement (`surface_open`)

When `"surface": "popup"` and the anchor is on screen, the event includes `placement` in terminal cell coordinates:

```json
{
  "kind": "surface_open",
  "surface": "popup",
  "title": "hover",
  "view_id": 1,
  "placement": {
    "anchor": { "row": 4, "col": 12 },
    "view_size": { "width": 120, "height": 40 },
    "content": { "width": 42, "height": 3 }
  }
}
```

Respond with `{"handled": true}` after launching `pb --float-of <view_id>` (for `"picker"` / `"popup"`), `pb --image-of <view_id>` (for `"image"`), or `pb --document <document_id>` (for `"split"`, which also includes `document_id`, `width`, and `focus`). If no window attaches within 3 seconds, the editor falls back to drawing the overlay or switching the originating view to the buffer itself.

## Backend host calls

| Operation | Timing / Permission | Request & behavior |
| --- | --- | --- |
| `backend.register_language` | `pb_init` | `{"id":"zig","extensions":["zig","zon"],"filenames":[]}` |
| `backend.register_lsp` | `pb_init`, `lsp`, `exec` | `{"language":"zig","command":"zls","args":[],"root_markers":["build.zig",".git"],"init_options":null,"settings":null}` — binds a language server directly. |
| `backend.register_lsp_tool` | `pb_init`, `lsp`, `exec` | `{"id":"clangd","command":"clangd","args":[],"root_markers":[…],"init_options":null,"settings":null}` — registers a reusable tool selected via `lsp.servers.<lang>`. |
| `backend.lsp_request` | `lsp` | `{"path":"…","method":"textDocument/…","params":{…}}` — sends a synchronous LSP request. |
| `backend.set_diagnostics` | — | `{"source":"my-linter","path":"…","items":[{"line":0,"col":0,"end_line":0,"end_col":5,"severity":"error","message":"…"}]}` |
| `backend.exec` | `exec` (`fs_read` if `cwd` outside root) | `{"command":"zig","args":["fmt","--stdin"],"cwd":"…","stdin":"…","stdout_encoding":"text"\|"base64","output_dir":false,"timeout_ms":5000}` → `{"ok":true,"exit_code":0,"stdout":"…","stderr":"…"}` (plus `"files":["…"]` when `output_dir: true`, replacing `{output_dir}` in `args` with a private `0700` host-managed scratch directory). Timeout defaults to 5 s (max 12 s); stdout ≤ 2 MiB, stderr ≤ 512 KiB. |
| `backend.read_output` | — | `{"name":"page-1.png","encoding":"text"\|"base64"}` → `{"ok":true,"data":"…"}` — reads a file (≤ 2 MiB, basename only) from this plugin's most recent `backend.exec` `output_dir`. |
| `backend.watch_documents` | `pb_init` | `{"extensions":["typ"],"debounce_ms":200}` — subscribes to debounced `document_changed` and `cursor_moved` events and immediate `document_closed` events (`debounce_ms` ≤ 5000). |
| `backend.register_format` | `pb_init` | `{"extensions":["ipynb"],"language":"python","cells":{…}}` — custom file codec (see [File formats](#file-formats)). |
| `backend.spawn` | `exec` | `{"command":"python3","args":["-u","-c","…"],"cwd":null}` → `{"ok":true,"process_id":1}` — starts a long-running child process. |
| `backend.process_write` | — | `{"process_id":1,"data":"…\n"}` — writes to a spawned process's stdin. |
| `backend.process_kill` | — | `{"process_id":1}` — sends `SIGTERM` to the process group. |

Spawned processes emit stdout lines as `process_output` (lines over 3 MiB are dropped; stderr is discarded) and `process_exit` when finished. When the server stops, process groups receive `SIGTERM` and are killed after 2 seconds if still running.

## UI & editor host calls

When an operation accepts an optional `view_id`, always forward the `view_id` from the `pb_handle` event; omitting it targets the most recently attached view.

### UI & overlays

| Operation | Request & behavior |
| --- | --- |
| `ui.register_command` | `{"name":"hello","detail":"say hello","files":{"extensions":["typ"]}}` — adds an Ex command to `:` completion and `keymap`. Optional `files` is a filter object `{extensions, line_prefix}` or an array of them (matching when any filter matches, or on the plugin's own virtual buffers): `extensions` matches case-insensitively with or without a leading `.`, and `line_prefix` requires a line starting with that string. |
| `ui.register_mode` | *(init only)* `{"name":"cell","label":"CELL","section":"# %%"}` — registers a custom mode (see [Keys and modes](#keys-and-modes)). |
| `ui.register_keymap` | *(init only)* Binds keys in a mode or file filter (see [Keys and modes](#keys-and-modes)). |
| `ui.register_icon_theme` | *(init only)* Registers a Zed-style icon theme family (see [Icon themes](#icon-themes)). |
| `ui.set_mode` | `{"view_id":1,"mode":"cell"}` — switches the view's mode. |
| `ui.set_status` | `{"view_id":1,"text":"…"}` — sets a transient statusline message. |
| `ui.post_message` | `{"level":"info","text":"…","show":true}` — appends to server messages. |
| `ui.set_indicator` | `{"id":"status","text":"zig","level":"normal","document_id":null}` — persistent statusline pill (`text: null` clears; `document_id` scopes it to one document). |
| `ui.show_popup` / `ui.close_popup` | `{"view_id":1,"anchor":{"line":0,"column_byte":0},"lines":["…"]}` |
| `ui.open_picker` | `{"view_id":1,"title":"…","callback_id":1,"items":[{"id":"a","label":"Alpha","detail":"…"}]}` |
| `ui.show_image` / `ui.close_image` | `{"view_id":1,"png":"<base64>","width":50}` — renders a PNG beside the editor using the [kitty graphics protocol](https://sw.kovidgoyal.net/kitty/graphics-protocol/) (or in a claimed `image` surface window). `width` is 10–90%; payload ≤ 4 MiB. |
| `ui.claim_surface` | *(init only)* `{"surface":"picker"\|"popup"\|"image"\|"split"}` — intercepts overlays or split virtual buffers so a multiplexer plugin can draw them in external windows. |

### Editor & buffers

| Operation | Request & behavior |
| --- | --- |
| `editor.get_active_view` | `{"view_id":null}` → `{"ok":true,"view_id":1,"document_id":1,"path":"…","language":"…","line":0,"column_byte":0,"dirty":false}` |
| `editor.get_buffer_text` | `{"document_id":1,"start_line":null,"end_line":null}` |
| `editor.apply_edits` | `{"document_id":1,"edits":[{"start":{"line":0,"col":0},"end":{"line":0,"col":3},"new_text":"foo"}]}` — in-bounds, UTF-8 aligned, disjoint edits. |
| `editor.open_file` | `{"view_id":1,"path":"…","line":0,"col":0}` — paths outside workspace require `fs_read`; max 4 MiB. |
| `editor.open_virtual_buffer` | `{"view_id":1,"title":"*plugin*","text":"…","read_only":true,"split":false,"width":50,"focus":true,"document_id":null}` — creates a virtual buffer (or replaces the text of one owned by this plugin when `document_id` is set). With `split: true`, opens it in a claimed `"split"` surface (falling back to `view_id` if unclaimed or declined). |
| `editor.close_virtual_buffer` | `{"document_id":1}` — closes a virtual buffer owned by this plugin, detaching dedicated split views showing it and returning other views to their previous buffer. |
| `editor.set_cursor` | `{"view_id":1,"document_id":null,"line":4,"col":0}` — moves the cursor in `view_id`, or in every view showing `document_id` when `document_id` is given. |
| `editor.set_block` | Adds or updates virtual rows drawn under a line (see [Virtual blocks](#virtual-blocks)). |
| `editor.remove_blocks` | `{"document_id":1,"id":null}` — removes one block or all blocks owned by this plugin. |
| `editor.get_blocks` | `{"document_id":1,"from":0,"to":10,"data":true}` — lists this plugin's blocks (`to` exclusive; `data: false` omits opaque data). |
| `editor.get_client_env` | *(requires `permissions.client_env`)* `{"view_id":1}` → `{"ok":true,"env":{…}}` — reads allow-listed env vars from the attached client. |
| `editor.get_server_info` | `{}` → `{"ok":true,"socket":"…","executable":"…","workspace_root":"…","version":"…"}` |
| `editor.reconnect` | *(requires `exec`)* Moves a client to another server over stdio (see [Reconnecting clients](#reconnecting-clients)). |

## Virtual blocks

`editor.set_block` attaches read-only rows beneath a line (or at the end of a section delimited by `until`):

```json
{
  "document_id": 1,
  "id": null,
  "line": 4,
  "until": "# %%",
  "badge": "[1]",
  "lines": [
    { "text": "42", "style": "normal" },
    { "text": "[image/png]", "image": { "png": "<base64>", "cols": 60, "rows": 20 } }
  ],
  "data": "opaque-plugin-state"
}
```

- Blocks track their line across edits and are skipped by the cursor. Passing an existing `id` updates that block in place.
- `style` may be `"normal"`, `"muted"`, or `"error"` (up to 200 rows per block).
- A row with `"image"` renders an inline PNG via the kitty graphics protocol (up to 500×100 cells); terminals without image support show the row's fallback `text`.
- `badge` labels the cell header in framed cell buffers; `data` is hidden and passed back to `format_encode` on save.

## File formats

`backend.register_format` lets a plugin decode a file on open and encode it back on save (used by [Notebooks](../official-plugins/notebook/)).

Format events run in an isolated plugin instance without `pb_init` or host calls, with a 5-second timeout:

```json
// Decode on open
{"kind":"format_decode","path":"…","text":"<raw file>"}
→ {"ok":true,"text":"<buffer text>","blocks":[{"line":0,"until":"# %%","lines":[{"text":"…"}],"data":"…"}]}

// Encode on save
{"kind":"format_encode","path":"…","text":"<buffer text>","previous":"<last file>","blocks":[{"id":1,"line":0,"data":"…"}]}
→ {"ok":true,"text":"<new file>","blocks":[{"line":0,"data":"…"}]}
```

If decoding fails, the file opens as raw text; if encoding fails, the save is aborted.

### Framed cells

Passing a `"cells"` descriptor to `backend.register_format` renders sections starting with `marker` as framed cells with per-cell line numbers and protected markers:

```json
"cells": {
  "marker": "# %%",
  "label": "[ ]",
  "comment": "# ",
  "plain": [{ "tag": "[markdown]", "label": "Markdown" }]
}
```

Cells matching `plain` tags (such as `# %% [markdown]`) are excluded from language highlighting and shown to language servers as comments.

## Keys and modes

Plugins can register custom modes and file-scoped keymaps during `pb_init`:

```json
// Register a mode that highlights sections starting with "# %%"
{"name": "cell", "label": "CELL", "section": "# %%"}

// Register bindings scoped to .py files containing "# %%"
{
  "mode": "normal",
  "files": { "extensions": ["py"], "line_prefix": "# %%" },
  "bindings": [
    { "keys": "<esc>", "mode": "cell" },
    { "keys": "<S-ret>", "command": "nb-run-next", "mode": "cell" },
    { "keys": "<space>r", "command": "nb-run", "label": "run cell" }
  ]
}
```

- `mode` may be `"normal"`, `"select"`, `"insert"`, or a mode registered by the plugin.
- Each binding can enter a `mode`, run an Ex `command`, or `send` keys into normal mode.
- Bindings under `<space>` appear in the space menu for matching files. User `keymap` entries always take precedence over plugin bindings.
- In a custom mode, unbound keys do nothing except `:`, `/`, `<space>`, and Ctrl/Alt chords. Clicking text exits the custom mode.
- The Emacs dialect is always in insert mode, so only `"insert"` and custom-mode bindings apply. There `<space>` does nothing in a custom mode, and `send` keys are read as Helix normal-mode keys.

## Icon themes

Plugins can register Zed-style icon theme families during `pb_init` with `ui.register_icon_theme`. A theme maps files to terminal glyphs and colors, which the client draws before file names in pickers:

```json
{
  "name": "My Icons",
  "author": "you",
  "themes": [
    {
      "name": "My Icons (Dark)",
      "appearance": "dark",
      "file_stems": { "Makefile": "make" },
      "file_suffixes": { "rs": "rust", "js": "javascript" },
      "file_icons": {
        "rust": { "glyph": "", "color": "#c4632a" },
        "javascript": { "glyph": "", "color": "#a8a72a" },
        "make": { "glyph": "", "color": "#7d8590" },
        "default": { "glyph": "", "color": "#7d8590" }
      }
    }
  ]
}
```

- `themes` holds one or more themes. Each has a unique `name`, an optional `appearance` (`"dark"` or `"light"`, shown in the `:icons` picker), `file_stems` and `file_suffixes` mapping a file name or suffix to an icon key, and `file_icons` mapping each key to an icon.
- `glyph` is one or two terminal cells of printable UTF-8, such as a Nerd Font glyph. `color` is optional: `#rrggbb`, a named ANSI color, `ansi:N`, `ansi256:N`, or `default` for the picker row's own color.
- A path resolves to the first match from: the whole file name, each suffix after a dot (`auth.module.js` tries `module.js`, then `js`), the extension, and finally the `default` icon. `default` is used when nothing else matches.
- Only file icons are drawn. The `directory_icons`, `named_directory_icons` and `chevron_icons` fields from Zed's schema are currently unused.

Every registered theme appears in the `:icons` picker. Pin one in `init.lua` with `icon_theme = "My Icons (Dark)"`, or switch at runtime with `:icons <name>`. With neither set, the first registered theme is active. Icons are drawn in the file and buffer pickers, and beside file paths in symbol and grep results. The official [icons](../official-plugins/icons/) plugin provides a Zed-style Nerd Font theme.

Registration is only allowed during `pb_init`; a malformed family is refused with an `{"ok":false,"error":"…"}` response, and a plugin's themes are removed when its initialization fails or it is unloaded.

## Windows and multiplexers

Pilobolus clients show one view each. A multiplexer plugin (such as [Rex panes](../official-plugins/rex/)) opens splits, floating overlays, and image panes by launching additional `pb` clients using `executable` and `socket` from `editor.get_server_info`:

| Command | Behavior |
| --- | --- |
| `pb --socket <socket> --beside <view_id> [file]` | Opens a split on the same buffer/cursor, or on `file`. |
| `pb --socket <socket> --document <document_id>` | Opens a split view attached to an existing virtual buffer. |
| `pb --socket <socket> --float-of <view_id>` | Renders the view's open picker or popup in a dedicated window. |
| `pb --socket <socket> --image-of <view_id>` | Renders the view's `ui.show_image` PNG, resized live (`q` or `Esc` closes). |

## Reconnecting clients

`editor.reconnect` moves a view's client to another server over a local command's stdio (used by [Dev containers](../official-plugins/devcontainer/)):

```json
{
  "view_id": 1,
  "command": "docker",
  "args": ["exec", "-i", "<container>", "pb", "proxy"],
  "path": "/workspaces/app/main.zig"
}
```

- Refused if the current buffer has unsaved changes.
- For security, the client clears the screen, prints the exact command, and requires the user to type `yes` and `Enter` before executing it.
- The target command typically invokes `pb proxy` inside the remote environment to relay stdio to a workspace server of the same version.

## Minimal Zig plugin example

```zig
const std = @import("std");

extern "pb" fn pb_host_call(
    op_ptr: u32, op_len: u32,
    req_ptr: u32, req_len: u32,
    out_ptr: u32, out_cap: u32,
) i32;

var heap_buf: [64 * 1024]u8 = undefined;
var fba = std.heap.FixedBufferAllocator.init(&heap_buf);
var resp_buf: [4096]u8 = undefined;

fn hostCall(op: []const u8, req: []const u8) []const u8 {
    const n = pb_host_call(
        @intFromPtr(op.ptr), @intCast(op.len),
        @intFromPtr(req.ptr), @intCast(req.len),
        @intFromPtr(&resp_buf), resp_buf.len,
    );
    return if (n > 0) resp_buf[0..@intCast(n)] else "";
}

export fn pb_abi_version() u32 { return 1; }
export fn pb_alloc(len: u32) u32 {
    const b = fba.allocator().alloc(u8, len) catch return 0;
    return @intFromPtr(b.ptr);
}
export fn pb_dealloc(_: u32, _: u32) void {}

export fn pb_init(_: u32, _: u32) u64 {
    _ = hostCall("backend.register_language", "{\"id\":\"zig\",\"extensions\":[\"zig\",\"zon\"],\"filenames\":[]}");
    _ = hostCall("backend.register_lsp_tool", "{\"id\":\"zls\",\"command\":\"zls\",\"args\":[],\"root_markers\":[\"build.zig\",\".git\"]}");
    _ = hostCall("ui.register_command", "{\"name\":\"zig-hello\",\"detail\":\"show a greeting\"}");
    return 0;
}

export fn pb_handle(_: u32, _: u32) u64 {
    _ = hostCall("ui.set_status", "{\"text\":\"Hello from Zig Wasm plugin!\"}");
    return 0;
}
```

Build and install:

```sh
zig build-exe plugin.zig -target wasm32-freestanding -fno-entry -rdynamic -O ReleaseSmall
```

Then bind the tool in `init.lua` with `lsp = { servers = { zig = "zls" } }`.
