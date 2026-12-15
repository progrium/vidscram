#!/usr/bin/env bash
# Install the pinned Zig into $1 (default ./.zig) and print its directory.
# Verifies the tarball against ziglang.org's published SHA-256.
set -euo pipefail
version=$(cat "$(dirname "$0")/ZIG_VERSION")
dest=${1:-.zig}
case "$(uname -m)" in
  x86_64) arch=x86_64 ;;
  aarch64|arm64) arch=aarch64 ;;
  *) echo "unsupported arch $(uname -m)" >&2; exit 1 ;;
esac
case "$(uname -s)" in
  Linux) os=linux ;;
  Darwin) os=macos ;;
  *) echo "unsupported os $(uname -s)" >&2; exit 1 ;;
esac
name="zig-${arch}-${os}-${version}"
sha=$(curl -fsSL https://ziglang.org/download/index.json |
  python3 -c "import json,sys; print(json.load(sys.stdin)['$version']['${arch}-${os}']['shasum'])")
mkdir -p "$dest"
curl -fsSL -o "$dest/$name.tar.xz" "https://ziglang.org/download/$version/$name.tar.xz"
if command -v sha256sum >/dev/null; then sum="sha256sum"; else sum="shasum -a 256"; fi
echo "$sha  $dest/$name.tar.xz" | $sum -c - >&2
tar -C "$dest" -xf "$dest/$name.tar.xz"
echo "$(cd "$dest/$name" && pwd)"
