# NES SD loader game sweep

- bitstream: `build/game.bit` md5 `5be11a1e03cd8278bf13f9b2b703f9a7` (release build)
- menu entries on the card: **31**
- swept: 31 entries in 12 min 28 s
- probe: SRAM-load (reset) -> menu -> Down x index -> Enter -> wait -> capture -> verdict
- verdicts: black: 1, error screen: 1, picture: 29

| # | game (menu name) | size | distinct colours | verdict | notes |
| --- | --- | --- | --- | --- | --- |
| 0 | 1943_Z-1.NES | 129K | 101 | picture |  |
| 1 | 240PEE.NES | 65K | 167 | picture |  |
| 2 | BING_F-1.NES | 49K | 43 | picture |  |
| 3 | CHAO_J-1.NES | 257K | 116 | picture |  |
| 4 | CHAO_J-2.NES | 41K | 147 | picture |  |
| 5 | CHAO_J-3.NES | 385K | 112 | picture |  |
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

## 2026-11-26 tearfix round (triple-buffered framebuffer)

Re-run after the framebuffer in `rtl/video/nes2hdmi_out.sv` became three published
banks instead of one (removes the moving horizontal tear line; see the header
comment there and `sim/tearfix/`).

* verdict counts: **29 picture / 1 black / 1 error screen** - identical to the
  previous runs. Entry 10 (mapper 23, VRC2/4 not enabled in `cart.sv`) is still
  the error screen; entry 17 (mapper 19, N163) is still black.
* first run in this round used the pre-final bitstream (comments only differ,
  md5 `0189d83e7933b2fe748143d8147c5f97`) and gave the same 29/1/1 verdicts.
* colour counts differ by a few on animated titles as in every previous run; no
  verdict changed.
