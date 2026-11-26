// -----------------------------------------------------------------------------
// boot_ctrl - powers up, brings the SD card up, shows the game menu, streams the
//             chosen .nes into the cartridge loader, then releases the NES.
//
// Flow
//   S_BOOT     wait for the PLL and the SD card initialisation (with a timeout)
//   S_SCAN     ask the FAT32 layer to find /roms/NES and enumerate *.nes
//   S_MENU     draw the menu, navigate with Up/Down, confirm with Start/A
//   S_LOAD     stream the selected file into GameLoader (same byte interface the
//              built-in rom_feeder used, so the loader does not need to change)
//   S_RUN      hand over to the NES (downloading drops, the core leaves reset)
//   S_FALLBACK SD unusable for any reason -> fall back to the ROM baked into the
//              bitstream, so the board can never end up bricked
//
// Any failure (no card, not FAT32, no files, timeouts) lands in S_FALLBACK.
//
// Navigation is deliberately forgiving: a millisecond debounce, then auto-repeat
// (OD_REPEAT_MS between steps after OD_DELAY_MS of holding).
// -----------------------------------------------------------------------------
`timescale 1ns / 1ps

module boot_ctrl #(
    parameter integer CLK_HZ             = 21_635_000,
    parameter [15:0]  SD_INIT_TIMEOUT_MS = 16'd3000,
    parameter [15:0]  SCAN_TIMEOUT_MS    = 16'd8000,
    parameter [15:0]  LOAD_TIMEOUT_MS    = 16'd20000,
    parameter [15:0]  OD_DELAY_MS        = 16'd400,
    parameter [15:0]  OD_REPEAT_MS       = 16'd120
) (
    input  wire        clk,
    input  wire        resetn,
    input  wire        pll_locked,

    // ---- SD / FAT --------------------------------------------------------
    output reg         sd_rst,           // held high until we are ready to init
    input  wire        sd_init_done,
    output reg         fat_start,        // 1-clock pulse
    input  wire        fat_done,
    input  wire        fat_error,
    input  wire [7:0]  file_count,

    // ---- file streaming (from fat32) -------------------------------------
    output reg         file_start,
    output reg  [5:0]  file_sel,
    input  wire [7:0]  file_data,
    input  wire        file_valid,
    input  wire        file_done,
    input  wire        file_error,
    input  wire [19:0] file_size_kb,     // size the FAT layer has for the selected entry
    input  wire        loader_fail,      // GameLoader rejected the iNES image
    input  wire        loader_done,      // GameLoader finished the image (LEVEL, not a pulse)

    // ---- debug trace inputs (DBG_TRACE builds; unused otherwise) ---------
    input  wire [3:0]  dbg_fat_why,      // fat32: which branch set file_error
    input  wire [4:0]  dbg_fat_state,    // fat32: raw FSM state
    input  wire [15:0] dbg_sd,           // SD driver: FSM states + handshake

    /* verilator lint_off UNUSEDSIGNAL */
    input  wire [63:0] loader_flags,     // iNES header info: [10:8] prg_size, [13:11] chr_size
    /* verilator lint_on UNUSEDSIGNAL */

    // ---- OSD --------------------------------------------------------------
    output reg         osd_render,       // 1-clock pulse: redraw
    output reg  [5:0]  osd_sel,
    output reg  [5:0]  osd_top,          // scroll window start
    output reg  [1:0]  osd_state,        // 0 boot / 1 menu / 2 loading / 3 error
    output reg  [19:0] osd_dbg,          // debug footer payload
    input  wire        osd_busy,

    // ---- user input (merged SNES-order button vector) ---------------------
    // Only Up / Down / Start / A are used for navigation; the warning about the
    // remaining bits is intentional.
    /* verilator lint_off UNUSEDSIGNAL */
    input  wire [11:0] btns,
    /* verilator lint_on UNUSEDSIGNAL */

    // ---- cartridge loader byte stream -------------------------------------
    output reg         downloading,      // 1 while the image is streamed in
    output reg  [7:0]  ld_data,
    output reg         ld_valid,

    // ---- status -----------------------------------------------------------
    output reg         use_builtin,      // fall back to the baked-in ROM
    output reg         sd_ok,
    output reg         running           // NES is running a loaded game
);
    // ---- millisecond timebase --------------------------------------------
    localparam integer CLK_PER_MS = CLK_HZ / 1000;
    reg [31:0] ms_div;
    wire       ms_tick = (ms_div >= CLK_PER_MS - 1);

    reg [15:0] ms_cnt;                   // free-running ms counter (wraps)

    always @(posedge clk) begin
        if (!resetn) begin
            ms_div <= 32'd0;
            ms_cnt <= 16'd0;
        end else if (ms_tick) begin
            ms_div <= 32'd0;
            ms_cnt <= ms_cnt + 16'd1;
        end else begin
            ms_div <= ms_div + 32'd1;
        end
    end

    // ---- states -----------------------------------------------------------
    localparam [2:0] S_BOOT = 3'd0, S_SCAN = 3'd1, S_MENU = 3'd2,
                     S_LOAD = 3'd3, S_RUN = 3'd4, S_FALLBACK = 3'd5,
                     S_LOADERR = 3'd6;

    reg [2:0]  state;
    reg [15:0] t0;                       // timestamp for the current state

    // ---- navigation -------------------------------------------------------
    // Explicitly named per-key registers.  The earlier version packed them with
    // `{btns[4], btns[5]}` and then read bit 0 as "up", which is bit 5 = DOWN -
    // i.e. the menu moved the wrong way round.
    reg         nav_up, nav_down, nav_up_p, nav_down_p;
    wire        up_press   = nav_up   & ~nav_up_p;
    wire        down_press = nav_down & ~nav_down_p;
    wire        up_hold    = nav_up;
    wire        down_hold  = nav_down;

    // Confirm on Start, Select or A so any of the obvious keys works:
    //   Enter / 右Shift / 空格 on a keyboard, Start or A on a pad.
    wire        confirm    = (btns[3] | btns[2] | btns[8]);
    reg  [1:0]  cfm_sync;
    wire        cfm_press  = cfm_sync[0] & ~cfm_sync[1];

    reg  [5:0]  sel;
    reg  [5:0]  top;                     // first item visible in the menu
    localparam [5:0] MENU_ROWS = 6'd16;  // must match osd_text MAX_ITEMS
    reg  [23:0] ld_bytes;                // bytes actually streamed into GameLoader
    reg  [3:0]  err_code;                // why the last load failed
    reg  [15:0] start_wait;              // ms since file_start with no data
    reg  [2:0]  start_retry;             // how many times we re-asked for the stream

    // ---- patches 1/3: wait for the loader, then for the player's fingers ----
    // A stream can end with the size class accepted but the game not runnable:
    // file_done only says "fat32 sent its last byte".  GameLoader needs one more
    // clock to notice bytes_left==0, so the release must wait for its verdict.
    reg         stream_end;              // file_done seen and size class accepted
    reg  [11:0] finish_wait;             // clocks spent waiting for loader_done
    reg  [15:0] gate_t0;                 // ms stamp: when the release gate armed
    reg         btn_armed;               // every button has been up at least once
    localparam [11:0] FINISH_WAIT_MAX = 12'd4095;  // ~190 us @ 21.635 MHz
    localparam [15:0] GATE_ESCAPE_MS  = 16'd2000;  // stuck key must not brick boot

    localparam [3:0] ERR_NONE   = 4'd0,
                     ERR_FILE   = 4'd1,  // fat32 reported file_error
                     ERR_SHORT  = 4'd2,  // stream ended with too few bytes
                     ERR_BIG    = 4'd3,  // PRG/CHR bigger than the cartridge
                     ERR_BADROM = 4'd4,  // GameLoader rejected the header
                     ERR_TIMEOUT= 4'd5,
                     ERR_INCOMPLETE = 4'd6,  // stream ended, loader never finished
                     ERR_MAPPER     = 4'd7;  // mapper not enabled in cart.sv

    // ---- mapper support table (patch 2) --------------------------------------
    // One bit per mapper number 0..255: 1 = rtl/vendor/nestang/cart.sv actually
    // enables it.  Regenerate with:
    //   grep -vE '^[[:space:]]*//' rtl/vendor/nestang/cart.sv \
    //     | grep -oE 'me\[[0-9]+\]' | grep -oE '[0-9]+' | awk '$1<256' \
    //     | sort -n | uniq
    // then set bit N for every N in that list (114 numbers, 2026-11 tree; the
    // cart.sv CHR-RAM port patch did not change any me[] index - re-checked).
    // A packed bitmap beats a 114-entry case: this is ~6-10 LUT6 for the whole
    // table, while a case/priority chain on 8 bits costs tens of LUTs and 114
    // lines to keep in sync by hand.
    localparam [63:0] MAPPER_BITS_0 = 64'h0001C67FD00DAEBF;  //  0.. 63
    localparam [63:0] MAPPER_BITS_1 = 64'h00C38A22FFCDF5FF;  // 64..127
    localparam [63:0] MAPPER_BITS_2 = 64'hC310383CCF7EBF30;  //128..191
    localparam [63:0] MAPPER_BITS_3 = 64'h80080512040EC00D;  //192..255

    function automatic mapper_supported;
        input [7:0] m;
        begin
            case (m[7:6])
            2'd0:    mapper_supported = MAPPER_BITS_0[m[5:0]];
            2'd1:    mapper_supported = MAPPER_BITS_1[m[5:0]];
            2'd2:    mapper_supported = MAPPER_BITS_2[m[5:0]];
            default: mapper_supported = MAPPER_BITS_3[m[5:0]];
            endcase
        end
    endfunction
    reg  [15:0] od_delay;                // ms spent holding before repeat starts
    reg  [15:0] od_rep;                  // ms between repeats

    // ---- automatic selection (bring-up aid) -------------------------------
    // `make DEFS="-DRES_720P -DAUTO_LOAD"` builds a bitstream that waits a few
    // seconds on the menu and then confirms the highlighted entry by itself, so
    // the whole SD -> FAT32 -> GameLoader -> NES path can be verified with no
    // keyboard attached.
    reg [15:0] menu_ms;                  // ms spent in the menu (arming timer)
    always @(posedge clk) begin
        if (!resetn || state != S_MENU)            menu_ms <= 16'd0;
        else if (ms_tick && menu_ms != 16'hFFFF)   menu_ms <= menu_ms + 16'd1;
    end
    wire menu_armed = (`ifdef MENU_ARM_MS
                       `MENU_ARM_MS
`else
                       16'd0
`endif
                       <= menu_ms);

`ifdef AUTO_LOAD
    reg [15:0] auto_ms;
    wire auto_confirm = (auto_ms > 16'd3000);
    always @(posedge clk) begin
        if (!resetn || state != S_MENU) begin
            auto_ms <= 16'd0;
        end else if (ms_tick && auto_ms != 16'hFFFF) begin
            auto_ms <= auto_ms + 16'd1;
        end
    end
`else
    wire auto_confirm = 1'b0;
`endif

    // ---- menu bookkeeping -------------------------------------------------
    reg         render_pending;
    reg  [2:0]  render_settle;           // give the OSD a few clocks

    // ---- fallback dwell timer --------------------------------------------
    // Show the "CARD ERROR" screen for a few seconds before quietly falling back
    // to the built-in ROM, so a failing card is visible instead of looking like
    // the SD support simply does not exist.
    localparam [15:0] FALLBACK_DWELL_MS = 16'd4000;
    reg [15:0] fb_ms;

`ifdef DBG_TRACE
    // ---- on-screen trace -------------------------------------------------
    // With -DDBG_TRACE the OSD footer (5 hex digits, needs -DOSD_DBG) turns
    // into a logic-analyser readout so a load failure can be diagnosed from a
    // capture-card screenshot.  Four pages rotate at 5 Hz, each forced onto
    // the screen (see the footer format in rtl/osd/osd_text.v):
    //   page 0:  why[3:0]  + ms spent in S_LOAD   (0 => rejected immediately)
    //   page 1:  file_sel(6) file_count(8) fat_state(5) 0
    //   page 2:  SD driver {rw_state(5) cmd_state(4) cmd_err blk_req blk_val}
    //   page 3:  err_code(4) + ld_bytes[15:0]
    reg  [1:0]  dbg_page;
    reg  [15:0] dbg_div;
    reg  [15:0] err_ms;                  // ms from the trigger to the failure
    wire [19:0] dbg_p0   = {dbg_fat_why, err_ms};
    wire [19:0] dbg_p1   = {file_sel, file_count, dbg_fat_state, 1'b0};
    // dbg_sd[15:11] rw FSM, [10:7] cmd FSM, [6] cmd_err, [5] blk_req,
    // [4] blk_valid, [3] sd_init_done
    wire [19:0] dbg_p2   = {4'b0000, dbg_sd};
    wire [19:0] dbg_p3   = {err_code, ld_bytes[15:0]};
    wire [19:0] dbg_show = (dbg_page == 2'd0) ? dbg_p0 :
                           (dbg_page == 2'd1) ? dbg_p1 :
                           (dbg_page == 2'd2) ? dbg_p2 : dbg_p3;
`endif

    // ---- single-shot helpers ---------------------------------------------

    always @(posedge clk) begin
        if (!resetn) begin
            state          <= S_BOOT;
            t0             <= 16'd0;
            sd_rst         <= 1'b1;
            fat_start      <= 1'b0;
            file_start     <= 1'b0;
            file_sel       <= 6'd0;
            osd_render     <= 1'b0;
            osd_sel        <= 6'd0;
            osd_top        <= 6'd0;
            top            <= 6'd0;
            osd_state      <= 2'd0;
            downloading    <= 1'b0;
            ld_data        <= 8'd0;
            ld_valid       <= 1'b0;
            use_builtin    <= 1'b0;
            sd_ok          <= 1'b0;
            running        <= 1'b0;
            sel            <= 6'd0;
            nav_up         <= 1'b0;
            nav_down       <= 1'b0;
            nav_up_p       <= 1'b0;
            nav_down_p     <= 1'b0;
            cfm_sync       <= 2'b00;
            fb_ms          <= 16'd0;
            ld_bytes       <= 24'd0;
            err_code       <= 4'd0;
            stream_end     <= 1'b0;
            finish_wait    <= 12'd0;
            gate_t0        <= 16'd0;
            btn_armed      <= 1'b0;
            osd_dbg        <= 20'd0;
            od_delay       <= 16'd0;
            od_rep         <= 16'd0;
            render_pending <= 1'b0;
            render_settle  <= 3'd0;
`ifdef DBG_TRACE
            dbg_page       <= 2'd0;
            dbg_div        <= 16'd0;
            err_ms         <= 16'd0;
`endif
        end else begin
            fat_start  <= 1'b0;
            file_start <= 1'b0;
            osd_render <= 1'b0;
            ld_valid   <= 1'b0;

            // ---- button synchronisers (btns is already in the clk domain) --
            nav_up     <= btns[4];        // SNES-order bit 4 = UP
            nav_down   <= btns[5];        // SNES-order bit 5 = DOWN
            nav_up_p   <= nav_up;
            nav_down_p <= nav_down;
            cfm_sync <= {confirm, cfm_sync[0]};

            // "Every button has been released at least once since power-on."
            // A key held while the menu appears must not count as a press, and a
            // button held through a load must not be seen by the NES on its very
            // first frame.
            //
            // DEVIATION from docs/pending-rtl-patches.md §3.4(b): the power-on
            // form was measured to be dead code on this board - every input path
            // (uart_btn after reset, pad_input's first scan) drives btns = 0 for
            // the first ~16 ms after reset, so btn_armed is already 1 by the time
            // the menu appears, and a START held from before power-up still
            // auto-confirmed the menu (verified on hardware).  Clearing it while
            // the menu is NOT up makes the flag mean what the patch intends: "all
            // keys have been up since the menu appeared".
            if (state != S_MENU)
                btn_armed <= 1'b0;
            else if (btns == 12'd0)
                btn_armed <= 1'b1;

            if (state == S_BOOT) begin
                sd_rst <= 1'b0;
                osd_state <= 2'd0;
                if (!pll_locked) begin
                    t0 <= ms_cnt;
                end else if (sd_init_done) begin
                    // give the card a moment after init, then scan
                    if (ms_cnt - t0 > 16'd50) begin
                        state       <= S_SCAN;
                        t0          <= ms_cnt;
                        fat_start   <= 1'b1;
                        sd_ok       <= 1'b1;
                    end
                end else if (ms_cnt - t0 > SD_INIT_TIMEOUT_MS) begin
                    state     <= S_FALLBACK;
                    osd_state <= 2'd3;
                end
            end

            else if (state == S_SCAN) begin
                osd_state <= 2'd0;
                render_pending <= 1'b1;
                if (fat_done) begin
                    if (file_count == 8'd0 || fat_error) begin
                        state     <= S_FALLBACK;
                        osd_state <= 2'd3;
                    end else begin
                        state          <= S_MENU;
                        osd_state      <= 2'd1;
                        sel            <= 6'd0;
                        top            <= 6'd0;
                        render_pending <= 1'b1;
                        t0             <= ms_cnt;
                    end
                end else if (fat_error || (ms_cnt - t0 > SCAN_TIMEOUT_MS)) begin
                    state     <= S_FALLBACK;
                    osd_state <= 2'd3;
                end
            end

            else if (state == S_MENU) begin
                osd_sel   <= sel;
                osd_state <= 2'd1;

                // Keep the selection inside the visible window so a card with more
                // games than rows scrolls instead of becoming unreachable.
                if (sel < top) begin
                    top <= sel;
                end else if (sel >= top + MENU_ROWS) begin
                    top <= sel - MENU_ROWS + 6'd1;
                end
                osd_top <= top;

                // ---- navigation with auto-repeat -------------------------
                if (up_press || down_press) begin
                    if (up_press) begin
                        sel <= (sel == 6'd0) ? 6'd0 : sel - 6'd1;
                    end else begin
                        sel <= (sel + 6'd1 >= file_count[5:0]) ? sel : sel + 6'd1;
                    end
                    fb_ms          <= 16'd0;
            ld_bytes       <= 24'd0;
            od_delay       <= 16'd0;
                    od_rep         <= 16'd0;
                    render_pending <= 1'b1;
                end else if (up_hold || down_hold) begin
                    // wait OD_DELAY_MS, then step every OD_REPEAT_MS
                    if (ms_tick) begin
                        if (od_delay < OD_DELAY_MS) begin
                            od_delay <= od_delay + 16'd1;
                        end else if (od_rep >= OD_REPEAT_MS - 1) begin
                            od_rep <= 16'd0;
                            if (up_hold && sel != 6'd0) begin
                                sel <= sel - 6'd1;
                                render_pending <= 1'b1;
                            end else if (down_hold && (sel + 6'd1 < file_count[5:0])) begin
                                sel <= sel + 6'd1;
                                render_pending <= 1'b1;
                            end
                        end else begin
                            od_rep <= od_rep + 16'd1;
                        end
                    end
                end else begin
                    od_delay <= 16'd0;
                    od_rep   <= 16'd0;
                end

                // Fire on the edge *or* while the key is held.  A menu only
                // needs one trigger and the state leaves S_MENU immediately, so
                // accepting the level as well makes it immune to an edge that
                // was consumed before the menu appeared.
                // `btn_armed` gates the LEVEL form of the confirm: a key that was
                // already down when the menu appeared (or a stuck bridge bit) no
                // longer confirms by itself, but an edge still works the moment
                // every key has been up once.  Paging above is deliberately NOT
                // gated, so a jammed START cannot make the menu unusable.
                if (((cfm_press | confirm) & menu_armed & btn_armed) | auto_confirm) begin
                    state          <= S_LOAD;
                    osd_state      <= 2'd2;
                    render_pending <= 1'b1;
                    file_sel       <= sel;
                    file_start     <= 1'b1;
                    downloading    <= 1'b1;      // rising edge resets GameLoader
                    ld_bytes       <= 24'd0;     // fresh byte counter for this attempt
                    stream_end     <= 1'b0;      // (patch 1) new attempt
                    t0             <= ms_cnt;
                end
            end

            else if (state == S_LOAD) begin
                osd_state <= 2'd2;

                // The FAT layer only honours read_start while it is idle; if the
                // request is ever missed the stream would never begin and the NES
                // would be released with an empty cartridge.  Re-ask a few times
                // until the first byte shows up.
                if (ms_tick && ld_bytes == 24'd0 && start_retry != 3'd7) begin
                    if (start_wait >= 16'd50) begin
                        start_wait  <= 16'd0;
                        start_retry <= start_retry + 3'd1;
                        file_start  <= 1'b1;
                        file_sel    <= sel;
                    end else begin
                        start_wait <= start_wait + 16'd1;
                    end
                end

                if (file_valid) begin
                    ld_data  <= file_data;
                    ld_valid <= 1'b1;
                    ld_bytes <= ld_bytes + 24'd1;
                end
                // ---- wait for GameLoader's verdict (patch 1) --------------------
                if (stream_end) begin
                    // The bytes are all in and the size class is legal, but the
                    // cartridge does not know its mapper yet: top.v latches
                    // mapper_flags on loader_done.  Releasing the CPU before that
                    // runs the game against mapper 0 with an all-zero PRG/CHR mask
                    // (every read aliases the first 16 KB), i.e. a black screen.
                    if (loader_done && !loader_fail) begin
                        // ... and do not hand the console over while a button is
                        // still down: the NES polls $4016 on its very first frame,
                        // so a START held through the load boots some games
                        // paused.  Bounded by 2 s so a jammed pad key or a stuck
                        // bridge bit cannot keep the console from ever starting.
                        if (btns == 12'd0 ||
                            (ms_cnt - gate_t0) > GATE_ESCAPE_MS) begin
                            downloading <= 1'b0;   // top.v drops reset_nes one clock
                            running     <= 1'b1;   // later, after mapper_flags is valid
                            state       <= S_RUN;
                        end
                    end else if (loader_fail) begin
                        // Bad iNES header: GameLoader asserted done AND error together.
                        downloading    <= 1'b0;
                        err_code       <= ERR_BADROM;
                        state          <= S_LOADERR;
                        osd_state      <= 2'd3;
                        render_pending <= 1'b1;
                        fb_ms          <= 16'd0;
`ifdef DBG_TRACE
                        err_ms         <= ms_cnt - t0;
`endif
                    end else if (finish_wait != FINISH_WAIT_MAX) begin
                        finish_wait <= finish_wait + 12'd1;
                    end else begin
                        // 4095 clocks (~190 us) of silence: the image declares
                        // more bytes than the stream delivered -> it is truncated.
                        downloading    <= 1'b0;
                        err_code       <= ERR_INCOMPLETE;
                        state          <= S_LOADERR;
                        osd_state      <= 2'd3;
                        render_pending <= 1'b1;
                        fb_ms          <= 16'd0;
`ifdef DBG_TRACE
                        err_ms         <= ms_cnt - t0;
`endif
                    end
                end else if (file_done) begin
                    // The cartridge provides 480 KB of CHR space and 512 KB of PRG,
                    // but the accepted-image limit kept here is still the familiar
                    // 256 KB CHR class (and 512 KB PRG): anything bigger is
                    // rejected rather than released, because a truncated image just
                    // shows a black screen, which is useless.
                    // prg_size/chr_size are log2-style page-class codes: 5 = 512 KB
                    // for PRG, 5 = 256 KB for CHR; 6/7 mean bigger than we accept.
                    if (ld_bytes < 24'd1024 ||
                        loader_flags[10:8] > 3'd5 || loader_flags[13:11] > 3'd5) begin
                        err_code <= file_error      ? ERR_FILE  :
                                    (ld_bytes < 24'd1024) ? ERR_SHORT : ERR_BIG;
                        downloading    <= 1'b0;
                        state          <= S_LOADERR;
                        osd_state      <= 2'd3;
                        render_pending <= 1'b1;
                        fb_ms          <= 16'd0;
`ifdef DBG_TRACE
                        err_ms         <= ms_cnt - t0;
`endif
                    end else if (!mapper_supported(loader_flags[7:0])) begin
                        // cart.sv only wires up the mappers in the table above.  For
                        // anything else its tri-state pulls leave PRG reads on open
                        // bus (prg_dout_b = tri1) and never assert vram_ce, so the
                        // game hangs on a black screen with no message at all.
                        // Refusing it here turns a silent hang into an error page.
                        downloading    <= 1'b0;
                        err_code       <= ERR_MAPPER;
                        state          <= S_LOADERR;
                        osd_state      <= 2'd3;
                        render_pending <= 1'b1;
                        fb_ms          <= 16'd0;
`ifdef DBG_TRACE
                        err_ms         <= ms_cnt - t0;
`endif
                    end else begin
                        // Release is deferred to the stream_end branch above so
                        // mapper_flags is valid before the CPU leaves reset.
                        stream_end  <= 1'b1;
                        finish_wait <= 12'd0;
                        gate_t0     <= ms_cnt;   // patch 3: start the escape timer
                    end
                end else if (file_error || loader_fail ||
                             (ms_cnt - t0 > LOAD_TIMEOUT_MS)) begin
                    // Do NOT release the NES with a bad cartridge in place: it
                    // would just show a black screen.  Report it and offer the
                    // menu again instead.
                    downloading    <= 1'b0;
                    state          <= S_LOADERR;
                    osd_state      <= 2'd3;
                    render_pending <= 1'b1;
                    fb_ms          <= 16'd0;
`ifdef DBG_TRACE
                    err_ms         <= ms_cnt - t0;
`endif
                    err_code       <= file_error  ? ERR_FILE :
                                      loader_fail ? ERR_BADROM : ERR_TIMEOUT;
                end
            end

            else if (state == S_RUN) begin
                osd_state <= 2'd1;
                // stay here; a reset starts the whole flow again
            end

            else if (state == S_LOADERR) begin
                // keep the NES held in reset so the OSD owns the screen, and put
                // the failure reason on display: "e kk" = code + KiB streamed
                osd_state <= 2'd3;
                // "e bbbb" = failure code + low 16 bits of the byte counter
`ifndef DBG_TRACE
                osd_dbg   <= {err_code, ld_bytes[7:0], file_size_kb[7:0]};
`endif
                if (ms_tick && fb_ms != 16'hFFFF) begin
                    fb_ms <= fb_ms + 16'd1;
                end
                if (fb_ms > 16'd15000) begin
                    state          <= S_MENU;
                    osd_state      <= 2'd1;
                    render_pending <= 1'b1;
                end
            end

            else begin // S_FALLBACK
                sd_rst      <= 1'b0;
                downloading <= 1'b0;
                osd_state   <= 2'd3;
                if (ms_tick && fb_ms != 16'hFFFF) begin
                    fb_ms <= fb_ms + 16'd1;
                end
                if (fb_ms > FALLBACK_DWELL_MS) begin
                    use_builtin <= 1'b1;   // let rom_feeder run
                end
            end

            if (state != S_FALLBACK && state != S_LOADERR) begin
                fb_ms <= 16'd0;
            end

            // normal states show the live button vector in the debug footer
`ifdef DBG_TRACE
            osd_dbg <= dbg_show;
`else
            if (state != S_LOADERR) begin
                osd_dbg <= {4'd0, btns, 4'd0};
            end
`endif

`ifdef DBG_TRACE
            // ---- rotate the trace page and force it onto the screen (5 Hz)
            if (ms_tick) begin
                if (dbg_div == 16'd199) begin
                    dbg_div        <= 16'd0;
                    dbg_page       <= dbg_page + 2'd1;
                    render_pending <= 1'b1;
                end else begin
                    dbg_div <= dbg_div + 16'd1;
                end
            end
`endif

            // ---- kick a redraw a few clocks after anything changed ---------
            if (render_pending) begin
                if (render_settle == 3'd7) begin
                    render_settle  <= 3'd0;
                    render_pending <= 1'b0;
                    if (!osd_busy) begin
                        osd_render <= 1'b1;
                    end
                end else begin
                    render_settle <= render_settle + 3'd1;
                end
            end
        end
    end

endmodule
