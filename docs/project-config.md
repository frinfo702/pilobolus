# Project configuration

A workspace can carry its own settings in `.pilobolus/init.lua` at the workspace root (the
directory with `.git` or `.jj`). It is written like your own `init.lua` and is merged over it,
so only the fields it sets change.

## Turning it on

Project configs are off until your own config (`$XDG_CONFIG_HOME/pilobolus/init.lua`, by
default `~/.config/pilobolus/init.lua`) turns them on:

```lua
return {
  project_config = true,
}
```

Only your config can set `project_config`. A project config that sets it is not obeyed, and the
server logs a warning.

## Trust

A project config can change any setting, including the commands pb starts as language
servers, so pb applies one only after you trust its exact content. When `pb` starts in a
workspace whose project config is new to you, or changed since you last decided on it, it
asks before it connects:

```
pb: this workspace has a project config: /work/app/.pilobolus/init.lua
    You have not reviewed it yet.
    ...
Trust it? [y]es, [n]o, [v]iew:
```

`v` prints the file and asks again. The file is not trusted yet, so its control characters
(escape sequences, carriage returns, bidirectional overrides) are shown as `\x1b` or `\u{202e}`
instead of being sent to your terminal. `y` trusts this content; `n` (or Enter) declines it, and you
are not asked again until the file changes. Any change to the file means the content is no
longer trusted, so it is left out until you trust the new content.

Decisions are recorded with the file's path and the SHA-256 of its content in
`$XDG_STATE_HOME/pilobolus/trusted-configs.json` (by default
`~/.local/state/pilobolus/trusted-configs.json`). Writers take turns on
`trusted-configs.json.lock`, so decisions made at once in different workspaces are all kept.
Delete an entry, or the file, to be asked again.

The question is asked only on a terminal. The server, `pb run` and `pb shell` never ask: they
use the project config only when it is already trusted, and otherwise leave it out and say why
in the server log (`pb --log-path`). A server that is already running keeps the configuration
it started with; run `pb server stop` and start `pb` again to use a new decision.

## Merging

The project's table is merged into yours key by key:

- A table of named fields (a section such as `editor` or `lsp.servers.rust`) is merged
  recursively, so the project changes only the fields it names.
- Anything else replaces your value whole: strings, numbers, booleans, and lists such as
  `args`, `root_markers` or `index.exclude`. An empty table `{}` over a list empties it.

```lua
-- ~/.config/pilobolus/init.lua
return {
  project_config = true,
  editor = { tab_width = 4, insert_spaces = true },
  index = { exclude = { "target" } },
}

-- <workspace>/.pilobolus/init.lua
return {
  editor = { tab_width = 2 },        -- insert_spaces stays true
  index = { exclude = { "dist" } },  -- replaces { "target" }
}
```

The project config runs in a sandboxed Lua VM of its own, with the same limits as yours, and
cannot see your config's variables. It may return a table or call `pb.setup`; its values must
be plain data (tables, strings, numbers and booleans). The merged result is checked like any
config. If a trusted project config fails to load or the result is invalid, pb uses your
config alone and reports the error (on the terminal when `pb` starts, and in the server log).
