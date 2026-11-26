// -----------------------------------------------------------------------------
// tb_nes2hdmi_fb.v - self-checking bench for the multi-banked framebuffer in
//                    rtl/video/nes2hdmi_out.sv
//
// What is checked
// ---------------
// A synthetic NES raster (ppu.v's ClockGen sequence: cycle 0..340, scanline
// 0..260 then the pre-render line 511, then 0) writes a *uniform pattern* into
// the framebuffer: every pixel of source frame N carries the value N mod 64.  A
// synthetic output raster is produced by the real `hdmi` module inside the DUT.
// The bench then asserts:
//
//   [1] the bank the reader scans out changes only at cy == 0 (frame start), so
//       it cannot change in the middle of a frame;
//   [2] that bank is never the bank the writer is currently filling, at any
//       instant (the whole point of the third bank);
//   [3] every displayed frame contains exactly one source-frame value (i.e. no
//       frame mixes two source frames) - this is the tearing check, and it is
//       what fails when the bench is built with -DTB_NBANKS=2;
//   [4] consecutive displayed frames either repeat the same value or advance by
//       exactly one source frame (no skipped or half-written publications);
//   [5] the defensive "do not rotate into the displayed bank" guard never fires.
//
// The run also prints the publish/read counts so the log shows how much of the
// drift cycle was covered.
//
// Frame-rate scaling (important for reading the numbers)
// ------------------------------------------------------
// Real hardware: NES frame 16.638 ms, output frame 16.499 ms, i.e. the source is
// 0.109 % longer, so one whole drift cycle takes ~917 output frames (15 s of
// 720p).  Simulating that at 720p would be ~1e9 pixel clocks.  Instead the bench
// runs the 640x480 raster (420000 pixel clocks per frame) and stretches the
// mismatch to 2 %:  T_src/T_out = 89342*4.795 ns / (420000*1 ns) = 1.0200.  A
// full drift cycle is then 50 output frames.  Only the *sign* of the mismatch
// matters for the properties checked here (the output frame must be shorter than
// the source frame, otherwise the writer could lap the reader); the size of the
// mismatch only scales how fast the phase walks.
//
// Build/run (see sim/tearfix/Makefile):
//   make -C sim/tearfix run          # NBANKS=3, expected PASS
//   make -C sim/tearfix run2         # NBANKS=2, expected FAIL on checks 2/3
//   make -C sim/tearfix verilator    # same bench, Verilator (much faster)
// -----------------------------------------------------------------------------
`timescale 1ns/1ps

`ifndef TB_NBANKS
 `define TB_NBANKS 3
`endif
`ifndef TB_FRAMES
 `define TB_FRAMES 56          // output frames to run (>50 = >1 drift cycle)
`endif

module tb_nes2hdmi_fb;

    localparam integer NBANKS  = `TB_NBANKS;
    localparam integer NFRAMES = `TB_FRAMES;

    // clock half periods (ns).  Only the ratio matters: see the header note.
    localparam real TP = 1.0;      // clk_pixel period  (800x525 = 420000 per frame)
`ifdef TB_FASTSRC
    // source frame *shorter* than the output frame, which is what the real 480p
    // build does (output 59.524 Hz vs source 59.720 Hz): the writer can publish
    // twice inside one output frame, so the defensive drop path must engage.
    localparam real TN = 4.6071;   // T_src/T_out = 0.9800
`else
    localparam real TN = 4.795;    // T_src/T_out = 1.0200 (720p-like)
`endif

    // ---- clocks -------------------------------------------------------------
    logic clk_pixel = 1'b0;
    logic clk_nes   = 1'b0;
    logic clk5x     = 1'b0;

    always #(TP / 2.0) clk_pixel = ~clk_pixel;
    always #(TN / 2.0) clk_nes   = ~clk_nes;
    // The TMDS serializer is not part of what this bench checks, so clk5x is
    // driven at the pixel rate instead of 5x to keep the simulation affordable.
    always #(TP / 2.0) clk5x     = ~clk5x;

    // ---- synthetic NES raster (ppu.v ClockGen) ------------------------------
    logic [8:0] cycle    = 9'd340;
    logic [8:0] scanline = 9'd511;
    logic [5:0] src_frame = 6'd0;

    always @(posedge clk_nes) begin
        if (cycle == 9'd340) begin
            cycle <= 9'd0;
            if (scanline == 9'd511) begin
                scanline  <= 9'd0;
                src_frame <= src_frame + 6'd1;   // new source frame N
            end else if (scanline == 9'd260) begin
                scanline <= 9'd511;              // pre-render line
            end else begin
                scanline <= scanline + 9'd1;
            end
        end else begin
            cycle <= cycle + 9'd1;
        end
    end

    // ---- DUT ----------------------------------------------------------------
    logic osd_mode = 1'b0;
    logic [15:0] osd_addr = 16'd0;
    logic [5:0]  osd_pixel = 6'd0;
    logic        osd_we = 1'b0;
    logic        osd_done = 1'b0;
    logic        osd_busy = 1'b0;

    logic        tmds_clk_p, tmds_clk_n;
    logic [2:0]  tmds_d_p, tmds_d_n;

    nes2hdmi_out #(.NBANKS(NBANKS)) dut (
        .clk_nes    (clk_nes),
        .resetn     (1'b1),
        .color      (src_frame),
        .cycle      (cycle),
        .scanline   (scanline),
        .sample     (16'd0),
        .clk_pixel  (clk_pixel),
        .clk5x      (clk5x),
        .osd_mode   (osd_mode),
        .osd_addr   (osd_addr),
        .osd_pixel  (osd_pixel),
        .osd_we     (osd_we),
        .osd_done   (osd_done),
        .osd_busy   (osd_busy),
        .tmds_clk_p (tmds_clk_p),
        .tmds_clk_n (tmds_clk_n),
        .tmds_d_p   (tmds_d_p),
        .tmds_d_n   (tmds_d_n)
    );

    // ---- bookkeeping / results ---------------------------------------------
    integer err_bank_mid   = 0;   // [1] bank changed inside a frame
    integer err_collision  = 0;   // [2] reader bank == writer bank
    integer err_mixed      = 0;   // [3] one displayed frame with 2 source values
    integer err_sequence   = 0;   // [4] displayed value jumped by >1
    integer err_skip_guard = 0;   // [5] defensive guard fired
    integer err_startup    = 0;   // [6] picture shown before the first publish
    integer n_publish      = 0;   // publications seen
    integer n_disp_frame   = 0;   // displayed frames checked
    integer n_repeat       = 0;   // displayed frames that repeated the last one
    integer n_bad_step     = 0;   // displayed frames that skipped a source frame
    integer n_dropped      = 0;   // displayed +2 steps = dropped source frames

    logic [2:0] pub_q   = 3'b001;
    logic [1:0] disp_q  = 2'd0;
    logic [9:0] cy_q    = 10'd0;
    logic [5:0] disp_val_q = 6'd0;
    logic       have_val_q = 1'b0;
    logic [1:0] wr_q    = 2'd0;

    // per-frame accumulator
    logic [5:0] fmin = 6'h3f, fmax = 6'd0;
    integer     fcnt = 0;
    // debug: where the first off-value pixel of a mixed frame was seen
    logic [5:0] ffirst = 6'd0;
    integer dbg_yy = 0, dbg_xx = 0, dbg_n = 0;
    integer f_x = 0;   // sampled pixels that were X/Z

    // sample the settled values just after each rising edge
    always @(negedge clk_pixel) begin
        // [1] the reader bank may only move at cy == 0
        if (disp_q !== dut.disp_bank) begin
            if (cy_q != 10'd0) begin
                err_bank_mid = err_bank_mid + 1;
                if (err_bank_mid < 4)
                    $display("  FAIL[1] t=%0t: reader bank %0d -> %0d at cy=%0d",
                             $time, disp_q, dut.disp_bank, cy_q);
            end
            disp_q <= dut.disp_bank;
        end
        cy_q <= dut.cy;

        // [5] guard
        if (dut.flip_skips !== 8'd0) err_skip_guard = err_skip_guard + 1;

        // [2] the writer must never be filling the bank on screen
        if (dut.disp_bank == dut.wr_bank) begin
            err_collision = err_collision + 1;
            if (err_collision < 4)
                $display("  FAIL[2] t=%0t: reader and writer both on bank %0d",
                         $time, dut.disp_bank);
        end
        wr_q <= dut.wr_bank;

        // publications: pub_oh value changing means a new frame was published
        if (dut.pub_oh !== pub_q) n_publish = n_publish + 1;
        pub_q <= dut.pub_oh;

        // [3]/[4] accumulate the displayed pixel value of this frame.  Nothing
        // is checked until two frames have been published: before that the
        // BRAM contents are still uninitialised (X) and the reader is showing
        // the power-up bank.
        // Sample what the HDMI encoder actually consumes: the horizontal window
        // (active_d[1]) *and* the vertical active area.  Below cy == 480 the
        // raster generator keeps incrementing yy and the read address walks past
        // the end of the bank; upstream has the same out-of-range read there and
        // it is harmless because those pixels are never output.  (In this bench
        // it would otherwise look like a frame mixing two values, because the
        // read spills into the neighbouring bank.)
        // [6] before the first publication there is nothing valid to show: the
        // output must be the border colour, never undefined framebuffer content.
        if (dut.active_d[1] && dut.cy < 10'd480 && !dut.pubv_s1) begin
            if (dut.rgb !== 24'h303030) begin
                err_startup = err_startup + 1;
                if (err_startup < 4)
                    $display("  FAIL[6] t=%0t: picture 0x%06h shown before the first publish",
                             $time, dut.rgb);
            end
        end

        if (dut.active_d[1] && dut.cy < 10'd480 && n_publish >= 2) begin
            if (fcnt == 0) ffirst <= dut.rdata;
            else if (dut.rdata !== ffirst && dbg_n < 6) begin
                dbg_n = dbg_n + 1;
                $display("  dbg t=%0t frame #%0d: value %0d at yy=%0d xx=%0d (first was %0d)",
                         $time, n_disp_frame, dut.rdata, dut.yy, dut.xx, ffirst);
            end
            if (dut.rdata === 6'bxxxxxx || dut.rdata === 6'bzzzzzz) f_x <= f_x + 1;
            if (dut.rdata < fmin) fmin <= dut.rdata;
            if (dut.rdata > fmax) fmax <= dut.rdata;
            fcnt <= fcnt + 1;
        end

        // frame boundary: the reader latches a bank at cy == 0
        if (dut.cy == 10'd0) begin
            if (fcnt > 100 && n_publish >= 2) begin   // frame had real pixels
                if (fmin !== fmax) begin
                    err_mixed = err_mixed + 1;
                    if (err_mixed < 6)
                        $display("  FAIL[3] t=%0t: frame mixes source values %0d..%0d (%0d px, banks %0d/%0d)",
                                 $time, fmin, fmax, fcnt, dut.disp_bank, dut.wr_bank);
                end else if (have_val_q) begin
                    if (fmin == disp_val_q) n_repeat = n_repeat + 1;
                    else if (fmin == ((disp_val_q + 6'd1) & 6'h3f)) n_bad_step = n_bad_step;
                    else if (fmin == ((disp_val_q + 6'd2) & 6'h3f)) begin
                        // one source frame was dropped by the defensive guard:
                        // legal (and expected in the source-faster case), never a tear
                        n_dropped = n_dropped + 1;
                    end
                    else begin
                        err_sequence = err_sequence + 1;
                        n_bad_step = n_bad_step + 1;
                        if (err_sequence < 6)
                            $display("  FAIL[4] t=%0t: displayed value %0d after %0d (expected repeat or +1)",
                                     $time, fmin, disp_val_q);
                    end
                end
                if (n_disp_frame < 6 || err_mixed != 0)
                    $display("  frame %0d: values %0d..%0d, %0d px, %0d X, bank %0d (writer on %0d)",
                             n_disp_frame, fmin, fmax, fcnt, f_x, dut.disp_bank, dut.wr_bank);
                n_disp_frame = n_disp_frame + 1;
                disp_val_q   = fmax;
                have_val_q   = 1'b1;
            end
            fmin  <= 6'h3f;
            fmax  <= 6'd0;
            fcnt  <= 0;
            f_x   <= 0;
        end

        // end of run
        if (n_disp_frame >= NFRAMES) begin
            report();
            $finish;
        end
    end

    task report();
        begin
            $display("");
            $display("---------------------------------------------------------------");
            $display(" tb_nes2hdmi_fb: NBANKS=%0d, %0d displayed frames checked",
                     NBANKS, n_disp_frame);
            $display("   publications seen         : %0d", n_publish);
            $display("   repeated frames (judder)  : %0d", n_repeat);
            $display("---------------------------------------------------------------");
            $display(" [1] reader bank changes only at cy==0 : %s (%0d violations)",
                     (err_bank_mid == 0) ? "PASS" : "FAIL", err_bank_mid);
            $display(" [2] reader bank != writer bank       : %s (%0d violations)",
                     (err_collision == 0) ? "PASS" : "FAIL", err_collision);
            $display(" [3] each frame = one source frame    : %s (%0d mixed frames)",
                     (err_mixed == 0) ? "PASS" : "FAIL", err_mixed);
`ifdef TB_FASTSRC
            $display(" [4] steps repeat/+1/+2(dropped)     : %s (%0d bad steps, %0d dropped)",
                     (err_sequence == 0 && n_dropped >= 1 &&
                      n_dropped <= dut.flip_skips) ? "PASS" : "FAIL",
                     err_sequence, n_dropped);
`else
            $display(" [4] frame values repeat or step by 1 : %s (%0d bad steps, %0d dropped)",
                     (err_sequence == 0 && n_dropped == 0) ? "PASS" : "FAIL",
                     err_sequence, n_dropped);
`endif
`ifdef TB_FASTSRC
            // output slower than source: the drop path is expected to engage
            $display(" [5] drop guard engages, no tear     : %s (flip_skips=%0d, want >0)",
                     (dut.flip_skips != 8'd0) ? "PASS" : "FAIL", dut.flip_skips);
`else
            $display(" [5] defensive flip guard never fires : %s (flip_skips=%0d)",
                     (dut.flip_skips == 8'd0) ? "PASS" : "FAIL", dut.flip_skips);
`endif
            $display(" [6] no picture before first publish : %s (%0d bad pixels)",
                     (err_startup == 0) ? "PASS" : "FAIL", err_startup);
            if (err_bank_mid == 0 && err_collision == 0 && err_mixed == 0 &&
                err_sequence == 0 && err_startup == 0 && n_disp_frame > 10 &&
`ifdef TB_FASTSRC
                n_dropped >= 1 &&
`else
                n_dropped == 0 &&
`endif
                1'b1)
                $display(" RESULT: PASS");
            else
                $display(" RESULT: FAIL");
            $display("---------------------------------------------------------------");
        end
    endtask

endmodule
