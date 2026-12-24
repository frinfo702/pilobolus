# notebook

Edits Jupyter notebooks (`.ipynb`) and `# %%` cells in Python files, runs them in a Jupyter
kernel and shows their output under each cell.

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

A cell starts at a `# %%` line; `# %% [markdown]` and `# %% [raw]` start the other kinds,
with their lines commented out. A `.ipynb` file opens as such a buffer and is saved back as a
notebook: cell ids, metadata and attachments are kept, outputs are written as Jupyter does.
`:w name.py` from a notebook writes its cells as a Python file, and `:w name.ipynb` from a
Python file makes a notebook.

| Command | |
| --- | --- |
| `:nb-run` / `:nb-run-next` / `:nb-run-all` | Run the cell, run it and go on, run every code cell |
| `:nb-next` / `:nb-prev` | Move between cells |
| `:nb-add` / `:nb-add-markdown` | Add a cell below |
| `:nb-output` | The cell's whole output, in a buffer (under the cell, 30 lines) |
| `:nb-open` | Open the cell's PNG or JPEG output in the system's viewer |
| `:nb-interrupt` / `:nb-restart` | Stop the running cell, or the kernel |
| `:nb-clear` | Remove every output |

Bind the ones you use in `init.lua`'s `keymap`.

## Limits

- Images and HTML are not drawn in the terminal; an image shows as a placeholder.
- `input()` is not supported.
- Each buffer has its own kernel, which lives until `:nb-restart` or the server stops.
- A line starting with `# %%` inside a string literal also splits a cell.
- Notebooks up to a few tens of megabytes; opening one must finish within 5 seconds.
