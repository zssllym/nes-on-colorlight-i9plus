# NES SD loader game sweep

- bitstream: `build/game.bit` md5 `6e454cd7216f6f85f5f70bba8b452ede` (release build)
- menu entries on the card: **31**
- swept: 31 entries in 12 min 49 s
- probe: SRAM-load (reset) -> menu -> Down x index -> Enter -> wait -> capture -> verdict
- verdicts: black: 1, error screen: 1, picture: 29

| # | game (menu name) | size | distinct colours | verdict | notes |
| --- | --- | --- | --- | --- | --- |
| 0 | 1943_Z-1.NES | 129K | 99 | picture |  |
| 1 | 240PEE.NES | 65K | 167 | picture |  |
| 2 | BING_F-1.NES | 49K | 43 | picture |  |
| 3 | CHAO_J-1.NES | 257K | 116 | picture |  |
| 4 | CHAO_J-2.NES | 41K | 147 | picture |  |
| 5 | CHAO_J-3.NES | 385K | 111 | picture |  |
| 6 | CHI_SE-1.NES | 257K | 44 | picture |  |
| 7 | E_LUO_-1.NES | 65K | 223 | picture |  |
| 8 | E_MO_C-1.NES | 129K | 43 | picture |  |
| 9 | GAO_QI-1.NES | 281K | 94 | picture |  |
| 10 | HUN_DO-1.NES | 257K | 12 | error screen |  |
| 11 | LUO_KE-1.NES | 513K | 5 | picture |  |
| 12 | LV_SE_-1.NES | 129K | 141 | picture |  |
| 13 | MA_XI_-1.NES | 25K | 28 | picture |  |
| 14 | QI_BAO-1.NES | 49K | 25 | picture |  |
| 15 | REN_ZH-1.NES | 329K | 10 | picture |  |
| 16 | RE_XUE-1.NES | 257K | 41 | picture |  |
| 17 | SHA_LU-1.NES | 385K | 3 | black |  |
| 18 | SHUANG-1.NES | 257K | 138 | picture |  |
| 19 | SONG_S-1.NES | 769K | 72 | picture |  |
| 20 | TAN_KE-1.NES | 25K | 46 | picture |  |
| 21 | TUN_SH-1.NES | 513K | 16 | picture |  |
| 22 | XI_YOU-1.NES | 257K | 101 | picture |  |
| 23 | YIEAR_-1.NES | 25K | 112 | picture |  |
| 24 | YING_Z-1.NES | 49K | 154 | picture |  |
| 25 | YONG_Z-1.NES | 513K | 64 | picture |  |
| 26 | YU_ZHO-1.NES | 65K | 85 | picture |  |
| 27 | ZHA_DA-1.NES | 49K | 34 | picture |  |
| 28 | ZUI_ZH-1.NES | 513K | 46 | picture |  |
| 29 | PALETT-1.NES | 17K | 5 | picture |  |
| 30 | SPRITE-1.NES | 17K | 5 | picture |  |

## 2026-11-26 patch round (patches 1-4 landed)

This sweep re-ran after the four RTL patches of
[docs/pending-rtl-patches.md](../docs/pending-rtl-patches.md) landed (bitstream
md5 `6e454cd7216f6f85f5f70bba8b452ede`).

* verdict counts: **29 picture / 1 black / 1 error screen / 0 back-at-menu /
  0 loading** - the only verdict that changed is **entry 10 (mapper 23, VRC2/4
  commented out in `cart.sv`): black -> error screen**.  It now shows the loader
  menu with the entry highlighted in red and `CARD ERROR` in the footer, i.e. the
  unsupported mapper is **refused** (patch 2) instead of hanging on open bus.
* entry 17 (mapper 19, Namco 163) is **unchanged**: still a black screen.  Mapper
  19 *is* in the new support table, so this is the known incomplete N163
  implementation, not a rejection.
* colour counts for a few animated titles differ from the previous run (e.g. 7:
  49 -> 223 is the Tetris title caught at a different animation phase, 12: 50 ->
  141); every verdict is unchanged.

## CHR-RAM fix (entries 21 and 28) - root cause and what is left

The three "graphics corrupted" entries of the earlier sweep (11, 21, 28) were
described there as "256K CHR at the loader limit". **That was wrong**: the file
size of a `.nes` (513K here = 16 + 512 KB) cannot distinguish *256 KB PRG +
256 KB CHR* from *512 KB PRG + 0 CHR*. The iNES header fields were read off the
board with a throwaway `-DOSD_DBG -DOSD_FLAGS_DUMP` build that parks a good load
on the OSD error screen and prints `loader_flags[15:0]` in the footer:

| # | game | flags[15:0] | = |
| --- | --- | --- | --- |
| 11 | LUO_KE-1.NES | `0x8501` | CHR-RAM, vertical, chr_size 0, prg 512 KB, mapper 1 |
| 21 | TUN_SH-1.NES | `0x8504` | CHR-RAM, vertical, chr_size 0, prg 512 KB, mapper 4 |
| 28 | ZUI_ZH-1.NES | `0x8504` | CHR-RAM, vertical, chr_size 0, prg 512 KB, mapper 4 |
| 25 | YONG_Z-1.NES | `0x8504` | (Dragon Quest III - renders perfectly) |

So the failing class is not "biggest CHR" but **cartridges with CHR-RAM**
(Coolboy / Waixing pirate carts, whose iNES header maps them onto MMC3/MMC1).

Root cause: `rtl/vendor/nestang/cart.sv` applied the mapper's CHR bank bits to
CHR-RAM carts.  A CHR-RAM board has no 1 KB CHR banking hardware - PPU A0-A12
addresses the RAM directly - but the mappers put their bank bits at
`chr_aout[12:10]` and `chr_mask` only clears `chr_aout[19:13]`, so with
`chr_size` code 0 (`chr_mask` = 0) those bits survive.  With MMC3 and all CHR
bank registers left at 0 (what these games do), PPU `$0800-$0FFF` and
`$1000-$1FFF` both resolve to bank 0, i.e. **three quarters of the PPU's CHR
address space aliased onto the first 1 KB**: the screen filled with a single
font glyph repeated and tile uploads overwrote each other.  Fixed with a
`// PORT PATCH` in cart.sv: for CHR-RAM carts the CHR address keeps only the
page bits above 8 KB from the mapper and takes the low 13 bits from the PPU
address bus.  CHR-ROM carts are bit-identical to before.

The fix is verified by the table above plus:

* entry 21: Coolboy splash `福州酷哥电子有限公司 / FUZHOU COOLBOY ELECTRONICS CO.,LTD. / 版权号 970491` renders exactly (before: one glyph tiled over the whole screen);
* entry 28: Waixing splash `外星电脑科技有限公司 / WAIXING COMPUTER SCIENCE & TECHNOLOGY CO.,LTD. / 版權所有 0100381` renders exactly (before: red noise + garbled text);
* entry 25 (the only other CHR-RAM cart on the card) is **byte-identical** in the
  capture at 1/2/4/8/15/25 s before vs. after the patch, and still 64 colours;
* entry 11 was **not** broken by this bug at all: its boss-select screen is
  byte-identical before vs. after (230 colours).  The "black + one mirrored text
  line" in the old table was a capture taken during the game's fade-in - at 6 s
  the screen is nearly black, from 8 s on it renders correctly.

Still open: in-game text of 21/28 (character select labels, some dialogue
glyphs) is *mostly* right but a few tiles show doubled strokes.  This is not the
CHR mapping - the plain-8 KB and the paged mapping produce byte-identical output
on that screen - so it is most likely the two pirate ASICs not really being
MMC3: some of their tile source data is fetched through an outer-bank register
that an MMC3 model does not have.  Entries 10 (mapper 23 disabled) and 17
(mapper 19) are unchanged pre-existing "black" cases.
