// -----------------------------------------------------------------------------
// tb_osd.v - self-checking testbench for rtl/osd/osd_text.v
//
// Drives the renderer with a fake item reader (names + sizes, like a FAT
// directory listing), captures every framebuffer write into a 256x240 model,
// and checks the rendered screen:
//
//   * every one of the 61440 framebuffer pixels is written exactly once
//   * the background, title, item and footer bands are where they should be
//   * every item row is compared PIXEL-EXACT against the expected glyphs
//     (prefix marker + name + right-aligned size field, in the row's colour),
//     so a wrong fetch index, a wrong size, a misplaced column or a wrong colour
//     all fail the check
//   * the size field is right-aligned in columns 27..31 (x = 216..255) with the
//     'K' always in the last glyph column, is drawn in the row colour (red when
//     selected, white otherwise), and only there (the gap x = 144..215 is black)
//   * the size field is blank on rows past item_count and when item_count == 0
//   * sizes are formatted "<spaces>NNNNK" (4 decimal digits, KiB rounded up,
//     leading digits blanked), saturating at "9999K" for values > 9999
//   * the selected item band is red and differs from the unselected bands
//   * rows beyond item_count (and all item rows when item_count == 0) are blank
//   * the footer follows `state`, and state == 3 draws it in red
//   * busy/done handshake, and a render_start pulse that arrives mid-frame is
//     latched and served (two complete frames, newest sel wins)
//   * SCROLLING: with item_count=16 and top_item=8, row 0 must fetch absolute
//     item 8 and row 7 absolute item 15 (the reader port is 6 bits wide, so the
//     window start is not truncated to item_abs[3:0])
//
// The frame rendered in the "menu" case is dumped as a binary PPM
// (sim/osd/out_menu.ppm) using the NES 2C02 palette from
// rtl/video/nes2hdmi_out.sv; sim/osd/run.sh also converts it to the PNG
// sim/osd/out_menu.png so the result can be eyeballed.
//
// Run from the PROJECT ROOT (the renderer loads rtl/osd/font.hex by a
// root-relative path):
//
//   iverilog -g2012 -o sim/osd/tb_osd.vvp sim/osd/tb_osd.v rtl/osd/osd_text.v
//   vvp sim/osd/tb_osd.vvp
// -----------------------------------------------------------------------------
`timescale 1ns / 1ps

`ifndef FONT_FILE
`define FONT_FILE "rtl/osd/font.hex"
`endif

module tb_osd;

    localparam integer MAX_ITEMS = 16;
    localparam integer W  = 256;
    localparam integer H  = 240;
    localparam integer NPIX = W * H;

    // screen layout, must match rtl/osd/osd_text.v
    localparam integer TITLE_Y = 16;     // title band starts here
    localparam integer ITEM_Y0 = 40;     // item 0 band starts here
    localparam integer PITCH   = 10;     // rows per item
    localparam integer FOOT_Y  = 216;    // footer band starts here
    localparam integer TX      = 8;      // text column, 17 chars wide
    localparam integer TX_END  = 144;
    localparam integer SZ_X0   = 216;    // first pixel of the size field
    localparam integer SZ_COLS = 5;      // 27..31: 4 digits + 'K'
    localparam integer K_X     = 248;    // last glyph column (31) = the 'K'

    localparam integer NI = 64;          // size of the fake FAT table

    localparam [5:0] C_BG    = 6'h0F;
    localparam [5:0] C_WHITE = 6'h30;
    localparam [5:0] C_RED   = 6'h16;

    // =========================================================================
    // DUT
    // =========================================================================
    reg         clk = 1'b0;
    reg         resetn = 1'b0;
    reg         render_start = 1'b0;
    reg  [5:0]  sel = 6'd0;
    reg  [5:0]  top_item = 6'd0;
    reg  [7:0]  item_count = 8'd0;
    reg  [1:0]  state = 2'd0;

    wire [5:0]  rd_item;                 // absolute item index (6 bits)
    wire [3:0]  rd_pos;
    wire [7:0]  rd_char;
    reg  [7:0]  rd_char_q = 8'h00;
    assign rd_char = rd_char_q;

    wire [5:0]  rd_size_idx;             // absolute item index (6 bits)
    wire [19:0] rd_size_kb;

    wire [15:0] fb_addr;
    wire [5:0]  fb_pixel;
    wire        fb_we;
    wire        busy;
    wire        done;

    // ---- fake FAT tables ----------------------------------------------------
    // Names: 64 items x 16 chars, NUL terminated, exactly like the FAT reader.
    reg  [7:0]  names [0:NI*16-1];
    // Sizes in KiB. The FAT layer's size port is a COMBINATIONAL table read
    // (unlike the name reader, which is registered), so model it that way.
    reg  [19:0] sizes [0:NI-1];
    assign rd_size_kb = sizes[rd_size_idx];

    osd_text #(.MAX_ITEMS(MAX_ITEMS)) dut (
        .clk          (clk),
        .resetn       (resetn),
        .render_start (render_start),
        .sel          (sel),
        .top_item     (top_item),
        .item_count   (item_count),
        .state        (state),
        .rd_item      (rd_item),
        .rd_pos       (rd_pos),
        .rd_char      (rd_char),
        .rd_size_idx  (rd_size_idx),
        .rd_size_kb   (rd_size_kb),
        .fb_addr      (fb_addr),
        .fb_pixel     (fb_pixel),
        .fb_we        (fb_we),
        .busy         (busy),
        .done         (done)
    );

    always #10 clk = ~clk;          // 50 MHz is plenty and keeps the sim fast

    // =========================================================================
    // Fake item-name reader: registered output, so rd_char is valid one clock
    // after rd_item/rd_pos, exactly like the FAT-layer reader this port is
    // specified against.
    // =========================================================================
    reg  [127:0] name_vec [0:7];
    reg  [127:0] tmp_name;
    integer      i, p, len;

    initial begin
        // A string literal assigned to a wider vector is right-aligned (zero
        // padded on the left), so re-pack each name left-aligned and NUL
        // terminate it the way the FAT reader does.  Item 5 is a full 16
        // characters, which exercises the "stop after 16" path.
        name_vec[0] = "SUPERMARIO.NES";
        name_vec[1] = "CONTRA.NES";
        name_vec[2] = "MEGAMAN2.NES";
        name_vec[3] = "ZELDA.NES";
        name_vec[4] = "METROID.NES";
        name_vec[5] = "CASTLEVANIA.NES!";
        name_vec[6] = "GRADIUS.NES";
        name_vec[7] = "TETRIS.NES";

        for (i = 0; i < NI*16; i = i + 1)
            names[i] = 8'h00;
        for (i = 0; i < 8; i = i + 1) begin
            tmp_name = name_vec[i];
            len = 0;
            for (p = 15; p >= 0; p = p - 1)
                if (len == 0 && tmp_name[8*p +: 8] != 8'h00)
                    len = p + 1;
            for (p = 0; p < 16; p = p + 1)
                names[i*16 + p] = (p < len) ? tmp_name[8*(len-1-p) +: 8] : 8'h00;
        end

        // Items 8..63: "SLOTnn.NES" derived from the index, so a scrolled row
        // that fetches the wrong absolute item is visible immediately.
        for (i = 8; i < NI; i = i + 1) begin
            names[i*16 +  0] = "S";
            names[i*16 +  1] = "L";
            names[i*16 +  2] = "O";
            names[i*16 +  3] = "T";
            names[i*16 +  4] = 8'h30 + ((i / 10) % 10);
            names[i*16 +  5] = 8'h30 + (i % 10);
            names[i*16 +  6] = ".";
            names[i*16 +  7] = "N";
            names[i*16 +  8] = "E";
            names[i*16 +  9] = "S";
            names[i*16 + 10] = 8'h00;       // NUL terminator
        end

        // Sizes: realistic values for the 8 items the menu screenshot shows,
        // distinct values for the scroll window (items 8..15), and the size
        // format edge cases for items 16..23 (used by the last render).
        for (i = 0; i < NI; i = i + 1)
            sizes[i] = 20'd0;
        sizes[0]  = 20'd256;    sizes[1]  = 20'd29;    sizes[2]  = 20'd40;
        sizes[3]  = 20'd128;    sizes[4]  = 20'd512;   sizes[5]  = 20'd1024;
        sizes[6]  = 20'd64;     sizes[7]  = 20'd40;
        sizes[8]  = 20'd128;    sizes[9]  = 20'd512;   sizes[10] = 20'd1024;
        sizes[11] = 20'd2048;   sizes[12] = 20'd4096;  sizes[13] = 20'd512;
        sizes[14] = 20'd256;    sizes[15] = 20'd64;
        sizes[16] = 20'd0;      sizes[17] = 20'd1;     sizes[18] = 20'd7;
        sizes[19] = 20'd9;      sizes[20] = 20'd999;   sizes[21] = 20'd1000;
        sizes[22] = 20'd1023;   sizes[23] = 20'd10000;
        sizes[24] = 20'd256;    sizes[25] = 20'd1;

        // Two deliberately short names: "A" and the empty name.  Their fetch
        // ends before the size converter finishes, so these rows only start
        // once the size characters are ready (the wait path in ST_FETCH).
        names[24*16 + 0] = "A";
        names[24*16 + 1] = 8'h00;
        names[25*16 + 0] = 8'h00;

        $write("INFO  fake FAT directory (names / KiB): ");
        for (i = 0; i < 8; i = i + 1) begin
            $write("%0d='", i);
            for (p = 0; p < 16 && names[i*16+p] != 8'h00; p = p + 1)
                $write("%c", names[i*16+p]);
            $write("'=%0dK ", sizes[i]);
        end
        $display("...");
    end

    always @(posedge clk)
        rd_char_q <= names[rd_item*16 + rd_pos];    // absolute item * 16 + char

    // =========================================================================
    // Font (same file the DUT loads) so expected pixels can be built exactly
    // =========================================================================
    reg [7:0] font [0:511];
    initial $readmemb(`FONT_FILE, font);

    // ASCII -> glyph index, mirroring osd_text's glyph_index().
    function [5:0] glyph_of(input [7:0] c);
        reg [7:0] u;
        begin
            u = c;
            if (u >= 8'h61 && u <= 8'h7a) u = u - 8'h20;      // fold a..z
            if (u >= 8'h41 && u <= 8'h5a)      glyph_of = u - 8'h40;  // 'A'=1
            else if (u >= 8'h30 && u <= 8'h39) glyph_of = 6'd27 + (u - 8'h30);
            else case (u)
                 8'h2e: glyph_of = 6'd37;   // '.'
                 8'h2f: glyph_of = 6'd38;   // '/'
                 8'h2d: glyph_of = 6'd39;   // '-'
                 8'h3e: glyph_of = 6'd40;   // '>'
                 8'h5f: glyph_of = 6'd41;   // '_'
                 8'h2b: glyph_of = 6'd42;   // '+'
                 8'h7e: glyph_of = 6'd39;   // '~' drawn as '-'
                 default: glyph_of = 6'd0;  // everything else, incl. NUL
                 endcase
        end
    endfunction

    // =========================================================================
    // Framebuffer model: content + per-address write count
    // =========================================================================
    reg     [5:0] frame [0:NPIX-1];
    integer       hits  [0:NPIX-1];
    integer       wr_count;

    always @(posedge clk) begin
        if (fb_we) begin
            frame[fb_addr] <= fb_pixel;
            hits[fb_addr]   = hits[fb_addr] + 1;
            wr_count        = wr_count + 1;
        end
    end

    // =========================================================================
    // Checks
    // =========================================================================
    integer errors = 0;

    task check(input [8*80-1:0] nm, input ok);
        begin
            if (ok) begin
                $display("PASS  %0s", nm);
            end else begin
                $display("FAIL  %0s", nm);
                errors = errors + 1;
            end
        end
    endtask

    function [5:0] px(input integer x, input integer y);
        px = frame[y*W + x];
    endfunction

    // first framebuffer row of item i's band
    function integer item_y(input integer i);
        item_y = ITEM_Y0 + PITCH*i;
    endfunction

    // number of pixels of colour c inside [x0,x1) x [y0,y1)
    function integer count_color(input integer x0, input integer y0,
                                 input integer x1, input integer y1,
                                 input [5:0] c);
        integer xx, yy, n;
        begin
            n = 0;
            for (yy = y0; yy < y1; yy = yy + 1)
                for (xx = x0; xx < x1; xx = xx + 1)
                    if (frame[yy*W + xx] == c)
                        n = n + 1;
            count_color = n;
        end
    endfunction

    // number of non-background pixels inside [x0,x1) x [y0,y1)
    function integer nonbg_rect(input integer x0, input integer y0,
                                input integer x1, input integer y1);
        integer xx, yy, n;
        begin
            n = 0;
            for (yy = y0; yy < y1; yy = yy + 1)
                for (xx = x0; xx < x1; xx = xx + 1)
                    if (frame[yy*W + xx] != C_BG)
                        n = n + 1;
            nonbg_rect = n;
        end
    endfunction

    // number of pixels that differ between two 8x136 text bands
    function integer diff_bands(input integer y0a, input integer y0b);
        integer xx, yy, n;
        begin
            n = 0;
            for (yy = 0; yy < 8; yy = yy + 1)
                for (xx = 8; xx < 144; xx = xx + 1)
                    if (frame[(y0a+yy)*W + xx] !== frame[(y0b+yy)*W + xx])
                        n = n + 1;
            diff_bands = n;
        end
    endfunction

    // whole-frame region test: is [y0,y1) all background colour?
    function integer nonbg_rows(input integer y0, input integer y1);
        integer xx, yy, n;
        begin
            n = 0;
            for (yy = y0; yy < y1; yy = yy + 1)
                for (xx = 0; xx < W; xx = xx + 1)
                    if (frame[yy*W + xx] != C_BG)
                        n = n + 1;
            nonbg_rows = n;
        end
    endfunction

    // =========================================================================
    // Expected size / name characters and pixel-exact row checks
    // =========================================================================
    // Task/function-local arrays are not portable Verilog-2001, so the expected
    // characters live here.
    reg [7:0] exp_sizech [0:SZ_COLS-1];
    reg [7:0] exp_namech [0:15];

    // Build the expected 5 size characters exactly like osd_text does:
    // "<spaces>NNNNK", KiB value clamped to 9999 first.
    task build_expected_size(input [19:0] kb);
        integer v, d3, d2, d1, d0;
        begin
            v = kb;
            if (v > 9999) v = 9999;          // renderer saturates at 9999K
            d3 = v / 1000;  v = v - d3*1000;
            d2 = v / 100;   v = v - d2*100;
            d1 = v / 10;    v = v - d1*10;
            d0 = v;
            exp_sizech[0] = (d3 == 0) ? 8'h20 : (8'h30 + d3);
            exp_sizech[1] = ((d3 == 0) && (d2 == 0)) ? 8'h20 : (8'h30 + d2);
            exp_sizech[2] = ((d3 == 0) && (d2 == 0) && (d1 == 0))
                            ? 8'h20 : (8'h30 + d1);
            exp_sizech[3] = 8'h30 + d0;      // units are always shown ("0K")
            exp_sizech[4] = "K";
        end
    endtask

    // Pixel-exact check of the whole 256-pixel width of one item row: the
    // prefix marker, the 16 name characters and the 5-column size field must
    // match the fake table, in `colour`, and everything else must be black.
    // `active` = 0 means the row is past item_count and must be entirely blank.
    // Glyph column gc covers x = gc*8 .. gc*8+7.  Layout per row:
    //   gc 0        black margin
    //   gc 1        '>' when selected, ' ' otherwise
    //   gc 2..17    the 16 name characters
    //   gc 18..26   black gap (x = 144..215)
    //   gc 27..31   the right-aligned size field, 'K' in gc 31
    task check_row(input integer row, input integer abs, input [5:0] colour,
                   input active);
        integer gc, xx, yy, g, bad, y0;
        reg [7:0] ch;
        reg [7:0] fr;
        reg [5:0] exp_px;
        reg stop;
        begin
            y0  = ITEM_Y0 + PITCH*row;
            bad = 0;
            if (active) begin
                build_expected_size(sizes[abs]);
                // the reader stops at the first NUL, so everything after it is
                // drawn as blanks
                stop = 1'b0;
                for (p = 0; p < 16; p = p + 1) begin
                    exp_namech[p] = names[abs*16 + p];
                    if (stop || (exp_namech[p] == 8'h00)) begin
                        exp_namech[p] = 8'h00;
                        stop = 1'b1;
                    end
                end
            end
            for (gc = 0; gc < 32; gc = gc + 1) begin
                if (!active)                       ch = 8'h20;
                else if (gc == 1)                  ch = (abs == sel) ? ">" : " ";
                else if (gc <= 17)                 ch = exp_namech[gc - 2];
                else if (gc >= 27)                 ch = exp_sizech[gc - 27];
                else                               ch = 8'h20;   // gap 18..26
                g = glyph_of(ch);
                for (yy = 0; yy < 8; yy = yy + 1) begin
                    fr = font[g*8 + yy];
                    for (xx = 0; xx < 8; xx = xx + 1) begin
                        exp_px = (active && fr[7 - xx]) ? colour : C_BG;
                        if (frame[(y0 + yy)*W + gc*8 + xx] !== exp_px) begin
                            if (bad < 6)
                                $display("      row %0d item %0d: (%0d,%0d) got %02x expected %02x",
                                         row, abs, gc*8 + xx, y0 + yy,
                                         frame[(y0+yy)*W + gc*8 + xx], exp_px);
                            bad = bad + 1;
                        end
                    end
                end
            end
            if (bad != 0) begin
                $display("FAIL  row %0d (y=%0d, item %0d) is not pixel-exact (%0d bad pixels)",
                         row, y0, abs, bad);
                errors = errors + 1;
            end
        end
    endtask

    // Check all MAX_ITEMS item rows of the frame for a window starting at
    // `top`, with `itemcnt` valid items.
    task check_item_rows(input integer top, input integer itemcnt);
        integer r, abs, nbefore;
        reg [5:0] col;
        begin
            nbefore = errors;
            for (r = 0; r < MAX_ITEMS; r = r + 1) begin
                abs = top + r;
                if (abs < itemcnt) begin
                    col = (abs == sel) ? C_RED : C_WHITE;
                    check_row(r, abs, col, 1'b1);
                end else begin
                    check_row(r, abs, C_WHITE, 1'b0);
                end
            end
            if (errors == nbefore)
                $display("PASS  all %0d item rows pixel-exact (top_item=%0d, item_count=%0d)",
                         MAX_ITEMS, top, itemcnt);
        end
    endtask

    // The size field is right-aligned: the last glyph column (x = 248..255)
    // must always be the 'K' glyph, on every active row.
    task check_size_right_aligned(input integer top, input integer itemcnt);
        integer r, abs, xx, yy, g, bad;
        reg [7:0] fr;
        reg [5:0] fgc;
        begin
            bad = 0;
            g   = 6'd11;                       // 'K'
            for (r = 0; r < MAX_ITEMS; r = r + 1) begin
                abs = top + r;
                if (abs < itemcnt) begin
                    fgc = (abs == sel) ? C_RED : C_WHITE;
                    for (yy = 0; yy < 8; yy = yy + 1) begin
                        fr = font[g*8 + yy];
                        for (xx = 0; xx < 8; xx = xx + 1)
                            if (frame[(item_y(r)+yy)*W + K_X + xx] !==
                                (fr[7-xx] ? fgc : C_BG))
                                bad = bad + 1;
                    end
                end
            end
            check("size right-aligned: 'K' in the last glyph column, every active row",
                  bad == 0);
        end
    endtask

    // Number of pixels of the name area (x 8..143) of `row` that do not match
    // the name of absolute item `abs`; 0 means the row really shows that item.
    function integer name_area_bad(input integer row, input integer abs,
                                   input [5:0] colour);
        integer gc, xx, yy, g, bad;
        reg [7:0] ch;
        reg [7:0] fr;
        reg stop;
        begin
            bad = 0;
            stop = 1'b0;
            for (gc = 1; gc <= 17; gc = gc + 1) begin
                if (gc == 1) begin
                    ch = (abs == sel) ? ">" : " ";
                end else begin
                    ch = stop ? 8'h00 : names[abs*16 + gc - 2];
                    if (ch == 8'h00) stop = 1'b1;
                end
                g = glyph_of(ch);
                for (yy = 0; yy < 8; yy = yy + 1) begin
                    fr = font[g*8 + yy];
                    for (xx = 0; xx < 8; xx = xx + 1)
                        if (frame[(item_y(row)+yy)*W + gc*8 + xx] !==
                            (fr[7-xx] ? colour : C_BG))
                            bad = bad + 1;
                end
            end
            name_area_bad = bad;
        end
    endfunction

    // Compare just the 5-column size field of `row` against the rendering of
    // the given KiB value, in `colour`.  Increments errors on a mismatch.
    task check_size_field(input integer row, input [19:0] kb, input [5:0] colour,
                          input [8*64-1:0] what);
        integer gc, xx, yy, g, bad;
        reg [7:0] ch;
        reg [7:0] fr;
        begin
            build_expected_size(kb);
            bad = 0;
            for (gc = 27; gc <= 31; gc = gc + 1) begin
                ch = exp_sizech[gc - 27];
                g  = glyph_of(ch);
                for (yy = 0; yy < 8; yy = yy + 1) begin
                    fr = font[g*8 + yy];
                    for (xx = 0; xx < 8; xx = xx + 1)
                        if (frame[(item_y(row)+yy)*W + gc*8 + xx] !==
                            (fr[7-xx] ? colour : C_BG))
                            bad = bad + 1;
                end
            end
            if (bad != 0) begin
                $display("FAIL  size field row %0d (%0s, %0d KiB): %0d bad pixels",
                         row, what, kb, bad);
                errors = errors + 1;
            end else begin
                $display("PASS  size field row %0d = '%c%c%c%c%c'  (%0s)",
                         row, exp_sizech[0], exp_sizech[1], exp_sizech[2],
                         exp_sizech[3], exp_sizech[4], what);
            end
        end
    endtask

    // =========================================================================
    // Rendering helper
    // =========================================================================
    integer k;
    integer render_cycles;
    integer done_count;

    // `done` is a single-clock pulse, so count them from the TB side.
    always @(posedge clk)
        if (done) done_count = done_count + 1;

    task wait_done_count(input integer target);
        integer guard;
        begin
            guard = 0;
            while (done_count < target && guard < 400000) begin
                @(posedge clk);
                guard = guard + 1;
            end
        end
    endtask

    task clear_model;
        begin
            for (k = 0; k < NPIX; k = k + 1) begin
                frame[k] = 6'h3F;
                hits[k]  = 0;
            end
            wr_count = 0;
        end
    endtask

    task do_render(input [1:0] st, input [5:0] s, input [7:0] cnt,
                   input [5:0] top);
        begin
            // clear the model before any write can arrive
            clear_model;
            done_count = 0;

            @(posedge clk);
            state        <= st;
            sel          <= s;
            top_item     <= top;
            item_count   <= cnt;
            render_start <= 1'b1;
            @(posedge clk);
            render_start <= 1'b0;

            // count the clocks until the frame is complete
            render_cycles = 0;
            while (done_count < 1 && render_cycles < 100000) begin
                @(posedge clk);
                render_cycles = render_cycles + 1;
            end
        end
    endtask

    // exact-once check, shared by every render
    task check_writes;
        integer missing, dup;
        begin
            missing = 0;
            dup     = 0;
            for (k = 0; k < NPIX; k = k + 1) begin
                if (hits[k] == 0) missing = missing + 1;
                if (hits[k] >  1) dup     = dup + 1;
            end
            if (missing != 0 || dup != 0 || wr_count != NPIX)
                $display("      writes=%0d missing=%0d duplicated=%0d",
                         wr_count, missing, dup);
            check("every framebuffer pixel written exactly once",
                  (missing == 0) && (dup == 0) && (wr_count == NPIX));
        end
    endtask

    // =========================================================================
    // NES 2C02 palette, copied from rtl/video/nes2hdmi_out.sv (NES_PALETTE)
    // =========================================================================
    function [23:0] palette(input [5:0] idx);
        case (idx)
        6'd0:  palette = 24'h545454;  6'd1:  palette = 24'h001e74;
        6'd2:  palette = 24'h081090;  6'd3:  palette = 24'h300088;
        6'd4:  palette = 24'h440064;  6'd5:  palette = 24'h5c0030;
        6'd6:  palette = 24'h540400;  6'd7:  palette = 24'h3c1800;
        6'd8:  palette = 24'h202a00;  6'd9:  palette = 24'h083a00;
        6'd10: palette = 24'h004000;  6'd11: palette = 24'h003c00;
        6'd12: palette = 24'h00323c;  6'd13: palette = 24'h000000;
        6'd14: palette = 24'h000000;  6'd15: palette = 24'h000000;
        6'd16: palette = 24'h989698;  6'd17: palette = 24'h084cc4;
        6'd18: palette = 24'h3032ec;  6'd19: palette = 24'h5c1ee4;
        6'd20: palette = 24'h8814b0;  6'd21: palette = 24'ha01464;
        6'd22: palette = 24'h982220;  6'd23: palette = 24'h783c00;
        6'd24: palette = 24'h545a00;  6'd25: palette = 24'h287200;
        6'd26: palette = 24'h087c00;  6'd27: palette = 24'h007628;
        6'd28: palette = 24'h006678;  6'd29: palette = 24'h000000;
        6'd30: palette = 24'h000000;  6'd31: palette = 24'h000000;
        6'd32: palette = 24'heceeec;  6'd33: palette = 24'h4c9aec;
        6'd34: palette = 24'h787cec;  6'd35: palette = 24'hb062ec;
        6'd36: palette = 24'he454ec;  6'd37: palette = 24'hec58b4;
        6'd38: palette = 24'hec6a64;  6'd39: palette = 24'hd48820;
        6'd40: palette = 24'ha0aa00;  6'd41: palette = 24'h74c400;
        6'd42: palette = 24'h4cd020;  6'd43: palette = 24'h38cc6c;
        6'd44: palette = 24'h38b4cc;  6'd45: palette = 24'h3c3c3c;
        6'd46: palette = 24'h000000;  6'd47: palette = 24'h000000;
        6'd48: palette = 24'heceeec;  6'd49: palette = 24'ha8ccec;
        6'd50: palette = 24'hbcbcec;  6'd51: palette = 24'hd4b2ec;
        6'd52: palette = 24'hecaeec;  6'd53: palette = 24'hecaed4;
        6'd54: palette = 24'hecb4b0;  6'd55: palette = 24'he4c490;
        6'd56: palette = 24'hccd278;  6'd57: palette = 24'hb4de78;
        6'd58: palette = 24'ha8e290;  6'd59: palette = 24'h98e2b4;
        6'd60: palette = 24'ha0d6e4;  6'd61: palette = 24'ha0a2a0;
        6'd62: palette = 24'h000000;  default: palette = 24'h000000;
        endcase
    endfunction

    // binary PPM (P6), one byte per colour component, top row first
    task dump_ppm(input [8*64-1:0] fname);
        integer fd, xx, yy;
        reg [23:0] rgb;
        begin
            fd = $fopen(fname, "wb");
            if (fd == 0) begin
                $display("FAIL  cannot open %0s", fname);
                errors = errors + 1;
            end else begin
                $fwrite(fd, "P6\n%0d %0d\n255\n", W, H);
                for (yy = 0; yy < H; yy = yy + 1)
                    for (xx = 0; xx < W; xx = xx + 1) begin
                        rgb = palette(frame[yy*W + xx]);
                        $fwrite(fd, "%c%c%c", rgb[23:16], rgb[15:8], rgb[7:0]);
                    end
                $fclose(fd);
                $display("INFO  wrote %0s (%0dx%0d, NES 2C02 palette)",
                         fname, W, H);
            end
        end
    endtask

    // =========================================================================
    // Test sequence
    // =========================================================================
    integer n_red;
    reg [5:0] saved_footer [0:8*W-1];
    integer footdiff;

    initial begin
        $display("");
        $display("=== osd_text testbench (MAX_ITEMS=%0d, %0dx%0d) ===", MAX_ITEMS, W, H);
        $display("");

        // reset
        done_count = 0;
        resetn = 1'b0;
        repeat (4) @(posedge clk);
        resetn = 1'b1;
        repeat (2) @(posedge clk);
        check("busy low after reset", busy === 1'b0);

        // ---------------------------------------------------------------------
        // Render 1: normal menu - 8 items, item 2 selected, state 1 (menu)
        // ---------------------------------------------------------------------
        $display("");
        $display("-- render 1: menu, sel=2, top_item=0, item_count=8 --");
        do_render(2'd1, 6'd2, 8'd8, 6'd0);
        check_writes;
        check("render completed in a single frame worth of clocks",
              (render_cycles > 240*256) && (render_cycles < 240*256 + 16*40));
        check("busy low again after done", busy === 1'b0);

        check("background (0,0) is black 0x0F", px(0, 0) === C_BG);
        check("blank band above the title is all black",
              nonbg_rows(0, TITLE_Y) == 0);
        check("title band has white glyphs",
              count_color(TX, TITLE_Y, TX_END, TITLE_Y + 8, 6'h30) > 0);
        check("blank band between title and items is all black",
              nonbg_rows(TITLE_Y + 8, ITEM_Y0) == 0);

        // item bands start at y = ITEM_Y0, PITCH apart
        check("unselected item 0 has white glyphs",
              count_color(TX, item_y(0), TX_END, item_y(0)+8, 6'h30) > 0);
        check("unselected item 0 has white size glyphs",
              count_color(SZ_X0, item_y(0), W, item_y(0)+8, 6'h30) > 0);
        n_red = count_color(TX, item_y(0), TX_END, item_y(0)+8, 6'h16);
        check("unselected item 0 has no red pixels", n_red == 0);
        check("selected item 2 has red pixels",
              count_color(TX, item_y(2), TX_END, item_y(2)+8, 6'h16) > 0);
        check("selected item 2 size is red too",
              count_color(SZ_X0, item_y(2), W, item_y(2)+8, 6'h16) > 0);
        check("selected item band differs from unselected item band",
              diff_bands(item_y(2), item_y(0)) > 0);
        n_red = count_color(TX, item_y(0), TX_END, item_y(2), 6'h16)   // items 0,1
              + count_color(TX, item_y(3), TX_END, item_y(8), 6'h16);  // items 3..7
        check("no red pixels outside the selected item band", n_red == 0);
        check("rows of items 8..15 (beyond item_count) are blank",
              nonbg_rows(item_y(8), item_y(16)) == 0);
        check("footer (state=1) has white glyphs, no red",
              (count_color(TX, FOOT_Y, TX_END, FOOT_Y+8, 6'h30) > 0) &&
              (count_color(TX, FOOT_Y, TX_END, FOOT_Y+8, 6'h16) == 0));
        check("bottom band below the footer is all black",
              nonbg_rows(FOOT_Y + 8, H) == 0);

        // ----- new: size column and pixel-exact rows -------------------------
        check("size text only in glyph columns 27..31; gap x=144..215 is black",
              nonbg_rect(TX_END, item_y(0), SZ_X0, item_y(8)) == 0);
        check("nothing drawn left of the text column in item rows",
              nonbg_rect(0, item_y(0), TX, item_y(8)) == 0);
        check_item_rows(0, 8);
        check_size_right_aligned(0, 8);

        dump_ppm("sim/osd/out_menu.ppm");

        for (k = 0; k < 8*W; k = k + 1)
            saved_footer[k] = frame[FOOT_Y*W + k];

        // ---------------------------------------------------------------------
        // Render 2: state 0 (booting), same list, item 0 selected
        // ---------------------------------------------------------------------
        $display("");
        $display("-- render 2: booting, sel=0, item_count=8 --");
        do_render(2'd0, 6'd0, 8'd8, 6'd0);
        check_writes;
        footdiff = 0;
        for (k = 0; k < 8*W; k = k + 1)
            if (saved_footer[k] !== frame[FOOT_Y*W + k]) footdiff = footdiff + 1;
        check("footer text changes with state", footdiff > 0);
        check("selection moved to item 0 (red)",
              (count_color(TX, item_y(0), TX_END, item_y(0)+8, 6'h16) > 0) &&
              (count_color(TX, item_y(2), TX_END, item_y(2)+8, 6'h16) == 0));
        check_item_rows(0, 8);

        // ---------------------------------------------------------------------
        // Render 3: loading, 3 items, item 1 selected
        // ---------------------------------------------------------------------
        $display("");
        $display("-- render 3: loading, sel=1, item_count=3 --");
        do_render(2'd2, 6'd1, 8'd3, 6'd0);
        check_writes;
        check("only 3 item bands are drawn (items 3..15 blank)",
              nonbg_rows(item_y(3), item_y(16)) == 0);
        check("footer (state=2) has white glyphs",
              count_color(TX, FOOT_Y, TX_END, FOOT_Y+8, 6'h30) > 0);
        check_item_rows(0, 3);

        // ---------------------------------------------------------------------
        // Render 4: error, empty list
        // ---------------------------------------------------------------------
        $display("");
        $display("-- render 4: error, sel=0, item_count=0 --");
        do_render(2'd3, 6'd0, 8'd0, 6'd0);
        check_writes;
        check("empty item list: all item rows are blank",
              nonbg_rows(ITEM_Y0, item_y(16)) == 0);
        check("size columns are blank when item_count == 0",
              nonbg_rect(SZ_X0, ITEM_Y0, W, item_y(16)) == 0);
        check("footer (state=3) is drawn in red",
              count_color(TX, FOOT_Y, TX_END, FOOT_Y+8, 6'h16) > 0);
        check("title still drawn on the error screen",
              count_color(TX, TITLE_Y, TX_END, TITLE_Y+8, 6'h30) > 0);
        dump_ppm("sim/osd/out_error.ppm");

        // ---------------------------------------------------------------------
        // Render 5: sel past the end of the list - nothing highlighted
        // ---------------------------------------------------------------------
        $display("");
        $display("-- render 5: sel=15, item_count=3 --");
        do_render(2'd1, 6'd15, 8'd3, 6'd0);
        check_writes;
        check("no highlighted row when sel >= item_count",
              count_color(TX, ITEM_Y0, TX_END, item_y(16), 6'h16) == 0);
        check("items are still drawn white",
              count_color(TX, ITEM_Y0, TX_END, item_y(8), 6'h30) > 0);
        check_item_rows(0, 3);

        // ---------------------------------------------------------------------
        // Render 6: a render_start pulse that lands mid-frame is latched and
        // served right after the frame in progress, with the newest controls.
        // ---------------------------------------------------------------------
        $display("");
        $display("-- render 6: render_start while busy must not be lost --");
        clear_model;
        done_count = 0;

        @(posedge clk);
        state        <= 2'd1;
        sel          <= 6'd3;
        top_item     <= 6'd0;
        item_count   <= 8'd8;
        render_start <= 1'b1;
        @(posedge clk);
        render_start <= 1'b0;

        repeat (200) @(posedge clk);           // mid-frame now
        check("busy is high while the frame is drawn", busy === 1'b1);

        // second request while busy, with a different selection
        sel          <= 6'd5;
        @(posedge clk);
        render_start <= 1'b1;
        @(posedge clk);
        render_start <= 1'b0;

        wait_done_count(2);
        check("the mid-frame request was served (two frames rendered)",
              done_count >= 2);
        check("busy is low again after both frames", busy === 1'b0);
        check("last frame uses the newest selection (item 5 red)",
              (count_color(TX, item_y(5), TX_END, item_y(5)+8, 6'h16) > 0) &&
              (count_color(TX, item_y(3), TX_END, item_y(3)+8, 6'h16) == 0));

        // both frames drew the whole screen, so every pixel was written twice
        // and the second (complete) frame is what the model ends up holding
        begin : twice_check
            integer miss, wrong;
            miss = 0;
            wrong = 0;
            for (k = 0; k < NPIX; k = k + 1) begin
                if (hits[k] == 0)  miss  = miss + 1;
                if (hits[k] != 2)  wrong = wrong + 1;
            end
            if (miss != 0 || wrong != 0)
                $display("      writes=%0d missing=%0d not-twice=%0d",
                         wr_count, miss, wrong);
            check("both frames wrote every pixel (2 writes per address)",
                  (miss == 0) && (wrong == 0) && (wr_count == 2*NPIX));
        end

        // ---------------------------------------------------------------------
        // Render 7: SCROLLING. top_item=8, item_count=16, sel=9, so row 0 must
        // fetch absolute item 8 and row 7 absolute item 15.  A 4-bit reader
        // index would alias them onto items 0 and 7, which this catches.
        // ---------------------------------------------------------------------
        $display("");
        $display("-- render 7: scrolling, top_item=8, sel=9, item_count=16 --");
        do_render(2'd1, 6'd9, 8'd16, 6'd8);
        check_writes;
        check_item_rows(8, 16);
        check_size_right_aligned(8, 16);
        check("scrolled row 0 really fetches item 8 (not item 0)",
              (name_area_bad(0, 8, C_WHITE) == 0) &&
              (name_area_bad(0, 0, C_WHITE) != 0));
        check("scrolled row 7 really fetches item 15",
              (name_area_bad(7, 15, C_WHITE) == 0) &&
              (name_area_bad(7, 7, C_WHITE) != 0));
        check("scrolled row 1 (sel=9) is drawn in red",
              name_area_bad(1, 9, C_RED) == 0);

        // ---------------------------------------------------------------------
        // Render 8: size format edge cases. Sizes 0, 1, 7, 9, 999, 1000, 1023,
        // 10000 KiB -> "   0K" .. "9999K" (values > 9999 saturate).
        // ---------------------------------------------------------------------
        $display("");
        $display("-- render 8: size formats, top_item=16, item_count=24 --");
        do_render(2'd1, 6'd16, 8'd24, 6'd16);
        check_writes;
        check_item_rows(16, 24);
        check_size_right_aligned(16, 24);
        check_size_field(0, 20'd0,     C_RED,   "0-byte file");
        check_size_field(1, 20'd1,     C_WHITE, "1 KiB");
        check_size_field(2, 20'd7,     C_WHITE, "7 KiB");
        check_size_field(3, 20'd9,     C_WHITE, "9 KiB");
        check_size_field(4, 20'd999,   C_WHITE, "999 KiB");
        check_size_field(5, 20'd1000,  C_WHITE, "1000 KiB");
        check_size_field(6, 20'd1023,  C_WHITE, "1023 KiB");
        check_size_field(7, 20'd10000, C_WHITE, "10000 KiB input saturates at 9999K");

        // ---------------------------------------------------------------------
        // Render 9: names so short that the name fetch ends before the size
        // conversion, i.e. the row start has to wait for size_ready.
        // Row 0 = item 24 named "A", row 1 = item 25 with an empty name.
        // ---------------------------------------------------------------------
        $display("");
        $display("-- render 9: short names, top_item=24, item_count=26 --");
        do_render(2'd1, 6'd24, 8'd26, 6'd24);
        check_writes;
        check_item_rows(24, 26);
        check_size_right_aligned(24, 26);
        check_size_field(0, 20'd256, C_RED,   "1-character name");
        check_size_field(1, 20'd1,   C_WHITE, "empty name");

        // ---------------------------------------------------------------------
        // Summary
        // ---------------------------------------------------------------------
        $display("");
        if (errors == 0) begin
            $display("======================================");
            $display("  ALL CHECKS PASSED");
            $display("======================================");
        end else begin
            $display("======================================");
            $display("  FAILED: %0d check(s)", errors);
            $display("======================================");
        end
        $display("");
        $finish;
    end

endmodule
