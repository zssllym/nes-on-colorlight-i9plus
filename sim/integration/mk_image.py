#!/usr/bin/env python3
"""
mk_image.py -- build the FAT32 SD-card image used by the integration testbench.

This is a focused copy/extension of sim/fat32/mk_image.py: same FAT32 dialect,
same BPB conventions (superfloppy, spc + FAT layout the reader derives from the
BPB), but the volume is sized for REAL ROM-sized files instead of 3000-byte
toys, because the bug being diagnosed only shows up once a file stream takes
a realistic amount of time:

    /                 cluster 2
    /ROMS             cluster 3
    /ROMS/NES         cluster 4   (16-entry cluster, one sector)
        BIG129.NES    clusters 5   .. 5+258   132 196 B  (129 KiB rounded up)
        MID65.NES     clusters ...             66 590 B  ( 65 KiB)
        SMALL25.NES   clusters ...             25 607 B  ( 25 KiB)

The 129 KiB file has a deliberately non-sector-aligned size (132196 = 258*512
+ 100) so the last partial cluster/sector handling is exercised too.

Geometry (superfloppy -- the BPB is at LBA 0, no MBR):

    bytes/sector        512
    sectors/cluster     1
    reserved sectors    32      (boot sector 0, FSInfo 1, backup boot 6)
    number of FATs      2
    sectors per FAT     8       1024 FAT entries
    root cluster        2
    data start LBA      48
    total sectors       560
    clusters            2..513

Output: image.hex -- a `$readmemh` file with one byte per line, covering
sectors 0..559 (i.e. the whole volume; the backing store in the SD model is
1 MiB, so the rest keeps the model's address pattern and any read past the
volume is obvious).

The manifest (sizes, FNV-1a hashes of the file payloads, name order) is printed
to stdout and written to image_manifest.txt, so the testbench's expected values
can be checked by hand.
"""

import os
import sys

SECTOR = 512

RESERVED     = 32
NUM_FATS     = 2
FAT_SIZE_32  = 8                 # sectors per FAT -> 1024 entries
SPC          = 1                 # sectors per cluster
ROOT_CLUSTER = 2
DATA_START   = RESERVED + NUM_FATS * FAT_SIZE_32        # 48
TOTAL_SECTORS = DATA_START + 512 * SPC                  # 560
BACKING_BYTES = 1 << 20          # must match sd_card_model MEM_BYTES
EOC          = 0x0FFFFFFF

C_ROOT = 2
C_ROMS = 3
C_NES  = 4

# ---- file table -------------------------------------------------------------
# (8.3 name, size in bytes).  Sizes are the "129K / 65K / 25K" cases from the
# bug report, plus a few bytes so the last cluster is partial.
FILES = [
    ("BIG129.NES",  132196),     # 129 KiB rounded up, 259 clusters (last partial)
    ("MID65.NES",    66590),     #  65 KiB, 131 clusters
    ("SMALL25.NES",  25607),     #  25 KiB,  51 clusters
]

# testbench defaults: index 0 is what the menu selects by default
MENU_ORDER = [f[0] for f in FILES]


def pattern(n, seed):
    """Deterministic pseudo-random payload.  Always starts with an iNES header
    ('NES\\x1a' + PRG/CHR counts) so the sink can sanity-check the first bytes
    the same way GameLoader would."""
    out = bytearray(n)
    out[0:4] = b"NES\x1a"
    out[4] = max(1, min(255, (n // 16384)))       # PRG 16K pages (plausible)
    out[5] = 0
    out[6] = 0
    out[7] = 0
    x = seed & 0xFFFFFFFF
    for i in range(4, n):
        x = (x * 1103515245 + 12345) & 0xFFFFFFFF
        out[i] = (x >> 16) & 0xFF
    return bytes(out)


def fnv1a(data):
    h = 0xCBF29CE484222325
    for b in data:
        h = ((h ^ b) * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
    return h


def short_name(name):
    if "." in name:
        base, ext = name.split(".", 1)
    else:
        base, ext = name, ""
    return (base.upper().ljust(8)[:8] + ext.upper().ljust(3)[:3]).encode("ascii")


def dirent(name, attr=0x20, cluster=0, size=0):
    e = bytearray(32)
    e[0:11] = short_name(name)
    e[11] = attr
    e[20:22] = ((cluster >> 16) & 0xFFFF).to_bytes(2, "little")
    e[26:28] = (cluster & 0xFFFF).to_bytes(2, "little")
    e[28:32] = size.to_bytes(4, "little")
    return bytes(e)


def dot_entry(name, cluster):
    e = bytearray(32)
    e[0:len(name)] = name.encode("ascii")
    for i in range(len(name), 11):
        e[i] = 0x20
    e[11] = 0x10
    e[20:22] = ((cluster >> 16) & 0xFFFF).to_bytes(2, "little")
    e[26:28] = (cluster & 0xFFFF).to_bytes(2, "little")
    return bytes(e)


def dir_cluster(entries):
    c = bytearray(SECTOR)
    off = 0
    for e in entries:
        assert len(e) == 32 and off + 32 <= SECTOR
        c[off:off + 32] = e
        off += 32
    return bytes(c)          # the rest stays 0x00 = end-of-directory


def make_boot_sector():
    b = bytearray(SECTOR)
    b[0:3] = b"\xEB\x58\x90"
    b[3:11] = b"MSDOS5.0"
    b[11:13] = (SECTOR).to_bytes(2, "little")
    b[13] = SPC
    b[14:16] = (RESERVED).to_bytes(2, "little")
    b[16] = NUM_FATS
    b[17:19] = (0).to_bytes(2, "little")          # root_entry_count = 0
    b[19:21] = (0).to_bytes(2, "little")          # total_sectors_16 = 0
    b[21] = 0xF8
    b[22:24] = (0).to_bytes(2, "little")          # fat_size_16 = 0
    b[24:26] = (63).to_bytes(2, "little")
    b[26:28] = (255).to_bytes(2, "little")
    b[28:32] = (0).to_bytes(4, "little")
    b[32:36] = (TOTAL_SECTORS).to_bytes(4, "little")
    b[36:40] = (FAT_SIZE_32).to_bytes(4, "little")
    b[40:42] = (0).to_bytes(2, "little")          # ext_flags
    b[42:44] = (0).to_bytes(2, "little")          # fs_version
    b[44:48] = (ROOT_CLUSTER).to_bytes(4, "little")
    b[48:50] = (1).to_bytes(2, "little")          # fs_info
    b[50:52] = (6).to_bytes(2, "little")          # backup boot
    b[64] = 0x80
    b[66] = 0x29
    b[67:71] = (0x12345678).to_bytes(4, "little")
    b[71:82] = b"NO NAME    "
    b[82:90] = b"FAT32   "
    b[510] = 0x55
    b[511] = 0xAA
    return bytes(b)


def make_fsinfo():
    b = bytearray(SECTOR)
    b[0:4] = (0x41615252).to_bytes(4, "little")
    b[484:488] = (0x61417272).to_bytes(4, "little")
    b[488:492] = (512 - 8).to_bytes(4, "little")
    b[492:496] = (0xFFFFFFFF).to_bytes(4, "little")
    b[508:512] = (0xAA550000).to_bytes(4, "little")
    return bytes(b)


def build():
    img = bytearray(TOTAL_SECTORS * SECTOR)
    manifest = []

    def put_sector(lba, data):
        assert len(data) <= SECTOR
        img[lba * SECTOR:lba * SECTOR + len(data)] = data

    def put_cluster(cluster, data):
        assert len(data) <= SPC * SECTOR, (cluster, len(data))
        lba = DATA_START + (cluster - 2) * SPC
        img[lba * SECTOR:lba * SECTOR + len(data)] = data

    boot = make_boot_sector()
    put_sector(0, boot)
    put_sector(1, make_fsinfo())
    put_sector(6, boot)

    fat = bytearray(FAT_SIZE_32 * SECTOR)

    def set_fat(cluster, value):
        off = cluster * 4
        fat[off:off + 4] = (value & 0xFFFFFFFF).to_bytes(4, "little")

    set_fat(0, 0x0FFFFFF8)
    set_fat(1, 0x0FFFFFFF)
    set_fat(C_ROOT, EOC)
    set_fat(C_ROMS, EOC)
    set_fat(C_NES, EOC)

    # ---- allocate the files sequentially ---------------------------------
    next_cluster = C_NES + 1
    entries = [dot_entry(".", C_NES), dot_entry("..", C_ROMS)]
    for name, size in FILES:
        nclust = (size + SPC * SECTOR - 1) // (SPC * SECTOR)
        assert next_cluster + nclust - 1 <= 513, "volume too small"
        first = next_cluster
        for i in range(nclust):
            c = first + i
            set_fat(c, EOC if i == nclust - 1 else c + 1)
        payload = pattern(size, 0x1234 + 7 * first)
        # write payload across its cluster chain
        for i in range(nclust):
            c = first + i
            chunk = payload[i * SPC * SECTOR:(i + 1) * SPC * SECTOR]
            put_cluster(c, chunk)
        entries.append(dirent(name, 0x20, first, size))
        manifest.append((name, size, first, nclust, fnv1a(payload)))
        next_cluster += nclust

    entries.append(bytes(32))            # 0x00 end-of-directory
    assert len(entries) <= 16
    put_cluster(C_NES, dir_cluster(entries))

    put_cluster(C_ROMS, dir_cluster([
        dot_entry(".", C_ROMS),
        dot_entry("..", C_ROOT),
        dirent("NES", attr=0x10, cluster=C_NES),
        bytes(32),
    ]))
    put_cluster(C_ROOT, dir_cluster([
        dirent("ROMS", attr=0x10, cluster=C_ROMS),
        dirent("README.TXT", 0x20, 0, 42),      # decoy: not a .NES file
        bytes(32),
    ]))

    def put_area(lba, data):
        img[lba * SECTOR:lba * SECTOR + len(data)] = data

    put_area(RESERVED, fat)                      # FAT #1
    put_area(RESERVED + FAT_SIZE_32, fat)        # FAT #2 (mirror, unused)

    return bytes(img), manifest, next_cluster - 1


def main():
    outdir = sys.argv[1] if len(sys.argv) > 1 else os.path.dirname(os.path.abspath(__file__))
    img, manifest, last_cluster = build()

    hexpath = os.path.join(outdir, "image.hex")
    with open(hexpath, "w") as f:
        for i, b in enumerate(img):
            f.write("%02x\n" % b)

    binpath = os.path.join(outdir, "image.img")
    with open(binpath, "wb") as f:
        f.write(img)

    lines = []
    lines.append("volume: superfloppy FAT32, spc=%d, reserved=%d, fats=%d, fat_sectors=%d,"
                 " data_start=%d, total_sectors=%d, last_cluster=%d"
                 % (SPC, RESERVED, NUM_FATS, FAT_SIZE_32, DATA_START,
                    TOTAL_SECTORS, last_cluster))
    lines.append("menu order (sel 0..%d):" % (len(manifest) - 1))
    for i, (name, size, first, nclust, h) in enumerate(manifest):
        lines.append("  sel=%d name=%s size=%d (%d KiB) first_cluster=%d clusters=%d fnv1a=%016x"
                     % (i, name, size, (size + 1023) // 1024, first, nclust, h))
    text = "\n".join(lines)
    print(text)
    with open(os.path.join(outdir, "image_manifest.txt"), "w") as f:
        f.write(text + "\n")

    # a Verilog include so the testbench can check the streamed bytes
    with open(os.path.join(outdir, "image_manifest.vh"), "w") as f:
        f.write("// generated by mk_image.py -- do not edit\n")
        f.write("localparam integer EXP_FILE_COUNT = %d;\n" % len(manifest))
        f.write("localparam integer EXP_SEL0_BYTES = %d;\n" % manifest[0][1])
        for i, (name, size, first, nclust, h) in enumerate(manifest):
            f.write("localparam [63:0] EXP_SEL%d_FNV = 64'h%016x;  // %s %d B\n"
                    % (i, h, name, size))

    print("wrote %s (%d bytes of hex)" % (hexpath, os.path.getsize(hexpath)))


if __name__ == "__main__":
    main()
