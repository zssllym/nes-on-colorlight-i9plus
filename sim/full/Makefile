# -----------------------------------------------------------------------------
# Full-design Verilator test bench: runs the real `top` (BRAM cartridge +
# 640x480p60 HDMI video path), drives it with behavioural clocks and dumps the
# active video area as PPM frames.
#
#   cd /home/xu/project/fpga_hello && \
#     nix develop --command bash -c 'make -C /home/xu/project/fpga_game/sim/full'
#
# Run from the repository root: `$readmemh` in rom_feeder.v resolves
# build/rom/game.hex relative to the working directory.
# -----------------------------------------------------------------------------
ROOT    := $(abspath $(dir $(lastword $(MAKEFILE_LIST)))/../..)
BUILD   := $(ROOT)/build/simfull
ROMDIR  := $(ROOT)/build/rom
BIN     := $(BUILD)/Vtop_sim
JOBS    ?= $(shell nproc)

V_SRC  := $(shell find $(ROOT)/rtl -name '*.v' | sort)
SV_SRC := $(shell find $(ROOT)/rtl -name '*.sv' | sort)
# T65_Pack.v declares the `t65` SystemVerilog package; Verilator compiles in
# command-line order, so the package has to come before the modules that import it.
PKG    := $(ROOT)/rtl/vendor/nestang/t65/T65_Pack.v
SRCS   := $(PKG) $(filter-out $(PKG),$(V_SRC)) $(SV_SRC) \
          $(ROOT)/sim/full/xilinx_sim_models.v

# Extra defines, e.g.  make -C sim/full DEFS=-DRES_720P SIMDEFS="-DFRAME_W=1280 ..."
DEFS      ?=
VERILATOR ?= verilator
VFLAGS    ?= --timing -Wno-fatal -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
             -Wno-CASEINCOMPLETE -Wno-CASEOVERLAP -Wno-ASCRANGE \
             -Wno-MULTIDRIVEN -Wno-UNOPTFLAT -Wno-PINMISSING -DSIMULATION $(DEFS)

.PHONY: all
all: run

.PHONY: build
build: $(BIN)

$(BIN): $(SRCS) $(ROOT)/sim/full/sim_main.cpp $(ROMDIR)/rom_config.vh
	@mkdir -p $(BUILD)
	$(VERILATOR) $(VFLAGS) --cc --exe --build -j $(JOBS) -O2 \
	  --top-module top --Mdir $(BUILD) -o Vtop_sim \
	  -I$(ROMDIR) -CFLAGS "$(SIMDEFS)" $(SRCS) $(ROOT)/sim/full/sim_main.cpp

.PHONY: run
run: $(BIN)
	@mkdir -p $(ROOT)/sim/full/frames
	cd $(ROOT) && $(BIN) --frames $(FRAMES) --max-ms $(MAX_MS) \
	  --out sim/full/frames $(RUN_ARGS)

FRAMES ?= 8
MAX_MS ?= 4000

.PHONY: clean
clean:
	rm -rf $(BUILD) $(ROOT)/sim/full/frames
