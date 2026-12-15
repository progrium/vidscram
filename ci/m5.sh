#!/usr/bin/env bash
# M5: headless replay on real descriptors.
# M5_CORPUS=long (default) is the ten-minute corpus; M5_CORPUS=short is
# the 30-second corpus run on every PR. Generates the fixture, indexes its media with `hackz index`, then
# replays the performance with continuity off (spec 9.3) and
# the fixture's barcoded proxies. Fails if any check fails.
set -euo pipefail
cd "$(dirname "$0")/.."
corpus=${M5_CORPUS:-long}
out=${1:-zig-out/m5}
zig build -Doptimize=ReleaseFast -Dcommit="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
zig build "fixtures-$corpus" -Doptimize=ReleaseFast
rm -rf "$out"
mkdir -p "$out"
./zig-out/bin/hackz index zig-out/fixtures/$corpus/media --out "$out/collection"
./zig-out/bin/hackz replay "$out/collection" zig-out/fixtures/$corpus/performance.wav \
  --out "$out/run" \
  --truth zig-out/fixtures/$corpus/truth.jsonl \
  --proxies zig-out/fixtures/$corpus/collection \
  --mode scramble --continuity 0 \
  --barcode
