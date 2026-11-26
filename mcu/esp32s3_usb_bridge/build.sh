#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# NixOS-friendly build/flash helper for the ESP32-S3 input bridge.
#
# ESP-IDF is not in nixpkgs, so this uses the official install under ~/esp plus
# nix-ld (which lets the prebuilt xtensa/riscv toolchains run on NixOS).
#
# One-time setup (already done on this machine):
#   mkdir -p ~/esp && cd ~/esp
#   git clone --depth 1 -b release/v5.4 --recursive --shallow-submodules \
#       https://github.com/espressif/esp-idf.git
#   cd esp-idf
#   # ESP-IDF 5.4 needs Python <= 3.12; nix's `python3` is 3.14, so pin 3.12
#   nix shell nixpkgs#python312 -c ./install.sh esp32s3
#   # the bundled openocd binary needs libusb; give it nix's copy so the
#   # post-install check (and hence `idf_tools.py export`) passes.  openocd itself
#   # is never used here - flashing goes through esptool.
#   export LD_LIBRARY_PATH=$(nix eval --raw nixpkgs#libusb1)/lib:...
#   nix shell nixpkgs#python312 -c ./tools/idf_tools.py install-python-env
#
# Usage:
#   ./build.sh                  # build
#   ./build.sh flash            # build + flash (auto port detect)
#   ./build.sh flash monitor    # ... and open the serial monitor
#   PORT=/dev/ttyUSB0 ./build.sh flash
#   ./build.sh menuconfig
#
# Ports on this machine:
#   /dev/ttyUSB0  COM port (FTDI)  -> power + console + flashing
#   /dev/ttyACM0/1 CH347F JTAG probe (FPGA board, unrelated)
#   The S3 native USB port is NOT a serial port while the firmware runs as a USB
#   host, so flashing must go through the COM port.  This board has no working
#   soft-reset: hold BOOT, tap RESET, release BOOT, then run this script.
# -----------------------------------------------------------------------------
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IDF_DIR="${IDF_DIR:-$HOME/esp/esp-idf}"
PORT="${PORT:-}"
ARGS="${*:-build}"

if [ ! -f "$IDF_DIR/export.sh" ]; then
    echo "error: ESP-IDF not found at $IDF_DIR (see the header of this script)" >&2
    exit 1
fi

PORT_ARGS=()
[ -n "$PORT" ] && PORT_ARGS=(-p "$PORT")

# openocd shipped with ESP-IDF is linked against a system libusb; nix-ld handles
# the ELF interpreter but not missing libraries, so point LD_LIBRARY_PATH at the
# nix copies.  Only needed for the tool-version check that export.sh runs.
if command -v nix >/dev/null 2>&1; then
    for p in libusb1 libftdi1 libudev-zero; do
        d=$(nix eval --raw "nixpkgs#$p.outPath" 2>/dev/null || true)
        [ -n "$d" ] && export LD_LIBRARY_PATH="$d/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
    done
fi

exec nix shell nixpkgs#cmake nixpkgs#ninja nixpkgs#python312 nixpkgs#git \
     nixpkgs#esptool -c bash -c '
    set -e
    . "'"$IDF_DIR"'/export.sh" > /dev/null 2>&1
    cd "'"$HERE"'"
    idf.py '"${PORT_ARGS[*]:-}"' '"$ARGS"'
'
