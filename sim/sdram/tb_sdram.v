// =============================================================================
// tb_sdram.v - self-checking iverilog testbench for rtl/sdram/sdram_ctrl.v
//
// What is on the bench
// --------------------
//   u_clk   : sdram_clkgen (SIMULATION behavioural PLL) -> clk_sdram + sdram_clk
//   u_ctrl  : the real controller, clocked by clk_sdram (3 x clk_nes)
//   u_dram  : sdram_model, the behavioural M12L64322A, clocked by sdram_clk, so
//             the DRAM clock phase, tAC and the CL2 latency are all exercised
//   u_ref   : sdram_ref_sim, the NESTang reference model (sdram_sim.v), clocked
//             by clk_nes with clkref toggling once per clk_nes cycle - exactly
//             the arrangement of the Verilator harness the NES core is debugged
//             in.  Both DUTs are driven from the *same* bus nets.
//
// Tests
// -----
//   1. init        : exactly one MODE REGISTER SET with CL2 / burst length 1,
//                    after >=2 AUTO REFRESH, controller releases busy, and the
//                    DRAM model reports no command/timing violations.
//   2. byte lanes  : the four byte lanes of one 32-bit word written one at a
//                    time (DQM masking) through port A and port B, read back,
//                    in both NES banks.
//   3. banks 2/3   : via the RISC-V port (NES ports are 22-bit = banks 0/1).
//   4. NES pattern : 64 back-to-back slots, port A / port B alternating, every
//                    request in the clkref==1 phase, i.e. the pipelined cadence
//                    of the real NES core.  Data is compared with the reference
//                    model at a fixed NES-edge offset, which is what proves the
//                    latency contract matches sdram_sim.v.
//   5. DRAM health : no model errors; one ACTIVE per READ/WRITE.
//
// Run: see sim/sdram/README.md
// =============================================================================
`timescale 1ns / 1ps

module tb_sdram;

    // ---------------------------------------------------------------------
    // timing
    // ---------------------------------------------------------------------
    localparam integer CLKIN_HZ = 21_634_615;        // clk_nes (720p build)
    localparam real    T_NES    = 1.0e9 / CLKIN_HZ;  // 46.2224 ns
    parameter  real    PHASE_DRAM_DEG = 225.0;       // DRAM clock phase vs clk_nes
    parameter  integer VERBOSE        = 1;
    parameter  integer N_SLOT         = 64;          // pipelined pattern length
    // NES edges from "request driven" to "data visible to a clk_nes sampler".
    // 2 edges = one slot.  Measured for both DUTs by the probe below.
    parameter  integer LAT_EDGES      = 2;

    integer errors = 0;
    integer checks = 0;

    // name: up to 24 characters; longer messages are built by the caller
    task automatic check(input [8*56:1] name, input integer ok);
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
    // clocks: clk_nes rises at k*T_NES (the t=0 convention sdram_clkgen's
    // behavioural PLL phase offsets assume)
    // ---------------------------------------------------------------------
    reg clk_nes = 1'b1;
    always #(T_NES/2.0) clk_nes = ~clk_nes;

    reg clkref = 1'b0;
    always @(posedge clk_nes) clkref <= ~clkref;

    reg resetn = 1'b0;

    wire clk_sdram, sdram_clk, locked;

    sdram_clkgen #(
        .CLKIN_HZ    (CLKIN_HZ),
        .PHASE_FCLK  (90.0),
        .PHASE_DRAM  (PHASE_DRAM_DEG)
    ) u_clk (
        .clk_nes   (clk_nes),
        .clk_sdram (clk_sdram),
        .sdram_clk (sdram_clk),
        .locked    (locked)
    );

    // ---------------------------------------------------------------------
    // NES-side bus (shared by the controller and the reference model)
    // ---------------------------------------------------------------------
    reg [21:0] addrA_tb = 0, addrB_tb = 0;
    reg [7:0]  dinA_tb  = 0, dinB_tb  = 0;
    reg        weA_tb   = 0, weB_tb   = 0;
    reg        oeA_tb   = 0, oeB_tb   = 0;

    reg [20:1] rv_addr_tb = 0;
    reg [15:0] rv_din_tb  = 0;
    reg [1:0]  rv_ds_tb   = 0;
    reg        rv_req_tb  = 0, rv_we_tb = 0;
    wire       rv_ack;

    // ---------------------------------------------------------------------
    // DUT: controller + behavioural DRAM
    // ---------------------------------------------------------------------
    wire [31:0] sdram_dq;
    wire [10:0] sdram_a;
    wire [3:0]  sdram_dqm;
    wire [1:0]  sdram_ba;
    wire        sdram_cs_n, sdram_we_n, sdram_ras_n, sdram_cas_n, sdram_cke;

    wire        ctrl_busy;
    wire [7:0]  ctrl_doutA, ctrl_doutB;
    wire [15:0] ctrl_rv_dout;

    sdram_ctrl u_ctrl (
        .SDRAM_DQ   (sdram_dq),
        .SDRAM_A    (sdram_a),
        .SDRAM_DQM  (sdram_dqm),
        .SDRAM_BA   (sdram_ba),
        .SDRAM_nCS  (sdram_cs_n),
        .SDRAM_nWE  (sdram_we_n),
        .SDRAM_nRAS (sdram_ras_n),
        .SDRAM_nCAS (sdram_cas_n),
        .SDRAM_CKE  (sdram_cke),
        .clk        (clk_sdram),
        .resetn     (resetn & locked),
        .clkref     (clkref),
        .busy       (ctrl_busy),
        .addrA      (addrA_tb),
        .weA        (weA_tb),
        .dinA       (dinA_tb),
        .oeA        (oeA_tb),
        .doutA      (ctrl_doutA),
        .addrB      (addrB_tb),
        .weB        (weB_tb),
        .dinB       (dinB_tb),
        .oeB        (oeB_tb),
        .doutB      (ctrl_doutB),
        .rv_addr    (rv_addr_tb),
        .rv_din     (rv_din_tb),
        .rv_ds      (rv_ds_tb),
        .rv_dout    (ctrl_rv_dout),
        .rv_req     (rv_req_tb),
        .rv_req_ack (rv_ack),
        .rv_we      (rv_we_tb)
    );

    wire        model_init_done;
    wire [10:0] model_mode_reg;
    wire [31:0] model_n_act, model_n_rd, model_n_wr, model_n_pre, model_n_ref,
                model_n_mrs, model_n_err;
    wire [3:0]  model_banks_used;

    sdram_model #(.VERBOSE(0)) u_dram (
        .clk         (sdram_clk),
        .cke         (sdram_cke),
        .cs_n        (sdram_cs_n),
        .ras_n       (sdram_ras_n),
        .cas_n       (sdram_cas_n),
        .we_n        (sdram_we_n),
        .ba          (sdram_ba),
        .a           (sdram_a),
        .dqm         (sdram_dqm),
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
    // reference model (NESTang sdram_sim.v), clk = clk_nes as in sim_top.sv
    // ---------------------------------------------------------------------
    wire [7:0] ref_doutA, ref_doutB;

    sdram_ref_sim u_ref (
        .SDRAM_DQ   (),
        .SDRAM_A    (),
        .SDRAM_DQM  (),
        .SDRAM_BA   (),
        .SDRAM_nCS  (),
        .SDRAM_nWE  (),
        .SDRAM_nRAS (),
        .SDRAM_nCAS (),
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
        .rv_addr    (rv_addr_tb),
        .rv_din     (rv_din_tb),
        .rv_ds      (rv_ds_tb),
        .rv_dout    (),
        .rv_req     (rv_req_tb),
        .rv_req_ack (),
        .rv_we      (rv_we_tb)
    );

    // ---------------------------------------------------------------------
    // NES-side driver helpers
    // ---------------------------------------------------------------------
    // Returns right after the clk_nes posedge that starts a clkref==1 phase.
    task automatic phase1_start;
        begin
            @(negedge clk_nes);                         // clkref settled here
            while (clkref !== 1'b0) @(negedge clk_nes); // current phase is 0
            @(posedge clk_nes);                         // next phase is clkref==1
        end
    endtask

    task automatic bus_drive(input integer port, input [21:0] addr,
                             input we, input [7:0] din);
        begin
            if (port == 0) begin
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
            if (port == 0) begin weA_tb = 0; oeA_tb = 0; end
            else           begin weB_tb = 0; oeB_tb = 0; end
        end
    endtask

    function [7:0] pat(input integer i);
        pat = 8'hA5 ^ (i * 8'h13);
    endfunction

    function [7:0] dout_of(input integer which, input integer port);
        begin
            if (which == 0) dout_of = (port == 0) ? ctrl_doutA : ctrl_doutB;
            else            dout_of = (port == 0) ? ref_doutA  : ref_doutB;
        end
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

    // one isolated read: checks controller data, reference-model data and that
    // both become visible on the same clk_nes edge
    task automatic nes_read(input integer port, input [21:0] addr, input [7:0] exp);
        reg [7:0] vc, vr;
        integer n, gc, gr, ec, er;
        begin
            phase1_start;
            bus_drive(port, addr, 1'b0, 8'h00);
            @(posedge clk_nes);
            bus_release(port);

            gc = 0; gr = 0; ec = -1; er = -1; n = 0;
            vc = 8'hxx; vr = 8'hxx;
            while ((n < 8) && (ec < 0 || er < 0)) begin
                @(posedge clk_nes);
                n = n + 1;
                vc = dout_of(0, port);
                vr = dout_of(1, port);
                if (ec < 0 && vc === exp) begin ec = n; gc = 1; end
                if (er < 0 && vr === exp) begin er = n; gr = 1; end
            end

            if (!gc || vc !== exp)
                $display("        read addr=%06x port=%0d expected %02x, controller gave %02x",
                         addr, port, exp, vc);
            if (!gr || vr !== exp)
                $display("        read addr=%06x port=%0d expected %02x, reference gave %02x",
                         addr, port, exp, vr);
            check("isolated read, controller data", gc && (vc === exp));
            check("isolated read, reference data",  gr && (vr === exp));
            check("isolated read, same edge as ref", (ec > 0) && (ec == er));
            if (VERBOSE && ec > 0) begin
                if (ec == LAT_EDGES)
                    $display("        addr=%06x port=%0d: ctrl and ref both valid %0d clk_nes edges after the request edge",
                             addr, port, ec);
                else
                    $display("        addr=%06x port=%0d: ctrl and ref both valid %0d clk_nes edges after the request edge (expected %0d!)",
                             addr, port, ec, LAT_EDGES);
            end
        end
    endtask

    // one RISC-V-port access (banks 2/3); rv_req/rv_req_ack is a toggle pair
    task automatic rv_access(input [20:1] addr, input we, input [15:0] din,
                             input [1:0] ds, input [15:0] exp, input [199:0] tag);
        integer n;
        begin
            rv_addr_tb = addr;
            rv_din_tb  = din;
            rv_ds_tb   = ds;
            rv_we_tb   = we;
            rv_req_tb  = ~rv_req_tb;            // toggle = one new request
            n = 0;
            while ((rv_ack !== rv_req_tb) && n < 16) begin
                @(posedge clk_nes);
                n = n + 1;
            end
            if (rv_ack !== rv_req_tb)
                $display("        rv access %0s: no ack (addr %05x)", tag, addr);
            check("rv access acknowledged", (rv_ack === rv_req_tb));
            repeat (3) @(posedge clk_nes);
            if (!we) begin
                if (ctrl_rv_dout !== exp)
                    $display("        rv read %0s (addr %05x): rv_dout = %04x, expected %04x",
                             tag, addr, ctrl_rv_dout, exp);
                check("rv read data", (ctrl_rv_dout === exp));
            end
        end
    endtask

    // ---------------------------------------------------------------------
    // main sequence
    // ---------------------------------------------------------------------
    localparam PORT_A = 0;
    localparam PORT_B = 1;

    integer i, b, lane, diffs, bad;
    reg [21:0] a;
    reg [7:0]  d;
    reg [21:0] saddr [0:255];
    reg [7:0]  sdata [0:255];

    initial begin
        $display("");
        $display("================================================================");
        $display(" tb_sdram : sdram_ctrl + M12L64322A model vs NESTang reference");
        $display(" clk_nes = %0.4f MHz, fclk = %0.4f MHz, DRAM clock phase = %0.1f deg",
                 1000.0/T_NES, 3000.0/T_NES, PHASE_DRAM_DEG);
        $display("================================================================");

        repeat (8) @(posedge clk_nes);
        resetn <= 1'b1;

        // ---------------------------------------------------------------
        // 1. initialisation
        // ---------------------------------------------------------------
        $display("\n[1] power-on initialisation");
        wait (!ctrl_busy);
        repeat (4) @(posedge clk_nes);
        check("controller released busy after init", ctrl_busy === 1'b0);
        check("DRAM saw a MODE REGISTER SET", model_init_done === 1'b1);
        check("mode register = CL2 / burst len 1 / seq",
              model_mode_reg === {4'b0000, 3'b010, 1'b0, 3'b000});
        check("exactly one MODE REGISTER SET", model_n_mrs == 1);
        check("AUTO REFRESH before normal operation", model_n_ref >= 2);
        check("PRECHARGE ALL issued first", model_n_pre >= 1);
        check("no DRAM command/timing violations during init", model_n_err == 0);
        $display("      init completed at %0.1f us", $realtime/1000.0);
        check("power-on wait >= 200 us", $realtime >= 200000.0);

        // ---------------------------------------------------------------
        // 2. byte lanes (DQM masking) through both NES ports
        // ---------------------------------------------------------------
        $display("\n[2] 8-bit writes into a 32-bit word (DQM byte masking)");
        for (b = 0; b < 2; b = b + 1) begin
            for (lane = 0; lane < 4; lane = lane + 1) begin
                a = {b[0], 11'd1000 + b[0], 8'd77, 2'b00} + lane[1:0];
                d = pat(b*4 + lane);
                nes_write(lane[0] ? PORT_B : PORT_A, a, d);
            end
            for (lane = 0; lane < 4; lane = lane + 1) begin
                a = {b[0], 11'd1000 + b[0], 8'd77, 2'b00} + lane[1:0];
                d = pat(b*4 + lane);
                nes_read(lane[0] ? PORT_B : PORT_A, a, d);
            end
        end
        // walking-one over one word: 01,02,04,08 in lanes 0..3
        a = {1'b0, 11'd3, 8'd9, 2'b00};
        for (lane = 0; lane < 4; lane = lane + 1)
            nes_write(PORT_A, a + lane[1:0], 8'h01 << lane);
        for (lane = 0; lane < 4; lane = lane + 1)
            nes_read(PORT_B, a + lane[1:0], 8'h01 << lane);
        check("no DRAM violations in byte-lane test", model_n_err == 0);

        // ---------------------------------------------------------------
        // 3. banks 2 and 3 through the RISC-V port
        // ---------------------------------------------------------------
        $display("\n[3] banks 2/3 via the RISC-V port");
        // rv_addr layout: {bank_hi, row[9:0], col[7:0], half}
        rv_access({1'b0, 10'd0,    8'd0,   1'b0}, 1'b1, 16'h1234, 2'b11, 16'h0000, "bank2 write");
        rv_access({1'b1, 10'd1023, 8'd255, 1'b0}, 1'b1, 16'hABCD, 2'b11, 16'h0000, "bank3 write");
        rv_access({1'b0, 10'd0,    8'd0,   1'b0}, 1'b0, 16'h0000, 2'b11, 16'h1234, "bank2 read");
        rv_access({1'b1, 10'd1023, 8'd255, 1'b0}, 1'b0, 16'h0000, 2'b11, 16'hABCD, "bank3 read");
        // DQM byte masking on the RV path: fill a half word, then overwrite
        // only its low byte (ds = 2'b01).  The upper byte must survive.
        rv_access({1'b0, 10'd5,    8'd5,   1'b0}, 1'b1, 16'hFF00, 2'b11, 16'h0000, "bank2 ds=11 write");
        rv_access({1'b0, 10'd5,    8'd5,   1'b0}, 1'b1, 16'h55AA, 2'b01, 16'h0000, "bank2 ds=01 write");
        rv_access({1'b0, 10'd5,    8'd5,   1'b0}, 1'b0, 16'h0000, 2'b11, 16'hFFAA, "bank2 ds=01 read");
        check("no DRAM violations in bank2/3 test", model_n_err == 0);

        // ---------------------------------------------------------------
        // 4. pipelined NES pattern: one request per slot, port A / port B
        //    alternating, all in the clkref==1 phase
        // ---------------------------------------------------------------
        $display("\n[4] NES pattern: %0d alternating port A/B slots, 1 request/slot", N_SLOT);
        for (i = 0; i < N_SLOT; i = i + 1) begin
            a = 22'd0;
            a[21]     = 1'b0;                   // NES ports: banks 0/1
            a[20]     = (i / 32) % 2;           // alternate bank 0 / bank 1
            a[19:10]  = (i * 37 + 11) % 1024;   // rows (row[10] stays 0)
            a[9:2]    = (i * 13 + 3) % 256;
            a[1:0]    = 2'b00;
            saddr[i] = a;
            sdata[i] = pat(i);
        end

        // 4a. fill: one write per slot, alternating ports
        for (i = 0; i < N_SLOT; i = i + 1) begin
            phase1_start;
            bus_drive(i % 2, saddr[i], 1'b1, sdata[i]);
            @(posedge clk_nes);
            bus_release(i % 2);
        end
        repeat (4) @(posedge clk_nes);

        // 4b. read back, pipelined: slot i is issued in slot i and slot i-1's
        //     data is checked LAT_EDGES-1 clk_nes edges later, at the same
        //     offset for the controller and for the reference model.
        bad = 0; diffs = 0;
        for (i = 0; i < N_SLOT; i = i + 1) begin
            phase1_start;
            bus_drive(i % 2, saddr[i], 1'b0, 8'h00);
            @(posedge clk_nes);
            bus_release(i % 2);
            repeat (LAT_EDGES - 2) @(posedge clk_nes);
            if (i >= 1) begin
                checks = checks + 1;
                if (dout_of(0, (i-1) % 2) !== sdata[i-1]) begin
                    errors = errors + 1; bad = bad + 1;
                    $display("  FAIL  slot %0d: controller %02x != %02x (addr %06x)",
                             i-1, dout_of(0, (i-1)%2), sdata[i-1], saddr[i-1]);
                end
                checks = checks + 1;
                if (dout_of(1, (i-1) % 2) !== sdata[i-1]) begin
                    errors = errors + 1; bad = bad + 1;
                    $display("  FAIL  slot %0d: reference %02x != %02x",
                             i-1, dout_of(1, (i-1)%2), sdata[i-1]);
                end
                checks = checks + 1;
                if (dout_of(0, (i-1)%2) !== dout_of(1, (i-1)%2)) begin
                    errors = errors + 1; diffs = diffs + 1;
                    $display("  FAIL  slot %0d: controller %02x != reference %02x",
                             i-1, dout_of(0, (i-1)%2), dout_of(1, (i-1)%2));
                end
            end
        end
        // drain the last slot
        phase1_start;
        repeat (LAT_EDGES - 1) @(posedge clk_nes);
        checks = checks + 1;
        if (dout_of(0, (N_SLOT-1) % 2) !== sdata[N_SLOT-1]) begin
            errors = errors + 1; bad = bad + 1;
            $display("  FAIL  slot %0d (drain): controller %02x != %02x",
                     N_SLOT-1, dout_of(0, (N_SLOT-1)%2), sdata[N_SLOT-1]);
        end
        checks = checks + 1;
        if (dout_of(1, (N_SLOT-1) % 2) !== sdata[N_SLOT-1]) begin
            errors = errors + 1; bad = bad + 1;
            $display("  FAIL  slot %0d (drain): reference %02x != %02x",
                     N_SLOT-1, dout_of(1, (N_SLOT-1)%2), sdata[N_SLOT-1]);
        end

        check("all four DRAM banks were used", model_banks_used == 4'hF);
        check("NES pattern: controller data correct in every slot", bad == 0);
        check("NES pattern: controller output == reference model in every slot", diffs == 0);
        $display("      %0d slots checked, %0d controller/reference data differences",
                 N_SLOT, diffs);

        // ---------------------------------------------------------------
        // 5. refresh cadence with an idle cartridge bus
        // ---------------------------------------------------------------
        $display("\n[5] refresh cadence (bus idle for 60 us)");
        begin : refr
            integer ref0, ref1, cycles0, cycles1, nref, interval;
            real    t0;
            ref0 = model_n_ref;
            t0   = $realtime;
            repeat (1300) @(posedge clk_nes);       // 1300 * 46.2 ns = 60.1 us
            ref1 = model_n_ref;
            nref = ref1 - ref0;
            $display("      %0d AUTO REFRESH in %0.1f us -> one per %0.2f us",
                     nref, ($realtime - t0)/1000.0,
                     (nref > 0) ? ($realtime - t0)/1000.0/nref : 0.0);
            check("refresh ran while idle", nref > 0);
            // 64 ms / 8192 rows = 7.8 us per refresh; anything under 15 us is
            // comfortably inside the part's refresh requirement
            check("refresh interval < 15 us",
                  (nref > 0) && ((($realtime - t0)/nref) < 15000.0));
        end

        // ---------------------------------------------------------------
        // 6. DRAM health
        // ---------------------------------------------------------------
        $display("\n[6] DRAM bus activity");
        $display("      ACTIVE %0d  READ %0d  WRITE %0d  PRECHARGE %0d  REFRESH %0d  MRS %0d  ERR %0d",
                 model_n_act, model_n_rd, model_n_wr, model_n_pre,
                 model_n_ref, model_n_mrs, model_n_err);
        if (model_n_ref > 0)
            $display("      mean refresh interval: %0d DRAM clocks (spec: <= 8192 per 64 ms)",
                     (($realtime / 15.4074) / model_n_ref));
        check("no DRAM command/timing violations in the whole run", model_n_err == 0);
        check("one ACTIVE per READ/WRITE", model_n_act == model_n_rd + model_n_wr);
        check("refreshes were issued", model_n_ref > 0);

        $display("\n================================================================");
        if (errors == 0)
            $display(" PASS : %0d checks, 0 failures", checks);
        else
            $display(" FAIL : %0d checks, %0d failures", checks, errors);
        $display("================================================================");
        $finish;
    end

    // watchdog
    initial begin
        #(5000000.0);   // 5 ms
        $display("\n FAIL : watchdog timeout");
        $finish;
    end

endmodule
