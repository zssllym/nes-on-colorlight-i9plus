# FAT32 reader testbench (rtl/sdcard/fat32.v). Run inside the reference devshell:
#   cd /home/xu/project/fpga_hello && nix develop
#   make -C /home/xu/project/fpga_game/sim/fat32 test

RTL       ?= ../../rtl/sdcard/fat32.v
TOP       := tb_fat32
PYTHON    ?= python3
IVERILOG  ?= iverilog
VVP       ?= vvp
VERILATOR ?= verilator
YOSYS     ?= yosys

.PHONY: all image test lint synth clean distclean

all: test

# Regenerate every synthetic image / expected-data file / manifest.
image:
	$(PYTHON) mk_image.py

manifest.vh: mk_image.py
	$(PYTHON) mk_image.py

$(TOP).vvp: tb_fat32.v $(RTL) manifest.vh
	$(IVERILOG) -g2012 -o $@ tb_fat32.v $(RTL)

test: $(TOP).vvp
	$(VVP) $(TOP).vvp

lint:
	$(VERILATOR) --lint-only -Wall -Wno-fatal $(RTL)

synth:
	$(YOSYS) -p "read_verilog $(RTL); synth_xilinx -top fat32 -arch xc7"

clean:
	rm -f $(TOP).vvp

distclean: clean
	rm -f image.hex image_rootnes.hex image_fallback.hex image_spc4.hex \
	      image_fat2.hex mbr8192.hex mbr32768.hex mbr_gpt.hex \
	      expected.hex expected_spc4.hex expected_fat2.hex \
	      bad_fat16.hex bad_exfat.hex manifest.vh fat32.img
