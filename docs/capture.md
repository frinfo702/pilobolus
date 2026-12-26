# Command capture

Commands run through `pb shell` or `pb run` are recorded into the workspace server's read-only `*capture*` buffer—complete with command line, cleaned terminal output, working directory, and exit code.

![Command capture pipeline from pb shell or pb run to the *capture* buffer](images/capture-flow.svg)

## Recording commands

```sh
pb shell                   # launch $SHELL and record every command
pb run -- zig build test   # run and record a single command
```

Both run under a pseudo-terminal, so colors, progress bars, and interactive programs behave normally. They connect to the workspace server automatically (starting one if needed).

### How shell integration works

`pb shell` watches the byte stream for **OSC 133** prompt/command markers (`A`, `B`, `C`, `D;<exit>`):

- **zsh and bash**: `pb shell` injects lightweight hooks via a temporary directory (`0700`, removed on exit) and then loads your normal shell startup files. Nothing is written to your workspace.
- **Other shells**: recorded automatically if the shell emits OSC 133 (such as fish 4, nushell, or terminal shell integration).

`pb run -- <cmd>` needs no shell marks—the single command is recorded directly. Stdin piped into `pb run` is forwarded without echo and closed cleanly at EOF.

## What each record contains

- **Command line** — taken from the OSC 133 `C` mark or the typed prompt line.
- **Cleaned output** — ANSI escape sequences are stripped, `\r` overwrites resolve to their final frame (so progress bars become a single clean line), and lines wrap at the terminal width.
- **Exit code** — shown as `[exit <n>]` whenever non-zero.
- **Working directory** — tracked via OSC 7 so relative paths in output can be opened from the editor.

Full-screen programs using the alternate screen (like `vim` or `less`) are not recorded; their entry shows `[full-screen program: output not recorded]`.

## Viewing captured output

Run `:output` (or `:capture`) in the editor to open `*capture*`:

```text
$ zig build test
running 2 tests
test result: FAILED. 1 passed; 1 failed
[exit 101]
$ ls
build.zig  main.zig  server
```

`*capture*` is a read-only buffer with full search, selection, and yank support, plus:

| Key | Action |
| --- | --- |
| `[p` / `]p` | Jump to previous / next command |
| `gf` | Open `path:line:col` under the cursor (resolved against the command's directory) |

## Configuration and limits

Captured records live only in memory—nothing is written to disk. When either limit is reached, the oldest records are evicted first.

```lua
return {
  capture = {
    enabled = true,
    max_records = 1000,
    max_bytes = 64 * 1024 * 1024, -- 64 MiB
  },
}
```

## Custom producers (protocol)

Terminal emulators or external tools can push capture records directly over the workspace Unix socket using `capture` client frames, one event per frame:

| `kind` | Fields | Description |
| --- | --- | --- |
| `start` | `id`, `command`, `cwd?` | A command started. Use unique IDs across producers (`pb shell` uses `pid << 32 \| n`). |
| `output` | `id`, `text` | Cleaned output chunk to append. |
| `end` | `id`, `exit_code?` | The command finished. |

Clients subscribed to the `capture` event topic receive each completed record whole (command, output, exit code, working directory, start/end timestamps).
