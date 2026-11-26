// -----------------------------------------------------------------------------
// cart_mem - NES cartridge + work RAM, backed by FPGA block RAM.
//
// Upstream NESTang keeps all of this in an 8 MB SDRAM behind `sdram_nes.v`, which
// needs an SDRAM PHY running at 3x the NES clock. Both SDRAM configurations
// upstream ships (Nano 20K: 32-bit, 4 banks, 11 row / 8 col bits) and the
// M12L64322A on the Colorlight i9+ core board are the *same* geometry, so the
// SDRAM route stays open - but it is untestable without the board in hand, so this
// port puts the whole game in block RAM instead. XC7A50T has 75 x 36 Kb = 2700 Kb
// of BRAM; a 32 KB PRG + 8 KB CHR NROM game plus the 12 KB of work RAM below costs
// ~11 RAMB36, which is comfortable.
//
// Memory map (identical to upstream `sdram_sim.v`, the reference model the core is
// debugged against - see ref/nestang/src/verilator/sdram_sim.v):
//
//   0x000000 .. 0x1FFFFF  PRG ROM        (bank-masked by cart.sv -> compacted)
//   0x200000 .. 0x2FFFFF  CHR ROM        (bank-masked by cart.sv -> compacted)
//   0x300000 .. 0x3007FF  PPU VRAM       2 KB, addressed {vram_a10, addr[9:0]}
//   0x380000 .. 0x3807FF  CPU work RAM   2 KB (the $0000-$1FFF mirrors)
//   0x3C0000 .. 0x3C1FFF  cart save RAM  8 KB ($6000-$7FFF)
//
// Bus protocol - the same contract as sdram_sim.v:
//   * oeX/weX are asserted for one `clk`; the request is serviced on the clock edge
//     where `cycle` (derived from clkref) is 1;
//   * port B (CPU) wins over port A (PPU) when both ask in the same window;
//   * read data appears on doutX one full `clk` period after the request edge and
//     writes take effect on the request edge;
//   * `busy` is always 0.
// Two clocks of latency is far inside one PPU cycle (4 clk), so the core's CPU/PPU
// interleaving is satisfied exactly as it is in the upstream sim.
//
// Every array gets 1 read port + 1 write port (simple dual port) so it maps to real
// RAMB primitives. Reads are issued unconditionally on the shared address and the
// result is selected afterwards: a combinational mux of memory arrays would not
// infer BRAM at all.
// -----------------------------------------------------------------------------

module cart_mem #(
    parameter integer PRG_AW = 15,   // PRG ROM address bits -> 32 KB
    parameter integer CHR_AW = 13    // CHR ROM address bits ->  8 KB
) (
    input  wire        clk,
    input  wire        resetn,
    input  wire        clkref,

    // ---- port A : PPU ----
    input  wire [21:0] addrA,
    input  wire        weA,
    input  wire [7:0]  dinA,
    input  wire        oeA,
    output reg  [7:0]  doutA,

    // ---- port B : CPU ----
    input  wire [21:0] addrB,
    input  wire        weB,
    input  wire [7:0]  dinB,
    input  wire        oeB,
    output reg  [7:0]  doutB
);

    localparam integer PRG_DEPTH = 1 << PRG_AW;
    localparam integer CHR_DEPTH = 1 << CHR_AW;

    localparam [1:0] PORT_NONE = 2'd0;
    localparam [1:0] PORT_A    = 2'd1;
    localparam [1:0] PORT_B    = 2'd2;

    // ---- storage ------------------------------------------------------------
    reg [7:0] prg_rom [0:PRG_DEPTH-1];
    reg [7:0] chr_rom [0:CHR_DEPTH-1];
    reg [7:0] vram    [0:2047];      // PPU pattern/nametable RAM
    reg [7:0] wram    [0:2047];      // CPU $0000-$1FFF
    reg [7:0] sram    [0:8191];      // cart $6000-$7FFF

    // ---- clkref -> cycle phase, exactly as sdram_sim.v ----------------------
    reg cycle;
    reg clkref_r;

    always @(posedge clk) begin
        cycle    <= ~cycle;
        clkref_r <= clkref;
        if (clkref & ~clkref_r)
            cycle <= 1'b0;
    end

    // ---- request detect ------------------------------------------------------
    // Same edge-detection as the reference model: the latched copies only relax on
    // a cycle==1 edge and only while the line has been released, so a request that
    // stays asserted produces exactly one pulse.
    reg oeA_d, oeB_d, weA_d, weB_d;

    wire reqA = (~oeA_d & oeA) | (~weA_d & weA);
    wire reqB = (~oeB_d & oeB) | (~weB_d & weB);

    always @(posedge clk) begin
        if (!resetn) begin
            oeA_d <= 1'b0; weA_d <= 1'b0;
            oeB_d <= 1'b0; weB_d <= 1'b0;
        end else if (cycle == 1'b1) begin
            oeA_d <= oeA_d & oeA;  weA_d <= weA_d & weA;
            oeB_d <= oeB_d & oeB;  weB_d <= weB_d & weB;
            if (reqB) begin
                oeB_d <= oeB;  weB_d <= weB;
            end else if (reqA) begin
                oeA_d <= oeA;  weA_d <= weA;
            end
        end
    end

    // ---- which access is issued this edge -----------------------------------
    // Priority: CPU (port B) first, PPU only when the CPU is quiet.
    wire        serv  = cycle & (reqB | reqA);
    wire        serv_b = reqB;
    wire [21:0] maddr = serv_b ? addrB : addrA;
    wire        mwe   = serv_b ? weB   : weA;
    wire [7:0]  mdin  = serv_b ? dinB  : dinA;
    wire        rd    = serv & ~mwe;
    wire        wr    = serv &  mwe;

    // ---- read pipeline: issue -> array output (1 edge) -> dout (1 edge) -----
    reg        rd_v;
    reg  [1:0] rd_port;
    reg [21:0] raddr;

    always @(posedge clk) begin
        rd_v   <= rd;
        raddr  <= maddr;
        if (rd)
            rd_port <= serv_b ? PORT_B : PORT_A;
    end

    // ---- region decode of the latched address -------------------------------
    wire       is_prg  = (raddr[21:20] == 2'b00) | (raddr[21:20] == 2'b01);
    wire       is_chr  = (raddr[21:20] == 2'b10);
    wire       is_sram = (raddr[21:13] == 9'h1E0);     // 0x3C0000 .. 0x3C1FFF
    wire       is_wram = (raddr[21:11] == 12'h700);    // 0x380000 .. 0x3807FF
    wire       is_vram = (raddr[21:11] == 12'h600);    // 0x300000 .. 0x3007FF

    reg [7:0] prg_q, chr_q, vram_q, wram_q, sram_q;

    always @(posedge clk) begin
        if (rd) begin
            prg_q  <= prg_rom[maddr[PRG_AW-1:0]];
            chr_q  <= chr_rom[maddr[CHR_AW-1:0]];
            vram_q <= vram[maddr[10:0]];
            wram_q <= wram[maddr[10:0]];
            sram_q <= sram[maddr[12:0]];
        end
    end

    // ---- writes: exactly one array per access -------------------------------
    wire wr_big  = wr & (maddr[21:20] == 2'b11);
    wire wr_prg  = wr & ((maddr[21:20] == 2'b00) | (maddr[21:20] == 2'b01));
    wire wr_chr  = wr & (maddr[21:20] == 2'b10);
    wire wr_sram = wr_big & (maddr[21:13] == 9'h1E0);
    wire wr_wram = wr_big & (maddr[21:11] == 12'h700);
    wire wr_vram = wr_big & (maddr[21:11] == 12'h600);

    always @(posedge clk) if (wr_prg)  prg_rom[maddr[PRG_AW-1:0]] <= mdin;
    always @(posedge clk) if (wr_chr)  chr_rom[maddr[CHR_AW-1:0]] <= mdin;
    always @(posedge clk) if (wr_vram) vram[maddr[10:0]]            <= mdin;
    always @(posedge clk) if (wr_wram) wram[maddr[10:0]]            <= mdin;
    always @(posedge clk) if (wr_sram) sram[maddr[12:0]]            <= mdin;

    // ---- read-data select + second pipeline stage ---------------------------
    // The mux runs on the *latched* address, so it stays aligned with the array
    // output that was registered one edge earlier.
    wire [7:0] rd_data = is_prg  ? prg_q  :
                         is_chr  ? chr_q  :
                         is_sram ? sram_q :
                         is_wram ? wram_q :
                         is_vram ? vram_q : 8'h00;

    always @(posedge clk) begin
        if (!resetn) begin
            doutA <= 8'h00;
            doutB <= 8'h00;
        end else if (rd_v) begin
            if (rd_port == PORT_B)      doutB <= rd_data;
            else if (rd_port == PORT_A) doutA <= rd_data;
        end
        // writes never disturb the data outputs, like the reference model
    end

endmodule
