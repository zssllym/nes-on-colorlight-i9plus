# Model of the framebuffer ping-pong scheme for the NES->HDMI tear fix.
# Read-only investigation; not part of the build.
IVERILOG ?= iverilog
IVFLAGS  ?= -g2012 -o

all: run

tb_tear.out: tb_tear.v
	$(IVERILOG) $(IVFLAGS) tb_tear.out tb_tear.v

run: tb_tear.out
	./tb_tear.out | tee results.txt

timing:
	python3 calc_timing.py

clean:
	rm -f tb_tear.out results.txt

.PHONY: all run timing clean
