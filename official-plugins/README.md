# Official Pilobolus Plugins

Official Wasm plugins. LSP tool plugins are per tool rather than per language, so each language can choose its preferred language server in `init.lua`.

| Plugin | Tool | Command | Languages / binding |
| --- | --- | --- | --- |
| [`basedpyright`](basedpyright/) | `basedpyright` | `basedpyright-langserver --stdio` | `python` |
| [`bash-language-server`](bash-language-server/) | `bash-language-server` | `bash-language-server start` | `shellscript` |
| [`buf`](buf/) | `buf` | `buf lsp serve` | `proto` |
| [`clangd`](clangd/) | `clangd` | `clangd` | `c`, `cpp` |
| [`clojure-lsp`](clojure-lsp/) | `clojure-lsp` | `clojure-lsp` | `clojure` |
| [`csharp-ls`](csharp-ls/) | `csharp-ls` | `csharp-ls` | `csharp` |
| [`dart`](dart/) | `dart` | `dart language-server --protocol=lsp` | `dart` |
| [`devcontainer`](devcontainer/) | — | `devcontainer`, `docker` | Reopens the editor with its server in the workspace's dev container |
| [`docker-langserver`](docker-langserver/) | `docker-langserver` | `docker-langserver --stdio` | `dockerfile` |
| [`elixir-ls`](elixir-ls/) | `elixir-ls` | `elixir-ls` | `elixir` |
| [`gopls`](gopls/) | `gopls` | `gopls` | `go` |
| [`haskell-language-server`](haskell-language-server/) | `haskell-language-server` | `haskell-language-server-wrapper --lsp` | `haskell` |
| [`icons`](icons/) | — | — | Shows Zed-style Nerd Font file icons in pickers from an icon theme |
| [`intelephense`](intelephense/) | `intelephense` | `intelephense --stdio` | `php` |
| [`jdtls`](jdtls/) | `jdtls` | `jdtls` | `java` |
| [`kotlin-language-server`](kotlin-language-server/) | `kotlin-language-server` | `kotlin-language-server` | `kotlin` |
| [`lua-language-server`](lua-language-server/) | `lua-language-server` | `lua-language-server` | `lua` |
| [`marksman`](marksman/) | `marksman` | `marksman server` | `markdown` |
| [`metals`](metals/) | `metals` | `metals` | `scala` |
| [`neocmakelsp`](neocmakelsp/) | `neocmakelsp` | `neocmakelsp stdio` | `cmake` |
| [`nixd`](nixd/) | `nixd` | `nixd` | `nix` |
| [`notebook`](notebook/) | — | `python3` | Edits `.ipynb` files and runs `# %%` cells in a Jupyter kernel |
| [`ocamllsp`](ocamllsp/) | `ocamllsp` | `ocamllsp` | `ocaml` |
| [`omnisharp`](omnisharp/) | `omnisharp` | `OmniSharp --languageserver` | `csharp` |
| [`pyright`](pyright/) | `pyright` | `pyright-langserver --stdio` | `python` |
| [`r-languageserver`](r-languageserver/) | `r-languageserver` | `R --no-echo -e languageserver::run()` | `r` |
| [`rex`](rex/) | — | `rex` | Opens splits, pickers, popups and terminals as [Rex](https://www.superlogical.com/rex/docs) panes |
| [`ruby-lsp`](ruby-lsp/) | `ruby-lsp` | `ruby-lsp` | `ruby` |
| [`ruff`](ruff/) | `ruff` | `ruff server` | `python` |
| [`rust-analyzer`](rust-analyzer/) | `rust-analyzer` | `rust-analyzer` | `rust` |
| [`sourcekit-lsp`](sourcekit-lsp/) | `sourcekit-lsp` | `sourcekit-lsp` | `swift` |
| [`svelteserver`](svelteserver/) | `svelteserver` | `svelteserver --stdio` | `svelte` |
| [`taplo`](taplo/) | `taplo` | `taplo lsp stdio` | `toml` |
| [`terraform-ls`](terraform-ls/) | `terraform-ls` | `terraform-ls serve` | `terraform` |
| [`texlab`](texlab/) | `texlab` | `texlab` | `latex` |
| [`tinymist`](tinymist/) | `tinymist` | `tinymist` | `typst` |
| [`typst-preview`](typst-preview/) | — | `typst` | Opens a scrollable preview buffer of the Typst file in a split pane, redrawn as you type |
| [`ty`](ty/) | `ty` | `ty server` | `python` |
| [`typescript-language-server`](typescript-language-server/) | `typescript-language-server` | `typescript-language-server --stdio` | `javascript`, `typescript`, `typescriptreact` |
| [`vscode-css-language-server`](vscode-css-language-server/) | `vscode-css-language-server` | `vscode-css-language-server --stdio` | `css` |
| [`vscode-html-language-server`](vscode-html-language-server/) | `vscode-html-language-server` | `vscode-html-language-server --stdio` | `html` |
| [`vscode-json-language-server`](vscode-json-language-server/) | `vscode-json-language-server` | `vscode-json-language-server --stdio` | `json` |
| [`yaml-language-server`](yaml-language-server/) | `yaml-language-server` | `yaml-language-server --stdio` | `yaml` |
| [`zig`](zig/) | `zls` | `zls` | Registers `zig`, configures `zls`, and adds `:zig-check` / `:zig-info` |

Plugins for `markdown`, `typst`, `latex`, `dockerfile`, `terraform`, `ocaml`, `clojure`, `cmake`, `svelte` and `proto` register the language together with its server, like `zig`, so they need no binding. Their grammars are built into the editor, except for `latex` and `terraform`, which have no highlighting yet.

Rust, Lua and Python server defaults are built in, so the official tool plugins for those languages are alternatives or explicit overrides. To bind any language to a registered tool:

```lua
return {
  lsp = {
    servers = {
      python = "basedpyright",
      c = "clangd",
      cpp = "clangd",
    },
    -- Optional per-tool overrides applied wherever the tool is selected.
    tools = {
      basedpyright = {
        command = "/path/to/basedpyright-langserver",
        args = { "--stdio" },
        root_markers = { "pyproject.toml" },
      },
    },
  },
}
```

`lsp.servers.<language>` accepts either a tool name string as above or an inline server table (`{ command = "...", args = { ... } }`). `lsp.tools.<tool>` can override `command`, `args`, `root_markers`, `init_options` and `settings` for a plugin-registered tool; `args = {}` clears the tool's default arguments. The plugin's manifest grants LSP and `exec` permission for its registered command; the server binary must be installed in `PATH`. Language servers start lazily when a matching file is opened. `lsp.servers.<language>` keys use the editor's language names, including `shellscript` for Bash and `typescriptreact` for TSX.

## Build & Install

Build and install all official plugins:

```sh
for dir in official-plugins/*/; do
    dir=${dir%/}
    zig build-exe "$dir/plugin.zig" \
        -target wasm32-freestanding \
        -fno-entry -rdynamic -O ReleaseSmall \
        -femit-bin="$dir/plugin.wasm"
    pb plugin install "$dir"
done
pb plugin list
```

Install one plugin at a time by passing its directory to `pb plugin install`, for example `pb plugin install official-plugins/basedpyright`. Restart any running workspace server (`pb server stop`, then `pb <file>`) to load newly installed plugins.
