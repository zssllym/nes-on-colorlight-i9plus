# sim/osd — on-screen menu renderer testbench

Self-checking testbench for [`rtl/osd/osd_text.v`](../../rtl/osd/osd_text.v), the
256x240 text-menu renderer the SD-card game loader uses while the NES core is
held in reset. The renderer drives the framebuffer write port of
`rtl/video/nes2hdmi_out.sv` one pixel per clock; this bench captures every write
and checks the resulting picture.

## Run it

Everything is inside the project's devshell (from `fpga_hello`), and the bench
must run from the **project root** because the renderer loads its font with the
root-relative path `rtl/osd/font.hex`:

```bash
cd /home/xu/project/fpga_game
nix develop --command bash -c 'bash sim/osd/run.sh'
```

`run.sh` does the three steps below and exits non-zero if a check fails. To do
them by hand:

```bash
# 1. build + run the testbench (from the project root!)
iverilog -g2012 -o sim/osd/tb_osd.vvp sim/osd/tb_osd.v rtl/osd/osd_text.v
vvp sim/osd/tb_osd.vvp

# 2. the bench writes binary PPM dumps; turn them into PNGs
python3 sim/osd/ppm2png.py sim/osd/out_menu.ppm sim/osd/out_menu.png
python3 sim/osd/ppm2png.py sim/osd/out_menu.ppm sim/osd/out_menu_3x.png 3
python3 sim/osd/ppm2png.py sim/osd/out_error.ppm sim/osd/out_error.png 3
```

`ppm2png.py` is pure stdlib Python (zlib), so no PIL / ImageMagick is needed.

## Ports the bench drives

| port | bench model |
| --- | --- |
| `sel`, `top_item`, `item_count`, `state`, `render_start` | plain registers; pulsed values are applied with the same non-blocking style as before, so the DUT always samples stable inputs |
| `rd_item` (**6 bits**, absolute item index) / `rd_pos` / `rd_char` | 64×16-byte name table with a **registered** read (`rd_char` valid one clock later), exactly like the FAT layer's name port |
| `rd_size_idx` (**6 bits**, absolute item index) / `rd_size_kb` | 64-entry KiB table with a **combinational** read, exactly like the FAT layer's size port (`addr` in, data in the same cycle) |
| `fb_addr`/`fb_pixel`/`fb_we` | captured into a 256×240 model plus a per-address write counter |
| `busy` / `done` | handshake checks, `done` counted from the TB side |

`rd_item` is 6 bits wide (it was 4): with `top_item` scrolling the row being
drawn fetches `item_abs = top_item + row`, so a 4-bit port would alias items
16..63 back to `item_abs mod 16` and show the wrong file name. The bench drives
`top_item != 0` to prove the fix (`rd_item` is compared against the absolute
index the row should show, not just against the screen row).

## What the bench checks

The fake FAT table holds 64 items so a scrolled window is meaningful:

* items 0..7 are pretty names (`SUPERMARIO.NES`, `CONTRA.NES`, `MEGAMAN2.NES`,
  `ZELDA.NES`, `METROID.NES`, `CASTLEVANIA.NES!` (a full 16 characters, which
  exercises the "stop after 16" path), `GRADIUS.NES`, `TETRIS.NES`);
* items 8..63 are `SLOTnn.NES` derived from the index, so a row that fetches the
  wrong absolute item is immediately visible;
* the KiB table gives items 0..7 realistic sizes (256, 29, 40, 128, 512, 1024,
  64, 40), distinct values for the scroll window and the format edge cases
  (0, 1, 7, 9, 999, 1000, 1023, 10000) for the last render.

It runs **nine renders** (menu, booting, loading, error/empty, nothing
selected, mid-frame `render_start`, scrolling, size formats, and a window of
deliberately short names) and after every one checks:

* every one of the 61440 framebuffer pixels was written **exactly once**
  (so no stale content can survive a redraw),
* **all 16 item rows pixel-for-pixel** against expected glyphs built from the
  same `font.hex` the DUT loads. A row is laid out as: glyph column 0 = black
  margin, column 1 = `>`/space marker, columns 2..17 = the 16 name characters,
  columns 18..26 = black gap (x = 144..215), columns 27..31 = the size field.
  This single comparison catches a wrong fetch index, a wrong size, a misplaced
  column, a stale row and a wrong colour,
* the size field is **right-aligned**: the last glyph column (x = 248..255) is
  always the `K` glyph on every active row, and the field is drawn in the row's
  colour (red when selected, white otherwise),
* the size text appears **only** in columns 27..31; the gap x = 144..215 and the
  margin x = 0..7 are black on every item row,
* the size field is blank on rows past `item_count`, and for every item row when
  `item_count == 0` (`CARD ERROR` screen),
* the size formatting: `   0K`, `   1K`, `   7K`, `   9K`, ` 999K`, `1000K`,
  `1023K` and `10000` KiB saturating to `9999K` are each checked glyph-exactly,
* **scrolling**: with `item_count=16` and `top_item=8`, screen row 0 must fetch
  absolute item 8 (`SLOT08.NES`, not `SUPERMARIO.NES`) and row 7 absolute item
  15; a separate comparison proves row 0 does *not* match item 0's name,
* the last render uses a 1-character name and an empty name, whose name fetch
  finishes before the size conversion, so it exercises the `ST_FETCH` wait for
  `size_ready` and confirms the size is still correct for those rows,
* background / blank bands are palette `0x0F`, the title band has white glyphs,
  the selected item band is red `0x16`, other rows are white `0x30` with no red,
  and the selected band differs pixel-for-pixel from an unselected one,
* the footer tracks `state` (`BOOT SD...`, `UP/DOWN + ENTER`, `LOADING...`,
  `CARD ERROR`, the last in red),
* `busy`/`done` behave, a frame finishes in about one frame's worth of clocks,
  `sel >= item_count` highlights nothing, and a `render_start` pulse that lands
  while a frame is being drawn is not lost (two complete frames are drawn and
  the last one uses the newest selection).

It prints `PASS`/`FAIL` per check (currently **66 checks**) and an
`ALL CHECKS PASSED` banner.

## What the dumps show

* `out_menu.png` — the frame from render 1, exact 256x240 at 1:1, RGB from the
  NES 2C02 palette (`NES_PALETTE` in `rtl/video/nes2hdmi_out.sv`, copied into
  the bench), i.e. the picture the FPGA would scan out:

  ```
  y= 16  NES SD LOADER                         white  0x30
  y= 40  SUPERMARIO.NES ...            256K     white
  y= 50  CONTRA.NES ...                 29K     white
  y= 60  >MEGAMAN2.NES ...              40K      red   0x16 (selected, sel=2)
  y= 70  ZELDA.NES ...                 128K     white
  y= 80  METROID.NES ...               512K     white
  y= 90  CASTLEVANIA.NES ...          1024K     white (all 16 name characters)
  y=100  GRADIUS.NES ...                64K     white
  y=110  TETRIS.NES ...                 40K     white
  y=216  UP/DOWN + ENTER                       white  0x30 (state 1)
  everywhere else: black 0x0F
  ```

  Items start at x=8 with a one-character marker column, the name runs from
  x=16, the size is right-aligned in the last five glyph columns
  (x = 216..255, `K` at x = 248..255), 8x8 glyphs at a 10-pixel row pitch, so 8
  items occupy y=40..119. The title sits at y=16, i.e. 8 rows below the top of
  the 256x240 framebuffer; note the video path displays framebuffer rows 8..231
  (it skips 8 lines of NES overscan), so the title is 8 pixels below the top
  edge of the picture.
* `out_menu_3x.png` — the same frame scaled 3x (768x720) for reading glyphs.
* `out_error.ppm` / `out_error.png` — render 4: `state=3` (card error) with an
  empty item list, i.e. white title plus `CARD ERROR` in red at y=216 and no
  items (and therefore no size text). Useful as the "worst case" screen.

The `.ppm` dumps are kept next to the PNGs because they are the raw simulator
output (a PPM is the one image format a testbench can write with nothing but
`$fwrite` — iverilog has no `$system` to call an image library); the PNGs are
derived from them by `ppm2png.py` and regenerate byte-identically.

## Size field: how it is rendered

* 5 glyph columns, right-aligned: `x = 216..255`, i.e. columns 27..31 of the
  32-column row, with the `K` always in column 31. Columns 17..26 (x = 144..215)
  are a black gap between the name and the size.
* Format `"<spaces>NNNNK"`: 4 decimal digits of the KiB value with leading zeros
  blanked, then `K`, no space before it. `0` -> `   0K`, `29` -> `  29K`,
  `256` -> ` 256K`, `1024` -> `1024K`. Values above 9999 KiB print `9999K`
  (saturation; no NES ROM is near 10 MiB, so a real file is never truncated).
* The value is the FAT layer's `size_kb`, i.e. **KiB rounded up**.
* The binary→decimal conversion is a **serial double-dabble** (14 clocks,
  `conv_bin`/`conv_bcd`/`conv_cnt`) that runs inside the row's `ST_FETCH` phase
  in parallel with the name fetch and latches five plain character registers, so
  the pixel path only ever reads registers. For names shorter than ~5 characters
  the row start waits a few clocks for it (bounded by 14); a normal `.NES` name
  is longer than that, so the frame time is unchanged.
* No new font glyph was needed: digits are glyphs 27..36 and `K` is glyph 11 in
  the existing 64-glyph font, which is why `rtl/osd/font.hex` is unchanged.

Top-level wiring (for `rtl/board/top.v`, owned elsewhere):

```
osd_text.rd_item     -> fat32.name_idx      (both now 6 bits)
osd_text.rd_size_idx -> fat32.size_idx      (6 bits)
osd_text.rd_size_kb  <- fat32.size_kb       (20 bits, combinational)
```

## Regenerating the font

[`rtl/osd/font.hex`](../../rtl/osd/font.hex) is generated from the 5x7 ASCII-art
glyphs in `gen_font.py`:

```bash
python3 sim/osd/gen_font.py     # rewrites rtl/osd/font.hex (64 glyphs x 8 rows)
```

ROM layout: index 0 = space, 1..26 = `A`..`Z`, 27..36 = `0`..`9`, 37..42 =
`.` `/` `-` `>` `_` `+`; every byte is one glyph row, MSB = leftmost pixel. The
renderer folds `a`..`z` to upper case and maps anything unmapped to a space, so
adding a glyph only means extending `gen_font.py` and the `glyph_index()`
function. The size column needs no new glyph (`0`..`9` and `K` already exist),
so the glyph count stays 64 and existing glyph indices are untouched. The bench
loads the same file to build its expected pixels, so a font change is checked
automatically.

## Static checks for the renderer

```bash
# from the project root
verilator --lint-only -Wall -Wno-fatal rtl/osd/osd_text.v     # clean, no warnings
iverilog -g2012 -o /tmp/osd.vvp rtl/osd/osd_text.v            # compiles
yosys -p "read_verilog rtl/osd/osd_text.v; synth_xilinx -top osd_text -arch xc7"
```

With yosys 0.67 / `synth_xilinx -arch xc7` the renderer now costs about **444
LUTs (+ 79 MUXF7 / 21 MUXF8, 354 estimated LCs), 267 flip-flops and 0 BRAMs**
(before the size column and the 6-bit `rd_item` it was ~341 LUTs, 208 FFs, 264
LCs). The increase is the five size-character registers, the 14-clock BCD
converter (a few dozen LUTs plus ~40 FFs) and the 6-bit reader index; the font
still lives in LUTs, so the menu does not steal a block RAM from the cartridge.
