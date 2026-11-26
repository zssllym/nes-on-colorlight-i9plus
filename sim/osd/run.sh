#!/usr/bin/env bash
# Build + run the osd_text testbench, then turn its PPM dumps into PNGs.
#
#   nix develop --command bash -c 'bash sim/osd/run.sh'
#
# Works from any directory (it cds to the project root, which the renderer's
# font path rtl/osd/font.hex is relative to).
set -u

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../.." && pwd)"
cd "$root"

echo "== compile =="
iverilog -g2012 -o sim/osd/tb_osd.vvp sim/osd/tb_osd.v rtl/osd/osd_text.v || exit 1

echo
echo "== run =="
vvp sim/osd/tb_osd.vvp | tee sim/osd/tb_osd.log

echo
echo "== image dumps -> PNG =="
python3 sim/osd/ppm2png.py sim/osd/out_menu.ppm  sim/osd/out_menu.png
python3 sim/osd/ppm2png.py sim/osd/out_menu.ppm  sim/osd/out_menu_3x.png 3
python3 sim/osd/ppm2png.py sim/osd/out_error.ppm sim/osd/out_error.png 3

echo
if grep -q "FAILED:" sim/osd/tb_osd.log; then
    echo "RESULT: FAIL"
    exit 1
fi
if ! grep -q "ALL CHECKS PASSED" sim/osd/tb_osd.log; then
    echo "RESULT: FAIL (no pass banner)"
    exit 1
fi
echo "RESULT: PASS"
