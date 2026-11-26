// -----------------------------------------------------------------------------
// top - NES console on Colorlight i9+ (XC7A50T-FGG484-1) + XI050AB baseboard.
//
//   rtl/vendor/nestang/...  NESTang NES core (NES + cart_top + T65 + PPU + APU
//                           + mappers + hdl-util/hdmi), GPLv3, see README
//   rtl/board/clk_gen.v     25 MHz -> 21.635 MHz NES / 75 MHz pixel / 375 MHz 5x
//                           (720p build; the 480p build divides differently)
//   rtl/sdram/cart_sdram_wide.v  cartridge in the core board's SDRAM (u_cart):
//                           512 KB PRG + 480 KB CHR + 16 KB RAM
//   rtl/sdcard/*            vendor SPI driver + our FAT32 reader (/roms/NES)
//   rtl/osd/osd_text.v      on-screen game menu (text renderer + font)
//   rtl/board/boot_ctrl.v   boot sequencer: SD init -> FAT32 scan -> menu ->
//                           load -> release the NES
//   rtl/board/rom_feeder.v  compiled-in .nes image, used only as a fallback
//   rtl/video/*             256x240 -> 640x480p60 or 1280x720p60 HDMI with
//                           OSERDESE2 TMDS
//   rtl/input/pad_input.v   SNES gamepad (or the 4 on-board keys as a fallback)
//
// Boot sequence: the PLL locks, a 4096-clk_nes power-on reset expires, and the
// SDRAM cartridge then runs its own ~200 us power-on init. boot_ctrl is held in
// reset until that finishes, because the controller silently drops the first
// writes otherwise. boot_ctrl next brings the SD card up, asks the FAT32 layer to
// enumerate /roms/NES/*.nes, draws the "NES SD LOADER" menu (Up/Down/Enter, each
// file's size right-aligned, scrolling past 16 entries) and streams the chosen
// image into GameLoader, which writes PRG ROM to 0x000000 and CHR ROM to 0x200000
// in the SDRAM cartridge. When `loading` drops, the NES is released from reset and
// runs. If the card is missing / not FAT32 / has no .nes files, a small .nes baked
// into the bitstream (rom_feeder) is loaded instead, so the board can never be
// left with nothing on screen.
//
// Everything the board has to offer is used except the Ethernet PHYs and the
// ADV7611 HDMI *input* (HDMI here is output only).
// -----------------------------------------------------------------------------
`timescale 1ns / 1ps
`include "rom_config.vh"

module top #(
    parameter integer SIM_PRG_AW = 15,
    parameter integer SIM_CHR_AW = 13
) (
    input  wire        clk25,          // K4, 25 MHz
    input  wire [3:0]  key,            // U17 P17 V17 N17, active low

    output wire [3:0]  led,            // N14 P15 P16 R16, active low
    output wire [3:0]  eth_led,        // U7 U6 P5 T6, active low

    // SNES gamepad on the left 2x34 header (3.3 V)
    output wire        pad_latch,
    output wire        pad_clk,
    input  wire        pad_data,

    // Input bridge: USB/Bluetooth gamepad or keyboard via a small MCU
    // (ESP32-S3 / RP2040 ...).  One 3.3 V UART line, 4-byte frames, see
    // rtl/input/uart_btn.v for the protocol.
    input  wire        uart_btn_rx,

    // SDRAM (core board M12L64322A, 32-bit).  CS#, CKE and DQM[3:0] are wired to
    // constants on the baseboard and are deliberately not FPGA pins here.
    inout  wire [31:0] sdram_dq,
    output wire [10:0] sdram_a,
    output wire [1:0]  sdram_ba,
    output wire        sdram_nwe,
    output wire        sdram_ncas,
    output wire        sdram_nras,
    output wire        sdram_clk,

    // SD card slot (4-wire SPI)
    output wire        sd_ncs,
    output wire        sd_dclk,
    output wire        sd_mosi,
    input  wire        sd_miso,

    // HDMI output
    output wire        tmds_clk_p,
    output wire        tmds_clk_n,
    output wire [2:0]  tmds_d_p,
    output wire [2:0]  tmds_d_n

`ifdef SIMULATION
    ,
    output wire [23:0] dbg_rgb,
    output wire        dbg_active,
    output wire [10:0] dbg_cx,
    output wire [9:0]  dbg_cy,
    output wire        dbg_pix_clk,
    output wire [3:0]  dbg_status      // {loading, pad_ok, loader_fail, sys_resetn}
`endif
);

    // =========================================================================
    // Clocks
    // =========================================================================
    // 720p build (-DRES_720P, default): 75.000 / 375.000 / 21.634615 MHz
    // 480p build (make DEFS=):          25.000 / 125.000 / 21.341463 MHz
    wire clk_nes;    // 21.634615 MHz (720p) / 21.341463 MHz (480p)
    wire clk_pixel;  // 75.000 MHz (720p) / 25.000 MHz (480p)
    wire clk5x;      // 375.000 MHz (720p) / 125.000 MHz (480p)
    wire pll_locked;
    wire clk25_bufg;

    clk_gen u_clk (
        .clk25   (clk25),
        .clk_nes (clk_nes),
        .clk_pix (clk_pixel),
        .clk5x   (clk5x),
        .locked  (pll_locked),
        .clk25_g (clk25_bufg)
    );

    // Power-on reset: hold the NES in reset for 4096 master clocks after the MMCM
    // locks. The board has no reset button (and the 4 keys are game buttons).
    reg [12:0] rst_cnt = 13'd0;
    reg        sys_resetn = 1'b0;
    always @(posedge clk_nes) begin
        if (!pll_locked) begin
            rst_cnt    <= 13'd0;
            sys_resetn <= 1'b0;
        end else if (rst_cnt != 13'h1FFF) begin
            rst_cnt    <= rst_cnt + 13'd1;
            sys_resetn <= 1'b0;
        end else begin
            sys_resetn <= 1'b1;
        end
    end

    // =========================================================================
    // ROM sources
    //
    //   normal  : SD card -> FAT32 -> file stream -> GameLoader
    //   fallback: the .nes baked into the bitstream (rom_feeder), used when the
    //             card is missing / not FAT32 / has no .nes files, so the board
    //             can never be left with nothing on screen.
    // =========================================================================
    wire        use_builtin;        // 1 = SD path failed, run the baked-in ROM
    wire        sd_ok;
    wire        running;

    wire        builtin_downloading;
    wire [7:0]  builtin_do;
    wire        builtin_do_valid;

    rom_feeder feeder (
        .clk         (clk_nes),
        .reset       (~sys_resetn | ~use_builtin),   // only runs on fallback
        .downloading (builtin_downloading),
        .odata       (builtin_do),
        .odata_clk   (builtin_do_valid)
    );

    wire        sd_downloading;     // 1 while a file is streamed out of the card
    wire [7:0]  sd_ld_data;
    wire        sd_ld_valid;

    wire        loading         = sd_downloading | builtin_downloading;
    wire [7:0]  loader_do       = sd_downloading ? sd_ld_data  : builtin_do;
    wire        loader_do_valid = sd_downloading ? sd_ld_valid : builtin_do_valid;

    // ---- SD card SPI driver ------------------------------------------------
    wire        sd_init_done;
    wire        fat_sec_req;
    wire [31:0] fat_sec_addr;
    wire [7:0]  sd_sec_data;
    wire        sd_sec_valid;
    wire        sd_sec_end;
    wire        sd_rst;

    sd_card_top #(
        // 21.635 MHz / ((55 + 2) * 2) = 189.8 kHz during init, inside the SD
        // spec's 100..400 kHz window; high speed is 21.635/4 = 5.4 MHz.
        .SPI_LOW_SPEED_DIV  (55),
        .SPI_HIGH_SPEED_DIV (0)
    ) u_sd (
        .clk                    (clk_nes),
        .rst                    (sd_rst | ~sys_resetn),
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
        .sd_sec_write_end       (),
        .dbg_sd                 (sd_dbg)
    );

    // sd_init_done is raised by the driver before it has finished its own
    // setup (it still sends CMD16), and a sector request that arrives too early
    // is simply dropped.  Hold fat32 off for ~1024 clocks (~47 us) so its very
    // first read cannot be lost.
    reg  [9:0] sd_ready_cnt;
    reg        sd_ready_q;
    always @(posedge clk_nes) begin
        if (!sys_resetn || !sd_init_done) begin
            sd_ready_cnt <= 10'd0;
            sd_ready_q   <= 1'b0;
        end else if (sd_ready_cnt != 10'h3FF) begin
            sd_ready_cnt <= sd_ready_cnt + 10'd1;
        end else begin
            sd_ready_q   <= 1'b1;
        end
    end

    // ---- FAT32 reader ------------------------------------------------------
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
    wire [3:0]  fat_dbg_why;      // DBG_TRACE only (fat32 internal error branch)
    wire [4:0]  fat_dbg_state;    // DBG_TRACE only (fat32 FSM state)
    wire [15:0] sd_dbg;           // DBG_TRACE only (SD driver FSM states)

    fat32 u_fat (
        .clk        (clk_nes),
        .resetn     (sys_resetn),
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
        .file_error (file_error),
        .dbg_why    (fat_dbg_why),
        .dbg_state  (fat_dbg_state)
    );

    // ---- on-screen menu ----------------------------------------------------
    wire        osd_render;
    wire        osd_busy;
    wire [5:0]  osd_sel;
    wire [5:0]  osd_top;
    wire [19:0] osd_dbg;
    wire [1:0]  osd_state;
    wire [15:0] osd_addr;
    wire [5:0]  osd_pixel;
    wire        osd_we;
    wire        osd_done;

    osd_text u_osd (
        .clk          (clk_nes),
        .resetn       (sys_resetn),
        .render_start (osd_render),
        .sel          (osd_sel),
        .top_item     (osd_top),
        .item_count   (file_count),
        .state        (osd_state),
`ifdef OSD_DBG
        .dbg_btns     (osd_dbg),
`endif
        .rd_item      (name_idx),
        .rd_pos       (name_pos),
        .rd_char      (name_char),
        .rd_size_idx  (size_idx),
        .rd_size_kb   (size_kb),
        .fb_addr      (osd_addr),
        .fb_pixel     (osd_pixel),
        .fb_we        (osd_we),
        .busy         (osd_busy),
        // `done` pulses when a whole menu frame has been written into the
        // framebuffer; the video path publishes the bank on it (double buffered
        // menu, see rtl/video/nes2hdmi_out.sv).
        .done         (osd_done)
    );

    // ---- boot sequencer ----------------------------------------------------
    boot_ctrl u_boot (
        .clk        (clk_nes),
        // The cartridge now lives in SDRAM, which needs its own ~200 us power-on
        // sequence.  Nothing may touch it before that finishes or the first
        // writes are silently dropped, so hold the boot sequencer in reset.
        .resetn     (sys_resetn & ~sdram_init_busy),
        .pll_locked (pll_locked),
        .sd_rst     (sd_rst),
        .sd_init_done (sd_init_done),
        .fat_start  (fat_start),
        .fat_done   (fat_done),
        .fat_error  (fat_error),
        .file_count (file_count),
        .file_start (file_start),
        .file_sel   (file_sel),
        .file_data  (file_data),
        .file_valid (file_valid),
        .file_done  (file_done),
        .file_error (file_error),
        .file_size_kb(size_kb),
        .loader_fail(loader_fail),
        .loader_done(loader_done),
        .loader_flags(loader_flags),
        .dbg_fat_why(fat_dbg_why),
        .dbg_fat_state(fat_dbg_state),
        .dbg_sd    (sd_dbg),
        .osd_render (osd_render),
        .osd_sel    (osd_sel),
        .osd_top    (osd_top),
        .osd_state  (osd_state),
        .osd_dbg    (osd_dbg),
        .osd_busy   (osd_busy),
        .btns       (btns),
        .downloading(sd_downloading),
        .ld_data    (sd_ld_data),
        .ld_valid   (sd_ld_valid),
        .use_builtin(use_builtin),
        .sd_ok      (sd_ok),
        .running    (running)
    );

    // The menu owns the framebuffer whenever we are not yet running a game.
    wire osd_mode = ~running & ~use_builtin;

    reg         loading_r;
    wire        loader_reset = loading & ~loading_r;
    always @(posedge clk_nes)
        loading_r <= loading;

    wire [21:0] loader_addr;
    wire [7:0]  loader_write_data;
    wire        loader_write;
    wire [63:0] loader_flags;
    wire        loader_done;
    wire        loader_busy;
    wire        loader_fail;

    reg  [63:0] mapper_flags;

    GameLoader loader (
        .clk              (clk_nes),
        .reset            (~sys_resetn | loader_reset),
        .downloading      (loading),
        .filetype         (8'b0000_0010),   // type_nes
        .is_bios          (1'b0),
        .invert_mirroring (1'b0),
        .indata           (loader_do),
        .indata_clk       (loader_do_valid),
        .mem_addr         (loader_addr),
        .mem_data         (loader_write_data),
        .mem_write        (loader_write),
        .bios_download    (),
        .mapper_flags     (loader_flags),
        .busy             (loader_busy),
        .done             (loader_done),
        .error            (loader_fail),
        .rom_loaded       ()
    );

    // Stretch the loader write pulse over two clocks (it is a one-clock pulse and
    // the cartridge is serviced on alternating phases), and latch the mapper
    // flags once the image is in.
    reg        loader_write_mem;
    reg  [7:0] loader_write_data_mem;
    reg [21:0] loader_addr_mem;
    reg        loader_write_r;

    always @(posedge clk_nes) begin
        loader_write_mem      <= 1'b0;
        loader_write_r        <= loader_write;
        loader_write_mem      <= loader_write || loader_write_r;
        if (loader_write) begin
            loader_addr_mem       <= loader_addr;
            loader_write_data_mem <= loader_write_data;
        end
        if (loader_done)
            mapper_flags <= loader_flags;
    end

    // =========================================================================
    // NES machine
    // =========================================================================
    reg         reset_nes = 1'b1;
    reg         clkref;

    wire [5:0]  color;
    wire [15:0] sample;
    wire [8:0]  scanline;
    wire [8:0]  cycle;
    wire [2:0]  joypad_out;
    wire [1:0]  joypad_clock;
    wire [4:0]  joypad1_data, joypad2_data;
    wire [2:0]  nes_div;

    wire [21:0] memory_addr_cpu, memory_addr_ppu;
    wire        memory_read_cpu, memory_read_ppu;
    wire        memory_write_cpu, memory_write_ppu;
    wire [7:0]  memory_din_cpu, memory_din_ppu;
    wire [7:0]  memory_dout_cpu, memory_dout_ppu;

    wire        int_audio = 1'b1;
    wire        ext_audio = (mapper_flags[7:0] == 8'd19) |
                            (mapper_flags[7:0] == 8'd24) |
                            (mapper_flags[7:0] == 8'd26);

    NES u_nes (
        .clk           (clk_nes),
        .reset_nes     (reset_nes),
        .cold_reset    (1'b0),
        .sys_type      (2'b00),          // NTSC
        .nes_div       (nes_div),
        .mapper_flags  (mapper_flags),
        .sample        (sample),
        .color         (color),
        .joypad_out    (joypad_out),
        .joypad_clock  (joypad_clock),
        .joypad1_data  (joypad1_data),
        .joypad2_data  (joypad2_data),

        .fds_busy      (1'b0),
        .fds_eject     (1'b0),
        .diskside_req  (),
        .diskside      (2'b00),
        .audio_channels(5'b11111),

        .cpumem_addr   (memory_addr_cpu),
        .cpumem_read   (memory_read_cpu),
        .cpumem_write  (memory_write_cpu),
        .cpumem_dout   (memory_dout_cpu),
        .cpumem_din    (memory_din_cpu),
        .ppumem_addr   (memory_addr_ppu),
        .ppumem_read   (memory_read_ppu),
        .ppumem_write  (memory_write_ppu),
        .ppumem_dout   (memory_dout_ppu),
        .ppumem_din    (memory_din_ppu),

        .bram_addr     (),
        .bram_din      (8'h00),
        .bram_dout     (),
        .bram_write    (),
        .bram_override (),

        .cycle         (cycle),
        .scanline      (scanline),
        .int_audio     (int_audio),
        .ext_audio     (ext_audio),
        .apu_ce        (),
        .gg            (1'b0),
        .gg_code       (129'b0),
        .gg_avail      (),
        .gg_reset      (1'b0),
        .emphasis      (),
        .save_written  ()
    );

    // =========================================================================
    // Cartridge / work RAM - the core board's SDRAM (u_cart = cart_sdram_wide)
    // =========================================================================
    // The M12L64322A is the cartridge now: 512 KB PRG + 480 KB CHR + 16 KB RAM
    // (8 KB save RAM + 8 KB CHR-RAM), one NES byte per 32-bit word because the
    // baseboard ties DQM to GND.  The map, the arithmetic and the aliasing bug it
    // fixes are documented in rtl/sdram/cart_sdram_wide.v; the controller is
    // rtl/sdram/sdram_ctrl.v.
    // The cartridge is sized by that fixed SDRAM map, NOT by the baked-in fallback
    // ROM's `ROM_PRG_AW/`ROM_CHR_AW: tying the size to the fallback image used to
    // silently truncate any real game loaded from SD, which then ran off the end of
    // the array and produced a black screen.
    // rtl/board/cart_mem.v (BRAM, ~192 KB limit) and rtl/board/cart_sdram.v (the
    // earlier SDRAM map, with a save-RAM/CHR-RAM alias) are no longer instantiated;
    // they are kept for reference only.
    wire sdram_init_busy;

    cart_sdram_wide u_cart (
        .clk    (clk_nes),
        .resetn (sys_resetn),
        .clkref (clkref),

        // PPU
        .addrA  (memory_addr_ppu),
        .weA    (memory_write_ppu),
        .dinA   (memory_dout_ppu),
        .oeA    (memory_read_ppu),
        .doutA  (memory_din_ppu),

        // CPU (and the ROM loader, which owns the bus while `loading`)
        .addrB  (loading ? loader_addr_mem : memory_addr_cpu),
        .weB    (loader_write_mem || memory_write_cpu),
        .dinB   (loading ? loader_write_data_mem : memory_dout_cpu),
        .oeB    (~loading & memory_read_cpu),
        .doutB  (memory_din_cpu),

        .init_busy (sdram_init_busy),

        .sdram_dq   (sdram_dq),
        .sdram_a    (sdram_a),
        .sdram_ba   (sdram_ba),
        .sdram_nwe  (sdram_nwe),
        .sdram_ncas (sdram_ncas),
        .sdram_nras (sdram_nras),
        .sdram_clk  (sdram_clk)
    );

    // clkref is a square wave at half the master clock; the cartridge uses its
    // rising edge to phase-align its service slots.
    always @(posedge clk_nes) begin
        clkref <= ~clkref;
        if (~loading & loading_r) begin
            reset_nes <= 1'b0;
            clkref    <= 1'b1;
        end else if (loading & ~loading_r) begin
            reset_nes <= 1'b1;
        end
        // The NES stays in reset while the menu owns the screen.
        if (~sys_resetn || osd_mode)
            reset_nes <= 1'b1;
    end

    // =========================================================================
    // Controller
    // =========================================================================
    wire [11:0] btns_pad;
    wire [11:0] btns_uart;
    wire        pad_ok;
    wire        btn_link_ok;

    // Both sources are active-high SNES-order vectors, so they OR together.  The
    // SNES pad side is additionally gated by `pad_ok`: with no pad attached (this
    // board is usually driven from the USB bridge instead) the floating data line
    // must never be able to inject button presses.
    wire [11:0] btns = (btns_pad & {12{pad_ok}}) | btns_uart;

    pad_input #(
        .CLK_HZ    (21_493_900),
        .LATCH_DIV (21_494)             // ~1 kHz refresh
    ) u_pad (
        .clk       (clk_nes),
        .resetn    (sys_resetn),
        .pad_latch (pad_latch),
        .pad_clk   (pad_clk),
        .pad_data  (pad_data),
        .key       (key),
        .btns      (btns_pad),
        .pad_ok    (pad_ok)
    );

    // Bridge MCU (USB/Bluetooth gamepad or keyboard -> UART -> here).
    // Its buttons are ORed with the SNES pad, so any combination works and an
    // idle/disconnected bridge is harmless.
    uart_btn #(
        .CLK_HZ (21_635_000),     // 720p build; 21_341_000 in the 480p build
        .BAUD   (115_200)
    ) u_uart_btn (
        .clk     (clk_nes),
        .resetn  (sys_resetn),
        .rx      (uart_btn_rx),
        .btns    (btns_uart),
        .link_ok (btn_link_ok)
    );

    // btns is {B, Y, SELECT, START, UP, DOWN, LEFT, RIGHT, A, X, L, R} (bit 0 = B).
    // The NES shifts A,B,Select,Start,Up,Down,Left,Right out of the controller port,
    // least significant bit first, so build that byte directly.
    wire [7:0] nes_btn = {
        btns[7],                 // Right
        btns[6],                 // Left
        btns[5],                 // Down
        btns[4],                 // Up
        btns[3],                 // Start
        btns[2],                 // Select
        btns[0] | btns[1],       // B (Y doubles as B, they sit side by side on a SNES pad)
        btns[8]                  // A
    };

    wire joypad_strobe = joypad_out[0];
    reg  [7:0] joypad_bits;
    reg  [7:0] joypad_bits2;
    reg  [1:0] last_joypad_clock;

    always @(posedge clk_nes) begin
        if (joypad_strobe) begin
            joypad_bits  <= nes_btn;
            // P2 has no pad wired: reload it on the same strobe like the hardware
            // does, instead of letting it shift in 1s forever.  With no pad the
            // vector is "all released", which in this path is 0 (nes_btn for P1 is
            // built from btns, active HIGH 1 = pressed) -- NOT 8'hFF.  Without
            // this reload, $4017 reads "every button pressed" from the second
            // frame on, which fools games that probe port 2 (4-player adapters,
            // 2P mode checks).
            joypad_bits2 <= 8'h00;
        end
        if (!joypad_clock[0] && last_joypad_clock[0])
            joypad_bits <= {1'b1, joypad_bits[7:1]};
        if (!joypad_clock[1] && last_joypad_clock[1])
            joypad_bits2 <= {1'b1, joypad_bits2[7:1]};
        last_joypad_clock <= joypad_clock;
    end

    assign joypad1_data = {4'b0, joypad_bits[0]};
    assign joypad2_data = {4'b0, joypad_bits2[0]};

    // =========================================================================
    // Video + audio out
    // =========================================================================
    nes2hdmi_out u_video (
        .clk_nes    (clk_nes),
        .resetn     (sys_resetn),
        .color      (color),
        .cycle      (cycle),
        .scanline   (scanline),
        .sample     (sample),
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
`ifdef SIMULATION
        ,
        .dbg_rgb    (dbg_rgb),
        .dbg_active (dbg_active),
        .dbg_cx     (dbg_cx),
        .dbg_cy     (dbg_cy)
`endif
    );

`ifdef SIMULATION
    assign dbg_pix_clk = clk_pixel;
    assign dbg_status  = {loading, pad_ok, loader_fail, sys_resetn};
`endif

    // =========================================================================
    // Status LEDs (active low - output 0 lights the LED)
    //
    //   led[0]  ~1 Hz heartbeat          design is configured and running
    //   led[1]  PLL LOCKED               every NES/video clock derives from it,
    //                                    so this is the first thing to check
    //   led[2]  cartridge image loaded   ROM streamed in and iNES header valid
    //   led[3]  loader error             bad iNES header / truncated image
    //
    // `make DEFS="-DCLK_SELFTEST"` replaces led[0]/led[1] with a clock self-test:
    // two 1 Hz blinkers, one from the raw 25 MHz reference and one from clk_nes.
    // They should blink together; if clk_nes is wrong (PLL not locked) the second
    // one visibly lags, which is how the missing-CLKFBIN bug was originally
    // tracked down.
    // =========================================================================
    reg [23:0] hb_cnt;
    always @(posedge clk_nes)
        hb_cnt <= hb_cnt + 24'd1;

`ifdef CLK_SELFTEST
    wire clk25_g = clk25_bufg;

    localparam integer HALF_25M  = 12_500_000;   // 0.5 s at 25 MHz
    localparam integer HALF_NESM = 10_745_000;   // 0.5 s at ~21.5 MHz

    reg [23:0] cnt_25  = 24'd0;
    reg [23:0] cnt_nes = 24'd0;
    reg        bl_25   = 1'b0;
    reg        bl_nes  = 1'b0;

    always @(posedge clk25_g) begin
        if (cnt_25 == HALF_25M - 1) begin
            cnt_25 <= 24'd0;
            bl_25  <= ~bl_25;
        end else begin
            cnt_25 <= cnt_25 + 24'd1;
        end
    end

    always @(posedge clk_nes) begin
        if (cnt_nes == HALF_NESM - 1) begin
            cnt_nes <= 24'd0;
            bl_nes  <= ~bl_nes;
        end else begin
            cnt_nes <= cnt_nes + 24'd1;
        end
    end

    assign led[0] = ~bl_25;
    assign led[1] = ~bl_nes;
`else
    assign led[0] = ~hb_cnt[22];
    assign led[1] = ~pll_locked;
`endif
    assign led[2] = ~(~loading & ~loader_fail);
    assign led[3] = ~loader_fail;

    // eth_led[1] lit  => SNES pad answering, eth_led[0] lit => UART bridge linked
    assign eth_led = {~hb_cnt[20], ~hb_cnt[21], ~pad_ok, ~btn_link_ok};

endmodule
