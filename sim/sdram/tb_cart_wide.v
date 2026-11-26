// =============================================================================
// tb_cart_wide.v - self-checking iverilog bench for rtl/sdram/cart_sdram_wide.v
//
// What is on the bench
// --------------------
//   u_dut   : cart_sdram_wide, driven exactly like rtl/board/top.v drives it
//             (clk = clk_nes, clkref = clk_nes/2 square wave, byte addresses on
//             ports A and B, one-clk_nes request pulses in the clkref==1 phase).
//             The module instantiates the real sdram_clkgen (behavioural PLL
//             under -DSIMULATION) and the real sdram_ctrl.
//   u_dram  : sdram_model, the behavioural M12L64322A, clocked by the DUT's own
//             sdram_clk output, so PLL phase / CL2 / tAC are all exercised.
//             CS# is tied low and DQM is tied to 0 exactly like the XI050AB
//             baseboard, i.e. every write hits the whole 32-bit word - the
//             condition the one-byte-per-word map exists for.  CKE is gated by a
//             model-enable that comes up a couple of clk_nes after reset so the
//             model does not decode the X commands the controller presents while
//             resetn is low (a real part with CKE low ignores them).
//   u_rvc   : a SECOND, independent sdram_ctrl + sdram_model.  It exists only for
//             test [10]: measuring the RV ("RISC-V") channel's read latency, which
//             is the evidence for why DRAM banks 2/3 cannot back a NES-visible
//             region (see sim/sdram/README.md, "Phase 2").  Not connected to the
//             DUT in any way.
//
// Tests
// -----
//   1. init        : MRS once with CL2/BL1, after >=2 AUTO REFRESH and PRECHARGE
//                    ALL, busy released, >= 200 us power-on wait, no DRAM model
//                    command/timing violations.
//   2. regions     : for EVERY region of the map (PRG, CHR, VRAM, WRAM, SRAM,
//                    CHR-RAM, scratch): lowest and highest address written
//                    through port B and read back through B and through A, i.e.
//                    "write B -> read B", "write B -> read A" and "the two ends
//                    of the region do not alias each other" in one place.
//   3. adjacency   : two logically adjacent byte addresses written with
//                    different data and read back through both ports, INSIDE
//                    each region (X, X+1) and ACROSS every region boundary
//                    (last index of region i vs first index of region i+1,
//                    which are consecutive 32-bit words in the DRAM).
//   4. regression  : the save-RAM / CHR-RAM pair that ALIASED in cart_sdram.v
//                    (0x3C1800 and 0x3FE000 both landed on word 0xC7800 there)
//                    must be distinct in the new map.
//   5. ROM folding : PRG above 512 KB folds onto the 512 KB image and CHR above
//                    480 KB wraps inside the CHR window - both deliberate, both
//                    must NOT spill into the RAM window.
//   6. stamp       : a unique byte written to 32 addresses spread over the whole
//                    map (every region low/mid/high, both sides of every
//                    boundary), then read back through B and through A: any two
//                    aliasing addresses show up here as a wrong byte.
//   7. latency     : the NES 2-edge contract.  An isolated read must NOT show new
//                    data at 1 clk_nes edge and MUST show it at exactly 2, for
//                    both ports, checked against a primed and different previous
//                    value.
//   8. pipelined   : 16 back-to-back slots, one request per slot with the ports
//                    alternating, data checked at the fixed 2-edge offset.
//   9. DRAM health : zero model errors, one ACTIVE per READ/WRITE, refreshes ran,
//                    banks 0/1 only.
//  10. RV probe    : measured RV-channel read latency in clk_nes edges.  The
//                    bench PASSES when it is >= 3, i.e. it confirms banks 2/3 are
//                    NOT usable for the 2-edge NES contract.
//
// Run: see sim/sdram/README.md
// =============================================================================
`timescale 1ns / 1ps

module tb_cart_wide;

    // ---------------------------------------------------------------------
    // timing (the real board's numbers: clk_nes = 21.6346 MHz, fclk = 3x)
    // ---------------------------------------------------------------------
    localparam integer CLKIN_HZ = 21_634_615;
    localparam real    T_NES    = 1.0e9 / CLKIN_HZ;      // 46.2224 ns
    parameter  integer VERBOSE  = 1;
    // NES edges from the request edge to data visible on doutA/doutB
    localparam integer LAT_EDGES = 2;

    localparam integer PORT_A = 0;
    localparam integer PORT_B = 1;

    integer errors = 0;
    integer checks = 0;

    task automatic check(input [8*110:1] name, input integer ok);
        begin
            checks = checks + 1;
            if (ok) begin
                if (VERBOSE) $display("  ok    %0s", name);
            end else begin
                errors = errors + 1;
                $display("  FAIL  %0s   (@%0t ns)", name, $realtime);
            end
        end
    endtask

    // ---------------------------------------------------------------------
    // clocks
    // ---------------------------------------------------------------------
    reg clk_nes = 1'b1;
    always #(T_NES/2.0) clk_nes = ~clk_nes;

    reg clkref = 1'b0;
    always @(posedge clk_nes) clkref <= ~clkref;

    reg resetn = 1'b0;

    // ---------------------------------------------------------------------
    // NES-side bus (same shape as rtl/board/top.v)
    // ---------------------------------------------------------------------
    reg [21:0] addrA_tb = 0, addrB_tb = 0;
    reg [7:0]  dinA_tb  = 0, dinB_tb  = 0;
    reg        weA_tb   = 0, weB_tb   = 0;
    reg        oeA_tb   = 0, oeB_tb   = 0;
    wire [7:0] doutA_tb, doutB_tb;

    // ---------------------------------------------------------------------
    // DUT + behavioural DRAM
    // ---------------------------------------------------------------------
    wire [31:0] sdram_dq;
    wire [10:0] sdram_a;
    wire [1:0]  sdram_ba;
    wire        sdram_nwe, sdram_ncas, sdram_nras, sdram_clk;
    wire        dut_busy;

    cart_sdram_wide u_dut (
        .clk       (clk_nes),
        .resetn    (resetn),
        .clkref    (clkref),
        .addrA     (addrA_tb),
        .weA       (weA_tb),
        .dinA      (dinA_tb),
        .oeA       (oeA_tb),
        .doutA     (doutA_tb),
        .addrB     (addrB_tb),
        .weB       (weB_tb),
        .dinB      (dinB_tb),
        .oeB       (oeB_tb),
        .doutB     (doutB_tb),
        .init_busy (dut_busy),
        .sdram_dq  (sdram_dq),
        .sdram_a   (sdram_a),
        .sdram_ba  (sdram_ba),
        .sdram_nwe (sdram_nwe),
        .sdram_ncas(sdram_ncas),
        .sdram_nras(sdram_nras),
        .sdram_clk (sdram_clk)
    );

    wire        model_init_done;
    wire [10:0] model_mode_reg;
    wire [31:0] model_n_act, model_n_rd, model_n_wr, model_n_pre,
                model_n_ref, model_n_mrs, model_n_err;
    wire [3:0]  model_banks_used;

    // CKE stand-in: the board ties CKE high, but the model must not decode the
    // X commands the controller presents before its first post-reset clock.
    reg model_en = 1'b0;
    always @(posedge clk_nes)
        if (resetn === 1'b1) model_en <= 1'b1;

    sdram_model #(.VERBOSE(0)) u_dram (
        .clk         (sdram_clk),
        .cke         (model_en),        // board: CKE tied to 3V3
        .cs_n        (1'b0),            // board: CS# tied to GND
        .ras_n       (sdram_nras),
        .cas_n       (sdram_ncas),
        .we_n        (sdram_nwe),
        .ba          (sdram_ba),
        .a           (sdram_a),
        .dqm         (4'b0000),         // board: DQM[3:0] tied to GND
        .dq          (sdram_dq),
        .init_done   (model_init_done),
        .mode_reg    (model_mode_reg),
        .n_activate  (model_n_act),
        .n_read      (model_n_rd),
        .n_write     (model_n_wr),
        .n_precharge (model_n_pre),
        .n_refresh   (model_n_ref),
        .n_mrs       (model_n_mrs),
        .n_err       (model_n_err),
        .banks_used  (model_banks_used)
    );

    // ---------------------------------------------------------------------
    // reference model: NESTang sdram_sim.v (the model the NES core itself is
    // debugged against), on the SAME bus nets.  Used by the latency checks: the
    // DUT must make read data visible on exactly the same clk_nes edge as this
    // reference, which is the "2 clk edges" contract of rtl/board/cart_mem.v.
    // Its internal map is the flat 4 MB one, so only timing / same-address data
    // comparisons are meaningful - never the fold/wrap tests in [5].
    // ---------------------------------------------------------------------
    wire [7:0] ref_doutA, ref_doutB;

    sdram_ref_sim u_ref (
        .SDRAM_DQ   (), .SDRAM_A (), .SDRAM_DQM (), .SDRAM_BA (),
        .SDRAM_nCS  (), .SDRAM_nWE(), .SDRAM_nRAS(), .SDRAM_nCAS(),
        .SDRAM_CKE  (),
        .clk        (clk_nes),
        .resetn     (resetn),
        .clkref     (clkref),
        .busy       (),
        .addrA      (addrA_tb),
        .weA        (weA_tb),
        .dinA       (dinA_tb),
        .oeA        (oeA_tb),
        .doutA      (ref_doutA),
        .addrB      (addrB_tb),
        .weB        (weB_tb),
        .dinB       (dinB_tb),
        .oeB        (oeB_tb),
        .doutB      (ref_doutB),
        .rv_addr    (20'd0),
        .rv_din     (16'd0),
        .rv_ds      (2'd0),
        .rv_dout    (),
        .rv_req     (1'b0),
        .rv_req_ack (),
        .rv_we      (1'b0)
    );

    // ---------------------------------------------------------------------
    // test [10]: independent controller used only to measure RV read latency
    // ---------------------------------------------------------------------
    wire clk_sdram2, sdram_clk2, locked2, busy2;

    sdram_clkgen u_clk2 (
        .clk_nes   (clk_nes),
        .clk_sdram (clk_sdram2),
        .sdram_clk (sdram_clk2),
        .locked    (locked2)
    );

    reg  [20:1] rv_addr_p = 0;
    reg  [15:0] rv_din_p  = 0;
    reg  [1:0]  rv_ds_p   = 0;
    reg         rv_req_p  = 0, rv_we_p = 0;
    wire        rv_ack_p;
    wire [15:0] rv_dout_p;

    wire [31:0] dq2;
    wire [10:0] a2;
    wire [1:0]  ba2;
    wire        nwe2, ncas2, nras2;

    sdram_ctrl u_rvc (
        .SDRAM_DQ   (dq2),
        .SDRAM_A    (a2),
        .SDRAM_DQM  (),
        .SDRAM_BA   (ba2),
        .SDRAM_nCS  (),
        .SDRAM_nWE  (nwe2),
        .SDRAM_nRAS (nras2),
        .SDRAM_nCAS (ncas2),
        .SDRAM_CKE  (),
        .clk        (clk_sdram2),
        .resetn     (resetn & locked2),
        .clkref     (clkref),
        .busy       (busy2),
        .addrA      (22'd0), .weA (1'b0), .dinA (8'd0), .oeA (1'b0), .doutA (),
        .addrB      (22'd0), .weB (1'b0), .dinB (8'd0), .oeB (1'b0), .doutB (),
        .rv_addr    (rv_addr_p),
        .rv_din     (rv_din_p),
        .rv_ds      (rv_ds_p),
        .rv_dout    (rv_dout_p),
        .rv_req     (rv_req_p),
        .rv_req_ack (rv_ack_p),
        .rv_we      (rv_we_p)
    );

    reg model_en2 = 1'b0;
    always @(posedge clk_nes)
        if (resetn === 1'b1) model_en2 <= 1'b1;

    wire        m2_init_done;
    wire [10:0] m2_mode_reg;
    wire [31:0] m2_n_act, m2_n_rd, m2_n_wr, m2_n_pre, m2_n_ref, m2_n_mrs, m2_n_err;
    wire [3:0]  m2_banks_used;

    sdram_model #(.VERBOSE(0)) u_dram2 (
        .clk         (sdram_clk2),
        .cke         (model_en2),
        .cs_n        (1'b0),
        .ras_n       (nras2),
        .cas_n       (ncas2),
        .we_n        (nwe2),
        .ba          (ba2),
        .a           (a2),
        .dqm         (4'b0000),         // same baseboard tie-off
        .dq          (dq2),
        .init_done   (m2_init_done),
        .mode_reg    (m2_mode_reg),
        .n_activate  (m2_n_act),
        .n_read      (m2_n_rd),
        .n_write     (m2_n_wr),
        .n_precharge (m2_n_pre),
        .n_refresh   (m2_n_ref),
        .n_mrs       (m2_n_mrs),
        .n_err       (m2_n_err),
        .banks_used  (m2_banks_used)
    );

    // ---------------------------------------------------------------------
    // NES-side bus helpers (same protocol as sim/sdram/tb_sdram.v)
    // ---------------------------------------------------------------------
    // Returns right after the clk_nes posedge that starts a clkref==1 phase.
    task automatic phase1_start;
        begin
            @(negedge clk_nes);
            while (clkref !== 1'b0) @(negedge clk_nes);
            @(posedge clk_nes);
        end
    endtask

    task automatic bus_drive(input integer port, input [21:0] addr,
                             input we, input [7:0] din);
        begin
            if (port == PORT_A) begin
                addrA_tb = addr; dinA_tb = din;
                weA_tb = we;     oeA_tb = ~we;
            end else begin
                addrB_tb = addr; dinB_tb = din;
                weB_tb = we;     oeB_tb = ~we;
            end
        end
    endtask

    task automatic bus_release(input integer port);
        begin
            if (port == PORT_A) begin weA_tb = 0; oeA_tb = 0; end
            else                begin weB_tb = 0; oeB_tb = 0; end
        end
    endtask

    function [7:0] dout_of(input integer port);
        dout_of = (port == PORT_A) ? doutA_tb : doutB_tb;
    endfunction

    function [7:0] ref_of(input integer port);
        ref_of = (port == PORT_A) ? ref_doutA : ref_doutB;
    endfunction

    // data pattern: differs whenever a[7:0], a[15:8] or the cart region bits
    // differ - i.e. for every pair of addresses used below.  Always ODD, so it
    // can never collide with the even value 0x5A used to prime the output.
    function [7:0] dv(input [21:0] a);
        dv = (a[7:0] ^ a[15:8] ^ {2'b00, a[21:16]}) | 8'h01;
    endfunction

    // one isolated write in the clkref==1 phase
    task automatic nes_write(input integer port, input [21:0] addr, input [7:0] din);
        begin
            phase1_start;
            bus_drive(port, addr, 1'b1, din);
            @(posedge clk_nes);
            bus_release(port);
            repeat (3) @(posedge clk_nes);
        end
    endtask

    // one isolated read; checks the DUT data, the sdram_sim.v reference data and,
    // when WANT_LAT, that the DUT becomes valid on the same clk_nes edge as the
    // reference and that the edge is the 2-edge contract
    task automatic nes_read(input integer port, input [21:0] addr, input [7:0] exp,
                            input want_lat, input [8*110:1] name);
        reg [7:0] v, r, e1;
        integer n, ec, er;
        begin
            phase1_start;
            bus_drive(port, addr, 1'b0, 8'h00);
            @(posedge clk_nes);
            bus_release(port);
            v = 8'hxx; r = 8'hxx; e1 = 8'hxx; ec = -1; er = -1; n = 0;
            while ((n < 8) && ((ec < 0) || (er < 0))) begin
                @(posedge clk_nes);
                n = n + 1;
                if (n == 1) e1 = dout_of(port);
                v = dout_of(port);
                r = ref_of(port);
                if ((ec < 0) && (v === exp)) ec = n;
                if ((er < 0) && (r === exp)) er = n;
            end
            if (v !== exp)
                $display("        read addr=%06x port=%0d expected %02x, got %02x",
                         addr, port, exp, v);
            if (r !== exp)
                $display("        reference read addr=%06x port=%0d expected %02x, got %02x",
                         addr, port, exp, r);
            check(name, (v === exp));
            check("    sdram_sim.v reference returns the same byte", (r === exp));
            if (want_lat) begin
                check("    same clk_nes edge as sdram_sim.v",
                      (ec > 0) && (ec == er));
                check("    data valid 2 sampling edges after the request",
                      (ec == LAT_EDGES));
                check("    data NOT yet valid one edge earlier", (e1 !== exp));
            end
            repeat (3) @(posedge clk_nes);
        end
    endtask

    // read that only checks the DUT (used for the PRG fold / CHR wrap tests,
    // which deliberately read a DIFFERENT address than the one written)

    task automatic nes_read_noref(input integer port, input [21:0] addr,
                                  input [7:0] exp, input [8*110:1] name);
        reg [7:0] v;
        integer n;
        begin
            phase1_start;
            bus_drive(port, addr, 1'b0, 8'h00);
            @(posedge clk_nes);
            bus_release(port);
            v = 8'hxx; n = 0;
            while ((n < 8) && (v !== exp)) begin
                @(posedge clk_nes);
                n = n + 1;
                v = dout_of(port);
            end
            if (v !== exp)
                $display("        read addr=%06x port=%0d expected %02x, got %02x",
                         addr, port, exp, v);
            check(name, (v === exp));
            repeat (3) @(posedge clk_nes);
        end
    endtask

    // write through B, read back through B and A, plus "the two addresses do not
    // alias": the workhorse of tests [2]..[5]
    task automatic pair_test(input [8*110:1] name,
                             input [21:0] a0, input [21:0] a1);
        reg [7:0] v0, v1;
        begin
            v0 = dv(a0);
            v1 = dv(a1);
            if (VERBOSE) $display("  -- %0s: %06x=%02x  %06x=%02x", name, a0, v0, a1, v1);
            nes_write(PORT_B, a0, v0);
            nes_write(PORT_B, a1, v1);
            nes_read(PORT_B, a0, v0, 1'b0, "    write B -> read B, address 0 correct");
            nes_read(PORT_B, a1, v1, 1'b0, "    write B -> read B, address 1 correct (no alias)");
            nes_read(PORT_A, a0, v0, 1'b0, "    write B -> read A, address 0 correct");
            nes_read(PORT_A, a1, v1, 1'b0, "    write B -> read A, address 1 correct (no alias)");
        end
    endtask

    // prime doutX with an even known value (0x5A) and then measure one read
    localparam [21:0] PRIME_ADDR = 22'h000100;
    localparam [7:0]  PRIME_VAL  = 8'h5A;

    task automatic lat_test(input [8*110:1] name, input integer port, input [21:0] addr);
        begin
            nes_write(PORT_B, addr, dv(addr));
            nes_read (port, PRIME_ADDR, PRIME_VAL, 1'b0, "    prime dout for latency probe");
            nes_read (port, addr, dv(addr), 1'b1, name);
        end
    endtask

    // ---------------------------------------------------------------------
    // main sequence
    // ---------------------------------------------------------------------
    integer i, nbad, ns;
    reg [21:0] sa [0:31];
    reg [7:0]  sv [0:31];
    reg [21:0] pa [0:15];
    reg [7:0]  pv [0:15];

    initial begin
        $display("");
        $display("================================================================");
        $display(" tb_cart_wide : cart_sdram_wide (1 MB map) + M12L64322A model");
        $display(" clk_nes = %0.4f MHz, fclk = %0.4f MHz", 1000.0/T_NES, 3000.0/T_NES);
        $display("================================================================");

        repeat (8) @(posedge clk_nes);
        resetn <= 1'b1;

        // ---------------------------------------------------------------
        // [1] initialisation
        // ---------------------------------------------------------------
        $display("\n[1] power-on initialisation");
        wait (dut_busy === 1'b0);
        repeat (4) @(posedge clk_nes);
        check("busy released after init", dut_busy === 1'b0);
        check("DRAM saw a MODE REGISTER SET", model_init_done === 1'b1);
        check("mode register = CL2 / burst len 1 / sequential",
              model_mode_reg === {4'b0000, 3'b010, 1'b0, 3'b000});
        check("exactly one MODE REGISTER SET", model_n_mrs == 1);
        check("AUTO REFRESH before normal operation", model_n_ref >= 2);
        check("PRECHARGE ALL issued first", model_n_pre >= 1);
        check("no DRAM violations during init", model_n_err == 0);
        $display("      init completed at %0.1f us", $realtime/1000.0);
        check("power-on wait >= 200 us", $realtime >= 200000.0);

        // ---------------------------------------------------------------
        // [2] every region: lowest and highest address, both ports
        // ---------------------------------------------------------------
        $display("\n[2] each region: lowest + highest address, port B write / B+A read");
        pair_test("PRG ROM 512 KB",      22'h000000, 22'h07FFFF);
        pair_test("CHR ROM 480 KB",      22'h200000, 22'h277FFF);
        pair_test("VRAM 2 KB",           22'h300000, 22'h3007FF);
        pair_test("WRAM 2 KB",           22'h380000, 22'h3807FF);
        pair_test("SRAM 8 KB",           22'h3C0000, 22'h3C1FFF);
        pair_test("CHR-RAM 8 KB",        22'h3FE000, 22'h3FFFFF);
        pair_test("scratch window 4 KB", 22'h3E0000, 22'h3E0FFF);

        // ---------------------------------------------------------------
        // [3] logically adjacent byte addresses must not alias, inside each
        //     region and across every region boundary (the boundary pairs are
        //     consecutive 32-bit words in the DRAM)
        // ---------------------------------------------------------------
        $display("\n[3] adjacent addresses: inside regions and across boundaries");
        pair_test("PRG  adjacent bytes",        22'h000000, 22'h000001);
        pair_test("PRG  centre 4-byte group",   22'h040002, 22'h040003);
        pair_test("PRG->CHR boundary",          22'h07FFFF, 22'h200000);
        pair_test("CHR  adjacent bytes",        22'h200000, 22'h200001);
        pair_test("CHR  high 4-byte group",     22'h277FFC, 22'h277FFD);
        pair_test("CHR->VRAM boundary",         22'h277FFF, 22'h300000);
        pair_test("VRAM adjacent bytes",        22'h300000, 22'h300001);
        pair_test("VRAM hi->WRAM lo",           22'h3007FF, 22'h380000);
        pair_test("WRAM adjacent bytes",        22'h380000, 22'h380001);
        pair_test("WRAM hi->SRAM lo",           22'h3807FF, 22'h3C0000);
        pair_test("SRAM adjacent bytes",        22'h3C0000, 22'h3C0001);
        pair_test("SRAM hi->CHR-RAM lo",        22'h3C1FFF, 22'h3FE000);
        pair_test("CHR-RAM adjacent bytes",     22'h3FE000, 22'h3FE001);
        pair_test("CHR-RAM hi->scratch lo",     22'h3FFFFF, 22'h3E0000);
        pair_test("scratch adjacent bytes",     22'h3E0000, 22'h3E0001);

        // ---------------------------------------------------------------
        // [4] regression: the pair that ALIASED in cart_sdram.v
        //     0x3C1800 (save RAM offset 0x1800) and 0x3FE000 (CHR-RAM base)
        //     both mapped to word index 0xC7800 there.
        // ---------------------------------------------------------------
        $display("\n[4] regression: save-RAM/CHR-RAM pair that aliased in cart_sdram.v");
        pair_test("SRAM 0x3C1800 vs CHR-RAM 0x3FE000", 22'h3C1800, 22'h3FE000);

        // ---------------------------------------------------------------
        // [5] ROM folding: PRG > 512 KB folds, CHR > 480 KB wraps.  Both are
        //     deliberate (see the module header) and both must stay out of RAM.
        // ---------------------------------------------------------------
        $display("\n[5] ROM folding / wrapping stays inside its own window");
        nes_write(PORT_B, 22'h0F0000, 8'hC3);
        nes_read_noref(PORT_B, 22'h070000, 8'hC3, "PRG 0x0F0000 folds onto 0x070000");
        nes_write(PORT_B, 22'h070000, 8'h3C);
        nes_read_noref(PORT_B, 22'h0F0000, 8'h3C, "PRG fold is symmetric");
        nes_read_noref(PORT_B, 22'h200000, dv(22'h200000),
                       "PRG folding did not corrupt the CHR base");
        nes_write(PORT_B, 22'h278000, 8'h96);
        nes_read_noref(PORT_B, 22'h200000, 8'h96, "CHR 0x278000 wraps onto 0x200000");
        nes_read_noref(PORT_B, 22'h300000, dv(22'h300000),
                       "CHR wrapping did not corrupt the VRAM base");

        // ---------------------------------------------------------------
        // [6] stamp: unique byte per address, spread over the whole map,
        //     read back through B and through A
        // ---------------------------------------------------------------
        $display("\n[6] stamp test: unique byte at %0d addresses over the whole map", 30);
        ns = 0;
        // PRG
        sa[ns]=22'h000000; ns=ns+1;
        sa[ns]=22'h012345; ns=ns+1;
        sa[ns]=22'h07FFFE; ns=ns+1;
        // CHR
        sa[ns]=22'h200002; ns=ns+1;
        sa[ns]=22'h240000; ns=ns+1;
        sa[ns]=22'h277FFE; ns=ns+1;
        // VRAM
        sa[ns]=22'h300000; ns=ns+1;
        sa[ns]=22'h300400; ns=ns+1;
        sa[ns]=22'h3007FE; ns=ns+1;
        // WRAM
        sa[ns]=22'h380000; ns=ns+1;
        sa[ns]=22'h380400; ns=ns+1;
        sa[ns]=22'h3807FE; ns=ns+1;
        // SRAM (8 KB)
        sa[ns]=22'h3C0000; ns=ns+1;
        sa[ns]=22'h3C0800; ns=ns+1;
        sa[ns]=22'h3C1800; ns=ns+1;
        sa[ns]=22'h3C1FFE; ns=ns+1;
        // CHR-RAM (8 KB from 0x3FE000)
        sa[ns]=22'h3FE000; ns=ns+1;
        sa[ns]=22'h3FE800; ns=ns+1;
        sa[ns]=22'h3FF800; ns=ns+1;
        sa[ns]=22'h3FFFFE; ns=ns+1;
        // scratch window
        sa[ns]=22'h3E0000; ns=ns+1;
        sa[ns]=22'h3E0FFE; ns=ns+1;
        // both sides of every region boundary, one DRAM word apart
        sa[ns]=22'h07FFFF; ns=ns+1;
        sa[ns]=22'h200000; ns=ns+1;
        sa[ns]=22'h277FFF; ns=ns+1;
        sa[ns]=22'h3007FF; ns=ns+1;
        sa[ns]=22'h3807FF; ns=ns+1;
        sa[ns]=22'h3C1FFF; ns=ns+1;
        sa[ns]=22'h3FFFFF; ns=ns+1;
        sa[ns]=22'h3E0001; ns=ns+1;
        for (i = 0; i < ns; i = i + 1) sv[i] = 8'h07 + (i * 8'h0B);   // all distinct
        for (i = 0; i < ns; i = i + 1) nes_write(PORT_B, sa[i], sv[i]);
        nbad = errors;
        for (i = 0; i < ns; i = i + 1)
            nes_read(PORT_B, sa[i], sv[i], 1'b0, "    stamp read via port B");
        for (i = 0; i < ns; i = i + 1)
            nes_read(PORT_A, sa[i], sv[i], 1'b0, "    stamp read via port A");
        check("stamp: no address aliasing anywhere in the map", errors == nbad);
        if (VERBOSE) $display("      %0d addresses stamped, read back through both ports", ns);

        // ---------------------------------------------------------------
        // [7] the 2-edge latency contract, both ports, every region kind
        // ---------------------------------------------------------------
        $display("\n[7] NES latency contract: data valid exactly 2 clk_nes edges after the request");
        // prime value for the "data must not be valid one edge early" checks: an
        // EVEN byte, while every dv() expectation is odd, so it can never match
        nes_write(PORT_B, PRIME_ADDR, PRIME_VAL);
        lat_test("port B latency (PRG)",       PORT_B, 22'h012345);
        lat_test("port B latency (CHR)",       PORT_B, 22'h240000);
        lat_test("port B latency (VRAM)",      PORT_B, 22'h300400);
        lat_test("port B latency (SRAM)",      PORT_B, 22'h3C0000);
        lat_test("port A latency (CHR)",       PORT_A, 22'h240000);
        lat_test("port A latency (VRAM)",      PORT_A, 22'h300000);
        lat_test("port A latency (PRG hi)",    PORT_A, 22'h07FFFF);
        lat_test("port A latency (CHR-RAM)",   PORT_A, 22'h3FE000);

        // ---------------------------------------------------------------
        // [8] pipelined: one request per slot, ports alternating, data checked
        //     at the fixed 2-edge offset - the real NES cadence
        // ---------------------------------------------------------------
        $display("\n[8] pipelined NES cadence: 16 slots, port A/B alternating");
        begin : pipe
            integer k, pbad;
            for (k = 0; k < 16; k = k + 1) begin
                // walk across PRG, CHR, VRAM and SRAM so the run crosses regions
                case (k / 4)
                    0: pa[k] = 22'h000000 + k*22'h0401;
                    1: pa[k] = 22'h200000 + k*22'h0401;
                    2: pa[k] = 22'h300000 + k*22'h0001;
                    default: pa[k] = 22'h3C0000 + k*22'h0001;
                endcase
                pv[k] = (k * 8'h0D) + 8'h11;
            end
            for (k = 0; k < 16; k = k + 1)
                nes_write(k % 2, pa[k], pv[k]);
            repeat (4) @(posedge clk_nes);
            pbad = 0;
            for (k = 0; k < 16; k = k + 1) begin
                phase1_start;
                bus_drive(k % 2, pa[k], 1'b0, 8'h00);
                @(posedge clk_nes);
                bus_release(k % 2);
                repeat (LAT_EDGES - 2) @(posedge clk_nes);
                if (k >= 1) begin
                    checks = checks + 1;
                    if (dout_of((k-1) % 2) !== pv[k-1]) begin
                        errors = errors + 1; pbad = pbad + 1;
                        $display("  FAIL  slot %0d: %02x != %02x (addr %06x)",
                                 k-1, dout_of((k-1)%2), pv[k-1], pa[k-1]);
                    end
                end
            end
            phase1_start;
            repeat (LAT_EDGES - 1) @(posedge clk_nes);
            checks = checks + 1;
            if (dout_of(15 % 2) !== pv[15]) begin
                errors = errors + 1; pbad = pbad + 1;
                $display("  FAIL  slot 15 (drain): %02x != %02x", dout_of(15%2), pv[15]);
            end
            check("pipelined: every slot correct at the 2-edge offset", pbad == 0);
        end

        // ---------------------------------------------------------------
        // [9] DRAM health
        // ---------------------------------------------------------------
        $display("\n[9] DRAM bus health");
        $display("      ACTIVE %0d  READ %0d  WRITE %0d  PRECHARGE %0d  REFRESH %0d  MRS %0d  ERR %0d",
                 model_n_act, model_n_rd, model_n_wr, model_n_pre,
                 model_n_ref, model_n_mrs, model_n_err);
        check("no DRAM command/timing violations in the whole run", model_n_err == 0);
        check("one ACTIVE per READ/WRITE (every access auto-precharged)",
              model_n_act == model_n_rd + model_n_wr);
        check("refreshes were issued", model_n_ref > 0);
        check("only DRAM banks 0/1 used by the NES ports",
              (model_banks_used & 4'b1100) == 4'b0000);

        // ---------------------------------------------------------------
        // [10] Phase-2 evidence: measure the RV channel's read latency
        //      (banks 2/3 through the controller's second port).  This is why
        //      cart_sdram_wide does NOT route NES addresses there.
        // ---------------------------------------------------------------
        $display("\n[10] Phase-2 probe: RV channel (banks 2/3) read latency");
        wait (busy2 !== 1'b1);
        begin : rvprobe
            integer n;
            reg [15:0] got, e1, e2;
            // two different halfwords, halfword 0 of two different words, and
            // one access in DRAM bank 3 so both RV banks are exercised
            rv_xfer({1'b0, 10'd0, 8'd0, 1'b0}, 1'b1, 16'h1111, 2'b11);
            rv_xfer({1'b0, 10'd0, 8'd1, 1'b0}, 1'b1, 16'h2222, 2'b11);
            rv_xfer({1'b1, 10'd1023, 8'd255, 1'b0}, 1'b1, 16'hABCD, 2'b11);
            rv_xfer({1'b1, 10'd1023, 8'd255, 1'b0}, 1'b0, 16'h0000, 2'b11);
            check("RV bank-3 access returns its data", rv_dout_p === 16'hABCD);
            // prime rv_dout with the first value
            rv_xfer({1'b0, 10'd0, 8'd0, 1'b0}, 1'b0, 16'h0000, 2'b11);
            check("RV read returns the data written to banks 2/3", rv_dout_p === 16'h1111);

            // now drive a read exactly like a NES request (at the clkref rising
            // edge) and observe edges 1, 2, then when the data actually arrives
            phase1_start;
            rv_addr_p = {1'b0, 10'd0, 8'd1, 1'b0};   // holds 0x2222
            rv_we_p   = 1'b0;
            rv_req_p  = ~rv_req_p;
            @(posedge clk_nes); e1 = rv_dout_p;
            @(posedge clk_nes); e2 = rv_dout_p;
            got = rv_dout_p; n = 2;
            while ((n < 12) && (got !== 16'h2222)) begin
                @(posedge clk_nes);
                n = n + 1;
                got = rv_dout_p;
            end
            $display("      rv_dout after 1 edge = %04x, after 2 edges = %04x", e1, e2);
            $display("      new RV read data %04x visible %0d clk_nes edges after the request edge",
                     got, n);
            $display("      (the NES bus contract is %0d edges - the RV slot cannot make it)",
                     LAT_EDGES);
            check("RV read data correct", got === 16'h2222);
            check("RV read still shows the OLD value at 2 clk_nes edges (contract violation)",
                  (e1 !== 16'h2222) && (e2 !== 16'h2222));
            check("RV data is >= 1 clk_nes edge later than the NES 2-edge path",
                  (got === 16'h2222) && (n >= 4));
            $display("      RV probe DRAM: ACTIVE %0d READ %0d WRITE %0d REFRESH %0d ERR %0d",
                     m2_n_act, m2_n_rd, m2_n_wr, m2_n_ref, m2_n_err);
            check("RV probe: DRAM traffic is legal", (m2_n_err == 0) && (m2_n_rd >= 2));
            check("RV probe used DRAM banks 2/3", m2_banks_used == 4'b1100);
        end

        // ---------------------------------------------------------------
        // summary
        // ---------------------------------------------------------------
        $display("\n================================================================");
        if (errors == 0)
            $display(" PASS : %0d checks, 0 failures", checks);
        else
            $display(" FAIL : %0d checks, %0d failures", checks, errors);
        $display("================================================================");
        $finish;
    end

    // ---------------------------------------------------------------------
    // RV-port access helper for test [10] (toggle req/ack protocol)
    // ---------------------------------------------------------------------
    task automatic rv_xfer(input [20:1] addr, input we, input [15:0] din,
                           input [1:0] ds);
        integer n;
        begin
            rv_addr_p = addr;
            rv_din_p  = din;
            rv_ds_p   = ds;
            rv_we_p   = we;
            rv_req_p  = ~rv_req_p;                       // toggle = new request
            n = 0;
            while ((rv_ack_p !== rv_req_p) && (n < 32)) begin
                @(posedge clk_nes);
                n = n + 1;
            end
            check("  RV access acknowledged by the controller", (rv_ack_p === rv_req_p));
            repeat (4) @(posedge clk_nes);
        end
    endtask

    // watchdog
    initial begin
        #(5000000.0);   // 5 ms
        $display("\n FAIL : watchdog timeout");
        $finish;
    end

endmodule
