#!/usr/bin/env bash
# M6 plumbing on any machine: `hackz live` on the wall-clock fake device
# with the rapid-cuts stress load and a video stall, so the worker
# thread, trace writer, video follower and report all run. Device timing
# checks stay unverified here; any failed check fails the script.
set -euo pipefail
cd "$(dirname "$0")/.."
out=${1:-zig-out/live-fake}
rm -rf "$out"
./zig-out/bin/hackz live zig-out/fixtures/tiny/collection \
  --mode scramble --device fake --duration 4 --stress rapid-cuts --stall-video 1:1 \
  --status-every 0 --out "$out"
for check in handoffs_complete stale_decisions_never_play attack_placement_exact video_follow video_stall_recovery; do
  if ! grep -A1 "\"name\": \"$check\"" "$out/report.json" | grep -q '"status": "pass"'; then
    echo "live-fake: $check did not pass" >&2
    exit 1
  fi
done
echo "live-fake: ok"
