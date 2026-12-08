#!/bin/sh
# Builds the plugin and writes example.wasm next to this script.
set -eu
cd "$(dirname "$0")"
cargo build --release --target wasm32-wasip3
cp target/wasm32-wasip3/release/pilobolus_plugin_example.wasm example.wasm
echo "wrote $(pwd)/example.wasm"
