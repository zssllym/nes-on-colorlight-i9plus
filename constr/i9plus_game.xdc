# -----------------------------------------------------------------------------
# NES console on Colorlight i9+ (XC7A50T-FGG484-1) + XI050AB baseboard.
#
# Pin data from the vendor's own example projects
# (github.com/BigPig-Bro/xilinx -> XI050AB/all_test/src/top.xdc) and
# cross-checked against prjxray-db/artix7/xc7a50tfgg484-1/package_pins.csv:
# every pin below is a normal HR I/O, so LVCMOS33 is right.
# -----------------------------------------------------------------------------

# 25 MHz oscillator
set_property -dict {PACKAGE_PIN K4 IOSTANDARD LVCMOS33} [get_ports clk25]
create_clock -period 40.000 [get_ports clk25]

# ---- four board LEDs (active low) -----------------------------------------
set_property -dict {PACKAGE_PIN N14 IOSTANDARD LVCMOS33} [get_ports {led[0]}]
set_property -dict {PACKAGE_PIN P15 IOSTANDARD LVCMOS33} [get_ports {led[1]}]
set_property -dict {PACKAGE_PIN P16 IOSTANDARD LVCMOS33} [get_ports {led[2]}]
set_property -dict {PACKAGE_PIN R16 IOSTANDARD LVCMOS33} [get_ports {led[3]}]

# ---- four board keys (active low when pressed) ----------------------------
set_property -dict {PACKAGE_PIN U17 IOSTANDARD LVCMOS33} [get_ports {key[0]}]
set_property -dict {PACKAGE_PIN P17 IOSTANDARD LVCMOS33} [get_ports {key[1]}]
set_property -dict {PACKAGE_PIN V17 IOSTANDARD LVCMOS33} [get_ports {key[2]}]
set_property -dict {PACKAGE_PIN N17 IOSTANDARD LVCMOS33} [get_ports {key[3]}]

# ---- LEDs next to the RJ45 jacks (heartbeat during bring-up) --------------
set_property -dict {PACKAGE_PIN U7 IOSTANDARD LVCMOS33} [get_ports {eth_led[0]}]
set_property -dict {PACKAGE_PIN U6 IOSTANDARD LVCMOS33} [get_ports {eth_led[1]}]
set_property -dict {PACKAGE_PIN P5 IOSTANDARD LVCMOS33} [get_ports {eth_led[2]}]
set_property -dict {PACKAGE_PIN T6 IOSTANDARD LVCMOS33} [get_ports {eth_led[3]}]

# ---- SNES gamepad on the left 2x34 header (exter_io1) ---------------------
#   header pin 1 -> pad_latch, pin 2 -> pad_clk, pin 3 -> pad_data,
#   plus 3V3 and GND.  All three are bank-14 HR I/Os.
set_property -dict {PACKAGE_PIN P14 IOSTANDARD LVCMOS33} [get_ports pad_latch]
set_property -dict {PACKAGE_PIN R14 IOSTANDARD LVCMOS33} [get_ports pad_clk]
# pad_data is an open-drain line on a real pad (pull-up lives in the pad), so with
# no pad connected this pin floats.  A floating CMOS input picks up noise, which
# pad_input.v would decode as phantom button presses - always enable the internal
# pull-up so "no pad" reads as "everything released".
set_property -dict {PACKAGE_PIN Y18 IOSTANDARD LVCMOS33} [get_ports pad_data]
set_property PULLUP TRUE [get_ports pad_data]

# ---- input bridge MCU -> FPGA, one 3.3 V UART line (exter_io1 pin 4) ------
# 115200 8N1, 4-byte frame, see rtl/input/uart_btn.v.
set_property -dict {PACKAGE_PIN W17 IOSTANDARD LVCMOS33} [get_ports uart_btn_rx]

# ---- SDRAM (core board M12L64322A, 32-bit) ------------------------------
# CS#, CKE and DQM[3:0] are wired to constants on the XI050AB baseboard (see the
# vendor sdram_test/src/top.xdc, where they are commented out as 恒GND / 恒3V3),
# so they are not FPGA pins and do not appear here.
set_property -dict {PACKAGE_PIN C20 IOSTANDARD LVCMOS33} [get_ports {sdram_a[0]}]
set_property -dict {PACKAGE_PIN C19 IOSTANDARD LVCMOS33} [get_ports {sdram_a[1]}]
set_property -dict {PACKAGE_PIN C13 IOSTANDARD LVCMOS33} [get_ports {sdram_a[2]}]
set_property -dict {PACKAGE_PIN F13 IOSTANDARD LVCMOS33} [get_ports {sdram_a[3]}]
set_property -dict {PACKAGE_PIN G13 IOSTANDARD LVCMOS33} [get_ports {sdram_a[4]}]
set_property -dict {PACKAGE_PIN G15 IOSTANDARD LVCMOS33} [get_ports {sdram_a[5]}]
set_property -dict {PACKAGE_PIN F14 IOSTANDARD LVCMOS33} [get_ports {sdram_a[6]}]
set_property -dict {PACKAGE_PIN F18 IOSTANDARD LVCMOS33} [get_ports {sdram_a[7]}]
set_property -dict {PACKAGE_PIN E13 IOSTANDARD LVCMOS33} [get_ports {sdram_a[8]}]
set_property -dict {PACKAGE_PIN E18 IOSTANDARD LVCMOS33} [get_ports {sdram_a[9]}]
set_property -dict {PACKAGE_PIN C14 IOSTANDARD LVCMOS33} [get_ports {sdram_a[10]}]
set_property -dict {PACKAGE_PIN D19 IOSTANDARD LVCMOS33} [get_ports {sdram_ba[0]}]
set_property -dict {PACKAGE_PIN B13 IOSTANDARD LVCMOS33} [get_ports {sdram_ba[1]}]
set_property -dict {PACKAGE_PIN A14 IOSTANDARD LVCMOS33} [get_ports sdram_nras]
set_property -dict {PACKAGE_PIN D14 IOSTANDARD LVCMOS33} [get_ports sdram_ncas]
set_property -dict {PACKAGE_PIN D17 IOSTANDARD LVCMOS33} [get_ports sdram_nwe]
set_property -dict {PACKAGE_PIN E14 IOSTANDARD LVCMOS33} [get_ports sdram_clk]
set_property -dict {PACKAGE_PIN F21 IOSTANDARD LVCMOS33} [get_ports {sdram_dq[0]}]
set_property -dict {PACKAGE_PIN E22 IOSTANDARD LVCMOS33} [get_ports {sdram_dq[1]}]
set_property -dict {PACKAGE_PIN F20 IOSTANDARD LVCMOS33} [get_ports {sdram_dq[2]}]
set_property -dict {PACKAGE_PIN E21 IOSTANDARD LVCMOS33} [get_ports {sdram_dq[3]}]
set_property -dict {PACKAGE_PIN F19 IOSTANDARD LVCMOS33} [get_ports {sdram_dq[4]}]
set_property -dict {PACKAGE_PIN D22 IOSTANDARD LVCMOS33} [get_ports {sdram_dq[5]}]
set_property -dict {PACKAGE_PIN E19 IOSTANDARD LVCMOS33} [get_ports {sdram_dq[6]}]
set_property -dict {PACKAGE_PIN D21 IOSTANDARD LVCMOS33} [get_ports {sdram_dq[7]}]
set_property -dict {PACKAGE_PIN K21 IOSTANDARD LVCMOS33} [get_ports {sdram_dq[8]}]
set_property -dict {PACKAGE_PIN L21 IOSTANDARD LVCMOS33} [get_ports {sdram_dq[9]}]
set_property -dict {PACKAGE_PIN K22 IOSTANDARD LVCMOS33} [get_ports {sdram_dq[10]}]
set_property -dict {PACKAGE_PIN M21 IOSTANDARD LVCMOS33} [get_ports {sdram_dq[11]}]
set_property -dict {PACKAGE_PIN L20 IOSTANDARD LVCMOS33} [get_ports {sdram_dq[12]}]
set_property -dict {PACKAGE_PIN M22 IOSTANDARD LVCMOS33} [get_ports {sdram_dq[13]}]
set_property -dict {PACKAGE_PIN N20 IOSTANDARD LVCMOS33} [get_ports {sdram_dq[14]}]
set_property -dict {PACKAGE_PIN M20 IOSTANDARD LVCMOS33} [get_ports {sdram_dq[15]}]
set_property -dict {PACKAGE_PIN B18 IOSTANDARD LVCMOS33} [get_ports {sdram_dq[16]}]
set_property -dict {PACKAGE_PIN D20 IOSTANDARD LVCMOS33} [get_ports {sdram_dq[17]}]
set_property -dict {PACKAGE_PIN A19 IOSTANDARD LVCMOS33} [get_ports {sdram_dq[18]}]
set_property -dict {PACKAGE_PIN A21 IOSTANDARD LVCMOS33} [get_ports {sdram_dq[19]}]
set_property -dict {PACKAGE_PIN A20 IOSTANDARD LVCMOS33} [get_ports {sdram_dq[20]}]
set_property -dict {PACKAGE_PIN B21 IOSTANDARD LVCMOS33} [get_ports {sdram_dq[21]}]
set_property -dict {PACKAGE_PIN C22 IOSTANDARD LVCMOS33} [get_ports {sdram_dq[22]}]
set_property -dict {PACKAGE_PIN B22 IOSTANDARD LVCMOS33} [get_ports {sdram_dq[23]}]
set_property -dict {PACKAGE_PIN G21 IOSTANDARD LVCMOS33} [get_ports {sdram_dq[24]}]
set_property -dict {PACKAGE_PIN G22 IOSTANDARD LVCMOS33} [get_ports {sdram_dq[25]}]
set_property -dict {PACKAGE_PIN H20 IOSTANDARD LVCMOS33} [get_ports {sdram_dq[26]}]
set_property -dict {PACKAGE_PIN H22 IOSTANDARD LVCMOS33} [get_ports {sdram_dq[27]}]
set_property -dict {PACKAGE_PIN J20 IOSTANDARD LVCMOS33} [get_ports {sdram_dq[28]}]
set_property -dict {PACKAGE_PIN J22 IOSTANDARD LVCMOS33} [get_ports {sdram_dq[29]}]
set_property -dict {PACKAGE_PIN G20 IOSTANDARD LVCMOS33} [get_ports {sdram_dq[30]}]
set_property -dict {PACKAGE_PIN J21 IOSTANDARD LVCMOS33} [get_ports {sdram_dq[31]}]

# ---- SD card slot (4-wire SPI mode) --------------------------------------
# From the vendor's XI050AB pin table.  All four are ordinary HR I/Os.
set_property -dict {PACKAGE_PIN L6 IOSTANDARD LVCMOS33} [get_ports sd_ncs]
set_property -dict {PACKAGE_PIN L5 IOSTANDARD LVCMOS33} [get_ports sd_dclk]
set_property -dict {PACKAGE_PIN W6 IOSTANDARD LVCMOS33} [get_ports sd_mosi]
# MISO is driven by the card, so with no card inserted it floats.  NOTE: the
# PULLUP below does NOT take effect - nextpnr-xilinx silently ignores this
# property on inputs, and the Makefile's fasm post-processing step currently
# only forces the pull-up for pad_data (Y18).  If "no card" ever shows up as
# noise or a mis-enumerated card, extend that sed step to this pin's tile
# (V7 = RIOB33_X43Y11) as well - see docs/sd-card.md / AGENTS.md section 7.2.
set_property -dict {PACKAGE_PIN V7 IOSTANDARD LVCMOS33} [get_ports sd_miso]
set_property PULLUP TRUE [get_ports sd_miso]

# ---- HDMI output ---------------------------------------------------------
# The vendor xdc only constrains the _p side (Vivado infers the partner); here
# both halves of each bank-34 pair are given explicitly. Verified from
# package_pins.csv:
#   W1  IO_L5P_T0_34 / Y1  IO_L5N_T0_34   -> TMDS clock
#   AA1 IO_L7P_T1_34 / AB1 IO_L7N_T1_34   -> TMDS data 0
#   W2  IO_L4P_T0_34 / Y2  IO_L4N_T0_34   -> TMDS data 1
#   AB3 IO_L8P_T1_34 / AB2 IO_L8N_T1_34   -> TMDS data 2
set_property -dict {PACKAGE_PIN W1  IOSTANDARD TMDS_33} [get_ports tmds_clk_p]
set_property -dict {PACKAGE_PIN Y1  IOSTANDARD TMDS_33} [get_ports tmds_clk_n]
set_property -dict {PACKAGE_PIN AA1 IOSTANDARD TMDS_33} [get_ports {tmds_d_p[0]}]
set_property -dict {PACKAGE_PIN AB1 IOSTANDARD TMDS_33} [get_ports {tmds_d_n[0]}]
set_property -dict {PACKAGE_PIN W2  IOSTANDARD TMDS_33} [get_ports {tmds_d_p[1]}]
set_property -dict {PACKAGE_PIN Y2  IOSTANDARD TMDS_33} [get_ports {tmds_d_n[1]}]
set_property -dict {PACKAGE_PIN AB3 IOSTANDARD TMDS_33} [get_ports {tmds_d_p[2]}]
set_property -dict {PACKAGE_PIN AB2 IOSTANDARD TMDS_33} [get_ports {tmds_d_n[2]}]

# ---- timing ---------------------------------------------------------------
# Only the reference clock is constrained here.  nextpnr derives the PLL's VCO
# and all output clocks itself from the CLKFBOUT->BUFG->CLKFBIN feedback loop
# (see rtl/board/clk_gen.v); hand-written create_clock lines on those internal
# nets are not needed and can conflict with the derived constraints.
