# `pb query`

`pb query` lets tools outside the editor (scripts, agents, other editors) ask about the code in
the current workspace. It asks the workspace's running server over its socket, so answers
include unsaved buffers and live language-server results. It **never starts a server**. With
none running, it opens the index the last server left in `$XDG_CACHE_HOME/pilobolus/`,
read-only, and answers from that.

```
pb query [--json] [--socket <path>] <command> [args]
```

The workspace is the nearest ancestor of the working directory that holds `.git` or `.jj`,
the same rule the editor uses. The socket defaults to that workspace's socket.

## Commands

| Command | Answers with |
| --- | --- |
| `symbol <name> [--exact\|--prefix\|--fuzzy] [--kind <k>]… [--limit <n>]` | Definitions whose name matches. Fuzzy by default, limit 50. |
| `def <name \| path:line[:col]> [--kind <k>]…` | Definitions of a name, or of the symbol at a position. |
| `refs <name \| path:line[:col]> [--limit <n>]` | References. |
| `typedef <path:line[:col]>` | Type definition (needs a language server). |
| `impl <name \| path:line[:col]>` | Implementations. |
| `outline <path>` | The symbols of one file, in order. |
| `grep <pattern> [-e\|--regex] [-i] [--limit <n>]` | Matching lines. Literal by default. Narrowed by the trigram index, then verified. |
| `deps <path> [--importers]` | What the file imports, or with `--importers`, what imports it. |
| `status` | Index progress, file count, DB size, language servers, capture. |
| `messages [--after <seq>] [--level <l>] [--limit <n>]` | The server's message history, oldest first. Server only. |

A target in the form `path:line[:col]` is a position only when `path` names an existing file.
Otherwise the whole argument is a symbol name, so `def Vec::new` works. Kinds are `function`,
`method`, `class` (also structs, enums and types), `interface` (also traits), `module`, `macro`,
`constant`, `variant` and `other`.

Each position argument is 1-based, with columns counted in UTF-8 bytes.

## Exit status

| Code | Meaning |
| --- | --- |
| 0 | At least one result (for `status`, always 0). |
| 1 | No results. Nothing is printed. |
| 2 | Error: bad arguments, or no server and no index. The message goes to stderr. |

## Text output (default)

One result per line:

```
path:line:col: text
```

- `line` and `col` are 1-based. `col` counts UTF-8 bytes, which is what compilers, `grep -b`
  and most editors' `file:line:col` jumps use.
- `path` is relative to the working directory when the file is under it, and absolute
  otherwise.
- `text` is the whole line the result is on, without its line ending.
- `deps` prints `path:line:1: module -> target, …`. The `->` part is left out when the module
  resolves to nothing in the workspace.
- `messages` prints `seq level source: text`.
- `status` prints a few `key: value` lines meant for people. Use `--json` in scripts.

## JSON Lines output (`--json`)

One JSON object per line. Fields always appear in the order listed. Optional fields are left
out when empty, never written as `null`. Positions follow the text format's rules: 1-based,
UTF-8 byte columns, paths relative to the working directory when under it.

### Results (`symbol`, `def`, `refs`, `typedef`, `impl`, `outline`, `grep`)

```json
{"path":"py/shapes.py","line":1,"col":7,"end_line":1,"end_col":13,"text":"class Square:","name":"Square","kind":"class","source":"tags","stale":false,"generation":12}
```

| Field | Type | Meaning |
| --- | --- | --- |
| `path` | string | File of the result. |
| `line`, `col` | integer | Start, 1-based. |
| `end_line`, `end_col` | integer | End (exclusive), 1-based. |
| `text` | string | The line at `line`. |
| `name` | string, optional | Symbol name (symbol and definition results). |
| `kind` | string, optional | Symbol kind, from the list above. |
| `source` | string | `lsp` (a language server, asked just now), `edge` (a language server's earlier answer, stored in the index), `tags` (Tree-sitter tags), `trigram` (text search). |
| `stale` | bool | For `edge` results: a file involved changed since the language server gave the answer. |
| `generation` | integer | Index generation the result was read at. It increases with every index commit. 0 means no index was involved. |

When results from several sources agree on a location, only the most trusted one is kept, in
the order `lsp` > `edge` (fresh) > `edge` (stale) > `tags` > `trigram`.

### `deps`

```json
{"path":"src/lib.rs","line":1,"module":"geo","targets":["src/geo.rs"],"generation":12}
```

`module` is the import as written. `targets` lists the workspace files it resolves to, and is
empty for an external module.

### `status`

A single object (a `StatusReport` from `editor_protocol`):

```json
{"root":"/w","index":{"state":"idle","done":4,"total":4,"files":4,"definitions":6,"edges":0,"generation":3,"disk_bytes":135168,"last_error":null},"lsp":[],"capture":null}
```

`index` is `null` when indexing is off. `state` is one of `starting`, `scanning`, `indexing`,
`idle` and `failed`. Each `lsp` entry has `language`, `command`, `state` (`starting`, `running`,
`restarting`, `failed`, `stopped`), `restarts`, `pending_requests` and `last_error`. Fields
that can be missing appear as `null` here, because the status object is passed through from
the protocol unchanged.

### `messages`

```json
{"seq":7,"level":"warning","source":"lsp:rust","text":"rust-analyzer failed to load workspace","timestamp_ms":1765180800000}
```

`level` is `error`, `warning`, `info` or `log`. `source` is `editor`, `lsp:<language>`, or
`client:<name>` for messages a plugin or tool posted. `timestamp_ms` is Unix time in
milliseconds. Pass the last `seq` you saw to `--after` to follow new messages.

## Stability

These formats are pinned by `crates/pilobolus/tests/phase4_query.rs`. New fields may be added
at the end of an object. Existing fields keep their names, types and meaning.
