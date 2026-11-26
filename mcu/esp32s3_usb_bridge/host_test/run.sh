#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# run.sh - build and run the host-side unit tests.
#
#   test_cmd_parser.c  the console command parser (main/cmd_parser.c)
#   test_hid_hold.c    the held-key policy (main/hid_hold.h), i.e. the regression
#                      test for "holding a direction moves only once"
#
# Everything under test is pure C (no ESP-IDF), so the exact code that runs on
# the ESP32-S3 is compiled and exercised on the PC.  Use this before flashing.
#
#   ./host_test/run.sh
#   CC="nix shell nixpkgs#clang -c clang" ./host_test/run.sh
# -----------------------------------------------------------------------------
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MAIN="$(cd "$HERE/../main" && pwd)"
OUT="${OUT:-/tmp/test_cmd_parser.bin}"

# gcc is not on PATH on this NixOS box (the ESP-IDF toolchain is xtensa-only),
# so borrow one from nix when needed.  CC may be overridden by the caller,
# e.g. CC="gcc" or CC="nix shell nixpkgs#clang -c clang" (split on spaces).
if [ -n "${CC:-}" ]; then
    read -r -a cc_cmd <<<"$CC"
elif command -v gcc >/dev/null 2>&1; then
    cc_cmd=(gcc)
elif command -v cc >/dev/null 2>&1; then
    cc_cmd=(cc)
else
    cc_cmd=(nix shell nixpkgs#gcc -c gcc)
fi

echo "[host_test] compiling cmd_parser.c + test_cmd_parser.c"
"${cc_cmd[@]}" -std=c99 -O1 -g -Wall -Wextra -Werror \
    -I"$MAIN" \
    "$MAIN/cmd_parser.c" "$HERE/test_cmd_parser.c" \
    -o "$OUT"

echo "[host_test] running $OUT"
"$OUT"

# hid_hold.h is header-only, so the test is the only translation unit: it proves
# "a held HID vector never expires" (no timer can even be expressed) and that the
# single-active-interface / disconnect / HID OFF rules still hold.
OUT2="${OUT2:-/tmp/test_hid_hold.bin}"
echo "[host_test] compiling test_hid_hold.c"
"${cc_cmd[@]}" -std=c99 -O1 -g -Wall -Wextra -Werror \
    -I"$MAIN" \
    "$HERE/test_hid_hold.c" \
    -o "$OUT2"

echo "[host_test] running $OUT2"
"$OUT2"
