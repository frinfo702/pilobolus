#!/usr/bin/env python3
"""Compare the Zig rope benchmark output with the Rust criterion baseline.

Usage: compare.py zig/bench/baseline.json zig-rope-bench.json

The Zig inputs come from its own PRNG and the harness does not reproduce criterion's sampling,
so treat the ratios as a range check, not a precise measurement.
"""
import json
import math
import sys


def main() -> int:
    base = json.load(open(sys.argv[1]))["benches"]
    new = json.load(open(sys.argv[2]))["benches"]
    ratios = []
    for name, result in new.items():
        rust = base.get(name)
        if rust is None:
            print(f"{name:38s} {'':>11s} {result['median_ns']:>11} ns  (no baseline)")
            continue
        ratio = result["median_ns"] / rust["median_ns"]
        ratios.append(ratio)
        direction = "faster" if ratio < 1 else "slower"
        print(
            f"{name:38s} {rust['median_ns']:>10} ns {result['median_ns']:>10} ns"
            f"  x{ratio:.2f} {direction}"
        )
    if ratios:
        mean = math.exp(sum(math.log(r) for r in ratios) / len(ratios))
        print(f"\n{len(ratios)} benches, geometric mean x{mean:.2f}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
