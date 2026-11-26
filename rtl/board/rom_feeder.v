// -----------------------------------------------------------------------------
// rom_feeder - streams the compiled-in .nes image into GameLoader.
//
// Same idea as upstream `src/game_data.v`, except the size and the file name come
// from the generated rom_config.vh so that changing ROM does not mean editing RTL:
//
//   `define ROM_TOTAL_BYTES <bytes of the whole .nes file>
//   `define ROM_HEX_FILE  "<path to the one-byte-per-line hex dump>"
//
// $readmemh into `INES` is what makes the ROM a BRAM initialisation pattern, so
// the game image ends up in the bitstream. yosys forwards the init data into the
// RAMB INIT_* parameters (verified on this toolchain).
// -----------------------------------------------------------------------------
`include "rom_config.vh"

module rom_feeder (
    input  wire       clk,
    input  wire       reset,
    output reg        downloading,
    output reg  [7:0] odata,
    output reg        odata_clk
);

    localparam integer INES_SIZE = `ROM_TOTAL_BYTES;

    reg [7:0] INES [0:INES_SIZE-1];
    initial $readmemh(`ROM_HEX_FILE, INES);

    reg [1:0]                    state;
    reg [$clog2(INES_SIZE)-1:0]  addr;
    reg [1:0]                    cnt;

    initial begin
        state       = 2'd0;
        addr        = 0;
        odata       = 8'h00;
        odata_clk   = 1'b0;
        downloading = 1'b0;
    end

    always @(posedge clk) begin
        if (reset) begin
            state       <= 2'd0;
            addr        <= 0;
            odata_clk   <= 1'b0;
        end else if (state == 2'd0) begin
            state       <= 2'd1;
            downloading <= 1'b1;
            cnt         <= 2'd0;
        end else if (state == 2'd1) begin
            cnt <= cnt + 2'd1;
            odata_clk <= 1'b0;
            case (cnt)
                2'd0: begin
                    odata     <= INES[addr];
                    odata_clk <= 1'b1;
                end
                2'd3: begin
                    if (addr == INES_SIZE - 1) begin
                        state       <= 2'd2;
                        downloading <= 1'b0;
                    end
                    addr <= addr + 1'd1;
                end
                default: ;
            endcase
        end
    end

endmodule
