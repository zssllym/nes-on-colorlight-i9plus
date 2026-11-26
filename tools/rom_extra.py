#!/usr/bin/env python3
"""Append the address-width defines that the RTL needs to a generated rom_config.vh.

tools/nes2hex.py emits PRG_SIZE_BYTES / CHR_SIZE_BYTES from the iNES header.
cart_mem needs *power-of-two* address widths, because the cartridge address lines
are mask-mirrored (`{addr[20:14] & prg_mask, addr[13:0]}` in cart.sv) and block RAM
depth must be a power of two.

Note the rounding has to match cart.sv, which derives its masks from the *page
count* rounded up to a power of two (prgrom 3 -> 3'd2 -> 4 banks -> 64 KB).  So a
48 KB PRG needs a 64 KB array, not 48 KB.

Also writes ROM_HEX_FILE, the path the synthesised design will $readmemh.
"""
import re
import sys
from pathlib import Path


def next_pow2(x: int) -> int:
    return 1 if x <= 1 else 1 << (x - 1).bit_length()


def main() -> int:
    if len(sys.argv) != 3:
        print(f"usage: {sys.argv[0]} <romdir> <hex-rel-path>", file=sys.stderr)
        return 2
    romdir = Path(sys.argv[1])
    hex_path = sys.argv[2]
    cfg = romdir / "rom_config.vh"

    text = cfg.read_text()
    prg = int(re.search(r"`define PRG_SIZE_BYTES\s+(\d+)", text).group(1))
    chr_ = int(re.search(r"`define CHR_SIZE_BYTES\s+(\d+)", text).group(1))

    # round to whole pages, then to a power-of-two bank count (see docstring)
    prg_banks = next_pow2(max(1, (prg + 16383) // 16384))
    prg_bytes = prg_banks * 16384
    # A CHR-RAM cartridge (chr == 0) never reads the CHR ROM array; size it to the
    # 8 KB minimum so the address width is still well defined.
    chr_banks = next_pow2(max(1, (chr_ + 8191) // 8192))
    chr_bytes = chr_banks * 8192

    prg_aw = prg_bytes.bit_length() - 1
    chr_aw = chr_bytes.bit_length() - 1

    with cfg.open("a") as f:
        f.write("\n// ---- appended by tools/rom_extra.py --------------------------------\n")
        f.write(f'`define ROM_HEX_FILE "{hex_path}"\n')
        f.write(f"`define ROM_PRG_AW {prg_aw}   // {prg_bytes} bytes\n")
        f.write(f"`define ROM_CHR_AW {chr_aw}   // {chr_bytes} bytes\n")

    total_bram = (prg_bytes + chr_bytes + 2048 + 2048 + 8192) * 8
    print(f"  cart BRAM width : PRG {prg_bytes} B (aw {prg_aw}), "
          f"CHR {chr_bytes} B (aw {chr_aw})")
    print(f"  cart BRAM total : {total_bram / 1024:.1f} Kb "
          f"of 2700 Kb available on xc7a50t")
    if total_bram > 2700 * 1024 * 0.8:
        print("  warning: cartridge alone would use >80 % of the block RAM",
              file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
