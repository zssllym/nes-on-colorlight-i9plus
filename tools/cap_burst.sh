#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# cap_burst.sh - capture a *time series* of frames from the HDMI capture card.
#
# cap.sh keeps only the last frame of a burst (good for "is there a picture?").
# Tear analysis needs a sequence spread over seconds, so this decimates on the
# fly: `-vf fps=<FPS>` makes ffmpeg throw away the frames in between and write
# one PNG every 1/FPS seconds, i.e. the PNGs are ~(1000/FPS) ms apart.
#
#   ./tools/cap_burst.sh /tmp/burst_after            # 24 frames, 5 fps (200 ms)
#   ./tools/cap_burst.sh /tmp/burst_before 30 4      # 30 frames, 4 fps (250 ms)
#   DEV=/dev/video2 SIZE=1280x720 ./tools/cap_burst.sh ...
#
# Writes <dir>/f_0001.png ... and prints how many frames it got.
# -----------------------------------------------------------------------------
set -euo pipefail

DIR="${1:?usage: cap_burst.sh <outdir> [nframes] [fps]}"
N="${2:-24}"
FPS="${3:-5}"
DEV="${DEV:-/dev/video2}"
SIZE="${SIZE:-1280x720}"

rm -rf "$DIR"
mkdir -p "$DIR"

nix shell nixpkgs#ffmpeg -c ffmpeg -hide_banner -loglevel error \
    -f v4l2 -input_format yuyv422 -video_size "$SIZE" -i "$DEV" \
    -vf "fps=${FPS}" -frames:v "$N" -y "$DIR/f_%04d.png"

got=$(ls -1 "$DIR"/f_*.png 2>/dev/null | wc -l)
echo "captured $got frames at ${FPS} fps (~$((1000 / FPS)) ms apart) -> $DIR"
if [ "$got" -eq 0 ]; then
    echo "error: no frames captured" >&2
    exit 1
fi
