// -----------------------------------------------------------------------------
// tb_tear.v -- self-checking model of the NES->HDMI framebuffer bank scheme.
//
// WHAT THIS MODELS (and what it does not)
// ---------------------------------------
// Only the *scheme* (bank ownership / publish / latch) plus the raster timing
// that decides when a framebuffer cell is written and when it is read.  The
// BRAM, palette and TMDS path are not simulated; see README.md for the full
// list of assumptions and their justification.
//
// Source side (clk_nes domain), one "source frame" = one NES frame:
//   * 262 scanlines per frame, 341 PPU dots per scanline (rtl/vendor/nestang/
//     ppu.v ClockGen; the odd-frame 340-dot line is ignored, it perturbs Ts by
//     ~1e-5 -- see README).
//   * PPU dot clock = clk_nes/4 (rtl/vendor/nestang/nes.v: div_ppu_n = 5'd4).
//   * rtl/video/nes2hdmi_out.sv captures framebuffer row r, column c during
//     scanline r, dot c, for r < 240 and c < 256
//     (waddr = {scanline[7:0], cycle[7:0]}, gated by scanline < 240 && ~cycle[8]).
//   * so row r of a frame whose scanline 0 starts at T is written during
//     [T + r*Ts/262 , T + r*Ts/262 + 255*dot]; rows 0..239 only.
//
// Output side (clk_pixel domain), one "output frame" = one HDMI frame:
//   * frame size comes from the VIDEO_ID_CODE table in
//     rtl/vendor/nestang/hdmi2/hdmi.sv.
//   * the fractional upscaler reads source row Y_OFF + floor(SRC_H*L/FRAME_H)
//     on output line L (L = 0..SCREEN_H-1), and source column c at a
//     pixel-clock offset ceil(ACT_W*c/256) after the start of the active
//     window (xcnt += 256 per active clock, wraps at ACT_W = XWIN).
//     Y_OFF = 8, SRC_H = 224, SRC_W = 256.
//
// Scheme under test: at every source frame boundary the writer publishes the
// bank it just finished and starts writing the other bank; the reader latches
// the published bank once per output frame (cy == 0).
//
// CHECKS, per output frame, for the frames after the first publish
//   A1 isolation : no write to the *displayed* bank at all while it is shown
//                  ("the reader never reads a bank that is being written")
//   A2 tearfree  : no displayed pixel is read after the writer overwrote it
//                  ("each displayed frame is entirely from one source frame")
//   A3 whole     : the latched bank is not in the middle of being written at
//                  the latch instant
//   A4 published : the latched bank has been published at least once
//
// Times are `real` nanoseconds (frame ~16.5e6 ns).  Every pass/fail decision
// turns on an inequality with >1e4 ns margin except in the deliberately
// pathological cases, so double precision is not a limit.
// -----------------------------------------------------------------------------
`timescale 1ns / 1ps

module tb_tear;

    // ------------------------------------------------------------------
    // case knobs (set by run_case)
    // ------------------------------------------------------------------
    real     PIX, DOT, TO, TS, LINEOUT, LINESRC;
    integer  FRAME_W, FRAME_H, SCREEN_H, SRC_H, Y_OFF, ACT_START, ACT_W;
    integer  POLICY, NBANK, NFRAMES, VERBOSE;
    real     PHASE;

    // scheme state
    integer  wr_bank, pub_bank, pub_valid, rd_bank, pub_gen, taken;

    // recorded schedule
    integer  src_bank  [0:8191];
    integer  src_drop  [0:8191];
    real     src_start [0:8191];
    integer  fr_bank   [0:8191];
    integer  fr_gen    [0:8191];
    real     fr_start  [0:8191];
    integer  fr_pubok  [0:8191];
    integer  gen_seen  [0:8191];

    // per-case results
    integer  err_A1, err_A2, err_A3, err_A4;
    integer  n_disp, n_src_done, n_skipped, frames_torn, frames_A1;
    integer  tear_rows_min, tear_rows_max, tear_cols_max;
    real     first_tear_t;
    integer  guard_hits, boundary_total;

    // loop locals (one case runs at a time)
    integer  n, k, i, c, L, r, yy, b, nb, cand, cols, n0, n1, ns, frame_has_tear, hit;
    real     tks, w0, w1, we0, r0, next_src, next_rd;

    // ------------------------------------------------------------------
    function real col_off;               // pixel-clock offset of source col c
        input integer cc;
        begin
            col_off = ((ACT_W*cc + 255) / 256) * PIX;
        end
    endfunction

    function real src_period_ns;          // NES frame period (ns), clk_nes in MHz
        input real clk_nes_mhz;
        begin
            src_period_ns = 89341.5 * 4.0 * 1000.0 / clk_nes_mhz;
        end
    endfunction

    function real out_period_ns;          // HDMI frame period (ns), clk_pix in MHz
        input real clk_pix_mhz;
        input integer fw;
        input integer fh;
        begin
            out_period_ns = fw * fh * 1000.0 / clk_pix_mhz;
        end
    endfunction

    // ------------------------------------------------------------------
    task run_case;
        input [8*96:1] name;
        input real     clk_nes_mhz;
        input real     clk_pix_mhz;
        input integer  fw, fh, sh, srh, yoff, act_start, act_w;
        input integer  policy, nbank, nframes, verbose;
        input real     phase;
        begin
            TS       = src_period_ns(clk_nes_mhz);
            TO       = out_period_ns(clk_pix_mhz, fw, fh);
            PIX      = 1000.0 / clk_pix_mhz;
            DOT      = 4.0 * 1000.0 / clk_nes_mhz;
            FRAME_W  = fw; FRAME_H = fh; SCREEN_H = sh;
            SRC_H    = srh; Y_OFF = yoff; ACT_START = act_start; ACT_W = act_w;
            POLICY   = policy; NBANK = nbank; NFRAMES = nframes;
            VERBOSE  = verbose; PHASE = phase;
            LINEOUT  = TO / FRAME_H;
            LINESRC  = TS / 262.0;

            err_A1 = 0; err_A2 = 0; err_A3 = 0; err_A4 = 0;
            n_disp = 0; n_skipped = 0; n_src_done = 0; frames_torn = 0; frames_A1 = 0;
            tear_rows_min = 9999; tear_rows_max = -1; tear_cols_max = 0;
            first_tear_t = -1.0;
            guard_hits = 0; boundary_total = 0;
            for (i = 0; i < 8192; i = i + 1) gen_seen[i] = 0;

            // ---- phase 1: build the bank schedule (event driven) ----------
            wr_bank = 0; pub_bank = 0; pub_valid = 0; rd_bank = 0; pub_gen = -1; taken = 0;
            n = 0; k = 0;
            src_bank[0] = 0; src_drop[0] = 0; src_start[0] = phase;
            if (POLICY == -1) begin pub_bank = 0; pub_valid = 1; pub_gen = -1; end
            next_src = phase + TS;
            next_rd  = 0.0;
            while (k < nframes) begin
                if (next_rd <= next_src) begin
                    fr_start[k] = next_rd;
                    fr_bank[k]  = pub_bank;
                    fr_gen[k]   = pub_gen;
                    fr_pubok[k] = pub_valid;
                    rd_bank     = pub_bank;
                    if (POLICY == 3) taken = 1;
                    if (pub_gen >= 0 && pub_gen < 8192) gen_seen[pub_gen] = 1;
                    k = k + 1; next_rd = next_rd + TO;
                end else begin
                    boundary_total = boundary_total + 1;
                    n_src_done = n_src_done + 1;
                    case (POLICY)
                    0: begin    // 2 banks, unconditional flip
                           pub_bank  = src_bank[n];
                           pub_valid = 1;
                           pub_gen   = n;
                           nb = (src_bank[n] == 0) ? 1 : 0;
                           src_bank[n+1] = nb; src_drop[n+1] = 0;
                       end
                    -1: begin   // 3 = single framebuffer (today's design): the writer
                           // always writes bank 0, the reader always reads bank 0.
                           pub_bank  = 0;
                           pub_valid = 1;
                           pub_gen   = n;
                           src_bank[n+1] = 0; src_drop[n+1] = 0;
                       end
                    1: begin    // 2 banks, described guard
                           nb = (src_bank[n] == 0) ? 1 : 0;
                           if (nb == rd_bank) begin
                               guard_hits = guard_hits + 1;
                               src_bank[n+1] = src_bank[n]; src_drop[n+1] = 1;
                           end else begin
                               pub_bank  = src_bank[n];
                               pub_valid = 1;
                               pub_gen   = n;
                               src_bank[n+1] = nb; src_drop[n+1] = 0;
                           end
                       end
                    3: begin    // landed implementation: 3 banks, rotate only when
                                // the reader has latched since the last publish
                           if (taken) begin
                               pub_bank  = src_bank[n];
                               pub_valid = 1;
                               pub_gen   = n;
                               src_bank[n+1] = (src_bank[n] == 2) ? 0 : src_bank[n] + 1;
                               src_drop[n+1] = 0;
                               taken = 0;
                           end else begin
                               src_bank[n+1] = src_bank[n]; src_drop[n+1] = 1;
                               guard_hits = guard_hits + 1;
                           end
                       end
                    default: begin   // 3 banks, write first bank not in {rd, pub}
                           pub_bank  = src_bank[n];
                           pub_valid = 1;
                           pub_gen   = n;
                           cand = -1;
                           for (i = 0; i < 3; i = i + 1) begin
                               nb = (src_bank[n] + 1 + i) % 3;
                               if (nb != rd_bank && nb != pub_bank && cand < 0) cand = nb;
                           end
                           if (cand < 0) begin
                               src_bank[n+1] = src_bank[n]; src_drop[n+1] = 1;
                               guard_hits = guard_hits + 1;
                           end else begin
                               src_bank[n+1] = cand; src_drop[n+1] = 0;
                           end
                       end
                    endcase
                    n = n + 1;
                    src_start[n] = next_src;
                    next_src = next_src + TS;
                end
            end

            // ---- phase 2: check every output frame -----------------------
            for (k = 0; k < nframes; k = k + 1) begin
                tks = fr_start[k];
                b   = fr_bank[k];
                if (k > 0) n_disp = n_disp + 1;
                if (fr_pubok[k] != 1) begin
                    err_A4 = err_A4 + 1;
                end else begin
                    n0 = 0;
                    while (n0 < n && (src_start[n0] + 240.0*LINESRC) < tks) n0 = n0 + 1;
                    n1 = n0;
                    while (n1 < n && src_start[n1] < (tks + TO)) n1 = n1 + 1;
                    frame_has_tear = 0;
                    hit = 0;
                    for (ns = n0; ns < n1; ns = ns + 1) begin
                        if (src_bank[ns] == b && src_drop[ns] == 0) begin
                            w0 = src_start[ns];
                            w1 = w0 + 240.0*LINESRC;
                            if (!(w1 <= tks || w0 >= (tks + TO))) begin
                                err_A1 = err_A1 + 1; hit = 1;
                                if (tks >= w0 && tks < w1) err_A3 = err_A3 + 1;
                                for (L = 0; L < SCREEN_H; L = L + 1) begin
                                    yy = (SRC_H*L) / FRAME_H;
                                    r  = Y_OFF + yy;
                                    if (r < 240) begin
                                        we0 = w0 + r*LINESRC;
                                        r0  = tks + L*LINEOUT + ACT_START*PIX;
                                        if (r0 >= we0) begin
                                            // f(c) = we0+c*DOT - (r0+col_off(c)) is
                                            // strictly increasing (DOT > ACT_W/256*PIX),
                                            // so the first c that fails ends the run.
                                            cols = 0; c = 0;
                                            while (c < 256 && ((we0 + c*DOT) <= (r0 + col_off(c)))) begin
                                                cols = cols + 1; c = c + 1;
                                            end
                                            frame_has_tear = 1;
                                            if (first_tear_t < 0.0) first_tear_t = tks;
                                            if (r < tear_rows_min) tear_rows_min = r;
                                            if (r > tear_rows_max) tear_rows_max = r;
                                            if (cols > tear_cols_max) tear_cols_max = cols;
                                            err_A2 = err_A2 + 1;
                                        end
                                    end
                                end
                            end
                        end
                    end
                    if (frame_has_tear) frames_torn = frames_torn + 1;
                    if (hit) frames_A1 = frames_A1 + 1;
                end
            end

            n_skipped = 0;
            for (i = 0; i < n_src_done && i < 8192; i = i + 1)
                if (gen_seen[i] == 0) n_skipped = n_skipped + 1;

            if (VERBOSE) begin
                $display("  %0s", name);
                $display("      Ts=%0.1f us (%0.4f Hz)  To=%0.1f us (%0.4f Hz)  policy=%0d nbank=%0d",
                         TS/1000.0, 1.0e9/TS, TO/1000.0, 1.0e9/TO, POLICY, NBANK);
                $display("      frames=%0d checked=%0d | A1(viol frames)=%0d A2(torn frames)=%0d A3=%0d A4(before first publish)=%0d | dropped_src=%0d guard=%0d/%0d",
                         nframes, n_disp, frames_A1, frames_torn, err_A3, err_A4,
                         n_skipped, guard_hits, boundary_total);
                if (err_A2 > 0)
                    $display("      tear: %0d corrupted line-reads, source rows %0d..%0d, worst %0d/256 cols, first at %0.1f us",
                             err_A2, tear_rows_min, tear_rows_max, tear_cols_max, first_tear_t/1000.0);
                if (err_A1 == 0 && err_A2 == 0 && err_A3 == 0)
                    $display("      STEADY-STATE RESULT: PASS (A4 needs a valid gate, see README)");
                else
                    $display("      STEADY-STATE RESULT: FAIL");
                $display("");
            end
        end
    endtask

    // ------------------------------------------------------------------
    // PLL plans (rtl/board/clk_gen.v)
    //   720p: VCO 1125 MHz, clk_nes = 1125/52 = 21.634615 MHz, clk_pixel = 1125/15 = 75 MHz
    //   480p: VCO  875 MHz, clk_nes =  875/41 = 21.341463 MHz, clk_pixel =  875/35 = 25 MHz
    // VIDEO_ID_CODE table (rtl/vendor/nestang/hdmi2/hdmi.sv)
    //   1  ->   800x525           screen  640x480  XSTART   0 XSTOP 640  (XWIN 640)
    //   4  -> 1650x750           screen 1280x720  XSTART 160 XSTOP 1120 (XWIN 960)
    //   16 -> 2200x1125          screen 1920x1080 (hypothetical rate case only:
    //         148.5 MHz pixel clock is NOT reachable from this board's PLL plan)
    // ------------------------------------------------------------------
    integer ph;

    initial begin
        $display("");
        $display("=== tb_tear: modeled ping-pong framebuffer bank scheme ===");
        $display("");

        // ---------------- A. real 720p: output FASTER than source --------
        $display("-- A. real 720p: out 60.606061 Hz, src 60.539098 Hz (out is 0.111%% faster) --");
        run_case("A1  2-bank, unconditional flip (as proposed)",
                 21.634615, 75.0, 1650,750,720,224,8, 159,960, 0,2, 905, 1, 0.0);
        run_case("A2  2-bank, described guard",
                 21.634615, 75.0, 1650,750,720,224,8, 159,960, 1,2, 905, 1, 0.0);
        run_case("A3  3-bank, rotate to free bank",
                 21.634615, 75.0, 1650,750,720,224,8, 159,960, 2,3, 905, 1, 0.0);

        run_case("A0  BASELINE single framebuffer (today's design, for comparison)",
                 21.634615, 75.0, 1650,750,720,224,8, 159,960, -1,1, 905, 1, 0.0);

        run_case("A4  3-bank, LANDED protocol (rotate only when reader has taken)",
                 21.634615, 75.0, 1650,750,720,224,8, 159,960, 3,3, 905, 1, 0.0);

        // ---------------- B. real 480p: output SLOWER than source --------
        $display("-- B. real 480p: out 59.523810 Hz, src 59.718785 Hz (out is 0.326%% SLOWER) --");
        run_case("B1  2-bank, unconditional flip",
                 21.341463, 25.0, 800,525,480,224,8, 0,640, 0,2, 307, 1, 0.0);
        run_case("B2  2-bank, described guard",
                 21.341463, 25.0, 800,525,480,224,8, 0,640, 1,2, 307, 1, 0.0);
        run_case("B3  3-bank, rotate to free bank",
                 21.341463, 25.0, 800,525,480,224,8, 0,640, 2,3, 307, 1, 0.0);

        run_case("B4  3-bank, LANDED protocol, real 480p (output SLOWER)",
                 21.341463, 25.0, 800,525,480,224,8, 0,640, 3,3, 307, 1, 0.0);

        // ---------------- C. hypothetical 1080p60: output much slower ----
        $display("-- C. hypothetical 1080p60: out 60.000000 Hz, src 60.539098 Hz (out 0.89%% slower) --");
        run_case("C1  2-bank, unconditional flip",
                 21.634615, 148.5, 2200,1125,1080,224,8, 0,1920, 0,2, 113, 1, 0.0);
        run_case("C2  3-bank, rotate to free bank",
                 21.634615, 148.5, 2200,1125,1080,224,8, 0,1920, 2,3, 113, 1, 0.0);
        run_case("C5  3-bank, LANDED protocol, output much SLOWER than source",
                 21.634615, 148.5, 2200,1125,1080,224,8, 0,1920, 3,3, 113, 1, 0.0);

        // ---------------- C2b. gross lap stress (output ~30 Hz) ----------
        $display("-- C3/C4 gross-lap stress: 720p raster at a 37.5 MHz pixel clock = 30.303 Hz output --");
        run_case("C3  2-bank, output at ~30 Hz (writer 2x reader)",
                 21.634615, 37.5, 1650,750,720,224,8, 159,960, 0,2, 8, 1, 0.0);
        run_case("C4  3-bank, output at ~30 Hz (writer 2x reader)",
                 21.634615, 37.5, 1650,750,720,224,8, 159,960, 2,3, 8, 1, 0.0);

        // ---------------- D. pathological phasings -----------------------
        $display("-- D. pathological phasings (720p rates) --");
        run_case("D1  2-bank, src boundary 1 pixel clock after output frame start",
                 21.634615, 75.0, 1650,750,720,224,8, 159,960, 0,2, 200, 1, 13.3333333);
        run_case("D2  2-bank, src boundary exactly on output frame start",
                 21.634615, 75.0, 1650,750,720,224,8, 159,960, 0,2, 200, 1, 1.0e-6);
        run_case("D3  3-bank, src boundary 1 pixel clock after output frame start",
                 21.634615, 75.0, 1650,750,720,224,8, 159,960, 2,3, 200, 1, 13.3333333);
        run_case("D4  3-bank, src boundary exactly on output frame start",
                 21.634615, 75.0, 1650,750,720,224,8, 159,960, 2,3, 200, 1, 1.0e-6);

        // ---------------- E. reset / first frames ------------------------
        $display("-- E. reset: the first output frames latch a bank before any publish --");
        run_case("E1  2-bank, first 4 output frames only",
                 21.634615, 75.0, 1650,750,720,224,8, 159,960, 0,2, 4, 1, 0.0);

        // ---------------- F. phase sweep: map the tear window -------------
        $display("-- F. phase sweep, 720p 2-bank unconditional: 16 phases x 120 frames --");
        $display("     phase(ns)   torn frames/120   A1 viol frames");
        for (ph = 0; ph < 16; ph = ph + 1) begin
            run_case("", 21.634615, 75.0, 1650,750,720,224,8, 159,960, 0,2, 120, 0,
                     ph * (1.0e9/60.606061) / 16.0);
            $display("     %9.1f   %10d        %10d", ph * (1.0e9/60.606061) / 16.0, frames_torn, err_A1);
        end
        $display("");

        // ---------------- G. phase sweep, 3-bank -------------------------
        $display("-- G. phase sweep, 720p 3-bank: 8 phases x 120 frames --");
        $display("     phase(ns)   torn frames/120   A1 viol frames");
        for (ph = 0; ph < 8; ph = ph + 1) begin
            run_case("", 21.634615, 75.0, 1650,750,720,224,8, 159,960, 2,3, 120, 0,
                     ph * (1.0e9/60.606061) / 8.0);
            $display("     %9.1f   %10d        %10d", ph * (1.0e9/60.606061) / 8.0, frames_torn, err_A1);
        end
        $display("");

        $display("=== done ===");
        $finish;
    end

endmodule
