// -----------------------------------------------------------------------------
// cart_sdram - cartridge backing store on the core board's M12L64322A SDRAM.
//
// NO LONGER INSTANTIATED.  rtl/sdram/cart_sdram_wide.v replaced this module as
// `u_cart` in top.v - same port list, same timing contract, same pins - and that
// map also fixes the save-RAM / CHR-RAM aliasing bug described below.  This file
// is kept for reference only (the Makefile still compiles it, nothing uses it).
//
// Drop-in replacement for rtl/board/cart_mem.v (the BRAM cartridge, also retired):
// identical port list and timing contract (byte-address ports A/B, `clk` = NES
// clock, `clkref` = NES/2 phase reference, read data valid on the second clk_nes
// edge after the request), so top.v only has to swap the instance.
//
// WHY ONE BYTE PER 32-BIT WORD
// ----------------------------
// The XI050AB baseboard hard-wires the DRAM's byte masks to ground: the vendor's
// own sdram_test top.xdc has
//     # set_property ... [get_ports {o_sdram_dqm[3:0]}]  #恒GND
// i.e. DQM is not routed to the FPGA at all.  Every write therefore becomes a
// full 32-bit word write, so byte-granular writes (which the NES does a lot:
// VRAM, PRG RAM, SRAM) would clobber their neighbours.
//
// Storing one byte per word in DQ[7:0] makes every access a whole-word access, so
// the missing masks cannot matter - and it is safe whether or not DQM turns out
// to be wired.  Cost: only 1 of every 4 bytes in the 8 MB part is addressable, so
// the cartridge sees 2 banks x 2048 rows x 256 columns = 1 M words = 1 MB of
// usable NES bytes (index range 0x00000..0xFFFFF).  This map uses an 806 KB index
// span, i.e. 788 KB of distinct regions (2 KB of it is shared by SRAM and CHR-RAM,
// see below).
//
// BYTE ADDRESS -> WORD ADDRESS
//     cart space (22 bits, see rtl/vendor/nestang/cart.sv)
//       0x000000 +  PRG ROM, 512 KB              ->  word 0x00000 + a[18:0]
//       0x200000 +  CHR ROM, 256 KB used (the    ->  word 0x80000 + a[18:0]
//                   rest of the 1 MB window
//                   aliases it)
//       0x300000    VRAM 2 KB                    ->  word 0xC0000 + a[12:0]
//       0x380000    WRAM 2 KB                    ->  word 0xC4000 + a[12:0]
//       0x3C0000    SRAM 8 KB                    ->  word 0xC6000 + a[12:0]
//       0x3FE000    CHR-RAM 8 KB                 ->  word 0xC7800 + a[12:0]
//     highest word touched is 0xC97FF, well inside the 1 MB map.
//     SRAM (0xC6000..0xC7FFF) and CHR-RAM (0xC7800..0xC97FF) overlap in
//     0xC7800..0xC7FFF, so save-RAM bytes 0x1800..0x1FFF alias the first 2 KB of
//     CHR-RAM.  cart_sdram_wide.v replaces this map and keeps them apart.
//
// CS# and CKE are also hard-wired on this board (CS# to ground = permanently
// selected, CKE to 3V3 = permanently enabled), so the controller's outputs for
// them are deliberately left unconnected here.
// -----------------------------------------------------------------------------
`timescale 1ns / 1ps

module cart_sdram #(
    // 25 MHz * 39 / 13 = 75 MHz?  No: the reference is clk_nes (21.6346 MHz):
    // 21.6346 * 39 / 13 = 64.9038 MHz = exactly 3 * clk_nes, which is what
    // sdram_ctrl needs.  See rtl/sdram/sdram_clkgen.v.
    parameter integer PWR_ON_US = 200
) (
    input  wire        clk,          // 21.6346 MHz NES clock
    input  wire        resetn,
    input  wire        clkref,       // toggles every clk edge (NES/2)

    // same ports as cart_mem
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

    // ---- 3 x clk_nes clock for the controller ------------------------------
    wire clk_sdram;
    wire pll_locked;

    sdram_clkgen u_clk (
        .clk_nes    (clk),
        .clk_sdram  (clk_sdram),
        .sdram_clk  (sdram_clk),
        .locked     (pll_locked)
    );

    // ---- cart byte address -> controller byte address ----------------------
    // The controller takes a BYTE address: addr[21]=bank, addr[20:10]=row,
    // addr[9:2]=column, addr[1:0]=byte lane inside the 32-bit word (chosen with
    // DQM).  We want one logical byte per 32-bit word, so the logical index is
    // shifted left by two: the lane field is always 0 and the upper 20 bits are
    // the word index.  That gives 2 banks x 2048 rows x 256 columns = 1 M words =
    // 1 MB of usable NES bytes, and it is correct whether or not DQM is really
    // tied low, because a write only ever targets lane 0's word.
    //
    // Logical layout (compact, so 1 MB is enough for a normal cartridge):
    //     0x00000..0x7FFFF  PRG ROM  (512 KB - the largest PRG any NES cartridge has)
    //     0x80000..0xBFFFF  CHR ROM  (256 KB - the largest CHR any NES cartridge has)
    //     0xC0000..         VRAM 2 KB, then WRAM 2 KB, then SRAM 8 KB, then
    //                       CHR-RAM 8 KB (which is where the SRAM alias comes from)
    function [21:0] word_addr(input [21:0] a);
        reg [19:0] idx;
        begin
            case (a[21:20])
            2'b00, 2'b01: idx = {1'b0, a[18:0]};                   // PRG  <= 512 KB
            2'b10:        idx = 20'h80000 + {1'b0, a[18:0]};        // CHR  <= 256 KB
            default: idx = 20'hC0000 + ({16'd0, a[19:16]} << 11) +  // VRAM/WRAM/SRAM region
                               {7'd0, a[12:0]};                     // offset in region
            endcase
            word_addr = {idx, 2'b00};      // lane 0; word index = idx
        end
    endfunction

    wire [21:0] waA = word_addr(addrA);
    wire [21:0] waB = word_addr(addrB);

    // ---- the controller ----------------------------------------------------
    wire [3:0]  dqm_unused;
    wire [7:0]  dA, dB;

    sdram_ctrl #(
        .PWR_ON_US (PWR_ON_US)
    ) u_ctrl (
        .SDRAM_DQ      (sdram_dq),
        .SDRAM_A       (sdram_a),
        .SDRAM_DQM     (dqm_unused),      // not routed on this board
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

        // port A: PPU.  Word address because one byte lives per word; the upper
        // bits of the word address are the DRAM row/column, which the controller
        // splits itself.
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

        // unused RISC-V port, tied off so it prunes away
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
