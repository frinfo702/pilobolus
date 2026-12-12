#!/bin/sh
# Builds `pb` from source and installs it to $PB_INSTALL_DIR (default ~/.local/bin).
#   curl -fsSL https://raw.githubusercontent.com/frinfo702/pilobolus/main/install.sh | sh
# shortcut: no release binaries exist yet, so every install compiles the source;
# add an asset download here once CI publishes releases.
set -eu

ZIG_VERSION=0.17.1
REPO=${PB_REPO:-https://github.com/frinfo702/pilobolus.git}
REF=${PB_VERSION:-main}
BIN_DIR=${PB_INSTALL_DIR:-$HOME/.local/bin}

case "$(uname -s)-$(uname -m)" in
Darwin-arm64) zig_target=aarch64-macos ;;
Darwin-x86_64) zig_target=x86_64-macos ;;
Linux-x86_64) zig_target=x86_64-linux ;;
Linux-aarch64 | Linux-arm64) zig_target=aarch64-linux ;;
*)
    echo "unsupported platform: $(uname -s) $(uname -m)" >&2
    exit 1
    ;;
esac

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# build.zig.zon pins Zig 0.17.1; reuse it when present, download it otherwise.
if [ "$(zig version 2>/dev/null || true)" = "$ZIG_VERSION" ]; then
    zig=zig
else
    echo "downloading Zig $ZIG_VERSION for $zig_target"
    curl -fsSL "https://ziglang.org/download/$ZIG_VERSION/zig-$zig_target-$ZIG_VERSION.tar.xz" -o "$tmp/zig.tar.xz"
    tar -xf "$tmp/zig.tar.xz" -C "$tmp"
    zig=$tmp/zig-$zig_target-$ZIG_VERSION/zig
fi

git clone --depth 1 --branch "$REF" "$REPO" "$tmp/src"
(cd "$tmp/src" && "$zig" build -Doptimize=ReleaseFast)

mkdir -p "$BIN_DIR"
install -m 755 "$tmp/src/zig-out/bin/pb" "$BIN_DIR/pb"
echo "installed $BIN_DIR/pb"
case ":$PATH:" in
*":$BIN_DIR:"*) ;;
*) echo "add $BIN_DIR to PATH to run pb" ;;
esac
