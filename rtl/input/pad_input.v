`timescale 1ns / 1ps
`default_nettype none
// =============================================================================
// pad_input.v -- SNES gamepad (or on-board keys) -> NES-style button vector
// =============================================================================
//
// Reads a stock SNES controller through its 3-wire serial interface
// (LATCH, CLK, DATA) and produces a 12-bit active-high "1 = pressed" button
// vector in SNES order, i.e. exactly the layout that the nestang NES core's
// controller_snes.v produces:
//
//     btns[11] = R      btns[10] = L      btns[9] = X       btns[8] = A
//     btns[7]  = RIGHT  btns[6]  = LEFT   btns[5] = DOWN    btns[4] = UP
//     btns[3]  = START  btns[2]  = SELECT btns[1] = Y       btns[0] = B
//
// Because btns is bit-identical to controller_snes's `buttons` output it can
// be OR-ed straight into the core's `joy1`/`joy2` wires (see the NES mapping
// section below and rtl/input/README.md).
//
// -----------------------------------------------------------------------------
// SNES serial protocol (see also the reference controller_snes.v and
// https://gamefaqs.gamespot.com/snes/916396-super-nintendo/faqs/5395)
// -----------------------------------------------------------------------------
//   * LATCH (pin 3) is pulsed high for 12 us; the pad latches its buttons.
//   * 6 us after LATCH falls, 16 CLK pulses of 12 us period (6 us high,
//     6 us low) are sent.  The pad shifts out one bit on every rising edge of
//     CLK and the host samples DATA on every falling edge.
//   * Bit order (1 = released, 0 = pressed, the line is open-drain with a
//     pull-up): B, Y, Select, Start, Up, Down, Left, Right, A, X, L, R and
//     four trailing 1s.
//
//   CLK  ___|       |           | ...          |______________________
//   LAT  __| 12us  |__________________________________________________
//   DATA xxxxxxxxxxxxxxxxxx<B><Y><Sel><St><Up><Dn><Lt><Rt><A><X><L><R><1><1><1><1>
//                              ^ sample points are the CLK falling edges
//
// -----------------------------------------------------------------------------
// NES mapping (what the NES core actually consumes)
// -----------------------------------------------------------------------------
// The nestang NES core (ref/nestang/src/nes.v) takes a 3-bit joypad_out and
// 2-bit joypad_clock: writing 1 to $4016 loads an 8-bit shift register
// (nestang_top.sv "Joypad handling"), and every read of $4016/$4017 shifts it
// right, feeding bit 0 to the CPU as the next button.  The CPU therefore sees
// the bits in NES order:
//
//     $4016 read #1 -> bit0 = B
//     read #2       -> bit1 = A
//     read #3       -> bit2 = Select
//     read #4       -> bit3 = Start
//     read #5       -> bit4 = Up
//     read #6       -> bit5 = Down
//     read #7       -> bit6 = Left
//     read #8       -> bit7 = Right
//
// so the glue in a top-level is
//
//     wire [11:0] joy1 = btns;                    // this module
//     joypad_bits <= {joy1[7:2], joy1[8], joy1[0]};   // bit0..7 = NES order
//
// where joy1[7:2] = {Right,Left,Down,Up,Start,Select}, joy1[8] = A and
// joy1[0] = B.  NOTE: nestang_top.sv itself writes
// `{joy1[7:2], joy1[1] | auto_b, joy1[0] | auto_a}` -- it puts SNES Y
// (joy1[1]) in the NES A slot and uses SNES A/X only as autofire triggers.
// That is a property of the reference top, not of this module; if you keep
// the reference line unchanged, SNES Y behaves as NES A and SNES A does not
// reach the NES core (except through autofire).  If you use the line above
// instead, SNES A is NES A and SNES Y is unused.  See README.md for the full
// table of both variants.
//
// -----------------------------------------------------------------------------
// Parameters / options
// -----------------------------------------------------------------------------
//   CLK_HZ    : clk frequency in Hz, used only to derive the protocol timing
//               (6 us half bit period and 12 us LATCH pulse).  No clock
//               divider logic depends on the exact value beyond that.
//   LATCH_DIV : number of clk cycles between two LATCH pulses.  It is clamped
//               to at least one full frame (LATCH + 16 bits + a small gap,
//               ~230 us at 21.477 MHz) so an accidentally small value cannot
//               truncate a scan.  The default 21477 gives ~1 kHz at
//               21.477 MHz, i.e. a fresh button state every millisecond.
//               (The brief's example value of 2_200_000 is 2.2 million clocks
//               -- that is ~9.8 Hz at 21.477 MHz, not ~1 kHz; it still works,
//               it just refreshes 100x slower.  Any value >= one frame is
//               legal.)
//
//   PAD_OK_STRICT   : pad-presence test (default 0, see below).
//   KEY_FALLBACK_ALWAYS : when 1, on-board keys are OR-ed into btns even while
//               a pad is answering (default 0).
//   KEY0_BTN..KEY3_BTN  : which btns bit each on-board key drives when the
//               fallback is active (default START, SELECT, B, A -> menus work
//               without a pad).
//
// -----------------------------------------------------------------------------
// pad_ok / key fallback
// -----------------------------------------------------------------------------
// A connected SNES pad always returns 1s for the four trailing padding bits
// (bits 13..16).  A missing / stuck-low DATA line returns 0s, and a noisy
// floating line returns something random.  So:
//
//     PAD_OK_STRICT = 0 (default): pad_ok = (padding nibble == 4'hF)
//     PAD_OK_STRICT = 1          : pad_ok = (padding nibble == 4'hF) && first
//                                  received bit == 1
//
// The literal "first bit must be 1" test from the brief is available as
// PAD_OK_STRICT=1, but it is NOT the default: the first bit of an SNES frame
// is the B button, so with that test pad_ok drops out whenever B is held and
// the module would switch to the key fallback in the middle of a game.
//
// Limitation (inherent to a one-wire interface): a DATA line that is left
// floating and pulled HIGH looks like a SNES pad with no buttons pressed, so
// pad_ok reads 1 and the fallback keys stay disabled.  If the board has no
// pad attached, either fit a pull-DOWN, or set KEY_FALLBACK_ALWAYS = 1, or
// leave this module out.
//
// Reset is synchronous, active low.  Every register has a defined reset value
// (no X propagation out of reset).
// =============================================================================

module pad_input #(
    parameter integer CLK_HZ    = 21477000,  // clk frequency [Hz]
    parameter integer LATCH_DIV = 21477      // clk cycles between LATCH pulses
)(
    input  wire        clk,        // ~21.477 MHz system clock
    input  wire        resetn,     // synchronous active-low reset
    // ---- physical SNES pad (3.3 V LVCMOS33 on the 2x34 header) ----
    output reg         pad_latch,  // SNES LATCH (pad pin 3), idle low
    output reg         pad_clk,    // SNES CLK   (pad pin 2), idle high
    input  wire        pad_data,   // SNES DATA  (pad pin 4), open-drain w/ pull-up
    // ---- fallback: 4 on-board keys, active LOW (press = 0) ----
    input  wire [3:0]  key,
    // ---- SNES-order button vector, active HIGH (1 = pressed) ----
    output reg  [11:0] btns,
    output wire        pad_ok      // 1 = a pad answered plausibly
);

    // ------------------------------------------------------------------
    // timing derived from CLK_HZ
    // ------------------------------------------------------------------
    // Half a bit period is 6 us and the LATCH pulse is 12 us (SNES spec).
    localparam integer CLKS_PER_US    = (CLK_HZ >= 1000000) ? (CLK_HZ / 1000000)
                                                             : 1;
    localparam integer HALF_BIT_CLKS  = CLKS_PER_US * 6;    // 6 us
    localparam integer LATCH_LEN_CLKS = CLKS_PER_US * 12;   // 12 us
    // One full scan: latch + 16 bits (2 half periods each) + ~24 us gap.
    localparam integer FRAME_CLKS     = LATCH_LEN_CLKS + (32 * HALF_BIT_CLKS)
                                      + (4 * HALF_BIT_CLKS);
    // Never latch again before the previous frame is over.
    localparam integer LATCH_CLKS     = (LATCH_DIV < FRAME_CLKS) ? FRAME_CLKS
                                                                 : LATCH_DIV;

    // ------------------------------------------------------------------
    // options
    // ------------------------------------------------------------------
    // pad presence test; see the header comment for the trade-off.
    localparam PAD_OK_STRICT        = 1'b0;
    // OR the on-board keys into btns even when a pad is present.
    localparam KEY_FALLBACK_ALWAYS  = 1'b0;
    // on-board key -> btns bit map used by the fallback (2 = SELECT,
    // 3 = START, 0 = B, 8 = A).  Edit these to taste.
    localparam [3:0] KEY0_BTN = 4'd3;   // key[0] -> START
    localparam [3:0] KEY1_BTN = 4'd2;   // key[1] -> SELECT
    localparam [3:0] KEY2_BTN = 4'd0;   // key[2] -> B
    localparam [3:0] KEY3_BTN = 4'd8;   // key[3] -> A

    // ------------------------------------------------------------------
    // state machine
    // ------------------------------------------------------------------
    localparam [1:0] S_WAIT  = 2'd0,   // idle, waiting for the next scan
                     S_LATCH = 2'd1,   // 12 us LATCH pulse high
                     S_HI    = 2'd2,   // CLK high, 6 us
                     S_LO    = 2'd3;   // CLK low, 6 us (data sampled at the fall)

    reg [1:0]  state;
    reg [31:0] cnt;        // period counter for the current state
    reg [3:0]  bitcnt;     // number of bits already sampled (0..15)
    reg [15:0] shift;      // received frame; first bit ends up in shift[0]
    reg        pad_ok_r;

    // 2-FF synchronisers (pad_data and the asynchronous keys)
    reg        pad_data_meta;
    reg        pad_data_sync;
    reg [3:0]  key_meta;
    reg [3:0]  key_sync;

    // ------------------------------------------------------------------
    // synchronisers
    // ------------------------------------------------------------------
    always @(posedge clk) begin
        if (!resetn) begin
            pad_data_meta <= 1'b1;      // idle-high pad line
            pad_data_sync <= 1'b1;
            key_meta      <= 4'hF;      // keys released (active low)
            key_sync      <= 4'hF;
        end else begin
            pad_data_meta <= pad_data;
            pad_data_sync <= pad_data_meta;
            key_meta      <= key;
            key_sync      <= key_meta;
        end
    end

    // ------------------------------------------------------------------
    // key fallback map: active-low keys -> active-high btns bits
    // ------------------------------------------------------------------
    function [11:0] keys_to_btns;
        input [3:0] k;
        begin
            keys_to_btns = 12'd0;
            if (!k[0]) keys_to_btns[KEY0_BTN] = 1'b1;
            if (!k[1]) keys_to_btns[KEY1_BTN] = 1'b1;
            if (!k[2]) keys_to_btns[KEY2_BTN] = 1'b1;
            if (!k[3]) keys_to_btns[KEY3_BTN] = 1'b1;
        end
    endfunction

    wire [11:0] key_btns = keys_to_btns(key_sync);
    wire [11:0] pad_btns = ~shift[11:0];   // pad bits are active low

    // ------------------------------------------------------------------
    // frame plausibility
    // ------------------------------------------------------------------
    wire frame_padding_ok = (shift[15:12] == 4'hF);  // SNES pads trail 1s
    wire frame_good       = PAD_OK_STRICT ? (frame_padding_ok && shift[0])
                                          : frame_padding_ok;
    wire [11:0] merged_btns = KEY_FALLBACK_ALWAYS ? (pad_btns | key_btns)
                                                  : pad_btns;

    assign pad_ok = pad_ok_r;

    // ------------------------------------------------------------------
    // serial scan FSM
    // ------------------------------------------------------------------
    always @(posedge clk) begin
        if (!resetn) begin
            state     <= S_WAIT;
            cnt       <= 32'd0;
            bitcnt    <= 4'd0;
            shift     <= 16'hFFFF;
            pad_latch <= 1'b0;
            pad_clk   <= 1'b1;          // SNES CLK idles high
            btns      <= 12'd0;
            pad_ok_r  <= 1'b0;
        end else begin
            case (state)
            // ---- wait for the next 12 us LATCH pulse ------------------
            S_WAIT: begin
                pad_latch <= 1'b0;
                pad_clk   <= 1'b1;
                if (cnt >= (LATCH_CLKS - 1)) begin
                    cnt    <= 32'd0;
                    bitcnt <= 4'd0;
                    state  <= S_LATCH;
                end else begin
                    cnt <= cnt + 32'd1;
                end
            end

            // ---- LATCH high for 12 us --------------------------------
            S_LATCH: begin
                pad_latch <= 1'b1;
                pad_clk   <= 1'b1;
                if (cnt >= (LATCH_LEN_CLKS - 1)) begin
                    cnt       <= 32'd0;
                    pad_latch <= 1'b0;
                    shift     <= 16'hFFFF;   // all-released idle value
                    state     <= S_HI;
                end else begin
                    cnt <= cnt + 32'd1;
                end
            end

            // ---- CLK high for 6 us -----------------------------------
            S_HI: begin
                pad_latch <= 1'b0;
                pad_clk   <= 1'b1;
                if (cnt >= (HALF_BIT_CLKS - 1)) begin
                    cnt     <= 32'd0;
                    pad_clk <= 1'b0;                 // falling edge
                    // sample here, the pad updated DATA on the rising edge
                    shift   <= {pad_data_sync, shift[15:1]};
                    state   <= S_LO;
                end else begin
                    cnt <= cnt + 32'd1;
                end
            end

            // ---- CLK low for 6 us ------------------------------------
            S_LO: begin
                pad_latch <= 1'b0;
                pad_clk   <= 1'b0;
                if (cnt >= (HALF_BIT_CLKS - 1)) begin
                    cnt     <= 32'd0;
                    pad_clk <= 1'b1;                 // rising edge: next bit
                    if (bitcnt == 4'd15) begin
                        // 16 bits done: publish the frame
                        pad_ok_r <= frame_good;
                        if (frame_good) begin
                            btns <= merged_btns;
                        end else begin
                            btns <= KEY_FALLBACK_ALWAYS ? (pad_btns | key_btns)
                                                        : key_btns;
                        end
                        state <= S_WAIT;
                    end else begin
                        bitcnt <= bitcnt + 4'd1;
                        state  <= S_HI;
                    end
                end else begin
                    cnt <= cnt + 32'd1;
                end
            end

            default: begin
                state <= S_WAIT;
            end
            endcase
        end
    end

endmodule

`default_nettype wire
