// -----------------------------------------------------------------------------
// sd_card_model.v -- behavioural SPI-mode SD card (slave), pin level.
//
// Only the four SD wires are used, there is NO other clock: the model is
// driven entirely by the edges of SD_DCLK, exactly like a real card.  That is
// the point -- it lets you test the driver (rtl/sdcard/) as it will behave on
// the board, including all the framing/edge-alignment mistakes a card would
// punish you for.
//
//   sd_card_top  ──SD_nCS/SD_DCLK/SD_MOSI──▶  this model
//                       ◀──SD_MISO────────
//
// -----------------------------------------------------------------------------
// WHAT IS MODELLED
// -----------------------------------------------------------------------------
// SPI mode 3 only (CPOL = 1, CPHA = 1), MSB first -- what sd_card_top drives.
//   * MISO is launched on the FALLING edge of SD_DCLK and must be sampled by
//     the host on the RISING edge (SD SPI mode 0/3 use the rising edge).
//   * MISO idles HIGH (a real card is pulled up; it drives 0xFF / "busy" when
//     it has nothing to say).
//   * SD_nCS low = selected.  The card forgets everything while nCS is high.
//   * The command/response framing counts 8 DCLK pulses per byte, so the host
//     must clock whole bytes -- sd_card_top always does.
//
// Command support (enough for, and beyond, sd_card_top's init sequence):
//
//   CMD0   GO_IDLE_STATE        R1 = 0x01, resets the card to idle
//   CMD8   SEND_IF_COND         R1 = 0x01 + R7 4-byte echo of the argument
//   CMD55  APP_CMD              R1 = 0x01/0x00, next command is an ACMD
//   ACMD41 SD_SEND_OP_COND      R1 = 0x01 while busy (ACMD41_BUSY times),
//                               then R1 = 0x00 and the card is "ready"
//   CMD16  SET_BLOCKLEN         R1 = 0x00 (block length is always 512 here)
//   CMD17  READ_SINGLE_BLOCK    R1 = 0x00, 0xFF * NAC_BYTES, 0xFE token,
//                               512 data bytes, 16-bit CRC16-CCITT
//   CMD58  READ_OCR             R1 + R3 4-byte OCR (CCS bit = SDHC)
//   CMD24  WRITE_BLOCK          R1 = 0x04 (illegal command): writes are NOT
//                               modelled, this project only reads.
//   other                       R1 = 0x04 (illegal command)
//
// The R1 byte is driven in the byte frame right after the 6 command bytes
// (that is where sd_card_cmd starts polling), the R7/OCR bytes immediately
// after R1, and the data token right after the NAC -- no extra gaps, because
// sd_card_cmd's poll loop consumes exactly one byte per frame.
//
// NOT modelled (deliberately, kept out to stay readable):
//   * real 25 MHz/50 MHz timing, command-to-response latency in ns
//   * data write, multi-block reads, CMD13 status, CMD9 CID (R1=0x04 instead)
//   * CRC *enforcement* on data reads (real cards may check it; the host here
//     discards the 2 CRC bytes, see sd_card_cmd.v S_READ)
//   * more than one command per SD_nCS-low session.  sd_card_top always
//     raises nCS between commands (see its S_CMD_PRE), so this is enough;
//     if you wire this model to another host that keeps nCS low, extend the
//     command framing (search for the start bit on MOSI at frame boundaries).
//
// -----------------------------------------------------------------------------
// CONTENTS OF THE CARD
// -----------------------------------------------------------------------------
// Backed by `mem`, a byte array of MEM_BYTES (default 64 KiB = 128 sectors),
// filled at time 0 with a deterministic pattern so the model is usable
// stand-alone:
//
//     mem[a] = a[7:0] ^ a[15:8] ^ a[23:16] ^ a[31:24]   (see pattern_of())
//
// so every byte of every sector is distinct and every address bit is checked.
// Two ways to replace it:
//
//   1. $readmemh:   +SD_IMAGE=<file.hex>     (raw disk image, one byte per
//                    hex pair / whitespace separated, verilog $readmemh
//                    format -- e.g. produced by xxd -p)
//   2. from the testbench, before/while time runs:
//          u_card.mem[addr] = data;     // hierarchical write
//
// -----------------------------------------------------------------------------
// OBSERVABILITY PORTS (for the testbench; tie off in real use)
// -----------------------------------------------------------------------------
//   cmd_seen[63:0]   one bit per command index received as a plain CMD
//   acmd_seen[63:0]  one bit per command index received as an ACMD (after 55)
//   crc_err          sticky: CMD0/CMD8 arrived with a wrong CRC7 (or the start
//                    /end bits were wrong) -- catches mis-framing instantly
//   proto_err        sticky: a command byte had start bit != 0
//   blocks_read      number of 512-byte blocks served (CMD17 completed)
//   n_acmd41         how many ACMD41s were received (2+ means the driver
//                    retried after a "busy" answer)
//
// -----------------------------------------------------------------------------
// PARAMETERS
// -----------------------------------------------------------------------------
//   MEM_BYTES    backing store size in bytes, power of two, multiple of 512
//   ACMD41_BUSY  how many ACMD41s answer R1 = 0x01 ("busy") before the card
//                becomes ready (0 = ready on the first ACMD41).  A real card
//                can need hundreds of these while it finishes its internal
//                power-up; each one costs the driver 16 SPI bytes because it
//                aborts the poll on any R1 that is not 0x00.
//   NAC_BYTES    number of 0xFF bytes between R1 and the 0xFE data token
//   SDHC         1 = block addressing (CCS = 1, CMD17 argument is a block
//                number -- what sd_card_top passes through for SDHC cards)
//                0 = byte addressing (CCS = 0, old SDSC cards)
//   OCR          the 32-bit OCR value reported by CMD58
//   VERBOSE      print every decoded command (also +SD_VERBOSE=<n>)
//   LOAD_IMAGE   set to 0 to ignore +SD_IMAGE for this instance (useful when a
//                second, smaller instance shares the same plusarg)
// -----------------------------------------------------------------------------
`timescale 1ns / 1ps

module sd_card_model #(
    parameter integer MEM_BYTES   = 65536,
    parameter integer ACMD41_BUSY = 0,
    parameter integer NAC_BYTES   = 2,
    parameter integer SDHC        = 1,
    parameter [31:0]  OCR         = 32'hC0FF8000,
    parameter integer VERBOSE     = 0,
    parameter integer LOAD_IMAGE  = 1
) (
    input  wire        sd_ncs,        // card select, active low
    input  wire        sd_dclk,       // SPI clock, idles HIGH (CPOL = 1)
    input  wire        sd_mosi,       // host -> card
    output wire        sd_miso,       // card -> host
    input  wire        card_present,  // 0 = no card: MISO stuck high, no replies
    output reg  [63:0] cmd_seen,
    output reg  [63:0] acmd_seen,
    output reg         crc_err,
    output reg         proto_err,
    output reg  [31:0] blocks_read,
    output reg  [15:0] n_acmd41
);

    // ------------------------------------------------------------------
    // card contents
    // ------------------------------------------------------------------
    localparam integer MEM_MASK = MEM_BYTES - 1;   // MEM_BYTES is a power of 2

    reg [7:0] mem [0:MEM_BYTES-1];

    // Default contents: every byte unique-ish and a function of the address,
    // so a wrong address / swapped byte / off-by-one shows up immediately.
    function [7:0] pattern_of;
        input integer a;
        begin
            pattern_of = a[7:0] ^ a[15:8] ^ a[23:16] ^ a[31:24];
        end
    endfunction

    integer mi;
    reg [8*256-1:0] image_file;
    initial begin
        for (mi = 0; mi < MEM_BYTES; mi = mi + 1)
            mem[mi] = pattern_of(mi);
        if ((LOAD_IMAGE != 0) && $value$plusargs("SD_IMAGE=%s", image_file)) begin
            $readmemh(image_file, mem);
            $display("[sd_card_model] loaded card image '%0s' (%0d B backing store)",
                     image_file, MEM_BYTES);
        end
    end

    // ------------------------------------------------------------------
    // response program: one SPI byte frame per step
    // ------------------------------------------------------------------
    localparam [7:0] BUSY_N   = ACMD41_BUSY[7:0];             // sized copies
    localparam [9:0] NAC_LAST = (NAC_BYTES > 0) ? NAC_BYTES[9:0] - 10'd1 : 10'd0;

    localparam [3:0] P_CMD   = 4'd0,  // 0xFF while the 6 command bytes arrive
                     P_R1    = 4'd1,  // the R1 response byte
                     P_ECHO  = 4'd2,  // R7 echo of the command argument (CMD8)
                     P_OCR   = 4'd3,  // 4 OCR bytes (CMD58)
                     P_NAC   = 4'd4,  // 0xFF filler before the data token
                     P_TOKEN = 4'd5,  // 0xFE start-of-data token
                     P_DATA  = 4'd6,  // 512 data bytes
                     P_CRC   = 4'd7,  // 2 CRC16 bytes
                     P_DONE  = 4'd8;  // 0xFF until nCS goes high again

    reg [3:0]  pstate;      // which response byte is being transmitted now
    reg [3:0]  after_r1;    // program state to enter once the R1 byte is out
    reg [9:0]  pidx;        // position inside the current program state
    reg [2:0]  frm;         // index of the command byte being received (0..5)
    reg [39:0] cmd_sh;      // command bytes 0..4, shifted in
    reg [31:0] arg_q;       // latched command argument (for the R7 echo)
    reg [31:0] blk_q;       // latched CMD17 argument (block address)
    reg [15:0] crc16_q;     // CRC16 of the block being read
    reg [7:0]  r1_byte;     // R1 for the command currently being answered
    reg        card_ready;  // past ACMD41 (transfer state)
    reg        app_cmd;     // the previous command was CMD55
    reg [7:0]  acmd41_cnt;  // how many ACMD41s answered "busy"

    // ------------------------------------------------------------------
    // receive / transmit framing
    // ------------------------------------------------------------------
    reg [2:0]  rx_bit;      // rising edges seen inside the current byte
    reg [6:0]  rx_sh;       // shift-in register (last 7 bits), MSB first
    reg [2:0]  tx_bit;      // falling edges inside the current byte
    reg [7:0]  tx_sh;       // shift-out register
    reg        miso_q;      // what the card is driving on MISO

    reg [7:0]  verbose;

    // byte the card puts on MISO during the current frame -----------------
    wire [31:0] blk_byte = (SDHC != 0) ? (blk_q << 9) : (blk_q & 32'hFFFF_FE00);
    // The mask makes this a modulo MEM_BYTES (power of two) wrap, so a block
    // number past the end of the backing store wraps instead of falling off.
    // verilator lint_off UNUSEDSIGNAL
    wire [31:0] mem_idx = (blk_byte + {22'd0, pidx}) & MEM_MASK;
    // verilator lint_on UNUSEDSIGNAL

    // ------------------------------------------------------------------
    // PORT PATCH (simulation only, NO behaviour change):
    // the data-byte memory read is hoisted out of the combinational
    // `always @(*) case (pstate)` below into a continuous assignment.
    // iverilog 13 takes >5 minutes to elaborate a 1 MiB memory that is read
    // with a variable index *inside* an always block (it is instant when the
    // read is a continuous assignment).  The `mem[mem_idx]` expression, the
    // index masking and the wired-OR of the case are unchanged, so the value
    // driven on MISO is bit-identical to the original model.  Everything else
    // in this file is a verbatim copy of sim/sdcard/sd_card_model.v.
    // ------------------------------------------------------------------
    wire [7:0] mem_byte = mem[mem_idx];

    reg [7:0] tx_cur;
    always @(*) begin
        case (pstate)
            P_R1:    tx_cur = r1_byte;
            P_ECHO:  case (pidx[1:0])
                         2'd0:    tx_cur = arg_q[31:24];
                         2'd1:    tx_cur = arg_q[23:16];
                         2'd2:    tx_cur = arg_q[15:8];
                         default: tx_cur = arg_q[7:0];
                     endcase
            P_OCR:   case (pidx[1:0])
                         2'd0:    tx_cur = OCR[31:24];
                         2'd1:    tx_cur = OCR[23:16];
                         2'd2:    tx_cur = OCR[15:8];
                         default: tx_cur = OCR[7:0];
                     endcase
            P_TOKEN: tx_cur = 8'hFE;
            P_DATA:  tx_cur = mem_byte;
            P_CRC:   tx_cur = (pidx[0] == 1'b0) ? crc16_q[15:8] : crc16_q[7:0];
            default: tx_cur = 8'hFF;          // P_CMD/P_NAC/P_DONE: idle bus
        endcase
    end

    // MISO is driven only while selected; otherwise the pull-up wins.
    assign sd_miso = card_present ? (sd_ncs ? 1'b1 : miso_q) : 1'b1;

    // ------------------------------------------------------------------
    // helpers
    // ------------------------------------------------------------------
    // CRC7 over the 40 command bits, x^7 + x^3 + 1, MSB first.
    // Cross-checked against the two constants sd_card_top emits:
    //   CMD0 40'h40_00000000 -> 7'h4A  (transmitted byte 0x95)
    //   CMD8 40'h48_000001AA -> 7'h43  (transmitted byte 0x87)
    function [6:0] crc7_40;
        input [39:0] d;
        integer k;
        reg [6:0] c;
        begin
            c = 7'd0;
            for (k = 39; k >= 0; k = k - 1)
                c = {c[5:0], 1'b0} ^ ((c[6] ^ d[k]) ? 7'h09 : 7'h00);
            crc7_40 = c;
        end
    endfunction

    // CRC16-CCITT (x^16 + x^12 + x^5 + 1, init 0) over one 512-byte block.
    task calc_crc16;
        input [31:0] base;
        integer k, b;
        reg [15:0] c;
        reg [7:0]  d;
        begin
            c = 16'h0000;
            for (k = 0; k < 512; k = k + 1) begin
                d = mem[(base + k) & MEM_MASK];
                for (b = 0; b < 8; b = b + 1) begin
                    if ((c[15] ^ d[7]) == 1'b1) c = {c[14:0], 1'b0} ^ 16'h1021;
                    else                         c = {c[14:0], 1'b0};
                    d = {d[6:0], 1'b0};
                end
            end
            crc16_q = c;
        end
    endtask

    // One SPI byte frame has just completed (8 rising edges).  `rb` is the
    // byte the host sent; advance the response program accordingly.
    task frame_done;
        input [7:0] rb;
        reg [47:0] full;     // the whole 48-bit command, once it is complete
        reg [5:0]  cidx;
        begin
            case (pstate)

            P_CMD: begin
                if (frm != 3'd5) begin
                    // still collecting the command
                    cmd_sh <= {cmd_sh[31:0], rb};
                    frm    <= frm + 3'd1;
                end else begin
                    full = {cmd_sh[39:0], rb};
                    frm  <= 3'd0;
                    pstate <= P_R1;
                    pidx   <= 10'd0;
                    cidx    = full[45:40];
                    arg_q  <= full[39:8];

                    if (verbose != 8'd0)
                        $display("[sd_card_model %0t] CMD%0d arg=%08h crc=%02h %s",
                                 $realtime, cidx, full[39:8], full[7:0],
                                 app_cmd ? "(ACMD)" : "");

                    // framing / CRC sanity (SD only *requires* a valid CRC on
                    // CMD0 and CMD8, so only those are flagged)
                    if (full[47] !== 1'b0) proto_err <= 1'b1;
                    if ((cidx == 6'd0 || cidx == 6'd8) &&
                        (full[7] !== 1'b1 || full[7:1] !== crc7_40(full[47:8]))) begin
                        crc_err <= 1'b1;
                        if (verbose != 8'd0)
                            $display("[sd_card_model] !! CRC7 error on CMD%0d", cidx);
                    end

                    cmd_seen[cidx]  <= 1'b1;
                    if (app_cmd) acmd_seen[cidx] <= 1'b1;

                    // ---------------- command dispatch ----------------
                    case (cidx)
                    6'd0: begin                              // GO_IDLE_STATE
                        card_ready <= 1'b0;
                        acmd41_cnt <= 8'd0;
                        app_cmd    <= 1'b0;
                        r1_byte    <= 8'h01;
                        after_r1   <= P_DONE;
                    end
                    6'd8: begin                              // SEND_IF_COND
                        app_cmd <= 1'b0;
                        if (card_ready) begin                // only legal in idle
                            r1_byte  <= 8'h04;
                            after_r1 <= P_DONE;
                        end else begin
                            r1_byte  <= 8'h01;
                            after_r1 <= P_ECHO;              // R7 = R1 + echo
                        end
                    end
                    6'd55: begin                             // APP_CMD
                        r1_byte  <= card_ready ? 8'h00 : 8'h01;
                        app_cmd  <= 1'b1;
                        after_r1 <= P_DONE;
                    end
                    6'd41: begin                             // (A)SD_SEND_OP_COND
                        app_cmd   <= 1'b0;
                        n_acmd41  <= n_acmd41 + 16'd1;
                        if (!app_cmd) begin                  // CMD41, not ACMD41
                            r1_byte  <= 8'h04;
                            after_r1 <= P_DONE;
                        // The two lines below are a false "constant comparison"
                        // for the default ACMD41_BUSY = 0 (busy never happens);
                        // with ACMD41_BUSY > 0 it is real logic.
                        // verilator lint_off UNSIGNED
                        end else if (!card_ready && (acmd41_cnt < BUSY_N)) begin
                        // verilator lint_on UNSIGNED
                            acmd41_cnt <= acmd41_cnt + 8'd1;
                            r1_byte    <= 8'h01;             // still busy
                            after_r1   <= P_DONE;
                        end else begin
                            card_ready <= 1'b1;
                            r1_byte    <= 8'h00;             // ready
                            after_r1   <= P_DONE;
                        end
                    end
                    6'd58: begin                             // READ_OCR
                        r1_byte  <= card_ready ? 8'h00 : 8'h01;
                        after_r1 <= P_OCR;                   // R3 = R1 + OCR
                        app_cmd  <= 1'b0;
                    end
                    6'd16: begin                             // SET_BLOCKLEN
                        r1_byte  <= card_ready ? 8'h00 : 8'h01;
                        after_r1 <= P_DONE;
                        app_cmd  <= 1'b0;
                    end
                    6'd17: begin                             // READ_SINGLE_BLOCK
                        app_cmd <= 1'b0;
                        if (!card_ready) begin
                            r1_byte  <= 8'h01;
                            after_r1 <= P_DONE;
                        end else begin
                            r1_byte  <= 8'h00;
                            blk_q    <= full[39:8];
                            calc_crc16((SDHC != 0) ? (full[39:8] << 9)
                                                   : (full[39:8] & 32'hFFFF_FE00));
                            after_r1 <= (NAC_BYTES == 0) ? P_TOKEN : P_NAC;
                        end
                    end
                    6'd24: begin                             // WRITE_BLOCK
                        r1_byte  <= 8'h04;                   // not modelled
                        after_r1 <= P_DONE;
                        app_cmd  <= 1'b0;
                        if (verbose != 8'd0)
                            $display("[sd_card_model] CMD24 write not modelled");
                    end
                    default: begin                           // illegal command
                        r1_byte  <= 8'h04;
                        after_r1 <= P_DONE;
                        app_cmd  <= 1'b0;
                    end
                    endcase
                end
            end

            P_R1: begin
                pstate <= after_r1;
                pidx   <= 10'd0;
            end

            P_ECHO, P_OCR: begin
                if (pidx[1:0] == 2'd3) begin
                    pstate <= P_DONE;
                    pidx   <= 10'd0;
                end else begin
                    pidx <= pidx + 10'd1;
                end
            end

            P_NAC: begin
                if (pidx >= NAC_LAST) begin
                    pstate <= P_TOKEN;
                    pidx   <= 10'd0;
                end else begin
                    pidx <= pidx + 10'd1;
                end
            end

            P_TOKEN: begin
                pstate <= P_DATA;
                pidx   <= 10'd0;
            end

            P_DATA: begin
                if (pidx == 10'd511) begin
                    blocks_read <= blocks_read + 32'd1;
                    pstate      <= P_CRC;
                    pidx        <= 10'd0;
                end else begin
                    pidx <= pidx + 10'd1;
                end
            end

            P_CRC: begin
                if (pidx[0] == 1'b1) begin
                    pstate <= P_DONE;
                    pidx   <= 10'd0;
                end else begin
                    pidx <= pidx + 10'd1;
                end
            end

            default: ;   // P_DONE: keep answering 0xFF
            endcase
        end
    endtask

    // ------------------------------------------------------------------
    // host -> card: sample MOSI on the rising edge of DCLK
    // ------------------------------------------------------------------
    always @(posedge sd_dclk) begin
        if (sd_ncs) begin
            // Deselected: abort the byte framing and the response program.
            // NB: do NOT touch app_cmd / card_ready here.  A real card keeps
            // its state (and the "next command is an ACMD" latch) across a
            // nCS pulse; sd_card_top raises nCS for the 0xFF preamble byte
            // between CMD55 and ACMD41, so clearing them would break init.
            rx_bit  <= 3'd0;
            rx_sh   <= 7'h7F;
            frm     <= 3'd0;
            pstate  <= P_CMD;
            pidx    <= 10'd0;
        end else begin
            rx_sh <= {rx_sh[5:0], sd_mosi};
            if (rx_bit != 3'd7) begin
                rx_bit <= rx_bit + 3'd1;
            end else begin
                rx_bit <= 3'd0;
                frame_done({rx_sh[6:0], sd_mosi});
            end
        end
    end

    // ------------------------------------------------------------------
    // card -> host: launch MISO on the falling edge of DCLK
    // ------------------------------------------------------------------
    always @(negedge sd_dclk) begin
        if (sd_ncs) begin
            tx_bit <= 3'd0;
            tx_sh  <= 8'hFF;
            miso_q <= 1'b1;
        end else if (tx_bit == 3'd0) begin
            miso_q <= tx_cur[7];              // first bit of the new byte
            tx_sh  <= {tx_cur[6:0], 1'b1};
            tx_bit <= 3'd1;
        end else begin
            miso_q <= tx_sh[7];
            tx_sh  <= {tx_sh[6:0], 1'b1};
            tx_bit <= tx_bit + 3'd1;          // wraps 7 -> 0
        end
    end

    // ------------------------------------------------------------------
    // initial state (this model has no reset pin, only pin activity)
    // ------------------------------------------------------------------
    initial begin
        pstate     = P_CMD;
        after_r1   = P_DONE;
        pidx       = 10'd0;
        frm        = 3'd0;
        cmd_sh     = 40'h0;
        arg_q      = 32'h0;
        blk_q      = 32'h0;
        crc16_q    = 16'h0000;
        r1_byte    = 8'hFF;
        card_ready = 1'b0;
        app_cmd    = 1'b0;
        acmd41_cnt = 8'd0;
        rx_bit     = 3'd0;
        rx_sh      = 7'h7F;
        tx_bit     = 3'd0;
        tx_sh      = 8'hFF;
        miso_q     = 1'b1;
        cmd_seen   = 64'h0;
        acmd_seen  = 64'h0;
        crc_err    = 1'b0;
        proto_err  = 1'b0;
        blocks_read = 32'd0;
        n_acmd41    = 16'd0;
        verbose    = VERBOSE[7:0];
        if ($value$plusargs("SD_VERBOSE=%d", verbose))
            $display("[sd_card_model] verbose=%0d", verbose);
    end

endmodule
