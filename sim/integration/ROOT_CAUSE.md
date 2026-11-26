# ROOT CAUSE — button-triggered load fails (`err_code = 1`, 0 bytes), AUTO_LOAD works

Status: **reproduced in simulation and explained to the cycle.**

Everything below is against the real RTL (`rtl/sdcard/fat32.v`,
`rtl/board/boot_ctrl.v`, `rtl/sdcard/sd_card_*`) driven by the real
`sim/sdcard/sd_card_model.v` in SPI mode, at the real 21.635 MHz `clk_nes`.
Testbench: `sim/integration/` (`make sweep`). RTL used: `sim/integration/rtl_snapshot/`
(the live `rtl/` was being edited concurrently; the snapshot differs only by
moving the new `assign dbg_*` lines below the `reg state;` declarations, which
is required for the tree to compile at all — see "Side note" at the end).

## The bug

`fat32.v` has a **sector-read watchdog timer that free-runs whenever the FSM is
idle**:

```verilog
// fat32.v, inside the single always block, before the FSM case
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

* `WAIT_TIMEOUT = 32'd67_108_864` (`2^26`) = **3.102 s** at 21.635 MHz.
* The timer is reset by `start` (the directory scan) and by sector traffic —
  but **`read_start` (start streaming the selected file) does not reset it**,
  and nothing resets it while the FSM sits in `S_IDLE` (the whole time the game
  menu is displayed). So it just counts up.
* When the user confirms, `S_IDLE` accepts `read_start` and the FSM goes
  `S_IDLE → S_FILE_REQ (cycle +1) → S_FILE_DATA (cycle +2)`. `S_FILE_REQ` is
  *not* in `in_data_state`, so the watchdog cannot fire there; **the first cycle
  in `S_FILE_DATA` evaluates `timeout_hit` with the stale `wtimer`** and, if the
  menu dwell exceeded 3.102 s, aborts immediately:

```verilog
if (timeout_hit) begin
    ...
    if (state == S_FILE_DATA) begin
        file_error <= 1'b1;   // -> boot_ctrl err_code = ERR_FILE = 1
        file_done  <= 1'b1;   // -> 2 clocks after the trigger, 0 bytes
        state      <= S_IDLE;
    end
```

So `boot_ctrl` receives `file_done` with `ld_bytes == 0`, takes
`err_code = ERR_FILE = 1`, and shows the error page. The card, SPI driver and
FAT chain were never the problem: `fat32` never consumed a single byte.

## Why AUTO_LOAD "works"

`ifdef AUTO_LOAD` self-confirms at `auto_ms > 16'd3000`, i.e. **3001 ms** after
`S_MENU` is entered. `2^26 / 21 635 000 = 3102 ms`, so the auto path is
**101 ms inside the limit** and always succeeds. A human reading the menu takes
longer than 3.1 s, so the identical branch fails. Nothing else differs — the
trigger only sets the *time* at which `read_start` arrives.

## Evidence (sim/integration/log/)

Trigger = 250 ms level on `btns[3]`, as the input bridge produces.

```
manual_4000ms.log  (FAIL, the reported bug)
  === file_start PULSE #1 at 4054 ms (4000 ms after the menu, boot=S_LOAD) ===
      fat32: state=S_IDLE done=1 busy=0 pending=0 retry_cnt=0 sec_started=1
      fat32: wtimer=86529262  (WAIT_TIMEOUT=67108864 = 3999.504 ms of idle)
      sd   : sec_rw_fsm=17  sd_card_cmd_fsm=1  sd_ready=1     <-- driver IDLE/healty
  !!! [2 clocks later] fat32 WATCHDOG timeout_hit in state=S_FILE_DATA
  !!!   wtimer=86529264 (>= WAIT_TIMEOUT=67108864), retry_cnt=0 sec_started=0
      fat32 file_done #1: file_error=1 sink_bytes=0 fat_state=S_IDLE
      boot_ctrl -> S_LOADERR (ld_bytes=0 err_code=1)
  RESULT: FAIL (0 of 132196 bytes, err_code=1)
  fat32: sec_req total=5 (in S_LOAD 1) ... <-- exactly the 1-cycle request that
                                                 leaks out in the abort cycle

early_level.log / auto_3001ms.log / manual_3102ms.log  (PASS)
      fat32: wtimer=3147972 / 64915897 / 67101032   (all < 67108864)
      RESULT: PASS (132196 bytes, FNV-1a matches the image manifest)

manual_3103ms.log  (FAIL — first failing millisecond)
      fat32: wtimer=67122667  (>= 67108864)
      RESULT: FAIL (0 of 132196 bytes, err_code=1)

fixprobe_4000ms.log  (FAIL case re-run with the patched fat32)
      fat32: wtimer=0          <-- timer now idles in S_IDLE
      RESULT: PASS (132196 bytes, hash matches), watchdog hits=0, retries=0
```

| trigger (250 ms press) | wtimer at trigger | limit 67 108 864 | result |
| --- | --- | --- | --- |
| held from before the menu | 3 147 972 | under | PASS 132196 B |
| 3001 ms (= AUTO_LOAD) | 64 915 897 | under by 2.2 M (101 ms) | PASS 132196 B |
| 3101 ms | 67 079 397 | under | PASS |
| 3102 ms | 67 101 032 | under by 7 832 | PASS |
| **3103 ms** | **67 122 667** | **over** | **FAIL, err 1, 0 B** |
| 4000 ms | 86 529 262 | over | FAIL, err 1, 0 B |
| 4000 ms + fix | 0 | n/a | PASS 132196 B |

The 1 ms granularity of the bound (`boot_ctrl` drives `btns` from its own
`ms_cnt`, exactly like the button path) matches the model exactly: the crossing
is predicted at 3102.36 ms after the menu.

Why the directory scan is fine: `boot_ctrl` pulses `fat_start` → `start`, and
`start` *is* in the timer's reset term, and it happens ~50 ms after reset.

## The fix — `rtl/sdcard/fat32.v`, watchdog timer block (one condition)

The watchdog must idle at zero unless a sector request is actually outstanding.

```diff
             // ---- watchdog timer -------------------------------------
-            if (start || sec_req || sec_valid || sec_end)
+            // The watchdog must idle at zero while no sector request is
+            // outstanding.  It used to free-run in S_IDLE, so any dwell longer
+            // than WAIT_TIMEOUT (2^26 clk = 3.10 s at 21.635 MHz) -- e.g. the
+            // seconds the user spends on the game menu -- left wtimer above the
+            // limit and the first cycle in S_FILE_DATA then looked like a
+            // watchdog expiry: file_error + file_done, zero bytes, for a
+            // perfectly healthy card.  `pending` is kept so the WAIT_TIMEOUT
+            // still covers a scan start that never sees sd_ready.
+            if (start || sec_req || sec_valid || sec_end ||
+                (!in_data_state && !pending))
                 wtimer <= 32'd0;
             else
                 wtimer <= wtimer + 32'd1;
```

* `in_data_state` and `pending` are already declared above the FSM block, so
  this is a one-place edit (no declaration-order change).
* Behaviour preserved: the watchdog still bounds every sector wait (it runs in
  `S_BOOT_DATA/S_DIR_DATA/S_FAT_DATA/S_FILE_DATA`), and the `pending` case
  (scan requested, `sd_ready` never comes) still times out.
* Verified: `sim/integration/fat32_fixprobe.v` = `rtl/sdcard/fat32.v` + this
  change; `make fixprobe` re-runs the 4000 ms case → PASS (132196 B, hash
  matches), `watchdog hits=0`, spurious `sec_req retries=0`.
* **Not applied to the real RTL** (diagnostic task).

### Secondary (optional) hardening, not the root cause

1. `boot_ctrl.v`: `start_wait` / `start_retry` are missing from the reset branch
   and `start_retry` is never cleared, so in RTL simulation they are `x` at time 0
   and after one failed load the "re-pulse `file_start` every 50 ms" retry is
   dead forever. Add `start_wait <= 16'd0; start_retry <= 3'd0;` to the reset
   branch and on the `state <= S_LOAD` entry.
2. `boot_ctrl.v`'s retry cannot rescue this failure: the abort happens 2 clocks
   after the trigger, so `file_done` is handled before any 50 ms re-pulse.
   Treating `file_done && file_error && ld_bytes == 0` as retryable would mask
   this class of bug — fix `fat32.v` instead.
3. `fat32.v`'s `retry_due` uses the same `wtimer`, so after any dwell > 3.03 ms
   (`RETRY_TIMEOUT = 2^16`) the first `sec_req` of a stream is immediately
   re-issued once (seen as `sec_req RETRY #1` in the passing runs). Harmless
   (same LBA re-requested, the driver drops the duplicate) and also fixed by the
   patch above.
4. The new `dbg_why` port added by the concurrent debug-page task will read
   **4** ("no sector data at all / sector watchdog") in this failure. Do not let
   that frame it as a card problem: the SD driver is in `S_WAIT_READ_WRITE`
   (idle) at that moment and answers the leaked `sec_req` normally; a *genuine*
   stalled card would show `why == 4` after ~3.1 s of `S_FILE_DATA`, not 2
   clock cycles after the trigger.

## Side note for whoever is editing rtl/ (as of 06:32)

`rtl/` does not currently compile with iverilog (5 errors):
`rtl/sdcard/sd_card_sec_read_write.v` and `rtl/sdcard/sd_card_cmd.v` place the
new `assign dbg_state = state;` **above** `reg [4:0] state;` →
*"Unable to bind wire/reg/memory `state' ... declaration after use"*. Move those
assigns below the register declarations (the same reordering is what
`sim/integration/rtl_snapshot/` contains). Yosys will most likely reject the
same construct.
