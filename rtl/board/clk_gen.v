// -----------------------------------------------------------------------------
// Clock generation for the Colorlight i9+ core board (25 MHz reference on K4).
//
// ROOT CAUSE OF THE EARLIER "CLOCKS DEAD" SYMPTOM
// ----------------------------------------------
// The first version instantiated MMCME2_BASE and left CLKFBIN unconnected,
// expecting nextpnr to synthesise the internal feedback.  It did not: with no
// closed feedback loop the MMCM/PLL never locks, its VCO free-runs and every
// output is garbage.  On hardware that showed up as clk_nes ~0.9 MHz instead of
// ~21.5 MHz (a 4-5 s LED heartbeat), and a completely dead TMDS output because
// the pixel and 5x clocks come from the same block.
//
// The openXC7 regression test `regression/pll-bufg-feedback` documents the
// pattern that actually works, and it is the same thing Vivado's clocking wizard
// emits: the feedback divider output goes through a **BUFG** and back into
// CLKFBIN.  Apart from providing the loop, that BUFG is also what makes nextpnr
// derive a VCO frequency and output clock constraints at all - without it the
// tool silently analyses every derived domain against its 12 MHz default.
//
// This file now follows that pattern exactly (PLLE2_ADV, explicit IBUF,
// CLKFBOUT -> BUFG -> CLKFBIN), with integer-only multipliers/dividers so the
// fractional-divider encoding never comes into play.
//
// Integer plans (Artix-7 -1 PLL VCO range is 800..1600 MHz):
//
//   640x480p60 : VCO = 25 * 35 = 875 MHz
//                CLKOUT0 /41 = 21.341 MHz  NES   (-0.63 %)
//                CLKOUT1 /7  = 125.000 MHz 5x    (pixel = 25.000 MHz)
//                CLKOUT2 /35 = 25.000 MHz  pixel (59.52 Hz vertical)
//
//   1280x720p60: VCO = 25 * 45 = 1125 MHz
//                CLKOUT0 /52 = 21.635 MHz  NES   (+0.73 %)
//                CLKOUT1 /3  = 375.000 MHz 5x    (pixel = 75.000 MHz)
//                CLKOUT2 /15 = 75.000 MHz  pixel (60.61 Hz vertical)
//
// CLKFBIN is fed by CLKFBOUT through a BUFG, which also conveniently gives back
// the 25 MHz reference (VCO/MULT) for the clock self-test blinker in top.v.
// -----------------------------------------------------------------------------
`timescale 1ns / 1ps

module clk_gen (
    input  wire clk25,      // 25 MHz board oscillator (K4)
    output wire clk_nes,    // ~21.5 MHz  NES master clock
    output wire clk_pix,    // pixel clock
    output wire clk5x,      // 5 x pixel clock, TMDS bit clock
    output wire locked,     // PLL LOCKED
    output wire clk25_g     // 25 MHz after the feedback BUFG (self-test reference)
);

`ifdef SIMULATION
    // ---------------------------------------------------------------------
    // Behavioural clocks for Verilator (--timing).  clk5x free-runs and clk_pix
    // is an exact divide-by-5 of it, as in the real PLL; clk_nes is genuinely
    // asynchronous to the pixel domain.
    // ---------------------------------------------------------------------
`ifdef RES_720P
    reg clk5x_r = 1'b0;
    always #1.3333 clk5x_r = ~clk5x_r;         // 375 MHz
`else
    reg clk5x_r = 1'b0;
    always #4.0 clk5x_r = ~clk5x_r;            // 125 MHz
`endif

    reg [2:0] div5 = 3'd0;
    reg clk_pix_r = 1'b0;
    always @(posedge clk5x_r) begin
        div5      <= (div5 == 3'd4) ? 3'd0 : div5 + 3'd1;
        clk_pix_r <= (div5 == 3'd0) || (div5 == 3'd1);
    end

`ifdef RES_720P
    reg clk_nes_r = 1'b0;
    always #23.110 clk_nes_r = ~clk_nes_r;     // 21.635 MHz
`else
    reg clk_nes_r = 1'b0;
    always #23.429 clk_nes_r = ~clk_nes_r;     // 21.341 MHz
`endif

    assign clk5x   = clk5x_r;
    assign clk_pix = clk_pix_r;
    assign clk_nes = clk_nes_r;
    assign locked  = 1'b1;
    assign clk25_g = clk25;

`else
    // ---- reference clock input -------------------------------------------
    wire clk_ibuf;
    IBUF clk_in_buf (.I(clk25), .O(clk_ibuf));

    wire clkfbout, clkfb_buf;
    wire clk_nes_pll, clk5x_pll, clk_pix_pll;

    // ---- PLL --------------------------------------------------------------
    // PLLE2_ADV rather than PLLE2_BASE: the ADV variant exposes CLKFBIN, which is
    // the whole point (see the header).  Tie off everything the design does not
    // use instead of leaving it floating - openXC7's regression test does the
    // same, and an unconnected DRP port was itself once a "PLL silently
    // corrupts itself at runtime" bug.
    PLLE2_ADV #(
        .BANDWIDTH          ("OPTIMIZE"),
        .CLKIN1_PERIOD      (40.000),   // 25 MHz
        .DIVCLK_DIVIDE      (1),
        .REF_JITTER1        (0.010),
        .STARTUP_WAIT       ("FALSE"),
`ifdef RES_720P
        .CLKFBOUT_MULT      (45),       // VCO = 1125 MHz
        .CLKOUT0_DIVIDE     (52),       // 21.635 MHz  NES
        .CLKOUT1_DIVIDE     (3),        // 375.000 MHz 5x
        .CLKOUT2_DIVIDE     (15),       // 75.000 MHz  pixel
`else
        .CLKFBOUT_MULT      (35),       // VCO = 875 MHz
        .CLKOUT0_DIVIDE     (41),       // 21.341 MHz  NES
        .CLKOUT1_DIVIDE     (7),        // 125.000 MHz 5x
        .CLKOUT2_DIVIDE     (35),       // 25.000 MHz  pixel
`endif
        .CLKFBOUT_PHASE     (0.000),
        .CLKOUT0_DUTY_CYCLE (0.500),
        .CLKOUT0_PHASE      (0.000),
        .CLKOUT1_DUTY_CYCLE (0.500),
        .CLKOUT1_PHASE      (0.000),
        .CLKOUT2_DUTY_CYCLE (0.500),
        .CLKOUT2_PHASE      (0.000)
    ) pll (
        .CLKFBOUT (clkfbout),
        .CLKOUT0  (clk_nes_pll),
        .CLKOUT1  (clk5x_pll),
        .CLKOUT2  (clk_pix_pll),
        .CLKOUT3  (),
        .CLKOUT4  (),
        .CLKOUT5  (),
        .CLKFBIN  (clkfb_buf),      // <- the closed loop
        .CLKIN1   (clk_ibuf),
        .CLKIN2   (1'b0),
        .CLKINSEL (1'b1),
        .DADDR    (7'h0),
        .DCLK     (1'b0),
        .DEN      (1'b0),
        .DI       (16'h0),
        .DO       (),
        .DRDY     (),
        .DWE      (1'b0),
        .LOCKED   (locked),
        .PWRDWN   (1'b0),
        .RST      (1'b0)
    );

    // Feedback through a global buffer - the pattern openXC7's
    // regression/pll-bufg-feedback test (and Vivado's clocking wizard) uses.
    // Feedback only: deliberately drives nothing but CLKFBIN.  nextpnr models the
    // CLKFBOUT-to-CLKFBIN buffer as running at the *VCO* rate (1125 MHz here) when
    // it derives constraints, so hanging any logic off it would fail timing on a
    // clock that is physically 25 MHz.
    BUFG clkf_buf (.I(clkfbout), .O(clkfb_buf));

    // Independent 25 MHz reference for the self-test blinker.
    BUFG bufg_ref (.I(clk_ibuf), .O(clk25_g));

    BUFG bufg_nes (.I(clk_nes_pll), .O(clk_nes));
    BUFG bufg_5x  (.I(clk5x_pll),   .O(clk5x));
    BUFG bufg_pix (.I(clk_pix_pll), .O(clk_pix));

`endif

endmodule
