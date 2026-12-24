# Terraform Language Server

Official Pilobolus language plugin for Terraform through `terraform-ls`.

- Registers the `terraform` language (`.tf`, `.tfvars`) with `terraform-ls serve` as its server. No `init.lua` binding is needed.
- Install the server with `brew install hashicorp/tap/terraform-ls`.

## Build & Install

```sh
zig build-exe official-plugins/terraform-ls/plugin.zig \
    -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin=official-plugins/terraform-ls/plugin.wasm

pb plugin install official-plugins/terraform-ls
pb plugin list
```

Restart any running workspace server (`pb server stop`, then `pb <file>`) to load the newly installed plugin.
