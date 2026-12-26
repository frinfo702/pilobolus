# notebook

Edits Jupyter notebooks (`.ipynb`) as cells and Python files with `# %%` cells, runs them in a
Jupyter kernel and shows their output under each cell.

## Requirements

`python3` on the server's `PATH`, and `ipykernel` in the Python that runs the cells:

```sh
uv pip install -p .venv ipykernel   # a project's .venv
pip install jupyter_client ipykernel  # or the python3 itself, without a .venv
```

Other kernels (`jupyter kernelspec list`) need `jupyter_client` in that `python3`.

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

### Kernels

As in JupyterLab, a notebook runs in the kernel its metadata names. When it names none, or
`python3`, cells run in the nearest `.venv` from the file's folder up to the workspace root,
else in `python3`. A notebook naming a kernel that is not installed also runs there, and the
first run says so. While it runs, the statusline of the buffer's views names it
(`kernel: .venv (3.12)`); to leave it out:

```lua
return { plugins = { notebook = { settings = { kernel_indicator = false } } } }
```

### Images

When a cell's output has a PNG image (a matplotlib figure, say), running the cell shows it
beside the text, drawn with the [kitty graphics protocol](https://sw.kovidgoyal.net/kitty/graphics-protocol/)
(kitty, Ghostty, WezTerm, Rex and others). With the [`rex`](../rex/) plugin it opens in a pane
of its own. Running the cell again replaces it; `:nb-image` (`<space>i`, `I` when selecting
cells) shows the cell's image or hides the one shown. A terminal without the kitty graphics
protocol (tmux, Terminal.app and others) shows no image and says so in the statusline;
`:nb-open` (`<space>I`) opens the image in the system's viewer instead, JPEG images too.

```lua
-- Images only on :nb-image, taking 40% of the terminal (50 by default, 10 to 90).
return { plugins = { notebook = { settings = { images = false, image_width = 40 } } } }
```

`:nb-kernel` (`<space>k`) lists the `.venv`, `python3` and the installed kernels; the one picked
starts at the next run, and saving a notebook writes it to its `kernelspec`. Picking one stops
the running kernel, and a running cell with it.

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
| `I` | Show or hide the cell's image |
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
| `:nb-image` | Show the cell's PNG output beside the text, or hide the image shown |
| `:nb-open` | Open the cell's PNG or JPEG output in the system's viewer |
| `:nb-interrupt` / `:nb-restart` | Stop the running cell, or the kernel |
| `:nb-kernel` | Pick the kernel |
| `:nb-clear` | Remove every output |

## Limits

- HTML is not drawn. An image is drawn beside the text, one per view (the cell's first), not
  under its cell, where a placeholder stands for it.
- `input()` is not supported.
- A pasted cell comes without its output.
- Each buffer has its own kernel, which lives until `:nb-restart`, `:nb-kernel` or the server
  stops.
  It starts in the file's folder, or in the workspace root when the plugin may not go there.
- A copied cell, or a cut one pasted a second time, comes without its id and attachments.
- A cell's output over about 2 MB is dropped, with a note.
- A line starting with `# %%` always starts a cell, in a notebook too, even inside a string
  or markdown.
- Only code cells can be pasted between a notebook and a `.py` file.
- A `.py` file's kernel is kept for the buffer only. In a notebook, `.venv` and `python3` are
  both saved as `python3`, so the notebook reopens in the `.venv` when there is one. Its
  `language_info` is left as it was.
- A kernel picked and not yet saved is lost when the first cell is cut.
- A kernel cannot be picked again while the cell the last one was picked on (the first cell
  then) has outputs and attachments over about 4 MB in all. `:nb-clear` removes outputs;
  a markdown cell's attachments stay until it is cut.
- Notebooks up to a few tens of megabytes; opening one must finish within 5 seconds.
