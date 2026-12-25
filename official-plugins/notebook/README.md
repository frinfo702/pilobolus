# notebook

Edits Jupyter notebooks (`.ipynb`) as cells and Python files with `# %%` cells, runs them in a
Jupyter kernel and shows their output under each cell.

## Requirements

`python3` on the server's `PATH` with `jupyter_client` and `ipykernel`. To use a virtual
environment, activate it before starting the server (`pb server stop` first if one runs):

```sh
pip install jupyter_client ipykernel
```

## Install

```sh
zig build-exe official-plugins/notebook/plugin.zig -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall -femit-bin=official-plugins/notebook/plugin.wasm
pb plugin install official-plugins/notebook
```

## Use

A `.ipynb` file opens as framed cells, with the prompt (`[3]`, `[*]` while running) on top
and the output below:

```text
   ╭─ [1] ───────────────╮
 1 │ x = 20              │
 2 │ x * 2               │
   ╰─────────────────────╯
     40

   ╭─ Markdown ──────────╮
 1 │ # A title           │
   ╰─────────────────────╯
```

It is one buffer: motions, search and selections go from cell to cell. Saving keeps cell ids,
metadata and attachments, and writes outputs as Jupyter does.

In a `.py` file a cell starts at a `# %%` line, shown as it is; `# %% [markdown]` and
`# %% [raw]` start the other kinds, with their lines commented out. `:w name.py` from a
notebook writes such a file, and `:w name.ipynb` from one makes a notebook.

### Keys

These work in `.ipynb` files, and in `.py` files while they have a `# %%` line. As in
JupyterLab, Escape goes from insert to normal mode, and from there to selecting cells (`CELL`
in the statusline, the cell highlighted); Enter goes back into the cell.

| Anywhere | |
| --- | --- |
| Shift-Enter | Run the cell and select the next, adding one after the last |
| Ctrl-Enter | Run the cell |
| Alt-Enter | Run the cell and type in a new one below |

| Selecting cells | |
| --- | --- |
| `j` `k`, arrows, `gg` `G` | Move between cells |
| `a` / `b` | Add a cell above / below |
| `x` or `dd`, `c`, `v` / `V` | Cut, copy, paste below / above |
| `z` or `u` | Undo |
| `y` / `m` / `r` | Make it a code / markdown / raw cell |
| `M` | Merge with the cell below |
| `o` / `s` | Show the whole output / save |
| `ii` / `00` | Interrupt / restart the kernel |

In normal mode and when selecting cells, `<space>` lists the notebook's commands above the
editor's. Shift-Enter and Ctrl-Enter need a terminal with the Kitty keyboard protocol; others
send a plain Enter, so use `<space>r` there. In normal mode your own `keymap` wins over these
keys; when selecting cells, these come first.

### Commands

| Command | |
| --- | --- |
| `:nb-run` / `:nb-run-next` / `:nb-run-all` | Run the cell, run it and go on, run every code cell (stopping at one that fails) |
| `:nb-run-add` | Run the cell and type in a new one below |
| `:nb-next` / `:nb-prev` / `:nb-first` / `:nb-last` | Move between cells |
| `:nb-add` / `:nb-add-above` / `:nb-add-markdown` | Add a cell |
| `:nb-cut` / `:nb-copy` / `:nb-paste` / `:nb-paste-above` | Move cells around |
| `:nb-merge` | Merge the cell with the one below |
| `:nb-to-code` / `:nb-to-markdown` / `:nb-to-raw` | Change the cell's kind |
| `:nb-output` | The cell's whole output, in a buffer (under the cell, 30 lines) |
| `:nb-open` | Open the cell's PNG or JPEG output in the system's viewer |
| `:nb-interrupt` / `:nb-restart` | Stop the running cell, or the kernel |
| `:nb-clear` | Remove every output |

## Limits

- Images and HTML are not drawn in the terminal; an image shows as a placeholder.
- `input()` is not supported.
- A pasted cell comes without its output.
- Each buffer has its own kernel, which lives until `:nb-restart` or the server stops.
  It starts in the file's folder, or in the workspace root when the plugin may not go there.
- A copied cell, or a cut one pasted a second time, comes without its id and attachments.
- A cell's output over about 2 MB is dropped, with a note.
- A line starting with `# %%` always starts a cell, in a notebook too, even inside a string
  or markdown.
- Only code cells can be pasted between a notebook and a `.py` file.
- Notebooks up to a few tens of megabytes; opening one must finish within 5 seconds.
