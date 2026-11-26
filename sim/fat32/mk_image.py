#!/usr/bin/env python3
"""
mk_image.py -- build a synthetic FAT32 disk image for the fat32.v testbench.

The image is a raw 512-byte-per-sector "superfloppy" FAT32 volume written out
as a $readmemh hex file (one byte per line) plus a small Verilog include with
the expected enumeration results.

Image layout (all values are what the generator writes, the reader must derive
them from the BPB):

    bytes/sector            512
    sectors/cluster         1
    reserved sectors        32      (boot sector 0, FSInfo 1, backup boot 6)
    number of FATs          2
    sectors per FAT         8       (1024 FAT entries)
    root cluster            2
    data start LBA          32 + 2*8 = 48
    total sectors           64
    clusters                2..17

Directory tree:

    /                     cluster 2   : ROMS dir + a .TXT decoy
    /ROMS                 cluster 3   : "." / ".." + NES dir
    /ROMS/NES             cluster 4   : 16 entries, FULL (no 0x00 terminator),
                                        so the reader must follow the FAT chain
                            cluster 12 : 3 x .NES + decoys + 0x00 terminator
    /ROMS/NES/SMALL.NES   cluster 5   : 300 bytes (not a multiple of 512)
    /ROMS/NES/GAME.NES    clusters 6,8,7,10,9,11 : 3000 bytes, FRAGMENTED
    /ROMS/NES/EMPTY.NES   no cluster  : 0 bytes

Decoys in /ROMS/NES: a volume-label entry, a long-file-name (LFN) entry
followed by a .TXT alias, a deleted .NES entry (0xE5), a sub-directory, and
several non-.NES files.  None of them may be enumerated.

Generated files (in the script's directory unless an output dir is given):

    image.hex       raw image, one byte per line ($readmemh)
    fat32.img       the same image as a binary file (for inspection/mounting)
    expected.hex    concatenated contents of the 3 .NES files, one byte/line
    manifest.vh     expected count / sizes / offsets / display names
    bad_fat16.hex   512-byte boot sector that must be rejected (FAT16 markers)
    bad_exfat.hex   512-byte boot sector that must be rejected (exFAT marker)
    image_rootnes.hex   same volume with the NES directory directly at the root
    image_fallback.hex  same volume with no NES dir; root holds a .NES file
    image_spc4.hex      different geometry: 4 sectors/cluster, 1 FAT, reserved=4,
                        1 file of 5000 bytes spanning 3 clusters (exercises the
                        cluster shift and multi-sector cluster counting)
    expected_spc4.hex   expected contents of TILE.NES
    image_fat2.hex      root cluster 130 / dirs + file at clusters 130..133, so
                        the FAT entry lives in FAT sector 1, not sector 0
    expected_fat2.hex   expected contents of FAR.NES
    mbr8192.hex         512-byte MBR: one type-0x0C FAT32 partition at LBA 8192
    mbr32768.hex        512-byte MBR: a non-FAT32 (0x83) entry first and the
                        type-0x0B FAT32 partition at LBA 32768 second, so the
                        "prefer 0x0B/0x0C" rule is exercised
    mbr_gpt.hex         512-byte GPT protective MBR (type 0xEE) -- must be rejected

The MBR images are only the 512-byte LBA-0 sectors.  A full MBR disk for a
partition at LBA 32768 would be ~17 MB of raw image (~67 MB of hex text), which
is pointless for simulation: the testbench's sector responder splices the MBR
sector at LBA 0 onto the SAME 64-sector volume payload (image.hex) placed at the
partition's start LBA, and returns zeros for the alignment gap.  Logically that
is exactly a complete MBR-partitioned card; see tb_fat32.v.  (Reading a gap
sector would return zeros, so a wrong volume base cannot pass the BPB check.)

Usage:  python3 mk_image.py [outdir]
"""

import os
import sys

SECTOR = 512

# ---- BPB geometry -----------------------------------------------------------
RESERVED       = 32
NUM_FATS       = 2
FAT_SIZE_32    = 8                 # sectors per FAT -> 1024 entries
SPC            = 1                 # sectors per cluster
ROOT_CLUSTER   = 2
TOTAL_CLUSTERS = 16                # clusters 2..17
DATA_START     = RESERVED + NUM_FATS * FAT_SIZE_32
TOTAL_SECTORS  = DATA_START + TOTAL_CLUSTERS * SPC

assert TOTAL_SECTORS == 64

# ---- cluster allocation -----------------------------------------------------
C_ROOT      = 2
C_ROMS      = 3
C_NES_A     = 4        # first half of /ROMS/NES (exactly 16 entries)
C_NES_B     = 12       # second half of /ROMS/NES (files + 0x00 terminator)
C_SMALL     = 5
C_GAME      = [6, 8, 7, 10, 9, 11]   # deliberately fragmented chain
C_DECOY_DIR = 15       # "SAVES" decoy sub-directory, never followed
EOC         = 0x0FFFFFFF

# ---- file data --------------------------------------------------------------
SMALL_SIZE = 300
GAME_SIZE  = 3000


def pattern(n, seed):
    """Deterministic pseudo-random byte pattern."""
    out = bytearray(n)
    x = seed & 0xFFFFFFFF
    for i in range(n):
        x = (x * 1103515245 + 12345) & 0xFFFFFFFF
        out[i] = (x >> 16) & 0xFF
    return bytes(out)


SMALL_DATA = pattern(SMALL_SIZE, 0x1234ABCD)
GAME_DATA  = pattern(GAME_SIZE,  0x0BADF00D)

# ---- FAT32 builders ---------------------------------------------------------

def short_name(name):
    """'GAME.NES' -> 11-byte 8.3 field; 'NOEXT' -> base only."""
    if "." in name:
        base, ext = name.split(".", 1)
    else:
        base, ext = name, ""
    b = base.upper().ljust(8)[:8]
    e = ext.upper().ljust(3)[:3]
    return (b + e).encode("ascii")


def dirent(name, attr=0x20, cluster=0, size=0, first_byte=None):
    """Build one 32-byte directory entry."""
    e = bytearray(32)
    nm = bytearray(short_name(name))
    if first_byte is not None:
        nm[0] = first_byte
    e[0:11] = nm
    e[11] = attr
    e[20:22] = ((cluster >> 16) & 0xFFFF).to_bytes(2, "little")
    e[26:28] = (cluster & 0xFFFF).to_bytes(2, "little")
    e[28:32] = size.to_bytes(4, "little")
    return bytes(e)


def dot_entry(name, cluster):
    """'.' or '..' directory entry (the name is not space-padded 8.3)."""
    e = bytearray(32)
    e[0:len(name)] = name.encode("ascii")
    for i in range(len(name), 11):
        e[i] = 0x20
    e[11] = 0x10
    e[20:22] = ((cluster >> 16) & 0xFFFF).to_bytes(2, "little")
    e[26:28] = (cluster & 0xFFFF).to_bytes(2, "little")
    return bytes(e)


def volume_label(name):
    e = bytearray(32)
    nm = name.upper().ljust(11)[:11].encode("ascii")
    e[0:11] = nm
    e[11] = 0x08
    return bytes(e)


def lfn_entry():
    """One long-file-name slot (attr 0x0F).  Content is irrelevant: it must be
    skipped because of the attribute, never interpreted as an 8.3 entry."""
    e = bytearray(32)
    e[0] = 0x41                  # sequence 1 | 0x40 (last LFN slot)
    for i in range(1, 11):
        e[i] = ord("X") if (i % 2) else 0x00
    e[11] = 0x0F
    e[13] = 0x99                 # checksum (not verified by the reader)
    for i in range(14, 26):
        e[i] = ord("Y") if (i % 2) else 0x00
    return bytes(e)


def dir_cluster(entries, fill_zero=True):
    """Pack entries into one 512-byte cluster; optionally 0x00-terminate."""
    c = bytearray(SECTOR)
    off = 0
    for e in entries:
        assert len(e) == 32 and off + 32 <= SECTOR
        c[off:off + 32] = e
        off += 32
    if fill_zero:
        # remaining bytes stay 0x00 = end-of-directory marker
        pass
    return bytes(c)


def make_boot_sector():
    b = bytearray(SECTOR)
    b[0:3] = b"\xEB\x58\x90"                 # jmp short + nop (unused by reader)
    b[3:11] = b"MSDOS5.0"                    # NOT "EXFAT   "
    b[11:13] = (SECTOR).to_bytes(2, "little")        # bytes_per_sector
    b[13] = SPC                                       # sectors_per_cluster
    b[14:16] = (RESERVED).to_bytes(2, "little")       # reserved_sectors
    b[16] = NUM_FATS                                  # num_fats
    b[17:19] = (0).to_bytes(2, "little")              # root_entry_count = 0
    b[19:21] = (0).to_bytes(2, "little")              # total_sectors_16 = 0
    b[21] = 0xF8                                      # media
    b[22:24] = (0).to_bytes(2, "little")              # fat_size_16 = 0
    b[24:26] = (63).to_bytes(2, "little")             # sectors_per_track
    b[26:28] = (255).to_bytes(2, "little")            # num_heads
    b[28:32] = (0).to_bytes(4, "little")              # hidden_sectors
    b[32:36] = (TOTAL_SECTORS).to_bytes(4, "little")  # total_sectors_32
    b[36:40] = (FAT_SIZE_32).to_bytes(4, "little")    # fat_size_32
    b[40:42] = (0).to_bytes(2, "little")              # ext_flags
    b[42:44] = (0).to_bytes(2, "little")              # fs_version 0.0
    b[44:48] = (ROOT_CLUSTER).to_bytes(4, "little")   # root_cluster
    b[48:50] = (1).to_bytes(2, "little")              # fs_info sector
    b[50:52] = (6).to_bytes(2, "little")              # backup_boot_sector
    b[64] = 0x80                                      # drive number
    b[66] = 0x29                                      # boot signature
    b[67:71] = (0x12345678).to_bytes(4, "little")     # volume id
    b[71:82] = b"NO NAME    "                         # volume label
    b[82:90] = b"FAT32   "                            # file system type
    b[510] = 0x55
    b[511] = 0xAA
    return bytes(b)


def make_fsinfo():
    b = bytearray(SECTOR)
    b[0:4] = (0x41615252).to_bytes(4, "little")       # lead signature
    b[484:488] = (0x61417272).to_bytes(4, "little")   # struct signature
    b[488:492] = (TOTAL_CLUSTERS - 8).to_bytes(4, "little")  # free count
    b[492:496] = (0xFFFFFFFF).to_bytes(4, "little")   # next free (unknown)
    b[508:512] = (0xAA550000).to_bytes(4, "little")   # trail signature
    return bytes(b)


def make_bad_fat16():
    """A plausible FAT16 boot sector: must be rejected (FAT32 markers absent,
    root_entry_count / fat_size_16 / total_sectors_16 non-zero)."""
    b = bytearray(SECTOR)
    b[0:3] = b"\xEB\x3C\x90"
    b[3:11] = b"MSDOS5.0"
    b[11:13] = (SECTOR).to_bytes(2, "little")   # bytes/sector = 512
    b[13] = 4                                   # 4 sectors/cluster
    b[14:16] = (1).to_bytes(2, "little")        # 1 reserved sector
    b[16] = 2                                   # 2 FATs
    b[17:19] = (512).to_bytes(2, "little")      # root_entry_count != 0
    b[19:21] = (0x1000).to_bytes(2, "little")   # total_sectors_16 != 0
    b[21] = 0xF8
    b[22:24] = (32).to_bytes(2, "little")       # fat_size_16 != 0
    b[24:26] = (63).to_bytes(2, "little")
    b[26:28] = (255).to_bytes(2, "little")
    b[44:48] = (0).to_bytes(4, "little")        # no FAT32 root cluster
    b[510] = 0x55
    b[511] = 0xAA
    return bytes(b)


def make_bad_exfat():
    """exFAT-style boot sector: must be rejected by the exFAT signature and by
    bytes_per_sector == 0."""
    b = bytearray(SECTOR)
    b[0:3] = b"\xEB\x76\x90"
    b[3:11] = b"EXFAT   "                       # exFAT file-system name
    b[11:13] = (0).to_bytes(2, "little")        # not 512
    b[510] = 0x55
    b[511] = 0xAA
    return bytes(b)


def build_image(layout="roms_nes"):
    """Build the volume. layout selects the directory tree variant:
       'roms_nes'  : /ROMS/NES        (the default image)
       'rootnes'   : /NES             (directory directly at the root)
       'fallback'  : no ROMS/NES dir  (root holds a .NES file -> root fallback)
    """
    img = bytearray(TOTAL_SECTORS * SECTOR)

    def put_sector(lba, data):
        assert len(data) <= SECTOR
        img[lba * SECTOR:lba * SECTOR + len(data)] = data

    def put_cluster(cluster, data):
        assert len(data) <= SPC * SECTOR
        lba = DATA_START + (cluster - 2) * SPC
        img[lba * SECTOR:lba * SECTOR + len(data)] = data

    def put_area(lba, data):
        img[lba * SECTOR:lba * SECTOR + len(data)] = data

    # ---- boot sector / FSInfo / backup boot --------------------------------
    boot = make_boot_sector()
    put_sector(0, boot)
    put_sector(1, make_fsinfo())
    put_sector(6, boot)

    # ---- FAT (both copies identical) ---------------------------------------
    fat = bytearray(FAT_SIZE_32 * SECTOR)

    def set_fat(cluster, value):
        off = cluster * 4
        fat[off:off + 4] = (value & 0xFFFFFFFF).to_bytes(4, "little")

    set_fat(0, 0x0FFFFFF8)          # media descriptor
    set_fat(1, 0x0FFFFFFF)
    set_fat(C_ROOT, EOC)
    set_fat(C_ROMS, EOC)
    set_fat(C_NES_A, C_NES_B)       # directory continues in cluster 12
    set_fat(C_NES_B, EOC)
    set_fat(C_SMALL, EOC)
    for a, b in zip(C_GAME, C_GAME[1:]):
        set_fat(a, b)
    set_fat(C_GAME[-1], EOC)
    # clusters 13..17 (including the C_DECOY_DIR) stay 0 = free

    put_area(RESERVED, fat)
    put_area(RESERVED + FAT_SIZE_32, fat)

    # ---- directory clusters ------------------------------------------------
    root_entries = [
        dirent("ROMS", attr=0x10, cluster=C_ROMS),
        dirent("GAME.TXT", attr=0x20, cluster=0, size=42),   # decoy
        bytes(32),                                            # 0x00 terminator
    ]
    put_cluster(C_ROOT, dir_cluster(root_entries))

    roms_entries = [
        dot_entry(".", C_ROMS),
        dot_entry("..", C_ROOT),
        dirent("NES", attr=0x10, cluster=C_NES_A),
        bytes(32),
    ]
    put_cluster(C_ROMS, dir_cluster(roms_entries))

    # 16 entries: exactly fills the cluster, no 0x00 -> the reader must follow
    # the FAT chain to cluster 12.
    nes_a = [
        dot_entry(".", C_NES_A),
        dot_entry("..", C_ROMS),
        volume_label("NESROMS"),                    # attr 0x08: skip
        lfn_entry(),                                # attr 0x0F: skip
        dirent("LONGNA~1.TXT", 0x20, 0, 100),       # alias of the LFN above
        dirent("README.TXT", 0x20, 0, 120),
        dirent("NOTES.TXT", 0x20, 0, 200),
        dirent("DELETED.NES", 0x20, 14, 512, first_byte=0xE5),  # deleted: skip
        dirent("SAVES", attr=0x10, cluster=C_DECOY_DIR),        # dir: skip
        dirent("NOEXT", 0x20, 0, 10),               # no extension
        dirent("PIC.BMP", 0x20, 0, 300),
        dirent("CONFIG.SYS", 0x20, 0, 50),
        dirent("TRAINER.BIN", 0x20, 0, 60),
        dirent("MANUAL.PDF", 0x20, 0, 70),
        dirent("SONG.NSF", 0x20, 0, 80),
        dirent("TEMP.TMP", 0x20, 0, 90),
    ]
    assert len(nes_a) == 16
    put_cluster(C_NES_A, dir_cluster(nes_a))

    nes_b = [
        dirent("SMALL.NES", 0x20, C_SMALL, SMALL_SIZE),   # 300 B, 1 cluster
        dirent("GAME.NES",  0x20, C_GAME[0], GAME_SIZE),  # 3000 B, 6 clusters
        dirent("EMPTY.NES", 0x20, 0, 0),                  # 0 B, no cluster
        dirent("README.TXT", 0x20, 0, 100),               # decoy after the files
        bytes(32),                                        # 0x00 terminator
    ]
    put_cluster(C_NES_B, dir_cluster(nes_b))

    # ---- file contents -----------------------------------------------------
    put_cluster(C_SMALL, SMALL_DATA)
    for i, c in enumerate(C_GAME):
        put_cluster(c, GAME_DATA[i * SECTOR:(i + 1) * SECTOR])

    # ---- optional directory layout variants --------------------------------
    if layout == "rootnes":
        # NES directory directly at the root: root has no ROMS entry
        put_cluster(C_ROOT, dir_cluster([
            dirent("NES", attr=0x10, cluster=C_NES_A),
            dirent("README.TXT", 0x20, 0, 42),
            bytes(32),
        ]))
    elif layout == "fallback":
        # no ROMS and no NES directory: the root itself holds a .NES file
        put_cluster(C_ROOT, dir_cluster([
            dirent("SMALL.NES", 0x20, C_SMALL, SMALL_SIZE),
            dirent("README.TXT", 0x20, 0, 7),
            bytes(32),
        ]))
    elif layout != "roms_nes":
        raise ValueError("unknown layout: %r" % (layout,))

    return bytes(img)


# ---------------------------------------------------------------------------
# second geometry variant: 4 sectors/cluster, 1 FAT, 4 reserved sectors.
# It is small (29 sectors) and deliberately has a file spanning 3 clusters so
# the cluster-LBA shift and the sectors-per-cluster counter are exercised.
# ---------------------------------------------------------------------------
S4_RESERVED   = 4
S4_NFATS      = 1
S4_FAT_SIZE   = 1
S4_SPC        = 4
S4_DATA_START = S4_RESERVED + S4_NFATS * S4_FAT_SIZE      # 5
S4_TOTAL      = S4_DATA_START + 6 * S4_SPC                # clusters 2..7 -> 29
S4_C_ROOT     = 2
S4_C_ROMS     = 3
S4_C_NES      = 4
S4_CLUSTERS   = [5, 6, 7]
S4_FILE_SIZE  = 5000                                       # 3 clusters of 2048
S4_DATA       = pattern(S4_FILE_SIZE, 0x5EED1234)


def build_spc4_image():
    # the volume itself is only S4_TOTAL sectors; pad to the TB's fixed 64-sector
    # image buffer so $readmemh has exactly the requested number of words
    img = bytearray(64 * SECTOR)

    def put(lba, data):
        img[lba * SECTOR:lba * SECTOR + len(data)] = data

    def put_cluster(cluster, data):
        lba = S4_DATA_START + (cluster - 2) * S4_SPC
        img[lba * SECTOR:lba * SECTOR + len(data)] = data

    boot = bytearray(make_boot_sector())
    boot[13] = S4_SPC
    boot[14:16] = (S4_RESERVED).to_bytes(2, "little")
    boot[16] = S4_NFATS
    boot[22:24] = (0).to_bytes(2, "little")
    boot[24:26] = (0).to_bytes(2, "little")
    boot[32:36] = (S4_TOTAL).to_bytes(4, "little")
    boot[36:40] = (S4_FAT_SIZE).to_bytes(4, "little")
    boot[44:48] = (S4_C_ROOT).to_bytes(4, "little")
    boot[48:50] = (0).to_bytes(2, "little")     # no FSInfo
    boot[50:52] = (0).to_bytes(2, "little")     # no backup boot sector
    put(0, boot)

    fat = bytearray(S4_FAT_SIZE * SECTOR)

    def set_fat(cluster, value):
        fat[cluster * 4:cluster * 4 + 4] = (value & 0xFFFFFFFF).to_bytes(4, "little")

    set_fat(0, 0x0FFFFFF8)
    set_fat(1, 0x0FFFFFFF)
    set_fat(S4_C_ROOT, EOC)
    set_fat(S4_C_ROMS, EOC)
    set_fat(S4_C_NES, EOC)
    for a, b in zip(S4_CLUSTERS, S4_CLUSTERS[1:]):
        set_fat(a, b)
    set_fat(S4_CLUSTERS[-1], EOC)
    put(S4_RESERVED, fat)

    put_cluster(S4_C_ROOT, dir_cluster([
        dirent("ROMS", attr=0x10, cluster=S4_C_ROMS),
        bytes(32),
    ]))
    put_cluster(S4_C_ROMS, dir_cluster([
        dot_entry(".", S4_C_ROMS),
        dot_entry("..", S4_C_ROOT),
        dirent("NES", attr=0x10, cluster=S4_C_NES),
        bytes(32),
    ]))
    put_cluster(S4_C_NES, dir_cluster([
        dirent("TILE.NES", 0x20, S4_CLUSTERS[0], S4_FILE_SIZE),
        bytes(32),
    ]))
    for i, c in enumerate(S4_CLUSTERS):
        put_cluster(c, S4_DATA[i * S4_SPC * SECTOR:(i + 1) * S4_SPC * SECTOR])

    return bytes(img)


# ---------------------------------------------------------------------------
# FAT-sector variant: root_cluster = 130 and the whole directory/file chain
# lives at clusters >= 128, so every FAT lookup lands in FAT sector 1 and the
# cluster>>7 / cluster&127 logic is actually exercised (the other images only
# ever touch FAT sector 0).
# ---------------------------------------------------------------------------
F_RESERVED   = 4
F_NFATS      = 1
F_FAT_SIZE   = 2                      # sectors -> 256 entries, clusters 130+ fit
F_SPC        = 1
F_DATA_START = F_RESERVED + F_NFATS * F_FAT_SIZE          # 6
F_C_ROOT     = 130
F_C_NES      = 131
F_CLUSTERS   = [132, 133]
F_FILE_SIZE  = 1024                     # exact multiple of 1024 -> 1 KiB
F_TOTAL      = F_DATA_START + (F_CLUSTERS[-1] - 2) * F_SPC + 1   # 138 sectors
F_DATA       = pattern(F_FILE_SIZE, 0xFA4FA4FA)


def build_fat2_image():
    img = bytearray(F_TOTAL * SECTOR)

    def put(lba, data):
        img[lba * SECTOR:lba * SECTOR + len(data)] = data

    def put_cluster(cluster, data):
        lba = F_DATA_START + (cluster - 2) * F_SPC
        img[lba * SECTOR:lba * SECTOR + len(data)] = data

    boot = bytearray(make_boot_sector())
    boot[13] = F_SPC
    boot[14:16] = (F_RESERVED).to_bytes(2, "little")
    boot[16] = F_NFATS
    boot[22:24] = (0).to_bytes(2, "little")
    boot[24:26] = (0).to_bytes(2, "little")
    boot[32:36] = (F_TOTAL).to_bytes(4, "little")
    boot[36:40] = (F_FAT_SIZE).to_bytes(4, "little")
    boot[44:48] = (F_C_ROOT).to_bytes(4, "little")
    boot[48:50] = (0).to_bytes(2, "little")
    boot[50:52] = (0).to_bytes(2, "little")
    put(0, boot)

    fat = bytearray(F_FAT_SIZE * SECTOR)

    def set_fat(cluster, value):
        fat[cluster * 4:cluster * 4 + 4] = (value & 0xFFFFFFFF).to_bytes(4, "little")

    set_fat(0, 0x0FFFFFF8)
    set_fat(1, 0x0FFFFFFF)
    set_fat(F_C_ROOT, EOC)
    set_fat(F_C_NES, EOC)
    for a, b in zip(F_CLUSTERS, F_CLUSTERS[1:]):
        set_fat(a, b)
    set_fat(F_CLUSTERS[-1], EOC)
    put(F_RESERVED, fat)

    put_cluster(F_C_ROOT, dir_cluster([
        dirent("NES", attr=0x10, cluster=F_C_NES),
        bytes(32),
    ]))
    put_cluster(F_C_NES, dir_cluster([
        dirent("FAR.NES", 0x20, F_CLUSTERS[0], F_FILE_SIZE),
        bytes(32),
    ]))
    for i, c in enumerate(F_CLUSTERS):
        put_cluster(c, F_DATA[i * F_SPC * SECTOR:(i + 1) * F_SPC * SECTOR])

    return bytes(img)


# ---------------------------------------------------------------------------
# MBR boot sectors.  The 16-byte partition entries live at 446/462/478/494;
# the type byte is at entry+4 and the 32-bit start LBA at entry+8.
# ---------------------------------------------------------------------------
def mbr_entry(ptype, start_lba, nsect, boot=0x80):
    e = bytearray(16)
    e[0] = boot
    e[1:4] = b"\xFE\xFF\xFF"            # starting CHS (not used by the reader)
    e[4] = ptype
    e[5:8] = b"\xFE\xFF\xFF"            # ending CHS
    e[8:12] = (start_lba & 0xFFFFFFFF).to_bytes(4, "little")
    e[12:16] = (nsect & 0xFFFFFFFF).to_bytes(4, "little")
    return bytes(e)


def make_mbr(entries):
    b = bytearray(512)
    for i, e in enumerate(entries):
        assert i < 4 and len(e) == 16
        b[446 + 16 * i:446 + 16 * (i + 1)] = e
    b[510] = 0x55
    b[511] = 0xAA
    return bytes(b)


def make_mbr8192():
    return make_mbr([mbr_entry(0x0C, 8192, 64)])


def make_mbr32768():
    # slot 0: a non-FAT32 partition listed first, slot 1: the FAT32 one.
    # The reader must skip slot 0 and select the 0x0B entry at LBA 32768.
    return make_mbr([mbr_entry(0x83, 2048, 1024, boot=0x00),
                     mbr_entry(0x0B, 32768, 64)])


def make_mbr_gpt():
    # protective MBR: must be rejected (GPT/exFAT not supported)
    return make_mbr([mbr_entry(0xEE, 1, 0xFFFFFFFF, boot=0x00)])


def write_hex(path, data):
    with open(path, "w") as f:
        for byte in data:
            f.write("%02x\n" % byte)


def kb(size_bytes):
    """Size in KiB, rounded up, exactly like fat32.v stores it."""
    return (size_bytes + 1023) // 1024


def write_manifest(path, names, sizes):
    offs = []
    off = 0
    for s in sizes:
        offs.append(off)
        off += s
    lines = [
        "// Auto-generated by mk_image.py -- do not edit.",
        "// Expected enumeration result for tb_fat32.v",
        "localparam [7:0]  EXP_COUNT = 8'd%d;" % len(names),
    ]
    for i, (n, s) in enumerate(zip(names, sizes)):
        lines.append("localparam [31:0] EXP_SIZE%d = 32'd%d;" % (i, s))
    for i, s in enumerate(sizes):
        lines.append("localparam [19:0] EXP_KB%d   = 20'd%d;   // ceil(%d / 1024)"
                     % (i, kb(s), s))
    for i, o in enumerate(offs):
        lines.append("localparam [31:0] EXP_OFF%d  = 32'd%d;" % (i, o))
    for i, n in enumerate(names):
        assert len(n) == 12, n
        lines.append('localparam [95:0] EXP_NAME%d  = "%s";' % (i, n))
    lines.append("localparam [31:0] EXP_TOTAL = 32'd%d;" % off)
    lines.append("// layout variants")
    lines.append("localparam [7:0]  EXP_COUNT_ROOTNES  = 8'd3;")
    lines.append("localparam [7:0]  EXP_COUNT_FALLBACK = 8'd1;")
    lines.append('localparam [95:0] EXP_NAME_FALLBACK  = "SMALL.NES   ";')
    lines.append("localparam [19:0] EXP_KB_FALLBACK    = 20'd%d;" % kb(SMALL_SIZE))
    lines.append("// spc=4 geometry variant")
    lines.append("localparam [7:0]  EXP_SPC4_COUNT = 8'd1;")
    lines.append("localparam [31:0] EXP_SPC4_SIZE  = 32'd%d;" % S4_FILE_SIZE)
    lines.append("localparam [19:0] EXP_SPC4_KB    = 20'd%d;" % kb(S4_FILE_SIZE))
    lines.append('localparam [95:0] EXP_SPC4_NAME  = "TILE.NES    ";')
    lines.append("// clusters >= 128 / FAT sector 1 variant")
    lines.append("localparam [7:0]  EXP_FAT2_COUNT = 8'd1;")
    lines.append("localparam [31:0] EXP_FAT2_SIZE  = 32'd%d;" % F_FILE_SIZE)
    lines.append("localparam [19:0] EXP_FAT2_KB    = 20'd%d;" % kb(F_FILE_SIZE))
    lines.append('localparam [95:0] EXP_FAT2_NAME  = "FAR.NES     ";')
    lines.append("// MBR partition-image bases (the volume payload is image.hex)")
    lines.append("localparam [31:0] EXP_MBR0_BASE = 32'd8192;")
    lines.append("localparam [31:0] EXP_MBR1_BASE = 32'd32768;")
    lines.append("")
    with open(path, "w") as f:
        f.write("\n".join(lines))


def main():
    outdir = sys.argv[1] if len(sys.argv) > 1 else os.path.dirname(os.path.abspath(__file__))
    os.makedirs(outdir, exist_ok=True)

    img = build_image()
    disp_names = ["SMALL.NES   ", "GAME.NES    ", "EMPTY.NES   "]
    sizes = [SMALL_SIZE, GAME_SIZE, 0]

    # expected.hex = contents of the three files, concatenated in enum order
    expected = SMALL_DATA + GAME_DATA + b""

    write_hex(os.path.join(outdir, "image.hex"), img)
    write_hex(os.path.join(outdir, "expected.hex"), expected)
    write_manifest(os.path.join(outdir, "manifest.vh"), disp_names, sizes)
    write_hex(os.path.join(outdir, "image_rootnes.hex"), build_image("rootnes"))
    write_hex(os.path.join(outdir, "image_spc4.hex"), build_spc4_image())
    write_hex(os.path.join(outdir, "expected_spc4.hex"), S4_DATA)
    write_hex(os.path.join(outdir, "image_fat2.hex"), build_fat2_image())
    write_hex(os.path.join(outdir, "expected_fat2.hex"), F_DATA)
    write_hex(os.path.join(outdir, "mbr8192.hex"), make_mbr8192())
    write_hex(os.path.join(outdir, "mbr32768.hex"), make_mbr32768())
    write_hex(os.path.join(outdir, "mbr_gpt.hex"), make_mbr_gpt())
    write_hex(os.path.join(outdir, "image_fallback.hex"), build_image("fallback"))
    write_hex(os.path.join(outdir, "bad_fat16.hex"), make_bad_fat16())
    write_hex(os.path.join(outdir, "bad_exfat.hex"), make_bad_exfat())

    with open(os.path.join(outdir, "fat32.img"), "wb") as f:
        f.write(img)

    print("image          : %d sectors, %d bytes" % (TOTAL_SECTORS, len(img)))
    print("data start LBA : %d, cluster size %d bytes" % (DATA_START, SPC * SECTOR))
    print("files          : %d" % len(disp_names))
    for n, s in zip(disp_names, sizes):
        print("  %-12s %5d bytes  = %d KiB (rounded up)" % (n, s, kb(s)))
    print("decoy entries  : volume label, LFN, deleted .NES, sub-dir, 5 x non-.NES")
    print("expected bytes : %d" % len(expected))
    print("wrote image.hex, image_rootnes.hex, image_fallback.hex, image_spc4.hex,")
    print("      image_fat2.hex, mbr8192.hex, mbr32768.hex, mbr_gpt.hex,")
    print("      expected.hex, manifest.vh, bad_fat16.hex, bad_exfat.hex,")
    print("      fat32.img to %s" % outdir)


if __name__ == "__main__":
    main()
