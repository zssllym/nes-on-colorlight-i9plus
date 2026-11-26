# SDRAM pins - Colorlight i9+ v6.1 core board / XI050AB baseboard

Part: **M12L64322A** (512K x 32 x 4 banks = 8 MiB), 3.3 V LVCMOS, all balls
`IOSTANDARD LVCMOS33`.  FPGA: XC7A50T-FGG484-1.

Source of the balls below: **docs/pinout-xi050ab.md** (which in turn extracts the
seller's `XI050AB/all_test/src/top.xdc`).  Every ball listed there for the SDRAM
is reproduced here LSB-first, exactly as the doc has it, mapped onto the port
names of `rtl/sdram/sdram_ctrl.v` / `rtl/sdram/sdram_clkgen.v`.

## The table

| signal (this design) | DRAM pin | FPGA ball | IOSTANDARD | notes |
| --- | --- | --- | --- | --- |
| `sdram_clk` | CLK | **E14** | LVCMOS33 | from sdram_clkgen, phase-shifted PLL output |
| `sdram_cs_n` | CS# | **??** | LVCMOS33 | **NOT IN docs/pinout-xi050ab.md** |
| `sdram_ras_n` | RAS# | **A14** | LVCMOS33 |  |
| `sdram_cas_n` | CAS# | **D14** | LVCMOS33 |  |
| `sdram_we_n` | WE# | **D17** | LVCMOS33 |  |
| `sdram_cke` | CKE | **??** | LVCMOS33 | **NOT IN docs/pinout-xi050ab.md** |
| `sdram_ba[0]` | BA0 | **D19** | LVCMOS33 |  |
| `sdram_ba[1]` | BA1 | **B13** | LVCMOS33 |  |
| `sdram_a[0]` | A0 | **C20** | LVCMOS33 |  |
| `sdram_a[1]` | A1 | **C19** | LVCMOS33 |  |
| `sdram_a[2]` | A2 | **C13** | LVCMOS33 |  |
| `sdram_a[3]` | A3 | **F13** | LVCMOS33 |  |
| `sdram_a[4]` | A4 | **G13** | LVCMOS33 |  |
| `sdram_a[5]` | A5 | **G15** | LVCMOS33 |  |
| `sdram_a[6]` | A6 | **F14** | LVCMOS33 |  |
| `sdram_a[7]` | A7 | **F18** | LVCMOS33 |  |
| `sdram_a[8]` | A8 | **E13** | LVCMOS33 |  |
| `sdram_a[9]` | A9 | **E18** | LVCMOS33 |  |
| `sdram_a[10]` | A10 | **C14** | LVCMOS33 | A10 also = auto-precharge / precharge-all |
| `sdram_dqm[0]` | DQM0 (byte lane 0) | ?? | LVCMOS33 | **NOT IN docs/pinout-xi050ab.md**; masks DQ[7:0] |
| `sdram_dqm[1]` | DQM1 (byte lane 1) | ?? | LVCMOS33 | **NOT IN docs/pinout-xi050ab.md**; masks DQ[15:8] |
| `sdram_dqm[2]` | DQM2 (byte lane 2) | ?? | LVCMOS33 | **NOT IN docs/pinout-xi050ab.md**; masks DQ[23:16] |
| `sdram_dqm[3]` | DQM3 (byte lane 3) | ?? | LVCMOS33 | **NOT IN docs/pinout-xi050ab.md**; masks DQ[31:24] |
| `sdram_dq[0]` | DQ0 | **F21** | LVCMOS33 | DQ byte group 0 (DQM0) |
| `sdram_dq[1]` | DQ1 | **E22** | LVCMOS33 | byte group 0 |
| `sdram_dq[2]` | DQ2 | **F20** | LVCMOS33 | byte group 0 |
| `sdram_dq[3]` | DQ3 | **E21** | LVCMOS33 | byte group 0 |
| `sdram_dq[4]` | DQ4 | **F19** | LVCMOS33 | byte group 0 |
| `sdram_dq[5]` | DQ5 | **D22** | LVCMOS33 | byte group 0 |
| `sdram_dq[6]` | DQ6 | **E19** | LVCMOS33 | byte group 0 |
| `sdram_dq[7]` | DQ7 | **D21** | LVCMOS33 | byte group 0 |
| `sdram_dq[8]` | DQ8 | **K21** | LVCMOS33 | DQ byte group 1 (DQM1) |
| `sdram_dq[9]` | DQ9 | **L21** | LVCMOS33 | byte group 1 |
| `sdram_dq[10]` | DQ10 | **K22** | LVCMOS33 | byte group 1 |
| `sdram_dq[11]` | DQ11 | **M21** | LVCMOS33 | byte group 1 |
| `sdram_dq[12]` | DQ12 | **L20** | LVCMOS33 | byte group 1 |
| `sdram_dq[13]` | DQ13 | **M22** | LVCMOS33 | byte group 1 |
| `sdram_dq[14]` | DQ14 | **N20** | LVCMOS33 | byte group 1 |
| `sdram_dq[15]` | DQ15 | **M20** | LVCMOS33 | byte group 1 |
| `sdram_dq[16]` | DQ16 | **B18** | LVCMOS33 | DQ byte group 2 (DQM2) |
| `sdram_dq[17]` | DQ17 | **D20** | LVCMOS33 | byte group 2 |
| `sdram_dq[18]` | DQ18 | **A19** | LVCMOS33 | byte group 2 |
| `sdram_dq[19]` | DQ19 | **A21** | LVCMOS33 | byte group 2 |
| `sdram_dq[20]` | DQ20 | **A20** | LVCMOS33 | byte group 2 |
| `sdram_dq[21]` | DQ21 | **B21** | LVCMOS33 | byte group 2 |
| `sdram_dq[22]` | DQ22 | **C22** | LVCMOS33 | byte group 2 |
| `sdram_dq[23]` | DQ23 | **B22** | LVCMOS33 | byte group 2 |
| `sdram_dq[24]` | DQ24 | **G21** | LVCMOS33 | DQ byte group 3 (DQM3) |
| `sdram_dq[25]` | DQ25 | **G22** | LVCMOS33 | byte group 3 |
| `sdram_dq[26]` | DQ26 | **H20** | LVCMOS33 | byte group 3 |
| `sdram_dq[27]` | DQ27 | **H22** | LVCMOS33 | byte group 3 |
| `sdram_dq[28]` | DQ28 | **J20** | LVCMOS33 | byte group 3 |
| `sdram_dq[29]` | DQ29 | **J22** | LVCMOS33 | byte group 3 |
| `sdram_dq[30]` | DQ30 | **G20** | LVCMOS33 | byte group 3 |
| `sdram_dq[31]` | DQ31 | **J21** | LVCMOS33 | byte group 3 |

## DQ byte groups and DQM mapping

The part has four byte masks and they are hard-wired per byte lane:

| byte lane | DQ pins | DQM pin (on the DRAM) | byte-lane select in `sdram_ctrl.v` |
| --- | --- | --- | --- |
| 0 | DQ[7:0]   | DQM0 | `addr[1:0] == 2'b00` |
| 1 | DQ[15:8]  | DQM1 | `addr[1:0] == 2'b01` |
| 2 | DQ[23:16] | DQM2 | `addr[1:0] == 2'b10` |
| 3 | DQ[31:24] | DQM3 | `addr[1:0] == 2'b11` |

`sdram_ctrl.v` masks with `SDRAM_DQM[i]` = 1 for every lane except the one
selected by `addr[1:0]`, so the mapping above is what the RTL assumes.  The
`io_sdram_dq` balls in the doc are already in byte-lane order: 0-7 (F21..D21),
8-15 (K21..M20), 16-23 (B18..B22), 24-31 (G21..J21) - four contiguous groups of
eight, each group sitting in its own corner of the package.  That is consistent
with a x32 part laid out per byte lane, but **which FPGA ball drives DQM0..DQM3
is not documented** (see below), and the *pairing* of DQM to byte group is only
verifiable by writing one byte lane and reading back the neighbours on real
hardware - the testbench can only prove the logic side (see sim/sdram/README.md).

## AMBIGUOUS / MISSING - read this before making the XDC

`docs/pinout-xi050ab.md` does **not** contain six of the signals this design
needs:

| missing signal | needed as | why it matters |
| --- | --- | --- |
| `CS#`   | output, 1 | The controller drives `SDRAM_nCS` (it is part of the command encoding: `{nCS,nRAS,nCAS,nWE}`). |
| `CKE`   | output, 1 | `sdram_ctrl.v` drives it constant 1. If the board ties it high itself, leave the port unconnected. |
| `DQM[3:0]` | output, 4 | **Functionally required.** The NES writes 8-bit data into a 32-bit word; without byte masking a single-byte write clobbers the other three bytes. |

The doc's own header says *"SDRAM 与时序见 `XI050AB/sdram_test/src/top.xdc`"* - i.e.
the SDRAM pin list lives in the seller's `sdram_test` project, and what was
extracted into the doc is evidently only part of it (it has CLK, RAS#, CAS#,
WE#, BA, A, DQ but no CS#/CKE/DQM).  **Get those seven balls from
`XI050AB/sdram_test/src/top.xdc`** (or buzz out the board) before committing a
bitstream.  This machine has no network access, so it could not be fetched here.

Fallbacks if it turns out that DQM is *not* connected to the FPGA (tied low on
the board, i.e. all four lanes always written):

* change the address map to one byte per 32-bit word - use `addr[1:0]` as the
  two low bits of the *column* instead of a byte lane inside the word, and set
  `SDRAM_DQM = 0` for writes.  Capacity through the 22-bit NES port drops from
  4 MiB to 1 MiB (still 4x the current 200 KB BRAM cartridge), and the
  `addr[1:0]`-based byte-select in `sdram_ctrl.v` (the `dq_byte` case and the
  `~ds` masking) has to be replaced by a plain 32-bit pass-through.
* or do read-modify-write (a read then a write per byte) - correct but it halves
  cartridge throughput and breaks the 2-clk_nes latency contract, so not
  recommended.

## XDC skeleton

```
# ---- SDRAM (balls from docs/pinout-xi050ab.md; ?? = NOT DOCUMENTED) ----------
set_property -dict {PACKAGE_PIN E14 IOSTANDARD LVCMOS33} [get_ports sdram_clk]
set_property -dict {PACKAGE_PIN A14 IOSTANDARD LVCMOS33} [get_ports sdram_ras_n]
set_property -dict {PACKAGE_PIN D14 IOSTANDARD LVCMOS33} [get_ports sdram_cas_n]
set_property -dict {PACKAGE_PIN D17 IOSTANDARD LVCMOS33} [get_ports sdram_we_n]
# CS#, CKE, DQM0..3: balls unknown, see above
set_property -dict {PACKAGE_PIN D19 IOSTANDARD LVCMOS33} [get_ports {sdram_ba[0]}]
set_property -dict {PACKAGE_PIN B13 IOSTANDARD LVCMOS33} [get_ports {sdram_ba[1]}]
set_property -dict {PACKAGE_PIN C20 IOSTANDARD LVCMOS33} [get_ports {sdram_a[0]}]
...        # see the table above, A1..A10 and DQ0..DQ31, all LVCMOS33
```

Do **not** add `create_clock` for `sdram_clk`.  It is a forwarded output clock:
nextpnr already derives 64.9 MHz for it from the PLL (verified: `Derived
frequency constraint of 64.9 MHz for net u_clk2.dram_pll`), and a false
`create_clock` on the output port would only add a bogus domain.
