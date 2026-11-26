#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# cap.sh - grab a frame from the HDMI capture card, for verifying the board
#          without a monitor.
#
#   ./tools/cap.sh                 # -> /tmp/fpga_cap.png  (1280x720, last of 150)
#   ./tools/cap.sh /tmp/x.png 90   # custom output path and burst length
#   DEV=/dev/video2 ./tools/cap.sh
#
# The card commonly reports black for the first seconds after a bitstream is
# loaded (the sink needs to lock), so this captures a burst and keeps the LAST
# frame.  It also prints the distinct colour count: 1 means a black/blank frame,
# anything higher means real picture.
# -----------------------------------------------------------------------------
set -euo pipefail

OUT="${1:-/tmp/fpga_cap.png}"
BURST="${2:-150}"
DEV="${DEV:-/dev/video2}"
SIZE="${SIZE:-1280x720}"

rm -f "$OUT"

ffmpeg_cmd=(ffmpeg -hide_banner -loglevel error
            -f v4l2 -input_format yuyv422 -video_size "$SIZE" -i "$DEV"
            -frames:v "$BURST" -update 1 -y "$OUT")

# ffmpeg comes from nix on this machine
nix shell nixpkgs#ffmpeg -c "${ffmpeg_cmd[@]}"

if [ ! -s "$OUT" ]; then
    echo "error: capture produced nothing" >&2
    exit 1
fi

python3 - "$OUT" <<'PY'
import sys
from PIL import Image
p = sys.argv[1]
im = Image.open(p).convert('RGB')
n = len(im.getcolors(4_000_000) or [])
print(f"captured {im.size[0]}x{im.size[1]} -> {p}  distinct colours: {n}"
      f"{'  (BLANK!)' if n <= 2 else ''}")
PY
