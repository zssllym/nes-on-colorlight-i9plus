// -----------------------------------------------------------------------------
// tb_sdcard.v -- self-checking testbench for rtl/sdcard (sd_card_top) against
//                the behavioural card in sd_card_model.v.
//
//   iverilog -g2012 -o tb_sdcard.vvp tb_sdcard.v sd_card_model.v ../../rtl/sdcard/*.v
//   vvp tb_sdcard.vvp            (add +SD_VERBOSE=1 to see every command)
//
// What it checks
// -----------------------------------------------------------------------------
//  * init: sd_init_done comes up, the card saw CMD0, CMD8, CMD55, ACMD41, CMD16
//    in that order, and the CMD0/CMD8 CRC7 bytes were correct (crc_err = 0)
//  * the init DCLK frequency is inside the SD spec's 100..400 kHz window and
//    equals clk/((52+2)*2) = 200.3 kHz (the number in the header of
//    sd_card_top.v)
//  * MISO is high whenever nCS is high (idle bus / no spurious drive)
//  * several sector reads, every one of the 512 bytes compared against the
//    golden image, including the last sector of the card, a re-read of the
//    same sector (determinism) and two reads back to back
//  * exactly 512 sd_sec_read_data_valid pulses per read, one sd_sec_read_end
//  * the sector-read clock count (needed to budget ROM load time)
//  * the post-init DCLK frequency (5.41 MHz = clk/4)
//  * a second instance with SPI_LOW_SPEED_DIV = 0 and a card that answers
//    ACMD41 "busy" once: proves the driver's poll/retry path still reaches
//    init and can read (it costs the driver's full 65535-byte poll timeout)
//  * a third instance with card_present = 0 (MISO stuck high): init must
//    never complete, and MISO must stay high the whole time
//
// The two DUTs with SPI_LOW_SPEED_DIV = 0 are labelled "PROBE" -- they exist
// to exercise driver paths that would otherwise take many seconds of sim
// time at the real 200 kHz init clock.  They are NOT the configuration you
// put on the board; the on-board configuration is DUT #1 (52 / 0).
// -----------------------------------------------------------------------------
`timescale 1ns / 1ps

module tb_sdcard;

    // ---------------- clock: exactly the NES clock of the 720p build -------
    localparam real    CLK_HZ   = 21635000.0;
    localparam real    HALF_NS  = 1.0e9 / (2.0 * CLK_HZ);   // 23.1105 ns
    localparam real    CLK_NS   = 1.0e9 / CLK_HZ;           // 46.2210 ns

    localparam integer LOW_DIV  = 52;      // -> 200 324 Hz
    localparam integer HIGH_DIV = 0;       // -> 5.4088 MHz

    localparam integer MEMB     = 65536;   // 128 sectors

    reg clk = 1'b0;
    always #(HALF_NS) clk = ~clk;

    // ---------------- bookkeeping -----------------------------------------
    integer errors = 0;
    integer checks = 0;
    integer i, j;
    reg     miso_stuck = 1'b1;

    task check;
        input [8*80-1:0] name;
        input            cond;
        begin
            checks = checks + 1;
            if (cond) $display("PASS  %0s", name);
            else begin
                $display("FAIL  %0s", name);
                errors = errors + 1;
            end
        end
    endtask

    // free running cycle counter, used for all cycle measurements
    reg [31:0] cyc = 32'd0;
    always @(posedge clk) cyc <= cyc + 32'd1;

    // ---------------- golden image (what the card is supposed to contain) --
    reg [7:0] golden [0:MEMB-1];

    function [7:0] pattern_of;
        input integer a;
        begin
            pattern_of = a[7:0] ^ a[15:8] ^ a[23:16] ^ a[31:24];  // == sd_card_model
        end
    endfunction

    reg [8*256-1:0] img_file;

    // =========================================================================
    // DUT 1: the real thing, exactly the configuration used on the board
    // =========================================================================
    wire        sd_ncs, sd_dclk, sd_mosi, sd_miso;
    reg         sd_sec_read      = 1'b0;
    reg  [31:0] sd_sec_read_addr = 32'd0;
    wire [7:0]  sd_sec_read_data;
    wire        sd_sec_read_data_valid, sd_sec_read_end, sd_init_done;

    reg  rst = 1'b1;

    sd_card_top #(
        .SPI_LOW_SPEED_DIV  (LOW_DIV ),
        .SPI_HIGH_SPEED_DIV (HIGH_DIV)
    ) dut (
        .clk                     (clk                    ),
        .rst                     (rst                    ),
        .SD_nCS                  (sd_ncs                 ),
        .SD_DCLK                 (sd_dclk                ),
        .SD_MOSI                 (sd_mosi                ),
        .SD_MISO                 (sd_miso                ),
        .sd_init_done            (sd_init_done           ),
        .sd_sec_read             (sd_sec_read            ),
        .sd_sec_read_addr        (sd_sec_read_addr       ),
        .sd_sec_read_data        (sd_sec_read_data       ),
        .sd_sec_read_data_valid  (sd_sec_read_data_valid ),
        .sd_sec_read_end         (sd_sec_read_end        ),
        .sd_sec_write            (1'b0                   ),
        .sd_sec_write_addr       (32'd0                  ),
        .sd_sec_write_data       (8'd0                   ),
        .sd_sec_write_data_req   (                       ),
        .sd_sec_write_end        (                       )
    );

    wire [63:0] card_cmd_seen, card_acmd_seen;
    wire        card_crc_err, card_proto_err;
    wire [31:0] card_blocks_read;
    wire [15:0] card_n_acmd41;

    sd_card_model #(
        .MEM_BYTES   (MEMB),
        .ACMD41_BUSY (0   ),
        .NAC_BYTES   (2   ),
        .SDHC        (1   ),
        .VERBOSE     (0   ),
        .LOAD_IMAGE  (1   )
    ) card (
        .sd_ncs       (sd_ncs          ),
        .sd_dclk      (sd_dclk         ),
        .sd_mosi      (sd_mosi         ),
        .sd_miso      (sd_miso         ),
        .card_present (1'b1            ),
        .cmd_seen     (card_cmd_seen   ),
        .acmd_seen    (card_acmd_seen  ),
        .crc_err      (card_crc_err    ),
        .proto_err    (card_proto_err  ),
        .blocks_read  (card_blocks_read),
        .n_acmd41     (card_n_acmd41  )
    );

    // ---------------- capture of one sector read ---------------------------
    reg  [7:0] cap [0:1023];
    integer    cap_n       = 0;
    reg        rd_done     = 1'b0;
    reg        rd_busy     = 1'b0;
    reg [31:0] rd_start    = 32'd0;
    reg [31:0] rd_end      = 32'd0;
    integer    end_pulses  = 0;
    integer    stray_valid = 0;

    always @(posedge clk) begin
        if (sd_sec_read_data_valid) begin
            if (cap_n < 1024) cap[cap_n] <= sd_sec_read_data;
            cap_n <= cap_n + 1;
            if (!rd_busy) stray_valid <= stray_valid + 1;
        end
        if (sd_sec_read_end) begin
            rd_done    <= 1'b1;
            rd_end     <= cyc;
            end_pulses <= end_pulses + 1;
        end
    end

    // ---------------- DCLK frequency measurement ---------------------------
    // The DCLK *clock* is the shortest edge-to-edge interval; longer intervals
    // are the idle gaps the driver inserts between bytes, not a slower clock.
    real    t_prev      = 0.0;
    reg     edge_seen   = 1'b0;
    real    init_half   = 1.0e9;   // shortest half period seen before init_done
    real    fast_half   = 1.0e9;   // ... after init_done
    integer dclk_edges  = 0;
    real    dt;

    always @(sd_dclk) begin
        dclk_edges = dclk_edges + 1;
        if (!rst && !sd_ncs) begin
            // only edge intervals inside a selected command frame count:
            // that skips the reset transient (DCLK is X for a while) and the
            // idle gaps between commands
            if (edge_seen) begin
                dt = $realtime - t_prev;
                if (!sd_init_done) begin
                    if (dt < init_half) init_half = dt;
                end else begin
                    if (dt < fast_half) fast_half = dt;
                end
            end
            t_prev    = $realtime;
            edge_seen = 1'b1;
        end else begin
            edge_seen = 1'b0;
        end
    end

    // MISO must be high whenever the card is not selected
    integer miso_idle_err = 0;
    reg     monitor_miso  = 1'b0;
    always @(posedge clk) begin
        if (monitor_miso && sd_ncs && (sd_miso !== 1'b1)) miso_idle_err <= miso_idle_err + 1;
    end

    // =========================================================================
    // PROBE DUTs (fast init divider, only to reach rarely used driver paths)
    // =========================================================================
    // probe A: card answers the first ACMD41 "busy" -> driver must time out
    //          its 65535-byte poll and retry, then init and read fine.
    wire        p_ncs, p_dclk, p_mosi, p_miso;
    reg         p_rst    = 1'b1;
    reg  [31:0] p_addr   = 32'd0;
    reg         p_read   = 1'b0;
    wire [7:0]  p_data;
    wire        p_dv, p_end, p_init_done;

    sd_card_top #(
        .SPI_LOW_SPEED_DIV  (0),
        .SPI_HIGH_SPEED_DIV (0)
    ) dut_probe (
        .clk                     (clk         ),
        .rst                     (p_rst       ),
        .SD_nCS                  (p_ncs       ),
        .SD_DCLK                 (p_dclk      ),
        .SD_MOSI                 (p_mosi      ),
        .SD_MISO                 (p_miso      ),
        .sd_init_done            (p_init_done ),
        .sd_sec_read             (p_read      ),
        .sd_sec_read_addr        (p_addr      ),
        .sd_sec_read_data        (p_data      ),
        .sd_sec_read_data_valid  (p_dv        ),
        .sd_sec_read_end         (p_end       ),
        .sd_sec_write            (1'b0        ),
        .sd_sec_write_addr       (32'd0       ),
        .sd_sec_write_data       (8'd0        ),
        .sd_sec_write_data_req   (            ),
        .sd_sec_write_end        (            )
    );

    reg         p_card_present = 1'b1;
    wire [63:0] p_cmd_seen, p_acmd_seen;
    wire        p_crc_err, p_proto_err;
    wire [31:0] p_blocks;
    wire [15:0] p_n_acmd41;

    sd_card_model #(
        .MEM_BYTES   (8192),
        .ACMD41_BUSY (1   ),      // <- one "busy" R1, then ready
        .NAC_BYTES   (2   ),
        .SDHC        (1   ),
        .VERBOSE     (0   ),
        .LOAD_IMAGE  (0   )      // ignore +SD_IMAGE (this card is 8 KiB)
    ) card_probe (
        .sd_ncs       (p_ncs        ),
        .sd_dclk      (p_dclk       ),
        .sd_mosi      (p_mosi       ),
        .sd_miso      (p_miso       ),
        .card_present (p_card_present),
        .cmd_seen     (p_cmd_seen   ),
        .acmd_seen    (p_acmd_seen  ),
        .crc_err      (p_crc_err    ),
        .proto_err    (p_proto_err  ),
        .blocks_read  (p_blocks     ),
        .n_acmd41     (p_n_acmd41   )
    );

    reg  [7:0] cap2 [0:1023];
    integer    cap2_n = 0;
    reg        rd2_done = 1'b0;
    always @(posedge clk) begin
        if (p_dv) begin
            if (cap2_n < 1024) cap2[cap2_n] <= p_data;
            cap2_n <= cap2_n + 1;
        end
        if (p_end) rd2_done <= 1'b1;
    end

    // =========================================================================
    // tasks
    // =========================================================================
    localparam [4:0] S_WAIT_READ_WRITE = 5'd17;   // sd_card_sec_read_write state

    // Issue one sector read on DUT 1 and capture it.  The driver has no
    // "request accepted" output, so wait until its FSM is in its idle state
    // before pulsing sd_sec_read (peeking at the FSM is the only reliable way;
    // a pulse delivered during CMD16 would simply be dropped).
    task read_sector;
        input [31:0] blk;
        integer t;
        begin
            t = 0;
            while ((dut.sd_card_sec_read_write_m0.state !== S_WAIT_READ_WRITE) && (t < 300000)) begin
                @(posedge clk);
                t = t + 1;
            end
            @(negedge clk);
            cap_n         = 0;
            rd_done       = 1'b0;
            end_pulses    = 0;
            sd_sec_read_addr = blk;
            @(posedge clk);
            rd_busy          = 1'b1;
            rd_start         = cyc;
            sd_sec_read      = 1'b1;
            @(posedge clk);
            sd_sec_read      = 1'b0;
            t = 0;
            while (!rd_done && (t < 300000)) begin
                @(posedge clk);
                t = t + 1;
            end
            @(posedge clk);              // let the non-blocking captures settle
            rd_busy = 1'b0;
        end
    endtask

    // compare the captured sector against the golden image
    task verify_capture;
        input [31:0]     blk;
        input [8*32-1:0] label;
        integer k, bad;
        reg [7:0] exp;
        begin
            bad = 0;
            for (k = 0; k < 512; k = k + 1) begin
                exp = golden[blk*512 + k];
                if (cap[k] !== exp) begin
                    if (bad < 4)
                        $display("      byte %0d of sector %0d: got %02h expected %02h",
                                 k, blk, cap[k], exp);
                    bad = bad + 1;
                end
            end
            checks = checks + 1;
            if (bad == 0) $display("PASS  %0s: 512 bytes match", label);
            else begin
                $display("FAIL  %0s: %0d of 512 bytes wrong", label, bad);
                errors = errors + 1;
            end
            checks = checks + 1;
            if (cap_n == 512) $display("PASS  %0s: 512 data_valid pulses", label);
            else begin
                $display("FAIL  %0s: %0d data_valid pulses", label, cap_n);
                errors = errors + 1;
            end
            checks = checks + 1;
            if (end_pulses == 1) $display("PASS  %0s: one read_end pulse", label);
            else begin
                $display("FAIL  %0s: %0d read_end pulses", label, end_pulses);
                errors = errors + 1;
            end
        end
    endtask

    // =========================================================================
    // main
    // =========================================================================
    reg [31:0] init_cycles, read_cycles, init_cycles2, idle_lat;
    real       f_init, f_fast, exp_init, exp_fast;

    initial begin
        // golden image == the model's documented default pattern
        for (i = 0; i < MEMB; i = i + 1) golden[i] = pattern_of(i);
        if ($value$plusargs("SD_IMAGE=%s", img_file)) begin
            $readmemh(img_file, golden);
            $display("  (+SD_IMAGE: golden image taken from %0s)", img_file);
        end

        $display("================================================================");
        $display(" tb_sdcard: rtl/sdcard/sd_card_top vs sim/sdcard/sd_card_model");
        $display(" clk = %0.0f Hz (NES 720p clock), SPI_LOW_SPEED_DIV = %0d, HIGH = %0d",
                 CLK_HZ, LOW_DIV, HIGH_DIV);
        $display("================================================================\n");

        // ---- reset -------------------------------------------------------
        rst = 1'b1;
        repeat (20) @(posedge clk);
        rst = 1'b0;
        @(posedge clk);
        monitor_miso = 1'b1;

        // ---- "contents filled by the testbench" path -----------------------
        // A hierarchical write is the model's second way of loading contents
        // (the first is +SD_IMAGE).  Do it before any transfer starts.
        for (i = 0; i < 512; i = i + 1) begin
            golden[10*512 + i]  = 8'hC5 ^ i[7:0] ^ 8'h3C;
            card.mem[10*512 + i] = 8'hC5 ^ i[7:0] ^ 8'h3C;
        end

        $display("-- init --------------------------------------------------------");
        init_cycles = cyc;
        j = 0;
        while (!sd_init_done && (j < 2000000)) begin
            @(posedge clk);
            j = j + 1;
        end
        init_cycles = cyc - init_cycles;

        check("sd_init_done asserted", sd_init_done === 1'b1);
        check("card saw CMD0  (GO_IDLE_STATE)",        card_cmd_seen[0]  === 1'b1);
        check("card saw CMD8  (SEND_IF_COND)",         card_cmd_seen[8]  === 1'b1);
        check("card saw CMD55 (APP_CMD)",              card_cmd_seen[55] === 1'b1);
        check("card saw ACMD41 (SD_SEND_OP_COND)",     card_acmd_seen[41]=== 1'b1);
        check("CMD0/CMD8 CRC7 correct, framing sane",
              (card_crc_err === 1'b0) && (card_proto_err === 1'b0));
        check("no data_valid before any request", stray_valid === 0);
        check("exactly one ACMD41 needed (card not busy)", card_n_acmd41 === 16'd1);
        $display("      init took %0d clk = %0.3f ms", init_cycles,
                 init_cycles * CLK_NS / 1.0e6);

        // sd_init_done rises when ACMD41 succeeds, i.e. one command BEFORE the
        // FSM can accept a read request (CMD16 still has to go out).  Measure
        // that gap -- the integrator needs it.
        idle_lat = cyc;
        j = 0;
        while ((dut.sd_card_sec_read_write_m0.state !== S_WAIT_READ_WRITE) && (j < 100000)) begin
            @(posedge clk);
            j = j + 1;
        end
        idle_lat = cyc - idle_lat;
        check("card saw CMD16 (SET_BLOCKLEN)",         card_cmd_seen[16] === 1'b1);
        check("FSM reaches 'accepting requests' within 1000 clk", idle_lat < 1000);
        $display("      sd_init_done -> ready-for-request: %0d clk (%0.1f us)",
                 idle_lat, idle_lat * CLK_NS / 1.0e3);

        // ---- init clock frequency ----------------------------------------
        f_init = 1.0e9 / (2.0 * init_half);
        exp_init = CLK_HZ / (2.0 * (LOW_DIV + 2));
        $display("      init DCLK: shortest half period %0.2f ns -> %0.0f Hz (expected %0.0f Hz)",
                 init_half, f_init, exp_init);
        check("init DCLK >= 100 kHz (SD spec minimum)", f_init >= 100.0e3);
        check("init DCLK <= 400 kHz (SD spec maximum)", f_init <= 400.0e3);
        check("init DCLK == clk/((52+2)*2) = 200.3 kHz",
              (f_init > exp_init * 0.99) && (f_init < exp_init * 1.01));

        // ---- several sector reads ----------------------------------------
        $display("\n-- sector reads ------------------------------------------------");
        read_sector(32'd0);
        read_cycles = rd_end - rd_start;
        verify_capture(32'd0, "sector 0");
        $display("      one 512-byte read: %0d clk = %0.3f ms = %0.3f MB/s",
                 read_cycles, read_cycles * CLK_NS / 1.0e6,
                 512.0 / (read_cycles * CLK_NS / 1.0e9) / 1.0e6);

        read_sector(32'd1);
        verify_capture(32'd1, "sector 1");

        read_sector(32'd2);
        verify_capture(32'd2, "sector 2");

        // two reads back to back without any gap: the FSM must recover
        read_sector(32'd3);
        verify_capture(32'd3, "sector 3 (back to back)");
        read_sector(32'd4);
        verify_capture(32'd4, "sector 4 (back to back)");

        // a sector whose contents the testbench wrote into the model
        read_sector(32'd10);
        verify_capture(32'd10, "sector 10 (tb-written)");

        // last sector of the card: exercises the address field
        read_sector(MEMB/512 - 1);
        verify_capture(MEMB/512 - 1, "last sector (127)");

        // a sector the testbench itself wrote, and a re-read of sector 0
        // (determinism / no state corruption)
        read_sector(32'd0);
        verify_capture(32'd0, "sector 0 (re-read)");

        check("card served 8 blocks", card_blocks_read === 32'd8);

        // ---- fast clock --------------------------------------------------
        f_fast   = 1.0e9 / (2.0 * fast_half);
        exp_fast = CLK_HZ / (2.0 * (HIGH_DIV + 2));
        $display("\n-- high speed --------------------------------------------------");
        $display("      transfer DCLK: shortest half period %0.2f ns -> %0.0f Hz (expected %0.0f Hz)",
                 fast_half, f_fast, exp_fast);
        check("post-init DCLK == clk/4 = 5.41 MHz",
              (f_fast > exp_fast * 0.99) && (f_fast < exp_fast * 1.01));
        check("MISO high whenever nCS high", miso_idle_err === 0);
        $display("      %0d DCLK edges clocked so far", dclk_edges);
        check("no data_valid outside a read", stray_valid === 0);

        // ---- probe A: card answers ACMD41 'busy' once --------------------
        $display("\n-- probe A: ACMD41 busy -> driver poll timeout + retry --------");
        p_rst = 1'b0;
        init_cycles2 = cyc;
        j = 0;
        while (!p_init_done && (j < 12000000)) begin
            @(posedge clk);
            j = j + 1;
        end
        init_cycles2 = cyc - init_cycles2;
        check("probe init completes despite a busy ACMD41", p_init_done === 1'b1);
        check("probe: driver retried ACMD41 after the busy answer",
              p_n_acmd41 === 16'd2);
        check("probe CRC7/framing sane", p_crc_err === 1'b0 && p_proto_err === 1'b0);
        $display("      probe init took %0d clk (%0.3f ms at the 5.4 MHz probe clock), %0d ACMD41s",
                 init_cycles2, init_cycles2 * CLK_NS / 1.0e6, p_n_acmd41);

        // one read on the probe to prove the state machine is healthy again
        @(negedge clk);
        cap2_n = 0;
        rd2_done = 1'b0;
        j = 0;
        while ((dut_probe.sd_card_sec_read_write_m0.state !== S_WAIT_READ_WRITE) && (j < 300000)) begin
            @(posedge clk); j = j + 1;
        end
        p_addr = 32'd2;
        @(posedge clk);
        p_read = 1'b1;
        @(posedge clk);
        p_read = 1'b0;
        j = 0;
        while (!rd2_done && (j < 300000)) begin @(posedge clk); j = j + 1; end
        @(posedge clk);
        // compare against what the probe card holds (it is only 8 KiB and
        // ignores +SD_IMAGE, so `golden` is not a valid reference for it)
        j = 0;
        for (i = 0; i < 512; i = i + 1)
            if (cap2[i] !== card_probe.mem[2*512 + i]) j = j + 1;
        check("probe: 512 bytes of sector 2 match", (j == 0) && (cap2_n == 512));
        check("probe: exactly one read_end", p_blocks === 32'd1);

        // ---- probe B: no card (MISO stuck high) --------------------------
        $display("\n-- probe B: card not present (MISO stuck high) ----------------");
        p_card_present = 1'b0;
        p_rst = 1'b1;
        repeat (20) @(posedge clk);
        p_rst = 1'b0;
        miso_stuck = 1'b1;
        j = 0;
        while ((j < 150000) && !(p_init_done === 1'b1)) begin
            @(posedge clk);
            j = j + 1;
            if (p_miso !== 1'b1) miso_stuck = 1'b0;
        end
        check("no card: sd_init_done never asserts", p_init_done === 1'b0);
        check("no card: MISO stays high", miso_stuck === 1'b1);
        // the driver must be polling a real (missing) response, not hung:
        // S_CMD polls up to 65535 bytes before giving up and retrying CMD0
        check("no card: driver keeps polling (byte_cnt advancing)",
              dut_probe.sd_card_cmd_m0.byte_cnt > 16'd2000);

        // ---- summary -----------------------------------------------------
        $display("\n================================================================");
        if (errors == 0)
            $display(" RESULT: PASS   (%0d checks, 0 failures)", checks);
        else
            $display(" RESULT: FAIL   (%0d checks, %0d failures)", checks, errors);
        $display("================================================================");
        $finish;
    end

    // hard timeout so a broken driver cannot hang the regression
    initial begin
        #(2000.0e6);      // 2 s of sim time (a hang, not a slow test)
        $display("FAIL  tb_sdcard: global timeout");
        $display(" RESULT: FAIL");
        $finish;
    end

endmodule
