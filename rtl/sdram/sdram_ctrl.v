// =============================================================================
// sdram_ctrl.v - dual-port CL2 SDRAM controller for the NES cartridge bus
//
//   Target device : M12L64322A on the Colorlight i9+ v6.1 core board
//                   (XI050AB baseboard). Part is a 512K x 32 x 4 bank SDRAM.
//   Geometry      : 11 row bits (A0-A10, 2048 rows) x 8 column bits (A0-A7,
//                   256 columns) x 4 banks x 32 data bits = 8 MiB
//                   (= upstream NESTang "nano20k" configuration:
//                    SDRAM_DATA_WIDTH=32, ROW_WIDTH=11, COL_WIDTH=8, BANK_WIDTH=2)
//   Clock         : this module runs on fclk = 3 x clk_nes (64.9038 MHz for the
//                   720p build).  The DRAM clock pin is driven separately by
//                   sdram_clkgen.v, phase-shifted against fclk.
//
// Ported from ref/nestang/src/sdram_nes.v (nand2mario / NESTang, GPLv3).  The
// state machine is deliberately kept *structurally identical* to upstream so it
// can be diffed against the original; the changes are all listed at the bottom
// of this header.
//
// -----------------------------------------------------------------------------
// BUS PROTOCOL (identical to ref/nestang/src/verilator/sdram_sim.v, which is
// the behavioural model the NES core is debugged against - this is the one
// thing that must not change when swapping the BRAM cartridge for the SDRAM)
// -----------------------------------------------------------------------------
// clk (fclk)   _/ \_/ \_/ \_/ \_/ \_/ \_/ \_/ \_/ \_/ \_/ \_
// clkref       ___/       \___________/       \___________     clkref = fclk/6
// state        4 5 0 1 2 3 4 5 0 1 2 3 4 5 0 1 2 3
//                 ^          ^          ^
//                 |          |          +-- RAS of next slot
//                 |          +------------- RAS: port A/B request sampled here
//                 +------------------------ CAS was 3 fclk earlier
//
//  * A request is presented as a one-clk_nes-wide pulse on oeX/weX together
//    with addrX/dinX, during the half of the clkref period where clkref == 1
//    (i.e. during the clk_nes cycle in which clkref is high).  It is sampled at
//    the "RAS" slot (cycle[0]), which is 2 fclk (= 2/3 clk_nes) after the start
//    of that clk_nes cycle, so a request that is valid for one whole clk_nes
//    cycle is always captured.
//  * Port B (CPU) wins over port A (PPU) when both request in the same slot.
//    The NES core guarantees they never collide (each PPU fetch owns two
//    clk_nes ticks, so an idle tick always follows).
//  * Read data appears on doutX at the *end* of the clkref period, i.e. exactly
//    two clk_nes edges after the request edge - "two clk edges later" in the
//    contract of sdram_sim.v.  In fclk terms: request sampled at the cycle[0]
//    edge, DRAM read command issued at the cycle[1] edge, DQ captured at the
//    cycle[4] edge, doutX updated at the cycle[4]->cycle[5] edge, which is the
//    edge that starts the next clkref high phase.
//  * Writes take effect on the request edge; doutX is not disturbed.
//  * busy = 1 only while the power-on initialisation runs (sdram_sim.v ties
//    busy to 0; after reset both are 0, so they agree).
//
// -----------------------------------------------------------------------------
// INTEGRATION NOTE - who must wait for `busy`
// -----------------------------------------------------------------------------
// Requests are ignored until initialisation has finished (that is upstream's
// behaviour: nothing is latched while `setup` is running).  This controller
// therefore needs a slower reset than a BRAM cartridge, which has no init at
// all.  In rtl/board/top.v the NES is released 4096 clk_nes after PLL lock
// (= 189 us at 21.635 MHz) and the ROM loader starts streaming immediately, so
// the first ~200 us of cartridge writes would be dropped.  Two ways out, both
// in top.v (owned by someone else, so not touched here):
//   * hold the cartridge/NES reset until `busy` is low as well
//     (resetn_nes = sys_resetn & ~sdram_busy), or
//   * drop PWR_ON_US to ~20 us - legitimate here because the FPGA only starts
//     driving CKE after configuration, which already takes milliseconds, so the
//     DRAM's own 200 us power-up requirement is long satisfied by then.
// The testbench checks that the 200 us wait is really honoured.
//
// -----------------------------------------------------------------------------
// DRAM TIMING PROGRAMMED INTO THE PART
// -----------------------------------------------------------------------------
//   mode register = {4'b0, CAS=2, BURST_MODE=sequential, BURST_LEN=1} -> CL2
//   init sequence = PRECHARGE ALL, AUTO REFRESH, AUTO REFRESH, MODE REGISTER SET
//   every access is single (burst length 1) with AUTO PRECHARGE (A10=1), so each
//   slot is self contained: ACTIVE -> READ/WRITE -> (auto precharge) and the
//   next ACTIVE to the same bank can follow one slot later (tRC = 60 ns min,
//   slot = 6 fclk = 92.4 ns).
//   tRCD is the tight one: ACTIVE at cycle[0], READ/WRITE at cycle[1] = one fclk
//   = 15.41 ns, against a 15 ns minimum for the -7 speed grade.  That is how
//   upstream ships it and it is legal, but it is a 0.4 ns margin - keep it in
//   mind if the clock is ever raised.
//   64 ms / 8192 rows = 7.8 us -> one AUTO REFRESH every 501 fclk (7.72 us),
//   issued in the idle cycle[2] slot only, so it never delays a request.
//
// -----------------------------------------------------------------------------
// CHANGES vs. upstream ref/nestang/src/sdram_nes.v
// -----------------------------------------------------------------------------
//  1. configPackage removed: the project's flow is sv2v -> read_verilog, so the
//     SDRAM parameters are plain `localparam`s (and the `ifdef NANO / `else
//     (Primer 25K, 16-bit) branches are dropped - this board is 32-bit nano20k
//     geometry only).
//  2. SDRAM_DQ is declared `inout wire` (Verilog-2001) instead of upstream's
//     `inout reg`, which is SystemVerilog.  Behaviour is unchanged: the
//     tri-state is still a continuous assign.
//  3. FREQ parameter is now an integer in Hz (default 64_903_846, the exact
//     3 x clk_nes for the 720p build) and only feeds the 200 us power-on
//     counter.  Upstream default was 64_800_000.
//  4. The RISC-V port is kept (so the module's port list is byte-for-byte the
//     same shape as sdram_sim.v, see below) but its bank decode is extended:
//     upstream pins it to bank 2 (rv_addr[20] used as the top row bit, 2 MB
//     usable); here rv_addr[20] is BA[1], so banks 2 and 3 are both reachable
//     (10-bit row each, 1 MB per bank, 2 MB total - same capacity, no aliasing).
//     Nothing in this project uses the RV port; it exists so the testbench can
//     exercise all four banks of the part, which the NES ports cannot reach
//     (addrX is only 22 bits = 4 MB = banks 0/1).
//  5. `oe_latch` / `we_latch` widened from the upstream [2:0] (only [0] and [1]
//     are ever used) to [1:0].  Cosmetic.
//  6. rv_req_ack is cleared by resetn.  Upstream never resets it, so the
//     RISC-V port's request/ack toggle pair starts as X and the first request
//     is lost in simulation (and depends on the flop's power-up state in
//     hardware).  With rv_req = 0 it is harmless either way, but a deterministic
//     reset is strictly better and costs nothing.
//  7. The refresh deadline is sticky (upstream pulses it for 11 cycles once per
//     refresh period, so a continuously busy cartridge bus can starve refresh
//     forever).  See the refresh_cnt block below.  The refresh itself is still
//     only issued in the idle cycle[2] slot, so no NES-port access is delayed.
//  8. refresh_cnt is cleared by resetn (upstream relies on its power-up value;
//     un-reset it stays X forever in simulation).  need_refresh has its own
//     reset inside its own always block - do not add a second driver for it,
//     yosys resolves the conflict to constant 0 and refresh stops entirely.
//  9. Everything else - state machine, slot timing, request edge detection,
//     DQM/byte-lane mapping, DQ tri-state handling - is upstream's, unchanged.
//
// Port list is *identical in shape* to ref/nestang/src/verilator/sdram_sim.v:
// same names, same directions, same widths, same order, including the RV port.
// =============================================================================
`timescale 1ns / 1ps

module sdram_ctrl #(
    // fclk in Hz - used only for the power-on delay counter.
    parameter integer FREQ_HZ  = 64_903_846,
    // Power-on wait in us before the DRAM init sequence starts (JEDEC asks for
    // 200 us after Vcc/CKE are stable; see the INTEGRATION note below).
    parameter integer PWR_ON_US = 200,

    // DRAM timing in fclk cycles (see the header table).  CAS goes into the
    // mode register; T_RP/T_RC/T_MRD set the init sequence spacing.  T_WR and
    // T_RCD are documentation only, exactly as upstream: the slot structure
    // already guarantees one fclk (15.41 ns) between ACTIVE and READ/WRITE and
    // never issues back-to-back writes, which is >= the 15 ns the part needs.
    parameter [4:0] CAS   = 5'd2,   // CL2, programmed into the mode register
    parameter [4:0] T_WR  = 5'd2,   // write recovery (informational)
    parameter [4:0] T_MRD = 5'd2,   // mode register set time
    parameter [4:0] T_RP  = 5'd2,   // precharge to active
    parameter [4:0] T_RCD = 5'd2,   // active to read/write (informational)
    parameter [4:0] T_RC  = 5'd6    // active/refresh to active
) (
    // ---- SDRAM pins (32-bit data bus, 11-bit multiplexed address) -----------
    inout  wire [31:0] SDRAM_DQ,
    output wire [10:0] SDRAM_A,
    output reg  [3:0]  SDRAM_DQM,     // DQM[0] masks DQ[7:0] ... DQM[3] masks DQ[31:24]
    output reg  [1:0]  SDRAM_BA,
    output wire        SDRAM_nCS,
    output wire        SDRAM_nWE,
    output wire        SDRAM_nRAS,
    output wire        SDRAM_nCAS,
    output wire        SDRAM_CKE,

    // ---- NES cartridge bus -------------------------------------------------
    input  wire        clk,           // fclk = 3 x clk_nes
    input  wire        resetn,
    input  wire        clkref,        // clk_nes/2 phase reference (see header)
    output reg         busy,          // 1 during power-on init only

    input  wire [21:0] addrA,         // port A: PPU, 4 MB (banks 0/1)
    input  wire        weA,
    input  wire [7:0]  dinA,
    input  wire        oeA,
    output reg  [7:0]  doutA,

    input  wire [21:0] addrB,         // port B: CPU (and the ROM loader)
    input  wire        weB,
    input  wire [7:0]  dinB,
    input  wire        oeB,
    output reg  [7:0]  doutB,

    // ---- RISC-V softcore port (unused in this project, banks 2/3) ----------
    input  wire [20:1] rv_addr,
    input  wire [15:0] rv_din,
    input  wire [1:0]  rv_ds,
    output reg  [15:0] rv_dout,
    input  wire        rv_req,
    output reg         rv_req_ack,
    input  wire        rv_we
);

    // -------------------------------------------------------------------------
    // geometry (nano20k / M12L64322A)
    // -------------------------------------------------------------------------
    localparam integer DATA_WIDTH = 32;
    localparam integer DQM_SIZE   = DATA_WIDTH / 8;   // 4 byte masks
    localparam integer SCAN_AW    = 11;               // A0..A10 -> SDRAM_A

    // -------------------------------------------------------------------------
    // SDRAM command encoding: {CS#, RAS#, CAS#, WE#}
    // -------------------------------------------------------------------------
    localparam [3:0] CMD_NOP        = 4'b1111;
    localparam [3:0] CMD_SetModeReg = 4'b0000;
    localparam [3:0] CMD_BankActivate = 4'b0011;
    localparam [3:0] CMD_Write      = 4'b0100;
    localparam [3:0] CMD_Read       = 4'b0101;
    localparam [3:0] CMD_AutoRefresh = 4'b0001;
    localparam [3:0] CMD_PreCharge  = 4'b0010;

    localparam      BURST_LEN  = 3'b0;      // burst length 1
    localparam      BURST_MODE = 1'b0;      // sequential
    localparam [10:0] MODE_REG = {4'b0, CAS[2:0], BURST_MODE, BURST_LEN};

    // 64 ms / 8192 rows = 7.8 us -> 501 cycles at 64.9 MHz
    localparam [9:0] RFRSH_CYCLES = 10'd501;

    // 200 us power-on wait, in fclk cycles (FREQ_HZ/1000*200/1000 without the
    // 32-bit overflow a plain FREQ_HZ*200/1000000 would hit in Verilog).
    localparam integer PWR_ON_CYCLES = (FREQ_HZ / 1000) * PWR_ON_US / 1000;

    // -------------------------------------------------------------------------
    // tri-state DQ
    // -------------------------------------------------------------------------
    reg                      dq_oen;      // 0 = drive
    reg  [DATA_WIDTH-1:0]    dq_out;
    wire [DATA_WIDTH-1:0]    dq_in = SDRAM_DQ;

    assign SDRAM_DQ = dq_oen ? {DATA_WIDTH{1'bz}} : dq_out;

    reg  [3:0]  cmd;
    reg  [10:0] a;
    assign {SDRAM_nCS, SDRAM_nRAS, SDRAM_nCAS, SDRAM_nWE} = cmd;
    assign SDRAM_A   = a;
    assign SDRAM_CKE = 1'b1;              // clock enable always on

    // -------------------------------------------------------------------------
    // state
    // -------------------------------------------------------------------------
    reg [16:0] cycle;          // one-hot slot counter (bits 0..5 used)
    reg        normal, setup;
    reg        cfg_now;        // one-cycle pulse: start initialisation

    // request latches ("slot 0" = NES ports, "slot 1" = RV port)
    reg [21:0] addr_latch [0:1];
    reg [15:0] din_latch  [0:1];
    reg  [1:0] oe_latch;
    reg  [1:0] we_latch;
    reg  [1:0] ds         [0:1];

    localparam [1:0] PORT_NONE = 2'd0;
    localparam [1:0] PORT_A    = 2'd1;    // PPU
    localparam [1:0] PORT_B    = 2'd2;    // CPU

    localparam [1:0] PORT_RV   = 2'd1;

    reg  [1:0]  port        [0:1];
    reg  [1:0]  next_port   [0:1];
    reg [21:0]  next_addr   [0:1];
    reg [15:0]  next_din    [0:1];
    reg  [1:0]  next_ds     [0:1];
    reg  [1:0]  next_we;
    reg  [1:0]  next_oe;

    // -------------------------------------------------------------------------
    // request detection: rising edge on oe/we, one pulse per assertion
    // -------------------------------------------------------------------------
    reg oeA_d, oeB_d, weA_d, weB_d;

    // read data byte selected out of the 32-bit DQ word (Verilog-2001: no
    // declarations inside unnamed blocks, so this lives at module scope)
    reg [7:0] dq_byte;
    wire reqA = (~oeA_d & oeA) || (~weA_d & weA);
    wire reqB = (~oeB_d & oeB) || (~weB_d & weB);

    reg clkref_r;
    always @(posedge clk) clkref_r <= clkref;

    // -------------------------------------------------------------------------
    // refresh scheduling
    // -------------------------------------------------------------------------
    reg [9:0] refresh_cnt;
    reg       need_refresh = 1'b0;

    // The deadline is *sticky*: once the 7.7 us mark is crossed it stays set
    // until an AUTO REFRESH is actually issued (which clears refresh_cnt).
    // Upstream only raises it for the 11 clocks between refresh_cnt == 501 and
    // the 9-bit counter wrapping back to 0, i.e. one single chance per refresh
    // period, taken only if the cycle[2] slot happens to be idle - a busy
    // cartridge bus can miss it indefinitely.  Making it sticky cannot delay a
    // NES-port access (the refresh uses the RV/idle slot at cycle[2], which is
    // skipped whenever port A/B or the RV port is actually using it), and it
    // guarantees the refresh happens at the first idle slot after the deadline.
    always @(posedge clk) begin
        if (~resetn)
            need_refresh <= 1'b0;
        else if (refresh_cnt == 0)
            need_refresh <= 1'b0;
        else if (refresh_cnt >= RFRSH_CYCLES)
            need_refresh <= 1'b1;
    end

    // -------------------------------------------------------------------------
    // NES ports (A = PPU, B = CPU): banks 0/1, B has priority.
    // Address map (22-bit byte address, as in sdram_sim.v / cart_mem.v):
    //   addr[21]    -> BA[0]                 (bank 0/1)
    //   addr[20:10] -> row address A[10:0]
    //   addr[9:2]   -> column address A[7:0]
    //   addr[1:0]   -> byte lane inside the 32-bit word (selects DQ byte + DQM)
    // -------------------------------------------------------------------------
    always @(*) begin
        next_port[0] = PORT_NONE;
        next_addr[0] = 0;
        next_we[0]   = 0;
        next_oe[0]   = 0;
        next_ds[0]   = 0;
        next_din[0]  = 0;
        if (reqB) begin
            next_port[0] = PORT_B;
            next_addr[0] = addrB;
            next_din[0]  = {dinB, dinB};
            next_ds[0]   = {addrB[0], ~addrB[0]};
            next_we[0]   = weB;
            next_oe[0]   = oeB;
        end else if (reqA) begin
            next_port[0] = PORT_A;
            next_addr[0] = addrA;
            next_din[0]  = {dinA, dinA};
            next_ds[0]   = {addrA[0], ~addrA[0]};
            next_we[0]   = weA;
            next_oe[0]   = oeA;
        end
    end

    // -------------------------------------------------------------------------
    // RV port: banks 2/3 (upstream: bank 2 only, see header change 4)
    //   next_addr[1] = {rv_addr, 1'b0}, so  [20]  = rv_addr[20]  -> BA[1]
    //                                       [19:10] = rv_addr[19:10] -> row (10 bits)
    //                                       [9:2]   = rv_addr[9:2]   -> column
    //                                       [1]     = rv_addr[1]     -> 16-bit half
    // Upstream pins BA to 2 and uses [20:10] as an 11-bit row; taking the top
    // row bit as the bank selector instead makes both banks 2 and 3 usable
    // (1 MB each, 2 MB total - the same capacity, no more aliasing).
    // -------------------------------------------------------------------------
    wire [1:0]  rv_ba  = {1'b1, next_addr[1][20]};
    wire [10:0] rv_row = {1'b0, next_addr[1][19:10]};

    always @(*) begin
        next_port[1] = PORT_NONE;
        next_addr[1] = 0;
        next_we[1]   = 0;
        next_oe[1]   = 0;
        next_ds[1]   = 0;
        next_din[1]  = 0;
        if (rv_req ^ rv_req_ack) begin
            next_port[1] = PORT_RV;
            next_addr[1] = {rv_addr, 1'b0};
            next_we[1]   = rv_we;
            next_oe[1]   = ~rv_we;
            next_din[1]  = rv_din;
            next_ds[1]   = rv_ds;
        end
    end

    // -------------------------------------------------------------------------
    // SDRAM state machine
    // -------------------------------------------------------------------------
    always @(posedge clk) begin
        if (~resetn) begin
            busy        <= 1'b1;
            rv_req_ack  <= 1'b0;     // change 6: upstream leaves this un-reset
            refresh_cnt <= 10'd0;    // change 8: ditto (stays X in simulation)
            dq_oen      <= 1'b1;
            SDRAM_DQM <= {DQM_SIZE{1'b1}};
            normal    <= 1'b0;
            setup     <= 1'b0;
        end else begin
            // defaults: NOP, DQ released, all byte lanes masked
            dq_oen    <= 1'b1;
            SDRAM_DQM <= {DQM_SIZE{1'b1}};
            cmd       <= CMD_NOP;

            // ---- 200 us power-on delay has expired -> start init ------------
            if (~normal && ~setup && cfg_now) begin
                setup <= 1'b1;
                cycle <= 17'd1;
            end

            // ---- initialisation sequence ------------------------------------
            if (setup) begin
                cycle <= {cycle[15:0], 1'b0};       // shift the init one-hot

                if (cycle[0]) begin                 // PRECHARGE ALL
                    cmd       <= CMD_PreCharge;
                    a[10]     <= 1'b1;
                    SDRAM_BA  <= 2'b00;
                end
                if (cycle[T_RP]) begin              // AUTO REFRESH #1
                    cmd <= CMD_AutoRefresh;
                end
                if (cycle[T_RP + T_RC]) begin       // AUTO REFRESH #2
                    cmd <= CMD_AutoRefresh;
                end
                if (cycle[T_RP + T_RC + T_RC]) begin // MODE REGISTER SET (CL2, BL1)
                    cmd      <= CMD_SetModeReg;
                    a[10:0]  <= MODE_REG;
                    SDRAM_BA <= 2'b00;
                end
                if (cycle[T_RP + T_RC + T_RC + T_MRD]) begin
                    setup  <= 1'b0;
                    normal <= 1'b1;
                    cycle  <= 17'd1;
                    busy   <= 1'b0;                 // init + config done
                end
            end

            // ---- normal operation -------------------------------------------
            if (normal) begin
                // Phase lock to clkref: the rising edge forces cycle[5], so
                // cycle[0] (the RAS slot) always lands 2 fclk later, inside the
                // clkref==1 half period.  Everything else free-runs.
                if (clkref & ~clkref_r)
                    cycle[5:0] <= 6'b10_0000;
                else
                    cycle[5:0] <= {cycle[4:0], cycle[5]};

                if (refresh_cnt != 10'h3FF)     // saturate, do not wrap
                    refresh_cnt <= refresh_cnt + 10'd1;

                // ---- RAS: NES ports (cycle 0) --------------------------------
                if (cycle[0]) begin
                    port[0] <= next_port[0];
                    oeA_d <= oeA_d & oeA;  weA_d <= weA_d & weA;
                    oeB_d <= oeB_d & oeB;  weB_d <= weB_d & weB;
                    if (next_port[0] == PORT_A) begin
                        oeA_d <= oeA;  weA_d <= weA;
                    end
                    if (next_port[0] == PORT_B) begin
                        oeB_d <= oeB;  weB_d <= weB;
                    end
                    {we_latch[0], oe_latch[0]} <= {next_we[0], next_oe[0]};
                    addr_latch[0] <= next_addr[0];
                    SDRAM_BA      <= next_addr[0][21];   // bank 0/1
                    din_latch[0]  <= next_din[0];
                    ds[0]         <= next_ds[0];
                    if (next_port[0] != PORT_NONE) cmd <= CMD_BankActivate;
                    a <= next_addr[0][20:10];            // row address
                end

                // ---- RAS: RV port (cycle 2), or AUTO REFRESH when idle -------
                if (cycle[2]) begin
                    port[1] <= next_port[1];
                    {we_latch[1], oe_latch[1]} <= {next_we[1], next_oe[1]};
                    addr_latch[1] <= next_addr[1];
                    a             <= rv_row;
                    SDRAM_BA      <= rv_ba;                      // bank 2/3
                    din_latch[1]  <= next_din[1];
                    ds[1]         <= next_ds[1];
                    if (next_port[1] != PORT_NONE) begin
                        cmd <= CMD_BankActivate;
                    end else if (!we_latch[0] && !oe_latch[0] &&
                                 !we_latch[1] && !oe_latch[1] && need_refresh) begin
                        refresh_cnt <= 0;
                        cmd         <= CMD_AutoRefresh;
                    end
                end

                // ---- CAS: NES ports (cycle 1) --------------------------------
                if (cycle[1] && (oe_latch[0] || we_latch[0])) begin
                    cmd      <= we_latch[0] ? CMD_Write : CMD_Read;
                    SDRAM_BA <= addr_latch[0][21];
                    a        <= addr_latch[0][9:2];      // 8 column bits (A0-A7)
                    a[10]    <= 1'b1;                    // auto precharge
                    if (we_latch[0]) begin
                        dq_oen    <= 1'b0;
                        // DQM[i] masks DQ[8i+7:8i]; the 8-bit NES datum is
                        // replicated into all four lanes and exactly one lane
                        // is unmasked, selected by addr[1:0].
                        SDRAM_DQM <= addr_latch[0][1] ? {~ds[0], 2'b11}
                                                      : {2'b11, ~ds[0]};
                        dq_out    <= {din_latch[0], din_latch[0]};
                    end else begin
                        SDRAM_DQM <= {DQM_SIZE{1'b0}};   // all lanes on
                    end
                end

                // ---- CAS: RV port (cycle 4) ----------------------------------
                if (cycle[4] && (oe_latch[1] || we_latch[1])) begin
                    cmd      <= we_latch[1] ? CMD_Write : CMD_Read;
                    SDRAM_BA <= rv_ba;
                    a        <= addr_latch[1][9:2];
                    a[10]    <= 1'b1;                    // auto precharge
                    if (we_latch[1]) begin
                        dq_oen    <= 1'b0;
                        SDRAM_DQM <= addr_latch[1][1] ? {~ds[1], 2'b11}
                                                      : {2'b11, ~ds[1]};
                        dq_out    <= {din_latch[1], din_latch[1]};
                    end else begin
                        SDRAM_DQM <= {DQM_SIZE{1'b0}};
                    end
                    rv_req_ack <= rv_req;                // ack the request
                end

                // ---- read data capture, NES ports (cycle 4) ------------------
                // CL2: data launched by the DRAM at the 2nd clock after the
                // READ command, sampled here on the following (3rd) fclk edge,
                // which is where the DRAM clock phase puts the valid window.
                if (cycle[4] && oe_latch[0]) begin
                    case (addr_latch[0][1:0])
                        2'd0: dq_byte = dq_in[7:0];
                        2'd1: dq_byte = dq_in[15:8];
                        2'd2: dq_byte = dq_in[23:16];
                        2'd3: dq_byte = dq_in[31:24];
                    endcase
                    case (port[0])
                        PORT_A:  doutA <= dq_byte;
                        PORT_B:  doutB <= dq_byte;
                        default: ;
                    endcase
                end

                // ---- read data capture, RV port (cycle 1) --------------------
                if (cycle[1] && oe_latch[1])
                    rv_dout <= addr_latch[1][1] ? dq_in[31:16] : dq_in[15:0];
            end
        end
    end

    // -------------------------------------------------------------------------
    // 200 us power-on delay -> cfg_now pulse (starts the init sequence)
    // -------------------------------------------------------------------------
    reg [14:0] rst_cnt;
    reg        rst_done, rst_done_p1;

    always @(posedge clk) begin
        if (~resetn) begin
            rst_cnt     <= 15'd0;
            rst_done    <= 1'b0;
            rst_done_p1 <= 1'b0;
            cfg_now     <= 1'b0;
        end else begin
            rst_done_p1 <= rst_done;
            cfg_now     <= rst_done & ~rst_done_p1;   // rising edge detect
            if (rst_cnt != PWR_ON_CYCLES) begin
                rst_cnt  <= rst_cnt + 15'd1;
                rst_done <= 1'b0;
            end else begin
                rst_done <= 1'b1;
            end
        end
    end

endmodule
