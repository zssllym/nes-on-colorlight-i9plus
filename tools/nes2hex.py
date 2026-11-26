#!/usr/bin/env python3
"""Convert an iNES 1.0 / NES 2.0 ``.nes`` ROM into the memory image that the
FPGA loader wants.

Usage
-----
    python3 tools/nes2hex.py <game.nes> <outdir>

Outputs, written into ``<outdir>`` (created if needed):

``game.hex``
    The **entire** ``.nes`` file, one byte per line, lowercase 2-digit hex,
    ending with a newline.  This is the file fed to ``$readmemh``: the loader
    therefore sees the 16-byte iNES header as bytes 0..15, exactly like the
    original file.

``rom_config.vh``
    `` `define ``s for the RTL.  The required ones are ``ROM_TOTAL_BYTES``,
    ``PRG_KB``, ``CHR_KB``, ``MAPPER``, ``MIRRORING``, ``HAS_BATTERY``,
    ``PRG_SIZE_BYTES``, ``CHR_SIZE_BYTES``.  In addition the header documents
    the exact byte-stream layout of ``game.hex`` (header / trainer / PRG / CHR
    offsets, trailing garbage, ``TRANSFORMS`` bitmask) so the loader can make
    the stream it walks match what the iNES header claims.

``rom_info.json``
    Machine-readable version of everything that was found, including the list
    of warnings.

The script never fails on a *valid* NES image: it only rejects input that is
not an iNES/NES 2.0 file at all (bad magic, file shorter than a header, ...).
Everything suspicious (trainer, CHR-RAM, unusual mapper, extended NES 2.0
sizes, truncated / over-long files) is reported as a warning on stderr and in
``rom_info.json``.

Pure Python 3 standard library; no third-party modules.
"""

from __future__ import annotations

import json
import os
import sys

# --------------------------------------------------------------------------
# constants
# --------------------------------------------------------------------------

MAGIC = b"NES\x1a"
HEADER_LEN = 16
TRAINER_LEN = 512

# TRANSFORMS bitmask -- this is the contract with the RTL loader.  The bits
# describe what has to be done to the *verbatim* byte stream in game.hex so
# that the PRG/CHR offsets match the iNES header.
T_TRAINER = 0x1   # 512-byte trainer between header and PRG -> skip it
T_TRAILING = 0x2  # bytes past the declared PRG+CHR -> ignore them
T_CHR_RAM = 0x4   # no CHR-ROM bytes (CHR_SIZE_BYTES == 0)
T_TRUNCATED = 0x8  # file shorter than the header claims

# Mappers that emulator/FPGA cores commonly implement.  Anything else is
# reported as "unusual" (a warning only -- the file is still converted).
COMMON_MAPPERS = frozenset({
    0, 1, 2, 3, 4, 5, 7, 9, 10, 11, 13, 15, 16, 18, 19, 21, 22, 23, 24, 25,
    26, 32, 33, 34, 41, 42, 43, 46, 47, 48, 49, 57, 58, 60, 61, 62, 64, 65,
    66, 67, 69, 70, 71, 72, 73, 75, 76, 77, 78, 79, 80, 82, 85, 86, 87, 88,
    89, 92, 93, 94, 95, 96, 97, 99, 101, 105, 107, 108, 111, 112, 113, 114,
    115, 117, 118, 119, 120, 121, 125, 132, 133, 134, 136, 137, 138, 139,
    140, 141, 142, 143, 144, 145, 146, 147, 148, 149, 150, 151, 152, 153,
    154, 155, 156, 157, 158, 159, 162, 163, 164, 165, 166, 167, 168, 169,
    170, 171, 172, 173, 174, 175, 176, 177, 178, 179, 180, 181, 182, 183,
    184, 185, 186, 187, 188, 189, 190, 191, 192, 193, 194, 195, 196, 197,
    198, 199, 200, 201, 202, 203, 204, 205, 206, 207, 208, 209, 210, 211,
    212, 213, 214, 215, 216, 217, 218, 219, 220, 221, 222, 223, 224, 225,
})

# Console types from flags7 bits 1:0.
CONSOLE_NAMES = {0: "NES/Famicom", 1: "Vs. System", 2: "PlayChoice-10",
                 3: "Extended console"}

# CPU/PPU timing from NES 2.0 byte 12 bits 1:0.
TIMING_NAMES = {0: "NTSC (RP2C02)", 1: "PAL (RP2C07)",
                2: "multiple region", 3: "Dendy (UA6538)"}


class NesError(Exception):
    """Fatal problem: the input is not a usable iNES/NES 2.0 image."""


# --------------------------------------------------------------------------
# header parsing
# --------------------------------------------------------------------------

def _exp_mult_size(lsb: int, kind: str, warnings: list) -> int:
    """NES 2.0 exponent-multiplier ROM size notation.

    byte 9 nibble == $F selects it.  The 12-bit field is
    ``0xF00 | byte4`` (PRG) or ``0xF00 | byte5`` (CHR) laid out as
    ``1111 EEEE EEMM``: E is the 6-bit exponent, MM*2+1 the multiplier, i.e.
    size = 2**E * (MM*2+1) bytes.  (nesdev.org/wiki/NES_2.0, "PRG-ROM Area".)
    """
    exponent = (lsb >> 2) & 0x3F
    multiplier = (lsb & 0x3) * 2 + 1
    size = (1 << exponent) * multiplier
    page = 16384 if kind == "PRG" else 8192
    warnings.append(
        "%s-ROM size uses the NES 2.0 exponent-multiplier notation "
        "(exponent=%d, multiplier=%d -> %d bytes, not a multiple of %d); "
        "the %s_KB / page-count defines are rounded" %
        (kind, exponent, multiplier, size, page, kind))
    return size


def _rom_size(lsb: int, msb_nibble: int, kind: str, warnings: list):
    """Return (bytes, pages, exp_mult_used) for one of PRG/CHR."""
    page = 16384 if kind == "PRG" else 8192
    if msb_nibble == 0xF:
        size = _exp_mult_size(lsb, kind, warnings)
        return size, size // page, True
    pages = (lsb & 0xFF) | ((msb_nibble & 0x0F) << 8)
    return pages * page, pages, False


def parse_rom(raw: bytes):
    """Parse the iNES/NES 2.0 header and validate the file length.

    Returns a dict with everything worth knowing about the image.
    Raises NesError if the input cannot be a NES ROM.
    """
    warnings = []          # list of human-readable warning strings

    if len(raw) == 0:
        raise NesError("input file is empty")
    if len(raw) < HEADER_LEN:
        raise NesError(
            "input is only %d byte(s); an iNES/NES 2.0 header alone is 16 "
            "bytes, so this is not a NES ROM" % len(raw))
    if raw[0:4] != MAGIC:
        found = " ".join("%02x" % b for b in raw[0:4])
        raise NesError(
            "not an iNES/NES 2.0 ROM: expected magic 'NES\\x1a' "
            "(4e 45 53 1a) at offset 0, found %s" % found)

    b = raw
    prg_lsb = b[4]
    chr_lsb = b[5]
    flags6 = b[6]
    flags7 = b[7]

    # ---- NES 2.0 detection: flags7 bits 3:2 == 0b10 ----------------------
    nes2 = (flags7 & 0x0C) == 0x08
    if not nes2 and (b[7] & 0x0C) == 0x0C:
        warnings.append(
            "flags7 bits 3:2 are 0b11 (reserved); treating the image as "
            "iNES 1.0")

    # ---- mapper ---------------------------------------------------------
    mapper_lo = flags6 >> 4
    mapper_hi = flags7 & 0xF0
    mapper = mapper_hi | mapper_lo
    submapper = 0
    mapper_msb = 0
    if nes2:
        mapper_msb = b[8] & 0x0F
        submapper = (b[8] >> 4) & 0x0F
        mapper = (mapper_msb << 8) | mapper_hi | mapper_lo

    # ---- PRG / CHR sizes ------------------------------------------------
    if nes2:
        prg_msb = b[9] & 0x0F
        chr_msb = (b[9] >> 4) & 0x0F
        if prg_msb or chr_msb:
            warnings.append(
                "NES 2.0 extended size fields are in use "
                "(byte 9 = 0x%02x: PRG MSB=%d, CHR MSB=%d)" %
                (b[9], prg_msb, chr_msb))
    else:
        prg_msb = 0
        chr_msb = 0
    prg_bytes, prg_pages, prg_exp = _rom_size(prg_lsb, prg_msb, "PRG",
                                              warnings)
    chr_bytes, chr_pages, chr_exp = _rom_size(chr_lsb, chr_msb, "CHR",
                                              warnings)

    # ---- flags ----------------------------------------------------------
    mirroring = flags6 & 0x01          # 0 = horizontal, 1 = vertical
    has_battery = 1 if (flags6 & 0x02) else 0
    trainer_flag = 1 if (flags6 & 0x04) else 0
    four_screen = 1 if (flags6 & 0x08) else 0
    console_type = flags7 & 0x03
    vs_ppu = (b[13] & 0x0F) if console_type == 1 else None
    vs_hw = ((b[13] >> 4) & 0x0F) if console_type == 1 else None
    timing = b[12] & 0x03 if nes2 else None
    misc_roms = (b[14] & 0x03) if nes2 else 0

    # ---- byte-stream layout ---------------------------------------------
    # The trainer is 512 bytes that follow the header.  The declared flag is
    # normally right, but there are two common corruptions worth diagnosing:
    #   * flag set, yet the file has no room for it  -> no trainer in practice
    #   * flag clear, yet the file is exactly 512 bytes longer than the
    #     declared PRG+CHR -> an undeclared trainer
    file_len = len(raw)
    declared_trainer = TRAINER_LEN if trainer_flag else 0
    no_trainer_total = HEADER_LEN + prg_bytes + chr_bytes
    with_trainer_total = no_trainer_total + TRAINER_LEN

    trainer_bytes = declared_trainer
    transform = 0
    if trainer_flag:
        if file_len == no_trainer_total:
            trainer_bytes = 0
            warnings.append(
                "header claims a 512-byte trainer but the file is exactly "
                "16+PRG+CHR = %d bytes long with no room for one; assuming "
                "no trainer" % no_trainer_total)
        elif file_len >= with_trainer_total:
            trainer_bytes = TRAINER_LEN
            warnings.append(
                "512-byte trainer present at offset 16 (iNES flags6 bit 2 "
                "set); PRG-ROM starts at byte %d, not 16" %
                (HEADER_LEN + TRAINER_LEN))
    else:
        if file_len == with_trainer_total:
            trainer_bytes = TRAINER_LEN
            warnings.append(
                "file is exactly 512 bytes longer than the header claims and "
                "the trainer flag is clear; this looks like an *undeclared* "
                "512-byte trainer -- treating the 512 bytes at offset 16 as "
                "a trainer (set flags6 bit 2 in the ROM to make this "
                "explicit)")
        elif file_len == no_trainer_total:
            trainer_bytes = 0
        else:
            trainer_bytes = 0

    if trainer_bytes:
        transform |= T_TRAINER

    expected = HEADER_LEN + trainer_bytes + prg_bytes + chr_bytes
    delta = file_len - expected

    truncated = delta < 0
    trailing = max(delta, 0)
    if truncated:
        transform |= T_TRUNCATED
        warnings.append(
            "truncated file: header implies %d bytes (%d header + %d trainer "
            "+ %d PRG + %d CHR) but the file is only %d bytes -- %d bytes "
            "missing (the loader will read past the end of game.hex)" %
            (expected, HEADER_LEN, trainer_bytes, prg_bytes, chr_bytes,
             file_len, -delta))
    elif trailing:
        transform |= T_TRAILING
        warnings.append(
            "%d trailing byte(s) after the declared PRG+CHR data (header "
            "implies %d bytes, file has %d); the loader must stop after the "
            "declared ROM data" % (trailing, expected, file_len))
    if chr_bytes == 0:
        transform |= T_CHR_RAM
        warnings.append(
            "CHR-ROM size is 0: the cartridge uses CHR-RAM (the core must "
            "provide 8 KiB of writable pattern memory; nothing is loaded)")
    if prg_bytes == 0:
        warnings.append("PRG-ROM size is 0: the header declares no program "
                        "ROM at all")
    if mirroring and four_screen:
        warnings.append(
            "four-screen nametable layout is set (flags6 bit 3); MIRRORING "
            "only reflects the hard-wired bit 0 -- mappers that emulate "
            "four-screen ignore it")
    if has_battery:
        warnings.append("cartridge declares battery-backed save RAM "
                        "(HAS_BATTERY=1)")
    if mapper not in COMMON_MAPPERS:
        warnings.append(
            "mapper %d is not in the common/well-supported mapper list; the "
            "core may run this ROM incorrectly" % mapper)
    if mapper > 0xFF:
        warnings.append("mapper number %d needs the NES 2.0 mapper MSB "
                        "(byte 8); iNES 1.0 loaders will see mapper %d" %
                        (mapper, mapper & 0xFF))
    if console_type:
        warnings.append("console type is %s instead of a plain NES; the ROM "
                        "is unlikely to run on this core" %
                        CONSOLE_NAMES.get(console_type, str(console_type)))
    if nes2 and misc_roms:
        warnings.append("%d miscellaneous ROM(s) follow the CHR-ROM data; "
                        "they are counted as trailing bytes here" % misc_roms)
    if not nes2 and any(b[9:16]):
        warnings.append(
            "iNES 1.0 header has non-zero bytes 9..15 (a 'dirty' header); "
            "the mapper is still taken from flags6/flags7 as the FPGA loader "
            "does")
    if prg_exp or chr_exp:
        warnings.append("exponent-multiplier ROM sizes are rare; double-check "
                        "the PRG/CHR byte counts against the actual file")

    # Page counts / KB values used by the .vh.  For exponent-multiplier sizes
    # these are rounded down (already warned about above).
    prg_16k_pages = prg_pages
    chr_8k_pages = chr_pages

    info = {
        "format": "NES 2.0" if nes2 else "iNES 1.0",
        "is_nes2": nes2,
        "header": {
            "magic": "NES\\x1a",
            "bytes_4_15": " ".join("%02x" % x for x in b[4:16]),
            "prg_lsb": prg_lsb,
            "chr_lsb": chr_lsb,
            "flags6": flags6,
            "flags7": flags7,
            "byte8": b[8] if nes2 else None,
            "byte9": b[9] if nes2 else None,
            "byte10": b[10] if nes2 else None,
            "byte11": b[11] if nes2 else None,
            "byte12": b[12] if nes2 else None,
            "byte13": b[13] if nes2 else None,
            "byte14": b[14] if nes2 else None,
            "byte15": b[15] if nes2 else None,
        },
        "mapper": mapper,
        "submapper": submapper,
        "mirroring": mirroring,
        "mirroring_name": "vertical" if mirroring else "horizontal",
        "four_screen": bool(four_screen),
        "battery": bool(has_battery),
        "trainer": bool(trainer_bytes),
        "prg_16k_pages": prg_16k_pages,
        "chr_8k_pages": chr_8k_pages,
        "prg_size_bytes": prg_bytes,
        "chr_size_bytes": chr_bytes,
        "prg_kb": (prg_bytes + 1023) // 1024,
        "chr_kb": (chr_bytes + 1023) // 1024,
        "file_size_bytes": file_len,
        "header_bytes": HEADER_LEN,
        "trainer_bytes": trainer_bytes,
        "prg_start_offset": HEADER_LEN + trainer_bytes,
        "chr_start_offset": HEADER_LEN + trainer_bytes + prg_bytes,
        "header_declared_bytes": expected,
        "trailing_bytes": trailing,
        "truncated": truncated,
        "transforms": transform,
        "console_type": console_type,
        "console_name": CONSOLE_NAMES.get(console_type, "unknown"),
        "timing": TIMING_NAMES.get(timing) if timing is not None else None,
        "vs_ppu": vs_ppu,
        "vs_hardware": vs_hw,
        "misc_roms": misc_roms,
        "warnings": warnings,
        "file": None,          # filled in by main()
    }
    return info


# --------------------------------------------------------------------------
# reporting
# --------------------------------------------------------------------------

def _yn(value) -> str:
    return "yes" if value else "no"


def render_table(info, path: str) -> str:
    """Human-readable summary table (stdout)."""
    total = info["file_size_bytes"]
    lines = []
    lines.append("")
    lines.append("NES ROM : %s" % path)
    lines.append("-" * 66)
    rows = [
        ("format", "%s (16-byte header)" % info["format"]),
        ("file size", "%d bytes" % total),
        ("PRG-ROM", "%d bytes (%d x 16 KiB = %d KiB)" %
         (info["prg_size_bytes"], info["prg_16k_pages"], info["prg_kb"])),
        ("CHR-ROM", "%d bytes (%d x 8 KiB = %d KiB)%s" %
         (info["chr_size_bytes"], info["chr_8k_pages"], info["chr_kb"],
          "  [CHR-RAM]" if info["chr_size_bytes"] == 0 else "")),
        ("trainer", "%s%s" % (_yn(info["trainer"]),
                              " (%d bytes at offset 16)" %
                              info["trainer_bytes"]
                              if info["trainer"] else "")),
        ("mapper", "%d  (submapper %d)" %
         (info["mapper"], info["submapper"])),
        ("mirroring", "%s (flags6 bit0 = %d)%s" %
         (info["mirroring_name"], info["mirroring"],
          ", FOUR-SCREEN" if info["four_screen"] else "")),
        ("battery", _yn(info["battery"])),
        ("console", info["console_name"]),
        ("header layout", "PRG @ %d, CHR @ %d, %d bytes declared" %
         (info["prg_start_offset"], info["chr_start_offset"],
          info["header_declared_bytes"])),
        ("size check", "OK (exact match)" if not info["truncated"] and
         not info["trailing_bytes"] else
         ("TRUNCATED by %d bytes" %
          (info["header_declared_bytes"] - total) if info["truncated"] else
          "%d trailing bytes" % info["trailing_bytes"])),
        ("TRANSFORMS", "0x%x (%s)" % (info["transforms"],
                                      _transforms_text(info["transforms"]))),
        ("warnings", str(len(info["warnings"]))),
    ]
    if info["is_nes2"] and info.get("timing"):
        rows.insert(8, ("timing", info["timing"]))
    width = max(len(k) for k, _ in rows)
    for key, value in rows:
        lines.append("  %-*s : %s" % (width, key, value))
    lines.append("-" * 66)
    return "\n".join(lines)


def _transforms_text(mask: int) -> str:
    names = []
    if mask & T_TRAINER:
        names.append("trainer")
    if mask & T_TRAILING:
        names.append("trailing-garbage")
    if mask & T_CHR_RAM:
        names.append("chr-ram")
    if mask & T_TRUNCATED:
        names.append("truncated")
    return ", ".join(names) if names else "none"


# --------------------------------------------------------------------------
# output writers
# --------------------------------------------------------------------------

def hex_bytes(raw: bytes) -> str:
    """One lowercase 2-digit hex byte per line, terminated by a newline."""
    return "\n".join("%02x" % byte for byte in raw) + "\n"


def render_rom_config(info, path: str) -> str:
    total = info["file_size_bytes"]
    prg = info["prg_size_bytes"]
    chr_size = info["chr_size_bytes"]
    trainer = info["trainer_bytes"]
    prg_start = info["prg_start_offset"]
    chr_start = info["chr_start_offset"]
    declared = info["header_declared_bytes"]
    trailing = info["trailing_bytes"]
    mask = info["transforms"]

    out = []
    out.append("// ---------------------------------------------------------------------------")
    out.append("// rom_config.vh -- generated by tools/nes2hex.py for %s" %
               os.path.basename(path))
    out.append("//")
    out.append("// Do not edit; re-run the generator instead:")
    out.append("//   python3 tools/nes2hex.py %s <outdir>" %
               os.path.basename(path))
    out.append("//")
    out.append("//   format : %s" % info["format"])
    out.append("//   mapper : %d (submapper %d)" % (info["mapper"],
                                                    info["submapper"]))
    out.append("//   PRG    : %d bytes, CHR: %d bytes, battery: %d, "
               "mirroring: %d" % (prg, chr_size, 1 if info["battery"] else 0,
                                  info["mirroring"]))
    if info["warnings"]:
        out.append("//")
        out.append("// WARNING: the generator reported %d warning(s); see "
                   "rom_info.json" % len(info["warnings"]))
    out.append("// ---------------------------------------------------------------------------")
    out.append("`ifndef ROM_CONFIG_VH")
    out.append("`define ROM_CONFIG_VH 1")
    out.append("")
    out.append("// ---- values required by the loader / NES core ------------------------")
    out.append("`define ROM_TOTAL_BYTES %d" % total)
    out.append("`define PRG_KB %d" % info["prg_kb"])
    out.append("`define CHR_KB %d" % info["chr_kb"])
    out.append("`define MAPPER %d" % info["mapper"])
    out.append("`define MIRRORING %d" % info["mirroring"])
    out.append("`define HAS_BATTERY %d" % (1 if info["battery"] else 0))
    out.append("`define PRG_SIZE_BYTES %d" % prg)
    out.append("`define CHR_SIZE_BYTES %d" % chr_size)
    out.append("")
    out.append("// ---- extra header information -----------------------------------------")
    out.append("`define ROM_HEADER_BYTES %d" % HEADER_LEN)
    out.append("`define PRG_16K_PAGES %d" % info["prg_16k_pages"])
    out.append("`define CHR_8K_PAGES %d" % info["chr_8k_pages"])
    out.append("`define NES2_HEADER %d" % (1 if info["is_nes2"] else 0))
    out.append("`define SUBMAPPER %d" % info["submapper"])
    out.append("`define FOUR_SCREEN %d" % (1 if info["four_screen"] else 0))
    out.append("")
    out.append("// ---- byte-stream layout of game.hex -----------------------------------")
    out.append("// game.hex holds the verbatim .nes file, so:")

    def _span(lo, hi, note):
        out.append("//   %-26s %s" % ("bytes [%d .. %d)" % (lo, hi), note))

    _span(0, HEADER_LEN, "iNES header")
    if trainer:
        _span(HEADER_LEN, prg_start, "trainer (TRAINER_BYTES)")
    else:
        out.append("//   (no trainer area)")
    if prg:
        _span(prg_start, chr_start, "PRG-ROM (PRG_SIZE_BYTES)")
    else:
        out.append("//   (no PRG-ROM area)")
    if chr_size:
        _span(chr_start, chr_start + chr_size, "CHR-ROM (CHR_SIZE_BYTES)")
    else:
        out.append("//   (no CHR-ROM area: the core supplies CHR-RAM)")
    if trailing:
        _span(declared, total, "%d trailing bytes (ignore)" % trailing)
    out.append("//")
    out.append("// TRAINER_BYTES        : 512-byte trainer between header and PRG")
    out.append("// PRG_START_OFFSET     : == ROM_HEADER_BYTES + TRAINER_BYTES")
    out.append("// CHR_START_OFFSET     : == PRG_START_OFFSET + PRG_SIZE_BYTES")
    out.append("// HEADER_DECLARED_BYTES: 16 + trainer + PRG + CHR as claimed by the header")
    out.append("// TRAILING_BYTES       : extra bytes in game.hex past the declared data")
    out.append("// TRANSFORMS           : bitmask of byte-stream quirks the loader must")
    out.append("//                        account for; 0 means 'verbatim, nothing to do':")
    out.append("//   0x1 TRAINER_PRESENT   skip TRAINER_BYTES before treating data as PRG")
    out.append("//   0x2 TRAILING_GARBAGE  ignore everything past HEADER_DECLARED_BYTES")
    out.append("//   0x4 CHR_RAM           CHR_SIZE_BYTES == 0, the core supplies CHR-RAM")
    out.append("//   0x8 TRUNCATED         file is shorter than HEADER_DECLARED_BYTES")
    out.append("`define TRAINER_BYTES %d" % trainer)
    out.append("`define PRG_START_OFFSET %d" % prg_start)
    out.append("`define CHR_START_OFFSET %d" % chr_start)
    out.append("`define HEADER_DECLARED_BYTES %d" % declared)
    out.append("`define TRAILING_BYTES %d" % trailing)
    out.append("`define TRANSFORMS %d" % mask)
    out.append("`define ROM_HAS_TRAINER %d" % (1 if trainer else 0))
    out.append("`define ROM_TRUNCATED %d" % (1 if info["truncated"] else 0))
    out.append("")
    out.append("`endif // ROM_CONFIG_VH")
    out.append("")
    return "\n".join(out)


def _atomic_write(path: str, text: str) -> None:
    """Write ``text`` to ``path`` via a temporary file + rename.

    Keeps a previously generated file intact if the disk fills up or the
    process is interrupted.
    """
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="ascii", newline="\n") as handle:
        handle.write(text)
    os.replace(tmp, path)


# --------------------------------------------------------------------------
# main
# --------------------------------------------------------------------------

USAGE = "usage: nes2hex.py <game.nes> <outdir>"


def main(argv) -> int:
    if len(argv) != 3 or argv[1] in ("-h", "--help"):
        if len(argv) == 2 and argv[1] in ("-h", "--help"):
            print(__doc__.strip())
            return 0
        print(USAGE, file=sys.stderr)
        return 2

    src, outdir = argv[1], argv[2]

    try:
        with open(src, "rb") as handle:
            raw = handle.read()
    except OSError as exc:
        print("nes2hex: error: cannot read %r: %s" % (src, exc),
              file=sys.stderr)
        return 1

    try:
        info = parse_rom(raw)
    except NesError as exc:
        print("nes2hex: error: %s: %s" % (src, exc), file=sys.stderr)
        return 1

    info["file"] = os.path.basename(src)

    # ---- warnings go to stderr so stdout stays a clean summary -----------
    for warning in info["warnings"]:
        print("nes2hex: warning: %s" % warning, file=sys.stderr)

    # ---- write the outputs ----------------------------------------------
    try:
        if os.path.exists(outdir) and not os.path.isdir(outdir):
            raise NesError("output path %r exists and is not a directory" %
                           outdir)
        os.makedirs(outdir, exist_ok=True)
        hex_path = os.path.join(outdir, "game.hex")
        vh_path = os.path.join(outdir, "rom_config.vh")
        json_path = os.path.join(outdir, "rom_info.json")
        _atomic_write(hex_path, hex_bytes(raw))
        _atomic_write(vh_path, render_rom_config(info, src))
        _atomic_write(json_path,
                      json.dumps(info, indent=2, sort_keys=False) + "\n")
    except NesError as exc:
        print("nes2hex: error: %s" % exc, file=sys.stderr)
        return 1
    except OSError as exc:
        print("nes2hex: error: cannot write to %r: %s" % (outdir, exc),
              file=sys.stderr)
        return 1

    # ---- summary --------------------------------------------------------
    print(render_table(info, src))
    print("  wrote %s (%d bytes, %d lines)" %
          (hex_path, len(raw), len(raw)))
    print("  wrote %s" % vh_path)
    print("  wrote %s" % json_path)
    print("")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
