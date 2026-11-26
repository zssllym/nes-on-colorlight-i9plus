`timescale 1ns / 1ps
// =============================================================================
// tb_pad_input.v -- self-checking testbench for rtl/input/pad_input.v
// =============================================================================
//
//   iverilog -g2012 -o /tmp/tb tb_pad_input.v pad_input.v && vvp /tmp/tb
//
// The testbench emulates a SNES controller on the 3-wire interface:
//   * parallel-loads the 16-bit pattern on the rising edge of LATCH,
//   * presents the current bit MSB-first on DATA and advances on every rising
//     edge of CLK,
//   * drives 0 ("stuck low", i.e. nothing plugged in) when disconnected,
//   * models the wire speed: DATA is driven in the same delta as the CLK
//     rising edge, exactly like a real pad, so the DUT's 2-FF synchroniser and
//     falling-edge sampling are exercised.
//
// Checks
//   1. synchronous reset  -> btns = 0, pad_ok = 0
//   2. no pad, keys only  -> START / SELECT / B / A fallback mapping
//   3. pad, every one of the 12 buttons individually
//   4. pad, all released / all pressed / a mixed pattern
//   5. keys are ignored while a pad answers
//   6. pad removed again -> back to the key fallback
//   7. protocol: exactly 16 CLK falling edges per frame, 12 us LATCH pulse,
//      12 us CLK period (all with a +-8 clock tolerance)
//
// The clock is 10 ns (100 MHz) while CLK_HZ is 21.477 MHz; the DUT only uses
// CLK_HZ to derive cycle counts, which keeps the simulation short (the real
// 1 ms scan interval would dominate the run time otherwise).
// =============================================================================

module tb_pad_input;

    localparam integer TB_CLK_HZ  = 21477000;
    localparam integer TB_PERIOD  = 10;              // ns, tb clock period
    localparam integer TB_CLKS_US = TB_CLK_HZ / 1000000;   // 21 clk/us
    localparam integer TB_HALF    = TB_CLKS_US * 6;        // 126 clk
    localparam integer TB_LATCH   = TB_CLKS_US * 12;       // 252 clk
    localparam integer TB_BIT     = 2 * TB_HALF;           // 252 clk
    localparam integer TB_TOL     = 8;                     // clk tolerance

    reg         clk;
    reg         resetn;
    reg  [3:0]  key;
    wire        pad_latch;
    wire        pad_clk;
    wire        pad_data;
    wire [11:0] btns;
    wire        pad_ok;

    integer     errors;
    integer     timing_errors;

    // ------------------------------------------------------------------
    // clock / DUT
    // ------------------------------------------------------------------
    initial clk = 1'b0;
    always #(TB_PERIOD / 2) clk = ~clk;

    pad_input #(
        .CLK_HZ    (TB_CLK_HZ),
        .LATCH_DIV (1)              // clamped up to one full frame by the DUT
    ) dut (
        .clk       (clk),
        .resetn    (resetn),
        .pad_latch (pad_latch),
        .pad_clk   (pad_clk),
        .pad_data  (pad_data),
        .key       (key),
        .btns      (btns),
        .pad_ok    (pad_ok)
    );

    // ------------------------------------------------------------------
    // SNES pad emulator
    // ------------------------------------------------------------------
    reg        pad_connected;
    reg [15:0] pad_pattern;   // [15] = first bit on the wire (B) ... [4] = R
    reg [15:0] pad_sr;        // shift register: [15] is driven on DATA

    assign pad_data = pad_connected ? pad_sr[15] : 1'b0;

    initial begin
        pad_connected = 1'b0;
        pad_pattern   = 16'hFFFF;
        pad_sr        = 16'hFFFF;
    end

    // latch loads the button state; the first bit (B) appears at once
    always @(posedge pad_latch) begin
        if (pad_connected) pad_sr <= pad_pattern;
    end
    // each clock rising edge shifts out the next bit
    always @(posedge pad_clk) begin
        if (pad_connected) pad_sr <= {pad_sr[14:0], 1'b1};
    end

    // ------------------------------------------------------------------
    // protocol monitors
    // ------------------------------------------------------------------
    integer clk_falls;         // CLK falling edges in the current frame
    integer falls_per_frame;   // ... in the last completed frame
    time    t_latch_rise;
    time    t_latch_fall;
    time    t_clk_fall_prev;

    always @(posedge pad_latch) begin
        t_latch_rise    = $time;
        falls_per_frame = clk_falls;
        clk_falls       = 0;
        t_clk_fall_prev = 0;
    end

    always @(negedge pad_latch) begin
        t_latch_fall = $time;
        if ((t_latch_fall - t_latch_rise) < (TB_LATCH - TB_TOL) * TB_PERIOD ||
            (t_latch_fall - t_latch_rise) > (TB_LATCH + TB_TOL) * TB_PERIOD) begin
            timing_errors = timing_errors + 1;
            $display("TIMING FAIL: LATCH pulse %0d ns, expected %0d..%0d ns",
                     t_latch_fall - t_latch_rise,
                     (TB_LATCH - TB_TOL) * TB_PERIOD,
                     (TB_LATCH + TB_TOL) * TB_PERIOD);
        end
    end

    always @(negedge pad_clk) begin
        clk_falls = clk_falls + 1;
        if (t_clk_fall_prev != 0) begin
            if (($time - t_clk_fall_prev) < (TB_BIT - TB_TOL) * TB_PERIOD ||
                ($time - t_clk_fall_prev) > (TB_BIT + TB_TOL) * TB_PERIOD) begin
                timing_errors = timing_errors + 1;
                $display("TIMING FAIL: CLK period %0d ns, expected %0d..%0d ns",
                         $time - t_clk_fall_prev,
                         (TB_BIT - TB_TOL) * TB_PERIOD,
                         (TB_BIT + TB_TOL) * TB_PERIOD);
            end
        end
        t_clk_fall_prev = $time;
    end

    // ------------------------------------------------------------------
    // helpers
    // ------------------------------------------------------------------
    task wait_frame;
        begin
            @(posedge pad_latch);      // frame N starts here
            @(posedge pad_latch);      // ... and frame N+1 here: btns is valid
            #1;                        // let the monitors settle
        end
    endtask

    task check_frame;
        input integer      test_id;
        input [11:0]       exp_btns;
        input              exp_ok;
        begin
            if (btns !== exp_btns || pad_ok !== exp_ok) begin
                errors = errors + 1;
                $display("FAIL test %0d: btns=%012b (0x%03h) pad_ok=%b, expected btns=0x%03h pad_ok=%b",
                         test_id, btns, btns, pad_ok, exp_btns, exp_ok);
            end else begin
                $display("PASS test %0d: btns=0x%03h pad_ok=%b", test_id,
                         btns, pad_ok);
            end
            if (falls_per_frame != 16) begin
                errors = errors + 1;
                $display("FAIL test %0d: %0d CLK falling edges in the frame, expected 16",
                         test_id, falls_per_frame);
            end
        end
    endtask

    // ------------------------------------------------------------------
    // stimulus
    // ------------------------------------------------------------------
    integer i;

    initial begin
        errors        = 0;
        timing_errors = 0;
        clk_falls     = 0;

        // ---- 1. reset -------------------------------------------------
        key    = 4'hF;
        resetn = 1'b0;
        #100;
        if (btns !== 12'h000 || pad_ok !== 1'b0) begin
            errors = errors + 1;
            $display("FAIL reset: btns=0x%03h pad_ok=%b, expected 0x000/0",
                     btns, pad_ok);
        end else begin
            $display("PASS reset: btns=0x000 pad_ok=0");
        end
        resetn = 1'b1;
        #50;

        // ---- 2. no pad: on-board key fallback -------------------------
        key = 4'b1110;   // key[0] -> START
        wait_frame();
        check_frame(1, 12'h008, 1'b0);

        key = 4'b1101;   // key[1] -> SELECT
        wait_frame();
        check_frame(2, 12'h004, 1'b0);

        key = 4'b1011;   // key[2] -> B
        wait_frame();
        check_frame(3, 12'h001, 1'b0);

        key = 4'b0111;   // key[3] -> A
        wait_frame();
        check_frame(4, 12'h100, 1'b0);

        key = 4'b1111;   // nothing pressed
        wait_frame();
        check_frame(5, 12'h000, 1'b0);

        // ---- 3. pad attached: every button individually ---------------
        pad_connected = 1'b1;
        key           = 4'b1111;
        for (i = 0; i < 12; i = i + 1) begin
            // pressing btns[i] means clearing received bit i, which sits at
            // pattern bit (15 - i) because the pad sends MSB first
            pad_pattern = ~(16'h0001 << (15 - i));
            wait_frame();
            check_frame(10 + i, (12'h001 << i), 1'b1);
        end

        // ---- 4. pad: all released / all pressed / mixed --------------
        pad_pattern = 16'hFFFF;             // nothing pressed
        wait_frame();
        check_frame(30, 12'h000, 1'b1);

        pad_pattern = 16'h000F;             // all 12 buttons pressed
        wait_frame();
        check_frame(31, 12'hFFF, 1'b1);

        // B, Select, Up, Right, A and R pressed -> 0x995
        pad_pattern = 16'h566F;
        wait_frame();
        check_frame(32, 12'h995, 1'b1);

        // ---- 5. keys must be ignored while the pad answers ------------
        key = 4'b0000;                      // all on-board keys held
        pad_pattern = 16'hFFFF;
        wait_frame();
        check_frame(40, 12'h000, 1'b1);

        // ---- 6. pad removed -> key fallback comes back ----------------
        pad_connected = 1'b0;
        key           = 4'b1110;            // START
        wait_frame();
        check_frame(50, 12'h008, 1'b0);

        // ---- summary ---------------------------------------------------
        $display("");
        if (timing_errors != 0) begin
            $display("protocol timing errors: %0d", timing_errors);
            errors = errors + timing_errors;
        end else begin
            $display("protocol timing: PASS (LATCH 12 us, CLK 12 us, 16 bits/frame)");
        end
        if (errors == 0) begin
            $display("TEST PASSED: all pad_input checks passed");
            $finish;
        end else begin
            $display("TEST FAILED: %0d error(s)", errors);
            $fatal(1, "tb_pad_input failed");
        end
    end

    // watchdog: a hung FSM must not make the test run forever
    initial begin
        #20_000_000;   // 20 ms of simulated time
        $display("TEST FAILED: timeout (FSM did not complete)");
        $fatal(1, "tb_pad_input timeout");
    end

endmodule
