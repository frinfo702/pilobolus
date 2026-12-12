#!/bin/sh
# Installs the `pb` release binary:
#   curl -fsSL https://raw.githubusercontent.com/frinfo702/pilobolus/main/install.sh | sh
set -eu

REPO=${PB_REPO:-frinfo702/pilobolus}
VERSION=${PB_VERSION:-latest}
BIN_DIR=${PB_INSTALL_DIR:-$HOME/.local/bin}

case "$(uname -s)-$(uname -m)" in
Darwin-arm64) target=aarch64-macos ;;
Linux-x86_64) target=x86_64-linux ;;
Linux-aarch64 | Linux-arm64) target=aarch64-linux ;;
*)
    echo "unsupported platform: $(uname -s) $(uname -m); build from source instead" >&2
    exit 1
    ;;
esac

if [ "$VERSION" = latest ]; then
    # The /releases/latest redirect names the tag without spending an API request.
    tag=$(curl -fsSL -o /dev/null -w '%{url_effective}' "https://github.com/$REPO/releases/latest")
    tag=${tag##*/}
else
    tag=$VERSION
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

curl -fsSL "https://github.com/$REPO/releases/download/$tag/pb-$target.tar.gz" | tar -xz -C "$tmp"
mkdir -p "$BIN_DIR"
install -m 755 "$tmp/pb" "$BIN_DIR/pb"
echo "installed $BIN_DIR/pb ($tag, $target)"
case ":$PATH:" in
*":$BIN_DIR:"*) ;;
*) echo "add $BIN_DIR to PATH to run pb" ;;
esac
