// =============================================================================
// sdram_ref_sim.v - iverilog-portable copy of the NESTang reference SDRAM model
//
// This is a *mechanical* adaptation of
//     ref/nestang/src/verilator/sdram_sim.v
// (the behavioural model the NES core is debugged against, and the file
// rtl/sdram/sdram_ctrl.v must stay behaviourally equivalent to).  The only
// changes are the ones Verilator allowed but iverilog/Verilog-2001 does not:
//
//   1. module renamed sdram_nes -> sdram_ref_sim (so it can be instantiated
//      next to the real controller without a name clash);
//   2. `import configPackage::*;` replaced by the nano20k geometry constants as
//      localparams (32 data bits, 11 row bits) - the same numbers the real
//      controller is built for;
//   3. `inout reg [..] SDRAM_DQ` -> `inout wire [..]` (SystemVerilog only
//      syntax; the model never drives DQ, so nothing else changes).
//
// Everything else - cycle phase tracking from clkref, request edge detection,
// port B priority, read data registered one clock after the request edge - is
// byte for byte upstream.  Do not "fix" anything in here: it is the reference.
// =============================================================================
// Simulation model of sdram_nes.v for Verilator
// mclk     /   \___/   \___/   \___/   \___/   \___/   \___
// clkref   |   1   |   0   |   1   |   0   |   1   |   0   |
// cpu/ppu  |  req  |       |  data |
//                          |  req  |       |  data |
// risc-v           |  req  |  ack  |  data |
//                                  |  req  |  ack  |  data |

module sdram_ref_sim #(
    parameter SDRAM_DATA_WIDTH = 32,
    parameter SDRAM_ROW_WIDTH  = 11
) (

    inout  wire [SDRAM_DATA_WIDTH-1:0] SDRAM_DQ,   // 16 bit bidirectional data bus
    output     [SDRAM_ROW_WIDTH-1:0] SDRAM_A,    // 13 bit multiplexed address bus
    output reg [SDRAM_DATA_WIDTH/8-1:0] SDRAM_DQM,  // two byte masks
    output reg [1:0]  SDRAM_BA,   // two banks
    output            SDRAM_nCS,  // a single chip select
    output            SDRAM_nWE,  // write enable
    output            SDRAM_nRAS, // row address select
    output            SDRAM_nCAS, // columns address select
    output            SDRAM_CKE,

    // cpu/chipset interface
    input             clk,        // main clock @ 21.477Mhz
    input             resetn,
    input             clkref,
    output wire busy,

    input [21:0]      addrA,      // 22 bit byte address, bank 0/1
    input             weA,        // ppu requests write
    input [7:0]       dinA,       // data input from cpu
    input             oeA,        // ppu requests data
    output reg [7:0]  doutA,      // data output to cpu

    input [21:0]      addrB,      // 21 bit byte address, also bank 0/1
    input             weB,        // cpu requests write
    input [7:0]       dinB,       // data input from ppu
    input             oeB,        // cpu requests data
    output reg [7:0]  doutB,      // data output to ppu

    // RISC-V softcore
    input      [20:1] rv_addr,      // 2MB RV memory space, bank 2
    input      [15:0] rv_din,       // 16-bit accesses
    input      [1:0]  rv_ds,
    output reg [15:0] rv_dout,
    input             rv_req,
    output reg        rv_req_ack,   // ready for new requests. read data available on NEXT mclk
    input             rv_we
);

assign busy = 0;

reg [7:0] mem_cpu [0:4*1024*1024-1];   // 4MB
reg [15:0] mem_rv [0:1*1024*1024-1];   // 2MB

reg cycle;       
reg clkref_r;

always @(posedge clk) begin
    cycle <= ~cycle;
    clkref_r <= clkref;
    if (clkref & ~clkref_r)
        cycle <= 0;
end

localparam PORT_NONE = 0;

localparam PORT_A = 1;
localparam PORT_B = 2;

localparam PORT_RV = 1;

reg [1:0] port [0:2];
reg rv_req_r;
reg we_latch[0:1], oe_latch[0:1];
reg [7:0] doutA_pre, doutB_pre;
reg [15:0] rv_dout_pre;
reg rv_req_new;

reg oeA_d, oeB_d, weA_d, weB_d;
wire reqA = (~oeA_d & oeA) || (~weA_d & weA);
wire reqB = (~oeB_d & oeB) || (~weB_d & weB);

reg rv_req_new_t;

always @(posedge clk) begin
    rv_req_new_t = rv_req ^ rv_req_r;
    rv_req_r <= rv_req;
    rv_req_new <= rv_req_new_t;

    if (~resetn) begin
        port[0] <= 0;
        port[1] <= 0;
    end else begin

        // RAS
        if (cycle == 1'b1) begin

            oeA_d <= oeA_d & oeA; weA_d <= weA_d & weA;
            oeB_d <= oeB_d & oeB; weB_d <= weB_d & weB;

            if (reqB) begin               // CPU
                oeB_d <= oeB; weB_d <= weB;
                port[0] <= PORT_B;
                {we_latch[0], oe_latch[0]} <= {weB, oeB};
                if (weB) begin
                    mem_cpu[addrB] <= dinB;
                    // $fdisplay(32'h80000002, "[%06x] <= %02x", addrB, dinB);
                end else
                    doutB_pre <= mem_cpu[addrB];
            end else if (reqA) begin      // PPU
                oeA_d <= oeA; weA_d <= weA;
                port[0] <= PORT_A;
                {we_latch[0], oe_latch[0]} <= {weA, oeA};
                if (weA) begin
                    mem_cpu[addrA] <= dinA;
                    // $fdisplay(32'h80000002, "[%06x] <= %02x", addrA, dinA);
                end else
                    doutA_pre <= mem_cpu[addrA];
            end
        end

        if (cycle == 1'b0) begin
            if (rv_req_new_t || rv_req_new) begin               // RV
                rv_req_new <= 0;
                port[1] <= PORT_RV;
                {we_latch[1], oe_latch[1]} <= {rv_we, ~rv_we};
                if (rv_we) begin
                    mem_rv[rv_addr] <= rv_din;
                    // $fdisplay(32'h80000002, "RV[%04x] <= %02x", {rv_addr,1'b0}, rv_din);
                end else 
                    rv_dout_pre <= mem_rv[rv_addr];
            end
        end

        // CAS
        if (cycle == 1'b0) begin
            if (port[0] == PORT_B) begin                // CPU
                doutB <= doutB_pre; 
            end else if (port[0] == PORT_A) begin       // PPU
                doutA <= doutA_pre;
            end
            port[0] <= PORT_NONE;
        end
        
        if (cycle == 1'b1) begin
            if (port[1] == PORT_RV) begin               // RV
                rv_dout <= rv_dout_pre;
            end
            port[1] <= PORT_NONE;
        end

        // DATA is readied in CAS phase
    end
end

endmodule
