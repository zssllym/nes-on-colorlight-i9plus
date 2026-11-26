// Simulation-only iNES ROM feeder.
//
// This is a rewrite of ref/nestang/src/game_data.v: that file hard-codes both the
// $readmemh path and the ROM length, which means re-editing RTL to change ROMs.
// Here both are supplied at build time by the Makefile via macros:
//
//   -DINES_HEX=\"roms/helloworld.hex\"   $readmemh path (relative to sim CWD)
//   -DINES_BYTES=24592                   number of bytes in that .hex dump
//
// Same byte-stream protocol as the original: GameLoader expects one byte with
// indata_clk asserted for one clk out of every 4.
//
// The .hex file is the "one byte per line" format produced by rom2hex.py:
//     hexdump -ve '1/1 "%02x\n"' game.nes > game.nes.hex
`ifndef INES_HEX
 `define INES_HEX "roms/helloworld.hex"
`endif
`ifndef INES_BYTES
 `define INES_BYTES 24592
`endif

module rom_feeder (
    input             clk,
    input             reset,
    output reg        downloading,
    output reg  [7:0] odata,
    output reg        odata_clk
);

localparam integer INES_SIZE = `INES_BYTES;

reg [7:0] INES [0:INES_SIZE-1];

initial begin
    $display("[rom_feeder] loading %0s (%0d bytes)", `INES_HEX, INES_SIZE);
    $readmemh(`INES_HEX, INES);
end

reg [1:0] state = 0;
reg [$clog2(INES_SIZE)-1:0] addr = 0;
reg [1:0] cnt = 0;

always @(posedge clk) begin
    if (reset) begin
        state       <= 0;
        addr        <= 0;
        odata_clk   <= 0;
        downloading <= 0;
    end else if (state == 0) begin
        // start loading
        state       <= 1;
        downloading <= 1;
        cnt         <= 0;
    end else if (state == 1) begin
        cnt <= cnt + 1;
        odata_clk <= 0;
        case (cnt)
        2'd0: begin
            // Output one byte to GameLoader
            odata     <= INES[addr];
            odata_clk <= 1;
        end
        2'd3: begin
            if (addr == INES_SIZE-1) begin        // done
                state       <= 2;
                downloading <= 0;
            end
            addr <= addr + 1;
        end
        default: ;
        endcase
    end
end

endmodule
