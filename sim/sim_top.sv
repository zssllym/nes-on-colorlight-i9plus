// -----------------------------------------------------------------------------
// sim_top.sv - Verilator simulation top for the *vendored* NESTang NES core.
//
// This replaces ref/nestang/src/nestang_top.sv, which pulls in Gowin PLLs, HDMI,
// the BL616 iosys, USB and the physical controller code.  Only the pieces needed
// to boot a ROM and produce video are kept:
//
//     rom_feeder (sim)  ->  GameLoader  ->  sdram_nes (behavioural 4MB model)
//                                    \->  NES  (which internally instantiates
//                                              PPU, APU, T65 and cart_top)
//
// Everything instantiated here comes from rtl/vendor/nestang/ except
// rom_feeder.v and sdram_sim.v, which are sim-only models living in sim/.
//
// Notes on deviations from nestang_top.sv (all deliberate, sim-only):
//   * No PLLs: the C++ testbench drives sys_clk directly (21.477 MHz master
//     clock, toggled twice per master cycle).  clk and fclk are the same net,
//     exactly like the upstream `ifdef VERILATOR branch.
//   * Reset is a simple 256-cycle counter instead of "Select+Down on joypad".
//   * clkref is generated the same way as upstream: toggle every clk, and force
//     high on the cycle the ROM loader finishes.
//   * joypad1_data / joypad2_data: upstream drives only bit [0] and leaves
//     bits [4:1] undriven; here all 5 bits are driven ([4:1] = 0, matching the
//     value an undriven net has in Verilator's 2-state world).
//   * The RTL `inout`/`tri0`/`tri1` mapper buses inside cart_top are untouched
//     (Verilator resolves them fine, see README).
// -----------------------------------------------------------------------------
module sim_top (
    // ------------------------------------------------------------------
    // Master clock: 21.477272 MHz, driven by the C++ testbench.
    // ------------------------------------------------------------------
    input         sys_clk,

    // ------------------------------------------------------------------
    // Joypad 1 button state, sampled on each $4016 strobe.
    // Convention (identical to nestang_top's joy1_btns): bit=1 -> pressed.
    //   [0]=A [1]=B [2]=Select [3]=Start [4]=Up [5]=Down [6]=Left [7]=Right
    // (the NES core shifts them out A first, exactly like nestang_top)
    // ------------------------------------------------------------------
    input  [7:0]  joy1_buttons,

    // ------------------------------------------------------------------
    // Video / debug taps for the C++ harness (top-level ports are public)
    // ------------------------------------------------------------------
    output [5:0]  color,
    output [8:0]  scanline,
    output [8:0]  cycle,
    output [2:0]  joypad_out,
    output [1:0]  joypad_clock,
    output        loading,        // ROM loader is streaming the iNES image
    output        rom_loaded,     // GameLoader finished
    output        loader_error,   // GameLoader parse error
    output [63:0] mapper_flags,   // iNES header flags as decoded by GameLoader

    // ------------------------------------------------------------------
    // SDRAM peek port (sim-only, added to the sdram_sim.v copy).
    // Used by the harness to read back e.g. the cart RAM at $6000, where
    // blargg's test ROMs write their results.
    // ------------------------------------------------------------------
    input  [21:0] dbg_addr,
    output [7:0]  dbg_dout
);

    // ------------------------------------------------------------------
    // Clocks (upstream turns off the PLLs for Verilator and uses sys_clk)
    // ------------------------------------------------------------------
    wire clk  = sys_clk;
    wire fclk = sys_clk;

    // ------------------------------------------------------------------
    // Reset
    // ------------------------------------------------------------------
    reg [7:0] reset_cnt  = 8'd255;
    reg       sys_resetn = 1'b0;
    always @(posedge clk) begin
        reset_cnt <= reset_cnt == 0 ? 0 : reset_cnt - 1;
        if (reset_cnt == 0)
            sys_resetn <= 1'b1;
    end

    // ------------------------------------------------------------------
    // NES machine
    // ------------------------------------------------------------------
    wire [15:0] sample;
    wire  [2:0] nes_div;
    wire        sdram_busy;

    wire [21:0] memory_addr_cpu, memory_addr_ppu;
    wire        memory_read_cpu, memory_read_ppu;
    wire        memory_write_cpu, memory_write_ppu;
    wire  [7:0] memory_din_cpu, memory_din_ppu;
    wire  [7:0] memory_dout_cpu, memory_dout_ppu;

    wire  [1:0] diskside_req;
    wire  [2:0] emphasis;
    wire        int_audio, ext_audio, apu_ce;

    reg         reset_nes = 1'b1;
    reg         clkref    = 1'b0;

    wire [7:0]  loader_do;
    wire        loader_do_valid;
    wire [21:0] loader_addr;
    wire  [7:0] loader_write_data;
    wire        loader_write;
    wire [63:0] loader_flags;
    reg  [63:0] mapper_flags_r;
    wire        loader_done, loader_fail, loader_busy;
    wire        loader_reset;

    assign mapper_flags = mapper_flags_r;

    NES nes (
        .clk(clk), .reset_nes(reset_nes), .cold_reset(1'b0),
        .sys_type(2'b0), .nes_div(nes_div),
        .mapper_flags(mapper_flags_r),
        .sample(sample), .color(color),
        .joypad_out(joypad_out), .joypad_clock(joypad_clock),
        .joypad1_data(joypad1_data), .joypad2_data(joypad2_data),

        .fds_busy(1'b0), .fds_eject(1'b0), .diskside_req(diskside_req), .diskside(2'b0),
        .audio_channels(5'b11111),

        .cpumem_addr(memory_addr_cpu),
        .cpumem_read(memory_read_cpu),
        .cpumem_din(memory_din_cpu),
        .cpumem_write(memory_write_cpu),
        .cpumem_dout(memory_dout_cpu),
        .ppumem_addr(memory_addr_ppu),
        .ppumem_read(memory_read_ppu),
        .ppumem_write(memory_write_ppu),
        .ppumem_din(memory_din_ppu),
        .ppumem_dout(memory_dout_ppu),

        .bram_addr(), .bram_din(8'h00), .bram_dout(), .bram_write(), .bram_override(),

        .cycle(cycle), .scanline(scanline),
        .int_audio(int_audio), .ext_audio(ext_audio),

        .apu_ce(apu_ce),
        .gg(1'b0), .gg_code(129'd0), .gg_avail(), .gg_reset(1'b0),
        .emphasis(emphasis), .save_written()
    );

    // ------------------------------------------------------------------
    // Joypad serial shifters (copied from nestang_top.sv)
    // ------------------------------------------------------------------
    reg [7:0] joypad_bits      = 8'h00;
    reg [7:0] joypad_bits2     = 8'h00;
    reg [1:0] last_joypad_clock = 2'b00;

    wire [4:0] joypad1_data;
    wire [4:0] joypad2_data;

    always @(posedge clk) begin
        if (joypad_out[0]) begin
            joypad_bits  <= joy1_buttons;
            joypad_bits2 <= 8'h00;
        end
        if (!joypad_clock[0] && last_joypad_clock[0])
            joypad_bits  <= {1'b1, joypad_bits[7:1]};
        if (!joypad_clock[1] && last_joypad_clock[1])
            joypad_bits2 <= {1'b1, joypad_bits2[7:1]};
        last_joypad_clock <= joypad_clock;
    end

    assign joypad1_data = {4'b0000, joypad_bits[0]};
    assign joypad2_data = {4'b0000, joypad_bits2[0]};

    // ------------------------------------------------------------------
    // ROM loader -> SDRAM write path (copied from nestang_top.sv)
    // ------------------------------------------------------------------
    reg        loader_write_mem;
    reg  [7:0] loader_write_data_mem;
    reg [21:0] loader_addr_mem;
    reg        loader_write_r;
    reg        loading_r;

    always @(posedge clk) begin
        loader_write_r <= loader_write;
        loader_write_mem <= loader_write || loader_write_r;
        if (loader_write) begin
            loader_addr_mem      <= loader_addr;
            loader_write_data_mem <= loader_write_data;
        end
        if (loader_done)
            mapper_flags_r <= loader_flags;
    end

    // ------------------------------------------------------------------
    // SDRAM (behavioural 4MB model, sim/ copy of src/verilator/sdram_sim.v)
    // ------------------------------------------------------------------
    sdram_nes sdram (
        .clk(fclk), .clkref(clkref), .resetn(sys_resetn), .busy(sdram_busy),

        .SDRAM_DQ(), .SDRAM_A(), .SDRAM_BA(), .SDRAM_nCS(), .SDRAM_nWE(),
        .SDRAM_nRAS(), .SDRAM_nCAS(), .SDRAM_CKE(), .SDRAM_DQM(),

        // PPU
        .addrA(memory_addr_ppu), .weA(memory_write_ppu), .dinA(memory_dout_ppu),
        .oeA(memory_read_ppu), .doutA(memory_din_ppu),

        // CPU (or ROM loader while loading)
        .addrB(loading ? loader_addr_mem : memory_addr_cpu),
        .weB(loader_write_mem || memory_write_cpu),
        .dinB(loading ? loader_write_data_mem : memory_dout_cpu),
        .oeB(~loading & memory_read_cpu), .doutB(memory_din_cpu),

        .rv_addr(19'd0), .rv_din(16'd0), .rv_ds(2'd0), .rv_dout(),
        .rv_req(1'b0), .rv_req_ack(), .rv_we(1'b0),

        .dbg_addr(dbg_addr), .dbg_dout(dbg_dout)
    );

    // ------------------------------------------------------------------
    // iNES parser
    // ------------------------------------------------------------------
    GameLoader loader (
        .clk(clk), .reset(~sys_resetn | loader_reset),
        .downloading(loading),
        .filetype({4'b0000, 1'b0, 1'b0, 1'b1, 1'b0}),  // type_nes
        .is_bios(1'b0), .invert_mirroring(1'b0),
        .indata(loader_do), .indata_clk(loader_do_valid),

        .mem_addr(loader_addr), .mem_data(loader_write_data), .mem_write(loader_write),
        .bios_download(),
        .mapper_flags(loader_flags),
        .busy(loader_busy), .done(loader_done),
        .error(loader_fail), .rom_loaded(rom_loaded)
    );

    assign loader_error = loader_fail;

    assign loader_reset = loading & ~loading_r;

    // ------------------------------------------------------------------
    // ROM source (sim-only, replaces src/game_data.v)
    // ------------------------------------------------------------------
    rom_feeder game_data (
        .clk(clk), .reset(~sys_resetn), .downloading(loading),
        .odata(loader_do), .odata_clk(loader_do_valid)
    );

    // ------------------------------------------------------------------
    // clkref + NES reset sequencing (copied from nestang_top.sv)
    // ------------------------------------------------------------------
    assign int_audio = 1'b1;
    assign ext_audio = (mapper_flags_r[7:0] == 8'd19) |
                       (mapper_flags_r[7:0] == 8'd24) |
                       (mapper_flags_r[7:0] == 8'd26);

    always @(posedge clk) begin
        loading_r <= loading;
        clkref    <= ~clkref;
        if (~loading && loading_r) begin
            reset_nes <= 1'b0;
            clkref    <= 1'b1;
        end else if (loading && ~loading_r) begin
            reset_nes <= 1'b1;
        end
        if (~sys_resetn)
            reset_nes <= 1'b1;
    end

endmodule
