# -----------------------------------------------------------------------------
# sim/tearfix - self-checking bench for the multi-banked framebuffer.
#
#   make -C sim/tearfix run         # NBANKS=3, 720p-like rates    -> PASS
#   make -C sim/tearfix run2        # NBANKS=2, 720p-like rates    -> FAIL on [2]/[3]
#   make -C sim/tearfix run480      # NBANKS=3, 480p-like rates    -> PASS, drop path used
#   make -C sim/tearfix verify      # runs all three, checks expected outcomes
#
# Verilator is used rather than iverilog: the vendored hdmi2 audio packets use
# unpacked-array port slices, which iverilog cannot elaborate (make lint has the
# same restriction and only compiles the board/input/video leaves with iverilog).
#
# Must be run inside the devshell (iverilog / verilator live there):
#   cd /home/xu/project/fpga_hello && nix develop --command bash -c \
#     'make -C /home/xu/project/fpga_game/sim/tearfix verify'
# -----------------------------------------------------------------------------
ROOT   := $(abspath $(dir $(lastword $(MAKEFILE_LIST)))/../..)
BUILD  := $(ROOT)/build/tearfix
HDMI   := $(wildcard $(ROOT)/rtl/vendor/nestang/hdmi2/*.sv)
SRCS   := $(ROOT)/rtl/video/nes2hdmi_out.sv $(HDMI) \
          $(ROOT)/sim/full/xilinx_sim_models.v
TB     := $(ROOT)/sim/tearfix/tb_nes2hdmi_fb.v

VFLAGS  ?= --binary --timing -Wno-fatal -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
           -Wno-CASEINCOMPLETE -Wno-UNOPTFLAT -Wno-MULTIDRIVEN -Wno-PINMISSING \
           --top-module tb_nes2hdmi_fb -DSIMULATION
FRAMES  ?= 56

.PHONY: all
all: run

$(BUILD):
	@mkdir -p $@

# one Verilator binary per bank count
$(BUILD)/tb_nb%.out: $(SRCS) $(TB) | $(BUILD)
	verilator $(VFLAGS) -DTB_NBANKS=$* -DTB_FRAMES=$(FRAMES) \
	  -o $(BUILD)/tb_nb$*.out --Mdir $(BUILD)/v$* $(SRCS) $(TB)

$(BUILD)/tb_nb3fast.out: $(SRCS) $(TB) | $(BUILD)
	verilator $(VFLAGS) -DTB_NBANKS=3 -DTB_FASTSRC -DTB_FRAMES=$(FRAMES) \
	  -o $(BUILD)/tb_nb3fast.out --Mdir $(BUILD)/v3f $(SRCS) $(TB)

.PHONY: run
run: $(BUILD)/tb_nb3.out
	@cd $(ROOT) && $(BUILD)/tb_nb3.out | tail -25

.PHONY: run2
run2: $(BUILD)/tb_nb2.out
	@cd $(ROOT) && $(BUILD)/tb_nb2.out | tail -25

# 480p-like rate relationship (source faster than output -> drop path engages)
.PHONY: run480
run480: $(BUILD)/tb_nb3fast.out
	@cd $(ROOT) && $(BUILD)/tb_nb3fast.out | tail -25

# Run both and fail unless NBANKS=3 passes and NBANKS=2 fails checks [2]/[3]
.PHONY: verify
verify: $(BUILD)/tb_nb3.out $(BUILD)/tb_nb2.out $(BUILD)/tb_nb3fast.out
	@cd $(ROOT) && set -e; \
	  echo "=== A: NBANKS=3, output faster than source (720p-like) -> expect PASS ==="; \
	  $(BUILD)/tb_nb3.out > $(BUILD)/nb3.log; tail -12 $(BUILD)/nb3.log; \
	  grep -q "RESULT: PASS" $(BUILD)/nb3.log || { echo "ERROR: NBANKS=3 did not pass"; exit 1; }; \
	  echo ""; echo "=== B: NBANKS=2 (expect FAIL on [2]/[3]) ==="; \
	  $(BUILD)/tb_nb2.out > $(BUILD)/nb2.log; tail -12 $(BUILD)/nb2.log; \
	  grep -q "RESULT: FAIL" $(BUILD)/nb2.log || { echo "ERROR: NBANKS=2 unexpectedly passed"; exit 1; }; \
	  echo ""; echo "=== C: NBANKS=3, source faster than output (480p-like) -> expect PASS ==="; \
	  $(BUILD)/tb_nb3fast.out > $(BUILD)/nb3f.log; tail -12 $(BUILD)/nb3f.log; \
	  grep -q "RESULT: PASS" $(BUILD)/nb3f.log || { echo "ERROR: 480p-like case did not pass"; exit 1; }; \
	  echo ""; echo "tearfix bench: all three expectations met"

.PHONY: clean
clean:
	rm -rf $(BUILD)
