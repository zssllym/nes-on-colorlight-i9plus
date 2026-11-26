// -----------------------------------------------------------------------------
// nes2hdmi_480p - NES 256x240 raster -> 640x480p60 HDMI (TMDS).
//
// Port of upstream `src/nes2hdmi.sv`, which targets 1280x720p60 on Gowin boards
// at a 74.25 MHz pixel clock (742.5 Mbit/s TMDS). Two things change here:
//
//  1. 640x480p60 instead of 720p. On this board the pixel clock has to be an
//     exact divide of the same MMCM VCO as the 5x serialiser clock, so only
//     pixel clocks of the form 5*25MHz*M/N are reachable from the 25 MHz
//     reference; 25.1786 MHz is the closest to 25.175 MHz (see clk_gen.v for the
//     arithmetic). That is 251.8 Mbit/s TMDS - three times slower than the
//     upstream design runs on iCE40/ECP5, so the open-source flow has plenty of
//     margin, and the TMDS serialiser is a hardware OSERDESE2 rather than a
//     soft shift register.
//
//  2. `ELVDS_OBUF` (Gowin) becomes `OBUFDS` (Xilinx). Pins, from the vendor's
//     own top.xdc: HDMI clk W1/Y1, D0 AA1/AB1, D1 W2/Y2, D2 AB3/AB2 - all in
//     bank 34, all real differential pairs (verified against
//     prjxray-db/artix7/xc7a50tfgg484-1/package_pins.csv).
//
// Structure kept from upstream: the NES raster is captured into a 256x240
// 6-bit-per-pixel framebuffer (dual-clock BRAM: written at the NES clock, read at
// the pixel clock) and read back with fractional scaling, so the video output is
// completely decoupled from NES timing. 256x224 of the raster (skipping 8 lines
// of top overscan) is scaled to 640x480 = integer-ish 2.5x/2.14x.
//
// Audio: the APU 16-bit sample is forwarded as HDMI L-PCM at 48 kHz.
// -----------------------------------------------------------------------------
`timescale 1ns / 1ps

module nes2hdmi_out (
    // ---- NES video domain ----
    input  logic        clk_nes,
    input  logic        resetn,
    input  logic [5:0]  color,       // NES palette index of the current pixel
    input  logic [8:0]  cycle,       // PPU dot counter 0..340
    input  logic [8:0]  scanline,    // PPU scanline 0..261
    input  logic [15:0] sample,      // APU output

    // ---- pixel domain ----
    input  logic        clk_pixel,   // pixel clock
    input  logic        clk5x,       // 5 x pixel

    // ---- on-screen-menu write port -------------------------------------
    // While the menu is displayed the NES core is held in reset, so its
    // framebuffer write port is idle and the OSD drives the same BRAM instead.
    input  logic        osd_mode,    // 1 = framebuffer is written by the OSD
    input  logic [15:0] osd_addr,    // y*256 + x
    input  logic [5:0]  osd_pixel,   // NES palette index
    input  logic        osd_we,

    // ---- HDMI (differential, driven with OBUFDS) ----
    output logic        tmds_clk_p,
    output logic        tmds_clk_n,
    output logic [2:0]  tmds_d_p,
    output logic [2:0]  tmds_d_n

`ifdef SIMULATION
    ,
    // Observation ports for the Verilator test bench: the pixel stream as the
    // HDMI encoder sees it, plus the encoder's own raster counters, so the bench
    // can rebuild the 640x480 frame and check the CEA-861 timing.
    output logic [23:0] dbg_rgb,
    output logic        dbg_active,
    output logic [10:0] dbg_cx,
    output logic [9:0]  dbg_cy
`endif
);

    // ---- output raster ------------------------------------------------------
    // Two CEA-861 modes are built from the same code:
    //
    //   default      640x480p60   video id code 1, pixel clock 25.1786 MHz
    //   -DRES_720P  1280x720p60   video id code 4, pixel clock 74.375 MHz
    //
    // 480p is 3x cheaper on the TMDS bit rate but a fair number of PC monitors
    // will not lock to it over HDMI, so 720p is the compatibility fallback (and
    // the mode upstream NESTang itself runs).  See rtl/board/clk_gen.v for how
    // each pixel clock is produced from the 25 MHz reference.
    localparam int SRC_W       = 256;   // NES visible width
    localparam int SRC_H       = 224;   // NES visible height
    localparam int Y_OFFSET    = 8;     // skip 8 lines of top overscan
    localparam int AUDIO_RATE  = 48000;
    localparam int AUDIO_BIT_WIDTH = 16;

`ifdef RES_720P
    localparam int FRAMEWIDTH  = 1280;
    localparam int FRAMEHEIGHT = 720;
    localparam int XSTART      = 160;    // 960 of 1280 used, 4:3 pillarboxed
    localparam int XSTOP       = 1120;
    localparam int XWIN        = XSTOP - XSTART;   // 960 target columns
    localparam int VIDEOID     = 4;
    localparam int CLKFRQ_KHZ  = 74375;
`else
    localparam int FRAMEWIDTH  = 640;
    localparam int FRAMEHEIGHT = 480;
    localparam int XSTART      = 0;
    localparam int XSTOP       = FRAMEWIDTH;
    localparam int XWIN        = XSTOP - XSTART;   // 640 target columns
    localparam int VIDEOID     = 1;
    localparam int CLKFRQ_KHZ  = 25178;
`endif
    localparam int VIDEO_REFRESH = 60;   // hdmi.sv takes an int (see its PORT PATCH)

    // HDMI mode sends infoframes (AVI + audio) around the video; DVI mode sends
    // only video with the bare control periods.  DVI is a strict subset that every
    // HDMI sink accepts, so it is the bring-up fallback if a display refuses the
    // HDMI signalling:  make DEFS=-DHDMI_DVI_ONLY
    `ifdef HDMI_DVI_ONLY
    localparam bit DVI_OUT = 1'b1;
    `else
    localparam bit DVI_OUT = 1'b0;
    `endif

    // Upstream triggers the active window one pixel *before* XSTART so that the
    // registered `active` is already high on the first visible pixel.  That
    // expression underflows to 11'h7FF when the video starts at x = 0 (640x480
    // fills the width), so pin the pre-start to 0 in that case, and compensate
    // the two-cycle rgb pipeline (BRAM read + palette lookup) by gating rgb on a
    // delayed active instead.  The extra pixels at the right edge land in the
    // horizontal blanking interval, where rgb is not sampled.
    localparam int XSTART_PRE = (XSTART == 0) ? 0 : XSTART - 1;

    // =========================================================================
    // Framebuffer: 256x240 x 6 bits, written on clk_nes, read on clk_pixel
    // =========================================================================
    localparam int MEM_DEPTH = 256 * 240;
    localparam int MEM_ABITS = 16;      // log2(61440) rounded up

    logic [5:0]  mem [0:MEM_DEPTH-1];
    logic [15:0] waddr;
    logic [5:0]  wdata;
    logic        we;
    logic [15:0] raddr;
    logic [5:0]  rdata;

    // port A: capture the PPU raster
    logic [8:0] r_scanline, r_cycle;
    always_ff @(posedge clk_nes) begin
        r_scanline <= scanline;
        r_cycle    <= cycle;
        we         <= 1'b0;
        if ((r_scanline != scanline || r_cycle != cycle) &&
            scanline < 9'd240 && ~cycle[8]) begin
            waddr <= {scanline[7:0], cycle[7:0]};
            wdata <= color;
            we    <= 1'b1;
        end
    end

    // Write-port mux.  In OSD mode the NES write side is idle (core held in
    // reset), so the menu renderer takes the port over; otherwise the PPU raster
    // capture writes as before.  Never both, so the BRAM stays a simple dual port.
    logic [15:0] fb_waddr = osd_mode ? osd_addr  : waddr;
    logic [5:0]  fb_wdata = osd_mode ? osd_pixel : wdata;
    logic        fb_we    = osd_mode ? osd_we    : we;

    always_ff @(posedge clk_nes)
        if (fb_we) mem[fb_waddr] <= fb_wdata;

    // port B: scan out at the pixel clock
    always_ff @(posedge clk_pixel)
        rdata <= mem[raddr];

    // =========================================================================
    // Fractional upscaler: 256x224 -> 640x480
    // =========================================================================
    logic [9:0]  cy;
    logic [10:0] cx;
    logic [10:0] frame_width;
    logic [9:0]  frame_height;
    logic [10:0] screen_width_;
    logic [9:0]  screen_height_;

    logic [7:0]  xx;    // source pixel column
    logic [7:0]  yy;    // source pixel row
    logic [10:0] xcnt;  // fractional x accumulator
    logic [10:0] ycnt;  // fractional y accumulator
    logic [9:0]  cy_r;
    logic        active;

    // A 6-bit framebuffer index is enough for the 64-entry NES palette; the
    // read address includes the 8-line top-overscan skip.
    assign raddr = {1'b0, yy} * SRC_W + {4'b0, xx} + Y_OFFSET * SRC_W;

    always_ff @(posedge clk_pixel) begin
        logic        active_t;
        logic [10:0] xcnt_next, ycnt_next;

        xcnt_next = xcnt + SRC_W[10:0];
        ycnt_next = ycnt + SRC_H[10:0];

        active_t = 1'b0;
        if (cx == XSTART_PRE) begin
            active_t = 1'b1;
            active  <= 1'b1;
        end else if (cx == XSTOP - 1) begin
            active_t = 1'b0;
            active  <= 1'b0;
        end

        if (active_t | active) begin
            xcnt <= xcnt_next;
            if (xcnt_next >= XWIN[10:0]) begin
                xcnt <= xcnt_next - XWIN[10:0];
                xx   <= xx + 8'd1;
            end
        end

        cy_r <= cy;
        if (cy[0] != cy_r[0]) begin
            ycnt <= ycnt_next;
            if (ycnt_next >= FRAMEHEIGHT[10:0]) begin
                ycnt <= ycnt_next - FRAMEHEIGHT[10:0];
                yy   <= yy + 8'd1;
            end
        end

        if (cx == 11'd0) begin
            xx   <= 8'd0;
            xcnt <= 11'd0;
        end
        if (cy == 10'd0) begin
            yy   <= 8'd0;
            ycnt <= 11'd0;
        end
    end

    // =========================================================================
    // NES 2C02 palette (https://www.nesdev.org/wiki/PPU_palettes)
    // =========================================================================
    logic [23:0] NES_PALETTE [0:63];
    always_comb begin
        NES_PALETTE[ 0] = 24'h545454; NES_PALETTE[ 1] = 24'h001e74;
        NES_PALETTE[ 2] = 24'h081090; NES_PALETTE[ 3] = 24'h300088;
        NES_PALETTE[ 4] = 24'h440064; NES_PALETTE[ 5] = 24'h5c0030;
        NES_PALETTE[ 6] = 24'h540400; NES_PALETTE[ 7] = 24'h3c1800;
        NES_PALETTE[ 8] = 24'h202a00; NES_PALETTE[ 9] = 24'h083a00;
        NES_PALETTE[10] = 24'h004000; NES_PALETTE[11] = 24'h003c00;
        NES_PALETTE[12] = 24'h00323c; NES_PALETTE[13] = 24'h000000;
        NES_PALETTE[14] = 24'h000000; NES_PALETTE[15] = 24'h000000;
        NES_PALETTE[16] = 24'h989698; NES_PALETTE[17] = 24'h084cc4;
        NES_PALETTE[18] = 24'h3032ec; NES_PALETTE[19] = 24'h5c1ee4;
        NES_PALETTE[20] = 24'h8814b0; NES_PALETTE[21] = 24'ha01464;
        NES_PALETTE[22] = 24'h982220; NES_PALETTE[23] = 24'h783c00;
        NES_PALETTE[24] = 24'h545a00; NES_PALETTE[25] = 24'h287200;
        NES_PALETTE[26] = 24'h087c00; NES_PALETTE[27] = 24'h007628;
        NES_PALETTE[28] = 24'h006678; NES_PALETTE[29] = 24'h000000;
        NES_PALETTE[30] = 24'h000000; NES_PALETTE[31] = 24'h000000;
        NES_PALETTE[32] = 24'heceeec; NES_PALETTE[33] = 24'h4c9aec;
        NES_PALETTE[34] = 24'h787cec; NES_PALETTE[35] = 24'hb062ec;
        NES_PALETTE[36] = 24'he454ec; NES_PALETTE[37] = 24'hec58b4;
        NES_PALETTE[38] = 24'hec6a64; NES_PALETTE[39] = 24'hd48820;
        NES_PALETTE[40] = 24'ha0aa00; NES_PALETTE[41] = 24'h74c400;
        NES_PALETTE[42] = 24'h4cd020; NES_PALETTE[43] = 24'h38cc6c;
        NES_PALETTE[44] = 24'h38b4cc; NES_PALETTE[45] = 24'h3c3c3c;
        NES_PALETTE[46] = 24'h000000; NES_PALETTE[47] = 24'h000000;
        NES_PALETTE[48] = 24'heceeec; NES_PALETTE[49] = 24'ha8ccec;
        NES_PALETTE[50] = 24'hbcbcec; NES_PALETTE[51] = 24'hd4b2ec;
        NES_PALETTE[52] = 24'hecaeec; NES_PALETTE[53] = 24'hecaed4;
        NES_PALETTE[54] = 24'hecb4b0; NES_PALETTE[55] = 24'he4c490;
        NES_PALETTE[56] = 24'hccd278; NES_PALETTE[57] = 24'hb4de78;
        NES_PALETTE[58] = 24'ha8e290; NES_PALETTE[59] = 24'h98e2b4;
        NES_PALETTE[60] = 24'ha0d6e4; NES_PALETTE[61] = 24'ha0a2a0;
        NES_PALETTE[62] = 24'h000000; NES_PALETTE[63] = 24'h000000;
    end

    // `rdata` is one BRAM clock behind the address and the palette lookup adds
    // another, so rgb must be gated by the active flag from two clocks earlier to
    // line the picture up with the raster instead of smearing the first pixels.
    logic [1:0] active_d;
    always_ff @(posedge clk_pixel)
        active_d <= {active_d[0], active};

    logic [23:0] rgb;
    always_ff @(posedge clk_pixel) begin
        if (active_d[1]) rgb <= NES_PALETTE[rdata];
        else             rgb <= 24'h303030; // borders: dark grey, like upstream
    end

`ifdef SIMULATION
    assign dbg_rgb    = rgb;
    assign dbg_active = active_d[1];
    assign dbg_cx     = cx;
    assign dbg_cy     = cy;
`endif

    // =========================================================================
    // Audio: 48 kHz L-PCM, both channels carry the same 16-bit APU sample
    // =========================================================================
    localparam int AUDIO_CLK_DELAY = CLKFRQ_KHZ * 1000 / AUDIO_RATE / 2;
    logic [$clog2(AUDIO_CLK_DELAY)-1:0] audio_divider;
    logic clk_audio;

    always_ff @(posedge clk_pixel) begin
        if (audio_divider != AUDIO_CLK_DELAY - 1) begin
            audio_divider <= audio_divider + 1'b1;
        end else begin
            clk_audio     <= ~clk_audio;
            audio_divider <= '0;
        end
    end

    logic [15:0] audio_sample_word [1:0];
    logic [15:0] audio_sample_word0 [1:0];
    always_ff @(posedge clk_pixel) begin       // clock-domain crossing
        audio_sample_word0[0] <= sample;
        audio_sample_word [0] <= audio_sample_word0[0];
        audio_sample_word0[1] <= sample;
        audio_sample_word [1] <= audio_sample_word0[1];
    end

    // =========================================================================
    // HDMI encoder + TMDS serialiser
    // =========================================================================
    logic [2:0] tmds;
    logic       tmds_clock;

    hdmi #(
        .VIDEO_ID_CODE      (VIDEOID),
        .DVI_OUTPUT         (DVI_OUT),
        .VIDEO_REFRESH_RATE (VIDEO_REFRESH),
        .IT_CONTENT         (1'b1),
        .AUDIO_RATE         (AUDIO_RATE),
        .AUDIO_BIT_WIDTH    (AUDIO_BIT_WIDTH),
        .START_X            (0),
        .START_Y            (0)
    ) u_hdmi (
        .clk_pixel_x5      (clk5x),
        .clk_pixel         (clk_pixel),
        .clk_audio         (clk_audio),
        .rgb               (rgb),
        .reset             (1'b0),
        .audio_sample_word (audio_sample_word),
        .tmds              (tmds),
        .tmds_clock        (tmds_clock),
        .cx                (cx),
        .cy                (cy),
        .frame_width       (frame_width),
        .frame_height      (frame_height),
        .screen_width      (screen_width_),
        .screen_height     (screen_height_)
    );

    // The serialised bits come back from the OLOGIC and just need the
    // differential output buffers.
    OBUFDS #(.IOSTANDARD("TMDS_33"), .SLEW("FAST")) obuf_clk (
        .I (tmds_clock),
        .O (tmds_clk_p),
        .OB(tmds_clk_n)
    );

    genvar ch;
    generate
        for (ch = 0; ch < 3; ch++) begin : obuf_data
            OBUFDS #(.IOSTANDARD("TMDS_33"), .SLEW("FAST")) obuf (
                .I (tmds[ch]),
                .O (tmds_d_p[ch]),
                .OB(tmds_d_n[ch])
            );
        end
    endgenerate

endmodule
