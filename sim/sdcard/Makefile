# sim/sdcard -- SD card driver + behavioural card model simulation.
#
#   cd /home/xu/project/fpga_game && nix develop   # same devshell as synthesis
#   make -C sim/sdcard          # build + run, prints PASS/FAIL (needs iverilog)
#   make -C sim/sdcard verbose  # every SPI command the card sees
#
# The top-level Makefile is owned by the project and only knows about the
# full-design benches; this one is self contained on purpose.

RTL      = ../../rtl/sdcard
SRC      = tb_sdcard.v sd_card_model.v \
           $(RTL)/spi_master.v $(RTL)/sd_card_cmd.v \
           $(RTL)/sd_card_sec_read_write.v $(RTL)/sd_card_top.v
SIM      = tb_sdcard.vvp
IVFLAGS  = -g2012 -Wall

.PHONY: all run verbose lint clean

all: run

$(SIM): $(SRC)
	iverilog $(IVFLAGS) -o $@ -s tb_sdcard $(SRC)

run: $(SIM)
	vvp $(SIM)

verbose: $(SIM)
	vvp $(SIM) +SD_VERBOSE=1

# verilator lint of the DUT and of the card model (the testbench itself uses
# hierarchical references, which Verilator does not accept without -public)
lint:
	verilator --lint-only -Wall -Wno-fatal --top-module sd_card_top \
	  $(RTL)/spi_master.v $(RTL)/sd_card_cmd.v \
	  $(RTL)/sd_card_sec_read_write.v $(RTL)/sd_card_top.v
	verilator --lint-only -Wall -Wno-fatal --top-module sd_card_model \
	  sd_card_model.v --unroll-count 64
	@echo "lint OK"

clean:
	rm -f $(SIM)
