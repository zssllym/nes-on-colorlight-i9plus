// ============================================================================
// fat32_fixprobe.v -- PROBE ONLY, NOT THE DESIGN SOURCE.
//
//     sim/integration/fat32_fixprobe.v = <RTL snapshot>/fat32.v + ONE change
//
// The change is the minimal fix for the "menu dwell longer than the sector
// watchdog kills the load" bug that this directory reproduces.  It lives in
// sim/integration/ because the task forbids touching the real RTL; the exact
// same edit belongs in rtl/sdcard/fat32.v.  `make fixprobe` builds the bench
// against THIS file and shows the 4000 ms load PASSING, which is the evidence
// behind the fix in the report.
// ============================================================================
// -----------------------------------------------------------------------------
// SNAPSHOT COPY of rtl/sdcard/fat32.v (taken 2026-11-26 06:16 while other tasks were
// editing the live tree).  Only change vs the live file: the new dbg_*
// observation assigns were moved below the register declarations they read
// (the live tree had them above, which iverilog rejects as 'declaration after
// use' while that edit is in flight).  Pure reordering -- no logic change.
// -----------------------------------------------------------------------------
//=============================================================================
// fat32.v -- read-only FAT32 file-system reader for 512-byte sector devices
//=============================================================================
//
// Verilog-2001/2005, synthesizable, no vendor primitives.
//
// PURPOSE
// -------
// Sits on top of a raw sector-read port (one 512-byte LBA per request) and
// provides just enough FAT32 to:
//   0. accept both a "superfloppy" volume (FAT32 BPB at LBA 0) and an
//      MBR-partitioned card (BPB at the FAT32 partition's start LBA), so a
//      normally formatted SD card works out of the box,
//   1. find the directory  /ROMS/NES  (or /NES, or fall back to the root dir),
//   2. enumerate the *.NES files in it into a small name table for an
//      on-screen menu,
//   3. stream one selected file out byte-by-byte.
//
// It is strictly READ-ONLY: it never writes a sector and has no write port.
//
//
// INTERFACE / HANDSHAKE SUMMARY
// -----------------------------
//  start      : 1-clock pulse, only acted on while the module is idle
//               (busy == 0). If a scan has not been done yet the controller
//               pulses this after the SD driver asserts sd_ready.
//  sd_ready   : SD init done. A start pulse that arrives while sd_ready is
//               low is remembered (pending) and the scan begins as soon as
//               sd_ready goes high; if it never does, the module sets error
//               after WAIT_TIMEOUT clocks.
//  busy       : high while the module owns the sector port (directory scan
//               OR file streaming).
//  done       : LEVEL, set when an enumeration scan completed successfully and
//               the name table is valid; cleared by the next start. Stays set
//               while a file is streamed, so it can be used as "table valid".
//  error      : LEVEL, set for non-FAT32 media, an unreadable sector, or a
//               missing root/ROMS/NES directory; cleared by the next start.
//  sec_req    : 1-clock request pulse; sec_addr is valid with it. The reader
//               never issues a second request before sec_end of the previous
//               one, EXCEPT that an unanswered request is re-issued unchanged
//               after RETRY_TIMEOUT clocks (see below). Pulse it only while
//               the SD driver is idle; the re-issue covers a dropped pulse.
//  sec_data   : valid on cycles where sec_valid is high, 512 bytes total,
//               byte order = file order. sec_end is a 1-clock pulse after the
//               last byte (may be separated from it by idle cycles).
//  name_*     : asynchronous table read. name_char is combinationally derived
//               from name_idx/name_pos, so it is valid in the same cycle.
//               Only positions 0..11 are meaningful; 12..15 read as char 11.
//               The table is only valid after done.
//  size_*     : asynchronous table read, same style: size_kb is combinationally
//               derived from size_idx (valid in the same cycle).  It holds the
//               size of that entry in KiB ROUNDED UP (0 for a zero-length file,
//               1 for 1..1024 bytes), saturating at 20'hFFFFF (1 GiB) for
//               absurd sizes.  The table is only valid after done.
//  read_start : 1-clock pulse, only acted on while done && !busy. If
//               read_sel >= file_count, file_error is set and file_done
//               pulses immediately (no bytes).
//  file_done  : 1-clock pulse at the end of a stream attempt (also for a
//               zero-length file and for an invalid index).
//  file_error : LEVEL, cleared when a stream starts, set if the FAT chain ends
//               before the requested size was delivered, if read_sel is out
//               of range, or if a non-zero-size entry has first cluster < 2.
//               Evaluate it when file_done pulses.
//
//
// BOOT SECTOR / PARTITION DETECTION
// ---------------------------------
// LBA 0 is read first (phase 0) and interpreted as follows:
//
//   * signature bytes 510/511 must be 0xAA55, else error.
//   * SUPERFLOPPY: LBA 0 already looks like a FAT32 boot sector. The primary
//     test is the "FAT32   " string at offset 0x52; a fully valid BPB is also
//     accepted in case a formatter left that informational string blank. The
//     volume base is 0 and the BPB fields from this very sector are used.
//   * MBR: the four 16-byte partition entries at 0x1BE/0x1CE/0x1DE/0x1EE are
//     examined. The first entry with a non-zero starting LBA (offset +8) and
//     a type (offset +4) of 0x0B (FAT32 CHS) or 0x0C (FAT32 LBA) wins. The
//     BPB is then read from `starting_lba` (phase 1) and validated.
//   * GPT PROTECTIVE MBR (an entry of type 0xEE): error; GPT and exFAT are not
//     supported.
//   * A partition entry of type 0x0B/0x0C with starting_lba == 0 is treated as
//     a superfloppy (some tools produce that).
//   * Any other partition type (or no partition entry at all) ends in error;
//     if a partition exists but is not FAT32-typed its BPB is still read so
//     the normal FAT32 validation reports the failure.
//
// Superfloppy is tested before MBR on purpose: a FAT32 superfloppy's boot code
// occupies the same bytes as the partition table, while an MBR containing the
// literal "FAT32   " string at 0x52 is practically impossible.
//
// A 1-clock `sec_req` can be lost if it arrives while the SD driver is still
// busy (e.g. finishing SET_BLOCKLEN after sd_init_done). Therefore, if no
// sec_valid arrives within RETRY_TIMEOUT clocks after a request, the same
// request (same sec_addr) is re-issued, up to RETRY_MAX times, before the
// WAIT_TIMEOUT watchdog turns it into a fatal error.
//
//
// STATE MACHINE
// -------------
// The FSM is a single byte-paced machine: every accepted sec_valid byte is
// processed in exactly one clock, so the sector stream never has to be
// stalled. States:
//
//   S_IDLE      wait for start (scan) or read_start (stream)
//   S_BOOT_REQ  request LBA 0 (phase 0) or the BPB at vol_base (phase 1)
//   S_BOOT_DATA receive that sector: BPB fields, and in phase 0 also the MBR
//               partition entries and the 0x52 "FAT32   " string
//   S_BOOT_CHK  phase 0: decide superfloppy vs MBR (see below) and either
//               commit, re-read at vol_base (phase 1), or set error.
//               phase 1: validate the BPB of the selected volume.
//   S_BOOT_COMMIT latch geometry; vol_base is added to fat_start/data_start
//               exactly once here so all later LBAs are volume-relative
//   S_DIR_BEGIN start a directory walk at dir_cluster (clear found/dir_end)
//   S_DIR_REQ   request the next directory sector
//   S_DIR_DATA  consume 16 entries per sector; on the last byte of each entry
//               decide "match a path component" or "store a .NES file"
//   S_FAT_REQ   request the FAT sector containing the current cluster's entry
//   S_FAT_DATA  capture the 4-byte FAT entry (aligned, never crosses a sector)
//   S_FAT_CHK   mask to 28 bits, detect end-of-chain, continue with next
//               cluster (dir walk or file stream, selected by ctx_file)
//   S_DIR_DONE  pick the next walk: ROMS -> NES, root -> NES, or fall back to
//               enumerating the root directory itself
//   S_FILE_REQ  request the next file data sector
//   S_FILE_DATA stream bytes out (exactly rd_left of them) then keep consuming
//               the sector until sec_end
//   S_FILE_END  pulse file_done and release the sector port
//   S_FINISH    set done (the name table is complete)
//
// A separate small always-block writes the 96-bit display name of a newly
// found entry into name_words[] in a single cycle (so there is never a
// partially written entry). The wait/retry logic re-issues an unanswered
// sector request up to RETRY_MAX times and finally aborts with error if the
// card stopped answering (card removed, CRC error, ...).
//
//
// ASSUMPTIONS  (also listed in sim/fat32/README.md)
// -------------------------------------------------
//  * FAT32 only. Both a superfloppy (BPB at LBA 0) and an MBR-partitioned
//    card (BPB at the start LBA of the first 0x0B/0x0C partition) are read.
//    GPT (type 0xEE), exFAT, FAT12 and FAT16 are rejected. A GPT disk that
//    also carries a FAT32 MBR entry would be read as MBR (unusual).
//  * Only the first FAT32-typed MBR partition entry is used; extended/logical
//    partitions and the CHS fields are ignored.
//  * bytes_per_sector must be 512 (checked). Sector addressing is LBA (the SD
//    driver handles CMD17; block size is set to 512 by the driver).
//  * sectors_per_cluster must be a power of two in 1..128 (FAT spec requires
//    this); cluster LBA = data_base + (cluster-2) << spc_shift.
//  * FAT #1 is always used. FAT mirroring, the FAT32 ext_flags "no mirror"
//    bit, FSInfo and the backup boot sector are ignored.
//  * FAT entries are masked to 28 bits; values >= 0x0FFFFFF8 are end-of-chain,
//    0 and 1 are treated as end-of-chain (invalid).
//  * Short 8.3 names only. LFN entries (attr 0x0F) are skipped, so files whose
//    long name merely ends in .NES but whose 8.3 alias does not are not
//    enumerated. Case is ignored for ROMS/NES and for the .NES extension.
//  * Directory entries: name[0] == 0x00 ends the directory; 0xE5 is deleted;
//    volume labels (attr 0x08) and directories (attr 0x10) are never
//    enumerated as files. Entries after the 0x00 marker are not looked at.
//  * The enumeration is capped at 64 entries (file_count saturates at 64).
//  * ROMS/NES fallback: root/ROMS/NES is tried first, then root/NES. If
//    neither exists, the ROOT directory itself is enumerated. That fallback
//    is recorded in the internal mode register: mode == 2'b11 (M_ENUM_ROOT)
//    after done means "root fallback was used". The fixed port list has no
//    spare bit for it, so it is observable in simulation/waveform as
//    dut.mode, and the reader otherwise behaves identically.
//  * Directory cluster chains are followed through the FAT, so a directory
//    spanning several clusters works, as does a fragmented file.
//  * File size is honoured exactly; bytes beyond size in the last cluster are
//    read (the sector is consumed) but not emitted.  The directory entry's
//    32-bit file_size is also kept in file_meta[] for streaming and, rounded up
//    to KiB, in size_kb_ram[] for the menu's size column.
//  * start/read_start are ignored unless the module is idle; the controller
//    must not re-pulse them mid-operation.
//  * Watchdogs: WAIT_TIMEOUT (default 2^26 clocks, ~3.1 s at 21.6 MHz)
//    bounds any sector/scan wait; RETRY_TIMEOUT (default 2^16) re-issues an
//    unanswered sec_req up to RETRY_MAX (default 8) times first, so a request
//    dropped by the SD driver is not fatal. Set either timeout to 0 to
//    disable that mechanism.
//=============================================================================

module fat32 (
    input  wire        clk,
    input  wire        resetn,

    // ---- control -------------------------------------------------------
    input  wire        start,        // 1-clock pulse: (re)scan the directory
    input  wire        sd_ready,     // SD card init done; sector reads may start
    output reg         busy,
    output reg         done,         // scan finished, name table valid
    output reg         error,        // 1 = no card / not FAT32 / dir not found

    // ---- sector read port (to the SD driver) ---------------------------
    output reg         sec_req,      // pulse: request one sector
    output reg  [31:0] sec_addr,     // LBA
    input  wire [7:0]  sec_data,     // 512 bytes streamed in
    input  wire        sec_valid,
    input  wire        sec_end,      // one-clock pulse after byte 511

    // ---- enumerated file names (for the on-screen menu) ----------------
    output reg  [7:0]  file_count,   // number of *.nes entries found (cap 64)
    input  wire [5:0]  name_idx,     // which entry to read (0..63)
    input  wire [3:0]  name_pos,     // which of 12 chars (0..11)
    output reg  [7:0]  name_char,    // character at [name_idx][name_pos]

    // ---- enumerated file sizes (for the on-screen menu) ----------------
    // Same asynchronous read style as name_char: size_kb is combinationally
    // derived from size_idx, so it is valid in the same cycle.  The size is
    // stored in KiB rounded UP (a 1-byte file reads as 1, a 0-byte file as 0),
    // so the menu can print the size of a .NES file as e.g. " 256K".
    input  wire [5:0]  size_idx,     // which entry to read (0..63)
    output wire [19:0] size_kb,      // size of [size_idx] in KiB, rounded up

    // ---- stream the selected file out ----------------------------------
    input  wire        read_start,   // 1-clock pulse: begin streaming file
    input  wire [5:0]  read_sel,     // index into the enumerated list
    output reg  [7:0]  file_data,
    output reg         file_valid,   // file_data is valid this clock
    output reg         file_done,    // 1-clock pulse after the last byte
    output reg         file_error,

    // ---- debug trace (DBG_TRACE builds only; pruned otherwise) ---------
    // dbg_why is a 4-bit code telling *which* branch set file_error:
    //   1 = read_sel out of range (rejected before any sector was requested)
    //   2 = first cluster of the entry is 0/1 (corrupt directory entry)
    //   3 = FAT chain hit end-of-chain before the requested size was delivered
    //   4 = no sector data at all (sector watchdog), i.e. the SD driver stalled
    // dbg_state is the raw FSM state.  Both are only read by the on-screen
    // trace in rtl/board/boot_ctrl.v (make DEFS="... -DDBG_TRACE").
    output wire [3:0]  dbg_why,
    output wire [4:0]  dbg_state
);

    // ------------------------------------------------------------------
    // parameters
    // ------------------------------------------------------------------
    // Sector/scan watchdog in clock cycles. 0 disables it.
    parameter [31:0] WAIT_TIMEOUT  = 32'd67_108_864;  // 2^26
    // If a requested sector produces no sec_valid for this many clocks, sec_req
    // is re-issued with the same address (the SD driver may have been busy when
    // the first pulse arrived and simply dropped it). 0 disables the retry.
    parameter [31:0] RETRY_TIMEOUT = 32'd65_536;      // 2^16
    // Number of re-issues before the request is left to the watchdog.
    parameter [3:0]  RETRY_MAX     = 4'd8;

    // ------------------------------------------------------------------
    // state encoding
    // ------------------------------------------------------------------
    localparam [4:0]
        S_IDLE      = 5'd0,
        S_BOOT_REQ  = 5'd1,
        S_BOOT_DATA = 5'd2,
        S_BOOT_CHK  = 5'd3,
        S_DIR_BEGIN = 5'd4,
        S_DIR_REQ   = 5'd5,
        S_DIR_DATA  = 5'd6,
        S_FAT_REQ   = 5'd7,
        S_FAT_DATA  = 5'd8,
        S_FAT_CHK   = 5'd9,
        S_DIR_DONE  = 5'd10,
        S_FILE_REQ  = 5'd11,
        S_FILE_DATA = 5'd12,
        S_FILE_END  = 5'd13,
        S_FINISH    = 5'd14,
        S_BOOT_COMMIT = 5'd15;

    // scan-phase mode
    localparam [1:0]
        M_SEEK_ROMS = 2'd0,   // looking for /ROMS at the root
        M_SEEK_NES  = 2'd1,   // looking for /ROMS/NES or /NES
        M_ENUM_DIR  = 2'd2,   // enumerating the NES directory
        M_ENUM_ROOT = 2'd3;   // enumerating the root directory (fallback)

    // ------------------------------------------------------------------
    // BPB fields captured from LBA 0
    // ------------------------------------------------------------------
    reg [15:0] bpb_bps;       // 0x0B bytes_per_sector
    reg [7:0]  bpb_spc;       // 0x0D sectors_per_cluster
    reg [15:0] bpb_rsvd;      // 0x0E reserved_sector_count
    reg [7:0]  bpb_nfats;     // 0x10 num_fats
    reg [15:0] bpb_rootent;   // 0x11 root_entries (must be 0 for FAT32)
    reg [15:0] bpb_tot16;     // 0x13 total_sectors_16 (must be 0 for FAT32)
    reg [15:0] bpb_fsz16;     // 0x16 fat_size_16 (must be 0 for FAT32)
    reg [31:0] bpb_tot32;     // 0x20 total_sectors_32
    reg [31:0] bpb_fsz32;     // 0x24 fat_size_32
    reg [31:0] bpb_rootclus;  // 0x2C root_cluster
    reg [63:0] exfat_sig;     // 0x03..0x0A "EXFAT   " detector
    reg [15:0] boot_sig;      // 0x1FE..0x1FF must be AA55

    // derived geometry
    reg [7:0]  spc;           // sectors per cluster
    reg [2:0]  spc_shift;     // log2(spc)
    reg [31:0] fat_start;     // LBA of FAT #1
    reg [31:0] data_start;    // LBA of cluster 2
    reg [31:0] root_cluster;

    // ------------------------------------------------------------------
    // scan / stream bookkeeping
    // ------------------------------------------------------------------
    reg [4:0]  state;
    reg [1:0]  mode;
    reg        phase;          // 0: LBA 0 is the MBR / superfloppy candidate
                               // 1: BPB is being read at vol_base
    reg [31:0] vol_base;       // partition start LBA (0 for a superfloppy)
    reg [63:0] fs_type;        // LBA0 bytes 0x52..0x59, "FAT32   " detector
    reg [7:0]  pt0_type, pt1_type, pt2_type, pt3_type;  // MBR partition types
    reg [31:0] pt0_lba, pt1_lba, pt2_lba, pt3_lba;      // MBR start LBAs
    reg [3:0]  retry_cnt;      // sec_req re-issues for the current sector
    reg        sec_started;    // first sec_valid of the current sector seen
    reg        root_depth;     // 1 = current M_SEEK_NES walk is at the root
    reg        ctx_file;       // 1 = shared FAT states serve a file stream
    reg        pending;        // start seen, waiting for sd_ready
    reg        found;          // a path component matched in this walk
    reg        dir_end;        // hit the 0x00 end-of-directory marker

    reg [31:0] dir_cluster;    // first cluster of the directory being walked
    reg [31:0] cur_cluster;    // current cluster of the walk / file
    reg [31:0] found_cluster;  // first cluster of a matched path component
    reg [31:0] sec_lba;        // LBA of the next sector to request
    reg [7:0]  sec_left;       // sectors left in the current cluster (incl.)
    reg [9:0]  bcnt;           // byte index inside the current sector

    // 32-byte directory entry being received (only the fields we use)
    reg [87:0] e_name;         // 11 short-name bytes, {name[0]..name[10]}
    reg [5:0]  e_attr;         // attribute byte (only bits 5:0 are used)
    reg [15:0] e_clu_hi;       // first_cluster_hi (entry bytes 20,21)
    reg [15:0] e_clu_lo;       // first_cluster_lo (entry bytes 26,27)
    reg [23:0] e_size_hi;      // file_size bytes 28..30 (byte 31 handled live)
    reg [27:0] fat_word;       // captured FAT entry (28 significant bits)

    // file streaming
    reg [31:0] rd_left;        // bytes still to emit
    reg [31:0] wtimer;         // sector / card watchdog

    // ---- debug trace ---------------------------------------------------
    // See the dbg_why port description.  Cleared when a stream is accepted,
    // set by whichever branch rejects/fails it.  Costs a handful of LUTs and
    // is pruned from the netlist when nobody reads it (plain builds).
    reg  [3:0] why;
    assign dbg_why   = why;
    assign dbg_state = state;

    // ------------------------------------------------------------------
    // name table and file metadata
    // ------------------------------------------------------------------
    // One 96-bit word per entry = the 12 display characters. Written in one
    // clock when a .NES entry is evaluated, read asynchronously for the menu.
    // 64 x 96 bits maps to distributed LUTRAM (32 x RAM64M on xc7).
    reg [95:0] name_words [0:63];
    // Per-entry first cluster + size (64 x 64 bits).
    reg [63:0] file_meta  [0:63];
    // Per-entry size in KiB rounded up (64 x 20 bits, max 1 GiB-1 KiB).  Written
    // in the same clock as name_words[] so an entry is never half-visible, and
    // read combinationally through size_idx so it infers LUTRAM like the names.
    reg [19:0] size_kb_ram [0:63];

    wire [63:0] meta_sel = file_meta[read_sel];

    // ------------------------------------------------------------------
    // small combinational helpers
    // ------------------------------------------------------------------
    function [7:0] up;                    // ASCII to upper case
        input [7:0] c;
        begin
            up = (c >= 8'h61 && c <= 8'h7A) ? (c - 8'h20) : c;
        end
    endfunction

    // Length of the space-trimmed base name (base[0] is the high byte).
    function [3:0] base_len;
        input [63:0] b;
        begin
            if      (b[7:0]   != 8'h20) base_len = 4'd8;
            else if (b[15:8]  != 8'h20) base_len = 4'd7;
            else if (b[23:16] != 8'h20) base_len = 4'd6;
            else if (b[31:24] != 8'h20) base_len = 4'd5;
            else if (b[39:32] != 8'h20) base_len = 4'd4;
            else if (b[47:40] != 8'h20) base_len = 4'd3;
            else if (b[55:48] != 8'h20) base_len = 4'd2;
            else if (b[63:56] != 8'h20) base_len = 4'd1;
            else                        base_len = 4'd0;
        end
    endfunction

    // Display character k (0..11) of "TRIMMED_BASE.NES". k is always a
    // constant at the call sites, so each instance is just a few LUTs.
    function [7:0] disp_char;
        input [3:0]  k;
        input [63:0] b;
        input [3:0]  bl;
        reg [7:0]  c;
        reg [3:0]  ei;
        begin
            if (k < bl) begin
                case (k)
                    4'd0: c = b[63:56];
                    4'd1: c = b[55:48];
                    4'd2: c = b[47:40];
                    4'd3: c = b[39:32];
                    4'd4: c = b[31:24];
                    4'd5: c = b[23:16];
                    4'd6: c = b[15:8];
                    default: c = b[7:0];
                endcase
            end else if (k == bl) begin
                c = 8'h2E;                       // '.'
            end else begin
                ei = k - bl - 4'd1;
                case (ei)
                    4'd0: c = 8'h4E;             // 'N'
                    4'd1: c = 8'h45;             // 'E'
                    4'd2: c = 8'h53;             // 'S'
                    default: c = 8'h20;
                endcase
            end
            // 8.3 short names are conventionally upper case; normalise anyway
            if (c >= 8'h61 && c <= 8'h7A) disp_char = c - 8'h20;
            else                          disp_char = c;
        end
    endfunction

    // cluster number -> LBA (cluster 2 is the first data cluster)
    function [31:0] cluster_lba;
        input [31:0] c;
        begin
            cluster_lba = data_start + ((c - 32'd2) << spc_shift);
        end
    endfunction

    // ------------------------------------------------------------------
    // entry-field views (stable once the whole 32-byte entry was received)
    // ------------------------------------------------------------------
    wire [63:0] e_base   = e_name[87:24];            // bytes 0..7
    wire [3:0]  e_blen   = base_len(e_base);
    wire [31:0] ent_clu  = {e_clu_hi, e_clu_lo};
    // file_size assembled in the same cycle as the last (MSB) byte arrives
    wire [31:0] ent_size = {sec_data, e_size_hi};
    // KiB rounded up: ceil(size/1024) = floor(size/1024) + (size[9:0] != 0),
    // i.e. a 22-bit add of the upper bits plus the "low bits non-zero" carry
    // (no 33-bit adder).  Saturates at 20'hFFFFF (1 GiB); real files are tiny.
    wire [22:0] ent_kb_pre  = {1'b0, ent_size[31:10]} +
                              {22'd0, |ent_size[9:0]};
    wire [19:0] ent_size_kb = |ent_kb_pre[22:20] ? 20'hFFFFF : ent_kb_pre[19:0];

    wire ent_in_use = (e_name[87:80] != 8'h00) && (e_name[87:80] != 8'hE5);
    wire ent_lfn    = (e_attr[5:0] == 6'h0F);        // long-file-name entry
    wire ent_vol    = e_attr[3];                     // volume label
    wire ent_dir    = e_attr[4];                     // sub-directory
    wire ent_ok     = ent_in_use && !ent_lfn && !ent_vol;

    // case-insensitive short-name compares
    wire nm_roms = (up(e_name[87:80]) == 8'h52) &&   // 'R'
                   (up(e_name[79:72]) == 8'h4F) &&   // 'O'
                   (up(e_name[71:64]) == 8'h4D) &&   // 'M'
                   (up(e_name[63:56]) == 8'h53) &&   // 'S'
                   (e_name[55:48] == 8'h20) &&
                   (e_name[47:40] == 8'h20) &&
                   (e_name[39:32] == 8'h20) &&
                   (e_name[31:24] == 8'h20) &&
                   (e_name[23:16] == 8'h20) &&
                   (e_name[15:8]  == 8'h20) &&
                   (e_name[7:0]   == 8'h20);

    wire nm_nes = (up(e_name[87:80]) == 8'h4E) &&    // 'N'
                  (up(e_name[79:72]) == 8'h45) &&    // 'E'
                  (up(e_name[71:64]) == 8'h53) &&    // 'S'
                  (e_name[63:56] == 8'h20) &&
                  (e_name[55:48] == 8'h20) &&
                  (e_name[47:40] == 8'h20) &&
                  (e_name[39:32] == 8'h20) &&
                  (e_name[31:24] == 8'h20) &&
                  (e_name[23:16] == 8'h20) &&
                  (e_name[15:8]  == 8'h20) &&
                  (e_name[7:0]   == 8'h20);

    wire ext_is_nes = (up(e_name[23:16]) == 8'h4E) &&   // 'N'
                      (up(e_name[15:8])  == 8'h45) &&   // 'E'
                      (up(e_name[7:0])   == 8'h53);     // 'S'

    // 12-char display name "TRIMMED.NES"
    wire [7:0]  dc00 = disp_char(4'd0,  e_base, e_blen);
    wire [7:0]  dc01 = disp_char(4'd1,  e_base, e_blen);
    wire [7:0]  dc02 = disp_char(4'd2,  e_base, e_blen);
    wire [7:0]  dc03 = disp_char(4'd3,  e_base, e_blen);
    wire [7:0]  dc04 = disp_char(4'd4,  e_base, e_blen);
    wire [7:0]  dc05 = disp_char(4'd5,  e_base, e_blen);
    wire [7:0]  dc06 = disp_char(4'd6,  e_base, e_blen);
    wire [7:0]  dc07 = disp_char(4'd7,  e_base, e_blen);
    wire [7:0]  dc08 = disp_char(4'd8,  e_base, e_blen);
    wire [7:0]  dc09 = disp_char(4'd9,  e_base, e_blen);
    wire [7:0]  dc10 = disp_char(4'd10, e_base, e_blen);
    wire [7:0]  dc11 = disp_char(4'd11, e_base, e_blen);
    wire [95:0] disp_name = {dc00, dc01, dc02, dc03, dc04, dc05,
                             dc06, dc07, dc08, dc09, dc10, dc11};

    // name-table read port.
    // Character 0 is stored in the most significant byte of the 96-bit word, so a
    // 12-way byte mux is enough (cheaper than a variable part-select).
    // Positions 12..15 return NUL: the display name is 12 characters wide and the
    // menu renderer relies on a NUL to stop, so clamping to position 11 would make
    // it print the last character four more times ("...NESSSSS").
    wire [3:0]  np = name_pos;
    wire [95:0] name_word = name_words[name_idx];
    always @* begin
        if (name_pos > 4'd11) begin
            name_char = 8'h00;
        end else case (np)
        4'd0:  name_char = name_word[95:88];
        4'd1:  name_char = name_word[87:80];
        4'd2:  name_char = name_word[79:72];
        4'd3:  name_char = name_word[71:64];
        4'd4:  name_char = name_word[63:56];
        4'd5:  name_char = name_word[55:48];
        4'd6:  name_char = name_word[47:40];
        4'd7:  name_char = name_word[39:32];
        4'd8:  name_char = name_word[31:24];
        4'd9:  name_char = name_word[23:16];
        4'd10: name_char = name_word[15:8];
        default: name_char = name_word[7:0];
        endcase
    end

    // size-table read port, same style as the name port: a flat array read
    // combinationally (no register in the path), so the menu can sample it in
    // the same cycle it drives size_idx.
    assign size_kb = size_kb_ram[size_idx];

    // ------------------------------------------------------------------
    // boot-sector derived geometry
    // ------------------------------------------------------------------
    // data region offset relative to the volume base (vol_base is added only
    // when the absolute FAT/data bases are latched, so every downstream LBA is
    // automatically volume-relative)
    wire [31:0] data_rel =
        {16'd0, bpb_rsvd} + (bpb_fsz32 * {24'd0, bpb_nfats});

    wire spc_is_pow2 = (bpb_spc == 8'd1)  || (bpb_spc == 8'd2)  ||
                       (bpb_spc == 8'd4)  || (bpb_spc == 8'd8)  ||
                       (bpb_spc == 8'd16) || (bpb_spc == 8'd32) ||
                       (bpb_spc == 8'd64) || (bpb_spc == 8'd128);

    // ------------------------------------------------------------------
    // FAT32 BPB validation (used both for a superfloppy and for an MBR volume)
    // ------------------------------------------------------------------
    wire bpb_ok = (bpb_bps == 16'd512) && spc_is_pow2 &&
                  (bpb_nfats != 8'd0) && (bpb_fsz32 != 32'd0) &&
                  (bpb_rootent == 16'd0) && (bpb_tot16 == 16'd0) &&
                  (bpb_fsz16 == 16'd0) && (bpb_rootclus >= 32'd2) &&
                  (bpb_tot32 != 32'd0) && (data_rel < bpb_tot32) &&
                  (exfat_sig != 64'h4558464154202020);   // not "EXFAT   "

    // ------------------------------------------------------------------
    // MBR / superfloppy detection (evaluated after the LBA-0 read)
    // ------------------------------------------------------------------
    wire sig_ok  = (boot_sig == 16'hAA55);
    wire sf_type = (fs_type == 64'h4641543332202020);   // "FAT32   " at 0x52

    // partition entries: type at +4, starting LBA at +8 (little endian)
    wire p0_any = (pt0_lba != 32'd0);
    wire p1_any = (pt1_lba != 32'd0);
    wire p2_any = (pt2_lba != 32'd0);
    wire p3_any = (pt3_lba != 32'd0);
    wire mbr_any = p0_any || p1_any || p2_any || p3_any;
    wire [31:0] mbr_any_lba = p0_any ? pt0_lba :
                              p1_any ? pt1_lba :
                              p2_any ? pt2_lba : pt3_lba;

    // FAT32 partition types: 0x0B (CHS) and 0x0C (LBA)
    wire p0_fat = p0_any && ((pt0_type == 8'h0B) || (pt0_type == 8'h0C));
    wire p1_fat = p1_any && ((pt1_type == 8'h0B) || (pt1_type == 8'h0C));
    wire p2_fat = p2_any && ((pt2_type == 8'h0B) || (pt2_type == 8'h0C));
    wire p3_fat = p3_any && ((pt3_type == 8'h0B) || (pt3_type == 8'h0C));
    wire mbr_fat_any = p0_fat || p1_fat || p2_fat || p3_fat;
    wire [31:0] mbr_fat_lba = p0_fat ? pt0_lba :
                              p1_fat ? pt1_lba :
                              p2_fat ? pt2_lba : pt3_lba;

    // GPT protective MBR (type 0xEE) -- not supported
    wire mbr_gpt = (p0_any && (pt0_type == 8'hEE)) ||
                   (p1_any && (pt1_type == 8'hEE)) ||
                   (p2_any && (pt2_type == 8'hEE)) ||
                   (p3_any && (pt3_type == 8'hEE));

    // some tools put a FAT32 partition entry at start LBA 0 -> superfloppy
    wire mbr_zero_fat =
        (!p0_any && ((pt0_type == 8'h0B) || (pt0_type == 8'h0C))) ||
        (!p1_any && ((pt1_type == 8'h0B) || (pt1_type == 8'h0C))) ||
        (!p2_any && ((pt2_type == 8'h0B) || (pt2_type == 8'h0C))) ||
        (!p3_any && ((pt3_type == 8'h0B) || (pt3_type == 8'h0C)));

    // LBA 0 looks like a FAT32 boot sector: keep superfloppy working.  The
    // 0x52 "FAT32" string is the primary test; a fully valid BPB is also
    // accepted in case a formatter left that informational string blank.
    wire sf_detect = sf_type || bpb_ok;

    // FAT entry decoding (28 significant bits)
    wire [27:0] fat_next = fat_word;
    wire fat_is_eoc = (fat_next < 28'd2) || (fat_next >= 28'hFFFFFF8);

    // ------------------------------------------------------------------
    // watchdog / abort
    // ------------------------------------------------------------------
    wire in_data_state = (state == S_BOOT_DATA) || (state == S_DIR_DATA) ||
                         (state == S_FAT_DATA)  || (state == S_FILE_DATA);
    wire timeout_hit = (WAIT_TIMEOUT != 32'd0) && (wtimer >= WAIT_TIMEOUT) &&
                       (in_data_state || pending);

    // a sector request that was never answered (the SD driver drops requests
    // that arrive while it is not idle) is re-issued, up to RETRY_MAX times,
    // as long as no byte of the sector has arrived yet
    wire retry_due = (RETRY_TIMEOUT != 32'd0) && in_data_state &&
                     !sec_started && (retry_cnt < RETRY_MAX) &&
                     (wtimer >= RETRY_TIMEOUT);

    wire launch_scan = (state == S_IDLE) && sd_ready && (start || pending);

    // ------------------------------------------------------------------
    // single byte-paced FSM
    // ------------------------------------------------------------------
    always @(posedge clk) begin
        if (!resetn) begin
            state        <= S_IDLE;
            busy         <= 1'b0;
            done         <= 1'b0;
            error        <= 1'b0;
            sec_req      <= 1'b0;
            sec_addr     <= 32'd0;
            file_count   <= 8'd0;
            file_data    <= 8'd0;
            file_valid   <= 1'b0;
            file_done    <= 1'b0;
            file_error   <= 1'b0;
            mode         <= M_SEEK_ROMS;
            root_depth   <= 1'b0;
            ctx_file     <= 1'b0;
            pending      <= 1'b0;
            found        <= 1'b0;
            dir_end      <= 1'b0;
            dir_cluster  <= 32'd0;
            cur_cluster  <= 32'd0;
            found_cluster<= 32'd0;
            sec_lba      <= 32'd0;
            sec_left     <= 8'd0;
            bcnt         <= 10'd0;
            e_name       <= 88'd0;
            e_attr       <= 6'd0;
            e_clu_hi     <= 16'd0;
            e_clu_lo     <= 16'd0;
            e_size_hi    <= 24'd0;
            fat_word     <= 28'd0;
            rd_left      <= 32'd0;
            wtimer       <= 32'd0;
            bpb_bps      <= 16'd0;
            bpb_spc      <= 8'd0;
            bpb_rsvd     <= 16'd0;
            bpb_nfats    <= 8'd0;
            bpb_rootent  <= 16'd0;
            bpb_tot16    <= 16'd0;
            bpb_fsz16    <= 16'd0;
            bpb_tot32    <= 32'd0;
            bpb_fsz32    <= 32'd0;
            bpb_rootclus <= 32'd0;
            exfat_sig    <= 64'd0;
            boot_sig     <= 16'd0;
            spc          <= 8'd0;
            spc_shift    <= 3'd0;
            fat_start    <= 32'd0;
            data_start   <= 32'd0;
            root_cluster <= 32'd0;
            phase        <= 1'b0;
            vol_base     <= 32'd0;
            fs_type      <= 64'd0;
            pt0_type     <= 8'd0;
            pt1_type     <= 8'd0;
            pt2_type     <= 8'd0;
            pt3_type     <= 8'd0;
            pt0_lba      <= 32'd0;
            pt1_lba      <= 32'd0;
            pt2_lba      <= 32'd0;
            pt3_lba      <= 32'd0;
            retry_cnt    <= 4'd0;
            sec_started  <= 1'b0;
            why          <= 4'd0;
        end else begin
            // ---- default pulse outputs ------------------------------
            sec_req    <= 1'b0;
            file_done  <= 1'b0;
            file_valid <= 1'b0;

            // ---- watchdog timer -------------------------------------
            // FIXPROBE: the watchdog must idle at zero while no sector
            // request is outstanding.  Before the fix the timer free-ran in
            // S_IDLE, so any dwell longer than WAIT_TIMEOUT (2^26 clk =
            // 3.10 s at 21.635 MHz) -- e.g. the seconds the user spends
            // looking at the game menu -- left `wtimer` above the limit, and
            // the first cycle in S_FILE_DATA then looked like a watchdog
            // expiry: file_error + file_done with zero bytes for a perfectly
            // healthy card.  Keeping `pending` in the condition preserves the
            // WAIT_TIMEOUT for a scan start that never gets sd_ready.
            if (start || sec_req || sec_valid || sec_end ||
                (!in_data_state && !pending))
                wtimer <= 32'd0;
            else
                wtimer <= wtimer + 32'd1;

            // ---- sector byte counter --------------------------------
            if ((state == S_BOOT_REQ) || (state == S_DIR_REQ) ||
                (state == S_FAT_REQ)  || (state == S_FILE_REQ)) begin
                bcnt        <= 10'd0;
                sec_started <= 1'b0;
                retry_cnt   <= 4'd0;
            end else if (sec_valid) begin
                bcnt        <= bcnt + 10'd1;
                sec_started <= 1'b1;
            end

            // ---- watchdog abort (highest priority) ------------------
            if (timeout_hit) begin
                busy       <= 1'b0;
                file_valid <= 1'b0;
                pending    <= 1'b0;
                if (state == S_FILE_DATA) begin
                    file_error <= 1'b1;
                    file_done  <= 1'b1;
                    why        <= 4'd4;      // sector watchdog: no data at all
                    state      <= S_IDLE;
                end else begin
                    error <= 1'b1;
                    done  <= 1'b0;
                    state <= S_IDLE;
                end
            end else if (retry_due) begin
                // ---- re-issue a request that produced no data ----------
                sec_req   <= 1'b1;
                retry_cnt <= retry_cnt + 4'd1;
            end else begin
                // ---- main FSM ---------------------------------------
                case (state)
                // =================================================
                S_IDLE: begin
                    if (launch_scan) begin
                        busy       <= 1'b1;
                        done       <= 1'b0;
                        error      <= 1'b0;
                        pending    <= 1'b0;
                        file_error <= 1'b0;
                        file_valid <= 1'b0;
                        file_count <= 8'd0;
                        mode       <= M_SEEK_ROMS;
                        root_depth <= 1'b0;
                        ctx_file   <= 1'b0;
                        phase      <= 1'b0;   // read LBA 0 first, then decide
                        vol_base   <= 32'd0;
                        state      <= S_BOOT_REQ;
                    end else if (start && !sd_ready) begin
                        // remember the request until the card is ready
                        pending <= 1'b1;
                    end else if (read_start && done) begin
                        file_error <= 1'b0;
                        why        <= 4'd0;
                        if ({2'b00, read_sel} < file_count) begin
                            cur_cluster <= meta_sel[63:32];
                            rd_left     <= meta_sel[31:0];
                            if (meta_sel[31:0] == 32'd0) begin
                                state <= S_FILE_END;   // zero-length file
                            end else if (meta_sel[63:32] < 32'd2) begin
                                // corrupt entry: non-zero size but no first cluster
                                file_error <= 1'b1;
                                why        <= 4'd2;
                                state      <= S_FILE_END;
                            end else begin
                                busy     <= 1'b1;
                                sec_lba  <= cluster_lba(meta_sel[63:32]);
                                sec_left <= spc;
                                state    <= S_FILE_REQ;
                            end
                        end else begin
                            // caller asked for a non-existent entry
                            file_error <= 1'b1;
                            why        <= 4'd1;
                            state      <= S_FILE_END;
                        end
                    end
                end
                // =================================================
                S_BOOT_REQ: begin
                    sec_req  <= 1'b1;
                    // phase 0: LBA 0 (MBR or superfloppy boot sector)
                    // phase 1: BPB at the partition start
                    sec_addr <= phase ? vol_base : 32'd0;
                    state    <= S_BOOT_DATA;
                end
                // =================================================
                S_BOOT_DATA: begin
                    if (sec_valid) begin
                        // little-endian 16/32-bit fields, explicit byte lanes
                        case (bcnt)
                        10'd11:  bpb_bps[7:0]      <= sec_data;
                        10'd12:  bpb_bps[15:8]     <= sec_data;
                        10'd13:  bpb_spc           <= sec_data;
                        10'd14:  bpb_rsvd[7:0]     <= sec_data;
                        10'd15:  bpb_rsvd[15:8]    <= sec_data;
                        10'd16:  bpb_nfats         <= sec_data;
                        10'd17:  bpb_rootent[7:0]  <= sec_data;
                        10'd18:  bpb_rootent[15:8] <= sec_data;
                        10'd19:  bpb_tot16[7:0]    <= sec_data;
                        10'd20:  bpb_tot16[15:8]   <= sec_data;
                        10'd22:  bpb_fsz16[7:0]    <= sec_data;
                        10'd23:  bpb_fsz16[15:8]   <= sec_data;
                        10'd32:  bpb_tot32[7:0]    <= sec_data;
                        10'd33:  bpb_tot32[15:8]   <= sec_data;
                        10'd34:  bpb_tot32[23:16]  <= sec_data;
                        10'd35:  bpb_tot32[31:24]  <= sec_data;
                        10'd36:  bpb_fsz32[7:0]    <= sec_data;
                        10'd37:  bpb_fsz32[15:8]   <= sec_data;
                        10'd38:  bpb_fsz32[23:16]  <= sec_data;
                        10'd39:  bpb_fsz32[31:24]  <= sec_data;
                        10'd44:  bpb_rootclus[7:0]   <= sec_data;
                        10'd45:  bpb_rootclus[15:8]  <= sec_data;
                        10'd46:  bpb_rootclus[23:16] <= sec_data;
                        10'd47:  bpb_rootclus[31:24] <= sec_data;
                        10'd510: boot_sig[7:0]     <= sec_data;   // 0x55
                        10'd511: boot_sig[15:8]    <= sec_data;   // 0xAA
                        default: ; // unused bytes
                        endcase
                        if (bcnt >= 10'd3 && bcnt <= 10'd10)
                            exfat_sig <= {exfat_sig[55:0], sec_data};
                        // MBR material is only meaningful on the first read
                        if (!phase) begin
                            if (bcnt >= 10'd82 && bcnt <= 10'd89)
                                fs_type <= {fs_type[55:0], sec_data};
                            case (bcnt)
                            10'd450: pt0_type       <= sec_data;
                            10'd454: pt0_lba[7:0]   <= sec_data;
                            10'd455: pt0_lba[15:8]  <= sec_data;
                            10'd456: pt0_lba[23:16] <= sec_data;
                            10'd457: pt0_lba[31:24] <= sec_data;
                            10'd466: pt1_type       <= sec_data;
                            10'd470: pt1_lba[7:0]   <= sec_data;
                            10'd471: pt1_lba[15:8]  <= sec_data;
                            10'd472: pt1_lba[23:16] <= sec_data;
                            10'd473: pt1_lba[31:24] <= sec_data;
                            10'd482: pt2_type       <= sec_data;
                            10'd486: pt2_lba[7:0]   <= sec_data;
                            10'd487: pt2_lba[15:8]  <= sec_data;
                            10'd488: pt2_lba[23:16] <= sec_data;
                            10'd489: pt2_lba[31:24] <= sec_data;
                            10'd498: pt3_type       <= sec_data;
                            10'd502: pt3_lba[7:0]   <= sec_data;
                            10'd503: pt3_lba[15:8]  <= sec_data;
                            10'd504: pt3_lba[23:16] <= sec_data;
                            10'd505: pt3_lba[31:24] <= sec_data;
                            default: ;
                            endcase
                        end
                    end
                    if (sec_end)
                        state <= S_BOOT_CHK;
                end
                // =================================================
                S_BOOT_CHK: begin
                    if (!sig_ok) begin
                        error <= 1'b1;
                        busy  <= 1'b0;
                        state <= S_IDLE;
                    end else if (!phase) begin
                        // ---- decide how LBA 0 is to be interpreted ----------
                        if (sf_detect) begin
                            // superfloppy: LBA 0 itself is the FAT32 boot sector
                            if (bpb_ok) begin
                                vol_base <= 32'd0;
                                state    <= S_BOOT_COMMIT;
                            end else begin
                                error <= 1'b1;
                                busy  <= 1'b0;
                                state <= S_IDLE;
                            end
                        end else if (mbr_fat_any) begin
                            // MBR: BPB starts at the first FAT32 (0x0B/0x0C)
                            // partition entry
                            vol_base <= mbr_fat_lba;
                            phase    <= 1'b1;
                            state    <= S_BOOT_REQ;
                        end else if (mbr_gpt) begin
                            // GPT protective MBR: GPT/exFAT are not supported
                            error <= 1'b1;
                            busy  <= 1'b0;
                            state <= S_IDLE;
                        end else if (mbr_zero_fat) begin
                            // FAT32-typed partition entry at LBA 0: some tools
                            // produce that for a superfloppy
                            if (bpb_ok) begin
                                vol_base <= 32'd0;
                                state    <= S_BOOT_COMMIT;
                            end else begin
                                error <= 1'b1;
                                busy  <= 1'b0;
                                state <= S_IDLE;
                            end
                        end else if (mbr_any) begin
                            // a partition exists but is not FAT32-typed: read
                            // its BPB so the validation below reports the error
                            vol_base <= mbr_any_lba;
                            phase    <= 1'b1;
                            state    <= S_BOOT_REQ;
                        end else begin
                            error <= 1'b1;
                            busy  <= 1'b0;
                            state <= S_IDLE;
                        end
                    end else begin
                        // ---- validate the BPB read at vol_base --------------
                        if (bpb_ok) begin
                            state <= S_BOOT_COMMIT;
                        end else begin
                            error <= 1'b1;
                            busy  <= 1'b0;
                            state <= S_IDLE;
                        end
                    end
                end
                // =================================================
                S_BOOT_COMMIT: begin
                    // vol_base is added exactly once, here, so every later
                    // FAT/cluster LBA is automatically relative to the volume
                    spc          <= bpb_spc;
                    fat_start    <= vol_base + {16'd0, bpb_rsvd};
                    data_start   <= vol_base + data_rel;
                    root_cluster <= bpb_rootclus;
                    dir_cluster  <= bpb_rootclus;
                    mode         <= M_SEEK_ROMS;
                    root_depth   <= 1'b0;
                    case (bpb_spc)
                    8'd1:   spc_shift <= 3'd0;
                    8'd2:   spc_shift <= 3'd1;
                    8'd4:   spc_shift <= 3'd2;
                    8'd8:   spc_shift <= 3'd3;
                    8'd16:  spc_shift <= 3'd4;
                    8'd32:  spc_shift <= 3'd5;
                    8'd64:  spc_shift <= 3'd6;
                    default: spc_shift <= 3'd7;   // 128
                    endcase
                    state <= S_DIR_BEGIN;
                end
                // =================================================
                S_DIR_BEGIN: begin
                    cur_cluster <= dir_cluster;
                    sec_left    <= spc;
                    sec_lba     <= cluster_lba(dir_cluster);
                    found       <= 1'b0;
                    dir_end     <= 1'b0;
                    state       <= S_DIR_REQ;
                end
                // =================================================
                S_DIR_REQ: begin
                    sec_req  <= 1'b1;
                    sec_addr <= sec_lba;
                    state    <= S_DIR_DATA;
                end
                // =================================================
                S_DIR_DATA: begin
                    if (sec_valid) begin
                        // assemble the 32-byte entry
                        if (bcnt[4:0] == 5'd0) begin
                            if (sec_data == 8'h00)
                                dir_end <= 1'b1;
                            e_name <= {80'd0, sec_data};
                        end else if (bcnt[4:0] <= 5'd10) begin
                            e_name <= {e_name[79:0], sec_data};
                        end
                        if (bcnt[4:0] == 5'd11) begin
                            e_attr <= sec_data[5:0];
                        end else if (bcnt[4:0] == 5'd20) begin
                            e_clu_hi[7:0] <= sec_data;
                        end else if (bcnt[4:0] == 5'd21) begin
                            e_clu_hi[15:8] <= sec_data;
                        end else if (bcnt[4:0] == 5'd26) begin
                            e_clu_lo[7:0] <= sec_data;
                        end else if (bcnt[4:0] == 5'd27) begin
                            e_clu_lo[15:8] <= sec_data;
                        end else if (bcnt[4:0] == 5'd28) begin
                            e_size_hi[7:0] <= sec_data;      // LSB of file_size
                        end else if (bcnt[4:0] == 5'd29) begin
                            e_size_hi[15:8] <= sec_data;
                        end else if (bcnt[4:0] == 5'd30) begin
                            e_size_hi[23:16] <= sec_data;
                        end
                        // evaluate a completed entry on its last byte
                        if ((bcnt[4:0] == 5'd31) && !dir_end) begin
                            if ((mode == M_ENUM_DIR) || (mode == M_ENUM_ROOT)) begin
                                if (ent_ok && !ent_dir && ext_is_nes &&
                                    (file_count < 8'd64)) begin
                                    name_words[file_count[5:0]] <= disp_name;
                                    file_meta[file_count[5:0]]  <= {ent_clu, ent_size};
                                    size_kb_ram[file_count[5:0]] <= ent_size_kb;
                                    file_count <= file_count + 8'd1;
                                end
                            end else begin
                                if (ent_ok && ent_dir && !found &&
                                    (((mode == M_SEEK_ROMS) && nm_roms) ||
                                     ((mode == M_SEEK_NES)  && nm_nes))) begin
                                    found         <= 1'b1;
                                    found_cluster <= ent_clu;
                                end
                            end
                        end
                    end
                    if (sec_end) begin
                        if (dir_end || found) begin
                            state <= S_DIR_DONE;
                        end else if (sec_left > 8'd1) begin
                            sec_left <= sec_left - 8'd1;
                            sec_lba  <= sec_lba + 32'd1;
                            state    <= S_DIR_REQ;
                        end else begin
                            ctx_file <= 1'b0;
                            state    <= S_FAT_REQ;
                        end
                    end
                end
                // =================================================
                S_FAT_REQ: begin
                    sec_req  <= 1'b1;
                    sec_addr <= fat_start + (cur_cluster >> 7);
                    state    <= S_FAT_DATA;
                end
                // =================================================
                S_FAT_DATA: begin
                    if (sec_valid && (bcnt[8:2] == cur_cluster[6:0])) begin
                        case (bcnt[1:0])
                        2'd0: fat_word[7:0]   <= sec_data;
                        2'd1: fat_word[15:8]  <= sec_data;
                        2'd2: fat_word[23:16] <= sec_data;
                        2'd3: fat_word[27:24] <= sec_data[3:0];
                        endcase
                    end
                    if (sec_end)
                        state <= S_FAT_CHK;
                end
                // =================================================
                S_FAT_CHK: begin
                    if (fat_is_eoc) begin
                        if (ctx_file) begin
                            file_error <= 1'b1;
                            why        <= 4'd3;
                            state      <= S_FILE_END;
                        end else begin
                            state <= S_DIR_DONE;
                        end
                    end else begin
                        cur_cluster <= {4'b0000, fat_next};
                        sec_left    <= spc;
                        sec_lba     <= cluster_lba({4'b0000, fat_next});
                        if (ctx_file)
                            state <= S_FILE_REQ;
                        else
                            state <= S_DIR_REQ;
                    end
                end
                // =================================================
                S_DIR_DONE: begin
                    case (mode)
                    M_SEEK_ROMS: begin
                        if (found) begin
                            dir_cluster <= found_cluster;
                            mode        <= M_SEEK_NES;
                            root_depth  <= 1'b0;
                        end else begin
                            // no /ROMS: try /NES at the root
                            dir_cluster <= root_cluster;
                            mode        <= M_SEEK_NES;
                            root_depth  <= 1'b1;
                        end
                        state <= S_DIR_BEGIN;
                    end
                    M_SEEK_NES: begin
                        if (found) begin
                            dir_cluster <= found_cluster;
                            mode        <= M_ENUM_DIR;
                            state       <= S_DIR_BEGIN;
                        end else if (!root_depth) begin
                            // no /ROMS/NES: try /NES at the root
                            dir_cluster <= root_cluster;
                            root_depth  <= 1'b1;
                            state       <= S_DIR_BEGIN;
                        end else begin
                            // neither exists: enumerate the root directory
                            dir_cluster <= root_cluster;
                            mode        <= M_ENUM_ROOT;
                            state       <= S_DIR_BEGIN;
                        end
                    end
                    default: begin      // M_ENUM_DIR / M_ENUM_ROOT
                        state <= S_FINISH;
                    end
                    endcase
                end
                // =================================================
                S_FILE_REQ: begin
                    sec_req  <= 1'b1;
                    sec_addr <= sec_lba;
                    state    <= S_FILE_DATA;
                end
                // =================================================
                S_FILE_DATA: begin
                    if (sec_valid && (rd_left != 32'd0)) begin
                        file_data <= sec_data;
                        file_valid <= 1'b1;
                        rd_left   <= rd_left - 32'd1;
                    end
                    if (sec_end) begin
                        if ((rd_left == 32'd0) ||
                            (sec_valid && (rd_left == 32'd1))) begin
                            state <= S_FILE_END;
                        end else if (sec_left > 8'd1) begin
                            sec_left <= sec_left - 8'd1;
                            sec_lba  <= sec_lba + 32'd1;
                            state    <= S_FILE_REQ;
                        end else begin
                            ctx_file <= 1'b1;
                            state    <= S_FAT_REQ;
                        end
                    end
                end
                // =================================================
                S_FILE_END: begin
                    busy       <= 1'b0;
                    file_valid <= 1'b0;
                    file_done  <= 1'b1;
                    state      <= S_IDLE;
                end
                // =================================================
                S_FINISH: begin
                    busy  <= 1'b0;
                    done  <= 1'b1;
                    state <= S_IDLE;
                end
                // =================================================
                default: begin
                    state <= S_IDLE;
                end
                endcase
            end
        end
    end

endmodule
