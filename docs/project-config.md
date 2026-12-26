# Project configuration

A repository can include workspace-specific settings in `.pilobolus/init.lua` at the workspace root (next to `.git` or `.jj`). It uses the same format as your personal `init.lua` and is merged on top of it.

## Enabling project configs

Project configs are disabled by default. Opt in from your personal `~/.config/pilobolus/init.lua`:

```lua
return {
  project_config = true,
}
```

A project config cannot set `project_config` itself; if it tries, the field is ignored and a warning is logged.

## Trust prompt

Because a project config can configure language server commands, Pilobolus only loads one after you explicitly trust its exact content.

When `pb` starts in a workspace with a new or modified `.pilobolus/init.lua`, it prompts before connecting:

```text
pb: this workspace has a project config: /work/app/.pilobolus/init.lua
    You have not reviewed it yet.
Trust it? [y]es, [n]o, [v]iew:
```

- **`v`** — prints the file safely (control characters and escape sequences are escaped as `\x1b`, `\u{202e}`, etc.) and prompts again.
- **`y`** — trusts the current SHA-256 hash of the file.
- **`n`** (or `Enter`) — declines it until the file changes.

Any edit to `.pilobolus/init.lua` invalidates the previous decision until you trust the new content.

### Where decisions are stored

Trust decisions are saved by file path and SHA-256 hash in:

```text
$XDG_STATE_HOME/pilobolus/trusted-configs.json
# default: ~/.local/state/pilobolus/trusted-configs.json
```

Delete an entry (or the file) to be prompted again.

### Non-interactive commands

Only the interactive `pb` terminal client prompts for trust. `pb --server`, `pb run`, and `pb shell` load a project config only if it is already trusted; otherwise they skip it and log the reason (`pb --log-path`).

An already-running server keeps the config it started with. Run `pb server stop` and reopen `pb` to apply a new trust decision.

## Merging rules

The project table merges into your personal config key by key:

- **Named tables** (like `editor`, `languages.go`, or `lsp.servers.rust`) merge recursively—only fields set by the project change.
- **Scalars and lists** (strings, numbers, booleans, `args`, `root_markers`, `index.exclude`) replace your value completely. Use `{}` to empty a list.

```lua
-- ~/.config/pilobolus/init.lua
return {
  project_config = true,
  editor = { tab_width = 4, insert_spaces = true },
  index = { exclude = { "target" } },
}

-- <workspace>/.pilobolus/init.lua
return {
  editor = { tab_width = 2 },        -- insert_spaces remains true
  index = { exclude = { "dist" } },  -- replaces { "target" }
}
```

## Sandboxing and errors

Each project config runs in its own sandboxed Lua VM with no access to your personal config's variables. It may return a table or call `pb.setup` with plain data (tables, strings, numbers, booleans).

If a trusted project config fails to parse or fails validation, Pilobolus falls back to your personal config and reports the error on startup and in the server log.
