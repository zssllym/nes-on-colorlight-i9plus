# -----------------------------------------------------------------------------
# NES console on Colorlight i9+ (Xilinx Artix-7 XC7A50T-FGG484-1), fully
# open-source flow - no Vivado:
#
#   yosys (synth_xilinx) -> nextpnr-xilinx -> fpga-as -> .bit -> openFPGALoader
#
# Run inside the Nix devshell (see flake.nix), which provides the tools and
# exports PRJXRAY_DB_DIR / NEXTPNR_XILINX_DIR:
#
#   nix develop
#   make ROM=~/games/mario.nes        # build/game.bit, ROM baked into the bitstream
#   make program CABLE=ch347f_jtag    # load into SRAM over JTAG (volatile)
#   make flash   CABLE=ch347f_jtag    # write the SPI flash (persistent)
#   make sim                          # Verilator simulation -> PPM frames
#
# Board defaults can be overridden on the command line.
# -----------------------------------------------------------------------------
SHELL := bash
.SHELLFLAGS := -o pipefail -e -c

# A failed recipe must not leave a half-written .bit behind: a truncated
# bitstream configures "successfully" (DONE goes high) and then does nothing.
.DELETE_ON_ERROR:

# ---- board / design -------------------------------------------------------
PART       ?= xc7a50tfgg484-1
DBPART      = $(shell echo $(PART) | sed -E 's/-[0-9]L?$$//')
DIE         = $(shell echo $(PART) | sed -E 's/^(xc7[azks][0-9]+t?).*/\1/')
FAMILY     ?= artix7

TOP        ?= top
XDC        ?= constr/i9plus_game.xdc

# ---- ROM ----------------------------------------------------------------
# Point ROM at any .nes file. It is parsed, dumped to a hex image and baked into
# the bitstream as BRAM initialisation data, so changing games means one rebuild.
ROM        ?= roms/game.nes
BUILD      ?= build
ROMDIR     ?= $(BUILD)/rom
ROM_CONFIG  = $(ROMDIR)/rom_config.vh
ROM_HEX     = $(ROMDIR)/game.hex

# ---- sources -------------------------------------------------------------
BOARD_V    = rtl/board/top.v rtl/board/clk_gen.v rtl/board/cart_mem.v \
             rtl/board/rom_feeder.v rtl/board/boot_ctrl.v rtl/board/cart_sdram.v
# SD card -> FAT32 file reader, plus the on-screen menu renderer
SD_V       = $(wildcard rtl/sdcard/*.v)
OSD_V      = $(wildcard rtl/osd/*.v)
# SDRAM cartridge backing store (second CMT + controller)
SDRAM_V    = $(wildcard rtl/sdram/*.v)
INPUT_V    = rtl/input/pad_input.v rtl/input/uart_btn.v
VIDEO_SV   = rtl/video/nes2hdmi_out.sv

NESTANG_V  = $(wildcard rtl/vendor/nestang/*.v) \
             $(wildcard rtl/vendor/nestang/t65/*.v) \
             $(wildcard rtl/vendor/nestang/mappers/*.v)
NESTANG_SV = $(wildcard rtl/vendor/nestang/*.sv) \
             $(wildcard rtl/vendor/nestang/mappers/*.sv) \
             $(wildcard rtl/vendor/nestang/hdmi2/*.sv)

V_SRC      = $(BOARD_V) $(INPUT_V) $(SD_V) $(OSD_V) $(SDRAM_V) $(NESTANG_V)
SV_SRC     = $(VIDEO_SV) $(NESTANG_SV)
ALL_SRC    = $(V_SRC) $(SV_SRC)

# ---- tooling -------------------------------------------------------------
SYNTH_FLAGS ?= -flatten -abc9 -arch xc7
# Extra preprocessor defines for sv2v.
#   -DRES_720P      1280x720p60 instead of 640x480p60
#   -DHDMI_DVI_ONLY DVI signalling (no infoframes/audio)
#   -DCLK_SELFTEST  clock self-test blinkers on led[0]/led[1]
# 720p is the default because that is the mode verified on hardware.
DEFS       ?= -DRES_720P
CHIPDB_DIR  ?= $(BUILD)/chipdb
CHIPDB      ?= $(CHIPDB_DIR)/$(DBPART).bin

BIT    = $(BUILD)/game.bit
JSON   = $(BUILD)/game.json
FASM   = $(BUILD)/game.fasm
LOG    = $(BUILD)/game.pnr.log

# ---- programming ---------------------------------------------------------
BOARD      ?= colorlight-i9+
# This board has no on-board programmer; pass the probe you actually use:
#   CABLE=ch347f_jtag  WCH CH347F module (needs openFPGALoader >= 1.2)
#   CABLE=ch347_jtag   WCH CH347T module
#   CABLE=dirtyJtag    RP2040 / ST-Link running DirtyJTAG
#   CABLE=cmsisdap     DAPLink / CMSIS-DAP probe
#   CABLE=ft2232       FT2232H / Digilent HS2
CABLE      ?= ch347f_jtag
OPENFPGALOADER ?= openFPGALoader
# `-f` is --write-flash.  Do NOT also pass the long form on the command line:
# openFPGALoader 1.2 defaults --write-sram to true and treats the three modes as
# mutually exclusive, so an extra explicit mode flag trips
#   "Error: --write-flash, --write-sram and --dump-flash are mutually exclusive"
# (that is why the flash recipe below passes only $(FLASH_OPTS) plus the file).
FLASH_OPTS ?= -f --unprotect-flash --verify

.PHONY: all
all: $(BIT)

.PHONY: check-env
check-env:
	@command -v yosys          >/dev/null || { echo "error: yosys not on PATH - run 'nix develop' first"; exit 1; }
	@command -v nextpnr-xilinx >/dev/null || { echo "error: nextpnr-xilinx not on PATH - run 'nix develop' first"; exit 1; }
	@command -v fpga-as        >/dev/null || { echo "error: fpga-as not on PATH - run 'nix develop' first"; exit 1; }
	@test -n "$$PRJXRAY_DB_DIR" || { echo "error: PRJXRAY_DB_DIR unset - run 'nix develop' first"; exit 1; }
	@test -d "$$PRJXRAY_DB_DIR/$(FAMILY)" || { echo "error: $$PRJXRAY_DB_DIR/$(FAMILY) missing"; exit 1; }

.PHONY: help
help:
	@echo "NES on Colorlight i9+ (xc7a50tfgg484-1)"
	@echo
	@echo "  make                      build $(BIT)"
	@echo "  make ROM=path/to/game.nes build with another game baked in"
	@echo "  make sim                  build the Verilator model and dump frames"
	@echo "  make lint                 verilator + iverilog syntax/lint pass"
	@echo "  make program CABLE=...    load into SRAM over JTAG (volatile)"
	@echo "  make flash   CABLE=...    write the SPI flash (persistent)"
	@echo "  make detect  CABLE=...    probe the JTAG chain"
	@echo "  make env-info             tool versions and environment"
	@echo "  make clean                remove build/"

.PHONY: env-info
env-info:
	@echo "board:  XI050AB / Colorlight i9+ core, PART=$(PART)"
	@echo "cable:  CABLE=$(CABLE)  BOARD=$(BOARD)"
	@echo "rom:    ROM=$(ROM)  -> $(ROM_CONFIG)"
	@echo ""
	@printf "%-15s %s\n" yosys          "$$(yosys -V 2>/dev/null | head -1)"
	@printf "%-15s %s\n" nextpnr        "$$(basename $$NEXTPNR_XILINX_DIR 2>/dev/null | sed 's/^[a-z0-9]*-//')"
	@printf "%-15s %s\n" fpga-as        "$$(fpga-as --version 2>/dev/null | head -1)"
	@printf "%-15s %s\n" openFPGALoader "$$(openFPGALoader --Version 2>/dev/null | head -1)"
	@printf "%-15s %s\n" verilator      "$$(verilator --version 2>/dev/null | head -1)"
	@printf "%-15s %s\n" iverilog       "$$(iverilog -V 2>/dev/null | head -1)"
	@echo ""
	@echo "PRJXRAY_DB_DIR     = $$PRJXRAY_DB_DIR"
	@echo "NEXTPNR_XILINX_DIR = $$NEXTPNR_XILINX_DIR"

# ---- ROM image ----------------------------------------------------------
# tools/nes2hex.py parses the iNES header and emits the byte image plus the
# `defines the RTL needs (sizes, mapper, ...); tools/rom_extra.py appends the
# power-of-two block-RAM address widths that cart_mem needs.
$(ROM_HEX): $(ROM) tools/nes2hex.py tools/rom_extra.py | check-env
	@mkdir -p $(ROMDIR)
	python3 tools/nes2hex.py "$(ROM)" "$(ROMDIR)"
	python3 tools/rom_extra.py "$(ROMDIR)" "$(ROM_HEX)"

.PHONY: rom
rom: $(ROM_HEX)
	@echo "ROM image ready for $(ROM)"

# ---- synthesis -----------------------------------------------------------
# The T65 CPU uses a SystemVerilog `package` (import t65::*), which yosys's own
# -sv frontend cannot parse, so everything goes through sv2v first (a single
# SV -> Verilog-2005 down-conversion, then plain `read_verilog`).
SV2V_V = $(BUILD)/game.sv2v.v

$(SV2V_V): $(ALL_SRC) $(ROM_HEX) | check-env
	@mkdir -p $(BUILD)
	sv2v $(DEFS) -I$(ROMDIR) $(V_SRC) $(SV_SRC) > $@.tmp 2> $(BUILD)/sv2v.log
	@test ! -s $(BUILD)/sv2v.log || sed 's/^/  sv2v: /' $(BUILD)/sv2v.log
	@# yosys (0.67) has no `tri0` net type at all.  cart.sv uses it for the buses
	@# every mapper drives through an inout port (the others hold 22'hz, and tri0
	@# adds a weak pulldown for the "nothing enabled" case, which cannot happen
	@# because exactly one mapper is enabled per cartridge).  Downgrading it to
	@# plain `tri` keeps the multi-driver resolution, which the tribuf pass below
	@# then turns into ordinary logic - see the yosys_floorplan note.
	sed -E 's/\btri[01]\b/tri/g' $@.tmp > $@
	rm -f $@.tmp

$(JSON): $(SV2V_V) | check-env
	@# `proc; tribuf -logic` has to run BEFORE opt: yosys reports the multi-driver
	@# nets that cart.sv builds out of mapper inouts as conflicting $mux outputs
	@# otherwise ("Y port signal already driven").  tribuf -logic merges each
	@# such net into a priority mux, which is exactly the hardware semantics.
	yosys -p "read_verilog -I$(ROMDIR) $(SV2V_V); \
	          hierarchy -top $(TOP); \
	          proc; tribuf -logic; opt; \
	          synth_xilinx $(SYNTH_FLAGS) -top $(TOP); \
	          write_json $@" > $(BUILD)/yosys.log 2>&1
	@grep -E "^(=== |   Number of cells|   Number of wires)" $(BUILD)/yosys.log | tail -20
	@echo "yosys log: $(BUILD)/yosys.log"

# ---- chip database (generated once, ~30 s, cached in build/) -------------
$(CHIPDB): | check-env
	@mkdir -p $(CHIPDB_DIR)
	@echo "generating the $(DIE) chip database (one-off, ~30 s)"
	python3 $(NEXTPNR_XILINX_DIR)/share/nextpnr/himbaechel/uarch/xilinx/gen/xilinx_gen.py \
	  --xray $(PRJXRAY_DB_DIR)/$(FAMILY) --device $(DIE) --bba $(BUILD)/$(DIE).bba
	bbasm -l $(BUILD)/$(DIE).bba $@
	@rm -f $(BUILD)/$(DIE).bba

# ---- place & route -------------------------------------------------------
$(FASM): $(JSON) $(CHIPDB) $(XDC) | check-env
	nextpnr-xilinx --chipdb $(CHIPDB) --xdc $(XDC) --json $(JSON) --fasm $@ 2>&1 | tee $(LOG)
	@echo "nextpnr report: $(LOG)"
	@# nextpnr-xilinx silently ignores the XDC `PULLUP` property, so the SNES pad
	@# data pin would stay PULLTYPE.NONE.  That pin is an open-drain line on a real
	@# pad (the pull-up lives in the pad), so with no pad connected it floats and
	@# the noise gets decoded as phantom button presses by rtl/input/pad_input.v.
	@# Force the internal pull-up here: Y18 -> LIOB33_X0Y23.IOB_Y0.
	@if grep -q '^LIOB33_X0Y23\.IOB_Y0\.PULLTYPE\.NONE' $@; then \
	    sed -i 's|^LIOB33_X0Y23\.IOB_Y0\.PULLTYPE\.NONE.*|LIOB33_X0Y23.IOB_Y0.PULLTYPE.PULLUP|' $@; \
	    echo "  forced internal PULLUP on pad_data (Y18)"; \
	 fi

# ---- bitstream -----------------------------------------------------------
$(BIT): $(FASM) | check-env
	fpga-as --prjxray_db_path=$(PRJXRAY_DB_DIR)/$(FAMILY) --part $(PART) $(FASM) > $@
	@echo ""
	@echo "built $@ ($$(stat -c %s $@) bytes)"
	@echo "  make program   load into SRAM over JTAG (volatile)"
	@echo "  make flash     write to the SPI flash (persistent)"

# ---- programming ---------------------------------------------------------
.PHONY: detect
detect:
	$(OPENFPGALOADER) -c $(CABLE) -b $(BOARD) --detect --verbose-level 1

.PHONY: program
program: $(BIT)
	$(OPENFPGALOADER) -c $(CABLE) -b $(BOARD) --freq 15000000 $<

.PHONY: flash
flash: $(BIT)
	$(OPENFPGALOADER) -c $(CABLE) -b $(BOARD) $(FLASH_OPTS) $<

# ---- lint ---------------------------------------------------------------
# Verilator is the only tool here that can parse the whole tree: T65 uses a
# SystemVerilog `package`, which iverilog cannot handle at all, and its files must
# be given in dependency order (the package first).  -DSIMULATION keeps the
# behavioural clock/serialiser branches, which is the variant the test bench uses;
# the synthesis branches are covered by the yosys + nextpnr run that `make` does.
PKG_SRC = rtl/vendor/nestang/t65/T65_Pack.v
LINT_SRC = $(PKG_SRC) $(filter-out $(PKG_SRC),$(ALL_SRC)) \
           sim/full/xilinx_sim_models.v

.PHONY: lint
lint:
	@echo "== verilator --lint-only (whole design, simulation branches) =="
	verilator --lint-only -Wall -Wno-fatal -Wno-PROCASSINIT -Wno-DECLFILENAME \
	  -Wno-TIMESCALEMOD -Wno-MULTIDRIVEN -Wno-UNOPTFLAT -Wno-WIDTHEXPAND \
	  -Wno-WIDTHTRUNC -Wno-CASEINCOMPLETE -Wno-CASEOVERLAP -DSIMULATION \
	  -I$(ROMDIR) --top-module $(TOP) $(LINT_SRC)
	@echo "== iverilog -g2012 (board/input/video own code only) =="
	iverilog -g2012 -I$(ROMDIR) -o /dev/null -s pad_input \
	  rtl/input/pad_input.v
	@echo "lint OK"

.PHONY: clean
clean:
	rm -rf $(BUILD)

# ---- simulation ----------------------------------------------------------
# `sim`  = full-design bench: instantiates the real top (BRAM cartridge + 480p HDMI
#          video path) and dumps 640x480 frames. This is the one that proves the
#          port works.
# `sim-core` = the vendored core against the upstream SDRAM model; use it for CPU
#          /mapper regression runs (it can boot ROMs too big for block RAM).
.PHONY: sim
sim:
	$(MAKE) -C sim/full run

.PHONY: sim-core
sim-core:
	$(MAKE) -C sim run
