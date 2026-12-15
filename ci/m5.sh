#!/usr/bin/env bash
# M5: ten-minute headless replay on real descriptors.
# Generates the long fixture, indexes its media with `hackz index`, then
# replays the ten-minute performance with continuity off (spec 9.3) and
# the fixture's barcoded proxies. Fails if any check fails.
set -euo pipefail
cd "$(dirname "$0")/.."
out=${1:-zig-out/m5}
zig build -Doptimize=ReleaseFast -Dcommit="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
zig build fixtures-long -Doptimize=ReleaseFast
rm -rf "$out"
mkdir -p "$out"
./zig-out/bin/hackz index zig-out/fixtures/long/media --out "$out/collection"
./zig-out/bin/hackz replay "$out/collection" zig-out/fixtures/long/performance.wav \
  --out "$out/run" \
  --truth zig-out/fixtures/long/truth.jsonl \
  --proxies zig-out/fixtures/long/collection \
  --mode scramble --continuity 0 \
  --barcode
