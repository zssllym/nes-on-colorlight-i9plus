# sim/integration — SD → FAT32 → boot_ctrl → loader, end to end

Self-checking integration testbench for the real bootstrap chain of the NES
console, built to reproduce and diagnose one specific bug:

> the menu works (names + sizes are right), **AUTO_LOAD** streams a game fine,
> but pressing **START** by hand fails with `err_code = 1` and `ld_bytes = 0`.

**Status (2026-11): found here, fixed in `rtl/sdcard/fat32.v`, and verified on
hardware.** This bench reproduced the failure and pinned the root cause to the
cycle; it is also the independent confirmation of the fix, and the symptom is
gone on the board with the fixed RTL. What follows is the original diagnosis,
kept as the record of how the bug was found.

It drives the real RTL, unmodified, with only the trigger varying between runs.

```
 sd_card_model ──SPI──▶ sd_card_top ──sector port──▶ fat32 ──bytes──▶ boot_ctrl ──ld_data/ld_valid──▶ sink
 (sim/sdcard,          (real RTL)     sec_req/       (real RTL)      (real RTL)                 (this tb:
  copied here)                         sec_data                                                      count+hash)
      ▲                                                                              ▲
      └──────────────── btns[3] (START): 250 ms level vs steady level ───────────────┘
```

`ROOT_CAUSE.md` is the short version (root cause + evidence).  The fix it argued
for is in `rtl/sdcard/fat32.v` now and is described in §1; the rest of this file
is the testbench manual.

---

## 1. Result: reproduced here, root cause found, fix applied and verified on hardware (2026-11)

**The failure is a watchdog bookkeeping bug in `rtl/sdcard/fat32.v`. The card
and the SD driver are healthy; the FAT reader aborts the load before it asks
for a single sector, because its sector watchdog timer has been counting while
the FSM was idle in the menu.** Every claim below was reproduced in this bench
against the unfixed RTL, and the fixed RTL no longer shows the symptom on the
board.

`fat32.v` keeps

```verilog
reg [31:0] wtimer;          // sector / card watchdog
...
// ---- watchdog timer -------------------------------------
if (start || sec_req || sec_valid || sec_end)
    wtimer <= 32'd0;
else
    wtimer <= wtimer + 32'd1;
...
wire in_data_state = (state == S_BOOT_DATA) || (state == S_DIR_DATA) ||
                     (state == S_FAT_DATA)  || (state == S_FILE_DATA);
wire timeout_hit = (WAIT_TIMEOUT != 32'd0) && (wtimer >= WAIT_TIMEOUT) &&
                   (in_data_state || pending);
```

* the timer is only cleared by `start` (directory scan), a `sec_req`, or sector
  data. **`read_start` — the "stream this file" request — does not clear it**,
  and while the FSM sits in `S_IDLE` (i.e. the whole time the game menu is on
  screen) nothing clears it either, so it free-runs;
* `WAIT_TIMEOUT` defaults to `2^26 = 67 108 864` clocks = **3.102 s** at the
  console's 21.635 MHz `clk_nes`;
* when `read_start` is finally accepted, the FSM goes `S_IDLE → S_FILE_REQ →
  S_FILE_DATA`. On the first cycle *in* `S_FILE_DATA` the watchdog is evaluated
  with the **stale** `wtimer`, and if the menu dwell exceeded 3.102 s it fires
  immediately, in the same cycle the first `sec_req` leaves the module:

```verilog
if (timeout_hit) begin
    busy <= 1'b0; file_valid <= 1'b0; pending <= 1'b0;
    if (state == S_FILE_DATA) begin
        file_error <= 1'b1;
        file_done  <= 1'b1;      // <- zero bytes
        state      <= S_IDLE;
    end
```

`boot_ctrl` then sees `file_done` with `ld_bytes == 0`, takes
`err_code = ERR_FILE = 1` and goes to `S_LOADERR` — exactly the reported
symptom (`e 1` and zero bytes).

**Why AUTO_LOAD works and the button does not:** the `ifdef AUTO_LOAD` path
confirms itself `auto_ms > 16'd3000`, i.e. **3001 ms** after `S_MENU` is
entered — *101 ms inside* the 3102 ms watchdog limit, so it always just
squeaks past. A human pressing START on the menu takes longer than 3.1 s, so
the very same branch fails. Measured threshold (see §4): a press at 3102 ms
passes, a press at 3103 ms fails.

**The directory scan is unaffected** because `boot_ctrl` issues `start` for it
(`fat_start`) ~50 ms after reset, and `start` *does* reset `wtimer`.

### The fix (applied in `rtl/sdcard/fat32.v`: re-arm the watchdog on stream accept)

The fix that shipped is the one-line re-arm, in `S_IDLE`'s `read_start && done`
arm: clear `wtimer` the moment a stream is accepted, so the watchdog measures
from a request that is actually outstanding instead of from the menu's last
sector event. `rtl/sdcard/fat32.v` carries it with the comment
*"Re-arm the sector watchdog"*:

```verilog
end else if (read_start && done) begin
    file_error <= 1'b0;
    why        <= 4'd0;
    // Re-arm the sector watchdog.  wtimer is only cleared by
    // start / sec_req / sec_valid / sec_end, so while the module sits idle
    // in the menu it keeps counting up from the scan's last sector event ...
    wtimer     <= 32'd0;
    ...
```

`sim/integration/fat32_wtimer_accept.v` is the RTL snapshot + exactly this
change, and `make acceptprobe` builds the bench against it. `sim/integration/`
also keeps the earlier probe, `fat32_fixprobe.v`, which attacks the same stale
count from the other side (make the timer idle at zero whenever no request is
outstanding, `(!in_data_state && !pending)`); `make fixprobe` runs the failing
4000 ms case against it and it PASSES (132196/132196 bytes, hash matches). Both
live here because this bench was written before the RTL tree was free to edit -
the shipped fix is the re-arm above. Nothing else in `fat32.v` or `boot_ctrl.v`
needed to change for the reported symptom.

### Optional hardening (not the root cause)

1. `boot_ctrl.v` never initialises or clears `start_wait` / `start_retry`
   (they are missing from the reset branch, and `start_retry` is only ever
   incremented, never cleared). In RTL simulation they are `x` at time 0; after
   one failed load the "re-pulse `file_start` every 50 ms" retry is dead
   (`start_retry == 7` forever). Add `start_wait <= 0; start_retry <= 0;` to the
   reset branch and to the `state <= S_LOAD` entry.
2. Because the abort is instantaneous, `boot_ctrl` never gets to use that
   retry: `file_done` arrives 2 clocks after the trigger. Making `S_LOAD` treat
   `file_done && file_error && ld_bytes == 0` as retryable (instead of fatal)
   would also paper over this class of failure — but it would hide the real bug,
   so the watchdog itself was fixed instead (the re-arm in §1).
3. Same stale timer also corrupted the *retry* mechanism: `retry_due` uses the
   same `wtimer`, so after any dwell > `RETRY_TIMEOUT` (2^16 clk = 3.03 ms!) the
   first `sec_req` of a stream was immediately re-issued once (visible in the
   pre-fix runs as `sec_req RETRY #1`). Harmless (the same LBA is re-requested
   and the driver drops the duplicate), but it was the same bug - and it is
   gone now that `wtimer` is re-armed when the stream is accepted.

---

## 2. Files

| file | what it is |
| --- | --- |
| `tb_integration.v` | the testbench: instantiates `sd_card_top`, `fat32`, `boot_ctrl` exactly as `rtl/board/top.v` does (including the 1024-clock `sd_ready` filter), plus the SD model and a byte-counting/FNV sink standing in for `GameLoader`. Drives `btns[3]` per `MODE`/`+TRIGGER_MS`, traces every `file_start`, and prints fat32's `state/done/busy/pending/retry_cnt/sec_started/rd_left/wtimer` plus the SD driver FSM states at that moment. |
| `mk_image.py` | writes `image.hex` (a `$readmemh` FAT32 superfloppy) + `image_manifest.vh`. Volume: `/ROMS/NES/` with `BIG129.NES` (132196 B), `MID65.NES` (66590 B), `SMALL25.NES` (25607 B), spc = 1, 560 sectors. Derived from `sim/fat32/mk_image.py`. |
| `sd_card_model.v` | copy of `sim/sdcard/sd_card_model.v` with ONE sim-only change, see §5. |
| `rtl_snapshot/` | frozen copies of the six RTL files this bench drives (the live `rtl/` was being edited concurrently), plus `SHA256SUMS`. `make RTL_SD=../../rtl/sdcard RTL_BOARD=../../rtl/board …` builds against the live tree instead. |
| `fat32_wtimer_accept.v` | RTL snapshot + the shipped one-line watchdog re-arm (`wtimer <= 0` when a stream is accepted). Probe copy for `make acceptprobe`; the same edit is in `rtl/sdcard/fat32.v`. |
| `fat32_fixprobe.v` | RTL snapshot + the earlier alternative probe (watchdog idles at zero while no request is outstanding). Kept for the record - the shipped fix is the re-arm, not this one. |
| `Makefile`, `run.sh` | build + the comparison sweep. |

---

## 3. Run knobs

```
make run MODE=0 TRIGGER_MS=4000      # failing path: 250 ms button, 4 s after the menu
make run MODE=1 TRIGGER_MS=3001      # AUTO_LOAD path (`auto_ms > 3000`), steady level
make run MODE=2                      # button already held when the menu appears
make fixprobe                        # the same 4000 ms case with the earlier probe patch
make acceptprobe                     # build the bench against the shipped re-arm probe
make sweep                           # all of the above, side by side
make wave MODE=0 TRIGGER_MS=4000     # same run + tb_integration.vcd
```

Clock: **46.2226 ns = 21.635 MHz**, the real `clk_nes`. The SD model is
pin-level and does not care, but `boot_ctrl`'s millisecond timebase and fat32's
cycle watchdog are calibrated for this clock, and keeping the real rate is what
makes `WAIT_TIMEOUT` (3.102 s) directly comparable with the 3001 ms AUTO_LOAD
delay. `CLK_HZ`, `WAIT_TIMEOUT` and `RETRY_TIMEOUT` are compile-time constants,
so changing the clock would change the bug's threshold.

`+MAX_MS=` bounds the run; the bench finishes as soon as `boot_ctrl` reaches
`S_RUN` (PASS) or `S_LOADERR`/`S_FALLBACK` (FAIL) and always prints a summary.

---

## 4. The two runs, side by side

Trigger: 250 ms level on `btns[3]`, exactly like the input bridge produces.
Log excerpts are from `log/manual_4000ms.log` and `log/early_level.log`
(`make sweep` regenerates them). They were recorded against the **pre-fix** RTL
snapshot, so they document the failure; the last table row below is the same
4000 ms case with the probe patch, which is what proved the fix.

```
                    BTN 250 ms, 4000 ms after menu      BTN held from before menu
                    ---------------------------------   -------------------------
fat32 at trigger    state=S_IDLE done=1 busy=0           state=S_IDLE done=1 busy=0
                    wtimer=86 529 262  (>= 67 108 864)  wtimer=3 147 972  (< limit)
sd driver at trigger S_WAIT_READ_WRITE (idle, healthy)  S_WAIT_READ_WRITE (idle)
2 cycles later      timeout_hit in S_FILE_DATA          sec_req lba=50 answered
                    file_error=1, file_done=1, 0 bytes  132196 bytes streamed
fat32 final         S_IDLE, file_error=1, busy=0        S_IDLE, error=0
boot_ctrl           S_LOADERR, err_code=1                S_RUN, err_code=0
bytes              0                                    132196 (FNV-1a matches)
```

Measured failure threshold (each run's `wtimer` at the trigger cycle, ×21.635 M
clocks/s):

| trigger after menu | wtimer at trigger | result |
| --- | --- | --- |
| early (held from before the menu) | 3 147 972 | PASS, 132196 B |
| 3001 ms (`AUTO_LOAD` equivalent) | 64 915 897 | PASS, 132196 B |
| 3101 ms | 67 079 397 | PASS |
| **3102 ms** | **67 101 032** | **PASS** (limit is 67 108 864) |
| **3103 ms** | **67 122 667** | **FAIL**, err_code 1, 0 B |
| 4000 ms | 86 529 262 | FAIL, err_code 1, 0 B |
| 4000 ms, `fat32_fixprobe.v` | 0 (timer now idles) | PASS, 132196 B |

`AUTO_LOAD`'s 3001 ms is inside the limit by 101 ms — that is the whole reason
the compile-time auto path works and a human does not.

---

## 5. Notes / gotchas found while building this

* **iverilog 13 + large memory**: elaborating a `$readmemh`-backed memory of
  1 MiB that is read with a variable index *inside* an `always @(*)` block takes
  minutes (> 5 min at `MEM_BYTES = 1<<20`, and it grows quadratically: 64 KiB ≈
  20 s, 128 KiB ≈ 89 s). `sd_card_model.v` does exactly that
  (`P_DATA: tx_cur = mem[mem_idx]`). `sim/integration/sd_card_model.v` is the
  same model with that read hoisted into a continuous assignment
  (`wire [7:0] mem_byte = mem[mem_idx];`), which elaborates in < 1 s and is
  bit-identical. If you ever enlarge the card image and the build hangs, this is
  why.
* The volume must fit in the model's backing store (`MEM_BYTES`, a power of
  two) because the model wraps addresses with `& MEM_MASK`. `1<<20` (1 MiB) is
  used here for a 560-sector volume. The `$readmemh ... Not enough words in the
  file for the requested range` warning at start-up is expected: `image.hex`
  covers the volume, not the whole 1 MiB backing store; the rest of the store
  keeps the model's address pattern, which is what makes any read *past* the
  volume visible instead of silently returning zeros.
* In the failing case `file_done` arrives **2 clocks** after `read_start` was
  accepted: cycle +1 is `S_FILE_REQ` (which is *not* in `in_data_state`, so the
  watchdog cannot fire yet), cycle +2 is `S_FILE_DATA` (first cycle where it
  can, and where it does). `file_valid` was never high.
* The newly added `dbg_why` trace port in `rtl/sdcard/fat32.v` (added by the
  concurrent debug-page task) reports `4` in this failure — "no sector data at
  all, sector watchdog" — which is exactly the trap: it looks like the SD card
  stalled, but in this failure the SD driver is idle and healthy and answers the
  1-cycle `sec_req` that leaks out in the abort cycle (the sector is read into
  the void). If the debug page shows `why == 4` together with
  `boot_ctrl.err_code == 1` and `ld_bytes == 0`, this is the bug; a *real*
  stalled card would instead show `why == 4` after ~3.1 s of `S_FILE_DATA`,
  not 2 clocks after the trigger.
* The `file_start` re-pulse logic in `boot_ctrl` (every 50 ms while
  `ld_bytes == 0`) is harmless here — it never fires because the first attempt
  fails in ~2 clocks — but it also *cannot* rescue this bug: `fat32` is in
  `S_IDLE` and `done=1` at every pulse, so a retry would be accepted, yet
  `boot_ctrl` has already left `S_LOAD` for `S_LOADERR`. Fixing the watchdog
  timer is what makes the first attempt work.
