// =============================================================================
// cart_sdram_wide.v - cartridge backing store on the M12L64322A, full 1 MB map.
//
// A REPLACEMENT for rtl/board/cart_sdram.v: identical port list, identical timing
// contract, identical board pins.  It IS the cartridge in the current build -
// rtl/board/top.v instantiates it as `u_cart`, and the swap was the one-line
// change:
//
//     cart_sdram      u_cart ( ... );      ->   cart_sdram_wide u_cart ( ... );
//
// rtl/board/cart_sdram.v is retired (no longer instantiated anywhere) and kept
// only for reference; the BUG FIXED section below is what this map corrects.  The
// module name is unique (cart_sdram_wide) so it does not clash with it.
//
// =============================================================================
// WHAT CHANGES vs. cart_sdram.v (only the logical map - not the timing, not the
// pins, not the reset/init behaviour, not the "one byte per 32-bit word" rule)
// =============================================================================
// cart_sdram.v used 806 KB of the 1 MB that the two NES-visible DRAM banks
// offer, and its RAM window had an aliasing bug (CHR-RAM overlapped save RAM).
// This module re-plans the map to use the whole 1 MB and puts every RAM type in
// its own non-overlapping slot:
//
//   region     cart byte address (from rtl/vendor/nestang/cart.sv)   logical   size
//   ---------- ---------------------------------------------------   --------  ------
//   PRG ROM    0x000000..0x07FFFF  (0x080000..0x1FFFFF fold onto it)   512 KB
//   CHR ROM    0x200000..0x277FFF  (0x278000..0x2FFFFF wrap onto it)   480 KB
//   VRAM       0x300000..0x3007FF  (+ 2 KB of unused window)             2 KB
//   WRAM       0x380000..0x3807FF  (prg_ain < 0x2000, + 2 KB window)     2 KB
//   SRAM       0x3C0000..0x3C1FFF  (8 KB save RAM)                       8 KB
//   CHR-RAM    0x3FE000..0x3FFFFF  (8 KB of writable CHR)                8 KB
//   scratch    other 0x3xxxxx cart addresses, never produced by a      (4 KB)
//              mapper in this tree: defined, harmless landing area
//   reserved   -                                                    (4 KB)
//
// -----------------------------------------------------------------------------
// ARITHMETIC - every index below is a 20-bit *word* index, so the check is that
// the top index is < 2^20 = 1,048,576 and that the ranges are disjoint.
// -----------------------------------------------------------------------------
// The controller is given a BYTE address whose [1:0] is the lane inside a 32-bit
// word.  We keep one NES byte per 32-bit word (lane 0, lane field always 0) for
// the reason spelled out in cart_sdram.v: the baseboard ties DQM[3:0] to GND, so
// a write always hits the whole word.  One byte per word therefore makes every
// access a whole-word access and is safe whether or not DQM is really wired.
//
//   capacity = 2 banks x 2048 rows x 256 columns x 1 byte = 1,048,576 bytes
//            = 1024 KB = 2^20 word indices, valid range 0x00000..0xFFFFF.
//
//   PRG   512 KB = 524,288 = 0x80000 words : 0x00000..0x7FFFF  (top 0x7FFFF)
//   CHR   480 KB = 491,520 = 0x78000 words : 0x80000..0xF7FFF
//   VRAM    2 KB =   2,048 = 0x00800 words : 0xF8000..0xF87FF  (4 KB window)
//   WRAM    2 KB =   2,048 = 0x00800 words : 0xF9000..0xF907FF (4 KB window)
//   SRAM    8 KB =   8,192 = 0x02000 words : 0xFA000..0xFBFFF
//   CHR-RAM 8 KB =   8,192 = 0x02000 words : 0xFC000..0xFDFFF
//   scratch 4 KB =   4,096 = 0x01000 words : 0xFE000..0xFEFFF
//   spare   4 KB =   4,096 = 0x01000 words : 0xFF000..0xFFFFF
//   window  (the parts of the VRAM/WRAM 4 KB windows the console never drives:
//            0xF8800..0xF8FFF and 0xF90800..0xF9FFF, 2 KB each)
//
//   base arithmetic (each base is exactly the sum of the sizes before it):
//     0x00000                      PRG start
//    + 0x80000 = 0x80000           CHR start
//    + 0x78000 = 0xF8000           VRAM start
//    + 0x01000 = 0xF9000           WRAM start
//    + 0x01000 = 0xFA000           SRAM start
//    + 0x02000 = 0xFC000           CHR-RAM start
//    + 0x02000 = 0xFE000           scratch start
//    + 0x01000 = 0xFF000           spare start
//    + 0x01000 = 0x100000          = 2^20  <- exactly the end of the 1 MB space
//   (PRG 512 + CHR 480 + VRAM 4 + WRAM 4 + SRAM 8 + CHR-RAM 8 + scratch 4
//    + spare 4 = 1024 KB).  The bases are strictly increasing and every range is
//   closed at its end, so no two regions can overlap; the highest index used by
//   any region is 0xFFFFF = 1,048,575 < 2^20.
//
//   Cart-address decode: cart.sv folds the two ROM areas and the four RAM types
//   into disjoint *cart* addresses, so the decode below is a pure address mux:
//     a[21:20] = 00/01 -> PRG, 10 -> CHR, 11 -> one of the four RAM types
//   selected by a[19:16].  Only 4 values of a[19:16] are ever produced by the
//   mappers in rtl/vendor/nestang (0x0 VRAM, 0x8 WRAM, 0xC save RAM,
//   0xF CHR-RAM - checked across every mapper, including MMC3's TQROM/MMC6
//   CHR-RAM addresses 0x3FE000..0x3FFFFF); everything else lands in `scratch`.
//
//   PRG masking: the loader only ever writes prg_size <= 512 KB (boot_ctrl
//   rejects prg_size code > 5) and cart.sv masks prg_aout with prg_mask, so
//   dropping a[20:19] is exact for every supported image; a >512 KB image
//   (rejected earlier in the boot chain) would fold, not corrupt RAM.
//   CHR masking: 480 KB is not a power of two, so offsets >= 0x78000 wrap modulo
//   480 KB (a[18:15] == 4'b1111 -> drop to the base).  This is unreachable today
//   (boot_ctrl accepts chr_size <= 256 KB, and the SD loader writes CHR at
//   0x200000..0x23FFFF) and it is deliberate that the wrap stays *inside* the
//   CHR window: a 512 KB CHR image (chr_size code 6) would lose its last 32 KB
//   but could never overwrite VRAM/WRAM/SRAM/CHR-RAM.  See "REAL-HARDWARE RISK"
//   below before raising boot_ctrl's CHR limit.
//
// =============================================================================
// BUG FIXED vs. the cart_sdram.v RAM WINDOW
// =============================================================================
// cart_sdram.v computed the RAM window as 0xC0000 + (a[19:16] << 11) + a[12:0],
// i.e. 8 KB per a[19:16] value starting at 0xC0000.  The save RAM (a[19:16] =
// 0xC, 8 KB = 0xC6000..0xC7FFF) and CHR-RAM (a[19:16] = 0xF, 0xC7800..0xC97FF)
// therefore *overlapped* in 0xC7800..0xC7FFF: save-RAM bytes 0x1800..0x1FFF
// aliased the first 2 KB of CHR-RAM.  Any game with both battery RAM and CHR-RAM
// (or a mapper that maps CHR-RAM there) would corrupt one with the other.  In
// this map save RAM is 0xFA000..0xFBFFF and CHR-RAM 0xFC000..0xFDFFF: disjoint.
//
// =============================================================================
// TIMING CONTRACT - UNCHANGED (this is what makes it a drop-in)
// =============================================================================
//   * clk = clk_nes (21.6346 MHz), clkref toggles every clk edge, read data is
//     valid on the second clk_nes sampling edge after the request edge, for BOTH
//     ports and for EVERY navigable address (the map is pure combinational
//     address translation in front of the same controller slots) - port A and
//     port B see the same memory with one slot of latency, exactly as with
//     cart_sdram.v.  sim/sdram/tb_cart_wide.v checks this per region and per
//     port, against the NESTang reference model sdram_sim.v.
//   * init_busy = 1 while the 200 us DRAM power-on sequence runs (the controller
//     ignores requests until it finishes - see INTEGRATION NOTE below).
//   * The RV ("RISC-V") channel of the controller is tied off exactly as in
//     cart_sdram.v, so banks 2/3 stay unused.  Why that is *not* a missed
//     capacity win is analysed and measured in sim/sdram/README.md ("Phase 2"):
//     the RV slot returns read data 9 fclk after the request (ACTIVE at
//     cycle[2], CAS at cycle[4], capture in the next slot's cycle[1]), i.e. the
//     4th clk_nes sampling edge, while the NES bus contract is the 2nd - so no
//     NES-visible region can be backed by it without changing the controller or
//     the core.  This module therefore keeps the whole 22-bit address space on
//     the two NES-port DRAM banks.
//
// =============================================================================
// INTEGRATION NOTE (how top.v hooks it up - same contract as cart_sdram.v)
// =============================================================================
// The controller drops requests until its power-on init finishes (200 us with the
// default PWR_ON_US).  If the ROM loader started streaming earlier, the first
// ~200 us of cartridge writes would be lost.  There are two ways out: hold the
// NES/cartridge reset until ~init_busy (resetn_nes = sys_resetn & ~sdram_busy), or
// drop PWR_ON_US to ~20 us - legitimate here because FPGA configuration already
// takes ms, so the DRAM's own 200 us power-up requirement is satisfied long before
// CKE/CS# are driven (they are hard-wired on this board).  top.v takes the first
// option: boot_ctrl's resetn is sys_resetn & ~sdram_init_busy, so nothing touches
// the cartridge before init finishes.  The parameter is kept (same name, same
// default) so the drop-in swap did not change the boot timing.
//
// CS# and CKE are hard-wired on the baseboard (CS# to GND, CKE to 3V3), so the
// controller's outputs for them are left unconnected, exactly as in cart_sdram.v.
// =============================================================================
`timescale 1ns / 1ps

module cart_sdram_wide #(
    // 200 us power-on wait, same name/default as cart_sdram.v.  See the
    // INTEGRATION NOTE above.
    parameter integer PWR_ON_US = 200
) (
    input  wire        clk,          // 21.6346 MHz NES clock
    input  wire        resetn,
    input  wire        clkref,       // toggles every clk edge (NES/2)

    // same ports as cart_mem / cart_sdram
    input  wire [21:0] addrA,
    input  wire        weA,
    input  wire [7:0]  dinA,
    input  wire        oeA,
    output wire [7:0]  doutA,

    input  wire [21:0] addrB,
    input  wire        weB,
    input  wire [7:0]  dinB,
    input  wire        oeB,
    output wire [7:0]  doutB,

    // status
    output wire        init_busy,    // 1 while the DRAM power-on sequence runs

    // physical DRAM (only the signals that are actually routed on this board)
    inout  wire [31:0] sdram_dq,
    output wire [10:0] sdram_a,
    output wire [1:0]  sdram_ba,
    output wire        sdram_nwe,
    output wire        sdram_ncas,
    output wire        sdram_nras,
    output wire        sdram_clk
);

    // -------------------------------------------------------------------------
    // logical region bases (word indices, 20 bits) - see the header arithmetic
    // -------------------------------------------------------------------------
    localparam [19:0] IDX_PRG     = 20'h00000;   // 512 KB  PRG ROM
    localparam [19:0] IDX_CHR     = 20'h80000;   // 480 KB  CHR ROM
    localparam [19:0] IDX_VRAM    = 20'hF8000;   // 4 KB window (2 KB used)
    localparam [19:0] IDX_WRAM    = 20'hF9000;   // 4 KB window (2 KB used)
    localparam [19:0] IDX_SRAM    = 20'hFA000;   // 8 KB    save RAM
    localparam [19:0] IDX_CHRRAM  = 20'hFC000;   // 8 KB    writable CHR
    localparam [19:0] IDX_SCRATCH = 20'hFE000;   // 4 KB    unmapped cart space
    // 0xFF000..0xFFFFF (4 KB) stays unused/reserved.

    // -------------------------------------------------------------------------
    // cart byte address -> logical word index
    //   one NES byte per 32-bit word -> the returned index IS the word index and
    //   the lane field handed to the controller is always 2'b00 (lane 0).
    // -------------------------------------------------------------------------
    function [19:0] cart_index(input [21:0] a);
        begin
            case (a[21:20])
            // ---- PRG ROM: 0x000000..0x1FFFFF all fold into 512 KB -----------
            2'b00, 2'b01: cart_index = IDX_PRG + {1'b0, a[18:0]};

            // ---- CHR ROM: 0x200000..0x2FFFFF, 480 KB, wrap at 0x78000 ------
            2'b10: begin
                if (a[18:15] == 4'b1111)          // offset >= 0x78000: wrap
                    cart_index = IDX_CHR + {5'd0, a[14:0]};
                else
                    cart_index = IDX_CHR + {1'b0, a[18:0]};
            end

            // ---- RAM window: 0x300000..0x3FFFFF, decoded on a[19:16] ------
            default: begin
                case (a[19:16])
                4'h0:    cart_index = IDX_VRAM    + {8'd0, a[11:0]};  // 0x300000
                4'h8:    cart_index = IDX_WRAM    + {8'd0, a[11:0]};  // 0x380000
                4'hC:    cart_index = IDX_SRAM    + {7'd0, a[12:0]};  // 0x3C0000
                4'hF:    cart_index = IDX_CHRRAM  + {7'd0, a[12:0]};  // 0x3FE000
                default: cart_index = IDX_SCRATCH + {8'd0, a[11:0]};  // unmapped
                endcase
            end
            endcase
        end
    endfunction

    // Controller byte address: {word index, lane 0}.  Shifting the index left by
    // two puts it into addr[21:2]; addr[1:0] = 0 selects lane 0, which is the
    // only lane this map ever writes (a whole-word write stores the same byte in
    // the other three lanes, harmlessly).
    wire [21:0] waA = {cart_index(addrA), 2'b00};
    wire [21:0] waB = {cart_index(addrB), 2'b00};

    // -------------------------------------------------------------------------
    // 3 x clk_nes clock for the controller (same PLL arrangement as cart_sdram)
    // -------------------------------------------------------------------------
    wire clk_sdram;
    wire pll_locked;

    sdram_clkgen u_clk (
        .clk_nes    (clk),
        .clk_sdram  (clk_sdram),
        .sdram_clk  (sdram_clk),
        .locked     (pll_locked)
    );

    // -------------------------------------------------------------------------
    // the controller (unmodified ported NESTang sdram_nes.v)
    // -------------------------------------------------------------------------
    wire [3:0] dqm_unused;
    wire [7:0] dA, dB;

    sdram_ctrl #(
        .PWR_ON_US (PWR_ON_US)
    ) u_ctrl (
        .SDRAM_DQ      (sdram_dq),
        .SDRAM_A       (sdram_a),
        .SDRAM_DQM     (dqm_unused),      // not routed on this board (tied GND)
        .SDRAM_BA      (sdram_ba),
        .SDRAM_nCS     (),                // tied to GND on the baseboard
        .SDRAM_nWE     (sdram_nwe),
        .SDRAM_nRAS    (sdram_nras),
        .SDRAM_nCAS    (sdram_ncas),
        .SDRAM_CKE     (),                // tied to 3V3 on the baseboard

        .clk           (clk_sdram),
        .resetn        (resetn & pll_locked),
        .clkref        (clkref),
        .busy          (init_busy),

        .addrA         (waA),
        .weA           (weA),
        .dinA          (dinA),
        .oeA           (oeA),
        .doutA         (dA),

        .addrB         (waB),
        .weB           (weB),
        .dinB          (dinB),
        .oeB           (oeB),
        .doutB         (dB),

        // RV port (DRAM banks 2/3) unused, tied off so it prunes away.  See the
        // header and sim/sdram/README.md for the analysis of why it cannot back
        // any NES-visible region with the 2-edge latency contract.
        .rv_addr       (20'd0),
        .rv_din        (16'd0),
        .rv_ds         (2'd0),
        .rv_dout       (),
        .rv_req        (1'b0),
        .rv_req_ack    (),
        .rv_we         (1'b0)
    );

    assign doutA = dA;
    assign doutB = dB;

endmodule
