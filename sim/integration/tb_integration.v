// -----------------------------------------------------------------------------
// tb_integration.v -- self-checking integration testbench for the real
//                     SD-card -> FAT32 -> boot_ctrl -> cartridge-loader chain.
//
//   sd_card_model  <--SPI-->  sd_card_top  <--sector port-->  fat32
//                                                                 |
//                                              file_start/file_sel, file_valid,
//                                              file_data, file_done/file_error
//                                                                 v
//                                                             boot_ctrl
//                                                                 |
//                                          ld_data / ld_valid / downloading
//                                                                 v
//                                                        byte sink (this file)
//
// The instantiations and the glue between them are copied from
// rtl/board/top.v (including the 1024-clock `sd_ready` filter, which is part of
// the real chain), so the device under test is the real RTL, unmodified.
//
// WHAT IS VARIED -- the trigger, exactly as in the bug report:
//
//   +MODE=0 (manual)  btns[3] (START) is a 250 ms LEVEL asserted AFTER the menu
//                     is up: the failing "real button press" path.  +TRIGGER_MS
//                     sets how long after the menu appears the press starts.
//   +MODE=1 (auto)    btns[3] is a STEADY level asserted +TRIGGER_MS after the
//                     menu appears: the AUTO_LOAD-style path.  The real
//                     `ifdef AUTO_LOAD` fires 3001 ms after S_MENU is entered,
//                     so `MODE=1 TRIGGER_MS=3001` models it exactly.
//   +MODE=2 (early)   btns[3] is asserted 200 ms after reset and held through
//                     the scan/menu, so boot_ctrl's menu branch fires on its
//                     very first clock (the `| confirm` level path).
//
// PASS = boot_ctrl reached S_RUN and the byte sink received exactly the
//        expected byte count with the expected FNV-1a hash.
// FAIL = anything else; boot_ctrl's err_code is printed (1 == fat32 file_error).
//
// The trace prints, for every file_start pulse, everything that matters about
// fat32's state machine at that cycle (state, done, busy, pending, retry_cnt,
// sec_started, rd_left, wtimer) plus the SD driver state, and it prints the
// exact time when fat32's watchdog (timeout_hit) or its sec_req retry
// (retry_due) fires.
//
// Clock: 46.2226 ns = 21.635 MHz, the real clk_nes rate.  The SD model is
// pin-level and derives everything from SD_DCLK, so it does not care, but
// boot_ctrl's millisecond timebase and fat32's cycle watchdog are calibrated for
// this clock -- using the real rate is what makes fat32's WAIT_TIMEOUT
// comparable to the 3000 ms AUTO_LOAD delay seen on hardware.
// -----------------------------------------------------------------------------
`timescale 1ns / 1ps
`include "image_manifest.vh"

module tb_integration;

    // ------------------------------------------------------------------
    // clock / reset
    // ------------------------------------------------------------------
    localparam integer CLK_HZ = 21_635_000;
    localparam real    CLK_NS = 1.0e9 / 21_635_000.0;      // 46.2226 ns

    reg clk = 1'b0;
    always #(CLK_NS / 2.0) clk = ~clk;

    reg resetn     = 1'b0;
    reg pll_locked = 1'b0;

    // ------------------------------------------------------------------
    // run configuration (plusargs)
    // ------------------------------------------------------------------
    integer MODE;          // 0 = manual, 1 = auto (steady level), 2 = early
    integer TRIGGER_MS;    // delay after the menu appears (manual/auto)
    integer HOLD_MS;       // button pulse width (manual)
    integer MAX_MS;        // global timeout
    integer VERBOSE;       // log every sector request
    reg [8*8-1:0] modename;

    task read_plusargs;
        integer m;
        begin
            MODE       = 0;
            TRIGGER_MS = 1000;
            HOLD_MS    = 250;
            MAX_MS     = 15000;
            VERBOSE    = 0;
            if ($value$plusargs("MODE=%d", m))       MODE = m;
            if ($value$plusargs("TRIGGER_MS=%d", m)) TRIGGER_MS = m;
            if ($value$plusargs("HOLD_MS=%d", m))    HOLD_MS = m;
            if ($value$plusargs("MAX_MS=%d", m))     MAX_MS = m;
            if ($value$plusargs("VERBOSE=%d", m))    VERBOSE = m;
            case (MODE)
                0: modename = "manual";
                1: modename = "auto";
                2: modename = "early";
                default: modename = "manual";
            endcase
        end
    endtask

    // ------------------------------------------------------------------
    // DUT signals (names follow rtl/board/top.v)
    // ------------------------------------------------------------------
    wire        sd_rst;
    wire        sd_init_done;
    wire        fat_start;
    wire        fat_done;
    wire        fat_error;
    wire [7:0]  file_count;
    wire [5:0]  name_idx;
    wire [3:0]  name_pos;
    wire [7:0]  name_char;
    wire [5:0]  size_idx;
    wire [19:0] size_kb;
    wire        file_start;
    wire [5:0]  file_sel;
    wire [7:0]  file_data;
    wire        file_valid;
    wire        file_done;
    wire        file_error;

    wire        fat_sec_req;
    wire [31:0] fat_sec_addr;
    wire [7:0]  sd_sec_data;
    wire        sd_sec_valid;
    wire        sd_sec_end;

    wire        sd_ncs, sd_dclk, sd_mosi, sd_miso;

    wire        osd_render;
    wire [5:0]  osd_sel;
    wire [5:0]  osd_top;
    wire [1:0]  osd_state;
    wire [19:0] osd_dbg;
    wire        osd_busy;

    wire        downloading;
    wire [7:0]  ld_data;
    wire        ld_valid;
    wire        use_builtin;
    wire        sd_ok;
    wire        running;

    wire [11:0] btns;

    // ---- SD card model (real sim/sdcard/sd_card_model.v, reused) ------
    wire [63:0] card_cmd_seen, card_acmd_seen;
    wire        card_crc_err, card_proto_err;
    wire [31:0] card_blocks_read;
    wire [15:0] card_n_acmd41;

    sd_card_model #(
        .MEM_BYTES   (1 << 20),      // 1 MiB backing store: the volume is 560 sectors
        .ACMD41_BUSY (0),
        .NAC_BYTES   (2),
        .SDHC        (1),
        .VERBOSE     (0),
        .LOAD_IMAGE  (1)             // +SD_IMAGE=<image.hex>
    ) u_card (
        .sd_ncs        (sd_ncs),
        .sd_dclk       (sd_dclk),
        .sd_mosi       (sd_mosi),
        .sd_miso       (sd_miso),
        .card_present  (1'b1),
        .cmd_seen      (card_cmd_seen),
        .acmd_seen     (card_acmd_seen),
        .crc_err       (card_crc_err),
        .proto_err     (card_proto_err),
        .blocks_read   (card_blocks_read),
        .n_acmd41      (card_n_acmd41)
    );

    // ---- SD card SPI driver (real RTL) -------------------------------
    sd_card_top #(
        .SPI_LOW_SPEED_DIV  (55),    // same as rtl/board/top.v
        .SPI_HIGH_SPEED_DIV (0)
    ) u_sd (
        .clk                    (clk),
        .rst                    (sd_rst | ~resetn),
        .SD_nCS                 (sd_ncs),
        .SD_DCLK                (sd_dclk),
        .SD_MOSI                (sd_mosi),
        .SD_MISO                (sd_miso),
        .sd_init_done           (sd_init_done),
        .sd_sec_read            (fat_sec_req),
        .sd_sec_read_addr       (fat_sec_addr),
        .sd_sec_read_data       (sd_sec_data),
        .sd_sec_read_data_valid (sd_sec_valid),
        .sd_sec_read_end        (sd_sec_end),
        .sd_sec_write           (1'b0),
        .sd_sec_write_addr      (32'd0),
        .sd_sec_write_data      (8'd0),
        .sd_sec_write_data_req  (),
        .sd_sec_write_end       ()
    );

    // ---- sd_ready filter, copied from rtl/board/top.v ----------------
    reg  [9:0] sd_ready_cnt;
    reg        sd_ready_q;
    always @(posedge clk) begin
        if (!resetn || !sd_init_done) begin
            sd_ready_cnt <= 10'd0;
            sd_ready_q   <= 1'b0;
        end else if (sd_ready_cnt != 10'h3FF) begin
            sd_ready_cnt <= sd_ready_cnt + 10'd1;
        end else begin
            sd_ready_q   <= 1'b1;
        end
    end

    // ---- FAT32 reader (real RTL) -------------------------------------
    fat32 u_fat (
        .clk        (clk),
        .resetn     (resetn),
        .start      (fat_start),
        .sd_ready   (sd_ready_q),
        .busy       (),
        .done       (fat_done),
        .error      (fat_error),
        .sec_req    (fat_sec_req),
        .sec_addr   (fat_sec_addr),
        .sec_data   (sd_sec_data),
        .sec_valid  (sd_sec_valid),
        .sec_end    (sd_sec_end),
        .file_count (file_count),
        .name_idx   (name_idx),
        .name_pos   (name_pos),
        .name_char  (name_char),
        .size_idx   (size_idx),
        .size_kb    (size_kb),
        .read_start (file_start),
        .read_sel   (file_sel),
        .file_data  (file_data),
        .file_valid (file_valid),
        .file_done  (file_done),
        .file_error (file_error)
    );

    // The OSD is not part of the diagnosis (boot_ctrl only reads osd_busy),
    // so idle it.
    assign osd_busy = 1'b0;

    // ---- boot sequencer (real RTL) -----------------------------------
    boot_ctrl u_boot (
        .clk          (clk),
        .resetn       (resetn),
        .pll_locked   (pll_locked),
        .sd_rst       (sd_rst),
        .sd_init_done (sd_init_done),
        .fat_start    (fat_start),
        .fat_done     (fat_done),
        .fat_error    (fat_error),
        .file_count   (file_count),
        .file_start   (file_start),
        .file_sel     (file_sel),
        .file_data    (file_data),
        .file_valid   (file_valid),
        .file_done    (file_done),
        .file_error   (file_error),
        .file_size_kb (size_kb),
        .loader_fail  (1'b0),
        .loader_flags (64'd0),
        .osd_render   (osd_render),
        .osd_sel      (osd_sel),
        .osd_top      (osd_top),
        .osd_state    (osd_state),
        .osd_dbg      (osd_dbg),
        .osd_busy     (osd_busy),
        .btns         (btns),
        .downloading  (downloading),
        .ld_data      (ld_data),
        .ld_valid     (ld_valid),
        .use_builtin  (use_builtin),
        .sd_ok        (sd_ok),
        .running      (running)
    );

    // ------------------------------------------------------------------
    // button source: models the input bridge (btns[3] = START)
    // ------------------------------------------------------------------
    wire [15:0] ms_now = u_boot.ms_cnt;          // boot_ctrl's own ms counter
    reg  [15:0] menu_ms;                          // ms stamp when S_MENU began
    reg         menu_seen;
    reg         btn_start;

    always @(posedge clk) begin
        if (!resetn) begin
            menu_seen <= 1'b0;
            menu_ms   <= 16'd0;
            btn_start <= 1'b0;
        end else begin
            if (!menu_seen && (u_boot.state == 3'd2)) begin
                menu_seen <= 1'b1;
                menu_ms   <= ms_now;
            end
            case (MODE)
            1:  // AUTO_LOAD style: steady level, asserted TRIGGER_MS after the menu
                btn_start <= menu_seen && ((ms_now - menu_ms) >= TRIGGER_MS);
            2:  // early: already held before the menu appears
                btn_start <= (ms_now >= 16'd200);
            default: // manual: 250 ms level starting TRIGGER_MS after the menu
                btn_start <= menu_seen &&
                             ((ms_now - menu_ms) >= TRIGGER_MS) &&
                             ((ms_now - menu_ms) <  (TRIGGER_MS + HOLD_MS));
            endcase
        end
    end

    assign btns = {8'd0, btn_start, 3'b000};       // btns[3] = START

    // ------------------------------------------------------------------
    // byte sink -- what GameLoader would see
    // ------------------------------------------------------------------
    integer      sink_bytes;
    reg  [63:0]  sink_fnv;
    reg  [7:0]   sink_first [0:15];

    always @(posedge clk) begin
        if (!resetn) begin
            sink_bytes <= 0;
            sink_fnv   <= 64'hCBF29CE484222325;
        end else if (ld_valid) begin
            if (sink_bytes < 16) sink_first[sink_bytes] <= ld_data;
            sink_bytes <= sink_bytes + 1;
            sink_fnv   <= (sink_fnv ^ {56'd0, ld_data}) * 64'h100000001B3;
        end
    end

    // ------------------------------------------------------------------
    // hierarchical probes into the DUTs
    // ------------------------------------------------------------------
    wire [4:0]  f_state     = u_fat.state;
    wire        f_done      = u_fat.done;
    wire        f_busy      = u_fat.busy;
    wire        f_pending   = u_fat.pending;
    wire [3:0]  f_retry     = u_fat.retry_cnt;
    wire        f_sec_start = u_fat.sec_started;
    wire [31:0] f_wtimer    = u_fat.wtimer;
    wire [31:0] f_rd_left   = u_fat.rd_left;
    wire [31:0] f_cur_clu   = u_fat.cur_cluster;
    wire [31:0] f_sec_lba   = u_fat.sec_lba;
    wire        f_timeout   = u_fat.timeout_hit;
    wire        f_retry_due = u_fat.retry_due;
    wire [4:0]  s_state     = u_sd.sd_card_sec_read_write_m0.state;
    wire [3:0]  c_state     = u_sd.sd_card_cmd_m0.state;
    wire [2:0]  b_state     = u_boot.state;
    wire [23:0] b_ld_bytes  = u_boot.ld_bytes;
    wire [3:0]  b_err_code  = u_boot.err_code;
    wire [2:0]  b_retry     = u_boot.start_retry;

    function [8*12-1:0] fname;
        input [4:0] s;
        begin
            case (s)
            5'd0:  fname = "S_IDLE";
            5'd1:  fname = "S_BOOT_REQ";
            5'd2:  fname = "S_BOOT_DATA";
            5'd3:  fname = "S_BOOT_CHK";
            5'd4:  fname = "S_DIR_BEGIN";
            5'd5:  fname = "S_DIR_REQ";
            5'd6:  fname = "S_DIR_DATA";
            5'd7:  fname = "S_FAT_REQ";
            5'd8:  fname = "S_FAT_DATA";
            5'd9:  fname = "S_FAT_CHK";
            5'd10: fname = "S_DIR_DONE";
            5'd11: fname = "S_FILE_REQ";
            5'd12: fname = "S_FILE_DATA";
            5'd13: fname = "S_FILE_END";
            5'd14: fname = "S_FINISH";
            5'd15: fname = "S_BOOT_COMMIT";
            default: fname = "S_?";
            endcase
        end
    endfunction

    function [8*12-1:0] bname;
        input [2:0] s;
        begin
            case (s)
            3'd0: bname = "S_BOOT";
            3'd1: bname = "S_SCAN";
            3'd2: bname = "S_MENU";
            3'd3: bname = "S_LOAD";
            3'd4: bname = "S_RUN";
            3'd5: bname = "S_FALLBACK";
            3'd6: bname = "S_LOADERR";
            default: bname = "S_?";
            endcase
        end
    endfunction

    // ------------------------------------------------------------------
    // event counters / trace
    // ------------------------------------------------------------------
    integer n_sec_req, n_sec_req_load;
    integer n_sec_valid, n_sec_valid_load;
    integer n_file_start, n_file_done, n_file_error;
    integer n_timeout_hit, n_retry_due, n_fat_done, n_load_entries;
    integer t_menu_ms, t_trig_ms, t_first_byte_ms;
    reg     reported_timeout;
    reg     finished;
    reg [2:0] b_state_q;
    reg       file_error_q;

    initial begin
        read_plusargs;
        n_sec_req = 0; n_sec_req_load = 0; n_sec_valid = 0; n_sec_valid_load = 0;
        n_file_start = 0; n_file_done = 0; n_file_error = 0;
        n_timeout_hit = 0; n_retry_due = 0; n_fat_done = 0; n_load_entries = 0;
        t_menu_ms = -1; t_trig_ms = -1; t_first_byte_ms = -1;
        reported_timeout = 1'b0; finished = 1'b0;
        b_state_q = 3'd0;
        file_error_q = 1'b0;
        if ($test$plusargs("DUMP") != 0) begin
            $dumpfile("tb_integration.vcd");
            $dumpvars(0, tb_integration);
        end
        $display("");
        $display("=========== integration run: MODE=%0s TRIGGER_MS=%0d HOLD_MS=%0d (+SD_IMAGE) ===========",
                 modename, TRIGGER_MS, HOLD_MS);
        $display("expected: %0d files, sel0 = %0d bytes, FNV-1a = %016h",
                 EXP_FILE_COUNT, EXP_SEL0_BYTES, EXP_SEL0_FNV);
    end

    // ---- reset sequence ----------------------------------------------
    initial begin
        resetn     = 1'b0;
        pll_locked = 1'b0;
        #2000;
        resetn     = 1'b1;
        #500;
        pll_locked = 1'b1;
    end

    // ---- per-clock event monitor -------------------------------------
    always @(posedge clk) begin
        if (resetn && !finished) begin

            // ---- SD sector port activity ----------------------------
            if (fat_sec_req) begin
                n_sec_req = n_sec_req + 1;
                if (b_state == 3'd3) n_sec_req_load = n_sec_req_load + 1;
                if (VERBOSE != 0)
                    $display("[%0t] %0dms sec_req lba=%0d fat=%0s boot=%0s sd=%0d",
                             $realtime, ms_now, fat_sec_addr, fname(f_state),
                             bname(b_state), s_state);
            end
            if (sd_sec_valid) begin
                n_sec_valid = n_sec_valid + 1;
                if (b_state == 3'd3) n_sec_valid_load = n_sec_valid_load + 1;
                if (t_first_byte_ms < 0 && b_state == 3'd3)
                    t_first_byte_ms = ms_now;
            end

            // ---- boot_ctrl state changes ----------------------------
            if (b_state != b_state_q) begin
                b_state_q = b_state;
                if (b_state == 3'd2) begin
                    if (t_menu_ms < 0) begin
                        t_menu_ms = ms_now;
                        $display("[%0t] %0dms boot_ctrl -> S_MENU (%0d files enumerated)",
                                 $realtime, ms_now, file_count);
                    end
                end else begin
                    $display("[%0t] %0dms boot_ctrl -> %0s  (ld_bytes=%0d err_code=%0d start_retry=%0d)",
                             $realtime, ms_now, bname(b_state), b_ld_bytes, b_err_code, b_retry);
                end
            end

            // ---- the trigger ---------------------------------------
            if (file_start) begin
                n_file_start = n_file_start + 1;
                if (t_trig_ms < 0) t_trig_ms = ms_now;
                $display("");
                $display("[%0t] === file_start PULSE #%0d at %0d ms (%0d ms after the menu, boot=%0s) ===",
                         $realtime, n_file_start, ms_now,
                         t_menu_ms < 0 ? 0 : (ms_now - t_menu_ms), bname(b_state));
                $display("    fat32: state=%0s done=%b busy=%b pending=%b retry_cnt=%0d sec_started=%b",
                         fname(f_state), f_done, f_busy, f_pending, f_retry, f_sec_start);
                $display("    fat32: wtimer=%0d  (WAIT_TIMEOUT=67108864 = %0.3f ms of idle since the last sector event)",
                         f_wtimer, f_wtimer * (1.0e3 / CLK_HZ));
                $display("    fat32: read_sel=%0d file_count=%0d rd_left=%0d cur_cluster=%0d sec_lba=%0d",
                         file_sel, file_count, f_rd_left, f_cur_clu, f_sec_lba);
                $display("    sd   : sec_rw_fsm=%0d sd_card_cmd_fsm=%0d sd_ready=%b",
                         s_state, c_state, sd_ready_q);
            end

            // ---- fat32 watchdog / retry ----------------------------
            if (f_timeout) begin
                n_timeout_hit = n_timeout_hit + 1;
                if (!reported_timeout) begin
                    reported_timeout <= 1'b1;
                    $display("");
                    $display("!!! [%0t] %0dms fat32 WATCHDOG timeout_hit in state=%0s",
                             $realtime, ms_now, fname(f_state));
                    $display("!!!   wtimer=%0d (>= WAIT_TIMEOUT=67108864), retry_cnt=%0d sec_started=%b",
                             f_wtimer, f_retry, f_sec_start);
                    $display("!!!   trigger was %0d ms after the menu (mode=%0s)",
                             t_menu_ms < 0 ? 0 : (ms_now - t_menu_ms), modename);
                end
            end
            if (f_retry_due) begin
                n_retry_due = n_retry_due + 1;
                $display("    [%0t] %0dms fat32 sec_req RETRY #%0d in state=%0s (lba=%0d, no byte yet)",
                         $realtime, ms_now, f_retry + 4'd1, fname(f_state), f_sec_lba);
            end

            // ---- scan finished -------------------------------------
            if (fat_done && (n_fat_done == 0)) begin
                n_fat_done = n_fat_done + 1;
                $display("[%0t] %0dms fat32 scan DONE: %0d files, error=%b; wtimer=%0d starts free-running from here",
                         $realtime, ms_now, file_count, fat_error, f_wtimer);
            end

            // ---- stream end / error --------------------------------
            if (file_done) begin
                n_file_done = n_file_done + 1;
                $display("[%0t] %0dms fat32 file_done #%0d: file_error=%b sink_bytes=%0d fat_state=%0s wtimer=%0d",
                         $realtime, ms_now, n_file_done, file_error, sink_bytes,
                         fname(f_state), f_wtimer);
            end
            if (file_error && !file_error_q) begin
                n_file_error = n_file_error + 1;
                $display("[%0t] %0dms fat32 file_error ASSERTED with %0d bytes delivered (fat_state=%0s)",
                         $realtime, ms_now, sink_bytes, fname(f_state));
            end
            file_error_q <= file_error;

            // ---- finish conditions ---------------------------------
            if (b_state == 3'd4) begin          // S_RUN -> success
                finished = 1'b1;
                report_result(1'b1);
            end else if (b_state == 3'd6) begin // S_LOADERR -> failure
                finished = 1'b1;
                #1;                              // let err_code settle
                report_result(1'b0);
            end else if (b_state == 3'd5) begin // S_FALLBACK
                finished = 1'b1;
                report_result(1'b0);
            end else if ((ms_now > MAX_MS) && (ms_now < MAX_MS + 100)) begin
                finished = 1'b1;
                $display("");
                $display("!!! TIMEOUT: no terminal state after %0d ms (boot=%0s fat=%0s busy=%b done=%b)",
                         ms_now, bname(b_state), fname(f_state), f_busy, f_done);
                report_result(1'b0);
            end
        end
    end

    // ------------------------------------------------------------------
    // PASS/FAIL summary
    // ------------------------------------------------------------------
    task report_result;
        input pass_hint;
        reg ok;
        reg [63:0] exp_fnv;
        integer exp_bytes;
        begin
            case (file_sel)
                6'd0: begin exp_fnv = EXP_SEL0_FNV; exp_bytes = EXP_SEL0_BYTES; end
                6'd1: begin exp_fnv = EXP_SEL1_FNV; exp_bytes = 0;             end
                6'd2: begin exp_fnv = EXP_SEL2_FNV; exp_bytes = 0;             end
                default: begin exp_fnv = 64'd0;     exp_bytes = 0;             end
            endcase
            ok = pass_hint && (sink_bytes == EXP_SEL0_BYTES) && (sink_fnv == EXP_SEL0_FNV);
            #2;
            $display("");
            $display("--------------------------- RESULT ---------------------------");
            $display(" mode            : %0s (trigger %0d ms after the menu, hold %0d ms)",
                     modename, t_menu_ms < 0 ? 0 : (t_trig_ms - t_menu_ms), HOLD_MS);
            $display(" boot_ctrl state : %0s   err_code=%0d (1 = fat32 file_error)", bname(b_state), b_err_code);
            $display(" file_start pulses: %0d   file_done pulses: %0d   file_error seen: %0d",
                     n_file_start, n_file_done, n_file_error);
            $display(" bytes streamed  : %0d (expected %0d)   FNV-1a = %016h (expected %016h)",
                     sink_bytes, EXP_SEL0_BYTES, sink_fnv, EXP_SEL0_FNV);
            $display(" first 8 bytes   : %02h %02h %02h %02h %02h %02h %02h %02h  (iNES magic 'NES\\x1a')",
                     sink_first[0], sink_first[1], sink_first[2], sink_first[3],
                     sink_first[4], sink_first[5], sink_first[6], sink_first[7]);
            $display(" fat32: final state=%0s done=%b busy=%b wtimer=%0d",
                     fname(f_state), f_done, f_busy, f_wtimer);
            $display(" fat32: sec_req total=%0d (in S_LOAD %0d)  sec_valid bytes total=%0d (in S_LOAD %0d)",
                     n_sec_req, n_sec_req_load, n_sec_valid, n_sec_valid_load);
            $display(" fat32: watchdog hits=%0d  sec_req retries=%0d   card blocks_read=%0d",
                     n_timeout_hit, n_retry_due, card_blocks_read);
            $display(" card : crc_err=%b proto_err=%b", card_crc_err, card_proto_err);
            $display(" --------------------------------------------------------------");
            if (ok)
                $display(" RESULT: PASS  (%0d bytes, hash matches)", sink_bytes);
            else
                $display(" RESULT: FAIL  (%0d of %0d bytes, err_code=%0d)",
                         sink_bytes, EXP_SEL0_BYTES, b_err_code);
            $display("===============================================================");
            $display("");
            $finish;
        end
    endtask

endmodule
