#!/bin/sh
# Usage: collect_baseline.sh <repo> <out.json>
#
# Gathers the criterion estimates left in <repo>/target/criterion by `cargo bench` into one
# JSON file, with the commit and machine they were measured on. macOS only (uses sysctl).
# Run the benches first; see zig/README.md for the exact commands.
set -eu
repo=$1; out=$2
cd "$repo"
find target/criterion -path '*/new/benchmark.json' | sort | while read -r b; do
  e=$(dirname "$b")/estimates.json
  jq -n --slurpfile b "$b" --slurpfile e "$e" \
    '{($b[0].full_id): {mean_ns: ($e[0].mean.point_estimate | round), median_ns: ($e[0].median.point_estimate | round)}}'
done | jq -s --arg commit "$(git rev-parse HEAD)" \
  --arg cpu "$(sysctl -n machdep.cpu.brand_string)" --arg cores "$(sysctl -n hw.ncpu)" \
  --arg mem "$(($(sysctl -n hw.memsize) / 1073741824)) GiB" --arg os "$(uname -sr)" \
  --arg date "$(date -u +%Y-%m-%d)" \
  '{note: "Criterion estimates of the Rust implementation (cargo bench), for comparing the Zig port at the cutover. Only comparable on the same machine.",
    rust_commit: $commit, recorded: $date, machine: {cpu: $cpu, cores: ($cores | tonumber), memory: $mem, os: $os},
    benches: add}' > "$out"
