# `pb query`

`pb query` lets scripts, tools, and agents query code in the current workspace from outside the editor.

- When a workspace server is running, `pb query` queries it over its Unix socket—including unsaved buffers and live LSP results.
- When no server is running, it **never starts one**. Instead, it opens the last SQLite index in `$XDG_CACHE_HOME/pilobolus/` read-only.

```sh
pb query [--json] [--socket <path>] <command> [args]
```

The workspace root is the nearest ancestor containing `.git` or `.jj`.

## Commands

| Command | Description |
| --- | --- |
| `symbol <name> [--exact\|--prefix\|--fuzzy] [--kind <k>]… [--limit <n>]` | Find definitions matching `<name>` (fuzzy by default, limit 50). |
| `def <name \| path:line[:col]> [--kind <k>]…` | Jump to definitions of a name or the symbol at a position. |
| `refs <name \| path:line[:col]> [--limit <n>]` | Find references. |
| `typedef <path:line[:col]>` | Find type definition (requires a running language server). |
| `impl <name \| path:line[:col]>` | Find implementations. |
| `outline <path>` | List symbols in a single file, in source order. |
| `grep <pattern> [-e\|--regex] [-i] [--limit <n>]` | Search lines (literal by default; accelerated by the trigram index). |
| `deps <path> [--importers]` | Show what a file imports, or with `--importers`, what imports it. |
| `status` | Show index progress, file count, DB size, language servers, and capture state. |
| `messages [--after <seq>] [--level <l>] [--limit <n>]` | Read server message history, oldest first (requires a running server). |

### Targets and symbol kinds

- A `path:line[:col]` argument is treated as a file position only if `path` exists on disk; otherwise it is treated as a symbol name (so `def Vec::new` works).
- Positions are **1-based**, with columns counted in **UTF-8 bytes**.
- Valid `--kind` values: `function`, `method`, `class` (includes structs, enums, types), `interface` (includes traits), `module`, `macro`, `constant`, `variant`, `other`.

## Exit codes

| Code | Meaning |
| --- | --- |
| `0` | At least one result found (always `0` for `status`). |
| `1` | No results (nothing printed). |
| `2` | Error (invalid arguments, or neither server nor index is available). Error written to stderr. |

## Text output (default)

Each match prints one line:

```text
path:line:col: text
```

- `path` is relative to the current directory when under it, or absolute otherwise.
- `line` and `col` are 1-based (`col` in UTF-8 bytes).
- `deps` prints `path:line:1: module -> target, …` (`->` omitted for external modules).
- `messages` prints `seq level source: text`.
- `status` prints human-readable `key: value` lines (prefer `--json` in scripts).

## JSON Lines output (`--json`)

With `--json`, each result is one JSON object per line. Optional fields are omitted when absent (never `null`, except in `status`).

### Code results (`symbol`, `def`, `refs`, `typedef`, `impl`, `outline`, `grep`)

```json
{"path":"py/shapes.py","line":1,"col":7,"end_line":1,"end_col":13,"text":"class Square:","name":"Square","kind":"class","source":"tags","stale":false,"generation":12}
```

| Field | Type | Description |
| --- | --- | --- |
| `path` | string | File path. |
| `line`, `col` | integer | 1-based start position (UTF-8 byte column). |
| `end_line`, `end_col` | integer | 1-based exclusive end position. |
| `text` | string | Full line text at `line`. |
| `name` | string? | Symbol name (for symbol/definition queries). |
| `kind` | string? | Symbol kind. |
| `source` | string | `lsp` (live LSP), `edge` (cached LSP edge), `tags` (Tree-sitter), or `trigram` (text search). |
| `stale` | boolean | For `edge` results: whether an involved file changed since the edge was recorded. |
| `generation` | integer | Index generation at read time (`0` if no index was used). |

When multiple sources report the same location, Pilobolus keeps the highest-trust source: `lsp` > `edge` (fresh) > `edge` (stale) > `tags` > `trigram`.

### `deps`

```json
{"path":"src/lib.rs","line":1,"module":"geo","targets":["src/geo.rs"],"generation":12}
```

`targets` lists workspace files the import resolves to (`[]` for external modules).

### `status`

```json
{"root":"/w","index":{"state":"idle","done":4,"total":4,"files":4,"definitions":6,"edges":0,"generation":3,"disk_bytes":135168,"last_error":null},"lsp":[],"capture":null}
```

- `index.state`: `starting`, `scanning`, `indexing`, `idle`, or `failed` (`index` is `null` if indexing is disabled).
- `lsp[]`: entries with `language`, `command`, `state` (`starting`, `running`, `restarting`, `failed`, `stopped`), `restarts`, `pending_requests`, and `last_error`.

### `messages`

```json
{"seq":7,"level":"warning","source":"lsp:rust","text":"rust-analyzer failed to load workspace","timestamp_ms":1765180800000}
```

`level` is `error`, `warning`, `info`, or `log`. Pass the last seen `seq` to `--after` to tail new messages.

## Stability

Existing JSON field names, types, and meanings are kept stable. New fields may be appended to the end of objects.
