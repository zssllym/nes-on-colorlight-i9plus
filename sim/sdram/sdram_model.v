// =============================================================================
// sdram_model.v - behavioural M12L64322A (512K x 32 x 4 bank = 8 MB SDRAM)
//
// Enough of the real part to debug and self-check sdram_ctrl.v:
//   * command decode (ACTIVE / READ / WRITE / PRECHARGE / AUTO REFRESH /
//     MODE REGISTER SET / NOP / BURST TERMINATE), bank + row + column address
//     latching and auto precharge (A10 = 1);
//   * the real CL2 read latency: a READ issued on DRAM clock edge E drives DQ
//     from edge E+2 (burst length 1) for one clock, after tAC;
//   * per-byte DQM masking on writes (DQM[i] masks DQ[8i+7:8i]) and on reads;
//   * AUTO REFRESH counted, and used to enforce precharge-all-before-refresh
//     and the refresh recovery time; refresh contents are NOT simulated (the
//     array does not decay), so the model cannot catch a too-slow refresh rate;
//   * timing/illegal-command checking (tRCD, tRP, tRC, tMRD, ACTIVE-while-open,
//     refresh-while-open, mode-register sanity).  Violations increment `n_err`
//     and print a message - the testbench fails if n_err != 0.
//
// NOT modelled (see sim/sdram/README.md): true analog behaviour, real output
// hold time (the tri-state release is delayed by tAC instead of tOHZ, so only
// the *setup* side of the FPGA capture window is meaningful here), refresh
// decay, power-up/initialisation timing, DQM-to-data alignment at the part.
//
// The array is addressed exactly like the part: word index
//     {ba[1:0], row[10:0], col[7:0]}   ->  2M words of 32 bits
// Byte address used by the backdoor tasks:
//     {ba[1:0], row[10:0], col[7:0], byte[1:0]}   (23 bits, 8 MB)
// =============================================================================
`timescale 1ns / 1ps

module sdram_model #(
    parameter integer DATA_BITS = 32,
    parameter integer ROW_BITS  = 11,
    parameter integer COL_BITS  = 8,
    parameter integer BANK_BITS = 2,
    // CL2 data access time from clock, M12L64322A-7 datasheet = 5.5 ns max
    parameter real    T_AC  = 5.5,
    // Datasheet minimums as whole DRAM clock edges.  At fclk = 64.9038 MHz the
    // clock period is 15.407 ns, so:
    //   tRCD 15 ns -> 1 edge,  tRP 15 ns -> 1 edge,
    //   tRC  60 ns -> 4 edges (61.6 ns),  tMRD 12 ns -> 1 edge
    parameter integer CYC_RCD = 1,   // tRCD 15 ns
    parameter integer CYC_RP  = 1,   // tRP  15 ns
    parameter integer CYC_RC  = 4,   // tRC  60 ns
    parameter integer CYC_MRD = 1,   // tMRD 12 ns
    parameter         VERBOSE = 0
) (
    // DRAM pins (driven by sdram_clkgen.sdram_clk in the testbench)
    input  wire                clk,
    input  wire                cke,
    input  wire                cs_n,
    input  wire                ras_n,
    input  wire                cas_n,
    input  wire                we_n,
    input  wire [BANK_BITS-1:0] ba,
    input  wire [ROW_BITS-1:0]  a,
    input  wire [DATA_BITS/8-1:0] dqm,
    inout  wire [DATA_BITS-1:0] dq,

    // ---- status for the testbench -----------------------------------------
    output reg                    init_done,   // mode register programmed
    output reg  [10:0]            mode_reg,
    output reg  [31:0]            n_activate,
    output reg  [31:0]            n_read,
    output reg  [31:0]            n_write,
    output reg  [31:0]            n_precharge,
    output reg  [31:0]            n_refresh,
    output reg  [31:0]            n_mrs,
    output reg  [31:0]            n_err,
    output reg  [3:0]             banks_used   // bit b set once bank b was activated
);

    localparam integer NBANK = 1 << BANK_BITS;
    localparam integer NROW  = 1 << ROW_BITS;
    localparam integer NCOL  = 1 << COL_BITS;
    localparam integer NWORD = NBANK * NROW * NCOL;   // 2M words = 8 MB
    localparam integer NBYTE = DATA_BITS / 8;

    // -------------------------------------------------------------------------
    // storage
    // -------------------------------------------------------------------------
    reg [DATA_BITS-1:0] mem [0:NWORD-1];

    // -------------------------------------------------------------------------
    // bank state
    // -------------------------------------------------------------------------
    reg                 bank_open [0:NBANK-1];
    reg [ROW_BITS-1:0]  bank_row  [0:NBANK-1];
    integer             cyc;              // global cycle counter
    integer             cyc_cmd [0:NBANK-1];   // last command time per bank
    integer             cyc_pre [0:NBANK-1];   // last precharge time per bank
    integer             cyc_act [0:NBANK-1];   // last activate time per bank
    integer             cyc_refresh;
    integer             ap_cnt  [0:NBANK-1];   // auto-precharge countdown
    integer             mrd_cnt;

    // -------------------------------------------------------------------------
    // read data pipeline: command edge -> +1 -> +2 (DQ driven)
    // -------------------------------------------------------------------------
    reg [DATA_BITS-1:0] rd_pipe [0:2];
    reg                 rd_v    [0:2];
    reg [DATA_BITS/8-1:0] rd_dqm;

    integer i;

    // -------------------------------------------------------------------------
    // tri-state data bus, byte lane by byte lane (DQM masks per byte)
    // -------------------------------------------------------------------------
    genvar gb;
    generate
        for (gb = 0; gb < NBYTE; gb = gb + 1) begin : dq_lane
            // tAC applies to data appearing; the release edge is also delayed
            // by tAC (a documented simplification, see header).
            assign #(T_AC) dq[gb*8 +: 8] =
                (rd_v[2] && !rd_dqm[gb]) ? rd_pipe[2][gb*8 +: 8] : 8'hzz;
        end
    endgenerate

    wire [DATA_BITS-1:0] dq_in = dq;

    // -------------------------------------------------------------------------
    // helpers
    // -------------------------------------------------------------------------
    task automatic err(input [255:0] msg);
        begin
            n_err = n_err + 1;
            $display("SDRAM MODEL ERROR at cycle %0d: %0s", cyc, msg);
        end
    endtask

    function integer word_index(input [BANK_BITS-1:0] b,
                                input [ROW_BITS-1:0] r,
                                input [COL_BITS-1:0] c);
        word_index = (b * NROW + r) * NCOL + c;
    endfunction

    // backdoor access for the testbench (bypasses the pins/commands)
    task automatic preload(input [22:0] byte_addr, input [7:0] data);
        integer wi;
        begin
            wi = word_index(byte_addr[22:21], byte_addr[20:10], byte_addr[9:2]);
            mem[wi][byte_addr[1:0]*8 +: 8] = data;
        end
    endtask

    function [7:0] peek(input [22:0] byte_addr);
        integer wi;
        begin
            wi = word_index(byte_addr[22:21], byte_addr[20:10], byte_addr[9:2]);
            peek = mem[wi][byte_addr[1:0]*8 +: 8];
        end
    endfunction

    // -------------------------------------------------------------------------
    // main command engine
    // -------------------------------------------------------------------------
    initial begin
        cyc         = 0;
        init_done   = 1'b0;
        mode_reg    = 11'h0;
        n_activate  = 0; n_read  = 0; n_write = 0;
        banks_used  = 4'h0;
        n_precharge = 0; n_refresh = 0; n_mrs = 0; n_err = 0;
        mrd_cnt     = 0;
        cyc_refresh = -1000;
        rd_dqm      = 0;
        for (i = 0; i < NBANK; i = i + 1) begin
            bank_open[i] = 1'b0;
            bank_row[i]  = 0;
            cyc_cmd[i]   = -1000;
            cyc_pre[i]   = -1000;
            cyc_act[i]   = -1000;
            ap_cnt[i]    = 0;
        end
        rd_pipe[0] = 0; rd_pipe[1] = 0; rd_pipe[2] = 0;
        rd_v[0]    = 0; rd_v[1]    = 0; rd_v[2]    = 0;
    end

    always @(posedge clk) begin
        cyc <= cyc + 1;

        // shift read pipeline and auto-precharge / MRD countdowns every cycle
        rd_pipe[2] <= rd_pipe[1]; rd_pipe[1] <= rd_pipe[0];
        rd_v[2]    <= rd_v[1];    rd_v[1]    <= rd_v[0];
        rd_v[0]    <= 1'b0;

        for (i = 0; i < NBANK; i = i + 1) begin
            if (ap_cnt[i] != 0) begin
                ap_cnt[i] <= ap_cnt[i] - 1;
                if (ap_cnt[i] == 1) begin
                    bank_open[i] <= 1'b0;
                    cyc_pre[i]   <= cyc;
                end
            end
        end
        if (mrd_cnt != 0) mrd_cnt <= mrd_cnt - 1;

        if (cke) begin
            if (cs_n !== 1'b0) begin
                // DESELECT / NOP - nothing to do (X during reset counts as
                // deselect, which is what the real part sees with CS# high)
            end else begin
                case ({ras_n, cas_n, we_n})
                    // ---------------------------------------------------------
                    3'b011: begin   // BANK ACTIVATE
                        n_activate       <= n_activate + 1;
                        banks_used[ba]   <= 1'b1;
                        if (bank_open[ba])
                            err("ACTIVE to an already-open bank");
                        if (cyc - cyc_refresh < CYC_RC)
                            err("ACTIVE before refresh recovery (tRC)");
                        if (cyc - cyc_act[ba] < CYC_RC)
                            err("ACTIVE to same bank ACTIVE < tRC");
                        if (cyc - cyc_pre[ba] < CYC_RP)
                            err("ACTIVE < tRP after PRECHARGE");
                        if (mrd_cnt != 0)
                            err("ACTIVE < tMRD after MODE REGISTER SET");
                        bank_open[ba] <= 1'b1;
                        bank_row[ba]  <= a[ROW_BITS-1:0];
                        cyc_cmd[ba]   <= cyc;
                        cyc_act[ba]   <= cyc;
                        ap_cnt[ba]    <= 0;
                    end
                    // ---------------------------------------------------------
                    3'b010: begin   // PRECHARGE (A10 = 1 -> all banks)
                        n_precharge <= n_precharge + 1;
                        if (a[10]) begin
                            for (i = 0; i < NBANK; i = i + 1) begin
                                bank_open[i] <= 1'b0;
                                cyc_pre[i]   <= cyc;
                                ap_cnt[i]    <= 0;
                            end
                        end else begin
                            bank_open[ba] <= 1'b0;
                            cyc_pre[ba]   <= cyc;
                            ap_cnt[ba]    <= 0;
                        end
                    end
                    // ---------------------------------------------------------
                    3'b001: begin   // AUTO REFRESH
                        n_refresh <= n_refresh + 1;
                        if (cyc - cyc_refresh < CYC_RC)
                            err("AUTO REFRESH < tRC after previous refresh");
                        for (i = 0; i < NBANK; i = i + 1)
                            if (bank_open[i])
                                err("AUTO REFRESH with a bank still open");
                        cyc_refresh <= cyc;
                    end
                    // ---------------------------------------------------------
                    3'b000: begin   // MODE REGISTER SET (BA must be 0)
                        n_mrs   <= n_mrs + 1;
                        mode_reg <= a[10:0];
                        if (ba != 0)
                            err("MODE REGISTER SET with BA != 0");
                        if (a[6:4] != 3'd2)
                            err("mode register: CAS latency is not 2");
                        if (a[2:0] != 3'd0)
                            err("mode register: burst length is not 1");
                        init_done <= 1'b1;
                        mrd_cnt   <= CYC_MRD;
                    end
                    // ---------------------------------------------------------
                    3'b101: begin   // READ
                        n_read <= n_read + 1;
                        if (!bank_open[ba])
                            err("READ to a bank that is not active");
                        if (cyc - cyc_act[ba] < CYC_RCD)
                            err("READ < tRCD after ACTIVE");
                        if (mrd_cnt != 0)
                            err("READ < tMRD after MODE REGISTER SET");
                        rd_pipe[0] <= mem[word_index(ba, bank_row[ba], a[COL_BITS-1:0])];
                        rd_v[0]    <= 1'b1;
                        rd_dqm     <= dqm;
                        if (a[10]) begin     // auto precharge after CL + burst
                            ap_cnt[ba] <= 3;  // CL2 + BL1 -> precharge 3 clocks on
                            cyc_cmd[ba] <= cyc;
                        end
                    end
                    // ---------------------------------------------------------
                    3'b100: begin   // WRITE (burst length 1: DQ latched now)
                        n_write <= n_write + 1;
                        if (!bank_open[ba])
                            err("WRITE to a bank that is not active");
                        if (cyc - cyc_act[ba] < CYC_RCD)
                            err("WRITE < tRCD after ACTIVE");
                        if (mrd_cnt != 0)
                            err("WRITE < tMRD after MODE REGISTER SET");
                        for (i = 0; i < NBYTE; i = i + 1)
                            if (!dqm[i])
                                mem[word_index(ba, bank_row[ba], a[COL_BITS-1:0])][i*8 +: 8]
                                    <= dq_in[i*8 +: 8];
                        if (a[10]) begin
                            ap_cnt[ba]  <= 3;
                            cyc_cmd[ba] <= cyc;
                        end
                    end
                    // ---------------------------------------------------------
                    3'b110: begin   // BURST TERMINATE - irrelevant at BL=1
                        if (VERBOSE) $display("SDRAM MODEL: burst terminate ignored");
                    end
                    3'b111: begin   // NOP / DESELECT
                        // nothing to do; this is the bus idle state
                    end
                    default: begin
                        n_err = n_err + 1;
                        $display("SDRAM MODEL ERROR at cycle %0d: reserved command encoding {%b,%b,%b} cs_n=%b ba=%b a=%03x",
                                 cyc, ras_n, cas_n, we_n, cs_n, ba, a);
                    end
                endcase
            end
        end

        if (VERBOSE && !cs_n)
            $display("SDRAM @%0t: cmd=%b ba=%0d a=%03x dqm=%b dq=%08x",
                     $realtime, {ras_n, cas_n, we_n}, ba, a, dqm, dq_in);
    end

endmodule
