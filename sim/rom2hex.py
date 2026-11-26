#!/usr/bin/env python3
"""Convert an iNES (.nes) file into the one-byte-per-line hex dump format that
the sim harness' $readmemh-based ROM feeder expects.

    hexdump -ve '1/1 "%02x\\n"' game.nes > game.nes.hex    # equivalent one-liner

Usage:
    rom2hex.py <input.nes> <output.hex>

Side effects:
  * writes <output.hex>      - one byte per line, 2 lowercase hex digits ("%02x")
  * writes <output.hex>.size - the number of bytes in the dump; the Makefile
                               feeds this to Verilator as -DINES_BYTES=<n>
                               (this is the INES_SIZE that game_data.v used to
                               hard-code by hand)
  * prints a one line summary (header, mapper, PRG/CHR sizes)

Notes for the ROM feeder / GameLoader:
  * The dump length must match -DINES_BYTES exactly, otherwise the loader streams
    garbage or truncates the image.
  * Only iNES 1.0 / NES 2.0 images are supported (magic "NES\\x1a").
"""

import sys
import os


def main() -> int:
    if len(sys.argv) != 3:
        sys.stderr.write(__doc__)
        return 2
    src, dst = sys.argv[1], sys.argv[2]

    try:
        data = open(src, "rb").read()
    except OSError as e:
        sys.stderr.write(f"rom2hex: cannot read {src}: {e}\n")
        return 1

    if len(data) < 16 or data[0:4] != b"NES\x1a":
        sys.stderr.write(f"rom2hex: {src}: not an iNES file (bad magic)\n")
        return 1

    prg = data[4] * 16384
    chr_ = data[5] * 8192
    flags6 = data[6]
    flags7 = data[7]
    mapper = (flags7 & 0xF0) | (flags6 >> 4)
    nes20 = (flags7 & 0x0C) == 0x08
    if (flags6 & 0x04) == 0x04:
        sys.stderr.write("rom2hex: warning: ROM has a 512 byte trainer, "
                         "GameLoader does not skip it\n")

    with open(dst, "w") as f:
        f.write("\n".join(f"{b:02x}" for b in data))
        f.write("\n")

    # +1 because the dump has one byte per line and we wrote a trailing newline;
    # the byte count is simply len(data).
    with open(dst + ".size", "w") as f:
        f.write(f"{len(data)}\n")

    print(f"rom2hex: {src} -> {dst}")
    print(f"  bytes      : {len(data)}   (verilator -DINES_BYTES={len(data)})")
    print(f"  header     : PRG={data[4]}x16K CHR={data[5]}x8K "
          f"{'NES2.0' if nes20 else 'iNES1.0'} mapper={mapper} "
          f"mirroring={'vertical' if flags6 & 1 else 'horizontal'}")
    print(f"  body       : PRG {prg} B, CHR {chr_} B, "
          f"{'CHR RAM (no CHR ROM)' if chr_ == 0 else 'CHR ROM'}")
    if len(data) < 16 + prg + chr_:
        sys.stderr.write("rom2hex: warning: file is shorter than the header claims\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
