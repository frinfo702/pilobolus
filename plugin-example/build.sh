#!/bin/sh
# Builds the sample plugins and writes each component next to its plugin.toml.
set -eu
cd "$(dirname "$0")"
cargo build --release --target wasm32-wasip3
for plugin in case example sort surround todo trim; do
    cp "target/wasm32-wasip3/release/pilobolus_plugin_$plugin.wasm" "$plugin/$plugin.wasm"
    echo "wrote $(pwd)/$plugin/$plugin.wasm"
done
