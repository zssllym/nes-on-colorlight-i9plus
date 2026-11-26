# FAT32 reader — simulation harness

Self-checking testbench for `rtl/sdcard/fat32.v`, the read-only FAT32 layer that
sits between the SD-card sector-read driver and the ROM menu / cartridge loader.

The reader accepts both common card layouts:

* **MBR-partitioned** (what Windows / the SD Association formatter produce):
  LBA 0 is a master boot record and the FAT32 BPB lives at the start LBA of the
  first type-`0x0B`/`0x0C` partition (e.g. 8192, 32768, 65536);
* **superfloppy**: LBA 0 is itself the FAT32 boot sector.

GPT/exFAT/FAT16 cards are rejected with `error`.

The harness is entirely synthetic: `mk_image.py` builds a raw FAT32 volume
(512-byte sectors) as a `$readmemh` hex file, the testbench serves its sectors
through the `sec_*` port, and every byte of every streamed file is compared
against the generator's expected data.

Everything must be run inside the reference devshell:

```bash
cd /home/xu/project/fpga_hello && nix develop
```

## Quick start

```bash
cd /home/xu/project/fpga_game/sim/fat32

python3 mk_image.py                    # (re)generate the disk images
iverilog -g2012 -o tb_fat32.vvp tb_fat32.v ../../rtl/sdcard/fat32.v
vvp tb_fat32.vvp
```

or with the small Makefile:

```bash
make -C sim/fat32 test                 # regenerate + compile + run
make -C sim/fat32 image                # only regenerate the images
make -C sim/fat32 lint                 # verilator --lint-only on fat32.v
make -C sim/fat32 synth                # yosys synth_xilinx elaboration
make -C sim/fat32 clean
```

The testbench **must** be run with `sim/fat32` as the working directory because
it loads the images with relative paths (`image.hex`, `expected.hex`, ...).
A successful run ends with:

```
RESULT: PASS (all checks passed)
```

## Files

| file | what it is |
| --- | --- |
| `mk_image.py` | image generator: builds the synthetic FAT32 volumes and the expected data |
| `tb_fat32.v` | self-checking testbench (memory sector responder + 15 test groups, including the size port) |
| `manifest.vh` | generated: expected file count / sizes / offsets / display names |
| `image.hex` | generated: main volume, 64 sectors, `$readmemh` (one byte per line) |
| `image_rootnes.hex` | generated: same volume, `NES` directory directly at the root |
| `image_fallback.hex` | generated: no `ROMS`/`NES` directory, `.NES` file at the root |
| `image_spc4.hex` | generated: different geometry (4 sectors/cluster, 1 FAT, 4 reserved sectors) |
| `image_fat2.hex` | generated: directories/file at clusters ≥ 128 (FAT entry in FAT sector 1) |
| `mbr8192.hex` | generated: 512-byte MBR with a type-`0x0C` FAT32 partition at LBA 8192 |
| `mbr32768.hex` | generated: 512-byte MBR with a non-FAT32 entry first and a type-`0x0B` partition at LBA 32768 |
| `mbr_gpt.hex` | generated: 512-byte GPT protective MBR (type `0xEE`) — must be rejected |
| `expected.hex` | generated: contents of the 3 files of the main volume, concatenated |
| `expected_spc4.hex`, `expected_fat2.hex` | generated: expected contents of the variant files |
| `bad_fat16.hex`, `bad_exfat.hex` | generated: boot sectors that must be rejected |
| `fat32.img` | generated: main volume as a raw binary image (for `xxd`/mounting) |

`image*.hex` / `expected*.hex` / `manifest.vh` / `fat32.img` are products of
`mk_image.py`; regenerate rather than edit them.

## What the testbench checks

| # | check |
| --- | --- |
| 1 | `start` while `sd_ready=0`: the request is remembered, then times out into `error` (does not hang) |
| 2 | scan of the main image: `file_count == 3`, `error == 0`, `busy == 0`, layout is `/ROMS/NES` (`mode == 2'b10`), all 3 display names character-exact, and all 3 sizes correct through `size_idx`/`size_kb` (300 B -> 1 KiB, 3000 B -> 3 KiB, **0 B -> 0 KiB**) |
| 3 | re-scan (`start` again) finds the same 3 files and the same sizes |
| 4 | streams all 3 files with `read_start`/`read_sel`: 300 B, 3000 B (fragmented across 6 clusters), 0 B; **every byte** compared, no extra bytes, `file_error == 0`, exactly one `file_done` pulse |
| 5 | `read_start` with `read_sel = 63` (out of range): `file_error`, `file_done`, no bytes |
| 6 | FAT16 boot sector and exFAT boot sector are both rejected with `error`, `done=0`, `busy=0`, `file_count=0` |
| 7 | `start` before `sd_ready` is remembered and the scan completes when the card becomes ready |
| 8 | `/NES` at the root (no `ROMS`) is found and enumerated, sizes included |
| 9 | neither `/ROMS/NES` nor `/NES`: the root itself is enumerated and the fallback is flagged (`mode == 2'b11`), size included |
| 10 | `sectors_per_cluster = 4`, 1 FAT, 4 reserved sectors, 5000-byte file over 3 clusters — full 5000-byte content match, `size_kb = 5` |
| 11 | root cluster 130 / directory cluster 131 / file clusters 132–133: FAT entries come from FAT sector 1 and the 1024-byte file matches, `size_kb = 1` (exactly one KiB, so the round-up must not add a KiB) |
| 12 | MBR with the FAT32 partition at **LBA 8192**: full scan + 3 names + 3 sizes + all 3 streams byte-exact |
| 13 | MBR with a non-FAT32 (`0x83`) entry first and the FAT32 (`0x0B`) partition at **LBA 32768**: the reader must pick the `0x0B` entry, then full scan + names + sizes + all 3 streams |
| 14 | GPT protective MBR (type `0xEE`): `error` set, `done=0`, `busy=0`, no sector read beyond LBA 0 |
| 15 | a sector request deliberately dropped by the responder is re-issued by the reader (`RETRY_TIMEOUT`) instead of causing a fatal error, and the sizes are still right |

`start`/`read_start` are pulsed from the **falling** clock edge, so the DUT never
samples them at the same edge the testbench drives them (a latent race that only
shows up when the `#1` phase of the checks happens to align with a clock edge).

The responder also flags any sector request outside the image.

## Generated images

### Main image (`image.hex`, used by tests 1–7)

```
bytes/sector        512
sectors/cluster     1
reserved sectors    32        (LBA 0 boot, LBA 1 FSInfo, LBA 6 backup boot)
number of FATs      2         (both copies identical; the reader uses FAT #1)
sectors per FAT     8         (1024 FAT entries)
root cluster        2
data start LBA      32 + 2*8 = 48
total sectors       64
clusters            2..17
```

Directory tree:

```
/                     cluster 2  : ROMS dir + a .TXT decoy + 0x00
/ROMS                 cluster 3  : "." / ".." / NES dir + 0x00
/ROMS/NES             cluster 4  : 16 entries, cluster completely full, no 0x00
                      cluster 12 : the 3 .NES files + decoy + 0x00
/ROMS/NES/SMALL.NES   cluster 5  : 300 bytes        (not a multiple of 512)
/ROMS/NES/GAME.NES    clusters 6,8,7,10,9,11 : 3000 bytes, deliberately fragmented
/ROMS/NES/EMPTY.NES   no cluster : 0 bytes
```

Decoys that must be skipped: a volume-label entry (`attr 0x08`), a long-file-name
entry (`attr 0x0F`) followed by its `.TXT` alias, a deleted `.NES` entry
(`name[0]=0xE5`), a sub-directory, and five non-`.NES` files. Because the first
NES-directory cluster has no `0x00` terminator, the reader has to follow the
FAT chain to the second cluster.

Expected enumeration (directory order):

| idx | display name | size | `size_kb` | clusters |
| --- | --- | --- | --- | --- |
| 0 | `SMALL.NES` | 300 | 1 | 1 |
| 1 | `GAME.NES` | 3000 | 3 | 6, 8, 7, 10, 9, 11 |
| 2 | `EMPTY.NES` | 0 | 0 | — |

`manifest.vh` (generated) carries both the raw byte counts (`EXP_SIZE*`) and the
expected KiB values (`EXP_KB*`, `EXP_KB_FALLBACK`, `EXP_SPC4_KB`, `EXP_FAT2_KB`).
The testbench's expected-data arrays are sized from `EXP_TOTAL` /
`EXP_SPC4_SIZE` / `EXP_FAT2_SIZE`, so changing a file size in `mk_image.py` does
not need a testbench edit.

### Variants

* `image_rootnes.hex` — root holds the `NES` directory directly (tests the
  `root/NES` fallback path of the path search).
* `image_fallback.hex` — root holds `SMALL.NES`; no `ROMS`/`NES` directory, so
  the reader enumerates the root itself and records `M_ENUM_ROOT` (`mode=2'b11`).
* `image_spc4.hex` — `sectors_per_cluster=4`, `reserved=4`, `num_fats=1`,
  `fat_size_32=1`, one 5000-byte file `TILE.NES` over clusters 5–7. Exercises the
  cluster-LBA shift and the sectors-per-cluster counter (the image is padded with
  zero sectors to the testbench's fixed 64-sector buffer).
* `image_fat2.hex` — `root_cluster=130`, `reserved=4`, `num_fats=1`,
  `fat_size_32=2`; `NES/` is cluster 131 and `FAR.NES` (1024 bytes = exactly
  1 KiB, which also pins the round-up) is clusters 132–133. All FAT lookups land
  in FAT sector 1 (`cluster >> 7` = 1), which the other images never exercise.
* `bad_fat16.hex` — plausible FAT16 BPB (`root_entry_count`, `fat_size_16`,
  `total_sectors_16` non-zero, no FAT32 root cluster).
* `bad_exfat.hex` — `"EXFAT   "` file-system name and `bytes_per_sector = 0`.
* `mbr8192.hex` / `mbr32768.hex` / `mbr_gpt.hex` — 512-byte LBA-0 MBR sectors.

### MBR images: why only the 512-byte LBA-0 sector is generated

A full disk image with a partition at LBA 32768 is ~17 MB of raw data (~67 MB
of `$readmemh` text), which is pointless to store for a simulation. Instead the
testbench's sector responder **splices** the MBR sector at LBA 0 onto the same
64-sector volume payload (`image.hex`) placed at the partition's start LBA:

```
LBA 0                 -> mbr*.hex
LBA 1 .. base-1       -> zeros (alignment gap)
LBA base .. base+63   -> image.hex volume payload
```

That is logically a complete MBR-partitioned card. It also catches a wrong
volume base: reading a gap sector yields zeros, so the BPB check fails. All
three streams are still verified byte-exactly against `expected.hex`.

## RTL: what is parsed and how

### Boot sector / partition detection (LBA 0, then `vol_base`)

LBA 0 is read first and interpreted as follows (signature `0xAA55` at 510/511
is required in every case):

| LBA 0 content | action |
| --- | --- |
| `"FAT32   "` at 0x52, or a fully valid FAT32 BPB | **superfloppy**: volume base 0, use this sector's BPB |
| MBR with a partition entry whose type is `0x0B`/`0x0C` and whose start LBA ≠ 0 | **MBR**: volume base = that start LBA, re-read the BPB there |
| GPT protective MBR (entry type `0xEE`) | `error` (GPT/exFAT unsupported) |
| a `0x0B`/`0x0C` entry with start LBA 0 | superfloppy fallback (some tools do this) |
| any other non-zero partition entry | read its BPB and let FAT32 validation reject it |
| none of the above | `error` |

Superfloppy is tested before MBR deliberately: a FAT32 superfloppy's boot code
occupies the bytes where an MBR partition table would be, while an MBR boot
code containing the literal `"FAT32   "` at 0x52 is practically impossible.

The selected base is kept in `vol_base` and added **exactly once**, when
`fat_start` and `data_start` are latched (`S_BOOT_COMMIT`). Every later LBA
(FAT sector, cluster data, sector increments) is therefore automatically
relative to the volume, with no separate partition arithmetic elsewhere.
For a superfloppy `vol_base = 0`, i.e. the old behaviour.

### Boot sector (BPB at `vol_base`)

| offset | field | use |
| --- | --- | --- |
| 0x03–0x0A | file-system name | must **not** be `"EXFAT   "` |
| 0x0B/0x0C | `bytes_per_sector` | must be 512 |
| 0x0D | `sectors_per_cluster` | must be a power of two, 1..128 → `spc_shift = log2` |
| 0x0E/0x0F | `reserved_sector_count` | `fat_start`, `data_start` |
| 0x10 | `num_fats` | must be > 0; `data_start = reserved + num_fats * fat_size_32` |
| 0x11/0x12 | `root_entry_count` | must be 0 (FAT32 marker) |
| 0x13/0x14 | `total_sectors_16` | must be 0 (FAT32 marker) |
| 0x16/0x17 | `fat_size_16` | must be 0 (FAT32 marker) |
| 0x20–0x23 | `total_sectors_32` | must be non-zero and larger than `data_start` |
| 0x24–0x27 | `fat_size_32` | must be non-zero |
| 0x2C–0x2F | `root_cluster` | must be ≥ 2 |
| 0x1FE/0x1FF | signature | must be `0x55AA` |

Everything else is ignored: `ext_flags`, `fs_version`, `fs_info`, backup boot
sector, volume label/serial, `hidden_sectors`, geometry fields. FSInfo is never
read.

Any failure above sets `error` (level) and does not set `done`.

### Directory entries (32 bytes)

Parsed: `name[0..10]` (8.3), `attr` (only bits 5:0), `first_cluster_hi`
(bytes 20/21), `first_cluster_lo` (bytes 26/27), `file_size` (bytes 28..31).
All other bytes (timestamps, NTRes, EAs) are ignored.

Rules:

* `name[0] == 0x00` ends the directory (entries after it are never examined).
* `name[0] == 0xE5` = deleted, skipped.
* `attr & 0x3F == 0x0F` = long-file-name slot, skipped (no LFN reassembly).
* `attr & 0x08` = volume label, never enumerated.
* `attr & 0x10` = directory: only usable as a path component (`ROMS`, `NES`),
  never enumerated as a file.
* An entry is enumerated when it is in use, not LFN/label/directory, and its
  8.3 extension is `NES` case-insensitively.

### Name conversion

The on-disk 8.3 name is `BASE(8) EXT(3)`, space padded. The display name is:
trimmed base + `.` + extension (`NES`), upper-cased, then space-padded to
12 characters. Since only `.NES` entries are enumerated, the extension in the
table is always `.NES`. Example: `GAME    NES` → `"GAME.NES    "`.

The table is 64 entries × 96 bits (12 chars) and is read asynchronously through
`name_idx`/`name_pos` (positions 0..11; 12..15 read back character 11 and are
outside the contract). On xc7 this maps to distributed LUTRAM (`RAM64M`), not
BRAM, because the menu read is asynchronous.

### Size table (menu size column)

The 32-bit `file_size` field of each enumerated entry is also kept in a parallel
table so the menu can print it. Encoding and port:

| item | value |
| --- | --- |
| storage | `reg [19:0] size_kb_ram [0:63]`, written in the same clock as `name_words[]` |
| encoding | **size in KiB rounded up**: `ceil(bytes / 1024)`; 0 B -> `0`, 1..1024 B -> `1`, 3000 B -> `3`; saturates at `20'hFFFFF` (1 GiB) for absurd values |
| port | `input  wire [5:0]  size_idx` / `output wire [19:0] size_kb` |
| read style | combinational, like `name_char` (no register in the path); valid in the same cycle as `size_idx`, only meaningful after `done` |

The rounding is implemented without a 33-bit adder:
`ceil(size/1024) = size[31:10] + (size[9:0] != 0)`. The table is a flat `reg`
array with an asynchronous read, so `synth_xilinx` maps it to LUTRAM
(`$__XILINX_LUTRAM_SDP_`) together with `name_words`/`file_meta` — it does not
take a block RAM. The raw 32-bit size is still in `file_meta[]` for streaming.

### FAT and cluster arithmetic

* FAT entry for cluster `c`: byte offset `c*4` from the start of FAT #1.
  FAT sector = `fat_start + (c >> 7)`, byte offset inside the sector =
  `(c & 127) * 4`. A 4-byte entry is 4-byte aligned and 512 is a multiple of 4,
  so an entry never straddles a sector boundary.
* Entries are masked to **28 bits**. `>= 0x0FFFFFF8` is end-of-chain; values
  `0` and `1` are also treated as end-of-chain (invalid).
* Cluster `c` data LBA = `data_start + ((c - 2) << spc_shift)`.
  `spc_shift = log2(sectors_per_cluster)`; the power-of-two property is checked
  at boot, so a multiplier is not needed.
* Directory chains are followed through the FAT, so a directory spanning
  multiple clusters and a fragmented file both work.

### Path search / enumeration

1. scan the root cluster chain for `ROMS` (directory, case-insensitive),
2. if found, scan it for `NES` and enumerate that directory;
3. if `ROMS` is missing, scan the root for `NES` and enumerate that directory;
4. if neither exists, enumerate the root directory itself (`M_ENUM_ROOT`).

The fixed port list has no spare status bit, so the fallback flag is the internal
2-bit `mode` register: after `done`, `mode == 2'b11` means "root fallback was
used". It is observable as `dut.mode` in simulation/waveforms; behaviour is
otherwise identical.

Enumeration stops at the `0x00` marker or the end of the cluster chain and is
capped at 64 entries (`file_count` saturates at 64, extra entries are ignored).

### File streaming

`read_start` is accepted only while `done && !busy`. It latches the entry's
first cluster and size from `file_meta[]`, follows the FAT chain and emits
exactly `size` bytes on `file_data`/`file_valid`. Once `size` bytes have been
emitted, the remaining bytes of the current sector are consumed (the sector port
cannot be aborted) but not emitted, then `file_done` pulses. A size of 0 pulses
`file_done` without any sector request. `file_error` (level, cleared when a new
stream starts) is set when the chain ends before `size` bytes, when the selected
entry is invalid, or when a non-zero-size entry has first cluster < 2.

## Assumptions / limitations (things that could bite on a real card)

1. **MBR and superfloppy are supported; GPT, exFAT, FAT12/16 are not.**
   For MBR cards only the first partition entry of type `0x0B`/`0x0C` is used;
   extended/logical partitions, the CHS fields and the partition size field are
   ignored. A GPT disk (protective MBR type `0xEE`) is rejected. A hybrid
   MBR/GPT disk that also carries a FAT32 `0x0B`/`0x0C` entry is read as MBR.
2. FAT32 only. FAT12/FAT16 (non-zero `root_entry_count` / `fat_size_16` /
   `total_sectors_16`) and exFAT (`"EXFAT   "`) are rejected.
3. `bytes_per_sector` must be 512 (checked); other sector sizes are rejected.
4. `sectors_per_cluster` must be a power of two in 1..128 (per the FAT spec).
5. Only **FAT #1** is read. FAT mirroring, `ext_flags`' "active FAT" bit, FSInfo
   and the backup boot sector are ignored. Reading is safe for a read-only
   volume, but a card whose FAT #1 is corrupt while FAT #2 is intact will fail.
6. No long-file-name reassembly: only 8.3 short names are used. A file with a
   long name is seen under its short alias (typically `NAME~1.NES`), so it is
   still found but displayed mangled. A `.NES` file whose 8.3 alias has a
   different extension is invisible.
7. Case-insensitive matching is plain ASCII (`A-Z` ↔ `a-z`); no Unicode.
8. The three path components are fixed: `ROMS`, `NES`, at the root. Arbitrary
   paths, nesting, `.`/`..` normalisation and drive letters are not supported.
9. Cluster numbers from the FAT are **not** range-checked against
   `total_sectors_32` (they are only checked for < 2 and end-of-chain). A
   corrupt FAT can therefore cause a read outside the volume; the sector
   watchdog turns a non-answering card into `error`, but a card that answers
   with data would produce garbage.
10. Directory entry 8.3 names with lower-case "NT byte" flags are not
    interpreted; the name is simply upper-cased for display.
11. `file_count` is capped at 64, names at 12 characters.
12. `start` and `read_start` must not be pulsed while `busy`; pulses while busy
    are ignored (they are not queued, except `start` before `sd_ready`, which is
    remembered). `done` and `error` are level signals cleared by the next
    `start`; `busy` is high during both scanning and file streaming.
13. `WAIT_TIMEOUT` (default 2^26 clocks, ~3.1 s at 21.6 MHz) is a watchdog for
    "no card / card went away / sector never arrives". Set it to 0 to disable.
    A `start` pulsed before `sd_ready` is remembered and will expire after this
    timeout if the card never becomes ready.
14. A 1-clock `sec_req` can be lost if it arrives while the SD driver is not
    idle (the driver only samples `sd_sec_read` in its idle state). Therefore,
    if no byte of the requested sector arrives within `RETRY_TIMEOUT` clocks
    (default 2^16, ~3 ms at 21.6 MHz), the same request (same `sec_addr`) is
    re-issued, up to `RETRY_MAX` (default 8) times, before the watchdog turns
    it into `error`. Re-issuing a 1-clock pulse — rather than holding
    `sec_req` high — is deliberate: the driver re-reads the card while the
    level stays high, so a held level could start an unexpected extra sector,
    whereas a retry pulse is ignored while the driver is mid-command. Set
    `RETRY_TIMEOUT = 0` to disable retries.
15. The name table is only valid after `done`. Positions 12..15 of `name_pos`
    are outside the contract (they return character 11).
16. The size table is only valid after `done` and is expressed in **KiB rounded
    up**, not bytes: a 1-byte file reads as 1, a 0-byte file as 0. That rounding
    is deliberate (a size column that shows "0K" for every sub-KiB file would be
    useless), but it means `size_kb*1024` is an upper bound on the byte size, not
    the exact size — use `file_meta[]` if exact bytes are needed.

## Recommended real-card bring-up checklist

* Confirm the card is FAT32 (not exFAT), and either superfloppy or
  MBR-partitioned with a `0x0B`/`0x0C` partition (`fdisk -l` / `lsblk -f`).
  A GPT-formatted card is rejected by design.
* Confirm `/ROMS/NES` (or `/NES`) exists with upper-case 8.3-compatible names.
* Check `sectors_per_cluster` is a power of two.
* Make sure the top level delays `fat32.sd_ready` after the driver's
  `sd_init_done` (that flag rises before `SET_BLOCKLEN` completes; ~1024 clocks
  is plenty). Even if the first request is sent too early, the internal retry
  recovers it instead of reporting a fatal error.
* Watch `error` / `done` and the sector watchdog during the first scan.

## Tool results (reference)

```
verilator --lint-only -Wall -Wno-fatal rtl/sdcard/fat32.v   # 0 warnings
iverilog -g2012 -o /tmp/fat32.vvp rtl/sdcard/fat32.v        # 0 warnings
yosys -p "read_verilog rtl/sdcard/fat32.v; synth_xilinx -top fat32 -arch xc7"
    FDRE 1105, LUT1/2/3/4/5/6 = 13/423/226/121/141/480,
    CARRY4 143, RAM64M (LUTRAM) 61, DSP48E1 2, estimated LCs 1006
```

`synth_xilinx` also inserts the top-level I/O cells (37 IBUF, 83 OBUF, 1 BUFG)
for a standalone top module; those are not part of the reader and simply grew
with the two new ports (`size_idx` 6 bits in, `size_kb` 20 bits out). The `INV`
cells are mostly comparator/decoder inversions that the Xilinx placer absorbs
into LUT inputs. `check` reports 0 problems; the only ABC message is its
informational "network is combinational" note.

Adding the size table costs almost nothing: the 64×20-bit LUTRAM is mapped by
the same `$__XILINX_LUTRAM_SDP_` rule as the name table (`RAM64M` 54 -> 61,
`CARRY4` 137 -> 143 for the 22-bit round-up add), and the LC estimate actually
came out slightly lower (1036 -> 1006) because the three LUTRAM tables now share
their read-mux logic more efficiently.

The two DSP48E1 implement the boot-time `num_fats * fat_size_32` product used to
compute the data-region start; the alternative is a serial shift-add, which is
not worth the extra states on this device.

## How the sector port is driven

* The reader pulses `sec_req` for one clock with `sec_addr` valid and never
  issues another request before `sec_end` of the previous sector — except that
  an **unanswered** request (no `sec_valid` within `RETRY_TIMEOUT` clocks) is
  re-issued with the same address, up to `RETRY_MAX` times, so a request pulse
  dropped by a busy driver is not fatal.
* The driver streams 512 bytes with `sec_valid`, then pulses `sec_end` for one
  clock (possibly with idle cycles in between, as in the testbench responder).
* The reader consumes one byte per `sec_valid` clock and stays byte-locked for
  the whole sector; nothing is buffered beyond the 32-byte directory-entry
  fields it needs.
