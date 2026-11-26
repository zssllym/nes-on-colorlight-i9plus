#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# test_espkeys.sh - end-to-end test of tools/espkeys.sh WITHOUT the FPGA board.
#
# host_test/fake_board.py pretends to be the ESP32-S3 on a pty: it prints log
# spam on the link and answers each command line with a "\nACK: ...\n" line,
# exactly like the firmware.  This exercises the whole host path (stty, opening
# the device, draining stale input, ACK parsing, timeouts, exit codes) so the
# helper can be trusted on the real /dev/ttyUSB0.
#
#   ./host_test/test_espkeys.sh
#
# Needs bash + python3 (uses pty/select).  Never touches a real serial port.
# -----------------------------------------------------------------------------
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ESPKEYS="$(cd "$HERE/../../.." && pwd)/tools/espkeys.sh"
FAKE="$HERE/fake_board.py"
TMPLOG="$(mktemp)"
trap 'rm -f "$TMPLOG"; kill "${FAKE_PID:-}" 2>/dev/null' EXIT

[ -x "$ESPKEYS" ] || { echo "error: $ESPKEYS not executable" >&2; exit 1; }

python3 "$FAKE" >"$TMPLOG" 2>&1 &
FAKE_PID=$!
for _ in $(seq 200); do
    [ -s "$TMPLOG" ] && break
    sleep 0.05
done
PORT=$(head -1 "$TMPLOG")
[ -n "$PORT" ] || { echo "error: fake board did not start" >&2; exit 1; }
echo "[test_espkeys] fake board on $PORT"
sleep 0.2

pass=0
fail=0
run() {   # run <expect-exit> <expect-substring> <args...>
    local want_rc="$1" want_str="$2"
    shift 2
    local out rc
    out=$("$ESPKEYS" --port "$PORT" "$@" 2>&1)
    rc=$?
    if [ "$rc" -ne "$want_rc" ]; then
        echo "FAIL (rc=$rc want $want_rc): $*"
        printf '%s\n' "$out" | sed 's/^/    /'
        fail=$((fail + 1))
        return
    fi
    if ! grep -qF -- "$want_str" <<<"$out"; then
        echo "FAIL (missing '$want_str'): $*"
        printf '%s\n' "$out" | sed 's/^/    /'
        fail=$((fail + 1))
        return
    fi
    echo "ok   (rc=$rc) $*  ->  $(grep -o 'ACK:.*' <<<"$out" | head -1)"
    pass=$((pass + 1))
}

run 0 "ACK: PONG"                            ping
run 0 "ACK: PRESS down 150"                  press down
run 0 "ACK: PRESS start 200"                 press enter 200
run 0 "ACK: PRESS down 120"                  press down 120
run 0 "ACK: SEQ down:150 down:150 start:150" seq down down enter
run 0 "ACK: SEQ up:80 down:80"               seq up:80 down:80
run 0 "ACK: BTN 0x020"                       btn 020
run 0 "ACK: BTN 0x000"                       btn 0
run 0 "ACK: CLEAR"                           clear
run 0 "ACK: HID OFF"                         hid off
run 0 "ACK: HID ON"                          hid on
run 0 "ACK: STATUS tx=0x020"                 status
run 0 "ACK: BTN 0x010"                       --verbose raw "BTN 010"
run 1 "FAILED"                               raw BOGUSCMD
run 1 "no ack from the board"                --timeout 1 raw SILENT

# --port must work after the action as well
if out=$("$ESPKEYS" ping --port "$PORT" 2>&1) && grep -qF "ACK: PONG" <<<"$out"; then
    echo "ok   (rc=0) trailing --port"
    pass=$((pass + 1))
else
    echo "FAIL trailing --port"
    fail=$((fail + 1))
fi

# usage / error paths
"$ESPKEYS" --port "$PORT" >/dev/null 2>&1
[ $? -eq 2 ] && { echo "ok   no action -> usage(2)"; pass=$((pass + 1)); } || { echo "FAIL no-action rc"; fail=$((fail + 1)); }
"$ESPKEYS" --port /dev/does-not-exist ping >/dev/null 2>&1
[ $? -eq 1 ] && { echo "ok   bad port -> 1"; pass=$((pass + 1)); } || { echo "FAIL bad-port rc"; fail=$((fail + 1)); }
"$ESPKEYS" --port "$PORT" press >/dev/null 2>&1
[ $? -eq 1 ] && { echo "ok   press without name -> 1"; pass=$((pass + 1)); } || { echo "FAIL press-no-name rc"; fail=$((fail + 1)); }

echo "[test_espkeys] $pass passed, $fail failed"
[ "$fail" -eq 0 ]
