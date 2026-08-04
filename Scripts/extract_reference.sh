#!/usr/bin/env bash
# Extract reference frames + GPMF dump for local development/tests.
# Footage is never committed; Reference/ is gitignored.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IN="${1:-$ROOT/GoPro Card Copy/DCIM/100GOPRO/GS010063.360}"
OUT="$ROOT/Reference"
mkdir -p "$OUT"

if [[ ! -f "$IN" ]]; then
  echo "Input not found: $IN" >&2
  exit 1
fi

ffmpeg -y -i "$IN" -map 0:0 -vf "select=eq(n\,0)" -frames:v 1 -update 1 "$OUT/front_0000.png"
ffmpeg -y -i "$IN" -map 0:0 -vf "select=eq(n\,150)" -frames:v 1 -update 1 "$OUT/front_0150.png"
ffmpeg -y -i "$IN" -map 0:5 -vf "select=eq(n\,0)" -frames:v 1 -update 1 "$OUT/rear_0000.png"
ffmpeg -y -i "$IN" -map 0:5 -vf "select=eq(n\,150)" -frames:v 1 -update 1 "$OUT/rear_0150.png"
# Stack front (top) + rear (bottom) into an EAC-like frame, then convert to equirect.
# No overlap blending — seam artifacts expected; used only as a coarse reference.
ffmpeg -y -i "$IN" -filter_complex "[0:0][0:5]vstack,v360=eac:e:w=5376:h=2688" \
  -frames:v 1 -update 1 "$OUT/naive_equirect_0000.png"
ffmpeg -y -i "$IN" -map 0:3 -c copy -f data "$OUT/gpmd.bin"

echo "Wrote reference assets to $OUT"
ls -la "$OUT"
