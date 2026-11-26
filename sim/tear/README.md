# sim/tear — model of the framebuffer ping-pong scheme for the tear fix

Read-only investigation of the tear defect and of the proposed **ping-pong double
buffering** for `rtl/video/nes2hdmi_out.sv`.  Nothing here is part of the build;
this directory only contains a model and the results of running it.

```bash
cd /home/xu/project/fpga_hello && \
  nix develop --command bash -c 'cd /home/xu/project/fpga_game/sim/tear && make'
# -> terse: iverilog -g2012 -o tb_tear.out tb_tear.v && ./tb_tear.out
# -> ~4 min (2860 modeled output frames, `real` arithmetic), output in results.txt
```

Files:

| file | what |
| --- | --- |
| `tb_tear.v` | the model + all cases + the self-checking assertions |
| `results.txt` | output of the last run (regenerate with `make`) |
| `calc_timing.py` | the frame-rate / drift arithmetic, straight from the RTL constants |
| `Makefile` | build + run |

---

## 1. What is modelled, what is assumed

The model is deliberately *not* the video path.  It models exactly the two things
that decide whether the scheme is correct: **when a framebuffer cell is written**
and **when it is read**, plus the bank ownership logic.

### 1.1 Source side (`clk_nes` domain)

| modelled | value | where it comes from |
| --- | --- | --- |
| frame period `Ts` | 89341.5 dots × 4 / clk_nes | `ppu.v` ClockGen: 262 lines × 341 dots, 340 on odd pre-render lines |
| PPU dot clock | clk_nes / 4 | `nes.v`: `div_ppu_n = 5'd4` |
| capture window | row `r`, col `c` written at dot `c` of scanline `r`, `r < 240`, `c < 256` | `nes2hdmi_out.sv`: `waddr = {scanline[7:0], cycle[7:0]}`, gated `scanline < 240 && ~cycle[8]` |
| bank switch | at the source frame boundary (start of scanline 0) | the scheme under test |

Assumed/ignored, with the reason:

* The odd-frame 340-dot line and the de-jitter `use_fake_h` insert (~1-2 extra
  `clk_nes` per two frames, `nes.v:190-237`) change `Ts` by ~1e-5 relative — far
  below every margin here, ignored.
* The capture write is registered (`we <= 1'b1`), so a row write lands one
  `clk_nes` later; that is a 46 ns constant, ignored.
* Rows 0..239 are written; rows 240..261 are not (`scanline < 240`).  Rows 0..7
  and the rows below the visible area are written but never displayed.

### 1.2 Output side (`clk_pixel` domain)

| modelled | value | where it comes from |
| --- | --- | --- |
| frame size | `frame_width` × `frame_height` per VIDEO_ID_CODE | `hdmi2/hdmi.sv:106-193` |
| row mapping | output line `L` shows source row `Y_OFF + floor(224·L/FRAME_H)` | `nes2hdmi_out.sv:210-226` (`ycnt += 224` per line, wraps at `FRAME_H`), `Y_OFF = 8`, `SRC_H = 224` |
| column mapping | source column `c` is read `ceil(ACT_W·c/256)` pixel clocks after the active window opens | `nes2hdmi_out.sv:202-208` (`xcnt += 256` per active clock, wraps at `XWIN`) |
| bank latch | once per output frame at `cy == 0` | the scheme under test |

Assumed/ignored: the 2-clock address→`rdata`→palette pipeline (`active_d`), the
palette, the TMDS path, and audio.  `ACT_START` (`XSTART_PRE`) is modelled as
159 for 720p and 0 for 480p, so the read timings are within ±1 pixel clock.

### 1.3 The three schemes compared

| policy | behaviour |
| --- | --- |
| `-1` | **single framebuffer** — what the RTL does today. Writer always writes bank 0, reader always reads bank 0. Baseline. |
| `0` | **2 banks, unconditional flip** — the proposed fix: at every source frame boundary publish the bank just finished, write the other one; reader latches the published bank at `cy == 0`. |
| `1` | **2 banks + the guard from the brief**: "if the bank about to be written equals the bank being displayed, do not flip and drop that source frame". |
| `2` | **3 banks** — publish the completed bank, then write the first bank not in `{displayed bank, published bank}`. |
| `3` | **the protocol actually landed in `rtl/video/nes2hdmi_out.sv`**: 3 banks, publish only when the reader has signalled (toggle handshake) that it latched since the last publish; otherwise keep filling the current bank and drop that source frame. |

### 1.4 Assertions (checked per output frame, after the first publish)

* **A1 isolation** — the displayed bank is not written *at all* while it is
  displayed.  This is the literal "the reader never reads a bank that is being
  written".
* **A2 tear-free** — no displayed pixel is read after the writer has overwritten
  it, i.e. every pixel of the displayed frame comes from the source frame the
  bank was published with.  (A1 ⊂ A2: A2 also catches a write to a row the
  reader has already passed.)
* **A3 whole** — the bank is not in the middle of being written at the latch
  instant.
* **A4 published** — the latched bank has been published at least once
  (reported separately: every scheme needs a `valid` gate for this).

---

## 2. Measured results

One run of `tb_tear.v`; every case runs for exactly **one beat period** so the
fractions are directly comparable.  "torn frames" = frames containing at least
one corrupted line-read.

| case | mode | policy | A1 violated | **torn frames** | verdict |
| --- | --- | --- | --- | --- | --- |
| A0 | 720p | single buffer (**today**) | 904/904 | **904/904 = 100 %** | FAIL (baseline) |
| A1 | 720p | 2 banks, unconditional | 901/904 (99.7 %) | **98/904 = 10.8 %** | **FAIL** |
| A2 | 720p | 2 banks, described guard | 0 (nothing is written) | 0 | **FAIL — deadlock** (902/903 boundaries dropped, display frozen on one frame; the tool prints PASS only because no frame is ever written again — see §2.3) |
| A3 | 720p | 3 banks | 0 | **0** | PASS |
| A4 | 720p | 3 banks, **landed protocol** | 0 | **0** | PASS (guard fires 0/903) |
| B1 | 480p | 2 banks, unconditional | 305/306 | **33/306 = 10.8 %** | **FAIL** |
| B2 | 480p | 2 banks, described guard | 0 | 0 | **FAIL — deadlock** (306/307 dropped) |
| B3 | 480p | 3 banks | 0 | **0** | PASS |
| B4 | 480p | 3 banks, **landed protocol** | 0 | **0** | PASS — but the guard fires **1/307** boundaries (one dropped source frame every 5.13 s), see §3 |
| C1 | 1080p60 (hypothetical) | 2 banks, unconditional | 111/112 | **14/112 = 12.5 %** | **FAIL** |
| C2 | 1080p60 (hypothetical) | 3 banks | 0 | **0** | PASS |
| C5 | 1080p60 (hypothetical) | 3 banks, **landed protocol** | 0 | **0** | PASS (guard fires 1/113) |
| C3 | 30.3 Hz (gross lap, writer 2×) | 2 banks, unconditional | 6/7 | 6/7 | FAIL |
| C4 | 30.3 Hz (gross lap, writer 2×) | 3 banks | 0 | 0 | PASS |
| D1/D2 | 720p, boundaries 0 or 1 pixel clock apart | 2 banks, unconditional | 196/199 | 98/199 | FAIL |
| D3/D4 | 720p, boundaries 0 or 1 pixel clock apart | 3 banks | 0 | 0 | PASS |
| E1 | first 4 output frames after reset | any | — | — | A4 = 2 frames latch an unpublished bank |

Phase sweeps (section F/G of `results.txt`) sweep the initial source/output
frame phase over a whole frame: with 2 banks the tear comes and goes with phase,
with 3 banks it never appears.

### 2.1 Why 2 banks cannot be tear-free — the actual mechanism

It is **not** about the writer "lapping" the reader.  It is that the two bank
switches cannot be made to coincide:

* the writer switches banks at a *source* frame boundary,
* the reader can only switch at an *output* frame boundary,
* those two instants differ by an arbitrary phase `δ ∈ (0, Ts)`, because the
  frame periods are different (60.6061 vs 60.5391 Hz) and there is no sync.

At the instant the writer publishes bank `W` and starts writing `~W`, the reader
is still displaying `~W` until its next `cy == 0` — up to one full output frame
later.  With only two banks the writer has nowhere else to go, so it overwrites
the bank that is on screen.  The write position is `δ` ahead of the reader's
frame start *in time*, but the **writer sweeps the framebuffer ~22 % faster than
the reader**:

| | rows/ms in the framebuffer |
| --- | --- |
| writer (720p) | 15.86 (one source row per 63.05 µs scanline) |
| reader (720p) | 13.03 (224 source rows stretched over 720 output lines) |
| writer (480p) | 15.65 |
| reader (480p) | 12.14 |

so the writer catches the reader's row pointer unless the reader had a head
start of more than `g_max`:

```
g(L) = L·LINEOUT − (Y_OFF + floor(224·L/FRAME_H))·LINESRC
     = how much later the writer writes source row r than the reader reads it
tear  <=>  δ < max_L g(L)
```

| mode | `max g` | predicted tear window | measured torn frames |
| --- | --- | --- | --- |
| 720p | 1821.6 µs | 11.03 % of frames | 10.84 % |
| 480p | 1810.4 µs | 10.81 % | 10.78 % |
| 1080p60 | 1988.8 µs | 12.04 % | 12.5 % |

A dedicated instrumented run confirms the criterion is exact: for the 720p
2-bank case, **98 of 98** frames with `δ ≤ 1821.6 µs` are torn and **803 of 803**
frames with `δ > 1821.6 µs` are clean.  `δ` sweeps uniformly over one frame
period during a beat, hence the ~11 %.

Consequence for the proposed fix in 720p: the artefact is not removed, it
becomes *intermittent* — a band enters near source row 51, shrinks towards the
bottom as `δ` grows over ~1.6 s, and is absent for the remaining ~13 s of every
14.93 s beat.

### 2.2 The 480p (default) mode: output is slower than the NES

`hdmi.sv:110-113` gives 800×525 and `clk_gen.v:114` gives a 25.000 MHz pixel
clock, so the 480p output is **59.523810 Hz**.  `clk_gen.v:112` gives
clk_nes = 875/41 = 21.341463 MHz, so the NES frame is **59.718785 Hz**: the
*output is 0.326 % slower than the source*, and the writer produces 1.0033
frames per displayed frame (one source frame dropped every 5.13 s).  The
"output is faster than the source, so the writer can never get ahead" premise is
therefore **false in the default mode**.

What actually happens, measured: the 2-bank scheme does **not** fall off a cliff
there.  Because the writer strictly alternates banks and the reader always
latches the newest *complete* bank, A3 (latching a bank that is being written)
fires 0 times in the 480p case as well; the extra source frame is simply never
displayed.  The damage is the same intra-frame sweep tear as in 720p, 10.8 % of
frames.  So:

* the premise in the brief is wrong for 480p (this is a real, reportable
  finding — do not ship "unconditional flip is safe because the output is
  faster");
* but the reason 2 banks fail is the switch-instant mismatch, which fails in
  *both* modes;
* the 480p rate relationship additionally means a dropped source frame every
  5.13 s, which is harmless but should be understood.

### 2.3 The described guard deadlocks

`~wr_bank == rd_bank` is evaluated at the source frame boundary.  In a 2-bank
scheme the bank the writer is about to write is, *by construction*, the bank the
reader is currently displaying (the reader only moves when something is
published) — so the condition is true at essentially every boundary: measured
**902 of 903** boundaries in 720p and **306 of 307** in 480p.  Since the guard
also suppresses the publish, the reader never moves, so the condition never
becomes false again: the display freezes on the first published frame.  Reading
the guard the other way ("keep writing the bank we just published, don't flip")
is worse: it overwrites the frame being displayed.

The correct rule is not a "guard" but a bank *choice*:
`next = any bank ∉ {displayed, published}` — which requires three banks and is
always satisfiable.

### 2.4 Three banks

`next = first bank not in {displayed, published}` is always satisfiable with 3
banks (the forbidden set has at most 2 members) and gives:

* A1/A2/A3 = 0 in **every** case modelled, including the writer at 2× the reader
  (30 Hz output), 1080p60, 480p, and boundaries 0 or 1 pixel clock apart;
* graceful, invisible frame dropping instead: 6 of 13 source frames were never
  displayed in the 30 Hz case, 1 per 5.13 s in 480p.

Cost: one bank is 256·240·6 = 368 640 bits = 20 RAMB18 (10 RAMB36).  The build
in this tree (`build/game.pnr.log`, "Device utilisation") reports **RAMB18E1
69/150 (46 %) and RAMB36E1 6/75 (8 %)**, i.e. ~81 of 150 RAMB18-equivalents; two
extra banks add 40, taking block RAM to roughly **80 %**.  It fits, but leaves
little headroom and is the first thing to check in the pnr log.

---

### 2.5 The landed implementation (reviewed at scheme level)

`rtl/video/nes2hdmi_out.sv` in the working tree now uses **3 banks** and a
reader-toggle handshake (`rd_tgl` → `taken`), publishing only when the reader has
latched since the last publication.  Modelled as policy 3, that protocol is
**tear-free in every case above (A1/A2/A3 = 0)** — including 480p and 1080p
where the output is *slower* than the source.  Two things to note:

* In slower-output modes the handshake legitimately fires the drop path:
  measured **1 of 307** source boundaries in real 480p (one source frame dropped
  every 5.13 s, invisible) and 1 of 113 in the 1080p rate case.  Any assertion
  that "the guard never fires" is only valid for output-faster configurations —
  the landed RTL comment claims the drop "cannot happen" and quotes a NES frame
  of 16.638 ms, which is the *canonical* NTSC period (master 21.477272 MHz); this
  design runs clk_nes at 21.634615 MHz (16.518 ms) in 720p and 21.341463 MHz
  (16.745 ms) in 480p.  The conclusion still holds for 720p (16.500 < 16.518 ms)
  but **not** for the default 480p build (16.800 > 16.745 ms).
* The published-bank value is a 3-bit one-hot register synchronised into
  `clk_pixel` as a *word*.  A metastable sample can mix the old and new bit, and
  the priority decode `pub_s1[0] ? 0 : pub_s1[1] ? 1 : ...` then picks the **old**
  bank while the writer has already treated the publication as taken; if that
  latch also set `taken`, the writer can later rotate into the bank that stale
  decode is displaying.  The window is ~2 pixel clocks out of 1.24 M per frame
  (~1e-6 per frame), so it is a robustness nit rather than a defect, but the
  clean fix is to send the bank index back with the handshake (or hold on any
  value that is not exactly one-hot *and* make `taken` reflect "took the newest").

---

## 3. Failure modes of the proposed design

Each is a condition that triggers it plus a one-line suggestion.  The first two
are demonstrated by the model above; the rest are from reading the RTL and are
the things most likely to break in the actual diff.

1. **Writer overwrites the displayed bank** (2 banks).  Trigger: every publish —
   the writer starts on `~W` while the reader still shows `~W` for up to one
   output frame.  Measured: A1 violated in 99.7 % of output frames.  → use 3
   banks; two cannot work because the switch instants cannot be made to coincide.
2. **Intermittent tear band** (2 banks, even when it "looks fixed").  Trigger:
   `δ < g_max` (1821 µs for 720p), i.e. ~11 % of frames.  → 3 banks.
3. **Guard deadlock** (as specified).  Trigger: the guard condition is true at
   ~100 % of boundaries.  → replace the guard with `next ∉ {disp, pub}`.
4. **Reader latches an unpublished bank after reset / after `running` rises.**
   Trigger: the first output frame starts before the first source frame has been
   published — measured **2** output frames (~33 ms) at startup, and the same
   again when the NES is released from reset.  The reader then scans undefined
   BRAM.  → add a per-bank `valid` bit and force the border colour until the
   first publish.
5. **OSD never publishes.**  Trigger: `osd_mode = ~running & ~use_builtin`
   (`top.v:334`) holds the NES in reset (`top.v:525`), so there is *no source
   frame boundary* while the menu is up.  If the publish is derived from the PPU
   raster only, the menu bank is written but never displayed.  → also publish on
   the OSD's `done` pulse (or bypass the mechanism and let the reader read the
   OSD bank while `osd_mode`).
6. **Menu shows two different generations.**  Trigger: the OSD renders a full
   256×240 frame (`osd_text.v`, 62 208 clocks ≈ 2.9 ms) into one bank; the other
   bank still holds the previous menu, and after a flip the display alternates
   between them.  → in OSD mode write every bank (or pin the reader's bank to
   the OSD bank); widen `osd_addr` with the bank index.
7. **Partial frame published.**  Trigger: publishing from a raster point inside
   the visible region (`scanline < 240`), or a PPU reset (`reset_nes`) aborting a
   frame mid-way — the bank is published incomplete and the tear is permanent.
   → publish only at `scanline == 240 && cycle == 0`, and suppress publishing
   until a whole frame has been written after a PPU reset.
8. **Bank-select flip-flops with no reset.**  `nes2hdmi_out.sv` declares
   `resetn` (line 44) but never uses it, and `hdmi` is instantiated with
   `reset(1'b0)`; the pixel domain has no reset at all.  A new bank-select
   register without an initial value is `X` in simulation and undefined after
   configuration.  → `initial` the bank registers (or add a pixel-domain reset).
9. **Published-bank CDC.**  The published-bank index crosses `clk_nes` →
   `clk_pixel` (and `displayed` back, if a guard is kept).  It is quasi-static
   (changes every 16.5 ms) and the two clocks are actually phase-locked
   (`clk_nes = clk_pixel·15/52`, same PLL), so a single bit is benign, but a
   multi-bit index without a synchroniser or one-hot encoding is not.  → 2-FF
   synchronise, one bit per bank, or gray/one-hot.
10. **Bank select not stable for the whole frame.**  `raddr`/`rdata`/palette are
    a 2-clock pipeline (`active_d`) and `yy` is reset at `cy == 0`; the new bank
    must be applied to the *first* read of the frame and must not change again
    until the next `cy == 0`, otherwise line 0 mixes two banks.  → register the
    bank select once, in the `cy == 0` branch, and use only that register in the
    read path.

## 4. What a reviewer should check in the RTL diff

1. **Three banks, not two** (or a back-pressure mechanism that can stall the
   writer — none exists, the PPU raster cannot be paused).
2. The reader's bank register is assigned **exactly once per output frame**,
   under `cy == 0`, and nowhere else (`grep` every assignment).
3. The bank-choice rule excludes **both** the displayed bank *and* the published
   bank; with 3 banks this is always satisfiable, so there must be no path that
   can pick a forbidden bank, and no "drop" path that can freeze the display.
4. Publication happens only for a **complete** frame, and never immediately
   after a PPU reset.
5. A `valid`/`ready` gate exists so the reader cannot display a bank before the
   first publish (2 output frames at startup) — and it is reset properly in the
   pixel domain.
6. The **OSD path is handled**: `osd_mode` has no source frame boundary, the OSD
   writes one whole frame per render, and `osd_addr`/`osd_we` must be widened
   with a bank index.  The menu must still render and must not alternate between
   two generations.
7. **BRAM inference survives**: still exactly one write port at `clk_nes` and one
   read port at `clk_pixel`, and `build/game.pnr.log` shows the block RAM count
   going up by ~40 RAMB18 (to roughly 80 % of 150) rather than a LUT/FF
   fallback.  The per-bank address stays 16 bits with the bank as
   the top index bits.
8. No new combinational path through the bank select into the BRAM read address
   that could upset timing (`clk_pixel` currently closes at 94.57 MHz vs 75.00
   required).
9. The existing simulations cannot catch this class of bug: `sim/full` checks
   the CEA-861 raster and dumps frames per NES frame, so it will happily show a
   tear-free (because static) picture.  A frame-tagging checker is needed — which
   is what this directory's model does.
10. Both builds must be exercised: `make DEFS=` (480p, the *slower* output and
    therefore the mode where "the writer can't get ahead" is false) as well as
    the default `-DRES_720P`.
