#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# espkeys.sh - press FPGA buttons from the PC through the ESP32-S3 USB bridge.
#
# The ESP32-S3 firmware (mcu/esp32s3_usb_bridge) reads USB keyboards/gamepads and
# sends a 4-byte button frame to the FPGA at 60 Hz.  It also accepts ASCII
# commands on its console UART0 - the same FT232R cable the PC uses for the log -
# so anything that can open /dev/ttyUSB0 can "press" a button with no human in
# the loop.  This script is that client: it sends one command, waits for the
# matching "ACK: ..." line and exits non-zero if no ack arrives in time.
#
#   ./tools/espkeys.sh ping
#   ./tools/espkeys.sh press down
#   ./tools/espkeys.sh press enter 200
#   ./tools/espkeys.sh seq down down enter
#   ./tools/espkeys.sh btn 020            # hold DOWN until changed
#   ./tools/espkeys.sh clear
#   ./tools/espkeys.sh status
#   ./tools/espkeys.sh hid off
#   ./tools/espkeys.sh raw "BTN 010"      # any command line, verbatim
#
# Options (before or after the action):
#   --port DEV      serial device (default /dev/ttyUSB0, env ESPKEYS_PORT)
#   --timeout N     seconds to wait for the ACK (default 6, env ESPKEYS_TIMEOUT)
#   --verbose       echo every line received from the board
#   -h | --help
#
# Notes
#  * The board also prints log lines on the same port ("I (8301) bridge: ...").
#    They are discarded; only "ACK:" lines are reported.  If you point something
#    else at the port at the same time (a serial monitor) it will steal bytes
#    from this script - close it first.
#  * A press is stretched by the firmware (HOLD_MS) and the whole command is
#    acknowledged only after the frame has really been sent, so the next command
#    can be issued immediately.
#  * Hold times above ~350 ms hit the FPGA menu's auto-repeat (by design): use
#    `press` for one menu step, `btn`/`clear` for scrolling.
#  * Needs nothing but bash + coreutils (stty, printf); no python, no packages.
# -----------------------------------------------------------------------------
set -uo pipefail

PORT="${ESPKEYS_PORT:-/dev/ttyUSB0}"
TIMEOUT="${ESPKEYS_TIMEOUT:-6}"
VERBOSE=0

die() { printf '[espkeys] error: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'USAGE'
espkeys.sh - press FPGA buttons from the PC through the ESP32-S3 bridge

  ./tools/espkeys.sh <action> [args] [--port DEV] [--timeout N] [--verbose]

actions:
  ping                 link check; the board answers PONG
  press <name> [ms]    press and release (default 150 ms)
  seq <name>[:ms] ...  sequence with a 150 ms gap between steps
  btn <hex12>          hold a 12-bit button vector until changed
  clear                release everything
  status               current vector + the last 4 frames forwarded
  hid on|off           enable/disable the USB-HID input path
  raw "<command>"      send one raw command line

buttons: up down left right a b select start   (enter = start; y x l r too)

examples:
  ./tools/espkeys.sh ping
  ./tools/espkeys.sh press down
  ./tools/espkeys.sh press enter 200
  ./tools/espkeys.sh seq down down enter
  ./tools/espkeys.sh btn 020        # hold DOWN, then:
  ./tools/espkeys.sh clear

env: ESPKEYS_PORT (default /dev/ttyUSB0), ESPKEYS_TIMEOUT (default 6 s)
USAGE
    exit "${1:-0}"
}

# ---- options (accepted anywhere on the command line) ------------------------
ARGS=()
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help)    usage 0 ;;
        -p|--port)    [ $# -ge 2 ] || die "--port needs a value"; PORT="$2"; shift 2 ;;
        -t|--timeout) [ $# -ge 2 ] || die "--timeout needs a value"; TIMEOUT="$2"; shift 2 ;;
        -v|--verbose) VERBOSE=1; shift ;;
        --)           shift; while [ $# -gt 0 ]; do ARGS+=("$1"); shift; done ;;
        -*)           die "unknown option '$1' (try --help)" ;;
        *)            ARGS+=("$1"); shift ;;
    esac
done

[ "${#ARGS[@]}" -ge 1 ] || usage 2
case "$TIMEOUT" in ''|*[!0-9]*) die "--timeout must be a whole number of seconds" ;; esac
[ "$TIMEOUT" -gt 0 ] || die "--timeout must be > 0"

ACTION="${ARGS[0]}"
set -- "${ARGS[@]:1}"

# ---- action -> one command line for the firmware ---------------------------
case "$ACTION" in
    ping)   CMD="PING" ;;
    clear)  CMD="CLEAR" ;;
    status) CMD="STATUS" ;;
    press)
        [ $# -ge 1 ] || die "press needs a button name (up down left right a b select start enter)"
        BTN="$1"; shift
        MS="${1:-150}"
        [ $# -le 1 ] || die "press takes at most <name> [ms]"
        CMD="PRESS $BTN $MS"
        ;;
    btn)
        [ $# -eq 1 ] || die "btn needs exactly one 12-bit hex value, e.g. btn 020"
        CMD="BTN $1"
        ;;
    seq)
        [ $# -ge 1 ] || die "seq needs at least one step, e.g. seq down down enter"
        CMD="SEQ $*"
        ;;
    hid)
        [ $# -eq 1 ] || die "hid needs ON or OFF"
        case "$1" in
            on|ON|On|1|true)   CMD="HID ON"  ;;
            off|OFF|Off|0|false) CMD="HID OFF" ;;
            *) die "hid: expected ON or OFF, got '$1'" ;;
        esac
        ;;
    raw)
        [ $# -ge 1 ] || die "raw needs a command line, e.g. raw 'BTN 010'"
        CMD="$*"
        ;;
    *) die "unknown action '$ACTION' (try --help)" ;;
esac

[ -e "$PORT" ] || die "no such port '$PORT' (is the board plugged in?)"

# 8N1, no echo, no flow control, and above all *don't let the port touch the
# board's reset pin*: clocal ignores modem control and -hupcl stops the driver
# from dropping DTR/RTS when this script closes the port (a DTR/RTS edge is what
# esptool uses to reset the ESP32 - we never want that from a key press).
stty -F "$PORT" 115200 raw -echo -echoe -echok -echoctl -echoke \
     -crtscts -ixon -ixoff clocal -hupcl \
    || die "cannot configure $PORT (the user must be in the dialout/plugdev group, or a udev rule is missing)"

exec 3<>"$PORT" || die "cannot open $PORT"

# Discard everything already queued (log spam, an ACK from a previous run), so
# the first ACK seen below is definitely the answer to *this* command.
drain() {
    local line
    while IFS= read -r -t 0.05 -u 3 line; do
        [ "$VERBOSE" = 1 ] && printf '[espkeys]   (drop) %s\n' "$line"
    done
    return 0
}

drain
printf '%s\n' "$CMD" >&3 || die "write to $PORT failed"

printf '[espkeys] > %s  (%s @ 115200)\n' "$CMD" "$PORT"

ACK=""
LINE=""
START_MS=$(($(date +%s%3N)))
while :; do
    LEFT_MS=$(( START_MS + TIMEOUT * 1000 - $(date +%s%3N) ))
    [ "$LEFT_MS" -gt 0 ] || break

    if IFS= read -r -t 1 -u 3 LINE; then
        LINE="${LINE%$'\r'}"
        [ "$VERBOSE" = 1 ] && printf '[espkeys]   %s\n' "$LINE"
        case "$LINE" in
            *ACK:*)
                # Tolerate a log line that got spliced in front of the reply.
                ACK="${LINE##*ACK:}"
                ACK="${ACK# }"
                break
                ;;
        esac
    fi
done

exec 3>&-

if [ -z "$ACK" ]; then
    printf '[espkeys] error: no ack from the board within %ss (sent "%s" to %s)\n' \
           "$TIMEOUT" "$CMD" "$PORT" >&2
    printf '[espkeys] hint: is the new firmware flashed (cd mcu/esp32s3_usb_bridge && ./build.sh flash)?\n' >&2
    printf '[espkeys] hint: is a serial monitor holding the port open?\n' >&2
    exit 1
fi

printf '[espkeys] < ACK: %s\n' "$ACK"

case "$ACK" in
    ERR*)
        printf '[espkeys] FAILED: the board rejected the command: %s\n' "$ACK" >&2
        exit 1
        ;;
esac

exit 0
