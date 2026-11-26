# -----------------------------------------------------------------------------
# sim/integration/Makefile -- SD -> FAT32 -> boot_ctrl integration testbench
#
# Run inside the reference devshell:
#
#   cd /home/xu/project/fpga_hello && \
#     nix develop --command bash -c 'make -C /home/xu/project/fpga_game/sim/integration sweep'
#
# Targets:
#   sweep    (default) build + run the comparison sweep -- this reproduces the bug
#   image    regenerate image.hex / image_manifest.vh with mk_image.py
#   build    compile tb_integration.vvp with iverilog
#   run      one run; pass MODE= / TRIGGER_MS= / HOLD_MS=, e.g.
#              make run MODE=1 TRIGGER_MS=3001      (AUTO_LOAD equivalent)
#              make run MODE=0 TRIGGER_MS=4000      (late button press -> FAIL)
#   fixprobe build the same bench against sim/integration/fat32_fixprobe.v
#            (= fat32.v + the watchdog fix) and re-run the 4000 ms case: PASSES
#   wave     one run with a VCD dump
#   clean
#
# RTL SOURCE: the default is the frozen snapshot in rtl_snapshot/ (copied from
# rtl/ at 2026-11-26 06:16, see rtl_snapshot/README.txt) because rtl/ was being
# edited by other tasks while this diagnosis was made.  To build against the
# live tree instead:
#
#   make RTL_SD=../../rtl/sdcard RTL_BOARD=../../rtl/board sweep
# -----------------------------------------------------------------------------

HERE := $(patsubst %/,%,$(dir $(abspath $(lastword $(MAKEFILE_LIST)))))
ROOT := $(abspath $(HERE)/../..)

RTL_SD    ?= $(HERE)/rtl_snapshot
RTL_BOARD ?= $(HERE)/rtl_snapshot

IVL      ?= iverilog
VVP      ?= vvp
PYTHON   ?= python3
IVLFLAGS ?= -g2012 -Wall

# the FAT32 source is a variable so `make fixprobe` can swap in the probe copy
FAT32_SRC ?= $(RTL_SD)/fat32.v

RTL_SRCS := \
	$(RTL_SD)/sd_card_top.v \
	$(RTL_SD)/sd_card_cmd.v \
	$(RTL_SD)/sd_card_sec_read_write.v \
	$(RTL_SD)/spi_master.v \
	$(FAT32_SRC) \
	$(RTL_BOARD)/boot_ctrl.v \
	$(HERE)/sd_card_model.v \
	$(HERE)/tb_integration.v

FIX_SRCS_ACCEPT := \
	$(RTL_SD)/sd_card_top.v \
	$(RTL_SD)/sd_card_cmd.v \
	$(RTL_SD)/sd_card_sec_read_write.v \
	$(RTL_SD)/spi_master.v \
	$(HERE)/fat32_wtimer_accept.v \
	$(RTL_BOARD)/boot_ctrl.v \
	$(HERE)/sd_card_model.v \
	$(HERE)/tb_integration.v

FIX_SRCS := \
	$(RTL_SD)/sd_card_top.v \
	$(RTL_SD)/sd_card_cmd.v \
	$(RTL_SD)/sd_card_sec_read_write.v \
	$(RTL_SD)/spi_master.v \
	$(HERE)/fat32_fixprobe.v \
	$(RTL_BOARD)/boot_ctrl.v \
	$(HERE)/sd_card_model.v \
	$(HERE)/tb_integration.v

TB         := tb_integration.vvp
TB_FIX     := tb_fix.vvp
TB_ACCEPT  := tb_accept.vvp

# --- run knobs ---------------------------------------------------------------
MODE       ?= 0        # 0 manual (250 ms button)  1 auto (steady level)  2 early
TRIGGER_MS ?= 4000     # ms after the menu appears
HOLD_MS    ?= 250
MAX_MS     ?= 6000
VERBOSE    ?= 0
VVP_ARGS   ?= +MODE=$(MODE) +TRIGGER_MS=$(TRIGGER_MS) +HOLD_MS=$(HOLD_MS) \
              +MAX_MS=$(MAX_MS) +VERBOSE=$(VERBOSE)

all: sweep

# --- disk image --------------------------------------------------------------
image_manifest.vh image.hex: mk_image.py
	$(PYTHON) mk_image.py $(HERE)

image: image.hex

# --- build -------------------------------------------------------------------
$(TB): $(RTL_SRCS) image_manifest.vh
	$(IVL) $(IVLFLAGS) -I$(HERE) -s tb_integration -o $@ $(RTL_SRCS)

build: $(TB)

# --- one run -----------------------------------------------------------------
run: $(TB)
	$(VVP) $(TB) +SD_IMAGE=image.hex $(VVP_ARGS)

# --- the comparison sweep that reproduces the bug ----------------------------
sweep: $(TB)
	@./run.sh

# --- the lead's one-line fix probe (wtimer re-armed on stream accept) --------
$(TB_ACCEPT): $(FIX_SRCS_ACCEPT) image_manifest.vh
	$(IVL) $(IVLFLAGS) -I$(HERE) -s tb_integration -o $@ $(FIX_SRCS_ACCEPT)

acceptprobe: $(TB_ACCEPT)
	@mkdir -p log
	@echo "see run.sh / log/*.log"

# --- the fix probe: same bench, patched fat32 --------------------------------
$(TB_FIX): $(FIX_SRCS) image_manifest.vh
	$(IVL) $(IVLFLAGS) -I$(HERE) -s tb_integration -o $@ $(FIX_SRCS)

fixprobe: $(TB_FIX)
	@mkdir -p log
	$(VVP) $(TB_FIX) +SD_IMAGE=image.hex +MODE=0 +TRIGGER_MS=4000 +MAX_MS=6000 \
		> log/fixprobe_4000ms.log 2>&1 || true
	@grep -E "=== file_start|fat32: wtimer|WATCHDOG|file_done|bytes streamed|RESULT:" log/fixprobe_4000ms.log

# --- one run with a VCD dump -------------------------------------------------
wave: $(TB)
	$(VVP) $(TB) +SD_IMAGE=image.hex +DUMP $(VVP_ARGS)
	@echo "wrote tb_integration.vcd"

clean:
	rm -f $(TB) $(TB_FIX) $(TB_ACCEPT) tb_integration.vcd
	rm -f image.hex image.img image_manifest.vh image_manifest.txt
	rm -rf log

.PHONY: all image build run sweep fixprobe acceptprobe wave clean
