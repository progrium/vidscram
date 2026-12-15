#!/usr/bin/env bash
# E1: one unattended check. Runs every module's test suite independently
# (a failing lane does not stop the others), then `hackz check`, which
# regenerates the fixture, replays it through every available engine,
# compares golden trace/output hashes and writes zig-out/check/report.json.
# Exit status is 1 if anything failed; unverified checks do not fail.
set -uo pipefail
cd "$(dirname "$0")/.."
out=zig-out/check
mkdir -p "$out/logs"
modules="contracts fixture clock dsp search audio perception media_import video hackz"
lanes="["
sep=""
for m in $modules; do
  if zig build "test-$m" >"$out/logs/test-$m.log" 2>&1; then status=pass; else status=fail; fi
  echo "test-$m: $status"
  lanes+="$sep{\"name\":\"$m\",\"status\":\"$status\",\"detail\":\"$out/logs/test-$m.log\"}"
  sep=","
done
lanes+="]"
echo "$lanes" >"$out/lanes.json"
zig build -Dcommit="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)" || exit 1
./zig-out/bin/hackz check --out "$out" --lanes "$out/lanes.json" "$@"
