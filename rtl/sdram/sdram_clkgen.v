// =============================================================================
// sdram_clkgen.v - SDRAM clock generation for the Colorlight i9+ core board
//
// Produces, from the NES master clock:
//
//   clk_sdram  = 3 x clk_nes = 64.9038 MHz   (fclk, controller clock, on a BUFG)
//   sdram_clk  = same frequency, phase-shifted (DRAM chip clock, on an OBUF)
//   locked     = PLL LOCKED
//
// -----------------------------------------------------------------------------
// WHY THE REFERENCE IS clk_nes AND NOT clk25
// -----------------------------------------------------------------------------
// clk_nes (21.6346 MHz for the 720p build) is 1125/52 MHz, so
// fclk = 3 x clk_nes = 64.9038 MHz = 3375/52 MHz.  Referenced to clk_nes that is
// the *integer* ratio 39/13:
//
//     VCO = 21.6346 MHz x 39 = 843.75 MHz     (PLLE2 -1 range is 800..1600 MHz)
//     fclk = VCO / 13       = 64.9038 MHz     = exactly 3 x clk_nes
//
// Referenced to clk25 instead, an exact 3:1 ratio is impossible with an integer
// feedback divider:      fclk/25 MHz = 2.59615... = 135/52
// so PLLE2 (integer MULT only) cannot do it at all, and an MMCME2 would need
// CLKFBOUT_MULT_F = 33.750 with CLKOUT0_DIVIDE_F = 13.  That was the original
// plan for this port; it works numerically but has two drawbacks that matter
// more than the fractional divider:
//   * the clk_nes <-> fclk phase relationship is then an accident of two
//     independently-PFD-locked CMTs, and this controller's clkref protocol
//     needs a *known* phase (see below);
//   * MMCME2 had a nextpnr bug class on this flow (loop-filter words, see
//     docs/porting-notes.md 3.3), while PLLE2_ADV is the primitive already
//     proven on this board in rtl/board/clk_gen.v.
// Locking the second PLL to clk_nes itself removes both problems: integer
// dividers only, exact ratio, and every phase parameter below is measured
// against a clk_nes edge.
//
// -----------------------------------------------------------------------------
// THE PHASE VALUES AND WHY
// -----------------------------------------------------------------------------
// The controller samples the NES bus and returns read data, and both must line
// up with clk_nes edges (the NES core lives in the clk_nes domain):
//
//   * a request is valid for one whole clk_nes cycle (46.22 ns) and is sampled
//     at the controller's RAS slot, 2 fclk after the clkref rising edge;
//   * read data leaves the controller 4 fclk before the next clkref rising
//     edge and must have settled *before* the clk_nes edge that starts the
//     cycle in which the core wants it.
//
// With fclk exactly in phase with clk_nes the RAS slot lands 46.2 ns after the
// clk_nes edge - i.e. exactly at the boundary where the core next changes
// addr/oe (hold race), which is why fclk is shifted by +90 deg of its own
// period (3.85 ns):
//
//   clk_nes edge            |-------- 46.22 ns -------|
//   fclk edges (+90 deg)      (3.85)     (19.26)   (34.66)
//    request sampled .............................^   (11.6 ns before the edge)
//   read data updated  .......... (next slot, 4.4 ns after the next clk_nes edge)
//
// (sdram_ctrl.v's header has the full slot picture.)  Any shift in
// (0.5 .. 7) ns of fclk gives the same result; +90 deg is the middle of that
// window.
//
// The DRAM chip clock is additionally delayed by 135 deg of fclk (5.78 ns)
// relative to fclk (PHASE_DRAM = 225 = 90 + 135), which is a compromise between
// the two PHY constraints that pull in opposite directions:
//
//   writes: command and DQ are launched by the same fclk edge; the DRAM latches
//           them on the (delayed) DRAM clock edge, so the delay must exceed
//           tCO(IOB) + board skew + tDS of the part (~1.5 + 0.2 + 1.5 ns).
//           5.78 ns leaves ~2.5 ns.
//   reads : DQ becomes valid tAC (5.5 ns max) after the CL2 clock edge and is
//           sampled by the controller 3 fclk (46.2 ns) after the READ command,
//           so with a 5.78 ns DRAM clock delay the data has ~4.1 ns of setup
//           and ~11 ns of hold at the sampling edge.
//
// These are hand calculations from the M12L64322A -7 datasheet (tAC 5.5 ns,
// tOHZ 5.5 ns) plus typical Artix-7 LVCMOS33 IOB delays - they are NOT
// verifiable in simulation, so PHASE_DRAM is a parameter to be swept on real
// hardware (see sim/sdram/README.md, which measures the phase window at the
// behavioural level).
//
// -----------------------------------------------------------------------------
// CMT RULES (from rtl/board/clk_gen.v - both were hard-won, do not "improve")
// -----------------------------------------------------------------------------
//   (a) the feedback divider MUST be closed: CLKFBOUT -> BUFG -> CLKFBIN, or the
//       CMT never locks and every output is garbage;
//   (b) that feedback BUFG must not drive any logic: nextpnr models it at the
//       VCO rate and any logic on it fails timing against ~844 MHz.
// The feedback BUFG here drives CLKFBIN only.  Diagnostics: `locked` is exposed
// so top.v can hold the design (and the SDRAM controller) in reset until the
// PLL is up.
// =============================================================================
`timescale 1ns / 1ps

module sdram_clkgen #(
    // clk_nes in Hz, and the PLL ratio VCO = clk_nes * PLL_MULT, fclk = VCO /
    // PLL_DIV.  Defaults give exactly 3 x 21.6346 MHz = 64.9038 MHz.
    parameter integer CLKIN_HZ    = 21_634_615,
    parameter integer PLL_MULT    = 39,      // VCO = 843.75 MHz
    parameter integer PLL_DIV     = 13,      // fclk = 64.9038 MHz
    parameter real    PHASE_FCLK  = 90.0,    // deg of fclk period, vs clk_nes
    parameter real    PHASE_DRAM  = 225.0,   // deg of fclk period, vs clk_nes
    // PLLE2 needs CLKIN1_PERIOD as a real constant; 1e9/CLKIN_HZ by hand
    // (46.2225 ns) to keep the primitive parameter list static.
    parameter real    CLKIN_PERIOD_NS = 46.2225
) (
    input  wire clk_nes,      // 21.6346 MHz from rtl/board/clk_gen.v
    output wire clk_sdram,    // 64.9038 MHz  fclk, controller clock
    output wire sdram_clk,    // 64.9038 MHz  DRAM chip clock (phase shifted)
    output wire locked        // PLL LOCKED
);

`ifdef SIMULATION
    // -------------------------------------------------------------------------
    // Behavioural stand-in for the PLL, for iverilog/verilator.  Edges are
    // placed at the programmed offsets from the clk_nes rising edge (assumed to
    // be time 0), exactly like the real PLL output phases.
    // -------------------------------------------------------------------------
    localparam real T_NES = 1.0e9 / CLKIN_HZ;                 // ns
    localparam real T_F   = T_NES * PLL_DIV / PLL_MULT;       // fclk period, ns
    localparam real PH_F  = T_F * PHASE_FCLK / 360.0;
    localparam real PH_D  = T_F * PHASE_DRAM / 360.0;

    reg fclk_r = 1'b0;
    reg dram_r = 1'b0;

    initial begin
        #(PH_F);
        forever begin
            fclk_r = 1'b1; #(T_F/2.0);
            fclk_r = 1'b0; #(T_F/2.0);
        end
    end

    initial begin
        #(PH_D);
        forever begin
            dram_r = 1'b1; #(T_F/2.0);
            dram_r = 1'b0; #(T_F/2.0);
        end
    end

    assign clk_sdram = fclk_r;
    assign sdram_clk = dram_r;
    assign locked    = 1'b1;

`else
    // -------------------------------------------------------------------------
    // Real PLL.  PLLE2_ADV (not _BASE): only ADV exposes CLKFBIN, which is the
    // whole feedback-loop point - see rule (a) above.
    // -------------------------------------------------------------------------
    wire clkfbout, clkfb_buf;
    wire fclk_pll, dram_pll;

    PLLE2_ADV #(
        .BANDWIDTH          ("OPTIMIZE"),
        .CLKIN1_PERIOD      (CLKIN_PERIOD_NS),
        .DIVCLK_DIVIDE      (1),
        .REF_JITTER1        (0.010),
        .STARTUP_WAIT       ("FALSE"),
        .CLKFBOUT_MULT      (PLL_MULT),        // VCO = 39 x 21.6346 = 843.75 MHz
        .CLKOUT0_DIVIDE     (PLL_DIV),         // fclk  = VCO/13 = 64.9038 MHz
        .CLKOUT1_DIVIDE     (PLL_DIV),         // DRAM clock, same frequency
        .CLKFBOUT_PHASE     (0.000),
        .CLKOUT0_DUTY_CYCLE (0.500),
        .CLKOUT0_PHASE      (PHASE_FCLK),      // +90 deg: see header
        .CLKOUT1_DUTY_CYCLE (0.500),
        .CLKOUT1_PHASE      (PHASE_DRAM),      // +225 deg = 135 deg behind fclk
        .CLKOUT2_DUTY_CYCLE (0.500),
        .CLKOUT2_PHASE      (0.000),
        .CLKOUT3_DUTY_CYCLE (0.500),
        .CLKOUT3_PHASE      (0.000),
        .CLKOUT4_DUTY_CYCLE (0.500),
        .CLKOUT4_PHASE      (0.000),
        .CLKOUT5_DUTY_CYCLE (0.500),
        .CLKOUT5_PHASE      (0.000)
    ) pll (
        .CLKFBOUT (clkfbout),
        .CLKOUT0  (fclk_pll),
        .CLKOUT1  (dram_pll),
        .CLKOUT2  (),
        .CLKOUT3  (),
        .CLKOUT4  (),
        .CLKOUT5  (),
        .CLKFBIN  (clkfb_buf),      // <- the closed loop (rule (a))
        .CLKIN1   (clk_nes),        // BUFG output of clk_gen.v: BUFG->CMT is a
                                    // dedicated route on 7-series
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

    // Feedback through a global buffer - drives CLKFBIN and nothing else.
    BUFG clkf_buf (.I(clkfbout), .O(clkfb_buf));

    // Controller clock on a global buffer.
    BUFG fclk_buf (.I(fclk_pll), .O(clk_sdram));

    // DRAM chip clock: straight out of the PLL, no BUFG (a global buffer would
    // add clock-tree insertion delay and re-align it with fclk, throwing away
    // the programmed phase).  No OBUF either - the output buffer is inferred at
    // the top level, like every other output port of this design; instantiating
    // one here would give a second, series OBUF once the top level is elaborated.
    assign sdram_clk = dram_pll;

`endif

endmodule
