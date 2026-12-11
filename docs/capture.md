# Command capture

Commands you run in a shell can be kept in the editor: each one becomes a record of its
command line, its output (as the terminal finally showed it) and its exit code, in a read-only
`*capture*` buffer.

## Recording

```sh
pb shell                 # your $SHELL, recording every command
pb run -- zig build test   # one command
```

`pb shell` runs your shell under a pseudo-terminal and passes every byte through untouched:
colors, progress bars, full-screen programs and the terminal's size all work as before. A
recorder watches the same bytes for the OSC 133 marks shells use to say where a prompt, a
command and its output start and end (`A`, `B`, `C`, `D;<exit>`).

- **zsh and bash** get the marks from `pb shell` itself. A small script in a private runtime
  directory (mode 0700, next to the server's socket, removed on exit) installs them, then hands
  over to your own startup files. Nothing is written in the workspace.
- **Other shells** are recorded when they emit OSC 133 themselves (fish 4, nushell, or a
  terminal's shell integration).

`pb run -- <cmd>` needs no marks: the command is the record. It also runs under a
pseudo-terminal, so the program still sees a terminal (colors, progress output). Input piped
into `pb run` is not echoed, and its end reaches the program as end of file.

Both connect to the workspace's server, starting one if needed. Without a server, or with
`capture.enabled = false`, the command still runs; it just isn't recorded.

## What a record holds

- **Command line**: from the `C` mark (`cmdline=` / `cmdline_url=`), or else as typed after the
  prompt.
- **Output**, cleaned the way the terminal resolved it:
  - escape sequences are removed;
  - `\r` overwrites and cursor moves leave only each line's final state, so a progress bar
    ends as its last frame;
  - lines wrap at the terminal's width as they did on screen.
- **Exit code**: from `D;<n>`. It is shown only when it isn't 0.
- **Working directory**: from OSC 7. Paths in the output are resolved against it.

A full-screen program (anything on the alternate screen, such as `vim` or `less`) is not
recorded; its record says `[full-screen program: output not recorded]`.

## In the editor

`:output` (or `:capture`) opens `*capture*`:

```text
$ zig build test
running 2 tests
test result: FAILED. 1 passed; 1 failed
[exit 101]
$ ls
Cargo.toml  src
```

It is an ordinary buffer except that edits are refused:

- selection, search and yank work as anywhere else;
- `[p` / `]p` move to the previous / next command;
- `gf` opens a `path:line:col` under the cursor, relative to the command's directory.

## Limits

`capture.max_records` (default 1000) and `capture.max_bytes` (default 64 MiB) bound the
buffer. Past either one, the oldest records go first. Nothing is written to disk.

```lua
return {
  capture = { enabled = true, max_records = 1000, max_bytes = 64 * 1024 * 1024 },
}
```

## For other producers

A terminal emulator or another tool can send records itself, with no `pb shell` in between.
It sends `ClientMessage::Capture` frames on the server's socket (see `editor_protocol`), one
event per frame, tagged by `kind`:

| Event | Fields | |
| --- | --- | --- |
| `start` | `id`, `command`, `cwd` (optional) | A command began. Ids must not repeat across producers: `pb shell` uses `pid << 32 \| n`. |
| `output` | `id`, `text` | Cleaned output text, appended as it comes. |
| `end` | `id`, `exit_code` (optional) | The command finished. |

`editor_capture::Recorder` turns raw terminal bytes into these events, for a producer that has
the byte stream. A producer that already knows where each command starts and ends (a terminal
with its own screen model) can send the events directly.

Clients that subscribe to the `capture` topic receive each finished record whole
(`Event::Capture`: command, output, exit code, cwd, start and end times).
