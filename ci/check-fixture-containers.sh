#!/usr/bin/env bash
# Check that the .mkv fixtures decode back to the exact .rgb/.wav bytes
# and carry the expected stream start times.
set -euo pipefail
dir=${1:-zig-out/fixtures/tiny}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
check_start() { # file stream expected
  got=$(ffprobe -v error -select_streams "$2" -show_entries stream=start_time -of csv=p=0 "$1")
  [ "$got" = "$3" ] || { echo "$1 $2 start_time $got, expected $3" >&2; exit 1; }
}
for s in src0 src1; do
  ffmpeg -nostdin -loglevel error -i "$dir/$s.mkv" -map 0:v -fps_mode passthrough -f rawvideo -pix_fmt rgb24 "$tmp/$s.rgb"
  cmp "$dir/$s.rgb" "$tmp/$s.rgb"
  ffmpeg -nostdin -loglevel error -i "$dir/$s.mkv" -map 0:a -f s16le "$tmp/$s.pcm"
  tail -c +45 "$dir/$s.wav" | cmp - "$tmp/$s.pcm"
done
check_start "$dir/src0.mkv" v 0.000000
check_start "$dir/src0.mkv" a 0.040000
check_start "$dir/src1.mkv" v 0.100000
check_start "$dir/src1.mkv" a 0.000000
echo "fixture containers ok"
