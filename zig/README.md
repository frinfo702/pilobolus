# Zig port

Pilobolus is moving from Rust to Zig, one layer at a time. Until the cutover the Rust
workspace is the editor people run, and it is also the reference every Zig module is checked
against. `cargo test --workspace` stays green the whole way.

## Commands

All of these run in the dev shell (`direnv`, or `nix develop`), which provides both Rust and
Zig 0.17.

| Command | What it does |
| --- | --- |
| `zig build test` | Runs the Zig tests, including the checks against Rust-generated fixtures. |
| `zig build test -Dtest-filter=<text>` | Runs only the tests whose names contain `<text>`; the full-size build runs only when the filter names its tests (`… at full size`). |
| `zig build` | Builds `zig-out/bin/pb-zig`, the Zig client. |
| `zig build run -- [file]` | Runs `pb-zig`: it attaches to the workspace's server, or starts the Rust `pb --server` (`--server-exe`, `$PB_SERVER_EXE`, else `pb` on `PATH`). |
| `zig build run -- --server [--socket <path>]` | Runs the Zig server; it reads `init.lua` like `pb` does (plugins are not applied yet). |
| `zig build run -- server stop [--socket <path>]` | Shuts the workspace's server down over its socket (or says whether one is listening there with `server status`). |
| `zig build run -- run -- <cmd>` | Runs one command under a pseudo-terminal and records it in the editor's `:output` buffer. |
| `zig build run -- shell` | Runs your shell under a pseudo-terminal, recording each command it runs. |
| `python3 zig/tools/pty_smoke.py zig-out/bin/pb-zig target/debug/pb` | Edits, saves, resizes and quits in a real terminal against the Rust server; pass `zig-out/bin/pb-zig` as the second argument to run it against the Zig server. |
| `zig fmt build.zig build.zig.zon zig` | Formats the Zig code. CI runs it with `--check`. |
| `UPDATE_FIXTURES=1 cargo test -p editor_protocol` | Regenerates `testdata/protocol/`. |
| `UPDATE_FIXTURES=1 cargo test -p pilobolus --test phase1_e2e client_transcript_fixtures` | Regenerates `testdata/tui/transcripts.jsonl`. |
| `UPDATE_FIXTURES=1 cargo test -p editor_capture --test zig_fixtures` | Regenerates `testdata/capture/recorder.jsonl`. |
| `UPDATE_FIXTURES=1 cargo test -p editor_core --test crdt_fixtures` | Regenerates `testdata/crdt/*.jsonl` (`clock`, `rope`, `text`). |
| `zig build bench -Doptimize=ReleaseFast > zig-bench.json` | Times the ported benches and writes JSON for `python3 zig/bench/compare.py zig/bench/baseline.json zig-bench.json`. |
| `python3 zig/tools/gen_grapheme_tables.py <ucd-dir> > zig/unicode/grapheme_tables.zig` | Regenerates the grapheme tables; the script says which UCD files and version. |
| `python3 zig/tools/gen_char_tables.py <ucd-dir> > zig/unicode/char_tables.zig` | Regenerates the character property and case tables; the script says which UCD files and version. |
| `python3 zig/tools/gen_regex_tables.py <regex-syntax-dir> > zig/regex/tables.zig` | Regenerates the regexes' Unicode tables (`\d`, `\s`, `\w`, simple case folding) from the `regex-syntax` crate Cargo.lock pins. |
| `UPDATE_FIXTURES=1 cargo test -p editor_core --test zig_fixtures` | Regenerates the `editor_core` fixtures (`testdata/unicode/chars.jsonl`, `testdata/core/*.jsonl`). |
| `UPDATE_FIXTURES=1 cargo test -p editor_server --test zig_fixtures` | Regenerates `testdata/server/server.jsonl`. |

## Layout

`build.zig` builds one module, `pilobolus`, rooted at `zig/root.zig`, and the `pb-zig`
executable from `zig/main.zig` on top of it. Each Rust crate gets a
directory under `zig/` when its port starts (`zig/protocol/`, `zig/tui/`, `zig/sum_tree/`,
…). The module root is `zig/` rather than `zig/src/` so that `@embedFile` can reach
`zig/testdata/`.

Each directory has a `root.zig` that imports its files and ends with
`test { std.testing.refAllDecls(@This()); }`. `refAllDecls` does not recurse, so without that
block in every `root.zig` the tests of the files below it are silently skipped.

Tests build the module twice. The first build shrinks sizes as upstream's tests do (16-byte
rope chunks, 2-wide tree nodes) so that short texts exercise the multi-chunk paths; the
second, the `build_options.small_sizes = false` build, keeps the shipping sizes and runs only
the tests named `… at full size`: those replay Rust fixtures whose answers depend on the
sizes (where a rope chunk ends decides how `clipPoint` sees a grapheme cluster, and where an
insertion was split decides whether a later edit lands before or after deleted text next to
it), or build texts too large for the small chunks.

C dependencies are compiled from source by `build.zig`, never taken prebuilt. tree-sitter and
its grammars come from the very crates.io tarballs Cargo.lock pins (`build.zig.zon` fetches
them by URL and hash), so both ports parse with the same C code and highlight with the same
queries; bump them together. SQLite is the amalgamation in the `libsqlite3-sys` tarball,
built with the flags rusqlite's `bundled` feature passes. The C API is bound by hand in
`zig/core/syntax/ts.zig`. The
Rust binding filters query matches by text predicates (`#eq?`, `#match?`, `#any-of?`)
itself, with the `regex` crate; `zig/core/syntax/query.zig` does the same with `zig/regex/`.

`zig/regex/` is a regular expression engine with the semantics of Rust's `regex` crate, for
the query predicates and the index's grep. `syntax.zig` parses as `regex-syntax` does (its
syntax, its errors, its case folding and class operations) into an HIR, and `regex.zig` runs
it as a Pike VM over bytes: leftmost-first matches, `find_iter`'s handling of empty matches,
and the word boundaries `regex-automata` decides for text that is not UTF-8. Unicode
properties (`\p`), `(?-u)` and `(?R)` are not ported and fail to compile with
`error.Unsupported` instead of matching differently. The tables (`tables.zig`) come from the
`regex-syntax` crate Cargo.lock pins (Unicode 16.0.0).

`zig/diff/` is the part of the `similar` crate (2.7) the editor uses: Myers' diff and the
hooks `similar` runs after it, which decide among the equally short edit scripts. Line diffs
of outside rewrites and the server's line patches depend on which script comes out, so the
port follows `similar` step by step rather than any Myers. Its quirks come along: the
`Compact` pass slides deletions and insertions without updating the other side's index (a
delete's `new_index`, an insert's `old_index`), so callers place ops by the lengths of the
ops before them.

`zig/server/` is the headless server. Where the Rust server uses the `notify` crate to follow
the directories of open files, `watcher.zig` uses kqueue (macOS) or inotify (Linux)
directly. kqueue does not report writes to a file already in a directory, so the macOS
backend also follows each open file, and opens them again whenever the directory changes (a
file replaced by a rename is a new file). The watcher tests run on the host's backend only;
CI's Linux job covers inotify.

`services.zig` answers queries from the index off the server's lock, with unsaved buffers as an
overlay, and keeps the message history. Rust's index handles keep the index alive while a
query runs; here queries hold a lock that `shutdown` takes before closing it. The socket
server opens the index in the background when it starts, answers each query on a thread of
its own, and passes posted messages to the connections subscribed to them. The watcher
follows the whole workspace for the index (walking the root at start and following new
subdirectories as they appear) and hands every changed path outside `.git` to it, so the
index follows the disk as Rust's does. `lsp_sync.zig` remembers what each language server was
last told of each document; after every message the server hands the opens, changes, saves
and closes to the manager. The built-in servers of `config.rs` (rust-analyzer,
lua-language-server, pyright) run without configuration; a slot starts with the first
document of its language. Navigation asks a server first and keeps its answers as edges,
diagnostics are stored anchored in the documents they describe and drawn as marks, and the
statusline shows index progress and the servers that are starting or failed. Captured
commands (`:output`) stream into one read-only buffer, `[p`/`]p` move between them, `gf`
resolves paths against a command's directory, and the oldest records go past
`capture.max_records`/`capture.max_bytes`.

`zig/lua/` binds Lua 5.4 by hand (`build.zig.zon` fetches the `lua-src` crate the Rust
build's mlua vendors, so both ports evaluate `init.lua` in the same interpreter), and
`server/config.zig` is the config schema: the file runs in the same sandbox as Rust's (no
io/os/package/debug, no `print`, 16 MiB of Lua memory, 1M instructions), `pb.setup` works,
and the sections are validated with serde's shapes and `deny_unknown_fields`. The server
applies dialect, editor, syntax, ui, external, index, capture, plugin_workers and the lsp
servers (built-in choices merged with the user's, `.git` among the root markers), the theme
(as the client's cell styles; `docs/themes/` has two complete presets) and the keymap
(bindings run as if typed after `:`, validated as Rust validates them). `plugins` are parsed
but not run yet, and the server says so. Rust's JSON config cache and generated LuaCATS are
not ported: the file is evaluated on each start. What remains is the plugin runtime.

`pb-zig run -- <cmd>` and `pb-zig shell` (`shell/`) are `pb run` and `pb shell`: both open a
pseudo-terminal, start the child as its own session leader, pass the terminal's bytes through
untouched and forward resizes. `run` records the command itself; `shell` writes the zsh/bash
integration scripts into a private directory next to the socket and lets the shell's OSC 133
marks report each command, as Rust does. The sink does the handshake Rust's `CaptureSink`
does (starting the server when none is listening, and honoring `capture.enabled`), but writes
each frame on the calling thread.

`pb-zig query` (`app/query_cli.zig`) is `pb query`: it asks the workspace's server, Rust or
Zig, over the shared socket, or with none running reads the Zig index read-only. Its output
matches `pb query`'s byte for byte (`docs/pb-query.md`). The Zig index lives in
`$XDG_CACHE_HOME/pilobolus-zig/`, apart from Rust's `pilobolus/`: the trigram formats differ,
and sharing a directory would make each implementation rebuild the other's index.

`zig/index/` is the workspace index, ported bottom up: so far what is extracted from each
file (`lang.zig`, `extract.zig`, and trigram extraction in `trigram.zig`) and finding the
files (`scan.zig`). The Rust walk is the `ignore` crate's, so `ignore.zig` ports its
gitignore rules and `globset`'s globs from their sources, down to matching a glob as the byte
regex `globset` would build. The walk is sequential for now. `store.zig` keeps symbols,
references, imports and LSP edges in SQLite with Rust's schema and statements (bound by hand
in `sqlite.zig`), and `paths.zig` places the database in the private cache directory. `names.zig` is the
in-memory name table for exact, prefix and fuzzy symbol search. `segment.zig` is the trigram
store (segments, in-memory delta, tombstones, merges) with Rust's behavior on a file format
of its own: sorted id sets (`idset.zig`) instead of roaring bitmaps and a sorted trigram
table instead of an `fst` map, so its manifest is version 2 and it never reads Rust's. A
regex search's trigram query (`regexQuery` in `trigram.zig`) is Rust's analysis run on the
port's HIR, which is shaped differently from regex-syntax's in places, so the query can be
more or less selective than Rust's; it is checked to be sound (no file with a match is left
out), which is all grep needs, as it checks every candidate against the regex.

`index.zig` runs the index as Rust's `Index` does: a writer thread that reconciles the stores
at startup, scans, and applies file events, edges and rebuilds in the order they were sent;
extraction threads at the lowest priority, fed in chunks through a bounded queue; and a
merge thread for the segments. `query.zig` answers symbol, definition, reference, grep, deps
and edge queries from any thread, with unsaved buffers overlaid. Porting it turned up four
Rust bugs, fixed there first: a limited grep or reference query returned whichever files came
first by id and CPU count rather than by path; a grep line cut inside a character kept a
U+FFFD; `sync()` could return before edges sent ahead of it were written; and files indexed
under other size limits were never reindexed for their new tier. As the segment
format differs, a Zig index and a Rust index must not share a cache directory (each would
throw the other's trigram store away and rebuild). `index_test.zig`, `incremental_test.zig`
and `sigkill_test.zig` port the Rust integration tests; the last spawns a small
`pb-index-child` executable as the child it kills.

`zig/lsp/` is the language server client, ported from `crates/editor_lsp`. `wire.zig` frames
JSON-RPC messages, maps paths to `file://` URIs and back (decoding escapes as Rust's
`from_str_radix` does), and converts positions between byte columns and the server's UTF-8 or
UTF-16 columns. `protocol.zig` builds and reads the payloads: `didChange` content changes
(edits last first, or the whole text when the snapshots diverged or there are over 256 edits),
the capabilities exchanged at `initialize`, hover text and symbol kinds.
`fake_lsp.zig` is the language server the tests drive, as `pb_fake_lsp` is for Rust's. It is
its own executable (`zig/fake_lsp_main.zig`), and the tests build a copy of the port's module
whose `build_options` carry its path, so `pb-zig` neither builds nor depends on it.
`proc.zig` runs a server process: replies callers wait for with a timeout, the supervisor's
command queue, and the threads reading the server's output and errors. Unlike Rust, which
detaches those threads, it joins them, so each server leads its own process group and is
killed with it: a child holding the server's stdout would otherwise keep the reader waiting.
`supervisor.zig` is one configured server: a `Slot` whose thread starts it on first use, keeps
the open documents in sync, sends requests (callers wait with a timeout), answers the server's
own requests, turns diagnostics into byte points of the version they describe, and restarts
it with backoff until it gives up. Unlike Rust, a slot does not start again once shut down.
`manager.zig` routes documents and requests to the server of each file's language and reads
answers (locations and links, document and workspace symbols, hover) into byte points, using
the open document's text or else the file's. Answers are copied into the caller's arena.

`zig/unicode/` splits text into grapheme clusters like the `unicode-segmentation` crate,
from tables generated for the same Unicode version (17.0.0). Bump both together. Its
character properties and case mappings (`chars.zig`) answer as Rust's `char` methods do, so
they follow `char::UNICODE_VERSION` of the pinned toolchain instead (18.0.0 for Rust 1.100);
`testdata/unicode/chars.jsonl` checks every code point against Rust.

## Checking the port against Rust

The Zig code is not compared with Rust through FFI. Generic, shared-ownership types such as
`SumTree<T>` and `Rope` do not cross a C ABI cheaply. Two existing boundaries are used instead:

- **Data**: Rust tests write fixtures to `zig/testdata/`, and Zig tests replay them. Fixtures
  are generated, never edited by hand. Each generator fails when the checked-in files drift
  from what the Rust code produces, so a protocol change in Rust shows up in `cargo test`
  before it breaks the Zig side.
  - `testdata/protocol/{client,server}_messages.jsonl`: every `ClientMessage` and
    `ServerMessage` variant, one per line, exactly as `serde_json` writes it. The Zig codec
    must decode each line and encode it back to the same bytes.
  - `testdata/protocol/key_notation.jsonl`: key notation strings with the keys both Rust
    parsers read from them, and how each key formats back.
  - `testdata/protocol/width.jsonl`: the width of every Unicode scalar, and how sample
    lines split into clusters and render.
  - `testdata/protocol/layout.jsonl`: soft-wrapped rows, cells and cursor positions of
    sample lines at several widths and tab sizes.
  - `testdata/tui/transcripts.jsonl`: the client's side of an E2E session, one case per
    line: what it was given (keys, terminal bytes, pastes, resizes, server messages), what
    it sent, the bytes of each frame it drew, and the screen after each step. The cases are
    the `.snap` scenarios plus `client_scenarios` in `crates/pilobolus/tests/phase1_e2e.rs`,
    which reach the picker, popups, prompts, diagnostics, syntax colors, theme and layout
    settings, resyncs and errors. The Zig client replays them without a server
    (`zig/tui/transcript_test.zig`) and must send and draw the same bytes.
  - `testdata/capture/recorder.jsonl`: the command records a capture `Recorder` emits after
    each step of scripted sessions (the Rust unit tests' streams, plus edge cases such as
    broken UTF-8, C1 controls and odd exit codes) and of pseudo-random streams fed in
    random-sized chunks. The Zig recorder must emit the same events, split the same way.
  - `testdata/crdt/{clock,rope,text}.jsonl`: what the vendored Zed crates return for seeded
    pseudo-random inputs (`crates/editor_core/tests/crdt_fixtures.rs`). `text.jsonl` records
    replicas of a buffer that edit, undo, redo and receive each other's operations out of
    order and more than once: each step's operation and text, the anchors and versions taken
    along the way, and what they resolve to once the replicas converge. The Zig `text` must
    produce the same operations, byte for byte.
  - `testdata/core/grapheme.jsonl`: for random texts mixing ASCII, CRLF, CJK, emoji
    sequences, combining marks and brackets, what each `editor_core` grapheme function
    returns: cluster boundaries at every byte, columns, word moves and Vim word motions,
    `f`/`t` finds, bracket matching, text objects, paragraphs, search, and selections
    normalized, made grapheme-aligned and carried through edits by anchors.
  - `testdata/core/dialects.jsonl`: random key sequences through the Helix and Vim
    dialects, with operators, text objects, prefixes, counts, registers, insert sessions and
    `.` spliced in: after each key, the commands emitted (as their Rust `Debug` text), the
    mode and whether input is pending.
  - `testdata/core/regex.jsonl`: what the `regex` crate answers for the query regexes and
    the syntax around them, and which scalars its `\d` matches.
  - `testdata/core/diff.jsonl`: the ops `similar` gives for line diffs (`TextDiff::from_lines`,
    on both sides of its 100-line switch) and slice diffs (`capture_diff_slices`).
  - `testdata/core/syntax.jsonl`: each grammar on samples and damaged copies of them:
    highlights of every line and of viewports, syntax text objects, expanding and shrinking
    selections, and highlights through incremental edits (the tree shifted, then reparsed,
    and an edit made while a parse job ran).
  - `testdata/core/document.jsonl`: documents driven through both dialects by random keys,
    with outside rewrites of stale snapshots, disk writes, saves, raw outside edits (valid
    or not), per-actor undo and redo, search patterns, reopened views and cursor jumps
    between them: after each step the selections, mode, dirtiness, outside history,
    registers and deferred ops (text, disk text and registers when they changed), and the
    highlights at the end.
  - `testdata/server/server.jsonl`: sessions with the server over a scratch document
    (plain text, or Rust for highlighting): keys, pastes, `:` and `/` prompts, resizes,
    full syncs, saves, views attached and detached, unknown views, outside writes and their
    undo and redo; each message's replies, broadcasts and attach or detach, and the views
    the next parse refreshed. The generator drops steps that reach what the port has yet to
    do (pickers, popups, index and plugin work) and replays the session without them.
  - `testdata/index/extract.jsonl`, `testdata/index/import_keys.jsonl`: what the index
    extracts from files (a few of this repository's Rust and Python files, Lua and Python
    snippets, random pieces of Rust, size tiers and binary content): tags with their kinds
    and spans, imports with their keys and relative stems, and the trigrams (by count and
    hash), plus import keys for each language.
  - `testdata/index/gitignore.jsonl`: random gitignore and `index.exclude` lines (every glob
    form, escapes, broken syntax) matched by the `ignore` crate against random paths.
  - `testdata/index/walk.jsonl`: random workspaces (nested `.gitignore` and `.ignore` files,
    a repository's `info/exclude`, hidden entries, symlinks) with the files the walk found
    and what the single-path rules say of each entry. The trees avoid names the generating
    machine's global gitignore matches; the Zig side reads none.
  - `testdata/index/store.jsonl`: random commits, edge writes and clears through the SQLite
    store, each followed by its outcome and the answer to every read the index makes (on
    paths, names, ids and positions biased toward what was written), plus the SCIP symbol
    of each edge.
  - `testdata/index/names.jsonl`: random name tables, grown through the delta with
    compactions, and the hits and scores of exact, prefix and fuzzy searches (case-sensitive
    or not, limits small enough to cut through ties).
  - `testdata/index/segment.jsonl`: random inserts, removals, flushes, merges, clears and
    reopenings of the trigram store, each followed by the candidates of literal and composite
    (`and`/`or`/`all`) queries, the live files and the counts.
  - `testdata/index/regex.jsonl`: what `regex::bytes::Regex` answers for hand-picked and
    random patterns (well-formed or token soup) under random builder options: whether they
    compile, and the matches `find_iter` gives on texts with folding cases, non-ASCII word
    characters and bytes that are not UTF-8.
- **Process**: the client and server talk over a Unix socket with length-prefixed JSON
  frames (`crates/editor_protocol/src/codec.rs`). A Zig client can drive the Rust server,
  and later the Zig server must satisfy the same client. End-to-end scenarios are the
  language-neutral `.snap` files in `crates/pilobolus/tests/fixtures/`, which both
  implementations run: `zig/server/snap_test.zig` drives the Zig client, terminal and
  server through each case as `E2eHarness` does the Rust ones (reading the files at run
  time through the `snap_dir` build option), and the transcripts above check the client
  against what the Rust client sent and drew.

## Phases

| Phase | Ports | Done when |
| --- | --- | --- |
| P0 | Toolchain, fixtures, benchmark baseline | `zig build test` passes in CI |
| P1 | `editor_protocol`, `editor_tui`, `editor_capture` | A Zig client edits through the Rust server and passes the `.snap` scenarios |
| P2 | `clock`, `sum_tree`, `rope`, `text` (faithful port of the Zed code, with its tests) | The Zed tests and the CRDT trace fixtures pass |
| P3 | `editor_core` | `editor_core/tests/phase0.rs` and the core trace fixtures pass |
| P4 | Minimal server (IPC, documents, outside-write merging) | The `.snap` scenarios pass against the Zig server |
| P5 | `editor_lsp`, `editor_index`, navigation, `pb query` | `pb query --json` matches Rust on this repository |
| P6 | Lua config, new plugin ABI (core wasm), Zig plugin SDK | Plugin tests and the sample plugins pass |
| P7 | `pb` binary, PTY shell, benchmarks; Rust removed | Benchmarks within reach of `bench/baseline.json` |

P2 is done: the Zig `clock`, `sum_tree`, `rope` and `text` pass upstream's tests and replay
the CRDT fixtures. The fixtures for core key sequences (P3) are designed when that phase
starts, next to the Zig code that reads them.

## Benchmark baseline

`bench/baseline.json` holds the criterion estimates of the Rust implementation (41 benches
from `rope`, `editor_core` and `pilobolus`), recorded once at the start of the port on an
Apple M4. Numbers only compare on the same machine. To record it again:

```sh
cargo bench --locked -p editor_core -p pilobolus
cargo bench --locked -p rope --bench rope_benchmark   # `-p rope` alone skips it
zig/bench/collect_baseline.sh . zig/bench/baseline.json
```

The `phase4_benchmark` report part (corpus build, index size, query latency tables) is not
in the baseline: at the recorded commit it stops on a consistency check
(`expected 10 stored references for rs/c2/m1173.rs:4, got 9`). Its criterion benches are
included; run them alone with `PB_BENCH_REPORT=0`.

The rope, editor-core and self-contained server benches run as `zig build bench`, in a
release build (the debug build is far slower):

```sh
zig build bench -Doptimize=ReleaseFast > zig-bench.json
python3 zig/bench/compare.py zig/bench/baseline.json zig-bench.json
```

The rope text comes from Zig's own PRNG rather than `rand`, and each case is repeated a fixed
number of times instead of criterion's sampling, so the ratios are a range check. The cold-open
first-frame, in-memory, index and report benches in the baseline are not ported yet.

## Conventions

- Allocators are passed explicitly. Tests use `std.testing.allocator`, which fails on leaks;
  this matters most for the reference-counted nodes that replace `Arc` in the CRDT layer.
- Files ported from Zed (`sum_tree`, `rope`, `text`, `clock`) start with a header naming the
  upstream file and commit (`zed-industries/zed@344bcda06a42124147911e689684d48a8853ef6b`)
  and its license.
- Zig version bumps go in their own pull request: change `pkgs.zig_0_xx` in `flake.nix` and
  `minimum_zig_version` in `build.zig.zon` together.
