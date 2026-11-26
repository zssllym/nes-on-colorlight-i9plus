# SD 卡加载游戏

目标：把 `.nes` 文件放在 SD 卡的 `/roms/NES/` 下，开机用键盘在屏幕上选游戏，**不用重新综合
FPGA 位流**。

## 已验证（上板实测）

| 环节 | 状态 |
| --- | --- |
| SD 卡 SPI 初始化 | ✅ 200 kHz 初始化时钟（spec 要求的 100–400 kHz 内），之后 5.4 MHz |
| MBR / FAT32 解析 | ✅ 自动识别 superfloppy 和 MBR 分区表两种布局 |
| 目录遍历 root → ROMS → NES | ✅ 枚举出卡上的 `*.nes`（8.3 短名） |
| 屏幕菜单 + 高亮 + 滚动 | ✅ 硬件采集卡截图确认 |
| 菜单显示文件大小 | ✅ 取自 FAT 目录项的 32 位长度（KiB 向上取整），加载前就能看出坏/超大文件 |
| 加载并运行游戏 | ✅ **1943 从 SD 卡载入并跑起来了** |
| 无人工回归 | ✅ `tools/espkeys.sh` 注入按键 + `tools/cap.sh` 抓帧判读（见下） |
| 无卡/失败自动回退 | ✅ 显示 4 秒 `CARD ERROR` 后回退到内置 ROM，板子不会变砖 |

## 架构

```
SD 卡 ──SPI──▶ sd_card_top ──扇区──▶ fat32 ──字节流──▶ GameLoader ──▶ cart_sdram_wide
  (L6/L5/W6/V7)  (卖家例程)          (自研 RTL)         (NESTang)      (SDRAM 卡带)
                                          │
                                     文件名字表
                                          ▼
                                     osd_text ──▶ 视频帧缓存 ──▶ HDMI
```

时钟全部在 `clk_nes` 单域内。菜单显示时 NES 核心被按在复位，视频模块的帧缓存写口由 OSD 接管
（`osd_mode` 选择）。

## 可复用的现成代码

| 层 | 来源 | 改动 |
| --- | --- | --- |
| SD SPI 协议 | 卖家 `XI050AB/all_test/src/sd_card/`（`ref/vendor_sd/`） | 初始化分频 248 → **52**（248 是按 100 MHz 调的，在这块板 21.6 MHz 下只有 43 kHz，低于 spec） |
| FAT32 只读 | 自研 `rtl/sdcard/fat32.v` | 补 MBR 支持（见下） |
| SDRAM 控制器 | 上游 NESTang `sdram_nes.v` | 已移植，见 `rtl/sdram/` |
| 菜单渲染 | 自研 `rtl/osd/osd_text.v` + `font.hex` | — |

## 卡带存储：从 BRAM 到 SDRAM

### BRAM 阶段（已走通，有 192 KB 上限）

BRAM 版卡带是 **128 KB PRG + 64 KB CHR = 192 KB**。128K+128K 需要 78 个 RAMB36，超过
XC7A50T 的 75 个上限，放不下，所以 **CHR > 64 KB 的游戏图形会错乱**（PRG 装得下、CPU
能跑，但图形被截断）—— 实测 1943 就是这个症状。

### SDRAM 阶段（**已上板跑通**）

核心板那颗 `M12L64322A`（8 MB，几何与 NESTang nano20k 配置完全一致）现在作为卡带后背存储：

- 实测 **1943 完整运行**：标题画面（"1943 / 年 中 战 争 记"）、航母甲板、海面、飞机、
  敌机全部正确，画面在动
- 容量 **512 KB PRG + 480 KB CHR + 16 KB RAM**（= 8 KB 存档 SRAM + 8 KB CHR-RAM，映射见
  下节）；`boot_ctrl` 仍按老门槛只接受 PRG ≤ 512 KB / CHR ≤ 256 KB，所以实际能装的 CHR
  上限没变
- 时钟：第二个 PLL 从 `clk_nes` 产生 `64.9038 MHz = 3 × clk_nes`（`VCO 843.75 MHz / 13`），
  nextpnr 报 `clk_sdram` 要求 64.91 MHz、实现 172 MHz

### ⚠ 两个必须知道的 SDRAM 硬件/接口事实

**1. DQM[3:0] 在底板上硬接 GND**（卖家 `sdram_test/src/top.xdc` 里这些约束全是注释掉的，
标注 `#恒GND`）。字节掩码用不了，任何写都是整个 32 位字。同一份约束里 `CS#` 恒 GND、`CKE`
恒 3V3，所以控制器这两根输出线直接悬空。

**2. 控制器的 `addrX` 是字节地址**：`addr[21]`=bank、`addr[20:10]`=行、`addr[9:2]`=列、
`addr[1:0]`=32 位字内的字节道（靠 DQM 选道）。

综合这两点：**一个逻辑字节占一个 32 位字**，逻辑索引 `idx` 映射成控制器字节地址 `idx*4`
（低两位恒 0 = 永远用 lane 0），这样无论 DQM 到底接没接都安全。NES 的 A/B 两个口只能看到
DRAM 的 bank 0/1：`2 bank × 2048 行 × 256 列 = 1,048,576` 个字 = **1024 KB**
（字索引 `0x00000..0xFFFFF`），这就是 NES 可见容量的硬上限 —— 8 MB 的颗粒在这里变成 1 MB。

另外 SDRAM 需要 ~200 µs 上电初始化，所以 `top.v` 把 `sdram_init_busy` 取反后与进 `boot_ctrl`
的复位，不然最初的写入会丢。

### 当前卡带映射（`rtl/sdram/cart_sdram_wide.v`）

`top.v` 里的 `u_cart` 现在例化的是 `cart_sdram_wide`（模块在 `rtl/sdram/cart_sdram_wide.v`），
端口表、时序合约（第 2 个 `clk_nes` 采样沿出数据）、板上引脚都和 `rtl/board/cart_sdram.v`
完全一样，所以换过来只是一行实例名。旧的 `rtl/board/cart_sdram.v` 保留作参考，
**已经不再例化**。

新映射把 1 MB 索引空间全部规划成互不重叠的区（`addr` 是 cart 的 22 位字节地址，
`idx` 是 20 位的**字**索引，一个字节占一个字）：

| 逻辑区 | cart 字节地址 | 大小 | 逻辑字索引 `idx` |
| --- | --- | --- | --- |
| PRG ROM | `0x000000..0x1FFFFF`（≥512 KB 折叠回 512 KB） | 512 KB | `0x00000..0x7FFFF`（`a[18:0]`） |
| CHR ROM | `0x200000..0x2FFFFF` | 480 KB | `0x80000..0xF7FFF`；偏移 ≥ `0x78000` 在 CHR 窗口内回绕 |
| VRAM | `0x300000..0x3007FF`（4 KB 窗口） | 2 KB | `0xF8000 + a[11:0]` |
| WRAM | `0x380000..0x3807FF`（`prg_ain < 0x2000`，4 KB 窗口） | 2 KB | `0xF9000 + a[11:0]` |
| SRAM（电池存档） | `0x3C0000..0x3C1FFF` | 8 KB | `0xFA000 + a[12:0]` |
| CHR-RAM | `0x3FE000..0x3FFFFF`（MMC3 TQROM / MMC6 等） | 8 KB | `0xFC000 + a[12:0]` |
| scratch | 其它 `0x3xxxxx`（本仓库没有 mapper 会产生） | 4 KB | `0xFE000 + a[11:0]` |
| reserved | — | 4 KB | `0xFF000..0xFFFFF` |

每个基址正好是前面所有区大小之和：`0x00000` PRG → `+0x80000` CHR → `+0x78000` VRAM →
`+0x1000` WRAM → `+0x1000` SRAM → `+0x2000` CHR-RAM → `+0x2000` scratch → `+0x1000`
reserved → `+0x1000` = `0x100000` = 2^20，正好到 1 MB 末尾，所以任意两个区都不可能重叠。

**可用容量：788 KB → 1012 KB。** 把各区标称大小相加：PRG 512 + CHR 480 + VRAM 2 + WRAM 2 +
SRAM 8 + CHR-RAM 8 = **1012 KB**（按卡带规格，8 KB SRAM + 8 KB CHR-RAM 就是常说的
"16 KB RAM"；VRAM/WRAM 那 4 KB 是主机工作 RAM 窗口）。比旧映射多 224 KB，正好是 CHR 从
256 KB 扩到 480 KB 的量；1 MB 索引空间里剩下的 12 KB 是 VRAM/WRAM 各 4 KB 窗口多出的 2 KB、
4 KB scratch 和 4 KB reserved。代价仍是"一个字节占一个 32 位字"（DQM 接地，见上节）。

**旧映射里潜伏的数据损坏 bug（新映射修掉的就是它）**：`cart_sdram.v` 把 RAM 窗口算成
`0xC0000 + (a[19:16] << 11) + a[12:0]`，于是存档 SRAM（`a[19:16]=0xC`，8 KB =
`0xC6000..0xC7FFF`）和 CHR-RAM（`a[19:16]=0xF`，`0xC7800..0xC97FF`）在
`0xC7800..0xC7FFF` 重叠 —— **SRAM 的 `0x1800..0x1FFF` 这 2 KB 直接别名到 CHR-RAM 的前
2 KB**。任何同时用电池存档和 CHR-RAM 的游戏（或把 CHR-RAM 映射到那里的 mapper）都会互相
覆盖。旧映射的索引跨度是 `0xC9800`（806 KB），其中 2 KB 被 SRAM 和 CHR-RAM 共享，所以按区
大小合计是 **788 KB**（真正独立的字节只有 786 KB）；新映射按区大小合计是 **1012 KB**，
而且全部互不相交。新映射里 SRAM 在 `0xFA000..0xFBFFF`、CHR-RAM 在 `0xFC000..0xFDFFF`。

**为什么不去够更大的容量（future work）**：DRAM 的 bank 2/3（物理上还剩 4 MB）只能通过
控制器的 16 位 "RISC-V" 端口访问；即使按 16 位折半，也还能多出 **+2 MB**。但那条通道的
读数据在**第 4 个 `clk_nes` 采样沿**才有效（RV 的 ACTIVE 在 `cycle[2]`、CAS 在 `cycle[4]`，
要下一个 slot 才捕获），而 NES 端口和内核的合约是**第 2 个沿**；端口 A/B 都受影响，
wrapper 里没法抹平，所以**放弃**。真要做，正确路线是把控制器 A/B 的地址从 22 位加宽到
23 位（`SDRAM_BA` 用 `next_addr[0][22:21]`），让 bank 2/3 走和 bank 0/1 一样的 slot、
延迟不变 —— 但这要动 vendored 核的 22 位地址链（`cart.sv` / `game_loader.v` / `top.v`），
改动面大，暂时不做。更便宜的另一条路：ROM 区是加载时**顺序写一次**、运行时只读，加一个
**4 字节写合并缓冲**（攒满 4 个连续字节写成一个整字，读时旁路还没写完的字）就能在同样
1 M 个字里装 **4 MB ROM**；RAM 区仍需一个字节占一个字。它要么多一个 `loading` 输入才知道
何时 flush（破坏 drop-in 端口表），要么加超时 flush + read-modify 旁路，所以也留作以后。

`boot_ctrl` 仍然拒绝 `prg_size` code > 5 和 `chr_size` code > 5（`loader_flags[10:8]` /
`[13:11]`），即 **PRG ≤ 512 KB、CHR ≤ 256 KB**。CHR 容量虽然扩到 480 KB，这个门槛没动，
所以实际能装的 CHR 上限仍是 256 KB —— 现有 256 KB CHR 的游戏全部照常能装。

## 六个踩过的坑（本项目累计）

除了 [input-bridge.md](input-bridge.md) 里输入链路的 6 个坑，SD 这条线额外的：

1. **FAT32 只认 LBA 0 引导扇区是不行的** —— 正常 Windows/官方工具格的卡有 MBR，BPB 在分区起点
   （常见 8192 / 32768）。必须解析 MBR 分区表。这是最容易踩、也最致命的一条。
2. **卡带大小必须和"内置 ROM"解耦**：原来 `cart_mem` 的尺寸来自烧进 bitstream 的那个 ROM
   （16K+8K），运行时加载任何真游戏都会被截断 → **黑屏**。
3. **名字读越界**：`name_pos > 11` 被钳到 11，导致显示 `...NESSSSS`；要返回 NUL 让渲染器停止。
4. **`~` 没有字形**：FAT 8.3 长名别名（`1943_Z~1.NES`）里的 `~` 会渲染成空格，映射成 `-`。
5. **`sd_init_done` 提前一个命令**：驱动在 CMD16 之前就置起，太早发的读请求会被丢弃；
   顶层延迟了 1024 个时钟，fat32 内部也有重试。
6. **fat32 的扇区看门狗在菜单里空闲时仍在计数**（2026-11 修的，症状极具迷惑性）：
   `fat32.v` 的 `wtimer` 只被 `start / sec_req / sec_valid / sec_end` 清零。目录扫描结束后模块停在
   `S_IDLE`，这个计数器继续以 21.6 MHz 递增，**2^26 个时钟 = 3.10 s 后就越过 `WAIT_TIMEOUT`**。
   此后任何一次加载（按键触发），第一个 `S_FILE_DATA` 周期 `timeout_hit` 立刻成立 →
   `file_error=1`、**一个字节都没读**、菜单显示 `CARD ERROR` 15 s 后回到菜单。表现就是
   "菜单停留超过 3 s 后按键加载必失败"，而 `-DAUTO_LOAD`（菜单出现后 **3.000 s** 自动确认）
   恰好卡在窗口内、只差 ~100 ms，所以"自动加载一直成功"。修复：在 `S_IDLE` 接受 `read_start`
   时把 `wtimer` 清零（一行），让看门狗从真正发起流的那一拍开始计时。
   顺带记下诊断手段：`make DEFS="-DRES_720P -DOSD_DBG -DDBG_TRACE"` 会把屏幕底部 5 位十六进制
   变成 4 页滚动"示波器"（页0 = 失败分支 + 失败耗时 ms；页1 = file_sel/file_count/fat32 状态；
   页2 = SD 驱动 FSM + 握手位；页3 = 错误码 + 已收字节），采集卡截图就能读。
   这个 bug 的实测读数：`B 4 0000`（分支 4 = 看门狗，耗时 **0 ms**）而页2 显示 SD 驱动空闲、无错误
   —— 说明卡根本没被问过数据，问题不在卡也不在 SPI。

## 怎么看它在工作（不用显示器）

```bash
./tools/cap.sh                 # 从采集卡 /dev/video2 抓一帧到 /tmp/fpga_cap.png
```
开机顺序：黑屏几秒（采集卡等信号锁定）→ 若 SD 正常则出现 `NES SD LOADER` 菜单；
若失败则先显示 4 秒红色 `CARD ERROR` 再回退到内置 ROM。

导航：**方向键/WASD 上下**，**Enter 确认**。

## 无人工操作（自动化调试 / 回归）

上板调试和以后的回归都**不用人**：按键由 ESP32-S3 桥接板注入，画面用采集卡抓帧判读。

### 按键注入：`tools/espkeys.sh`

脚本从 ESP32-S3 的**控制台串口**（`/dev/ttyUSB0`，115200 8N1）发一行 ASCII 命令：

| 命令 | 作用 |
| --- | --- |
| `ping` | 链路检查，板子回 `ACK: PONG` |
| `status` | 当前按键向量 + 最近 4 帧原始字节 |
| `hid off` / `hid on` | 关 / 开 USB-HID 输入路径（自动化时屏蔽人手，保证确定性） |
| `press <名字> [ms]` | 按下再松开，默认 150 ms（名字：`up down left right a b select start`，`enter` 是 `start` 的别名） |
| `btn <hex12>` | 按住 12 位向量直到改变（菜单快速滚动用） |
| `clear` | 全松 |
| `seq …` | 连按一串，步间隔 150 ms |

ESP 把合成的按键向量 **OR 进 USB 键盘用的同一个 UART 帧发送器**（约 62.8 Hz / 16 ms 一帧，
`RESEND_MS=16`），并且**只有在含该按键
的那一帧真的发到线上之后才回 `ACK:`** —— 所以脚本收到 ACK 就可以直接发下一条，不存在
"按了但内核没看到"的竞态。完整协议（命令集、12 位向量定义、时序保证、错误回包、排错）见
`mcu/esp32s3_usb_bridge/CONSOLE.md`。

```bash
./tools/espkeys.sh ping                 # 固件在跑吗
./tools/espkeys.sh hid off              # 屏蔽人手输入
./tools/espkeys.sh press down           # 菜单下移一格
./tools/espkeys.sh press enter          # 确认/开始（= START）
./tools/espkeys.sh hid on               # 人回来时恢复
```

### 抓帧判读：`tools/cap.sh`

```bash
./tools/cap.sh                    # 最后一帧 -> /tmp/fpga_cap.png（1280x720）
./tools/cap.sh /tmp/x.png 90      # 自定义输出路径 + burst 帧数
```

脚本从 HDMI 采集卡（`/dev/video2`，1280x720）连抓一个 burst、只留**最后一帧**：位流刚下载完的
头几秒画面是黑的（接收端要等信号锁定），所以必须抓 burst 而不是单帧。它还会打印**不同颜色数**：
≤2 色 = 空白/黑屏，一眼就知道抓到的到底是菜单/游戏画面还是黑屏。

### 全量回归结果（2026-11）

`tools/sweep_games.sh` 把上面两件事串成全自动回归：**每个菜单项**都 SRAM 重载位流（等于一次复位）
→ OCR 等菜单 → 逐格下移并用 OCR 核对高亮项 → 回车 → 等 6 s → 抓帧判定。逐项结果和每项的
mapper/原因分析在 **[tools/sweep-results.md](../tools/sweep-results.md)**，脚本用法见
`tools/sweep_games.sh` 头部注释。

实测（release 位流，卡上 **31** 个条目，全程 **12 min 39 s**）：

| 结果 | 数量 |
| --- | --- |
| 出画面（`picture`） | **29** |
| 全黑（`black`，≤4 种颜色 = 空 NES 帧） | **2**（entry 10 Contra、entry 17） |
| 加载错误画面（`CARD ERROR` / 错误码页） | **0** |
| 回到菜单（加载没发生） | **0** |

也就是说：**31 个文件全部被 boot_ctrl 接受并完整流过**（0 个错误画面、0 次回菜单），
菜单、加载、以及 mapper 0/2/3 的卡带路径完全正常，mapper 1/4 的 PRG 路径也跑起来了
（CHR 的问题见下）。剩下的黑屏/花屏都是**mapper 覆盖范围**或**已知 CHR 上限**的问题，
不是 SD/FAT/加载链路的 bug。

> 其中"静默挂死的 mapper"和"截断镜像没有错误提示"这两条已经设计好修法（只设计、未落地），
> 见 [pending-rtl-patches.md](pending-rtl-patches.md)。

#### 已知限制（2026-11）

- **VRC 全家和 FDS 是"故意关掉"的**：`rtl/vendor/nestang/cart.sv` 里 VRC1(75)、VRC3(73)、
  VRC2/4(21/22/23/25/27)、VRC6(24/26)、VRC7(85) 和 FDS(20) 的实例**被注释掉了**（模块在、
  `me[]` 里没有对应位），所以这些游戏**静默挂死**：没有 `CARD ERROR`，只是一直黑屏
  （例：entry 10 `HUN_DO-1.NES` = Contra = mapper 23）。要支持得先审这几个 mapper。
- **mapper 19（Namco 163）已接线但有一个游戏不出画面**：entry 17 `SHA_LU-1.NES` 黑屏。
  上游对该 mapper 的标注就是 "Needs Evaluation"，可能是实现不完整（扩展音源/IRQ）或镜像本身有问题；
  不是加载 bug（文件被接受并完整流过）。
- ~~256 KB CHR 的游戏图形损坏~~ —— **已定位并修复（2026-11），原因见下面"已知限制"最后一条**。
  真相是那几个游戏根本不是 256K CHR，而是 **512K PRG + 0 CHR（CHR-RAM 卡带）**：
  `513 KB = 16 + 524288` 字节对应的既可能是 256K+256K，也可能是 512K+0，
  必须以 iNES 头的 `chrrom` 字段为准。修复后 entry 21 / 28 的酷哥 / 外星科技启动画面
  完美显示，entry 11（洛克人 2）本来就正常（之前那张"只剩一行镜像文字"的截图是拍在淡入过程中）。
- **卡带硬连 NTSC**：`rtl/board/top.v` 的 `.sys_type(2'b00)` 是写死的，iNES 头里的 TV 制式位
  （PAL/NTSC）被忽略 → **PAL 版 ROM 会快约 20 %**（按 NTSC 的 60 Hz 跑 PAL 游戏的 50 Hz 逻辑）。
- **电池存档不保存**：卡带 RAM 是 SDRAM 里的易失区，没有存盘到 SD 卡的路径，掉电/重载即丢。
- **CHR-RAM 卡带被上游 `cart.sv` 算错了 CHR 地址**（2026-11 修）：
  CHR-RAM 卡带没有 1 KB 分页硬件，PPU 的 `A0–A12` 直接寻址 RAM；但各 mapper 把 CHR bank
  位放在 `chr_aout[12:10]`，而上游那句 `chr_aout[19:0] = {chr_aout[19:13] & chr_mask, chr_aout[12:0]}`
  只清 `[19:13]`。`chr_size` 为 0（`chr_mask=0`）时这些 bank 位原样保留 → `$0800` 和四个
  `$1000–$1FFF` 槽全部落到 bank 0，**¾ 的 CHR 空间别名到前 1 KB**，上传的图块互相覆盖，
  看起来就是"同一个字形铺满全屏"。
  修法（`rtl/vendor/nestang/cart.sv`，带 `PORT PATCH` 注释）：
  CHR-RAM 卡带改成取 PPU 总线的低 13 位 `chr_ain[12:0]`，CHR-ROM 卡带保持原逻辑不变
  （逐字节等价）。这是**上游 NESTang 的建模错误**，我们自己的 SDRAM 卡带、控制器、
  loader、顶层都没问题；`sim/sdram/tb_cart_wide.v` 早已证明映射正确，故障在地址域不在数据。

- 另外：`boot_ctrl` 现在只接受 **PRG ≤ 512 KB、CHR ≤ 256 KB**（`loader_flags[10:8]` /
  `[13:11]` code ≤ 5）；卡带物理上有 480 KB CHR，但门槛没放宽，正版 NES 游戏没有超过这两档的。

### 快速迭代

```bash
openFPGALoader -c ch347f_jtag -b colorlight-i9+ build/game.bit   # ~9 s，只写 SRAM
```

只写 **SRAM**、实测 **~9 s**，而且**相当于一次复位**（改完 RTL 立刻能看）；写 SPI Flash 要约
**30 s**。掉电/重新上电就恢复 Flash 里那份位流。所以调试循环是：改 RTL → 综合 → SRAM 下载 →
`espkeys.sh` 点键 → `cap.sh` 看图。

### 调试编译开关

| 开关 | 作用 |
| --- | --- |
| `-DOSD_DBG` | 菜单 footer 换成 **5 位十六进制诊断**。菜单/运行状态下是按键向量 `{4'd0, btns, 4'd0}`（如 DOWN = `00200`）；加载失败后是 `{err_code, ld_bytes[7:0], file_size_kb[7:0]}`，第 1 位错误码：1 = file_error，2 = 流太短，3 = PRG/CHR 太大，4 = GameLoader 拒绝镜像，5 = 超时，后 4 位是已收字节数和文件 KiB 数的低字节 |
| `-DAUTO_LOAD` | 菜单出现 **3 s** 后自动确认第一条，整条 SD → FAT → GameLoader 链路**无需任何输入**即可跑通 |

用法 `make DEFS="-DRES_720P -DOSD_DBG"`；**正常发布位流这两个开关都不加**。

### 为什么菜单要显示文件大小

菜单右侧的尺寸列（右对齐 `NNN K`，来自 FAT 目录项的 32 位文件长度、KiB **向上取整**，超过
9999 KiB 饱和成 `9999K`）不是装饰：它就是为了**在加载之前**看出坏文件/异常大的文件 ——
空文件显示 `0K`，一个几十 MB 的 `.nes` 一眼就能认出来，不用先烧一次位流看黑屏。

## 文件

```
rtl/sdcard/sd_card_top.v   + sd_card_cmd.v / sd_card_sec_read_write.v / spi_master.v   (卖家例程，已适配)
rtl/sdcard/fat32.v         FAT32 只读 + MBR + 目录枚举 + 簇链读取（含菜单尺寸列的数据源）
rtl/osd/osd_text.v         + font.hex   菜单渲染（名称 + 右对齐尺寸列）
rtl/board/boot_ctrl.v      启动状态机（SD 初始化/扫描/菜单/加载/回退）
rtl/sdram/cart_sdram_wide.v  当前卡带映射：1024 KB 索引空间 / 1012 KB 可用区，1 字节占 1 个 32 位字
rtl/board/cart_sdram.v     旧的映射（806 KB 索引跨度 / 788 KB 可用区，SRAM 与 CHR-RAM 有 2 KB 别名 bug），保留作参考，不再例化
rtl/sdram/                 SDRAM 控制器（移植自上游 sdram_nes.v）+ 第二个 PLL
rtl/board/top.v            集成（u_cart = cart_sdram_wide）
sim/sdcard/                SD 卡 SPI 从机模型 + 自检 testbench
sim/fat32/                 合成 FAT32 镜像生成器 + 多布局自检 testbench
sim/osd/                   菜单渲染自检 + 渲染结果 PNG
sim/sdram/                 SDRAM 控制器 + 宽映射自检（tb_cart_wide.v，含 RV 通道延迟测定）
sim/integration/           SD → FAT32 → boot_ctrl → loader 端到端集成测试（复现看门狗 bug）
tools/cap.sh               采集卡抓帧（我用它自证上板效果）
tools/espkeys.sh           ESP32-S3 控制台按键注入（无人值守调试/回归）
mcu/esp32s3_usb_bridge/CONSOLE.md   espkeys.sh 的完整 UART 命令协议（命令集/时序/错误码）
```
