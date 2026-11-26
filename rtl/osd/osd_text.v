// -----------------------------------------------------------------------------
// osd_text.v - 256x240 on-screen text menu renderer for the SD-card game loader.
//
// The video path (rtl/video/nes2hdmi_out.sv) keeps a 256x240 framebuffer of
// 6-bit NES palette indices.  While the menu is up the NES core is held in
// reset, so its framebuffer write port is idle and we drive it from here: one
// write per clock, one clock per pixel, whole frame every render.
//
// Layout (all 8x8 characters, 1 pixel = 1 framebuffer entry):
//
//     y =  16  ..23   title, internal constant string "NES SD LOADER"
//     y =  40  ..199   items 0..MAX_ITEMS-1, one row per item, 10 pixels apart
//                      x = 8 is a 1-character prefix (">" when selected,
//                      " " otherwise), then up to 16 characters of text from
//                      the reader port (stop at a 0 byte)
//                      right-aligned in the last 5 glyph columns (x = 216..255)
//                      is the item's size, e.g. " 256K" / "  29K" / "   0K";
//                      x = 144..215 is a black gap between name and size
//     y = 216  ..223   footer, depends on `state` (see footer_char())
//
// Rendering order is a fixed list of horizontal bands, one full 256-pixel row
// at a time.  The bands tile y = 0..239 exactly once, so every framebuffer
// pixel is written exactly once per render and stale content never survives:
//
//     BG0   16 rows   y   0.. 15   black
//     TITLE  8 rows   y  16.. 23   title glyphs
//     BG1   16 rows   y  24.. 39   black
//     then, for item i = 0 .. MAX_ITEMS-1:
//       FETCH        16 characters from the item reader (3 clocks each) and the
//                    item's size from the size reader; the size's 5 display
//                    characters are converted while the name is fetched
//       ITEM  8 rows  y  40+10i .. 47+10i   prefix + item text + size (or black)
//       GAP   2 rows  y  48+10i .. 49+10i   black
//     BG2   BG2_ROWS  y 200..215   black
//     FOOT  8 rows    y 216..223   footer glyphs
//     BG3   16 rows   y 224..239   black
//
// A frame therefore takes 240*256 + item_count*max(3*16, 16) clocks (62208
// worst case, ~2.9 ms at the 21.6 MHz NES clock), far shorter than one video
// field, so the caller can just pulse render_start on any selection/state change.
//
// The item text comes from a small synchronous reader owned by the FAT layer:
// present rd_item/rd_pos for one clock, rd_char is valid on the next one, so a
// character takes three clocks: drive the address, wait for the data, capture
// it.  The 16 characters of the row being drawn are latched into line_chars[]
// before the row starts, so the pixel path itself only ever reads registers and
// the font ROM.  'a'..'z' are folded to upper case; anything without a glyph
// draws as a space.
//
// rd_item is the ABSOLUTE item index (top_item + row), 6 bits wide like the FAT
// layer's name_idx, so a scrolled list reads the right name for entries 16..63
// instead of aliasing back to item mod 16.
//
// The item's size comes from a second FAT-layer port, rd_size_idx / rd_size_kb
// (KiB rounded up, e.g. 256 for a 256 KiB ROM).  It is formatted as a 5-column
// right-aligned field "<spaces>NNNNK" (4 decimal digits + 'K', leading digits
// blanked, "0K" for an empty file) in the last 5 glyph columns of the row.  The
// binary->decimal conversion (a serial double-dabble, 14 clocks for 0..9999) runs
// inside the row's fetch phase and only the 5 finished characters are latched,
// so it adds no wide combinational logic to the pixel path.  Sizes >= 10000 KiB
// print as "9999K": no NES ROM is anywhere near that (the biggest are ~4 MiB),
// so a real file is never truncated.  No new font glyph was needed ('K' already
// exists).
//
// A render_start pulse that arrives while a frame is being drawn is latched and
// served after it, so the caller can simply pulse on every key press and never
// checks busy.  sel/state/item_count are sampled when the new frame starts, so
// the eventual picture always matches the newest values.
//
// Colour indices are raw NES palette entries: 0x0F black, 0x30 white,
// 0x16 red (see NES_PALETTE in rtl/video/nes2hdmi_out.sv).
//
// Font: 64 glyphs x 8 rows, one byte per row, MSB = leftmost pixel, stored in
// rtl/osd/font.hex and loaded with $readmemb (see sim/osd/gen_font.py).
// Override the path with  -DFONT_FILE='"..."'  if you run from elsewhere.
// -----------------------------------------------------------------------------
`timescale 1ns / 1ps

`ifndef FONT_FILE
`define FONT_FILE "rtl/osd/font.hex"
`endif

module osd_text #(
    parameter integer MAX_ITEMS = 16        // 1..16 (one row per item)
) (
    input  wire        clk,                 // 21.6 MHz NES clock domain
    input  wire        resetn,              // synchronous, active low

    // ---- control ----
    input  wire        render_start,        // 1-clock pulse: redraw the frame once
    input  wire [5:0]  sel,                 // highlighted item index
    input  wire [5:0]  top_item,            // first item shown (scroll window)
    input  wire [7:0]  item_count,          // valid items, 0..MAX_ITEMS
    input  wire [1:0]  state,               // 0=booting 1=menu 2=loading 3=error
`ifdef OSD_DBG
    // Debug build only: the live merged button vector is printed in the footer so
    // the FPGA side of the input path can be read off the capture card.
    input  wire [19:0] dbg_btns,
`endif

    // ---- item text source (synchronous reader owned by the FAT layer) ----
    output reg  [5:0]  rd_item,             // ABSOLUTE item index 0..63
    output reg  [3:0]  rd_pos,              // character index 0..15
    input  wire [7:0]  rd_char,             // ASCII, valid one clock after the above

    // ---- item size source (asynchronous table port of the FAT layer) ----
    output reg  [5:0]  rd_size_idx,         // ABSOLUTE item index 0..63
    input  wire [19:0] rd_size_kb,          // KiB (rounded up), valid for rd_size_idx

    // ---- framebuffer write port (256x240, 6-bit palette index) ----
    output reg  [15:0] fb_addr,             // y*256 + x
    output reg  [5:0]  fb_pixel,
    output reg         fb_we,               // active high

    output reg         busy,                // a render is in progress
    output reg         done                 // 1-clock pulse: frame complete
);

    // =========================================================================
    // Geometry and colours
    // =========================================================================
    // ---- row layout ----------------------------------------------------------
    // 256x240 framebuffer, 8x8 characters, 1 framebuffer entry per pixel.
    localparam integer FB_H       = 240;
    localparam integer TITLE_Y    = 16;    // first row of the title band
    localparam integer ITEM_Y0    = 40;    // first row of item 0
    localparam integer ITEM_PITCH = 10;    // 8 glyph rows + 2 black rows
    localparam integer FOOT_Y     = 216;   // first row of the footer band

    // ---- text column ---------------------------------------------------------
    localparam [7:0] TX     = 8'd8;        // left edge of the text column
    localparam [7:0] TX_END = 8'd144;      // TX + 17 characters * 8 pixels

    // ---- size column ---------------------------------------------------------
    // Right-aligned in the last 5 glyph columns of the 256-pixel row, i.e.
    // columns 27..31 = x 216..255, so the 'K' always sits at x 248..255.
    // Columns 17..26 (x 144..215) are the black gap between name and size.
    localparam [7:0] SZ_COL0 = 8'd27;      // first glyph column of the size field
    localparam [7:0] SZ_X0   = SZ_COL0 << 3;   // 216: 8 * SZ_COL0

    localparam [5:0] C_BG     = 6'h0F;     // black
    localparam [5:0] C_WHITE  = 6'h30;     // white
    localparam [5:0] C_RED    = 6'h16;     // red

    // Band heights.  Every band is fixed except BG2, which absorbs the rows the
    // items do not use, so the bands always tile all 240 rows exactly once:
    //   BG0 TITLE_Y + TITLE 8 + BG1 + MAX_ITEMS*10 + BG2 + FOOT 8 + BG3 16 = 240
    localparam integer BG0_ROWS_I = TITLE_Y;                             // 16
    localparam integer BG1_ROWS_I = ITEM_Y0 - (TITLE_Y + 8);             // 16
    localparam integer BG2_ROWS_I = FOOT_Y - (ITEM_Y0 + MAX_ITEMS * ITEM_PITCH);
    localparam integer BG3_ROWS_I = FB_H - (FOOT_Y + 8);                 // 16
    localparam integer LAST_ITEM_I = MAX_ITEMS - 1;

    localparam [7:0] BG0_ROWS  = BG0_ROWS_I[7:0];
    localparam [7:0] BG1_ROWS  = BG1_ROWS_I[7:0];
    localparam [7:0] BG2_ROWS  = BG2_ROWS_I[7:0];
    localparam [7:0] BG3_ROWS  = BG3_ROWS_I[7:0];
    localparam [3:0] LAST_ITEM = LAST_ITEM_I[3:0];

    // text line kinds
    localparam [1:0] LK_BLANK = 2'd0,
                     LK_TITLE = 2'd1,
                     LK_ITEM  = 2'd2,
                     LK_FOOT  = 2'd3;

    // render states
    localparam [3:0] ST_IDLE  = 4'd0,
                     ST_BG0   = 4'd1,
                     ST_TITLE = 4'd2,
                     ST_BG1   = 4'd3,
                     ST_FETCH = 4'd4,
                     ST_ITEM  = 4'd5,
                     ST_GAP   = 4'd6,
                     ST_BG2   = 4'd7,
                     ST_FOOT  = 4'd8,
                     ST_BG3   = 4'd9;

    // =========================================================================
    // 8x8 font ROM: 64 glyphs, 8 rows each, 1 byte per row, MSB = left pixel
    // =========================================================================
    reg [7:0] font_rom [0:511];

    initial $readmemb(`FONT_FILE, font_rom);

`ifdef OSD_DBG
    function [7:0] hexch(input [3:0] v);
        begin
            hexch = (v < 4'd10) ? (8'h30 + {4'd0, v}) : (8'h37 + {4'd0, v});
        end
    endfunction
`endif

    // ASCII -> glyph index.  Uppercase fold here, so the menu can be fed mixed
    // case names straight from the FAT directory entries.
    function [5:0] glyph_index(input [7:0] ch);
        reg [7:0] c;
        begin
            c = ch;
            if (c >= 8'h61 && c <= 8'h7a)      // 'a'..'z'
                c = c - 8'h20;
            if (c >= 8'h41 && c <= 8'h5a)      // 'A'..'Z'  -> 1..26
                glyph_index = c[5:0];
            else if (c >= 8'h30 && c <= 8'h39) // '0'..'9'  -> 27..36
                glyph_index = 6'd27 + {2'b00, c[3:0]};
            else
                case (c)
                8'h2e:   glyph_index = 6'd37;  // '.'
                8'h2f:   glyph_index = 6'd38;  // '/'
                8'h2d:   glyph_index = 6'd39;  // '-'
                8'h3e:   glyph_index = 6'd40;  // '>'
                8'h5f:   glyph_index = 6'd41;  // '_'
                8'h2b:   glyph_index = 6'd42;  // '+'
                // '~' appears in FAT 8.3 short names (the "~1" long-name alias).
                // There is no tilde glyph, so draw it as a dash: it still reads as
                // a separator, e.g. "1943_Z-1.NES".
                8'h7e:   glyph_index = 6'd39;  // '~' -> drawn as '-'
                default: glyph_index = 6'd0;   // everything else, incl. NUL: space
                endcase
        end
    endfunction

    // Title string, kept as a case so it is plain logic instead of a memory.
    function [7:0] title_char(input [4:0] idx);
        case (idx)
        5'd0:    title_char = "N";     // "NES SD LOADER"
        5'd1:    title_char = "E";
        5'd2:    title_char = "S";
        5'd3:    title_char = " ";
        5'd4:    title_char = "S";
        5'd5:    title_char = "D";
        5'd6:    title_char = " ";
        5'd7:    title_char = "L";
        5'd8:    title_char = "O";
        5'd9:    title_char = "A";
        5'd10:   title_char = "D";
        5'd11:   title_char = "E";
        5'd12:   title_char = "R";
        default: title_char = " ";
        endcase
    endfunction

    // Footer string for the current loader state.
    function [7:0] footer_char(input [1:0] st, input [4:0] idx);
        begin
            footer_char = " ";
            case (st)
            2'd0: begin                       // "BOOT SD..."
                case (idx)
                5'd0: footer_char = "B";
                5'd1: footer_char = "O";
                5'd2: footer_char = "O";
                5'd3: footer_char = "T";
                5'd4: footer_char = " ";
                5'd5: footer_char = "S";
                5'd6: footer_char = "D";
                5'd7: footer_char = ".";
                5'd8: footer_char = ".";
                5'd9: footer_char = ".";
                default: ;
                endcase
            end
            2'd1: begin                       // "UP/DOWN + ENTER"
                case (idx)
                5'd0:  footer_char = "U";
                5'd1:  footer_char = "P";
                5'd2:  footer_char = "/";
                5'd3:  footer_char = "D";
                5'd4:  footer_char = "O";
                5'd5:  footer_char = "W";
                5'd6:  footer_char = "N";
                5'd7:  footer_char = " ";
                5'd8:  footer_char = "+";
                5'd9:  footer_char = " ";
                5'd10: footer_char = "E";
                5'd11: footer_char = "N";
                5'd12: footer_char = "T";
                5'd13: footer_char = "E";
                5'd14: footer_char = "R";
                default: ;
                endcase
            end
            2'd2: begin                       // "LOADING..."
                case (idx)
                5'd0: footer_char = "L";
                5'd1: footer_char = "O";
                5'd2: footer_char = "A";
                5'd3: footer_char = "D";
                5'd4: footer_char = "I";
                5'd5: footer_char = "N";
                5'd6: footer_char = "G";
                5'd7: footer_char = ".";
                5'd8: footer_char = ".";
                5'd9: footer_char = ".";
                default: ;
                endcase
            end
            default: begin                    // 2'd3: "CARD ERROR"
                case (idx)
                5'd0: footer_char = "C";
                5'd1: footer_char = "A";
                5'd2: footer_char = "R";
                5'd3: footer_char = "D";
                5'd4: footer_char = " ";
                5'd5: footer_char = "E";
                5'd6: footer_char = "R";
                5'd7: footer_char = "R";
                5'd8: footer_char = "O";
                5'd9: footer_char = "R";
                default: ;
                endcase
            end
            endcase
        end
    endfunction

    // =========================================================================
    // Render state
    // =========================================================================
    reg [3:0]  step;
    reg [7:0]  y;              // current framebuffer row
    reg [7:0]  x;              // current framebuffer column
    reg [7:0]  seg_left;       // rows still to draw in the current band
    reg [2:0]  grow;           // glyph row 0..7 inside a text band
    reg [3:0]  item_i;         // item currently being fetched / drawn
    reg [3:0]  fpos;           // character being fetched (0..15)
    reg [1:0]  fphase;         // 0 = drive address, 1 = wait, 2 = latch rd_char
    reg        pending;        // a render_start arrived while busy
    reg [7:0]  line_chars [0:15];  // text of the item row being drawn

    integer    k;

    // =========================================================================
    // Size field: decimal conversion and display characters
    // =========================================================================
    // Only one item's size is on screen at a time, so a serial binary->BCD
    // "double dabble" is much cheaper than an unrolled one: it runs during the
    // row's ST_FETCH phase (14 clocks for values 0..9999) and its result is
    // latched into five plain character registers that the pixel path reads.
    localparam [3:0] SIZE_LAST = 4'd13;    // 14 double-dabble iterations

    reg  [13:0] conv_bin;          // clamped KiB value, shifted out MSB first
    reg  [15:0] conv_bcd;          // 4 BCD digits, thousands in conv_bcd[15:12]
    reg  [3:0]  conv_cnt;          // double-dabble iteration counter
    reg         conv_busy;
    reg         size_ready;        // the 5 characters below belong to this row

    // The 5 display characters of the size field, left (szc0) to right (szc4).
    reg [7:0] szc0, szc1, szc2, szc3, szc4;

    // Value shown in the field: 0..9999, saturating, so it always fits 4 digits.
    // No NES ROM comes close (the largest are ~4 MiB), so real files never hit
    // the clamp.
    wire [13:0] size_kb_shown = (rd_size_kb > 20'd9999) ? 14'd9999
                                                       : rd_size_kb[13:0];

    // one double-dabble step for a single BCD digit: add 3 when >= 5
    function [3:0] dab3(input [3:0] d);
        dab3 = (d >= 4'd5) ? (d + 4'd3) : d;
    endfunction

    // digit -> ASCII, blanked when every more significant digit is zero
    function [7:0] digit_char(input [3:0] d, input blank);
        digit_char = blank ? 8'h20 : (8'h30 + {4'd0, d});
    endfunction

    // Double-dabble step: add 3 to every BCD digit >= 5, then shift the whole
    // register left and shift in the next binary bit.  The most significant digit
    // can never be >= 5 while there is another bit to shift in (that would mean
    // the result is above 9999), so its add-3 carry-out bit is provably zero and
    // is dropped by the shift.
    /* verilator lint_off UNUSEDSIGNAL */
    wire [15:0] bcd_pre = {dab3(conv_bcd[15:12]), dab3(conv_bcd[11:8]),
                           dab3(conv_bcd[7:4]),   dab3(conv_bcd[3:0])};
    /* verilator lint_on UNUSEDSIGNAL */
    wire [15:0] bcd_next = {bcd_pre[14:0], conv_bin[13]};

    // Start the conversion on the clock after rd_size_idx has been driven: the
    // FAT layer's size port is combinational, so rd_size_kb is valid by then.
    wire size_start = (step == ST_FETCH) && (fpos == 4'd0) && (fphase == 2'd1);

    always @(posedge clk) begin
        if (!resetn) begin
            conv_bin   <= 14'd0;
            conv_bcd   <= 16'd0;
            conv_cnt   <= 4'd0;
            conv_busy  <= 1'b0;
            size_ready <= 1'b0;
            szc0       <= 8'h20;
            szc1       <= 8'h20;
            szc2       <= 8'h20;
            szc3       <= 8'h20;
            szc4       <= 8'h20;
        end else if (size_start) begin
            conv_bin   <= size_kb_shown;
            conv_bcd   <= 16'd0;
            conv_cnt   <= 4'd0;
            conv_busy  <= 1'b1;
            size_ready <= 1'b0;
        end else if (conv_busy) begin
            conv_bin <= {conv_bin[12:0], 1'b0};
            conv_bcd <= bcd_next;
            if (conv_cnt == SIZE_LAST) begin
                // bcd_next is the finished value: latch the 5 display chars
                conv_busy  <= 1'b0;
                size_ready <= 1'b1;
                szc0 <= digit_char(bcd_next[15:12], (bcd_next[15:12] == 4'd0));
                szc1 <= digit_char(bcd_next[11:8],
                                   (bcd_next[15:12] == 4'd0) &&
                                   (bcd_next[11:8]  == 4'd0));
                szc2 <= digit_char(bcd_next[7:4],
                                   (bcd_next[15:12] == 4'd0) &&
                                   (bcd_next[11:8]  == 4'd0) &&
                                   (bcd_next[7:4]   == 4'd0));
                szc3 <= digit_char(bcd_next[3:0], 1'b0);   // units always shown
                szc4 <= "K";
            end else begin
                conv_cnt <= conv_cnt + 4'd1;
            end
        end
    end

    // =========================================================================
    // Current text line: kind, character and foreground colour for this pixel
    // =========================================================================
    // The menu window can start at any item, so every comparison and every text
    // fetch works on the absolute index (window start + row).
    wire [5:0] item_abs = top_item + {2'b00, item_i};

    wire item_active = (item_abs < item_count[5:0]);
    wire is_sel      = (item_abs == sel);

    wire [1:0] lk = (step == ST_TITLE) ? LK_TITLE :
                    (step == ST_ITEM ) ? (item_active ? LK_ITEM : LK_BLANK) :
                    (step == ST_FOOT) ? LK_FOOT : LK_BLANK;

    wire [4:0] cp   = x[7:3] - 5'd1;      // character slot 0..16 in the line
    wire [3:0] cidx = cp[3:0] - 4'd1;     // item text character 0..15
    wire in_text    = (x >= TX) && (x < TX_END) && (lk != LK_BLANK);

    // ---- size field: right-aligned in the last 5 glyph columns ---------------
    // x = 216..255 (glyph columns 27..31); the gap x = 144..215 stays black.
    wire in_size  = (x >= SZ_X0) && (lk == LK_ITEM);
    wire in_glyph = in_text || in_size;

    reg [7:0] ch;
    reg [5:0] fg;
    always @(*) begin
        ch = 8'h20;
        fg = C_WHITE;
        case (lk)
        LK_TITLE: begin
            ch = title_char(cp);
        end
        LK_ITEM: begin
            if (cp == 5'd0)
                ch = is_sel ? ">" : " ";
            else if (in_size)
                // glyph column -> one of the 5 size characters
                case (x[7:3])
                5'd27: ch = szc0;
                5'd28: ch = szc1;
                5'd29: ch = szc2;
                5'd30: ch = szc3;
                default: ch = szc4;          // column 31: always 'K'
                endcase
            else
                ch = line_chars[cidx];
            fg = is_sel ? C_RED : C_WHITE;
        end
        LK_FOOT: begin
`ifdef OSD_DBG
            // "B XXX" + hex of the merged button vector
            case (cp)
            5'd0:  ch = "B";
            5'd1:  ch = " ";
            5'd2:  ch = hexch(dbg_btns[19:16]);
            5'd3:  ch = hexch(dbg_btns[15:12]);
            5'd4:  ch = hexch(dbg_btns[11:8]);
            5'd5:  ch = hexch(dbg_btns[7:4]);
            5'd6:  ch = hexch(dbg_btns[3:0]);
            default: ch = " ";
            endcase
`else
            ch = footer_char(state, cp);
`endif
            fg = (state == 2'd3) ? C_RED : C_WHITE;
        end
        default: begin
            ch = 8'h20;
            fg = C_BG;
        end
        endcase
    end

    wire [5:0] gidx      = glyph_index(ch);
    wire [7:0] glyph_row = font_rom[{gidx, grow}];
    wire [5:0] px        = (in_glyph && glyph_row[3'd7 - x[2:0]]) ? fg : C_BG;

    // =========================================================================
    // Band sequencer + framebuffer write port
    // =========================================================================
    always @(posedge clk) begin
        if (!resetn) begin
            step     <= ST_IDLE;
            x        <= 8'd0;
            y        <= 8'd0;
            seg_left <= 8'd0;
            grow     <= 3'd0;
            item_i   <= 4'd0;
            fpos     <= 4'd0;
            fphase   <= 2'd0;
            pending  <= 1'b0;
            rd_item  <= 6'd0;
            rd_pos   <= 4'd0;
            rd_size_idx <= 6'd0;
            fb_addr  <= 16'd0;
            fb_pixel <= C_BG;
            fb_we    <= 1'b0;
            busy     <= 1'b0;
            done     <= 1'b0;
        end else begin
            done <= 1'b0;
            fb_we <= 1'b0;

            case (step)
            // -------------------------------------------------------------
            ST_IDLE: begin
                if (render_start || pending) begin
                    busy     <= 1'b1;
                    pending  <= 1'b0;
                    step     <= ST_BG0;
                    x        <= 8'd0;
                    y        <= 8'd0;
                    seg_left <= BG0_ROWS;
                    grow     <= 3'd0;
                    item_i   <= 4'd0;
                    fpos     <= 4'd0;
                    fphase   <= 2'd0;
                end
            end

            // -------------------------------------------------------------
            // Draw one pixel of the current row, then advance the raster.
            // -------------------------------------------------------------
            ST_BG0, ST_TITLE, ST_BG1, ST_ITEM, ST_GAP, ST_BG2, ST_FOOT, ST_BG3: begin
                fb_addr  <= {y, x};
                fb_pixel <= px;
                fb_we    <= 1'b1;

                if (x == 8'd255) begin
                    x <= 8'd0;
                    y <= y + 8'd1;
                    if (seg_left == 8'd1) begin
                        // band finished -> next band of the fixed frame layout
                        case (step)
                        ST_BG0: begin
                            step     <= ST_TITLE;
                            seg_left <= 8'd8;
                            grow     <= 3'd0;
                        end
                        ST_TITLE: begin
                            step     <= ST_BG1;
                            seg_left <= BG1_ROWS;
                        end
                        ST_BG1: begin
                            item_i   <= 4'd0;
                            fpos     <= 4'd0;
                            fphase   <= 2'd0;
                            if (item_count != 8'd0) begin
                                step <= ST_FETCH;
                            end else begin
                                step     <= ST_ITEM;
                                seg_left <= 8'd8;
                                grow     <= 3'd0;
                            end
                        end
                        ST_ITEM: begin
                            step     <= ST_GAP;
                            seg_left <= 8'd2;
                        end
                        ST_GAP: begin
                            if (item_i == LAST_ITEM) begin
                                step     <= ST_BG2;
                                seg_left <= BG2_ROWS;
                            end else begin
                                item_i <= item_i + 4'd1;
                                fpos   <= 4'd0;
                                fphase <= 2'd0;
                                if ((item_abs + 6'd1) < item_count[5:0]) begin
                                    step <= ST_FETCH;
                                end else begin
                                    step     <= ST_ITEM;
                                    seg_left <= 8'd8;
                                    grow     <= 3'd0;
                                end
                            end
                        end
                        ST_BG2: begin
                            step     <= ST_FOOT;
                            seg_left <= 8'd8;
                            grow     <= 3'd0;
                        end
                        ST_FOOT: begin
                            step     <= ST_BG3;
                            seg_left <= BG3_ROWS;
                        end
                        default: begin              // ST_BG3: frame done
                            step  <= ST_IDLE;
                            busy  <= 1'b0;
                            done  <= 1'b1;
                            x     <= 8'd0;
                            y     <= 8'd0;
                        end
                        endcase
                    end else begin
                        seg_left <= seg_left - 8'd1;
                        grow     <= grow + 3'd1;    // only used by text bands
                    end
                end else begin
                    x <= x + 8'd1;
                end
            end

            // -------------------------------------------------------------
            // Latch the 16 characters of the item row that comes next.
            // The reader registers rd_char, so one character takes three clocks:
            //   phase 0 drive rd_item/rd_pos, phase 1 wait, phase 2 latch it.
            // Worst case 16*3 = 48 clocks, well inside the 2 black rows that
            // separate two item rows.  The size field's decimal conversion runs
            // in parallel (see the block above) and the row only starts once its
            // 5 characters are latched, which for a short name can take a few
            // clocks past the end of the name.
            // -------------------------------------------------------------
            ST_FETCH: begin
                if (fpos == 4'd0 && fphase == 2'd0) begin
                    // clear first so the tail after a 0 byte draws as blanks
                    for (k = 0; k < 16; k = k + 1)
                        line_chars[k] <= 8'h00;
                end

                case (fphase)
                2'd0: begin
                    // ABSOLUTE item index: rd_item is 6 bits wide like the FAT
                    // layer's name_idx, so a scrolled list reads the right name
                    // for entries 16..63 (item_abs itself, not item_abs[3:0]).
                    rd_item     <= item_abs;
                    rd_size_idx <= item_abs;
                    rd_pos      <= fpos;
                    fphase      <= 2'd1;
                end
                2'd1: begin
                    fphase <= 2'd2;
                end
                default: begin
                    line_chars[fpos] <= rd_char;    // idempotent while waiting
                    if (rd_char == 8'h00 || fpos == 4'd15) begin
                        // end of string / 16 chars: start the row, but only once
                        // this row's size characters are ready
                        if (size_ready) begin
                            step     <= ST_ITEM;
                            seg_left <= 8'd8;
                            grow     <= 3'd0;
                        end
                    end else begin
                        fphase <= 2'd0;
                        fpos   <= fpos + 4'd1;
                    end
                end
                endcase
            end

            default: step <= ST_IDLE;
            endcase

            // A request that lands while the frame is being drawn is served as
            // soon as it completes (see the ST_IDLE condition above).
            if (render_start && busy)
                pending <= 1'b1;
        end
    end

endmodule
