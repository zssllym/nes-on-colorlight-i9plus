// -----------------------------------------------------------------------------
// serializer - 10:1 DDR serialiser for the TMDS channels.
//
// PORTED FILE. This replaces the upstream NESTang copy of
// `src/hdmi2/serializer.sv`. Upstream has three back-ends (`SYNTHESIS` ->
// Xilinx OSERDESE2, `GW_IDE` -> Gowin OSER10, otherwise a generic shift
// register). The Gowin path cannot be built here, the generic path is far too
// slow for this board's open-source flow, and the upstream Xilinx path is
// unusable as written: it drives `tmds_plus_clock` from both a continuous
// `assign` and the OSERDESE2 `OQ` output (a double driver), and it leaves the
// OBUFDS outside. This version keeps one implementation per build target:
//
//   `ifdef SIMULATION  - behavioural DDR shift registers (the exact bit stream,
//                        so the Verilator test bench can decode real TMDS)
//   otherwise          - OSERDESE2 master+slave pairs, 10:1 DDR, which
//                        nextpnr-xilinx places in the OLOGIC of the same I/O
//                        tile as the output buffer (verified on xc7a50t)
//
// Interface is unchanged so that the vendored `hdmi.sv` needs no edits.
//
// Bit order: TMDS transmits bit 0 of each 10-bit code word first. With
// DATA_WIDTH 10 the master holds bits 0..7 on D1..D8 and the slave holds bits
// 8..9 on D3..D4 (UG471 table 3-7).
// -----------------------------------------------------------------------------
`timescale 1ns / 1ps

module serializer #(
    parameter int  NUM_CHANNELS = 3,
    parameter int  VIDEO_RATE   = 25_200_000   // unused, kept for interface compatibility
) (
    input  logic                clk_pixel,      // CLKDIV
    input  logic                clk_pixel_x5,   // serialiser clock
    input  logic                reset,
    input  logic [9:0]          tmds_internal [NUM_CHANNELS-1:0],
    output logic [2:0]          tmds,
    output logic                tmds_clock
);

    localparam int LANES = NUM_CHANNELS + 1;    // 3 data channels + the clock channel

    // TMDS clock channel: five low bits then five high bits per pixel period,
    // i.e. a 50 % duty square wave at the pixel rate. Same constant the
    // upstream generic path uses.
    logic [9:0] din [LANES-1:0];
    logic [LANES-1:0] ser;

    always_comb begin
        for (int i = 0; i < NUM_CHANNELS; i++)
            din[i] = tmds_internal[i];
        din[NUM_CHANNELS] = 10'b0000011111;
    end

    assign tmds_clock = ser[NUM_CHANNELS];
    assign tmds       = ser[2:0];

`ifdef SIMULATION
    // ---------------------------------------------------------------------
    // Behavioural model: shift two bits out per clk_pixel_x5 cycle (one on the
    // rising edge, one on the falling edge) so the output is the true 10:1 DDR
    // stream. Bit-for-bit what the OSERDESE2 path produces.
    // ---------------------------------------------------------------------
    logic [9:0] sh [LANES-1:0];
    logic       ctl = 1'b0;
    logic [3:0] sync = 4'd0;
    logic [LANES-1:0] ser_pos;
    logic [LANES-1:0] ser_neg_tmp;

    always_ff @(posedge clk_pixel)
        ctl <= !ctl;

    always_ff @(posedge clk_pixel_x5)
        sync <= {ctl, sync[3:1]};

    logic load;
    assign load = sync[1] ^ sync[0];

    always_ff @(posedge clk_pixel_x5) begin
        for (int i = 0; i < LANES; i++) begin
            sh[i]      <= load ? din[i] : (sh[i] >> 2);
            ser_pos[i] <= load ? din[i][0] : sh[i][0];
            ser_neg_tmp[i] <= load ? din[i][1] : sh[i][1];
        end
    end

    always_ff @(negedge clk_pixel_x5)
        ser <= ser_neg_tmp;

    always_ff @(posedge clk_pixel_x5)
        ser <= ser_pos;

`else
    // ---------------------------------------------------------------------
    // Xilinx 7-series: OSERDESE2 master + slave, 10:1 DDR.
    // ---------------------------------------------------------------------
    // OSERDESE2 needs one clock of reset on its RST input after configuration.
    logic internal_reset = 1'b1;
    always @(posedge clk_pixel)
        internal_reset <= 1'b0;

    wire rst = reset | internal_reset;

    genvar i;
    generate
        for (i = 0; i < LANES; i++) begin : lane
            wire casc1, casc2;

            OSERDESE2 #(
                .DATA_RATE_OQ  ("DDR"),
                .DATA_RATE_TQ  ("SDR"),
                .DATA_WIDTH    (10),
                .SERDES_MODE   ("MASTER"),
                .TRISTATE_WIDTH(1),
                .TBYTE_CTL     ("FALSE"),
                .TBYTE_SRC     ("FALSE")
            ) master (
                .OQ       (ser[i]),
                .OFB      (),
                .TQ       (),
                .TFB      (),
                .SHIFTOUT1(),
                .SHIFTOUT2(),
                .TBYTEOUT (),
                .CLK      (clk_pixel_x5),
                .CLKDIV   (clk_pixel),
                .D1       (din[i][0]),
                .D2       (din[i][1]),
                .D3       (din[i][2]),
                .D4       (din[i][3]),
                .D5       (din[i][4]),
                .D6       (din[i][5]),
                .D7       (din[i][6]),
                .D8       (din[i][7]),
                .TCE      (1'b0),
                .OCE      (1'b1),
                .TBYTEIN  (1'b0),
                .RST      (rst),
                .SHIFTIN1 (casc1),
                .SHIFTIN2 (casc2),
                .T1       (1'b0),
                .T2       (1'b0),
                .T3       (1'b0),
                .T4       (1'b0)
            );

            OSERDESE2 #(
                .DATA_RATE_OQ  ("DDR"),
                .DATA_RATE_TQ  ("SDR"),
                .DATA_WIDTH    (10),
                .SERDES_MODE   ("SLAVE"),
                .TRISTATE_WIDTH(1),
                .TBYTE_CTL     ("FALSE"),
                .TBYTE_SRC     ("FALSE")
            ) slave (
                .OQ       (),
                .OFB      (),
                .TQ       (),
                .TFB      (),
                .SHIFTOUT1(casc1),
                .SHIFTOUT2(casc2),
                .TBYTEOUT (),
                .CLK      (clk_pixel_x5),
                .CLKDIV   (clk_pixel),
                .D1       (1'b0),
                .D2       (1'b0),
                .D3       (din[i][8]),
                .D4       (din[i][9]),
                .D5       (1'b0),
                .D6       (1'b0),
                .D7       (1'b0),
                .D8       (1'b0),
                .TCE      (1'b0),
                .OCE      (1'b1),
                .TBYTEIN  (1'b0),
                .RST      (rst),
                .SHIFTIN1 (1'b0),
                .SHIFTIN2 (1'b0),
                .T1       (1'b0),
                .T2       (1'b0),
                .T3       (1'b0),
                .T4       (1'b0)
            );
        end
    endgenerate
`endif

endmodule
