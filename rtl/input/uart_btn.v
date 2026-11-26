// -----------------------------------------------------------------------------
// uart_btn - gamepad/keyboard input bridge receiver.
//
// The FPGA has no USB host, so a small MCU (ESP32-S3 / RP2040 / ...) does the USB
// or Bluetooth work and forwards a compact button state over one 3.3 V UART line.
// Using a plain UART keeps the FPGA side tiny and, more importantly, makes the
// bridge MCU replaceable: any board that can emit this frame works unchanged.
//
// Wire protocol (4 bytes, 8N1, default 115200):
//
//     byte 0   0xA5                        header
//     byte 1   buttons[7:0]
//     byte 2   {4'b0000, buttons[11:8]}
//     byte 3   byte1 ^ byte2 ^ 0x5A        checksum
//
// `buttons` is the same active-high 12-bit SNES-order vector pad_input.v produces,
// so the top level just ORs the two sources together:
//
//     [0] B  [1] Y  [2] SELECT  [3] START  [4] UP  [5] DOWN
//     [6] LEFT  [7] RIGHT  [8] A  [9] X  [10] L  [11] R
//
// The bridge is expected to repeat the frame periodically (~60-120 Hz).  If no
// valid frame arrives for LINK_TIMEOUT_MS all buttons are released, so unplugging
// the cable can never leave a key stuck down.
//
// The baud generator is a fractional accumulator (BAUD added per clock, wraps at
// CLK_HZ), so it is exact for any CLK_HZ/BAUD pair, not just integer ratios.
// -----------------------------------------------------------------------------
`timescale 1ns / 1ps

module uart_btn #(
    parameter integer CLK_HZ          = 21_493_900,
    parameter integer BAUD            = 115_200,
    parameter integer LINK_TIMEOUT_MS = 250
) (
    input  wire        clk,
    input  wire        resetn,
    input  wire        rx,       // UART RX from the bridge MCU (idle high)
    output reg  [11:0] btns,     // active high, 1 = pressed
    output reg         link_ok   // 1 while frames are arriving
);

    // ---- synchronise the async RX line ------------------------------------
    reg rx_m, rx_s;
    always @(posedge clk) begin
        rx_m <= rx;
        rx_s <= rx_m;
    end

    // ---- fractional baud tick generator -----------------------------------
    // One tick per received bit.
    reg  [31:0] baud_acc;
    wire        baud_wrap = (baud_acc + BAUD) >= CLK_HZ;

    // ---- UART receiver ----------------------------------------------------
    localparam [1:0] U_IDLE = 2'd0, U_START = 2'd1, U_DATA = 2'd2, U_STOP = 2'd3;

    reg [1:0]  ustate;
    reg [2:0]  ubit;
    reg [7:0]  ushift;
    reg        byte_stb;
    reg [7:0]  byte_out;

    always @(posedge clk) begin
        if (!resetn) begin
            baud_acc <= 32'd0;
            ustate   <= U_IDLE;
            ubit     <= 3'd0;
            ushift   <= 8'd0;
            byte_stb <= 1'b0;
            byte_out <= 8'd0;
        end else begin
            byte_stb <= 1'b0;

            case (ustate)
                U_IDLE: begin
                    baud_acc <= 32'd0;
                    if (!rx_s) begin
                        // start edge: aim for the middle of the start bit
                        baud_acc <= CLK_HZ / 2;
                        ustate   <= U_START;
                    end
                end

                U_START: begin
                    baud_acc <= baud_wrap ? (baud_acc + BAUD - CLK_HZ)
                                          : (baud_acc + BAUD);
                    if (baud_wrap) begin
                        // re-check: a glitch must not be taken for a start bit
                        ustate <= rx_s ? U_IDLE : U_DATA;
                        ubit   <= 3'd0;
                    end
                end

                U_DATA: begin
                    baud_acc <= baud_wrap ? (baud_acc + BAUD - CLK_HZ)
                                          : (baud_acc + BAUD);
                    if (baud_wrap) begin
                        ushift <= {rx_s, ushift[7:1]};   // LSB first
                        if (ubit == 3'd7) ustate <= U_STOP;
                        else              ubit   <= ubit + 3'd1;
                    end
                end

                U_STOP: begin
                    baud_acc <= baud_wrap ? (baud_acc + BAUD - CLK_HZ)
                                          : (baud_acc + BAUD);
                    if (baud_wrap) begin
                        // only accept a byte whose stop bit is really high
                        if (rx_s) begin
                            byte_out <= ushift;
                            byte_stb <= 1'b1;
                        end
                        ustate <= U_IDLE;
                    end
                end

                default: ustate <= U_IDLE;
            endcase
        end
    end

    // ---- frame parser -----------------------------------------------------
    localparam [1:0] F_HDR = 2'd0, F_LO = 2'd1, F_HI = 2'd2, F_CHK = 2'd3;

    reg [1:0] fstate;
    reg [7:0] f_lo, f_hi;

    wire [7:0] chk_expect = f_lo ^ f_hi ^ 8'h5A;

    // ---- link timeout -----------------------------------------------------
    // 1 ms tick, then a millisecond counter.
    localparam integer CLK_PER_MS = CLK_HZ / 1000;
    reg [31:0] ms_div;
    wire       ms_tick = (ms_div >= CLK_PER_MS - 1);

    reg [15:0] ms_since_good;

    always @(posedge clk) begin
        if (!resetn) begin
            fstate        <= F_HDR;
            f_lo          <= 8'd0;
            f_hi          <= 8'd0;
            btns          <= 12'd0;
            link_ok       <= 1'b0;
            ms_div        <= 32'd0;
            ms_since_good <= 16'hFFFF;
        end else begin
            // ---- millisecond timebase ------------------------------------
            if (ms_tick) ms_div <= 32'd0;
            else         ms_div <= ms_div + 32'd1;

            if (ms_tick && ms_since_good != 16'hFFFF)
                ms_since_good <= ms_since_good + 16'd1;

            // ---- frame state machine -------------------------------------
            if (byte_stb) begin
                case (fstate)
                    F_HDR: fstate <= (byte_out == 8'hA5) ? F_LO : F_HDR;
                    F_LO:  begin f_lo <= byte_out; fstate <= F_HI;  end
                    F_HI:  begin f_hi <= byte_out; fstate <= F_CHK; end
                    F_CHK: begin
                        if (byte_out == chk_expect) begin
                            btns          <= {4'b0000, f_hi[3:0], f_lo};
                            link_ok       <= 1'b1;
                            ms_since_good <= 16'd0;
                        end
                        fstate <= F_HDR;
                    end
                endcase
            end

            // ---- release everything if the bridge goes quiet --------------
            if (ms_tick && ms_since_good >= LINK_TIMEOUT_MS) begin
                btns    <= 12'd0;
                link_ok <= 1'b0;
            end
        end
    end

endmodule
