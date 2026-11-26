# NES SD loader game sweep

- bitstream: `build/game.bit` md5 `f6683459bb6e842556a7a5ed6f829dda` (release build)
- menu entries on the card: **31**
- swept: 31 entries in 12 min 35 s
- probe: SRAM-load (reset) -> menu -> Down x index -> Enter -> wait -> capture -> verdict
- verdict rule: `black` = fewer than 256 non-black pixels in the 768x672 picture window (x 256..1023, y 24..695); otherwise the menu OCR decides error screen / loading / back-at-menu / picture
- verdicts: black: 1, error screen: 1, picture: 29

| # | game (menu name) | size | distinct colours (whole frame) | non-black px (picture window) | verdict | notes |
| --- | --- | --- | --- | --- | --- | --- |
| 0 | 1943_Z-1.NES | 129K | 90 | 496590 | picture |  |
| 1 | 240PEE.NES | 65K | 156 | 480945 | picture |  |
| 2 | BING_F-1.NES | 49K | 36 | 514314 | picture |  |
| 3 | CHAO_J-1.NES | 257K | 113 | 63981 | picture |  |
| 4 | CHAO_J-2.NES | 41K | 146 | 484884 | picture |  |
| 5 | CHAO_J-3.NES | 385K | 108 | 408105 | picture |  |
| 6 | CHI_SE-1.NES | 257K | 38 | 97179 | picture |  |
| 7 | E_LUO_-1.NES | 65K | 215 | 244068 | picture |  |
| 8 | E_MO_C-1.NES | 129K | 37 | 254904 | picture |  |
| 9 | GAO_QI-1.NES | 281K | 110 | 499152 | picture |  |
| 10 | HUN_DO-1.NES | 257K | 10 | 32181 | error screen |  |
| 11 | LUO_KE-1.NES | 513K | 3 | 1386 | picture |  |
| 12 | LV_SE_-1.NES | 129K | 114 | 381282 | picture |  |
| 13 | MA_XI_-1.NES | 25K | 26 | 29544 | picture |  |
| 14 | QI_BAO-1.NES | 49K | 23 | 284358 | picture |  |
| 15 | REN_ZH-1.NES | 329K | 8 | 7890 | picture |  |
| 16 | RE_XUE-1.NES | 257K | 37 | 365877 | picture |  |
| 17 | SHA_LU-1.NES | 385K | 1 | 0 | black |  |
| 18 | SHUANG-1.NES | 257K | 132 | 97911 | picture |  |
| 19 | SONG_S-1.NES | 769K | 70 | 61803 | picture |  |
| 20 | TAN_KE-1.NES | 25K | 40 | 27945 | picture |  |
| 21 | TUN_SH-1.NES | 513K | 14 | 53682 | picture |  |
| 22 | XI_YOU-1.NES | 257K | 109 | 508995 | picture |  |
| 23 | YIEAR_-1.NES | 25K | 107 | 210045 | picture |  |
| 24 | YING_Z-1.NES | 49K | 154 | 170163 | picture |  |
| 25 | YONG_Z-1.NES | 513K | 62 | 60876 | picture |  |
| 26 | YU_ZHO-1.NES | 65K | 78 | 18459 | picture |  |
| 27 | ZHA_DA-1.NES | 49K | 32 | 188757 | picture |  |
| 28 | ZUI_ZH-1.NES | 513K | 43 | 37614 | picture |  |
| 29 | PALETT-1.NES | 17K | 3 | 621 | picture |  |
| 30 | SPRITE-1.NES | 17K | 3 | 621 | picture |  |
