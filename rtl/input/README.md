# rtl/input -- SNES gamepad to NES button vector

`pad_input.v` reads a stock SNES/SFC controller over its 3-wire serial
interface (LATCH / CLK / DATA) and produces a 12-bit active-high button
vector in SNES order, i.e. the same layout the nestang NES core's
`controller_snes.v` produces:

| bit | 11 | 10 | 9 | 8 | 7 | 6 | 5 | 4 | 3 | 2 | 1 | 0 |
| --- | -- | -- | - | - | -- | -- | -- | -- | -- | -- | - | - |
| button | R | L | X | A | RIGHT | LEFT | DOWN | UP | START | SELECT | Y | B |

`btns[i] = 1` means "pressed". `pad_ok = 1` means a pad answered plausibly.
With no pad, four on-board keys (active low) drive START / SELECT / B / A so
menus still work.

Files:

| file | purpose |
| --- | --- |
| `pad_input.v` | the synthesizable module (Verilog-2001/2005) |
| `tb_pad_input.v` | self-checking testbench with a SNES pad emulator |
| `README.md` | this document |

---

## 1. Interface

```verilog
module pad_input #(
    parameter integer CLK_HZ    = 21477000,  // clock frequency [Hz]
    parameter integer LATCH_DIV = 21477      // clocks between LATCH pulses
)(
    input  wire        clk,
    input  wire        resetn,     // synchronous, active low
    output reg         pad_latch,  // SNES LATCH, idle low
    output reg         pad_clk,    // SNES CLK,   idle high
    input  wire        pad_data,   // SNES DATA,  idle high (pull-up)
    input  wire [3:0]  key,        // on-board keys, active low
    output reg  [11:0] btns,       // SNES order, active high
    output wire        pad_ok      // 1 = pad answered
);
```

* Single clock domain, synchronous active-low reset; every register has a
  defined reset value (no X propagation).
* All outputs are registered. No latches (yosys: 70 `$_DFF*`/`$_SDFF*` cells,
  zero `$dlatch`).
* `pad_data` and `key` go through 2-FF synchronisers; DATA is sampled on the
  falling edge of `pad_clk` (SNES protocol: the pad shifts on the rising edge,
  the host samples on the falling edge).
* One scan is 12 us LATCH + 16 x 12 us clocks + a short gap; the FSM then
  idles for `LATCH_DIV` clocks.

### Parameters and options

| name | default | meaning |
| --- | --- | --- |
| `CLK_HZ` | 21477000 | only used to derive the us-based protocol timings |
| `LATCH_DIV` | 21477 | clocks between scans (clamped to >= one full frame, ~230 us) |
| `PAD_OK_STRICT` | `1'b0` | pad-presence test, see §5 |
| `KEY_FALLBACK_ALWAYS` | `1'b0` | OR the keys into `btns` even while a pad answers |
| `KEY0_BTN`..`KEY3_BTN` | 3, 2, 0, 8 | fallback key -> `btns` bit map |

**About `LATCH_DIV = 21477`:** 21.477 MHz / 21477 = 1 kHz, so `btns` is
refreshed every millisecond. The brief's example value of `2_200_000` is 2.2
million clocks, which is 9.76 Hz at 21.477 MHz, not 1 kHz -- it still works
(it just updates 100x slower), and any value >= one frame (~230 us) is legal
and gets clamped up. Use `CLK_HZ/1000` if you want a different refresh rate.

---

## 2. Pinout suggestion (2x34 header, `exter_io1[*]`)

All five pins are listed as `IOSTANDARD LVCMOS33` in the vendor example
`ref/xilinx/XI050AB/all_test/src/top.xdc` (and in `docs/pinout-xi050ab.md`),
so they are 3.3 V single-ended I/O -- exactly what the SNES pad needs.

| signal | direction | header pin | FPGA pin | notes |
| --- | --- | --- | --- | --- |
| `pad_latch` | out | `exter_io1[0]` | **P14** | to pad pin 3 (shared by both pads) |
| `pad_clk` | out | `exter_io1[1]` | **R14** | to pad pin 2 (shared by both pads) |
| `pad_data` | in | `exter_io1[2]` | **Y18** | player 1 DATA, 10k pull-up to 3.3 V |
| `pad_data2` | in | `exter_io1[3]` | **W17** | player 2 DATA (2nd `pad_input` instance) |
| `pad_pwr_en` | out | `exter_io1[4]` | **W19** | optional 3.3 V load-switch enable for the pad |

Why these five: the SNES protocol broadcasts LATCH/CLK to every pad on the
bus, so **one LATCH + one CLK + one DATA per player** is all that is needed.
The fifth pin switches the pad's 3.3 V rail (handy to power-cycle a pad, or
to leave the pad unpowered when no gamepad firmware is selected). The pad's
GND and 3.3 V come from the 2x34 header's power/GND pins (they are not part
of `exter_io1[*]`); check the baseboard silkscreen against
`docs/pinout-xi050ab.md` before soldering.

XDC excerpt (Xilinx / openXC7, `constr/`):

```tcl
set_property -dict { IOSTANDARD LVCMOS33 PACKAGE_PIN P14 } [get_ports {pad_latch}]
set_property -dict { IOSTANDARD LVCMOS33 PACKAGE_PIN R14 } [get_ports {pad_clk}]
set_property -dict { IOSTANDARD LVCMOS33 PACKAGE_PIN Y18 } [get_ports {pad_data}]
set_property -dict { IOSTANDARD LVCMOS33 PACKAGE_PIN W17 } [get_ports {pad_data2}]
set_property -dict { IOSTANDARD LVCMOS33 PACKAGE_PIN W19 } [get_ports {pad_pwr_en}]
# DATA is open-drain on the pad: pull it up, 10k to 3.3 V
set_property PULLTYPE PULLUP [get_ports {pad_data}]
set_property PULLTYPE PULLUP [get_ports {pad_data2}]
```

---

## 3. Wiring

Original SNES/SFC controller cable (7-way plug, contacts towards you, pin 1
on the left; cable colours from the protocol FAQ quoted in
`ref/nestang/src/controller_snes.v`):

```
       +5V(1)  CLK(2)  LATCH(3)  DATA(4)  --   --  GND(7)
         |        |        |        |              |
         |        |        |        |              |
   +-----+        |        |        |              |
   | 3.3 V rail   |        |        |              |
   | (or pad_pwr_en -> load switch)  |              |
   |              |        |        |              |
   |   [100R]     |  [100R]|        |              |
   |     |        |        |        |              |
   |     +-- exter_io1[1] = R14 (pad_clk)          |
   |              +-- exter_io1[0] = P14 (pad_latch)
   |                       +-- exter_io1[2] = Y18 (pad_data) ---+--- 10k -- 3.3 V
   |                                                            |
   |              exter_io1[3] = W17 (pad_data2) ---+--- 10k -- 3.3 V   (player 2)
   |              exter_io1[4] = W19 (pad_pwr_en)  |
   +----------------------------------------------+
                                        GND -----+---- board GND
```

* **Power the pad from 3.3 V, not 5 V.** The CD4021-style shift register
  inside the pad runs fine at 3.3 V, and keeping the whole interface at 3.3 V
  means DATA cannot exceed the FPGA's LVCMOS33 input range.
* DATA is open-drain on the pad, so the pull-up is mandatory (external 10k, or
  the FPGA's internal `PULLTYPE PULLUP`).
* 100 ohm series resistors on CLK/LATCH (and optionally DATA) are cheap ESD
  protection for a cable that leaves the board.
* Pin numbers are the standard SNES plug numbering: 1 = +5V (white),
  2 = CLK (yellow), 3 = LATCH (orange), 4 = DATA (red), 7 = GND (brown);
  pins 5 and 6 are unused.
* For player 2, instantiate a second `pad_input` with the same `pad_latch` /
  `pad_clk` outputs (broadcast) and `pad_data2` as its input.

---

## 4. Protocol timing

The pad is a shift register that the host clocks out:

```
pad_latch  __|             |________________________________________________
             <- 12 us ->
pad_clk    __________________________________________________________|     |_
                        |       |       |       |       |            ...
pad_data   =============< B >< Y ><Sel><St><Up><Dn><Lt><Rt><A ><X ><L ><R ><1 ><1 ><1 ><1 >
                         ^       ^       ^                                 ^
                         sample points: every CLK falling edge (data changed
                         on the preceding rising edge, 6 us before)
```

| phase | duration | `pad_clk` | `pad_latch` | what happens |
| --- | --- | --- | --- | --- |
| LATCH pulse | 12 us | high | high | pad latches all buttons |
| wait | 6 us | high | low | first bit already on DATA |
| bit 0..15, high half | 6 us | high | low | pad shifts the next bit out on the rising edge |
| bit 0..15, low half | 6 us | low | low | host samples DATA (falling edge) |
| gap | >= ~24 us | high | low | wait for `LATCH_DIV`, then repeat |

Bit order on the wire (1 = released, 0 = pressed; DATA is pulled up):

```
 1    2      3       4      5    6     7     8    9   10  11  12   13 14 15 16
 B    Y    Select   Start   Up   Down  Left  Right  A   X   L   R    1  1  1  1
```

`clk` timing is derived from `CLK_HZ`: `CLK_HZ/1 MHz` cycles per microsecond
(21 at 21.477 MHz), so a half bit period is 126 clocks and the LATCH pulse is
252 clocks. The testbench checks both (8-clock tolerance) and also checks that
every scan contains exactly 16 CLK falling edges.

---

## 5. `pad_ok` and the key fallback

A connected SNES pad always returns **1s for the four trailing padding bits**
(bits 13..16); a missing/stuck-low DATA line returns 0s and a floating line
returns something random. Therefore:

* `PAD_OK_STRICT = 0` (default): `pad_ok = (padding nibble == 4'hF)`.
* `PAD_OK_STRICT = 1`: `pad_ok = (padding nibble == 4'hF) && first bit == 1`.

The literal "first bit must be 1" rule from the brief is available as
`PAD_OK_STRICT = 1`, but it is **not** the default: bit 1 of an SNES frame is
the B button, so with that rule `pad_ok` would drop every time B is held and
the module would flip to the key fallback in the middle of a game. The strict
rule is only useful as a smoke test.

When `pad_ok = 0` the keys take over (`key` is active low, press = 0):

| key | `btns` bit | button |
| --- | --- | --- |
| `key[0]` | 3 | START |
| `key[1]` | 2 | SELECT |
| `key[2]` | 0 | B |
| `key[3]` | 8 | A |

That is enough to start a game and navigate menus. The mapping is the
`KEY0_BTN`..`KEY3_BTN` localparams; set `KEY_FALLBACK_ALWAYS = 1` to have the
keys active even while a pad is plugged in.

**Known limitation:** a DATA line that is floating and pulled *high* looks
exactly like a SNES pad with no buttons pressed, so `pad_ok` reads 1 and the
fallback keys stay disabled. If the product never plugs a pad in, either fit a
pull-down on DATA, set `KEY_FALLBACK_ALWAYS = 1`, or leave `pad_input` out.
(A one-wire interface cannot do better; a real pad and a pulled-up idle line
are electrically identical when no button is pressed.)

---

## 6. NES mapping -- how `btns` reaches the NES core

The nestang NES core takes a 3-bit `joypad_out` and a 2-bit `joypad_clock`:

* writing 1 to `$4016` loads the core's 8-bit shift register
  (`nestang_top.sv`, "Joypad handling": `if (joypad_strobe) joypad_bits <= ...`),
* every read of `$4016`/`$4017` shifts it right
  (`if (!joypad_clock[0] && last_joypad_clock[0]) joypad_bits <= {1'b1, joypad_bits[7:1]}`),
* `joypad1_data[0] = joypad_bits[0]` is what the CPU reads back.

So the CPU sees the eight buttons in NES order, and the loading expression has
to put them into `joypad_bits[7:0]` in that order:

| NES shift position | `joypad_bits` bit | button | comes from `btns` |
| --- | --- | --- | --- |
| 1st read | bit0 | B | `btns[0]` |
| 2nd read | bit1 | A | `btns[8]` |
| 3rd read | bit2 | SELECT | `btns[2]` |
| 4th read | bit3 | START | `btns[3]` |
| 5th read | bit4 | UP | `btns[4]` |
| 6th read | bit5 | DOWN | `btns[5]` |
| 7th read | bit6 | LEFT | `btns[6]` |
| 8th read | bit7 | RIGHT | `btns[7]` |

The glue is one line; `btns` is drop-in compatible with
`controller_snes.buttons`, so it can be OR-ed into the core's `joy1` bus:

```verilog
// btns layout == controller_snes buttons layout:
//   (R L X A RIGHT LEFT DOWN UP START SELECT Y B)
wire [11:0] joy1 = btns;

always @(posedge clk) begin
    if (joypad_strobe)
        joypad_bits <= {joy1[7:2], joy1[8], joy1[0]};   // NES order
end
```

`joy1[7:2]` is `{RIGHT, LEFT, DOWN, UP, START, SELECT}`, then A (`joy1[8]`)
and B (`joy1[0]`), which is exactly B, A, Select, Start, Up, Down, Left,
Right.

### Reference-top note (important)

`ref/nestang/src/nestang_top.sv` writes:

```verilog
joypad_bits <= {joy1[7:2], joy1[1] | auto_b, joy1[0] | auto_a};
```

i.e. **it puts SNES Y (`joy1[1]`) in the NES A slot**, not SNES A. In that
top, SNES A (`joy1[8]`) and SNES X (`joy1[9]`) only drive the autofire
generators (`Autofire af_a .btn(joy1[8])` -> NES B, `af_b .btn(joy1[9])` ->
NES A). That is a property of the reference top, not of this module -- a
real SNES pad behaves the same way there. Two options:

| option | line | NES B | NES A | SNES A | SNES Y |
| --- | --- | --- | --- | --- | --- |
| keep nestang as-is | `{joy1[7:2], joy1[1] \| auto_b, joy1[0] \| auto_a}` | `btns[0]` | `btns[1]` (Y) | autofire B | (NES A) |
| natural NES mapping | `{joy1[7:2], joy1[8], joy1[0]}` | `btns[0]` | `btns[8]` (A) | (NES A) | unused |

Both keep Select/Start/D-pad identical; only B/A differ.

---

## 7. Build and verify

Lint (Verilator 5.050, clean: no warnings, exit 0):

```sh
cd /home/xu/project/fpga_hello
nix develop --command bash -c 'cd /home/xu/project/fpga_game/rtl/input && \
    verilator --lint-only -Wall -Wno-fatal pad_input.v'
```

Simulation (Icarus Verilog 13.0), the exact command from the brief:

```sh
nix develop --command bash -c 'cd /home/xu/project/fpga_game/rtl/input && \
    iverilog -g2012 -o /tmp/tb tb_pad_input.v pad_input.v && vvp /tmp/tb'
```

Observed output -- every check passes:

```
PASS reset: btns=0x000 pad_ok=0
PASS test 1: btns=0x008 pad_ok=0          (no pad, key[0] -> START)
...
PASS test 10: btns=0x001 pad_ok=1         (pad: B)
...
PASS test 21: btns=0x800 pad_ok=1         (pad: R)
PASS test 30: btns=0x000 pad_ok=1         (pad: all released)
PASS test 31: btns=0xfff pad_ok=1         (pad: all pressed)
PASS test 32: btns=0x995 pad_ok=1         (pad: B, Select, Up, Right, A, R)
PASS test 40: btns=0x000 pad_ok=1         (keys ignored while pad answers)
PASS test 50: btns=0x008 pad_ok=0         (pad removed -> keys again)

protocol timing: PASS (LATCH 12 us, CLK 12 us, 16 bits/frame)
TEST PASSED: all pad_input checks passed
```

The testbench emulates the pad (MSB-first shift register, DATA driven in the
same delta as the CLK rising edge like a real pad), checks `btns`/`pad_ok` for
all 12 buttons individually, the all-released / all-pressed / mixed patterns,
the key fallback, key masking, and the protocol timing (16 CLK falling edges
per scan, 12 us LATCH pulse, 12 us CLK period, 8-clock tolerance).

Also verified:
* `iverilog -g2005` (plain Verilog-2005 mode) compiles the module,
* `yosys -p "read_verilog pad_input.v; synth -top pad_input"` synthesises it:
  70 flip-flops, no latches (`$dlatch` count = 0).

---

## 8. Notes / limitations

* One pad per instance; a second pad shares `pad_latch`/`pad_clk` and only
  needs its own DATA input.
* No debouncing on the pad (the pad debounces mechanically) and no debouncing
  on the on-board keys; the keys are sampled once per 1 ms scan, which is far
  longer than any contact bounce.
* No autofire, no NES-controller auto-detection. An original NES controller
  answers with 0s in the padding bits and is therefore treated as "no pad"
  (the fallback keys take over) rather than being mis-decoded.
* If you drive `pad_ok` from a *strict* test or a pad whose DATA idles low,
  double-check the pull-up: `pad_data` must idle high.
