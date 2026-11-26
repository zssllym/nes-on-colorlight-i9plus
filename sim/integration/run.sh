#!/bin/sh
# -----------------------------------------------------------------------------
# run.sh -- the comparison sweep.  Runs the integration testbench with the two
#            trigger styles from the bug report and prints a side-by-side table.
#
#      early_level  btns[3] held from before the menu  -> the menu branch fires
#                  1 clock after S_MENU is entered                    (PASS)
#      auto_3001ms  steady level 3001 ms after the menu == the real
#                  `ifdef AUTO_LOAD` behaviour (`auto_ms > 16'd3000`)  (PASS)
#      manual_*ms   btns[3] is a 250 ms LEVEL, i.e. a real button press, at
#                  various delays after the menu appears
#                    <= 3102 ms  -> PASS
#                    >= 3103 ms  -> FAIL  (this is the reported bug)
#
# Each run writes log/<name>.log; the summary is printed on stdout.
#
# NOTE ON RUNTIME: the simulated clock is the real 21.635 MHz and the menu dwell
# is simulated clock by clock (21.635 M clocks per simulated second), so the
# 3-4 s cases take ~10 minutes of wall time each.  They run in parallel.
# -----------------------------------------------------------------------------
set -u
cd "$(dirname "$0")" || exit 1
mkdir -p log

VVP=${VVP:-vvp}

spin() {   # name, vvp binary, plusargs...
    name=$1; bin=$2; shift 2
    "$VVP" "$bin" +SD_IMAGE=image.hex "$@" > "log/$name.log" 2>&1
    res=$(grep -o 'RESULT: [A-Z]*' "log/$name.log" | tail -1 | cut -d' ' -f2)
    bytes=$(grep -o 'bytes streamed  : [0-9]*' "log/$name.log" | tail -1 | awk '{print $4}')
    wt=$(grep -o 'fat32: wtimer=[0-9]*' "log/$name.log" | head -1 | cut -d= -f2)
    err=$(grep -o 'err_code=[0-9]*' "log/$name.log" | tail -1 | cut -d= -f2)
    printf '%s|%s|%s|%s|%s\n' "$name" "${res:-?}" "${bytes:-?}" "${wt:-0}" "${err:-}"
}

for r in "early_level|tb_integration.vvp|+MODE=2 +MAX_MS=6000" \
         "auto_3001ms|tb_integration.vvp|+MODE=1 +TRIGGER_MS=3001 +MAX_MS=6000" \
         "manual_3102ms|tb_integration.vvp|+MODE=0 +TRIGGER_MS=3102 +MAX_MS=6000" \
         "manual_3103ms|tb_integration.vvp|+MODE=0 +TRIGGER_MS=3103 +MAX_MS=6000" \
         "manual_4000ms|tb_integration.vvp|+MODE=0 +TRIGGER_MS=4000 +MAX_MS=6000" \
         "manual_4000ms_fixed|tb_fix.vvp|+MODE=0 +TRIGGER_MS=4000 +MAX_MS=6000"; do
    name=$(echo "$r" | cut -d'|' -f1)
    bin=$(echo "$r" | cut -d'|' -f2)
    args=$(echo "$r" | cut -d'|' -f3)
    spin "$name" "$bin" $args > "log/$name.sum" &
done
wait

printf '%-20s %-8s %-10s %-12s %s\n' RUN RESULT BYTES "wtimer@trig" "NOTE"
printf '%s\n' "-------------------------------------------------------------------------------"
for f in log/*.sum; do
    IFS='|' read -r name res bytes wt err < "$f"
    note=""
    [ "$res" = "FAIL" ] && note="err_code=$err, file_error, 0 bytes -- watchdog fired at once"
    [ "$name" = "manual_4000ms_fixed" ] && note="same bench, fat32 + the one-line fix"
    printf '%-20s %-8s %-10s %-12s %s\n' "$name" "$res" "$bytes" "$wt" "$note"
done
echo ""
echo "full logs in $(pwd)/log/"
