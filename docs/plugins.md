# Pilobolus Wasm Plugins

Pilobolus supports WebAssembly (Wasm) plugins executed inside the headless workspace server via
WAMR (WebAssembly Micro Runtime). Because the server owns all views, documents, and language
servers, plugins can extend both the **UI** (commands, pickers, popups, status messages,
indicators, virtual buffers) and the **backend** (new languages, external LSP servers, inline
diagnostics, buffer edits, and permission-gated external commands).

## Installing and Configuring Plugins

Plugins are stored under `$XDG_DATA_HOME/pilobolus/plugins/<id>/` (default:
`~/.local/share/pilobolus/plugins/<id>/`), each containing `plugin.toml` and its `.wasm` binary.

```sh
pb plugin install ./my-plugin-dir      # install from a local directory with plugin.toml
pb plugin install ./my-plugin.wasm     # install a single .wasm file (deny-all permissions)
pb plugin install https://.../foo.wasm # download and install a .wasm binary (deny-all permissions)
pb plugin install https://.../plugin.wasm # also reads the plugin.toml published next to it
pb plugin list                         # list installed plugins and their permissions
pb plugin remove <id>                  # remove an installed plugin
```

In a local checkout, `scripts/dev plugin install official-plugins/zig` runs the same CLI in your normal user environment, and `scripts/dev plugin list` shows what is installed. Restart the dev server with `scripts/dev run` to load a newly installed plugin.

Official plugins live under [`official-plugins/`](../official-plugins/README.md), each with build and install instructions; the catalog table there lists the available language servers and the languages they bind to. LSP tool plugins are per tool (for example `clangd` or `basedpyright`), not per language; select the tool for each language in `init.lua`. The `zig` reference plugin registers the `zig` language and its `zls` server directly. The built-in defaults for Rust, Lua and Python can be overridden there.

### `init.lua` Configuration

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

### Choosing an LSP server per language

`lsp.servers.<language>` picks the language server. Give it a string to use a tool registered by a plugin, or a table to configure a command inline.

```lua
return {
  lsp = {
    servers = {
      c = "clangd",
      cpp = "clangd",
      -- Python can pick basedpyright, ruff, ty, etc. from the official plugins.
      python = "basedpyright",
    },
    -- Optional per-tool overrides applied wherever the tool is selected.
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

For example, the `clangd` plugin registers the `clangd` tool; `lsp.servers.cpp = "clangd"` binds it to C++. A table value configures that language directly, such as `cpp = { command = "clangd", args = { "--background-index" } }`. `lsp.tools.<tool>` can override `command`, `args`, `root_markers`, `init_options` and `settings`; `args = {}` explicitly clears the tool's default arguments. Rust, Lua and Python have built-in defaults (`rust-analyzer`, `lua-language-server`, `pyright-langserver`) that are replaced when `lsp.servers.<language>` is set.

## Manifest (`plugin.toml`)

Permissions are **deny-by-default**. Note that the manifest parser is a line-oriented TOML subset,
so array values (such as `exec = [...]`) must be written on a single line:

```toml
id = "zig"
name = "Zig Language Support"
version = "0.1.0"
abi_version = 1
entry = "plugin.wasm"

[permissions]
lsp = true              # allows backend.register_lsp, backend.register_lsp_tool and backend.lsp_request
exec = ["zls", "zig"]   # command whitelist for backend.exec (empty = denied)
fs_read = false
client_env = []         # variables of the client's environment editor.get_client_env may read
```

## Core Wasm ABI v1

Plugins compile to `wasm32-freestanding` (or any Wasm32 target exporting these symbols) in Zig,
Rust, Go/TinyGo, AssemblyScript, etc.

### Required & Optional Exports

| Symbol | Signature | Description |
| --- | --- | --- |
| `pb_abi_version` | `() -> u32` | Must return `1`. |
| `pb_alloc` | `(len: u32) -> u32` | Allocates `len` bytes in linear memory for host writes. |
| `pb_dealloc` | `(ptr: u32, len: u32) -> void` | Frees a buffer allocated by `pb_alloc`. |
| `pb_init` | `(ptr: u32, len: u32) -> u64` | Called once on load with `settings` JSON; returns packed `(ptr << 32) \| len`. |
| `pb_handle` | `(ptr: u32, len: u32) -> u64` | Optional. Called asynchronously off the server lock for commands and picker selections. |

### `pb_handle` Event Payloads

`pb_handle` receives a UTF-8 JSON object discriminated by `"kind"`:

- **Command invocation** (registered via `ui.register_command`):
  ```json
  {"kind":"command","name":"hello","args":"world","view_id":1,"document_id":1}
  ```
- **Picker selection** (opened via `ui.open_picker`):
  ```json
  {"kind":"picker_select","callback_id":42,"item_id":"a","view_id":1}
  ```
- **A claimed overlay opened** (`ui.claim_surface`; `surface` is `picker`, `popup` or `image`):
  ```json
  {"kind":"surface_open","surface":"picker","title":"files","view_id":1}
  ```
  A popup whose anchor is on the view's screen also carries `placement`, where the editor
  would draw it, in cells of the view's terminal:
  ```json
  {"kind":"surface_open","surface":"popup","title":"hover","view_id":1,
   "placement":{"anchor":{"row":4,"col":12},"view_size":{"width":120,"height":40},"content":{"width":42,"height":3}}}
  ```
  - `anchor.row` / `anchor.col`: the anchor's cell, from the terminal's top-left (header
    rows and the gutter included).
  - `view_size`: the view's terminal, `width` × `height`.
  - `content`: the cells `pb --float-of` needs to show the popup's text: one column of
    margin on each side, lines wider than `min(80, view_size.width - 2)` columns
    word-wrapped, and at most 12 rows. It is never wider than `view_size.width`;
    under 3 columns there is no room for text and the float is left empty.

  `placement` is omitted for a picker, and for a popup whose anchor is off screen.

  Answer `{"handled": true}` after starting `pb --float-of <view_id>` in a window; see
  [Windows](#windows). For an image (`"surface":"image"`, with `"width"`, the share of the
  terminal it asked for, in percent), start `pb --image-of <view_id>`. Any other answer, an
  error, or no window attached within 3 seconds of the event leaves the drawing to the editor;
  a window that attaches later still takes over.
- **A watched document changed or closed** (`backend.watch_documents`); see
  [Document events](#document-events):
  ```json
  {"kind":"document_changed","document_id":1,"path":"/…/a.typ"}
  {"kind":"document_closed","document_id":1,"path":"/…/a.typ"}
  ```
- **The window of an image this plugin showed was closed** (`ui.show_image`); the image is
  gone, as after `ui.close_image`:
  ```json
  {"kind":"image_closed","view_id":1}
  ```

### Host Imports

```zig
// Module: "pb", Symbol: "pb_host_call"
// Writes response JSON into out_ptr[0..out_cap].
// Returns:
//   >= 0  : bytes written
//   -1    : error (invalid pointers/args or payload exceeds 4 MiB)
//   <= -2 : call succeeded, but response exceeded out_cap; `-ret` is the
//           required buffer size in bytes. The host holds the response until
//           the next pb_host_call or end of the current pb_init/pb_handle call,
//           so the guest can allocate `-ret` bytes and fetch it with pb_host_take
//           without re-running side-effecting operations.
extern "pb" fn pb_host_call(
    op_ptr: u32, op_len: u32,
    req_ptr: u32, req_len: u32,
    out_ptr: u32, out_cap: u32,
) i32;

// Module: "pb", Symbol: "pb_host_take"
// Copies the stashed oversized response from the last pb_host_call into
// out_ptr[0..out_cap] and clears it. Returns bytes written (>= 0), -1 if none
// is pending or pointers are invalid, or <= -2 (-needed) if still too small.
extern "pb" fn pb_host_take(out_ptr: u32, out_cap: u32) i32;
```

## Host API Reference

### Backend API

- `backend.register_language` *(init only)*: `{"id": "zig", "extensions": ["zig", "zon"], "filenames": []}`
- `backend.register_lsp` *(init only, requires `permissions.lsp = true` and `command` allowed in `permissions.exec`)*:
  `{"language": "zig", "command": "zls", "args": [], "root_markers": ["build.zig", ".git"], "init_options": null, "settings": null}`
  Registers a language-bound server directly (used by language plugins such as `zig`).
- `backend.register_lsp_tool` *(init only, requires `permissions.lsp = true` and `command` allowed in `permissions.exec`)*:
  `{"id": "clangd", "command": "clangd", "args": [], "root_markers": ["compile_commands.json", "CMakeLists.txt"], "init_options": null, "settings": null}`
  Registers a language-agnostic tool. `id` is optional and defaults to the plugin manifest id. Select it per language with `lsp.servers.<language> = "<id>"` and override its defaults under `lsp.tools.<id>`.
  Once registered and selected, opening matching files automatically starts the LSP server, displays inline
  diagnostics and gutter marks, enables hover/goto, and enables `:format` (`textDocument/formatting`).
- `backend.lsp_request` *(requires `permissions.lsp = true`)*:
  `{"path": "...", "method": "textDocument/...", "params": {...}}`
- `backend.set_diagnostics`:
  `{"source": "my-linter", "path": "...", "items": [{"line": 0, "col": 0, "end_line": 0, "end_col": 5, "severity": "error", "message": "..."}]}`
- `backend.exec` *(requires exact command match or `"*"` in `permissions.exec`; 5 s timeout; `cwd` outside the workspace requires `permissions.fs_read = true`)*:
  `{"command": "zig", "args": ["fmt", "--stdin"], "cwd": "...", "stdin": "...", "stdout_encoding": "text"}` → `{"ok": true, "exit_code": 0, "stdout": "...", "stderr": "..."}`
  `stdin` (optional) is written to the command's standard input, which is then closed; without it the command gets none. `stdout_encoding: "base64"` answers the standard output base64-encoded, for output that is not text such as an image. A standard output over 2 MiB or a standard error over 512 KiB fails the call (`{"ok": false, "error": "exec failed: StreamTooLong"}`).
- `backend.watch_documents` *(init only)*: `{"extensions": ["typ"], "debounce_ms": 200}`. The plugin hears when an open document of a file with one of these extensions changes or closes; see [Document events](#document-events).

- `backend.register_format` *(init only)*: `{"extensions": ["ipynb"], "language": "python"}`. Files with these extensions are edited as what the plugin makes of them, shown as `cells` when that is given; see [File formats](#file-formats).
- `backend.spawn` *(requires the command in `permissions.exec`)*: `{"command": "python3", "args": ["-u", "-c", "…"], "cwd": null}` → `{"ok": true, "process_id": 1}`. A long-running child; see [Processes](#processes).
- `backend.process_write`: `{"process_id": 1, "data": "…\n"}`, to its standard input.
- `backend.process_kill`: `{"process_id": 1}` (`SIGTERM` to its process group).

### File formats

A format turns a file into the buffer's text and back. Its two events run in a second instance of the plugin that has not run `pb_init` and cannot make host calls, so they must depend only on the event. They have 5 seconds.

```json
{"kind":"format_decode","path":"…","text":"<the file>"}
→ {"ok":true,"text":"<the buffer>","blocks":[{"line":0,"until":"# %%","lines":[{"text":"…"}],"data":"…"}]}

{"kind":"format_encode","path":"…","text":"<the buffer>","previous":"<the file as last read or written>","blocks":[{"id":1,"line":0,"data":"…"}]}
→ {"ok":true,"text":"<the new file>","blocks":[{"line":0,"data":"…"}]}
```

The blocks an encode answers are optional: unseen ones (no `lines`, no `badge`) the save puts on those lines of the buffer in place of the unseen block they have, such as a new cell's id. Answer only for the lines whose block should change; the others keep theirs.

A format can have its buffers shown as framed cells:

```json
"cells": {"marker": "# %%", "label": "[ ]", "comment": "# ", "plain": [{"tag": "[markdown]", "label": "Markdown"}]}
```

A line starting with `marker` heads each cell. It stays in the buffer, for plugins and the codec, but views draw the top of a frame in its place, with the cell's label and the title after the marker, and the cursor stays off it. The label is the `badge` of a block on the marker's line, else `label`. Lines are numbered per cell, one blank line before the next marker is left out of the cell, and blocks are drawn under the frame. After an edit every cell keeps a line and that blank line, and a normal-mode command that would change a marker or join it to another line is undone; a visual selection may still take one. `plain` names the cells, by the tag after the marker, that are not in the format's language: they are not highlighted, language servers see them as comments, and `comment` is put before their lines when the buffer is saved to a file without the format (and taken off the other way).

When decoding fails the file opens as its own text and is saved as it is. When encoding fails, the save fails.

### Document events

After `backend.watch_documents`, the plugin gets `document_changed` when a document of a watched file opens or its text changes (typed, undone, applied by a plugin or a language server, merged from disk), unsaved edits included, and `document_closed` when it closes or is saved as another file. Read the text with `editor.get_buffer_text`.

A burst of changes is one event: it is sent once the document has been left alone for `debounce_ms` (200 by default, at most 5000), and changes that land while the plugin handles an event come as one more event after it. A close does not wait for `debounce_ms`.

### Processes

Each line a spawned process writes to standard output arrives as `{"kind":"process_output","process_id":1,"data":"…"}` (lines over 3 MiB are dropped), and `{"kind":"process_exit","process_id":1}` follows the last. Standard error is discarded. When the server stops, the group gets `SIGTERM` and the input is closed; what is left after 2 seconds is killed.

### Keys and modes

A plugin can bind keys in the files it is about, and add modes of its own.

```json
ui.register_mode   {"name": "cell", "label": "CELL", "section": "# %%"}
ui.register_keymap {"mode": "normal", "files": {"extensions": ["py"], "line_prefix": "# %%"}, "bindings": [
  {"keys": "<esc>", "mode": "cell"},
  {"keys": "<S-ret>", "command": "nb-run-next", "mode": "cell"},
  {"keys": "<space>r", "command": "nb-run", "label": "run cell"}]}
ui.register_keymap {"mode": "cell", "bindings": [
  {"keys": "<ret>", "mode": "normal"}, {"keys": "dd", "command": "nb-cut"}, {"keys": "u", "send": "u"}]}
```

- A keymap is for `normal` (the default), `select`, `insert` or a mode the plugin registered before it. `files` limits it to files with one of `extensions`, and with `line_prefix` to while the buffer has a line starting with it; without `files` it is for every buffer.
- A binding enters `mode` (`normal`, `insert` or one of the plugin's), then runs `command` (a command line, as after `:`) or else types the keys of `send` into normal mode. `label` is what the key hints show. In insert mode a binding is one key with a modifier.
- Bindings under `<space>` appear in the space menu of those files, and replace its entry for the same key.
- The user's `keymap` wins over plugins'. One binding of a keymap cannot be the start of another.
- A plugin's mode sits on top of normal mode, in the buffer it was entered in. Keys it does not bind do nothing, except `:`, `/`, `<space>` and keys with Ctrl or Alt, which work as in normal mode. It shows `label` in the statusline and, with `section`, highlights the lines from the last one starting with it to the end of that section. A click into the text leaves it.
- `ui.set_mode`: `{"view_id": 1, "mode": "cell"}` enters a mode from a command.

A refused mode or keymap answers with the reason, which the server also logs.

### UI & Editor API

For operations that accept an optional `view_id`, omitting it (or passing `null`) targets the most
recently attached view—not necessarily the view the user is focused on when multiple views are open.
Plugins handling `pb_handle` events should forward the `view_id` provided in the event payload.

- `ui.register_command`: `{"name": "hello", "detail": "say hello"}` (appears in `:` completion and can be bound in `keymap`)
- `ui.register_mode` *(init only)*, `ui.register_keymap` *(init only)* and `ui.set_mode`: see [Keys and modes](#keys-and-modes).
- `ui.set_status`: `{"view_id": 1, "text": "..."}`
- `ui.post_message`: `{"level": "info", "text": "...", "show": true}`
- `ui.set_indicator`: `{"id": "status", "text": "zig", "level": "normal", "document_id": null}` (`text: null` clears it). With `document_id`, only views of that document show it, and it goes when the document closes; each document has its own indicator of the same `id`.
- `ui.show_popup`: `{"view_id": 1, "anchor": {"line": 0, "column_byte": 0}, "lines": ["..."]}`
- `ui.close_popup`: `{"view_id": 1}`
- `ui.open_picker`: `{"view_id": 1, "title": "...", "callback_id": 1, "items": [{"id": "a", "label": "Alpha", "detail": "..."}]}`
- `ui.show_image`: `{"view_id": 1, "png": "<base64>", "width": 50}`. Shows a PNG beside the view's text, in place of the image shown. When a plugin claimed the `image` surface, it is asked to open a window for the image (`pb --image-of`, see [Windows](#windows)), as for a picker; the image is drawn there, filling the window. Otherwise, or when no window attaches within 3 seconds, the view's client draws it taking `width` percent of the terminal's columns (10 to 90) and the view gets the columns that are left; on a terminal too narrow for both, the view keeps all of it and the image is not shown. Clients draw it with the [kitty graphics protocol](https://sw.kovidgoyal.net/kitty/graphics-protocol/) (kitty, Ghostty, WezTerm, Rex and others), fitted without stretching. A client asks its terminal whether it supports the protocol when it starts (not inside tmux or GNU screen, which take the question for a title and draw no images); one that answers it does not (Terminal.app and others), or runs in those, shows no image, keeps all its columns for the view and says so in the statusline. Until the terminal answers, the image is drawn, and terminals without the protocol show the space empty. `png` must be standard base64 of a PNG file, at most what a host call carries (4 MiB). The image stays until `ui.close_image`, until the view's client leaves, or until its window is closed, which sends the plugin `image_closed`.
- `ui.close_image`: `{"view_id": 1}`. The view gets the whole terminal again, or the image's window closes.
- `ui.claim_surface` *(init only)*: `{"surface": "picker"}`, `{"surface": "popup"}` or `{"surface": "image"}`. The plugin gets a `surface_open` event when one opens in any view, built-in pickers and hover included, and for `image` when a plugin shows an image where none was. The last plugin to claim a surface has it.
- `editor.get_client_env` *(names must be listed in `permissions.client_env`)*: `{"view_id": 1}` → `{"ok": true, "env": {"REX_BLOCK": "..."}}`. The environment of the client showing the view, not of the server. Clients send only variables a loaded plugin lists; unset ones are left out.
- `editor.get_server_info`: `{}` → `{"ok": true, "socket": "/…/pb.sock", "executable": "/…/pb", "workspace_root": "/…", "version": "0.2.11"}`, for starting more clients of this server.
- `editor.reconnect` *(requires `command` in `permissions.exec`)*: `{"view_id": 1, "command": "docker", "args": ["exec", "-i", "<container>", "pb", "proxy"], "path": "/workspaces/x/a.zig"}`. Moves the view's client to another server: it detaches from this one, runs the command on its own machine, and talks the protocol over the command's stdin and stdout, attaching to `path` there (left out, to the server's first open document, or a scratch buffer when it has none). Refused while the view's buffer has unsaved changes. The `permissions.exec` check binds only an honest server: any server a client attaches to can send it `ServerMessage.reconnect` with any command, so the client clears the screen, shows the whole command, and runs it only once the user types `yes` and Enter (a command too long to fit in the terminal is refused instead, as it could not all be seen); keys typed before the question appears do not count. The command reaches a server of the same version, usually through `pb proxy`, which relays its stdio to the workspace server of its working directory and starts one when none runs. The client keeps the end of its standard error and prints it when it exits with an error, such as when the command ends before reaching a server. [`official-plugins/devcontainer`](../official-plugins/devcontainer/) moves the editor into a dev container this way.
- `editor.get_active_view`: `{"view_id": null}` → `{"ok": true, "view_id": 1, "document_id": 1, "path": "...", "language": "...", "line": 0, "column_byte": 0, "dirty": false}`
- `editor.get_buffer_text`: `{"document_id": 1, "start_line": null, "end_line": null}`
- `editor.apply_edits`: `{"document_id": 1, "edits": [{"start": {"line": 0, "col": 0}, "end": {"line": 0, "col": 3}, "new_text": "foo"}]}` (edits must be in-bounds, land on UTF-8 character boundaries, and be pairwise disjoint; returns an error if the document does not exist or is read-only)
- `editor.open_file`: `{"view_id": 1, "path": "...", "line": 0, "col": 0}` (paths outside the workspace root require `permissions.fs_read = true`; files larger than 4 MiB are rejected)
- `editor.set_block`: `{"document_id": 1, "id": null, "line": 4, "until": "# %%", "badge": "[1]", "lines": [{"text": "…", "style": "normal"}], "data": "…"}` → `{"ok": true, "id": 1}`. Rows drawn under a line that are not part of the text; the cursor passes over them. The block follows its line through edits and hides while the line is deleted. With `until`, `line` heads a section and the rows come after its last non-blank line, before the next line starting with `until`. `style` is `normal`, `muted` or `error`; control characters are removed and at most 200 rows are kept. A row with `"image": {"png": "<base64>", "cols": 60, "rows": 20}` gives its place to a PNG drawn in that many rows and columns from the text's left edge (at most 100 rows and 500 columns), fitted without stretching and scrolling with the text, in views whose terminal draws images (the [kitty graphics protocol](https://sw.kovidgoyal.net/kitty/graphics-protocol/)); other views show the row's text. `png` must be standard base64 of a PNG file, or the row shows its text everywhere. A `format_decode` answer's blocks take the same rows. `badge` labels the cell in a buffer [shown as cells](#file-formats). `data` is never shown: the buffer's format gets it on save. Passing `id` replaces that block where it is (`line` is ignored).
- `editor.remove_blocks`: `{"document_id": 1, "id": null}` (every block of this plugin when `id` is null).
- `editor.get_blocks`: `{"document_id": 1, "from": 0, "to": 10, "data": true}` → `{"ok": true, "blocks": [{"id": 1, "line": 4, "badge": "[1]", "data": "…"}]}`, this plugin's only. `from` and `to` (optional) keep the blocks on those rows, `to` excluded; `"data": false` leaves every `data` empty. A reply over 4 MiB fails, so ask for less when the data may be large.
- `editor.set_cursor`: `{"view_id": 1, "line": 4, "col": 0}`.
- `editor.open_virtual_buffer`: `{"view_id": 1, "title": "*plugin*", "text": "...", "read_only": true}`

## Windows

The editor has no windows of its own: a client shows one view, and a plugin opens more by
starting more clients in a terminal multiplexer. Use `executable` and `socket` from
`editor.get_server_info`:

- `pb --socket <socket> --beside <view_id> [file]` is a split. It starts on the view's buffer,
  cursor and scroll position, or on `file`.
- `pb --socket <socket> --float-of <view_id>` shows the view's open picker or popup, filling
  the terminal, and takes its input. It exits when the picker or popup closes, and closing its
  window cancels them.
- `pb --socket <socket> --image-of <view_id>` shows the view's image (`ui.show_image`), filling
  the terminal and drawn again at its size when it is resized. It takes no keys but `q` and
  `Esc`, which close it. It exits when the image goes away, and closing its window closes the
  image.

[`official-plugins/rex`](../official-plugins/rex/) does all three with Rex panes.

## Minimal Zig Plugin Example (LSP + Command)

```zig
const std = @import("std");

extern "pb" fn pb_host_call(op_ptr: u32, op_len: u32, req_ptr: u32, req_len: u32, out_ptr: u32, out_cap: u32) i32;

var heap_buf: [64 * 1024]u8 = undefined;
var fba = std.heap.FixedBufferAllocator.init(&heap_buf);
var resp_buf: [4096]u8 = undefined;

fn hostCall(op: []const u8, req: []const u8) []const u8 {
    const n = pb_host_call(@intFromPtr(op.ptr), @intCast(op.len), @intFromPtr(req.ptr), @intCast(req.len), @intFromPtr(&resp_buf), resp_buf.len);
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

Build with:

```sh
zig build-exe plugin.zig -target wasm32-freestanding -fno-entry -rdynamic -O ReleaseSmall
```

Select the example tool for Zig with `lsp = { servers = { zig = "zls" } }` in `init.lua`.
