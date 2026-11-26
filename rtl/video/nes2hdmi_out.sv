// -----------------------------------------------------------------------------
// nes2hdmi_480p - NES 256x240 raster -> 640x480p60 HDMI (TMDS).
//
// Port of upstream `src/nes2hdmi.sv`, which targets 1280x720p60 on Gowin boards
// at a 74.25 MHz pixel clock (742.5 Mbit/s TMDS). Two things change here:
//
//  1. 640x480p60 instead of 720p.  On this board the pixel clock is an integer
//     divide of the same PLL VCO as the 5x serialiser clock, so only pixel
//     clocks of the form 25 MHz * M/(N*2) are reachable from the 25 MHz
//     reference: the 480p build runs the pixel clock at exactly 25.000 MHz
//     (59.524 Hz vertical) and the 720p build at 75.000 MHz (60.606 Hz), see
//     clk_gen.v.  250 Mbit/s TMDS is three times slower than the upstream
//     design runs on iCE40/ECP5, so the open-source flow has plenty of margin,
//     and the TMDS serialiser is a hardware OSERDESE2, not a soft shift
//     register.
//
//  2. `ELVDS_OBUF` (Gowin) becomes `OBUFDS` (Xilinx). Pins, from the vendor's
//     own top.xdc: HDMI clk W1/Y1, D0 AA1/AB1, D1 W2/Y2, D2 AB3/AB2 - all in
//     bank 34, all real differential pairs (verified against
//     prjxray-db/artix7/xc7a50tfgg484-1/package_pins.csv).
//
// Structure kept from upstream: the NES raster is captured into a 256x240
// 6-bit-per-pixel framebuffer (dual-clock BRAM: written at the NES clock, read at
// the pixel clock) and read back by an integer accumulator, so the video output
// is completely decoupled from NES timing.
//
// Geometry of the 720p default build (this was reworked in 2026-11; see
// docs/scaling-survey.md and the SRC_H / XSTART definitions below):
//
//     256 source columns -> 768 output pixels   (exactly 3.000x)
//     240 source rows    -> 720 output lines    (exactly 3.000x), of which the
//                           8+8 overscan rows are blanked, leaving 224 rows
//                           x3 = 672 picture lines
//
// i.e. a 768x672 picture centred in the 1280x720 raster with black borders:
// (1280-768)/2 = 256 px left/right, (720-672)/2 = 24 lines top/bottom.  Square
// pixels (PAR 1:1), NES display aspect 768/672 = 8:7.  Both axes are integer, so
// no interpolation is used anywhere (at exactly 3x it would only blur the
// 3-pixel blocks).  Two way-back compile switches: -DFILL960 (the previous
// 960-wide, horizontally non-integer 3.75x window) and -DFULL224 (the previous
// 224-row, vertically non-integer 3.214x mapping with its crawling stripes).
//
// PORT PATCH (not upstream): the framebuffer is *multi-buffered* and published
// once per frame, because a single buffer tears (see the long comment at the
// framebuffer further down). Upstream NESTang has the identical single-buffer
// architecture, so there is no upstream fix to import for this.
//
// Audio: the APU 16-bit sample is forwarded as HDMI L-PCM at 48 kHz.
// -----------------------------------------------------------------------------
`timescale 1ns / 1ps

module nes2hdmi_out #(
    // Number of 256x240 framebuffer banks. 3 is the minimum that lets the PPU
    // keep writing at full speed while the reader scans a complete frame out;
    // 2 is only used by the test bench to demonstrate the tear it causes.
    parameter integer NBANKS = 3
) (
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
    input  logic        osd_done,    // 1-clock pulse: whole OSD frame written
    input  logic        osd_busy,    // 1 while the OSD is drawing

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
    //   default      640x480p60   video id code 1, pixel clock 25.000 MHz
    //   -DRES_720P  1280x720p60   video id code 4, pixel clock 74.375 MHz
    //
    // 480p is 3x cheaper on the TMDS bit rate but a fair number of PC monitors
    // will not lock to it over HDMI, so 720p is the compatibility fallback (and
    // the mode upstream NESTang itself runs).  See rtl/board/clk_gen.v for how
    // each pixel clock is produced from the 25 MHz reference.
    localparam int SRC_W       = 256;   // NES visible width
    // ---- vertical mapping ---------------------------------------------------
    // Default: scan out all 240 NES scanlines, so 720 / 240 = exactly 3.0 and the
    // vertical repeat pattern is period-3 and uniform (this is the prototype that
    // used to live behind -DFULL240; it fixed the crawling fine horizontal
    // stripes the 224-row 3.214x mapping showed on vertical scroll, so it is now
    // the default).  NES games do not maintain the 8 overscan rows at the top and
    // bottom of the raster (rows 0..7 and 232..239 hold stale/glitched content
    // during vertical scrolling), so those rows are blanked at scanout: 224 real
    // rows x3 = 672 picture lines + 24 border lines top and bottom = 720.  The
    // blanking is in the pixel data path only (see `rgb` below); addresses, the
    // bank protocol and the OSD are untouched.
    //
    // -DFULL224 is the way back to the previous mapping: 224 rows after skipping
    // 8 lines of top overscan, 720 / 224 = 3.214x, i.e. line heights alternating
    // 3/4 and the crawling stripes back.  -DFULL240 is still accepted (it is now
    // the default) so old command lines keep working.
    `ifdef FULL224
    localparam int SRC_H       = 224;   // NES visible height, 3.214x
    localparam int Y_OFFSET    = 8;     // skip 8 lines of top overscan
    `else
    localparam int SRC_H       = 240;   // all NES scanlines: exact 3x to 720
    localparam int Y_OFFSET    = 0;     // no top-overscan crop
    localparam [7:0] BLANK_LO  = 8'd8;  // source rows 0..7   = top overscan
    localparam [7:0] BLANK_HI  = 8'd232;// source rows 232..239 = bottom overscan
    `endif
    // Byte offset of the first visible source row inside a 256x240 bank (one
    // bank row = 256 entries): 0 in the default 240-row mapping, 8 rows = 16'd2048
    // with -DFULL224.
    localparam [15:0] YOFF_BYTES = Y_OFFSET * 256;
    localparam int AUDIO_RATE  = 48000;
    localparam int AUDIO_BIT_WIDTH = 16;

`ifdef RES_720P
    localparam int FRAMEWIDTH  = 1280;
    localparam int FRAMEHEIGHT = 720;
    // Horizontal window.  Default: 768 px wide = 256 * 3, exactly 3.000x, so
    // there is no fractional horizontal phase to interpolate.  Centred, so
    // (1280-768)/2 = 256 px of border on each side.  Combined with 224 rows x3 =
    // 672 picture lines this gives square pixels (PAR 1:1) and the NES's real
    // display aspect 768/672 = 8:7 (nesdev: 256 visible columns of the 280-dot
    // line drawn at 4:3 => 240/280 * 4/3 = 8/7).  Both axes are integer, so no
    // interpolation is added on either axis.
    //
    // -DFILL960 is the way back to the previous geometry: 960 px wide =
    // 256 * 3.75, 4:3 pillarboxed but horizontally NON-integer (column width
    // cycles 4,4,4,3 - a known horizontal shimmer source).
    `ifdef FILL960
    localparam int XSTART      = 160;    // 960 of 1280 used, 4:3 pillarboxed
    localparam int XSTOP       = 1120;
    `else
    localparam int XSTART      = 256;    // 768 of 1280 used, 8:7, exact 3x
    localparam int XSTOP       = 1024;
    `endif
    localparam int XWIN        = XSTOP - XSTART;   // 768 columns (960 with -DFILL960)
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
    // Framebuffer: NBANKS x 256x240 x 6 bits, written on clk_nes, read on
    // clk_pixel
    //
    // Why more than one bank
    // ----------------------
    // The NES core renders at ~60.54 Hz (clk_nes/4 = 5.409 MHz dot clock, 89342
    // dots per frame) while the HDMI raster runs at 75.000 MHz / (1650 * 750) =
    // 60.606 Hz.  With a single bank the PPU write pointer drifts through the
    // output frame, so nearly every displayed frame holds the top of one source
    // frame and the bottom of the next: the horizontal tear line that is obvious
    // on a monitor as soon as something moves.  Publishing whole frames fixes it:
    // the writer fills one bank, publishes it at the NES frame boundary, and the
    // reader latches the published bank once per output frame, so every frame it
    // scans out is one complete source frame.  The only artefact left is that one
    // source frame is repeated every drift cycle (~0.1 % of frames), which is
    // what emulators do and is invisible as a seam.
    //
    // Why not ping-pong (2 banks)
    // ---------------------------
    // The PPU cannot pause, so the instant it finishes a frame it must start
    // writing the next one somewhere.  With 2 banks the only other bank is the
    // one the reader may still be scanning out, and the reader only switches at
    // its own frame start (cy == 0), which is not phase-locked to the NES frame.
    // The writer starts at source row 0 while the reader is somewhere in rows
    // 8..231 and is faster in rows/ms, so it catches up and overtakes the reader
    // around source row 136 for a large part of the drift cycle: the tear
    // returns as a fixed row that blinks on and off.  With 3 banks one bank is
    // always free, so the writer never has to touch the displayed bank.  Both
    // cases are checked by sim/tearfix/tb_nes2hdmi_fb.v (-DTB_NBANKS=2 fails,
    // default 3 passes).
    //
    // Bank protocol
    // -------------
    //   writer (clk_nes)    fills wr_bank.  At a NES frame boundary it publishes
    //                       wr_bank (one-hot pub_oh) and rotates wr_bank to the
    //                       next bank.  If the reader has not taken the previous
    //                       publication yet (taken == 0) the rotation is skipped
    //                       and the source frame is dropped instead.
    //   reader (clk_pixel)  latches pub_oh at cy == 0 and reads only that bank
    //                       for the whole output frame, so it can never see a
    //                       bank that is being overwritten.
    //   handshake           the reader toggles rd_tgl at each cy == 0.  The writer
    //                       synchronises it into clk_nes; taken == 1 means "the
    //                       reader latched something published after my last
    //                       frame".  That is exactly the condition under which
    //                       the bank we rotate into is guaranteed free: if no
    //                       latch happened since the last publication, the reader
    //                       is still on the bank before it, i.e. the one we would
    //                       rotate into.
    //
    // pub_oh is a one-hot value that changes at most once per frame (~16.6 ms),
    // so a 2-FF synchroniser is (more than) enough.  The only illegal thing a
    // metastable sample can produce is a non-one-hot value; the reader treats
    // anything that is not exactly one-hot as "no new publication" and keeps its
    // current bank (see pub_oh_ok below).  Holding one publication back is
    // always safe: the writer is then at bank (newest+1) while the reader is on
    // (newest-1), and with three banks those differ.
    //
    // NES frame boundary
    // ------------------
    // ppu.v's ClockGen counts scanline 0..260, then loads 9'h1FF (= -1) for the
    // pre-render line and wraps to 0:
    //
    //     ... 259, 260, 511, 0, 1, ...
    //
    // so "r_scanline == 511 && scanline == 0" is true for exactly one clk_nes
    // cycle per frame, on the first cycle of scanline 0.  scanline and
    // r_scanline are both registers in this clock domain (the PPU is clocked by
    // clk_nes), so the comparison cannot glitch; and since scanline sits at 511
    // for a whole line and then at 0 for a whole line this edge cannot be hit
    // twice.  The first pixel of the new frame is already stored into the new
    // bank (wr_bank_now below), so not a single pixel of the old frame leaks
    // into the freshly published one.
    // =========================================================================
    localparam int MEM_DEPTH = 256 * 240;   // 61440 entries per bank
    localparam int ADDR_W    = 18;          // NBANKS * 61440 <= 184320
    // 61440 = 0xF000 = 15 << 12, so a bank base is {bank*15, 12'b0} and no real
    // multiplier is needed anywhere in the address path.
    localparam [1:0] BANK_LAST = NBANKS - 1;   // index of the last bank

    logic [5:0]  mem [0:NBANKS*MEM_DEPTH-1];
    logic [ADDR_W-1:0] waddr;
    logic [5:0]  wdata;
    logic        we;
    logic [ADDR_W-1:0] raddr;
    logic [5:0]  rdata;

    // bank index -> base address of that bank in `mem`
    function automatic logic [ADDR_W-1:0] bank_base(input logic [1:0] b);
        logic [4:0] hi;
        begin
            case (b)
                2'd0:    hi = 5'd0;
                2'd1:    hi = 5'd15;
                default: hi = 5'd30;            // 2 * 15
            endcase
            bank_base = {{(ADDR_W-17){1'b0}}, hi, 12'b0};
        end
    endfunction

    function automatic logic [1:0] bank_next(input logic [1:0] b);
        bank_next = (b == BANK_LAST) ? 2'd0 : b + 2'd1;
    endfunction

    function automatic logic [2:0] bank_onehot(input logic [1:0] b);
        bank_onehot = 3'b001 << b;
    endfunction

    // ---- writer / publisher state (clk_nes) --------------------------------
    // All state below uses power-up initial values, not `resetn`: `resetn` is
    // asynchronous to the pixel domain (it is generated in clk_nes) and the BRAM
    // itself is not reset either, so a synchronous reset here would only add a
    // CDC problem.  The FPGA honours FF initialisation (yosys turns these into
    // INIT attributes), and the values are chosen so that the writer (bank 1)
    // and the reader (bank 0) start on different banks.
    logic [1:0] wr_bank    = 2'd1;      // bank being filled
    logic [2:0] pub_oh     = 3'b001;    // one-hot bank presented to the reader
    // Starts at 1: at power-up nothing has been published yet, the reader shows
    // pub_oh (bank 0) and the writer fills bank 1, so the first rotation (to
    // bank 2) is already safe.  Without this the very first NES frame would be
    // dropped, because the first frame boundary can arrive before the reader's
    // first cy == 0.
    logic       taken      = 1'b1;      // reader latched since the last publish
    logic       flip_pend  = 1'b0;      // OSD frame done, publish when safe
    logic [7:0] flip_skips = 8'd0;      // dropped source frames (see guard below)
    // 0 until the first frame has been published.  At power-up the reader would
    // otherwise latch pub_oh (bank 0), which has never been written, and scan
    // out undefined BRAM.  The flag is held low long enough (2 FF) that the
    // first visible pixel of the very first output frame is already gated: the
    // output shows the dark grey border instead of a partly-written picture.
    logic       published_once = 1'b0;

    // ---- reader-latch handshake (clk_pixel -> clk_nes) ---------------------
    logic       rd_tgl  = 1'b0;         // toggles once per output frame
    logic [2:0] rd_sync = 3'b000;       // 3 FF: metastability + edge detect
    wire  take_evt = rd_sync[2] ^ rd_sync[1];

    // ---- published bank, synchronised into the pixel domain ----------------
    logic [2:0] pub_s0 = 3'b001, pub_s1 = 3'b001;
    logic       pubv_s0 = 1'b0, pubv_s1 = 1'b0;   // published_once, synchronised

    // A one-hot value is the only legal encoding of pub_oh; anything else can
    // only be a metastable mixture sampled during a publication.  Holding the
    // current bank on such a sample is always safe (see the CDC note above).
    wire pub_oh_ok = (pub_s1 == 3'b001) || (pub_s1 == 3'b010) ||
                     (pub_s1 == 3'b100);

    // ---- reader state (clk_pixel) -----------------------------------------
    logic [1:0] disp_bank = 2'd0;       // bank being scanned out
    logic [ADDR_W-1:0] disp_base = '0;  // its base address, latched with it

    // PPU raster, one cycle delayed (also used to detect the frame boundary)
    logic [8:0] r_scanline, r_cycle;

    wire ppu_frame_start = (r_scanline == 9'd511) && (scanline == 9'd0);
    wire osd_flip        = osd_mode && osd_done;
    wire flip_req        = ppu_frame_start | osd_flip;
    // Bank the pixels captured on *this* cycle belong to: at the boundary the
    // first pixel of the new frame already goes to the new bank.
    wire [1:0] wr_bank_now = (ppu_frame_start && taken) ? bank_next(wr_bank)
                                                       : wr_bank;

    // port A: capture the PPU raster and advance the publication
    always_ff @(posedge clk_nes) begin
        r_scanline <= scanline;
        r_cycle    <= cycle;

        // reader-latch handshake
        rd_sync <= {rd_sync[1:0], rd_tgl};
        if (take_evt) taken <= 1'b1;

        if (flip_req) begin
            if (taken) begin
                pub_oh    <= bank_onehot(wr_bank);
                wr_bank   <= bank_next(wr_bank);
                taken     <= 1'b0;
                flip_pend <= 1'b0;
                published_once <= 1'b1;
            end else if (osd_flip) begin
                // The OSD has finished a frame, so wr_bank holds a complete
                // picture and nothing else will write it (the NES core is held
                // in reset in OSD mode).  Publish it as soon as the reader has
                // taken the previous one - flip_pend is served below.
                flip_pend <= 1'b1;
            end else begin
                // Guard: the reader has not taken the previous publication, so
                // the bank we would rotate into is the one still on screen.
                // Rotating would tear, so keep filling the current bank (the
                // frame just completed is overwritten and dropped) instead.  A
                // dropped source frame is a 16 ms repeat, which is invisible;
                // a torn frame is not.
                //
                // This only fires when the source frame is *shorter* than the
                // output frame, i.e. when the writer can publish twice inside one
                // output frame:
                //   720p: output 60.606 Hz vs source 60.539 Hz -> never fires
                //         (sim/tearfix asserts flip_skips == 0)
                //   480p: output 59.524 Hz vs source 59.720 Hz -> fires about
                //         once per 5 s (sim/tearfix -DTB_FASTSRC exercises it and
                //         checks that it stays tear-free)
                flip_skips <= flip_skips + 8'd1;
            end
        end else if (flip_pend && take_evt && ~osd_busy) begin
            pub_oh    <= bank_onehot(wr_bank);
            wr_bank   <= bank_next(wr_bank);
            taken     <= 1'b0;
            flip_pend <= 1'b0;
            published_once <= 1'b1;
        end

        we <= 1'b0;
        if ((r_scanline != scanline || r_cycle != cycle) &&
            scanline < 9'd240 && ~cycle[8]) begin
            waddr <= bank_base(wr_bank_now)
                     + {{(ADDR_W-16){1'b0}}, scanline[7:0], cycle[7:0]};
            wdata <= color;
            we    <= 1'b1;
        end
    end

    // Write-port mux.  In OSD mode the NES write side is idle (core held in
    // reset), so the menu renderer takes the port over and always draws into
    // wr_bank - the bank that is not on screen - so a redraw is never visible
    // half-finished; osd_done then publishes it in one go.
    logic [ADDR_W-1:0] fb_waddr;
    logic [5:0]        fb_wdata;
    logic              fb_we;
    always_comb begin
        if (osd_mode) begin
            fb_waddr = bank_base(wr_bank) + {{(ADDR_W-16){1'b0}}, osd_addr};
            fb_wdata = osd_pixel;
            fb_we    = osd_we;
        end else begin
            fb_waddr = waddr;
            fb_wdata = wdata;
            fb_we    = we;
        end
    end

    always_ff @(posedge clk_nes)
        if (fb_we) mem[fb_waddr] <= fb_wdata;

    // port B (the raster side of the read port) lives further down, next to the
    // upscaler that produces its address - see "port B: scan out" below.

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
`ifndef FULL224
    logic [7:0]  rdata_row; // source row that produced `rdata` (see port B)
`endif
    logic [10:0] xcnt;  // fractional x accumulator
    logic [10:0] ycnt;  // fractional y accumulator
    logic [9:0]  cy_r;
    logic        active;

    // A 6-bit framebuffer index is enough for the 64-entry NES palette.  The
    // address is a byte offset inside the bank plus the latched bank base; the
    // YOFF_BYTES term points at the first visible source row: 0 in the default
    // 240-row mapping (which blanks its overscan rows at scanout instead), 8 rows
    // = 2048 bytes with -DFULL224.
    logic [15:0] raddr_off;
    assign raddr_off = (yy * 16'd256) + {8'd0, xx} + YOFF_BYTES;
    assign raddr     = disp_base + {{(ADDR_W-16){1'b0}}, raddr_off};

    // port B: scan out at the pixel clock.  The published bank is only sampled at
    // cy == 0, i.e. at the start of the output frame, so the bank cannot change
    // while a frame is being scanned out and every frame comes from one bank.
    always_ff @(posedge clk_pixel) begin
        pub_s0  <= pub_oh;
        pub_s1  <= pub_s0;
        pubv_s0 <= published_once;
        pubv_s1 <= pubv_s0;
        if (cy == 10'd0) begin
            // Sample the published bank exactly once per output frame, so the
            // bank (disp_base) cannot change while the frame is being scanned
            // out.  Anything that is not exactly one-hot is treated as "no new
            // publication" and the bank is held: a metastable mixture can only
            // ever decode to a one-frame-old publication, which is still a
            // complete frame and still not the bank the writer is filling.
            if (pub_oh_ok) begin
                disp_bank <= pub_s1[0] ? 2'd0 : pub_s1[1] ? 2'd1 : 2'd2;
                disp_base <= bank_base(pub_s1[0] ? 2'd0 : pub_s1[1] ? 2'd1 : 2'd2);
            end
            rd_tgl <= ~rd_tgl;          // tell the writer this bank was taken
        end
    end

    always_ff @(posedge clk_pixel) begin
        rdata <= mem[raddr];
`ifndef FULL224
        // The source row that produced `rdata`, registered on the same edge as
        // the BRAM read, so the overscan blanking below stays aligned with the
        // pixel data through the read + palette pipeline.
        rdata_row <= yy;
`endif
    end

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

    // The pillarbox / backdrop colour, used for all four bars: the left/right
    // pillar borders and the top/bottom letterbox borders produced by the
    // overscan blanking below, so the picture is framed by one uniform colour.
    // Pure black on purpose (it was 24'h303030 dark grey before 2026-11): a black
    // frame is what a CRT's overscan looks like and it stops the borders reading
    // as part of the picture.
    localparam [23:0] BORDER_RGB = 24'h000000; // borders: pure black

    logic [23:0] rgb;
    always_ff @(posedge clk_pixel) begin
        // Until the first frame has been published there is nothing valid in the
        // framebuffer, so show the border colour rather than undefined BRAM.
        if (active_d[1] && pubv_s1) begin
`ifndef FULL224
            // Blank the 8 top and 8 bottom overscan source rows at scanout: NES
            // games do not maintain rows 0..7 / 232..239, and during vertical
            // scrolling they show stale/glitched content.  This is the pixel
            // data path only - raddr, the bank protocol and the writer are
            // untouched - and the OSD menu is unaffected because it draws only at
            // y = 16 (title) and y = 216..223 (footer), both inside 8..231.
            if (rdata_row < BLANK_LO || rdata_row >= BLANK_HI) rgb <= BORDER_RGB;
            else                                              rgb <= NES_PALETTE[rdata];
`else
            rgb <= NES_PALETTE[rdata];
`endif
        end else begin
            rgb <= BORDER_RGB;
        end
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
