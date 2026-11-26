// Simulation-only stand-ins for the Xilinx primitives the synthesis build uses.
// Under SIMULATION the RTL takes behavioural branches instead of MMCME2_BASE /
// OSERDESE2, but the differential output buffers are still instantiated by
// rtl/video/nes2hdmi_480p.sv, so they need a model here.
`ifdef SIMULATION

module OBUFDS #(
    parameter IOSTANDARD = "TMDS_33",
    parameter SLEW       = "FAST"
) (
    input  I,
    output O,
    output OB
);
    assign O  = I;
    assign OB = ~I;
endmodule

module BUFG (input I, output O);
    assign O = I;
endmodule

`endif
