# sim/sdram - testbenches for the SDRAM cartridge

Self-checking iverilog benches for the SDRAM cartridge path:

| bench | what it proves |
| --- | --- |
| `tb_sdram.v` | `rtl/sdram/sdram_ctrl.v` (ported NESTang `sdram_nes.v`) against the behavioural `M12L64322A` model and against the NESTang reference model `sdram_sim.v` that the NES core is normally debugged on. |
| `tb_cart_wide.v` | `rtl/sdram/cart_sdram_wide.v` - the whole cartridge (map + controller + PLL) end to end: every region of the new 1 MB map, both ports, the 2-edge NES latency contract, and (as evidence for the design note below) the measured latency of the controller's second "RV" channel. |

Sections 1-4 below are the original controller bench. The 1 MB cartridge map and
the Phase 2 analysis are described in **"cart_sdram_wide"** further down.

## Files

| file | what it is |
| --- | --- |
| `tb_sdram.v` | controller bench: clocks, stimulus, checks, summary |
| `tb_cart_wide.v` | cartridge bench for `cart_sdram_wide.v`: map regions, adjacency, cross-port, latency contract, RV-latency probe |
| `sdram_model.v` | behavioural M12L64322A: command decode, bank/row/column, CL2 read latency, per-byte DQM, refresh counted, tRCD/tRP/tRC/tMRD checks |
| `sdram_ref_sim.v` | iverilog-portable copy of `ref/nestang/src/verilator/sdram_sim.v` (the upstream reference model). Mechanical changes only, listed in its header: module renamed, `configPackage` -> two module parameters, `inout reg` -> `inout wire`, unpacked array ranges spelled Verilog-2001 style, block-scope declarations hoisted. No behavioural change. |

## Run

Everything runs inside the reference devshell (`iverilog 13`, `yosys 0.67`):

```bash
cd /home/xu/project/fpga_hello && nix develop --command bash -c '
  cd /home/xu/project/fpga_game/sim/sdram &&
  iverilog -g2005 -DSIMULATION -o tb_sdram.out \
      tb_sdram.v sdram_model.v sdram_ref_sim.v \
      ../../rtl/sdram/sdram_ctrl.v ../../rtl/sdram/sdram_clkgen.v &&
  ./tb_sdram.out'
```

`-DSIMULATION` selects the behavioural PLL inside `sdram_clkgen.v` (the real
`PLLE2_ADV` is only compiled for synthesis).  Parameters can be overridden on the
command line, e.g. to sweep the DRAM clock phase:

```bash
iverilog -g2005 -DSIMULATION -Ptb_sdram.PHASE_DRAM_DEG=180 \
         -Ptb_sdram.VERBOSE=0 ... && ./tb_sdram.out
```

Exit status is not meaningful (the bench always calls `$finish`); read the last
two lines - `PASS : N checks, 0 failures` or `FAIL : ...`.

# cart_sdram_wide - the full 1 MB cartridge map

`rtl/sdram/cart_sdram_wide.v` is the cartridge that `rtl/board/top.v`
instantiates (`u_cart`). It replaced `rtl/board/cart_sdram.v` as a **drop-in**:
same port list, same `init_busy`, same pins, same timing contract, so the swap
in `top.v` was one line:

```diff
-    cart_sdram      u_cart (
+    cart_sdram_wide u_cart (
```

`rtl/board/cart_sdram.v` is no longer instantiated anywhere and is kept only for
reference (its save-RAM/CHR-RAM alias is fixed here).

## Why the map can be re-planned but not enlarged (the DQM constraint)

The XI050AB baseboard ties the DRAM's `DQM[3:0]` to GND (`#恒GND` in the vendor's
own `sdram_test/src/top.xdc`), so every write hits a whole 32-bit word. The
cartridge therefore stores **one NES byte per 32-bit word** (lane 0 only), which
turns the two NES-visible banks (2 banks x 2048 rows x 256 cols) into
`2 x 2048 x 256 = 1,048,576` usable bytes = **1 MB, indices 0x00000..0xFFFFF**.
That 1 MB is the hard ceiling for anything ports A/B can reach; `cart_sdram.v`
only used 806 KB of it (and its RAM window had an aliasing bug).

## The map

| region | cart byte address (from `rtl/vendor/nestang/cart.sv`) | logical index | size |
| --- | --- | --- | --- |
| PRG ROM | `0x000000..0x07FFFF` (`0x080000..0x1FFFFF` fold onto it) | `0x00000..0x7FFFF` | **512 KB** |
| CHR ROM | `0x200000..0x277FFF` (`0x278000..0x2FFFFF` wrap inside it) | `0x80000..0xF7FFF` | **480 KB** |
| VRAM | `0x300000..0x3007FF` (in a 4 KB window) | `0xF8000..0xF87FF` | **2 KB** |
| WRAM | `0x380000..0x3807FF` (`prg_ain < 0x2000`, 4 KB window) | `0xF9000..0xF907FF` | **2 KB** |
| SRAM (battery) | `0x3C0000..0x3C1FFF` | `0xFA000..0xFBFFF` | **8 KB** |
| CHR-RAM | `0x3FE000..0x3FFFFF` (MMC3 TQROM/MMC6/mapper 74/191/192/194/195) | `0xFC000..0xFDFFF` | **8 KB** |
| unmapped cart RAM space | other `0x3xxxxx` (no mapper in this tree produces one) | `0xFE000..0xFEFFF` | 4 KB scratch |
| reserved | - | `0xFF000..0xFFFFF` | 4 KB |

Arithmetic (all indices are 20-bit word indices):

```
    0x00000                      PRG start
  + 0x80000 = 0x80000           CHR start          PRG 512 KB + CHR 480 KB = 992 KB
  + 0x78000 = 0xF8000           VRAM start
  + 0x01000 = 0xF9000           WRAM start         + VRAM 4 + WRAM 4 = 1000 KB
  + 0x01000 = 0xFA000           SRAM start
  + 0x02000 = 0xFC000           CHR-RAM start      + SRAM 8 + CHR-RAM 8 = 1016 KB
  + 0x02000 = 0xFE000           scratch start
  + 0x01000 = 0xFF000           reserved start     + scratch 4 + reserved 4 = 1024 KB
  + 0x01000 = 0x100000 = 2^20   end
```

The bases are strictly increasing and contiguous, so **no two regions overlap**,
and the highest index used is `0xFFFFF = 1,048,575 < 2^20`. 1024 KB of DRAM
index space carries **1012 KB of usable regions** (the VRAM/WRAM windows are
4 KB each because they decode `a[11:0]`, but the console only ever drives
`a[10:0]` = 2 KB).

Before -> after (regions, i.e. distinct usable bytes):

| | before (`cart_sdram.v`) | after (`cart_sdram_wide.v`) |
| --- | --- | --- |
| PRG ROM | 512 KB | 512 KB |
| CHR ROM | 256 KB | **480 KB** |
| VRAM / WRAM | 2 + 2 KB | 2 + 2 KB |
| SRAM / CHR-RAM | 8 + 8 KB **with a 2 KB alias** | 8 + 8 KB, disjoint |
| **total** | **788 KB** (806 KB index span) | **1012 KB** (1024 KB span) |

The alias fixed: `cart_sdram.v` computed the RAM window as
`0xC0000 + (a[19:16] << 11) + a[12:0]`, so save RAM (`0xC6000..0xC7FFF`) and
CHR-RAM (`0xC7800..0xC97FF`) overlapped in `0xC7800..0xC7FFF`; save-RAM bytes
`0x1800..0x1FFF` aliased the first 2 KB of CHR-RAM. The new map keeps them apart,
and `tb_cart_wide.v` test [4] is a regression test on exactly that pair
(`0x3C1800` vs `0x3FE000`).

## Run the wide bench

```bash
cd /home/xu/project/fpga_game && nix develop --command bash -c '
  cd sim/sdram &&
  iverilog -g2005 -DSIMULATION -o tb_cart_wide.out \
      tb_cart_wide.v sdram_model.v sdram_ref_sim.v \
      ../../rtl/sdram/cart_sdram_wide.v ../../rtl/sdram/sdram_ctrl.v \
      ../../rtl/sdram/sdram_clkgen.v &&
  ./tb_cart_wide.out'
```

Same `-DSIMULATION` requirement as the controller bench (behavioural PLL), and
same "read the last two lines" convention.

## What the wide bench proves (all checks pass)

Latest run: **`PASS : 407 checks, 0 failures`**, DRAM counters
`ACTIVE 293, READ 189, WRITE 104, PRECHARGE 1, REFRESH 13, MRS 1, ERR 0`.

1. **init** - one `MODE REGISTER SET` (CL2 / burst 1), two `AUTO REFRESH` and a
   `PRECHARGE ALL` first, `busy` released, >= 200 us power-on wait, no DRAM
   command/timing violations. Identical to the controller bench, now through the
   whole cartridge.
2. **every region, lowest + highest address** - write through port B, read back
   through port B *and* through port A, plus "the two ends of the region do not
   alias each other". The DUT is compared with `sdram_ref_sim` (the `sdram_sim.v`
   the core is debugged against) on every read.
3. **adjacency** - logically adjacent byte addresses (`X`, `X+1`, the 4-byte
   groups) inside each region and **across every region boundary** (the boundary
   pairs are consecutive DRAM words), written with different data and read back
   through both ports.
4. **regression** - the save-RAM/CHR-RAM pair that aliased in `cart_sdram.v`.
5. **ROM folding / wrapping** - PRG above 512 KB folds onto the 512 KB image and
   CHR above 480 KB wraps *inside* the CHR window; neither ever reaches the RAM
   window.
6. **stamp** - a unique byte at 30 addresses spread over the whole map (every
   region low/mid/high, both sides of every boundary), read back through B and
   through A. Any two aliasing addresses show up as a wrong byte. Checked
   sensitive: re-introducing a collision makes this test fail (done by mutation).
7. **latency contract** - for both ports and every region kind, an isolated read
   must (a) return the right byte, (b) become valid on **exactly the same
   clk_nes edge as `sdram_sim.v`**, (c) become valid 2 sampling edges after the
   request, and (d) *not* be valid one edge earlier (checked against a primed,
   different previous byte). That is the "2 clk edges later" contract of
   `rtl/board/cart_mem.v`, unchanged.
8. **pipelined cadence** - 16 back-to-back slots, one request per slot, ports
   alternating, data checked at the fixed 2-edge offset.
9. **DRAM health** - zero model errors, one `ACTIVE` per `READ`/`WRITE`, refresh
   running, and the NES ports only ever touch banks 0/1.

## Synthesis of the wide cartridge

```bash
cd /home/xu/project/fpga_game && nix develop --command bash -c '
  yosys -p "read_verilog rtl/sdram/cart_sdram_wide.v rtl/sdram/sdram_ctrl.v rtl/sdram/sdram_clkgen.v;
            synth_xilinx -top cart_sdram_wide -arch xc7 -flatten; stat"'
```

| cell | `cart_sdram.v` (before) | `cart_sdram_wide.v` (after) |
| --- | --- | --- |
| LUT1/LUT2/LUT3/LUT4/LUT5/LUT6 | 24/14/24/57/54/51 = 224 | 3/47/28/37/15/44 = **174** |
| MUXF7 / MUXF8 | 48 / 21 | 12 / 4 |
| CARRY4 | 17 | 7 |
| FDRE + FDSE | 114 + 2 = 116 | 114 + 2 = 116 |
| BUFG / PLLE2_ADV | 2 / 1 | 2 / 1 |
| IBUF / IOBUF / OBUF | 67 / 32 / 34 | 67 / 32 / 34 |
| BRAM / DSP | 0 / 0 | 0 / 0 |

The wide decode is *cheaper* than `cart_sdram.v`'s despite covering 28 KB
more: it is a small `case` on address bits, where `cart_sdram.v` built a 20-bit
adder plus a shift for the RAM window.

`verilator --lint-only -Wall -Wno-fatal cart_sdram_wide.v sdram_ctrl.v
sdram_clkgen.v --top-module cart_sdram_wide` is clean apart from the expected
missing Xilinx primitives (`PLLE2_ADV`, 2x `BUFG`, only in the non-`SIMULATION`
branch) and the same benign warnings `cart_sdram.v` produces (`PINCONNECTEMPTY`
for the deliberately unconnected CS#/CKE/RV pins).

## Phase 2: DRAM banks 2/3 through the controller's RV port - NOT implemented

The controller's second ("RV") channel addresses DRAM banks 2 and 3, i.e. the
4 MB of the part the A/B ports cannot reach. It was analysed and **deliberately
not used**; this is why.

### What the RV channel actually is (from `sdram_ctrl.v`)

`rv_addr` is `[20:1]`; the controller forms `next_addr[1] = {rv_addr, 1'b0}`,
then

```
rv_ba   = {1'b1, next_addr[1][20]} => banks 2/3 (rv_addr[20] = BA1)
rv_row  = {1'b0, next_addr[1][19:10]}  (10 rows -> 1024 rows per bank)
column  = addr_latch[1][9:2]           (256 columns)
half    = addr_latch[1][1]             (16-bit half of the 32-bit word)
```

so the channel is 2 banks x 1024 rows x 256 columns x 2 halfwords = **2 MB of
16-bit space**.

The slot structure is the problem. In the 6-fclk slot, the NES ports own
`cycle[0]` (RAS) and `cycle[1]` (CAS), and the RV port owns `cycle[2]` (RAS) and
`cycle[4]` (CAS):

| edge | NES ports (A/B) | RV port |
| --- | --- | --- |
| `cycle[0]` | ACTIVE | - |
| `cycle[1]` | READ/WRITE | - |
| `cycle[2]` | - | ACTIVE |
| `cycle[4]` | capture DQ (`doutX`) | READ/WRITE + `rv_req_ack` |
| next slot `cycle[1]` | - | capture DQ (`rv_dout`) |

### Lane policy (16-bit writes with DQM grounded)

For RV writes the controller drives
`SDRAM_DQM <= addr_latch[1][1] ? {~ds[1], 2'b11} : {2'b11, ~ds[1]}` and
`dq_out <= {din_latch[1], din_latch[1]}`. In RTL that is correct halfword/byte
masking (`rv_ds` picks bytes within the selected half), but **on this board DQM
is grounded**, so the mask is ignored and the whole 32-bit word takes the
replicated `rv_din`. A 16-bit write to half 0 therefore also overwrites half 1.

Safe policy given that: **one logical byte per 32-bit word on the RV channel
too** - drive `rv_din = {b, b}` and `rv_ds = 2'b11`, so all four lanes get the
same byte and the write is correct whether or not DQM is honoured; read back at
`rv_addr[1] = 0` and take `rv_dout[7:0]`. That wastes three quarters of the RV
address space: **512 KB usable** out of the 2 MB, and it is still the same
"one byte per word" discipline the NES ports use.

### The blocker: latency, measured

`tb_cart_wide.v` test [10] instantiates a second, independent
`sdram_ctrl` + `sdram_model` (its own PLL and pins) and measures the RV path with
a request driven at exactly the clkref rising edge, like a NES port request:

```
    rv_dout after 1 clk_nes edge = 1111, after 2 edges = 1111   <- still the OLD value
    new RV read data 2222 visible 4 clk_nes edges after the request edge
    (the NES bus contract is 2 edges)
```

In fclk terms: request visible at E, RV ACTIVE at E+4, RV CAS at E+6, DQ captured
at E+9 - one whole clk_nes later than the A/B path (ACTIVE E+2, CAS E+3, capture
E+6). The data is therefore first visible at the **4th** clk_nes sampling edge,
where the core samples at the **2nd**.

This cannot be papered over in a wrapper: the address is only known when the
request pulse arrives, and the earliest possible RV read data is one clk_nes
after that. Ports A *and* B are both affected, and the NES core samples the
cartridge byte on a fixed clk_nes edge (that is what makes the whole BRAM
cartridge interface work), so **any address-selected split that routes some
accesses through the RV channel gives those addresses one clk_nes more latency
and the core reads the previous access's byte**. The RV channel's lower priority
is not the issue - its slot position is.

Conclusion: Phase 2 is not safe for a *unified* byte address space without
changing the controller or the core.

### What would be required to reach banks 2/3

Prefer reaching them the same way banks 0/1 are reached, not via the RV port:

1. In `rtl/sdram/sdram_ctrl.v`: widen `addrA`/`addrB` from `[21:0]` to `[22:0]`
   and decode `SDRAM_BA <= next_addr[0][22:21]` (and `a <= next_addr[0][20:10]`)
   in both RAS and CAS slots. Banks 0-3 then all sit on the existing
   `cycle[0]`/`cycle[1]` path with **identical latency**, no RV handshake, no
   priority change, and refresh is unaffected. Capacity would become
   `2^21 = 2 MB` of one-byte-per-word.
2. Widen the whole cart address chain from 22 to 23 bits: `cart.sv`'s
   `prg_aout`/`chr_aout`, `game_loader.v`'s `mem_addr`, and `top.v`'s
   `loader_addr_mem`/`memory_addr_*`. This is the part that touches the vendored
   core and the lead's files.
3. Re-partition the byte space, e.g. PRG at `0x000000` (1 MB, `prg_mask` code 7),
   CHR at `0x400000` (1 MB), RAM window at `0xC00000`.
4. Update `sdram_ref_sim.v` and `tb_sdram.v` in lockstep, because widening the
   controller's port breaks the current "port list identical to `sdram_sim.v`"
   property.

Without 1+2, banks 2/3 stay unused. Note that the extra capacity is not needed
by today's boot path anyway: `boot_ctrl.v` rejects `prg_size` code > 5 (512 KB)
and `chr_size` code > 5 (256 KB), so the largest image the loader accepts is
512 KB PRG + 256 KB CHR + 12 KB RAM = 780 KB, which already fits in the Phase 1
map with 232 KB to spare.

### A cheaper way to more ROM capacity (Phase 3 idea, not implemented)

ROM regions are written exactly once, in a sequential stream, by the ROM loader -
they are never single-byte-written at runtime. A 4-byte write-combining buffer
(accumulate four sequential ROM writes, emit one whole-word write, plus a read
bypass for the still-open word) would store **4 logical bytes per 32-bit word**,
i.e. up to 4 MB of ROM in the same 1 M words - and it would *use* the grounded
DQM instead of fighting it. RAM regions must keep one byte per word (the CPU
and PPU do single-byte writes at random times). It needs either a `loading`
input to know when to flush (breaks the drop-in port list) or a timeout flush
plus a read-modify bypass, so it is a bigger change than Phase 1 and was not
attempted here.

## Real-hardware risks specific to this map

* **DQM grounded** - the map stores one byte per 32-bit word for every region,
  so a write always clobbers the (unused) other three lanes only. Nothing in the
  map depends on DQM working.
* **480 KB CHR is not a power of two.** CHR offsets >= 0x78000 wrap modulo
  480 KB, *inside* the CHR window (they can never touch VRAM/WRAM/SRAM/CHR-RAM).
  This is unreachable today because `boot_ctrl.v` rejects `chr_size` code > 5
  (256 KB). If that limit is ever raised to code 6 (512 KB), the last 32 KB of a
  512 KB CHR image would alias its first 32 KB - re-cut the map or keep the
  limit at <= 480 KB.
* **PRG above 512 KB folds** onto the 512 KB image (masked like `cart_mem.v`),
  silently if a >512 KB PRG image ever got through the boot chain (it does not
  today: `boot_ctrl.v` rejects `prg_size` code > 5).
* **Init vs. the loader**: the controller drops requests during its 200 us
  power-on sequence. `top.v` handles this by holding `boot_ctrl` in reset while
  `init_busy` (`sdram_init_busy`) is high, so the loader cannot start before init
  finishes; the alternative (set `PWR_ON_US` to ~20 us) is not used.
* **Unmapped cart RAM space** (`a[19:16]` outside {0,8,C,F}) lands in the
  `0xFE000` scratch window instead of RAM. No mapper in this tree generates such
  an address (checked across all of `rtl/vendor/nestang/mappers`), but a new
  mapper would need a decode entry rather than corrupting another RAM type.

## Bench structure

```
u_clk   sdram_clkgen (behavioural PLL)  clk_nes 21.6346 MHz -> clk_sdram 64.9038 MHz
                                                           -> sdram_clk  (phase shifted)
u_ctrl  sdram_ctrl                      clocked by clk_sdram
u_dram  sdram_model @ M12L64322A        clocked by sdram_clk   (real PHY ordering)
u_ref   sdram_ref_sim  (sdram_sim.v)    clocked by clk_nes, clkref toggling per
                                        clk_nes cycle = the Verilator harness
```

`u_ctrl` and `u_ref` are driven from the **same** bus nets, so every check
compares the real controller against the reference on identical stimulus.

Clock numbers: `clk_nes` 46.2224 ns, `clk_sdram` = clk_nes/3 (exactly), `fclk`
90 deg after the clk_nes edge, DRAM clock 225 deg after it (135 deg behind
fclk) - i.e. exactly the phases `sdram_clkgen.v` ships.

## What is covered (all checks pass)

1. **Initialisation** - one `MODE REGISTER SET` with CL2 / burst length 1, two
   `AUTO REFRESH` first, `PRECHARGE ALL` first, `busy` released, >= 200 us
   power-on wait, and no command/timing violation seen by the DRAM model.
2. **Byte lanes / DQM** - each of the four byte lanes of a 32-bit word written
   on its own (through port A and through port B, in both NES banks) and read
   back, so a wrong DQM lane or a missing mask corrupts the neighbouring bytes
   and fails.  Also a walking-one pattern across one word.
3. **Banks 2 and 3** - via the RISC-V port (the 22-bit NES ports can only reach
   banks 0/1).  Includes a DQM partial write (`rv_ds = 2'b01`) where the upper
   byte must survive.
4. **NES bus pattern** - 64 back-to-back slots, port A / port B alternating,
   one request per slot, every request driven in the `clkref == 1` phase, first
   all writes then all reads; every slot's data is compared with the reference
   model at a fixed clk_nes edge offset.
5. **Refresh cadence** - bus idle for 60 us: 8 `AUTO REFRESH` = one per 7.5 us
   (JEDEC needs 8192 rows / 64 ms = one per 7.8 us).
6. **DRAM health** - zero command/timing violations, one `ACTIVE` per
   `READ`/`WRITE` (i.e. every access auto-precharged), refreshes issued.

Latest run: `PASS : 255 checks, 0 failures`, DRAM counters
`ACTIVE 159, READ 79, WRITE 80, PRECHARGE 1, REFRESH 11, MRS 1, ERR 0`.

## Measured latency (the contract that had to match `sdram_sim.v`)

With the request asserted for one `clk_nes` cycle in the `clkref == 1` phase, and
sampling `doutA`/`doutB` on `clk_nes` edges:

* **both** the real controller and `sdram_sim.v` make the data visible on the
  **same clk_nes edge, 2 clk_nes edges after the request edge** (one full slot
  later).  The bench asserts this per access (`isolated read, same edge as ref`)
  and implicitly for all 64 pipelined slots.
* in fclk terms inside the controller: request sampled at the `cycle[0]` edge
  (2 fclk after the clkref rising edge), `READ` issued at `cycle[1]`, DQ captured
  at `cycle[4]`, `doutX` updated at the `cycle[4] -> cycle[5]` edge - 92.4 ns =
  2 clk_nes after the request edge.
* `busy` is 1 only during the ~200 us init; after that it matches
  `sdram_sim.v`'s constant 0.

## DRAM clock phase: measured window

`sdram_clkgen.v` puts the DRAM clock 135 deg behind fclk (`PHASE_DRAM = 225`,
i.e. 5.78 ns).  Sweeping that parameter through the bench (`T_AC = 5.5 ns`
modelled, no FPGA clock-to-out modelled):

| PHASE_DRAM (deg) | result |
| --- | --- |
| 0 / 45 / 90 | **FAIL** - the DRAM clock leads fclk, so the part latches the previous command/address |
| 135 / 180 / 200 / 215 / **225** / 240 / 250 / 260 / 270 / 280 / 300 | PASS |
| 330 | **FAIL** - read data arrives after the controller's capture edge |

So the window is **135 deg .. 300 deg**, and the shipped 225 deg sits near its
centre (217 deg).  That is the read-capture window; the lower edge is where the
*command/DQ launch* path runs out of setup, and the real tCO of the IOB flops
(not modelled) eats into the lower edge, which is why 225 was chosen rather than
the analytical read optimum of ~146 deg.  See the header of `sdram_clkgen.v` for
the datasheet arithmetic.

## What this bench does NOT prove (real-hardware risk)

* **Real PHY timing.**  The model applies tAC = 5.5 ns (datasheet max) to DQ and
  nothing else: no board skew, no IBUF/OBUF delays, no clock-tree insertion
  delay, no DQ hold time (the model releases DQ tAC after the burst instead of
  tOHZ).  The phase numbers above are therefore a *sanity* check on the logic
  and the phase ordering, not a sign-off of the interface.  The internal timing
  that nextpnr reports for this design (fclk 308 MHz achievable vs 64.9 MHz
  needed) is not the DRAM interface timing.
* **DQM byte-group correctness at the pins.**  The bench proves the RTL asserts
  the right DQM bit for the right 8-bit lane; which physical ball is DQM0 still
  has to be confirmed (they are missing from `docs/pinout-xi050ab.md`, see
  `rtl/sdram/sdram_pins.md`).  A swapped DQM pair shows up immediately on
  hardware as "writing one byte corrupts another".
* **Refresh vs. data retention.**  The model counts refresh commands and checks
  their timing, but the memory array does not decay, so a too-slow refresh rate
  cannot fail in simulation.  The bench does measure the idle-bus refresh
  interval (7.5 us).  While the cartridge bus is 100% busy, refresh is only
  issued in the idle `cycle[2]` slot - upstream's design; `sdram_ctrl.v` makes
  the deadline sticky so the first idle slot services it, but a decoder that
  never idles would still starve it.
* **The 200 us init vs. the ROM loader.**  This controller ignores requests
  until init finishes, and `rtl/board/top.v` now holds `boot_ctrl` in reset until
  `init_busy` drops (`resetn = sys_resetn & ~sdram_init_busy`), so the loader
  cannot stream into a cartridge that is still initialising.  See the
  INTEGRATION NOTE in `sdram_ctrl.v` for the alternative (`PWR_ON_US` ~20 us).
* **clk_nes <-> clk_sdram phase.**  The bench uses the idealised relation (fclk
  edges at fixed offsets from clk_nes edges, exactly what `sdram_clkgen.v` asks
  the PLL for).  Whether the PLL honours `CLKOUT0_PHASE = 90` on silicon is not
  simulated here; a wrong phase shows up as every read returning the *previous*
  access's byte, or as nothing at all.
* The project README's clock row quotes nextpnr's reported *maximum*
  frequencies ("Max frequency for clock 'clk_nes': 42.88 MHz (PASS at
  21.63 MHz)"), i.e. timing slack for that domain - not the frequency the PLL
  actually runs at.  If you ever measure `clk_nes` itself and it is not
  ~21.6 MHz, check `-DCLK_SELFTEST` before blaming the SDRAM.

## Synthesis / P&R check for the controller

```bash
cd /home/xu/project/fpga_hello && nix develop --command bash -c '
  cd /home/xu/project/fpga_game &&
  yosys -p "read_verilog rtl/sdram/sdram_ctrl.v;
            synth_xilinx -top sdram_ctrl -arch xc7 -flatten"'
```

`sdram_ctrl` alone: 231 estimated LCs, 194 flip-flops (188 FDRE + 6 FDSE),
195 IO buffers (107 IBUF / 32 IOBUF / 56 OBUF), no BRAM, no DSP, 7 CARRY4.

A throwaway top (kept in /tmp, not part of this repo) with two PLLs - the existing
`clk_gen` arrangement plus `sdram_clkgen` - the controller and every SDRAM pin
from `sdram_pins.md` places and routes cleanly on `xc7a50tfgg484`: 2
PLLE2_ADV, 4 BUFGCTRL, 364 SLICE_LUTX, 177 SLICE_FFX, 0 errors, 0 warnings,
`fclk` timing PASS at 305 MHz (64.9 MHz needed).

