# -----------------------------------------------------------------------------
# Verilator harness for the vendored NESTang NES core
# (rtl/vendor/nestang/).  Must be run inside the reference devshell:
#
#   cd /home/xu/project/fpga_hello && \
#     nix develop --command bash -c 'make -C /home/xu/project/fpga_game/sim run'
#
# Targets: build  run  clean  distclean  help
# -----------------------------------------------------------------------------
# NB: no SHELL override - the devshell has no /bin/bash, only /bin/sh

# Directory of this Makefile (the harness lives in it, the sim binary runs there)
SIM   := $(patsubst %/,%,$(dir $(abspath $(lastword $(MAKEFILE_LIST)))))
RTL   := $(abspath $(SIM)/../rtl/vendor/nestang)

# --- ROM selection -----------------------------------------------------------
# Any iNES file works.  Default: official_only.nes from blargg's
# nes-test-roms (fetched into <project>/roms by `make rom` or manually).
# Relative paths are resolved against this directory (make -C sim).
ROM   ?= ../roms/official_only.nes
HEX   = $(ROM).hex
SIZE_FILE = $(HEX).size
INES_BYTES = $(shell cat $(SIZE_FILE) 2>/dev/null || echo 1)

# --- simulation defaults -----------------------------------------------------
# One NTSC NES frame is 341*262 PPU clocks = 357368 master clocks.
# 24M cycles ~= 1.4M (ROM upload for a 256 KB image) + 63 frames, i.e. enough
# for the default blargg ROM to finish booting and print its first text.
CYCLES ?= 24000000
FRAMES ?= 60
SKIP   ?= 0
EXTRA_ARGS ?=

# --- tools -------------------------------------------------------------------
VERILATOR ?= verilator
PYTHON    ?= python3
JOBS      ?= $(shell nproc 2>/dev/null || echo 4)

VTOP  := sim_top
OBJ   := obj_dir
BIN   := $(OBJ)/V$(VTOP)
# The compiled-in ROM path/size (and TRACE) are build inputs, but .hex files
# carry their own (possibly older) mtimes, so `make ROM=other.nes` alone would
# not trigger a rebuild.  This stamp records the build configuration; when it
# changes, obj_dir is wiped and everything is re-verilated.  (Wiping matters for
# TRACE=1, because objects compiled without tracing cannot be mixed with a
# traced build.)
ROMSTAMP := .build_config

# --- sources -----------------------------------------------------------------
# The design is built only from rtl/vendor/nestang/.  Four sim-only files are
# copied into sim/: sdram_sim.v (behavioural SDRAM + debug peek port),
# config.sv (its configPackage), nes_palette.h (from nes2hdmi.sv) and
# rom_feeder.v (rewrite of game_data.v).
# Mapper28 in mappers/generic.sv used to declare `output prg_allow` in its ANSI
# port list AND `wire prg_allow;` in the body, which is an illegal duplicate
# declaration and makes Verilator abort the whole design (see README "Defects").
# sim/patched/generic.sv is that file with the dead port removed.  The vendored
# file was fixed in-tree later (PORT PATCH comment), so by default the harness
# builds the real vendored file; set USE_PATCHED=1 if your vendored copy still
# has the illegal declaration.
ifeq ($(USE_PATCHED),1)
  MAPPERS_SV    := $(filter-out $(RTL)/mappers/generic.sv,$(wildcard $(RTL)/mappers/*.sv)) \
                   $(SIM)/patched/generic.sv
  PATCH_DESC    := patched-generic
else
  MAPPERS_SV    := $(wildcard $(RTL)/mappers/*.sv)
  PATCH_DESC    := vendored-generic
endif

RTL_SRCS := \
	$(RTL)/nes.v \
	$(RTL)/ppu.v \
	$(RTL)/apu.v \
	$(RTL)/cart.sv \
	$(RTL)/compat.v \
	$(RTL)/dpram.v \
	$(RTL)/EEPROM_24C0x.sv \
	$(RTL)/game_loader.v \
	$(RTL)/t65/T65_Pack.v \
	$(RTL)/t65/T65_ALU.v \
	$(RTL)/t65/T65_MCode.v \
	$(RTL)/t65/T65.v \
	$(MAPPERS_SV) \
	$(wildcard $(RTL)/mappers/*.v)

SIM_SRCS := \
	$(SIM)/sim_top.sv \
	$(SIM)/rom_feeder.v \
	$(SIM)/sdram_sim.v \
	$(SIM)/config.sv

CPP_SRCS := $(SIM)/sim_main.cpp

# --- verilator flags ---------------------------------------------------------
# -Wno-fatal: this is a large third-party RTL set (GPL, from MiSTer); it has many
# benign width/case warnings.  We do not want to patch it.
VFLAGS := \
	--top-module $(VTOP) \
	--cc --exe --build \
	-j $(JOBS) \
	--Mdir $(OBJ) \
	-O3 \
	-Wno-fatal \
	-Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
	-Wno-CASEOVERLAP -Wno-CASEINCOMPLETE \
	-Wno-UNOPTFLAT -Wno-UNUSEDSIGNAL -Wno-UNDRIVEN \
	-Wno-LATCH -Wno-INITIALDLY -Wno-MULTIDRIVEN \
	-Wno-EOFNEWLINE -Wno-DECLFILENAME -Wno-SYNCASYNCNET \
	-I$(RTL) -I$(SIM)

# Optional waveform tracing.  VCD (not FST) on purpose: FST needs lz4 headers,
# which the reference devshell does not provide (verilated_fst_c.cpp fails with
# "lz4.h: no such file").  Keep the window small - a VCD of this design is big.
ifeq ($(TRACE),1)
  VFLAGS  += --trace
  CDEFS   += -DTRACE_VCD
endif

CFLAGS_SIM := -O3 -std=c++17 -DNDEBUG

.PHONY: all build run clean distclean help lint check-rom rom

all: build

# --- ROM -> hex --------------------------------------------------------------
$(HEX): $(ROM) $(SIM)/rom2hex.py
	@mkdir -p $(dir $(HEX))
	$(PYTHON) $(SIM)/rom2hex.py $(ROM) $(HEX)

rom: $(HEX)

check-rom:
	@if [ ! -f "$(ROM)" ]; then \
	  echo "error: ROM '$(ROM)' not found."; \
	  echo "       Put a free/open NES ROM there (see README.md), or override:"; \
	  echo "         make ROM=/path/to/game.nes ..."; \
	  exit 1; \
	fi
	@echo "ROM: $(ROM)"

# --- build -------------------------------------------------------------------
build: $(BIN)

.PHONY: FORCE
FORCE:

$(ROMSTAMP): FORCE | $(OBJ)
	@printf '%s %s %s %s\n' '$(ROM)' '$(INES_BYTES)' '$(TRACE)' '$(PATCH_DESC)' > $@.new
	@if cmp -s $@.new $@; then rm -f $@.new; else \
	  mv $@.new $@; rm -rf $(OBJ); \
	  echo "build config changed -> rebuilding from scratch (ROM=$(ROM) INES_BYTES=$(INES_BYTES) TRACE=$(TRACE) $(PATCH_DESC))"; fi

$(OBJ):
	@mkdir -p $@

$(BIN): $(SIM_SRCS) $(RTL_SRCS) $(CPP_SRCS) $(SIM)/nes_palette.h $(HEX) $(ROMSTAMP)
	$(VERILATOR) $(VFLAGS) \
		-DINES_HEX='"$(HEX)"' -DINES_BYTES=$(INES_BYTES) \
		-CFLAGS "$(CFLAGS_SIM) $(CDEFS)" \
		$(SIM_SRCS) $(RTL_SRCS) $(CPP_SRCS)
	@echo
	@echo "Built $(BIN)  (INES_BYTES=$(INES_BYTES), ROM=$(ROM))"

# quick syntax/elaboration check without generating or compiling C++
lint: $(HEX)
	$(VERILATOR) --lint-only -Wno-fatal \
		--top-module $(VTOP) -I$(RTL) -I$(SIM) \
		-DINES_HEX='"$(HEX)"' -DINES_BYTES=$(INES_BYTES) \
		$(SIM_SRCS) $(RTL_SRCS)

# --- run ---------------------------------------------------------------------
run: build check-rom
	@mkdir -p $(SIM)/frames
	cd $(SIM) && ./$(BIN) -c $(CYCLES) -n $(FRAMES) -s $(SKIP) -o frames $(EXTRA_ARGS)
	@echo
	@echo "Frames are in $(SIM)/frames/frame_NNNN.ppm (binary P6, 256x240)"

clean:
	rm -rf $(SIM)/$(OBJ) $(SIM)/frames/*.ppm $(SIM)/waveform.vcd $(SIM)/waveform.fst $(SIM)/$(ROMSTAMP)

distclean: clean
	rm -f $(HEX) $(SIZE_FILE) $(ROMSTAMP)

help:
	@echo "Targets:"
	@echo "  build       verilate + compile the simulator ($(BIN))"
	@echo "  run         build, then simulate CYCLES=$(CYCLES) master clocks"
	@echo "              capturing FRAMES=$(FRAMES) frames into frames/"
	@echo "  clean       remove obj_dir and PPM frames"
	@echo "  distclean   also remove the generated .hex ROM dump"
	@echo
	@echo "Variables (override with make VAR=value):"
	@echo "  ROM     path to a .nes file (default $(ROM))"
	@echo "  CYCLES  master clock cycle budget (357368 = one NES frame)"
	@echo "  FRAMES  number of frames to capture"
	@echo "  SKIP    frames to run before capturing"
	@echo "  TRACE=1 build with VCD tracing (-t -T <start> -L <len>)"
	@echo "  USE_PATCHED=1 use sim/patched/generic.sv (only if rtl/vendor/nestang"
	@echo "              mappers/generic.sv still has the Mapper28 duplicate decl)"
	@echo "  EXTRA_ARGS  extra simulator arguments (-p -P 30:0x08 ...)"
