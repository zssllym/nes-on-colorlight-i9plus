# AGENTS.md — 在 Colorlight i9+ / XI050AB 上跑 NES（给下一个 AI agent）

> **读者**：一个能在这台机器上开 shell 的自治 agent。目标：复现构建、上板、改 RTL、无显示器验证、
> 跑回归。本文只写**实测过/能在仓库里核对到**的东西，命令都是可以直接粘的完整命令行。
> 事实基准日期：2026-11-26。数字的出处见文末 [§13](#13-本文事实来源与未核实项)。

---

## 0. 快速开始（TL;DR）

### 0.1 环境：所有工具都在同一个 devshell 里

```bash
cd /home/xu/project/fpga_hello && nix develop --command bash -c '<cmds>'
```

`<cmds>` 里再 `cd` 到本项目。**不要**在宿主机直接跑 `yosys`/`make`——工具链不在 PATH 上
（`make` 会先跑 `check-env` 并提示你进 devshell）。
`fpga_game/flake.nix` 与 `fpga_hello/flake.nix` **逐字节相同**，所以在项目里 `nix develop` 等价；
但仓库里所有文档/仿真 Makefile 都按 `fpga_hello` 这个路径写死了，跟着写最省事。

需要联网（拉 nix 包、下载 ROM）时先：`export https_proxy=http://127.0.0.1:7897`。

### 0.2 命令速查

```bash
# 下面每条里的 _X_ 都是这条前缀：
#   cd /home/xu/project/fpga_hello && nix develop --command bash -c 'cd /home/xu/project/fpga_game && _X_'

make                        # 综合+布线+位流 -> build/game.bit（3–8 min）
make ROM=/abs/path/game.nes # 换“兜底 ROM”（只影响内置 ROM，不影响 SD 卡加载）
make DEFS="-DRES_720P -DOSD_DBG"   # 调试版（默认 DEFS 就是 -DRES_720P）
make flash                  # 写 SPI flash（掉电保留，~30 s）
make program                # 只写 SRAM（掉电即失，等价一次复位）
make detect                 # 探针：应打印 idcode 0x362c093
make lint                   # verilator --lint-only + iverilog 语法
make sim                    # 全设计 Verilator 仿真 -> sim/full/frames/*.ppm
make sim-core               # vendored 内核 + 上游 SDRAM 模型 -> sim/frames/*.ppm
make env-info               # 工具版本 / 环境变量
make clean                  # 删 build/

# 不经过 make 的快速迭代下载（~9 s，SRAM）：
openFPGALoader -c ch347f_jtag -b colorlight-i9+ build/game.bit

# 无显示器看画面（采集卡 /dev/video2）
./tools/cap.sh                       # -> /tmp/fpga_cap.png，并打印“不同颜色数”
./tools/cap.sh /tmp/x.png 90         # 自定义输出 + burst 帧数

# 无人值守按键注入（ESP32-S3 控制台 /dev/ttyUSB0，115200）
./tools/espkeys.sh status            # 看 tx=（线上真实向量）
./tools/espkeys.sh press down
./tools/espkeys.sh press enter
./tools/espkeys.sh hid off           # 自动化时屏蔽人手输入

# 全量回归：31 个菜单项，~13 min，重写 tools/sweep-results.md
./tools/sweep_games.sh
```

### 0.3 写这份文档时板子的实际状态（可用来对比基线）

| 项 | 实测值 |
| --- | --- |
| JTAG | `make detect` → `found 1 devices`，`idcode 0x362c093`，`xc7a50t`，irlength 6 |
| 采集卡 | `/dev/video2`，1280x720，`./tools/cap.sh` → **10 种颜色**的 `NES SD LOADER` 菜单（首项 `1943_Z-1.NES 129K` 红色高亮，footer `UP/DOWN + ENTER`）。默认构图是 **768×672 画面居中、横纵都精确 3 倍、纯黑边框**（1280×720 里左右各 256 列、上下各 24 行是黑边），所以整帧色数就是菜单实际用到的 10 色 |
| 串口桥 | `/dev/ttyUSB0`（FT232R）回 `ACK: STATUS tx=0x000 src=0x000 synth=0x000 hid=on frames=<n> hist=...` |
| 设备节点 | CH347F = USB `1a86:55de`；ESP32-S3 控制台 = `0403:6001` → `/dev/ttyUSB0`；采集卡 = `/dev/video2` |
| 菜单规模 | SD 卡 `/roms/NES` 下 **31** 个 `.nes`（枚举上限 64，菜单一屏 16 项、可滚动） |

---

## 1. 这是什么项目

把 **Colorlight i9+ v6.1 核心板（Xilinx `XC7A50T-FGG484-1`）+ XI050AB 底板**做成一台 NES 主机，
**全开源流程、不装 Vivado**：

```
rtl/*.v/.sv ──sv2v──▶ Verilog-2005 ──yosys(synth_xilinx)──▶ nextpnr-xilinx ──fpga-as──▶ .bit ──openFPGALoader──▶ 板
```

- 内核从 **[NESTang](https://github.com/nand2mario/nestang)**（nand2mario，GPLv3）移植：`rtl/vendor/nestang/`
  的 CPU(T65)/PPU/APU/全部 mapper 原样保留；板级、存储、菜单、视频编码是重写的。
  这次移植是 **DeepSeek Harness (DSH) 智能体**做的（`README.md` 开头有说明），**全程没用过 Vivado**。
- 输出 **HDMI 1280×720p60**（可选 640×480p60）+ 内嵌音频；输入走 **ESP32-S3 UART 桥**
  （USB 键盘/手柄 → 4 字节串口帧），另有 SNES 手柄直连接口。
  **⚠️ 实测范围**：**USB 键盘**这条路径已在真板子上完整验证（含长按、游戏内操作、`espkeys` 注入）；
  **HDMI 音频**经实机试听确认有声音（采集卡抓帧不含音频，不是靠抓帧验证的）；
  **USB 手柄未验证**（切不到 DInput）、**SNES 手柄从未接实物**（只有 `tb_pad_input.v` 仿真）。
  别把后两项当成"已知可用"。
- 游戏放 SD 卡 `/roms/NES/*.nes`，**开机屏幕菜单选**，选中后载入 **SDRAM 卡带**（`rtl/sdram/cart_sdram_wide.v`，
  512 KB PRG + 480 KB CHR + 16 KB RAM）。位流里只有一份小 ROM 作兜底，**换游戏不用重新综合**。

### 1.1 数据流（读代码时按这条线走）

```
SD 卡 /roms/NES/*.nes ─SPI─▶ sd_card_top ─扇区─▶ fat32 ─字节流─▶ boot_ctrl(菜单/状态机) ─▶ GameLoader
                                                                                      │
兜底：roms/*.nes ─nes2hex─▶ game.hex ─▶ rom_feeder（编进 BRAM）───────────────────────┤
                                                                                      ▼
                                      cart_sdram_wide（SDRAM 卡带） ◀── NES 核（nes.v: T65+PPU+APU+mapper）
                                                                                      │
                                       256×240 帧缓存 + 缩放 ─▶ hdmi.sv ─▶ OSERDESE2 ─▶ OBUFDS(TMDS_33) ─▶ HDMI
```

### 1.2 目录地图（只列会碰到的）

```
Makefile                    综合/布线/位流/下载/仿真入口（默认 720p）
constr/i9plus_game.xdc      引脚 + 25 MHz 参考时钟（内部时钟由 nextpnr 从 PLL 反馈环推导，勿手写 create_clock）
rtl/board/clk_gen.v         PLLE2 闭环时钟（排查代价最大的一个问题在这里）
rtl/board/top.v             板级顶层（u_cart = cart_sdram_wide；nes_btn 映射；输入 OR）
rtl/board/boot_ctrl.v       启动状态机：SD init → FAT32 扫描 → 菜单 → 载入 → 放开内核（含 mapper 表、错误码）
rtl/board/rom_feeder.v      兜底内置 ROM
rtl/sdcard/                 卖家 SPI SD 驱动（已适配）+ 自研 FAT32 只读（MBR/superfloppy）
rtl/osd/osd_text.v + font.hex  屏幕菜单渲染
rtl/sdram/sdram_ctrl.v      M12L64322A 控制器（移植自上游 sdram_nes.v）
rtl/sdram/sdram_clkgen.v    第二个 PLL：clk_sdram = 3 × clk_nes = 64.9038 MHz
rtl/sdram/cart_sdram_wide.v 当前卡带映射（1 MB 索引，区段互不重叠，header 里有完整算术）
rtl/input/uart_btn.v        串口按键接收（帧格式/看门狗）；rtl/input/pad_input.v SNES 协议
rtl/video/nes2hdmi_out.sv   256×240 → 720p/480p + TMDS
rtl/vendor/nestang/         vendored 内核（GPLv3；改动必须留 // PORT PATCH:）
sim/{full,osd,fat32,sdcard,sdram,integration}/   各种仿真（见 §6）
tools/{cap,espkeys,sweep_games}.sh + nes2hex.py + rom_extra.py
mcu/esp32s3_usb_bridge/     ESP-S3 桥固件（CONSOLE.md = 按键注入协议）
mcu/pico_usb_bridge/        Pico 等效备选
ref/nestang/                上游 clone（对照用）；ref/vendor_bitstreams/ 卖家 Vivado 位流（对照实验用）
docs/                       深度文档（见 §12）
```

---

## 2. 工具链与环境

### 2.1 devshell 里的东西（`make env-info` 实测）

| 工具 | 版本 |
| --- | --- |
| yosys | `0.67+post (git sha1 v0.67)` |
| nextpnr-xilinx | `nextpnr-1.0.0`（`NEXTPNR_XILINX_DIR` 指向 nix store） |
| fpga-as | `fpga-as`（openXC7 的位流汇编器） |
| openFPGALoader | `v1.2.0`（flake 里 pin 了带 `ch347f_jtag` 的 master commit） |
| Verilator | `5.050` |
| iverilog | `13.0` |
| sv2v | `v0.0.13` |
| python3 | `3.12.13` |

devshell 还导出了 `PRJXRAY_DB_DIR`、`NEXTPNR_XILINX_DIR`（`make check-env` 会检查）。注意 `nix develop`
的 shellHook 打印的是上游 `fpga_hello` 的提示（`make → build/blinky.bit`）——**那是残留文本，本项目的产物是
`build/game.bit`**。

### 2.2 硬件与设备节点

| 东西 | 事实 |
| --- | --- |
| 板子 | Colorlight i9+ v6.1 核心板 + XI050AB 底板；`PART=xc7a50tfgg484-1`，`BOARD=colorlight-i9+` |
| 下载探针 | 底板**无板载下载器**，用外置 **CH347F**（USB `1a86:55de`）→ `CABLE=ch347f_jtag` |
| IDCODE | `0x0362C093`（`make detect` 打印 `0x362c093`；对不上先查排线/RJ45 排线是否插到底） |
| udev | `udev/99-openfpgaloader.rules`（含 `1a86:55de`）；NixOS 装法见文件头，否则非 root 拿不到探针 |
| ESP32-S3 桥控制台 | FT232R → `/dev/ttyUSB0`，115200 8N1（`tools/espkeys.sh` 用它注入按键、读日志） |
| HDMI 采集卡 | `/dev/video2`，1280x720 YUYV422（`tools/cap.sh` 用它抓帧） |
| 显示器 | ⚠ **这台 1080p PC 显示器不收本板的 HDMI**，但采集卡正常。见 §7.7 |

### 2.3 网络

```bash
export https_proxy=http://127.0.0.1:7897 http_proxy=http://127.0.0.1:7897
```

只在下 nix 包、拉 blargg 测试 ROM（`roms/official_only.nes` 等，`.gitignore` 里不发布）、或第一次
`cap.sh`（它内部 `nix shell nixpkgs#ffmpeg`）时需要。

---

## 3. 构建

### 3.1 常规构建

```bash
cd /home/xu/project/fpga_hello && \
  nix develop --command bash -c 'cd /home/xu/project/fpga_game && make'
```

- 产物：`build/game.bit`，**固定 2 192 115 字节**。成功时最后一行是 `built build/game.bit (2192115 bytes)`。
- 时间预算 **约 4 分钟**（最近一次完整构建的产物时间戳 `game.sv2v.v` 23:15:43 → `yosys.log` 23:17:10 →
  `game.bit` 23:19:28，即 sv2v + yosys ~1.5 min、nextpnr 与 `fpga-as` 合计 ~2.3 min）。
  不同机器/负载下波动较大，**按 3–8 min 预算**；首次构建多 ~30 s 生成 chipdb，之后缓存在 `build/chipdb/`。
- **期望看到的“无害噪声”**：`sv2v` 会打印
  `rtl/vendor/nestang/mappers/JYCompany.sv:201:35: Warning: Number literal 2'b011 exceeds 2 bits`（上游笔误，
  有意保留）；yosys 会打印一堆 `Warning: Yosys has only limited support for tri-state logic`（`cart.sv` 的
  mapper inout 总线，正常）。

### 3.2 目标清单（`Makefile`）

| 目标 | 作用 | 关键观察点 |
| --- | --- | --- |
| `make` | 全流程 → `build/game.bit` | 末尾 `built build/game.bit (…)` |
| `make ROM=path/to.nes` | 换编进位流的**兜底** ROM（走 `tools/nes2hex.py`） | 生成 `build/rom/{game.hex,rom_config.vh}` |
| `make rom` | 只生成 ROM 镜像 | 同上 |
| `make program` | `openFPGALoader --freq 15000000` 写 SRAM（volatile） | 掉电回 flash 里的位流 |
| `make flash` | 写 SPI flash（`-f --unprotect-flash --verify`），掉电保留 | ~30 s |
| `make detect` | 探针 + IDCODE | `found 1 devices` / `idcode 0x362c093` |
| `make lint` | verilator lint 全树 + iverilog 语法（板级/输入/视频） | 结尾打印 `lint OK` |
| `make sim` / `make sim-core` | 见 §6 | — |
| `make env-info` | 版本/环境 | — |
| `make clean` | 删 `build/` | 会连 chipdb 一起删（下次多 30 s） |
| `make help` | 目标一览 | — |

⚠ `make flash` **不要**再额外传 `--write-flash`：openFPGALoader 1.2 把三种模式视为互斥，
多传一个直接报 `Error: --write-flash, --write-sram and --dump-flash are mutually exclusive`。

### 3.3 编译开关（`make DEFS="…"`）

| 开关 | 作用 |
| --- | --- |
| `-DRES_720P` | 1280×720p60（**默认**，硬件已验证）；`make DEFS=` 则 640×480p60 |
| `-DHDMI_DVI_ONLY` | 纯 DVI 信令（去 infoframe/音频），兼容性最强 |
| `-DCLK_SELFTEST` | `led[0]/led[1]` 换成两个 1 Hz 闪灯（25 MHz 参考 vs `clk_nes`），用来抓时钟问题 |
| `-DOSD_DBG` | 菜单 footer 变成 **5 位十六进制**诊断（运行/菜单态是按键向量；失败后是 `{err_code, bytes, size_kb}`） |
| `-DAUTO_LOAD` | 菜单出现 **3 s** 后自动确认第 0 项（`auto_ms > 16'd3000`），无输入跑通整条链路 |
| `-DDBG_TRACE` | 配 `-DOSD_DBG` 用：footer 变 4 页轮播“示波器”（分支/耗时、file_sel/count/fat 状态、SD FSM、err_code+字节数） |
| `-DFULL224` | 回退到旧的 224 行构图：跳过顶部 8 行、720/224 = 3.214× 分数垂直缩放（横条纹会回来） |
| `-DFILL960` | 回退到旧的 960 宽窗口（x=160..1119，4:3 pillarbox，水平 3.75× 非整数） |

**发布位流 = 只加 `-DRES_720P`（即默认 `make`），其余开关一个都不加。** 每次说“我烧的是哪版”时，把
`make DEFS` 的内容写出来。（`-DOSD_FLAGS_DUMP` 曾经有过，已从 `boot_ctrl.v` 删除，别再用。）

⚠ **改 `DEFS` 不会触发重建**：`build/game.sv2v.v` 只依赖源文件和 `build/rom/`，`DEFS` 只出现在
sv2v 的命令行里（`make` 的依赖图里没有它）。所以有效做法是

```bash
rm -f build/game.sv2v.v        # 或者 make clean（会连 chipdb 一起删）
make DEFS="-DRES_720P -DOSD_DBG"
```

否则 `make DEFS=…` 直接判 `up to date`、什么都不做：拿到的还是上一次的位流。
自检：`make -n DEFS="-DRES_720P -DOSD_DBG"` 的输出里**应该出现 `sv2v` 那一步**，没出现就是没生效。

### 3.4 产物与日志怎么读

| 文件 | 用途 |
| --- | --- |
| `build/game.bit` | 位流（2 192 115 B）。**构建途中不可信**：要么还是上次的旧文件，要么是 `fpga-as` 正在写的半成品；失败时被 `.DELETE_ON_ERROR` 删掉。判完成看 `make` 最后那行 + `md5sum build/game.bit` |
| `build/game.pnr.log` | nextpnr 报告：`Device utilisation`、`Max frequency for clock …` —— 资源/时序只认这里 |
| `build/yosys.log` | 综合日志（`read_verilog` 的 tri-state 警告都在这） |
| `build/sv2v.log` / `build/game.sv2v.v` | SV→Verilog-2005 的警告和产物（`tri0/tri1` 已 sed 成 `tri`） |
| `build/game.fasm` | 布线后的 fasm（`PULLTYPE` / `DRIVE.I_FIXED` 这类位流级事实在这里核对） |
| `build/rom/` | `game.hex` + `rom_config.vh` + `rom_info.json` |

**release 构建实测数字**（`build/game.pnr.log`，当前 release 构建 = 768×672 构图那次，commit `338f67c`；
与 `README.md` 的“资源与时序”一节一致）：

```
SLICE_LUTX  15625/32600  47%      SLICE_FFX  6799/65200  10%     CARRY4      694/8150  (8%)
RAMB36E1    6/75 (8%)               RAMB18E1   69/150 (46%)      OSERDESE2   8/250
PLLE2_ADV   2/5 (40%)               DSP48E1    11/120 (9%)
clk_pixel   84.19 MHz (要求 75.00)  clk_nes    47.96 MHz (要求 21.63)  clk_sdram 164.53 MHz (要求 64.91)
```

三个时钟全部 PASS。README 里的数字已与此处一致（本轮统一过；`docs/porting-notes.md` 4.4 里的
LUT 15755 / `clk_pixel` 90.12 MHz 是三缓冲落地那次构建的历史数字，留着作对比）。
以你自己 `build/game.pnr.log` 的**最后一次** `Max frequency for clock …` 报告为准（日志里有多份，
nextpnr 每轮迭代打一次，取最后出现的三条）。

---

## 4. 下载到板子

### 4.1 三种方式

```bash
# 1) SRAM（调试默认）：~9 s，写完等于一次复位 —— 改完 RTL 立刻能看；掉电/重新上电回 flash 里那份
openFPGALoader -c ch347f_jtag -b colorlight-i9+ build/game.bit
#    等价：make program（只是多带 --freq 15000000）

# 2) SPI flash（持久）：~30 s，--verify
make flash

# 3) 只探链
make detect
```

`CABLE=` 支持 `ch347f_jtag`（本板在用）/ `ch347_jtag` / `dirtyJtag` / `cmsisdap` / `ft2232`；
`OPENFPGALOADER=`、`BOARD=`、`FLASH_OPTS=` 都可以覆盖。

### 4.2 SRAM / flash 的关系（调试时最容易搞混）

- flash 里存的和你刚 SRAM 载入的**可能是两份不同的位流**，而 FPGA 无法读回“当前跑的是哪份”。
  所以：**每次上板都记下 `make DEFS` 和 `md5sum build/game.bit`**；`tools/sweep-results.md` 也按 md5 记录
  它测的是哪份。
- 想回到“已知好”的状态：重新 `make flash` + SRAM 载同一份（或直接断电重启）。
- 下载完头几秒 HDMI 是黑的（接收端要锁信号），**必须等**——这就是 `cap.sh` 抓 burst 的原因。

---

## 5. 无显示器验证

这台机器**有 HDMI 采集卡 + ESP32-S3 按键注入**，所以整条链路可以全自动验证，不需要人、不需要显示器。

### 5.1 抓帧：`./tools/cap.sh [out.png] [frames]`

```bash
./tools/cap.sh                      # 最后 150 帧里的最后一帧 -> /tmp/fpga_cap.png
./tools/cap.sh /tmp/x.png 90        # 自定义路径 + burst 长度
DEV=/dev/video2 SIZE=1280x720 ./tools/cap.sh
```

输出形如 `captured 1280x720 -> /tmp/fpga_cap.png  distinct colours: 10`（菜单；纯黑/无信号是 1，脚本会标
`(BLANK!)`）。

**怎么判读“不同颜色数”**（`cap.sh` 打印的是**整帧** 1280×720 的 distinct colours）：

- **≤2 → 一定黑**（脚本会标 `(BLANK!)`）。位流刚下载完的头几秒也必然是这个值，所以要抓 burst、取最后一帧。
- 整帧色数只用来回答“**有没有信号**”，**不再用来判有没有画面**。默认构图（768×672，横纵精确 3 倍，
  纯黑边框，`BORDER_RGB = 24'h000000`）下边框与画面里的黑是同一个颜色，所以整帧色数 = 画面用到的颜色数；
  菜单是 **10 色**，而真实的 2–3 色测试 ROM（sweep 的 entry 11/29/30）只有 **3 色**——和“黑屏”同数量级，
  用色数区分不了。
- 判“有没有画面”看的是**画面窗口内**的非黑像素数：窗口 `x ∈ [256, 1024)`、`y ∈ [24, 696)`（= 768×672，
  左右各 256 列、上下各 24 行边框不算）。`tools/sweep_games.sh` 现在的规则是
  **窗口内非黑像素 < 256（占 516096 像素的 0.05 %）⇒ `black`**，否则再靠“菜单 OCR 是否命中”区分
  `error screen` / `back at menu` / `stuck loading`，都不命中就是 `picture`。
  为什么是 256：真正空画面实测是 **0** 个非黑像素（entry 17，且 31 张抓图的边框区域全部恰好 0）；
  最小的真实画面是 **621**（entry 29/30），256 还不到一个 8×8 图块放大 3 倍后的面积（24×24 = 576），
  所以“画面里只要有一个图块的内容”就一定能过。判黑**不能**再用整帧色数：`≤4 色 ⇒ black` 在旧灰边框
  （`24'h303030`）时代能用，只是碰巧因为灰边框自己也算 2 个颜色；边框改黑后那 3 个测试 ROM 只剩 3 色，
  就被误判成 `black` 了（这就是 338f67c 之后第一轮 sweep 报 26/1/4 的原因）。
- `tools/sweep-results.md` 的表里同时保留“整帧色数”和“窗口非黑像素数”两列：前者只作横向对比，
  后者才是判定依据。

### 5.2 按键注入：`./tools/espkeys.sh`

PC 通过 ESP32-S3 的**控制台串口**（`/dev/ttyUSB0`，115200）发一行 ASCII，固件回一行 `ACK: …`。
脚本等到 ACK 才返回 0，所以命令可以逐条串起来。

```bash
./tools/espkeys.sh ping                 # -> ACK: PONG
./tools/espkeys.sh status               # -> ACK: STATUS tx=0x000 src=0x000 synth=0x000 hid=on frames=… hist=…
./tools/espkeys.sh hid off              # 屏蔽人手（HID）输入，保证自动化确定性
./tools/espkeys.sh press down           # 一次菜单下移（默认 150 ms）
./tools/espkeys.sh press enter 200      # enter = start 的别名
./tools/espkeys.sh seq down down enter  # 连按
./tools/espkeys.sh btn 020              # 按住 12 位向量（020 = DOWN）直到改变
./tools/espkeys.sh clear                # 全松
```

- `status` 里的 **`tx=` 是真正发到线上的向量**（已经过固件的轻点补帧处理）。证明“按住生效”的正确方法：
  按住某个方向不放，反复 `status`，`tx=` 必须一直是同一个非零值；松手才回 `0x000`。
- 按键位序（与 `pad_input.v`/`uart_btn.v` 完全一致，高有效）：
  `[0]B [1]Y [2]SELECT [3]START [4]UP [5]DOWN [6]LEFT [7]RIGHT [8]A [9]X [10]L [11]R`。
- 菜单只认 **UP/DOWN/START/SELECT/A**。`boot_ctrl` 的自动重复是 **400 ms 后每 120 ms 一步**
  （`OD_DELAY_MS`/`OD_REPEAT_MS`），所以单步请用 `press`，长按会连跳。
- 串口被别的东西（`idf.py monitor`、`screen`）打开时会抢字节，先关掉。
- 协议全文：`mcu/esp32s3_usb_bridge/CONSOLE.md`。

### 5.3 全量回归：`./tools/sweep_games.sh`

对**每个**菜单项：SRAM 重载位流（= 复位）→ OCR 等菜单出现 → 逐格 Down 并用 OCR 核对高亮项 →
Enter → 等 6 s → 抓帧 → 判 `picture` / `black` / `error screen` / `back-at-menu` / `loading`。
结果写进 **`tools/sweep-results.md`**（同时留 `/tmp/sweep.md` 和逐项截图在 `/tmp/sweep/`）。

```bash
./tools/sweep_games.sh                 # 全量（31 项，2026-11-26 实测 12 min 35 s）
./tools/sweep_games.sh --discover      # 只枚举菜单，不跑游戏（快速确认卡/菜单）
./tools/sweep_games.sh --from 4 --to 4 # 单项
./tools/sweep_games.sh --wait 8        # 启动慢的游戏加等待
./tools/sweep_games.sh --no-reset      # 不重载位流（快，但状态可能残留）
```

前置条件：`build/game.bit` 是 release 位流、ESP32-S3 桥在应答、采集卡在 `/dev/video2`。
**只写 SRAM，不动 flash**，所以随时断电都能回到 flash 里那份。

当前记录（详见 `tools/sweep-results.md`；该表按当次构建的位流 md5 记录，openXC7 流程不是逐位可复现的，md5 会随构建时间戳变化）：
**31 项 → 29 出画面 / 1 错误页（entry 10，mapper 23 VRC2/4 未启用）/ 1 黑屏（entry 17，mapper 19 N163）**，
12 min 35 s，位流 md5 `f6683459bb6e842556a7a5ed6f829dda`。判 `black` 看的是窗口非黑像素数，表里同时列了
每项的整帧色数和窗口非黑像素数；entry 11/29/30 分别是 3 色/1386、3 色/621、3 色/621，全是 `picture`。

### 5.4 LED 与串口日志（一眼定位到哪一层）

| LED / 信号 | 含义 |
| --- | --- |
| `led[0]`（N14） | ~1 Hz 心跳 = 设计在跑（低电平点亮） |
| `led[1]`（P15） | **PLL LOCKED** —— 所有 NES/视频时钟都从它派生，出问题先看这个 |
| `led[2]`（P16） | 卡带镜像装载完成 |
| `led[3]`（R16） | 装载错误（iNES 头无效/镜像截断/mapper 不支持） |
| `eth_led[0]`（U7） | 亮 = 串口桥已连上（收到有效按键帧，`link_ok=1`） |
| `eth_led[1]`（U6） | `pad_ok=1`。⚠ 不接 SNES 手柄时 `pad_data` 上拉成全 1，帧看起来仍然有效 → **没插手柄也可能亮**，不能用它判断是否接了手柄 |

ESP32-S3 日志：`stty -F /dev/ttyUSB0 115200 raw -echo; cat /dev/ttyUSB0`，每 2 s 一行
`I (…) bridge: link up, buttons=0x…, synth=0x…, hid=on, usb_devices=2`。

---

## 6. 仿真（不需要硬件）

**全部必须跑在同一个 devshell 里**（iverilog 13 / Verilator 5.050 / python3.12 都在里面）。

| 目录 | 引擎 | 测什么 | 入口 |
| --- | --- | --- | --- |
| `sim/full` | **Verilator** | 真实 `top` 全层级（SD/FAT32/菜单 + SDRAM 卡带 + 视频），出 PPM 帧 | `make -C sim/full run` |
| `sim`（= `sim-core`） | **Verilator** | vendored 内核 + 上游 `sdram_sim.v`，CPU/PPU/mapper 回归（可跑大 ROM） | `make -C sim run` |
| `sim/sdcard` | **iverilog** | SD SPI 从机模型 + 驱动自检 | `make -C sim/sdcard` |
| `sim/fat32` | **iverilog** | 合成 FAT32 镜像（MBR / superfloppy）+ 目录枚举 + 流校验 | `make -C sim/fat32 test` |
| `sim/osd` | **iverilog** | 菜单渲染（截图 PNG） | `bash sim/osd/run.sh` |
| `sim/sdram` | **iverilog** | SDRAM 控制器 + 1 MB 卡带映射（**没有 Makefile**，用 README 里的 iverilog 行） | 见下 |
| `sim/integration` | **iverilog** | SD → FAT32 → boot_ctrl → loader 端到端（3.1 s 看门狗 bug 就是这里抓到的） | `make -C sim/integration run` / `sweep` |
| `sim/tear` + `sim/tearfix` | **iverilog** / **Verilator** | 帧缓存撕裂：`sim/tear` 是独立协议模型（单/双/三 bank 对比，一轮 ~4 min），`sim/tearfix` 是 DUT 级 bench（真实 `nes2hdmi_out` + 真实 HDMI 光栅，源帧号写进像素） | `make -C sim/tear` / `make -C sim/tearfix verify` |

### 6.1 期望输出

```bash
make -C sim/full run                  # 需要先 make（或 make rom）生成 build/rom/rom_config.vh
#   -> sim/full/frames/frame_0000.ppm …（默认 640x480；加 DEFS=-DRES_720P 是 1280x720）
#   结尾应出现：PASS: CEA-861 640x480 raster, 8 frames captured
#   以及 "max cx / cy    : 799 / 524  (want 799 / 524)" 这类光栅自检

make -C sim run                       # 默认 ROM = roms/official_only.nes（blargg instr_test-v5）
#   -> sim/frames/frame_NNNN.ppm（256x240）+ 每帧 fnv1a 校验和

make -C sim/sdcard                    # ~12 s，期望：RESULT: PASS   (49 checks, 0 failures)
make -C sim/sdcard verbose            # 打印每一条 SPI 命令
make -C sim/fat32 test                # 期望：RESULT: PASS (all checks passed)；make -C sim/fat32 image 重建镜像
bash sim/osd/run.sh                   # 66 项检查，期望 ALL CHECKS PASSED，另出 out_menu.png / out_error.png
```

`sim/sdram`（无 Makefile，命令抄自 `sim/sdram/README.md`）：

```bash
cd /home/xu/project/fpga_hello && nix develop --command bash -c '
  cd /home/xu/project/fpga_game/sim/sdram &&
  iverilog -g2005 -DSIMULATION -o tb_sdram.out \
      tb_sdram.v sdram_model.v sdram_ref_sim.v \
      ../../rtl/sdram/sdram_ctrl.v ../../rtl/sdram/sdram_clkgen.v &&
  ./tb_sdram.out'
# 仓库记录：tb_cart_wide 期望 "PASS : 407 checks, 0 failures"（读最后两行）
```

`sim/integration`：

```bash
make -C sim/integration sweep         # 默认目标：6 种触发方式并排对比（内部调 run.sh），log/ 里有逐项日志
make -C sim/integration run           # 单跑；默认 MODE=0 TRIGGER_MS=4000 = 复现 bug 的那个 FAIL 用例
make -C sim/integration run MODE=1 TRIGGER_MS=3001   # AUTO_LOAD 等价（PASS）
make -C sim/integration run MODE=2                  # 菜单出现前就按住 START（PASS）
make -C sim/integration fixprobe      # fat32 + 看门狗修复，跑 4000 ms 用例 -> PASS
make -C sim/integration acceptprobe   # “在 S_IDLE 接受 read_start 时清 wtimer”那一版
make -C sim/integration wave          # 出 tb_integration.vcd
```

`sim/integration/run.sh` 会用真实 21.635 MHz 逐时钟跑菜单停留，**3–4 s 的用例每个约 10 min 墙钟**（并行跑）。
仓库记录的关键结论：菜单出现后 **3102 ms 触发 → PASS**、**3103 ms → FAIL（err_code 1，0 字节）**，
这就是 `fat32.v` 扇区看门狗在 `S_IDLE` 里空转的问题（已修）。

### 6.2 仿真陷阱

- **`sim/integration` 默认编的是冻结快照 `sim/integration/rtl_snapshot/`**（2026-11-26 06:16 从 `rtl/`
  拷的 `sd_card_top.v / fat32.v / boot_ctrl.v` 等），**不是活树**。所以改完 `rtl/sdcard/fat32.v` 再跑
  `make -C sim/integration sweep`，测的还是旧代码。要测活树：
  `make -C sim/integration sweep RTL_SD=../../rtl/sdcard RTL_BOARD=../../rtl/board`
  （`rtl_snapshot/README.txt` 有说明和 `SHA256SUMS`）。
- `sim/full` 需要 `build/rom/rom_config.vh`（Makefile 里**没有**生成规则）：干净树上先 `make` 或 `make rom`，
  否则直接报 `No rule to make target …/rom_config.vh`。运行时 cwd 必须是项目根（`$readmemh` 路径）。
- `sim/full` 的 `DEFS` **不参与**重建判断：改了 `DEFS=-DRES_720P` 后要先 `make -C sim/full clean build`
  （或 `rm -rf build/simfull`），否则还在跑旧的 480p 二进制。
- `sim`（内核）把 ROM 路径/大小编译进二进制，改 `ROM=` 会通过 `sim/.build_config` 触发重建。
- iverilog 的 bench 用 `-g2005`/`-g2012`；**T65 用了 SV package，iverilog 编不了全树**——全树只能用
  Verilator（这就是 `make lint` 里 verilator 在前、iverilog 只编 `rtl/input/pad_input.v` 的原因）。
- 退出码不一定有意义（多数 bench 用 `$finish`），**读最后两行**的 `PASS/FAIL`。

---

## 7. 硬件/工具链陷阱（按踩过的代价排序）

### 7.1 ⚠ PLL 必须闭环反馈，且反馈 BUFG 不能挂逻辑

`PLLE2_ADV` 的 `CLKFBOUT` 必须经一个 **BUFG** 接回 `CLKFBIN`（见 `rtl/board/clk_gen.v`）。漏掉时：
PLL 不锁，VCO 自由振荡，`clk_nes` ≈ **0.9 MHz**（LED 心跳 4–5 s 一次），HDMI 无信号；而 nextpnr 因为
拿不到 VCO 频率，把所有派生时钟按 **12 MHz 默认值**分析，**时序报告“全 PASS”是假的**。

- 用 `PLLE2_ADV`/`MMCME2_ADV`（BASE 版本不暴露 `CLKFBIN`）。
- 反馈那个 BUFG **只喂 `CLKFBIN`**，不要挂逻辑（nextpnr 会按 VCO 1125 MHz 约束它，挂逻辑必“时序失败”）。
- 想量 25 MHz 参考就另起一个 BUFG（`clk25_g`）。
- 快速自检：`make DEFS="-DRES_720P -DCLK_SELFTEST"`，`led[0]`（25 MHz）与 `led[1]`（`clk_nes`）两个 1 Hz 闪灯应同步。

### 7.2 ⚠ nextpnr-xilinx 静默忽略 XDC 的 `PULLUP`，必须在 fasm 后处理里改

`constr/i9plus_game.xdc` 里写了 `set_property PULLUP TRUE`，**但生成的 fasm 里是 `PULLTYPE.NONE`**。
`Makefile` 在布线后用 `sed` 强改 `LIOB33_X0Y23.IOB_Y0.PULLTYPE.PULLUP`（pad_data = Y18）。
不这么做的后果：不接 SNES 手柄时 `pad_data` 悬空 → 噪声被 `pad_input.v` 解成**幻影按键**（方向键“按了没反应”
的经典症状，因为反方向同时成立）。

- 现状（核对 `build/game.fasm`）：**整个位流只有一行 `PULLTYPE.PULLUP`，就是 pad_data 那行**。
- XDC 里 `sd_miso`（V7）也写了 `PULLUP TRUE`，但 Makefile 的后处理**没有**覆盖它（fasm 里 V7 所在 IOB 仍是
  `PULLTYPE.NONE`）。如果遇到“无卡时 MISO 噪声 / 误枚举”，需要把同一条 `sed` 扩展到 MISO 的 tile——
  **别相信 XDC 的 `PULLUP` 会生效**。
- 另有一层保险：`top.v` 里 `btns = (btns_pad & {12{pad_ok}}) | btns_uart`，没手柄时屏蔽该路。

### 7.3 ⚠ HDMI TMDS 的写法

`OBUFDS` 用 **`TMDS_33`** + `DRIVE.I_FIXED`（fasm 里是 `TMDS_33.DRIVE.I_FIXED` / `TMDS_33.OUT`），
**不要**置 tile 级 `OUT_DIFF`（置了会关掉驱动级；我们的位流里 `OUT_DIFF` 出现次数为 0，和 Vivado 一致）。
串行化用 `OSERDESE2` master+slave（10:1 DDR），`clk5x = 5 × clk_pixel` 必须严格成立。

### 7.4 ⚠ ESP32-S3 的“USB”口在 host 模式下不供 VBUS

插键盘连灯都不亮、日志 `link --`、`usb_devices=1`。解决：用**自带供电的 USB Hub**（upstream 接 ESP32，
键鼠接 Hub），或自己把 5 V 引到 USB-A 母座 VBUS，或改固件的 `VBUS_EN_GPIO`。详见 `docs/input-bridge.md`。

### 7.5 ⚠ SDRAM 的 `DQM[3:0]` / `CS#` / `CKE` 在底板上是硬接的

`DQM[3:0]` 接 GND → **字节掩码用不了**，任何写都是整 32 位字。所以卡带按
**“一个逻辑字节占一个 32 位字”**（控制器地址 = `idx*4`，低两位恒 0 = 永远 lane 0）。再加上 `CS#`/`CKE`
恒有效，控制器这两根输出直接悬空。于是 **NES 只能看到 2 个 bank × 2048 行 × 256 列 = 1 MB**
（8 MB 颗粒只用 1 MB）。完整算术见 `rtl/sdram/cart_sdram_wide.v` 头和 `docs/sd-card.md`。

另外 SDRAM 需要 ~200 µs 上电初始化，`top.v` 把 `sdram_init_busy` 与进 `boot_ctrl` 的复位，
**否则最早的写入会静默丢失**。

### 7.6 ⚠ 工具链：sv2v 是必需的一步，`tri0/tri1` 必须降级，`tribuf` 必须在 `opt` 之前

| 现象 | 原因 | 已实现的解法（`Makefile`） |
| --- | --- | --- |
| `T65_ALU.v syntax error` | T65 用了 SV `package` + `import t65::*`，yosys 自己的 `-sv` 解析不了 | **全树先过 `sv2v`**，再 `read_verilog` |
| `tri0 … syntax error` | yosys 0.67 **根本没有 `tri0`/`tri1` 网类型** | seds `\btri[01]\b` → `tri` |
| `Y port signal already driven` | `cart.sv` 用一堆 mapper 的 `inout` + `22'hz` 拼同一根总线 | yosys 里 `proc; tribuf -logic; opt; …` —— **`tribuf -logic` 必须在 `opt` 之前** |
| `unexpected TOK_REAL` | hdl-util/hdmi 用 `real'(…)` | `hdmi.sv` 等已改 `real` → `int`（带 `PORT PATCH`） |

改综合脚本时别动这条顺序；`build/sv2v.log`、`build/yosys.log` 里那堆警告是**预期**的。

### 7.7 ⚠ 这台显示器不收本板 HDMI（不是你的 RTL 坏了）

对照实验：烧卖家自己用 Vivado 编的位流 `ref/vendor_bitstreams/hdmi_tx_top.bit`，**同一台显示器同样不亮**，
采集卡正常。**所以：黑屏第一时间用 `cap.sh` 判，不要先怀疑视频通路。** 想上显示器就换一台/用采集卡 loop-out。

### 7.8 其它会浪费时间的小坑

- `make flash` 别叠加 `--write-flash`（见 §3.2）。
- `build/game.bit` 在构建过程中**不是可靠信号**（旧文件或半成品），失败会被删；看 make 最后一行。
- `make clean` 会删 chipdb，下次构建多 ~30 s；只想重跑布线不必 clean。
- XDC 里**只**约束了 25 MHz 外部时钟；内部 PLL 时钟由 nextpnr 从反馈环推导，**手写 `create_clock` 会冲突**。
- `nix develop` 的 shellHook 打印的是 `fpga_hello` 的旧提示（`build/blinky.bit`），不是本项目的产物名。
- 采集卡第一次抓帧可能要 `nix shell nixpkgs#ffmpeg`（需要网络/代理）。
- `tools/espkeys.sh` 用 `stty … clocal -hupcl`：**故意**不让串口碰 DTR/RTS，否则会复位 ESP32。
- FAT32 只认 **FAT32**（MBR 分区表或 superfloppy 两种布局）；**GPT / exFAT / FAT12/16 一律拒绝**。
  文件名只支持 **8.3 短名**（长名条目被跳过），`~` 没有字形（渲染成 `-`）。
- 目录必须是 `/roms/NES`（按 `ROMS`→`NES` 两级匹配），枚举上限 **64** 个文件。

### 7.9 ⚠ 画面出现横向撕裂带状条纹（帧缓存单缓冲）

现象：一条横贯画面的接缝/色带，静止区域看不出来，**一有运动就出现**（典型描述是“人物移动时出现横带”），
位置还会自己慢慢移动。这是视频通路只有一块 256×240 帧缓存造成的：PPU 在 `clk_nes`（源 60.539 Hz）写、
输出光栅在 `clk_pixel`（60.606 Hz）读，两侧没有帧同步，相位每 **~14.9 s** 漂完一帧，所以几乎每个
显示帧都含相邻两个源帧的内容。

和“显示器/采集卡缩放器伪影、场景自己的直边”怎么区分：**旧设计的接缝会匀速平移**，速率是每 14.9 s
扫过一个完整源帧，即约 **16 源行/秒**；场景自己的接缝（滚动背景、画面里的直边）和缩放器的固定横线
不按这个速度走，噪声则逐帧乱跳。做法：`./tools/cap_burst.sh /tmp/burst 24 5` 抓 ~5 s 的时间序列
（内部 `nix shell nixpkgs#ffmpeg`，第一次要联网/代理），再 `python3 tools/tear_check.py /tmp/burst`
（需要 numpy + Pillow，退出码 0 = 没有连贯撕裂、1 = 有）判“接缝行是否逐帧连贯漂移”——连贯漂移 →
帧缓存撕裂；不连贯/不动/随机 → 不是。注意采集卡若按源帧对齐逐帧比对，常常**看不出**这个缺陷，
别拿它当否定证据。

现状：`af3b5d9` 已改成三缓冲（`NBANKS=3`，整块发布 + 读侧只在 `cy == 0` 切换），原理、代价、
“为什么双 bank 不行”都在 [docs/porting-notes.md](docs/porting-notes.md) 4.4。证据是 `sim/tearfix/`
（真实 DUT + 真实 HDMI 光栅，源帧号写进每个像素）和 `sim/tear/`（独立协议模型）；
硬件侧结论性前后对比用的是**菜单重绘**场景（单缓冲 4/114 帧出现「两行同时高亮」，三缓冲 0/105），
见 `docs/images/tear-ab.png` —— 游戏画面上的撕裂幅度太小（约 1 像素/帧运动），逐行差分判不出来。回归入口
`make -C sim/tearfix verify`。如果**三缓冲位流上**仍看到连贯漂移的接缝，先怀疑判定脚本/场景，
再核对 `rtl/video/nes2hdmi_out.sv` 的 bank 协议有没有被改坏（`-DTB_NBANKS=2` 能复现旧缺陷，
可用来确认 bench 还有效）。

### 7.10 视频构图：默认 768×672、横纵精确 3 倍、纯黑边框

默认位流（`338f67c` 起）的画面是 **768×672 居中**放在 1280×720 里：源 256 列 × 3 = 768 列
（`XSTART=256`、`XSTOP=1024`），224 条真实扫描线 × 3 = 672 行（第 0..7 与 232..239 源行的 overscan
在扫描时被涂成边框色），**两个方向都是精确 3 倍**，没有分数相位；边框统一为
`BORDER_RGB = 24'h000000`（原来是 `24'h303030` 深灰）。这样像素是方的（PAR 1:1），画面宽高比
768/672 = **8:7**，正是 nesdev 推出的 NES 像素比；代价是左右各 256 列、上下各 24 行不显示内容。
为什么这么选（而不是 4:3 的 960 宽、或垂直 3.214× 铺满）见 [docs/scaling-survey.md](docs/scaling-survey.md)
的「落地结果」一节：整数 + 留边是所有同类项目（MiSTer/Nt mini）共同接受的取舍，分数缩放才是
竖滚横条纹的来源。

回退开关（只在需要对比旧行为时用，**发布位流不带**）：`-DFILL960` 回到 960 宽 / 4:3 / 水平 3.75×；
`-DFULL224` 回到 224 行 / 垂直 3.214×。两者都不影响 bank 协议与菜单地址。

⚠ 判“画面是不是黑的”时不要看整帧色数（黑边框和画面里的黑同色），要看画面窗口内的非黑像素数，
规则见 §5.1。

---

## 8. 不可破坏的不变量

改任何 RTL 之前先读这一节；这些是跨模块契约，破了不报错，只会“莫名其妙不工作”。

### 8.1 UART 按键帧（`rtl/input/uart_btn.v`，MCU 侧 `mcu/esp32s3_usb_bridge`）

```
byte0 = 0xA5
byte1 = btns[7:0]
byte2 = {4'b0, btns[11:8]}
byte3 = byte1 ^ byte2 ^ 0x5A
```

- 115200 8N1，**≈62.8 Hz** 重发（固件 `RESEND_MS=16`，实测周期 15.9–16.1 ms）。
- 位序（高有效，1 = 按下）：`[0]B [1]Y [2]SELECT [3]START [4]UP [5]DOWN [6]LEFT [7]RIGHT [8]A [9]X [10]L [11]R`。
- FPGA 侧：分数累加器波特率、中点采样、校验和、stop 位必须为高、帧头自动重同步、
  **250 ms 无有效帧 → 全松 + `link_ok=0`**（`LINK_TIMEOUT_MS`）。
- 自检（不碰硬件、只写 /tmp）：`cd rtl/input && iverilog -g2012 -o /tmp/tb tb_uart_btn.v uart_btn.v && vvp /tmp/tb`
  → `TEST PASSED: all 7 uart_btn checks passed`。

### 8.2 NES 手柄映射（`rtl/board/top.v` 的 `nes_btn`）

```verilog
wire [7:0] nes_btn = { btns[7], btns[6], btns[5], btns[4], btns[3], btns[2],
                       btns[0] | btns[1],   // B（Y 也算 B，SNES 上两个键挨着）
                       btns[8] };           // A
```

即 NES 串行字节 **LSB = A，然后 B、Select、Start、Up、Down、Left、Right（MSB）**——
这正是 `$4016` 的移位顺序。SNES **A → NES A**，SNES **B 或 Y → NES B**，其余直通。
`joypad_bits2` 在同一个 strobe 上被重装成 `8'h00`（无 2P 手柄时 `$4017` 不能读成“全按下”）。

### 8.3 卡带映射与两端口时延契约（`rtl/sdram/cart_sdram_wide.v`）

- 区段必须**互不重叠**，基址都是前面所有区大小之和，最高到 `0x100000 = 2^20`：
  PRG `0x00000`(512K) → CHR `0x80000`(480K) → VRAM `0xF8000`(2K) → WRAM `0xF9000`(2K) →
  SRAM `0xFA000`(8K) → CHR-RAM `0xFC000`(8K) → scratch `0xFE000`(4K) → reserved `0xFF000`(4K)。
  **加任何新区域都必须重算这张表，并保证不压到别人。**
- **两端口 A/B 的时延契约不能变**：写数据在请求沿生效、读数据在**第 2 个 `clk_nes` 采样沿**有效、
  端口 B 优先、`busy` 恒 0 —— 必须与 `sim/sdram/sdram_ref_sim.v`（上游 `sdram_sim.v` 的等价副本）一致。
  `nes.v` 是**按时钟沿硬编码**消费这些数据的，没有任何握手。
- 一个逻辑字节 = 一个 32 位字（DQM 接地，见 §7.5），低两位地址恒 0。

### 8.4 vendored 代码（`rtl/vendor/nestang/**`）是 GPLv3 上游

任何改动都必须留 `// PORT PATCH: <为什么>` 注释（现有例子：`cart.sv` 的 CHR-RAM 地址修复、
`mappers/generic.sv` 删重复 `wire prg_allow;`、`hdmi2/*` 的 `real`→`int`）。`serializer.sv` 是整份重写，
文件头写 `PORTED FILE`。改 vendored 文件时**只改必要的一行/一处**，并在 `docs/porting-notes.md` 里记账。

### 8.5 载入容量门槛（`rtl/board/boot_ctrl.v`）

`boot_ctrl` 只接受 **PRG ≤ 512 KB（`loader_flags[10:8] ≤ 5`）且 CHR ≤ 256 KB（`[13:11] ≤ 5`）**，
另外拒绝 `ld_bytes < 1024`、`GameLoader` 拒绝的镜像、以及 **`mapper_supported()` 表里没有的 mapper**
（表是 `cart.sv` 里实际 `me[]` 置位的 114 个号的 64 位位图；改 `cart.sv` 的 mapper 必须重新生成这张表）。
卡带物理上有 480 KB CHR，但门槛没放宽——放宽前先确认 CHR 映射和 loader 都跟得上。

---

## 9. 工作流建议（一次只改一件事）

1. 改之前把要动的 RTL 备份到 `/tmp`（例如 `cp rtl/board/boot_ctrl.v /tmp/boot_ctrl.v.bak`）。
2. 一次只改一个点；改完 `make`（或直接跑 `make lint` 先看语法）。
3. **SRAM 载入 + 抓帧**验证（~9 s + ~5 s），不要一上来就写 flash。
4. 黑屏/无反应时**先分层**：
   `led[1]`（PLL LOCKED）→ `cap.sh` 色数（信号有没有）→ `espkeys.sh status`（键有没有到）→
   `-DOSD_DBG`/`-DDBG_TRACE` 看加载错误码。**采集卡证明信号没问题时，就别再改视频通路了**，
   去查 ROM/loader/输入。
5. 任何改了 RTL 的构建**都要补跑 `./tools/sweep_games.sh`**，否则你无法知道有没有把某类卡带弄坏
   （回归只看 verdict 和窗口非黑像素数，十几分钟；改 mapper/loader/时序时必须跑）。
6. 收工前把板子恢复到“release 位流 + 菜单”状态：`make flash`（或至少 SRAM 载 release 位流），
   记下 `md5sum build/game.bit`，并在 `tools/sweep-results.md` / `docs/pending-rtl-patches.md` 里写清楚
   你烧的是哪一份。

---

## 10. 已知限制（改之前先确认不是它们）

- **这台显示器不收本板 HDMI**（§7.7）；采集卡 / 换显示器正常。
- **VRC 全家 + FDS 是“故意关掉”的**：`rtl/vendor/nestang/cart.sv` 里 VRC1(75)/VRC3(73)/
  VRC2·4(21/22/23/25/27)/VRC6(24/26)/VRC7(85)/FDS(20) 的实例被注释掉 → 这些游戏会被 `boot_ctrl`
  的 mapper 表**拒成错误页**（例：entry 10 = Contra = mapper 23 = 错误页）。
- **mapper 19（Namco 163）在表里但有一个游戏黑屏**（entry 17，上游标注 “Needs Evaluation”）。
- **PAL ROM 快约 20 %**：`top.v` 里 `.sys_type(2'b00)` 写死 NTSC，iNES 头的制式位被忽略。
- **电池存档不保存**：存档 RAM 在 SDRAM 易失区，没有回写 SD 卡的路径，掉电/重载即丢。
- **CHR > 256 KB 装不下**（门槛见 §8.5）；卡带 480 KB CHR 没吃满。
- **少数盗版 ASIC 游戏部分文字错**（entry 21/28 的角色选择/对白个别字块笔画重影；不是 CHR 映射问题）。
- **帧率 60.61 Hz**（不是 60.00）：整数分频下 75.0 MHz 是最接近 74.25 的可行值；480p 档是 59.5 Hz。
- 上游 `ppu.v` 有个小 bug（关闭渲染时 `PPUADDR` 停在调色板区会取错背景色，多数游戏碰不到），**未改**。
- 旧的 BRAM 卡带 `rtl/board/cart_mem.v` 和旧 SDRAM 映射 `rtl/board/cart_sdram.v` **已退役、不再例化**
  （后者 SRAM 与 CHR-RAM 有 2 KB 别名 bug），只作参考。

---

## 11. 常见故障 → 先查什么

| 现象 | 先查 | 常见原因 |
| --- | --- | --- |
| `make` 一开始就报 `yosys not on PATH` | 是否在 devshell 里 | 直接跑在宿主机上 |
| `nextpnr` 报时序 FAIL，且时钟频率写成 12 MHz 之类 | `build/game.pnr.log` 里有没有正确的 VCO/派生时钟 | PLL 反馈没闭环（§7.1） |
| 时序“全 PASS”但板子像没跑（LED 慢 20 倍） | `led[1]` PLL LOCKED | 同上，报告是假的 |
| HDMI 黑屏 | 先 `./tools/cap.sh` | 显示器不收（§7.7）/ 刚下载还没锁信号（要 burst）/ 真的没信号 |
| `cap.sh` 报 `(BLANK!)` | 抓帧时机、`frames` 调大 | 位流刚下载 / 板子没配置 / 位流坏了 |
| 菜单不出现，4 s 红色 `CARD ERROR` | 卡是不是 FAT32、目录是不是 `/roms/NES`、8.3 短名 | exFAT/GPT/FAT16、长名、目录错、卡没插好 |
| 菜单出现但**停留 >3 s 后**按 Enter 必失败 | 用 `-DOSD_DBG -DDBG_TRACE` 看 err_code | `fat32` 看门狗（已修；若复现说明 RTL 回退了） |
| 某游戏黑屏、没有错误页 | 看它是哪个 mapper | mapper 19 / 未启用 mapper 的静默挂死 |
| 某游戏直接到红色错误页 + `CARD ERROR` | `tools/espkeys.sh` 的菜单核对 + `-DOSD_DBG` | mapper 不在支持表（如 23）/ 文件截断 / PRG·CHR 超门槛 |
| SNES 手柄不动 | 先确认手柄是否真的接上过（本项目从未验证） | 该路径只有仿真验证；板载 4 键也被 `pad_ok` 掩掉了（不可用） |
| 桥接的键不动 | `./tools/espkeys.sh ping`、`status` 的 `tx=` | ESP 没烧新固件 / 串口被占 / `hid off` 后忘了 `on` |
| 按住方向只走一步 | `espkeys.sh status` 反复看 `tx=` | 旧固件 300 ms 超时（已修）/ `press` 时间太短 |
| USB 键盘/手柄不亮 | ESP 日志 `link --`、`usb_devices=` | host 模式没 VBUS（§7.4）/ 手柄还在 XInput 模式 |
| 开了 `-DAUTO_LOAD` 却加载失败 | 是不是**手动**按键触发的 | 手动按键在 3.1 s 后触发会撞看门狗（已修，但旧位流会） |
| `openFPGALoader` 报权限错 | udev 规则装了吗、用户在 plugdev 吗 | 见 `udev/99-openfpgaloader.rules` |
| `make detect` 报 0 devices | CH347F 排线 / 供电 / 是否被别人占用 | 排线没插到底（这块板常见的问题） |
| `make flash` 报 mutually exclusive | 是否额外传了 `--write-flash` | §3.2 |
| 仿真 `No rule to make target …rom_config.vh` | 先 `make`/`make rom` | §6.2 |
| 仿真出的帧还是旧分辨率 | `make -C sim/full clean build` | `DEFS` 不触发重建，§6.2 |

---

## 12. 深度文档索引

| 文档 | 内容 |
| --- | --- |
| [README.md](README.md) | 总览、状态表、接线、架构图、LED 表、编译开关、已知限制 |
| [docs/sd-card.md](docs/sd-card.md) | SD/FAT32/菜单/加载链路、卡带映射、6 个坑、无显示器调试法、`OSD_DBG`/`AUTO_LOAD` 用法 |
| [docs/input-bridge.md](docs/input-bridge.md) | USB/蓝牙桥：接线、DInput 切换、串口协议、键盘映射、6 个固件坑、VBUS |
| [docs/porting-notes.md](docs/porting-notes.md) | 移植逐项改动、每个 `PORT PATCH`、PLL 调试全过程、视频通路、bring-up 步骤 |
| [docs/pending-rtl-patches.md](docs/pending-rtl-patches.md) | 四个补丁的设计+落地记录、每轮构建的 LUT/FF/时钟对比表 |
| [tools/sweep-results.md](tools/sweep-results.md) | 31 项回归逐项结果、mapper/CHR-RAM 分析、位流 md5 |
| [docs/images/](docs/images/) | 采集卡/仿真截图（`menu-768x672.png`（当前构图）、`tear-ab.png` / `scale-240-vs-224.png`（画质问题前后对照）、`loaded-1943.png`、`smb-gameplay.png`…） |
| [docs/pinout-i9plus.md](docs/pinout-i9plus.md) / [docs/pinout-xi050ab.md](docs/pinout-xi050ab.md) | 引脚表 |
| [rtl/input/README.md](rtl/input/README.md) | SNES 协议、接线、`tb_pad_input` 自检 |
| [sim/README.md](sim/README.md) / [sim/{full,sdcard,fat32,osd,sdram,integration}/README.md](sim/) | 各仿真的原理、用法、期望输出 |
| [sim/tear/README.md](sim/tear/README.md) | 帧缓存协议模型：单/双/三 bank 对比、双 bank 为何撕裂（约 10.8 %）、守卫为何死锁、480p 的“输出比源慢”；`results.txt` 是原始输出 |
| [sim/tearfix/Makefile](sim/tearfix/Makefile) | DUT 级撕裂 bench（没有 README，用法在文件头的注释里）：`make -C sim/tearfix verify` 跑 3 bank / 2 bank / 480p 速率三种期望 |
| [tools/tear_check.py](tools/tear_check.py) / [tools/cap_burst.sh](tools/cap_burst.sh) | 硬件侧撕裂判定：抓时间序列 → 判接缝是否连贯漂移（§7.9）；依赖 numpy + Pillow |
| [mcu/esp32s3_usb_bridge/CONSOLE.md](mcu/esp32s3_usb_bridge/CONSOLE.md) | `espkeys.sh` 背后的完整 UART 命令协议 |

---

## 13. 本文事实来源与未核实项

**已实测/可核对**：

- 工具版本、`make detect` → `idcode 0x362c093`、`cap.sh` → **10 色**菜单（768×672 构图，纯黑边框）、
  `espkeys.sh status`、`uart_btn` 自检 7/7、`make env-info` 输出：本文写作时（2026-11-26）在本机实际执行。
- 资源/时序（LUT 15625/32600、FF 6799、CARRY4 694、RAMB36E1 6 / RAMB18E1 69、
  clk_pixel 84.19 / clk_nes 47.96 / clk_sdram 164.53 MHz）：取自 `build/game.pnr.log`
  （当前 release 构建，commit `338f67c`，位流 md5 `f6683459bb6e842556a7a5ed6f829dda`）。
- 31 项回归 29/1/1、位流 md5：`tools/sweep-results.md`（窗口非黑像素判定，逐项数字都在表里）。
- 各仿真 PASS 数字（49 checks / 66 checks / 407 checks / 3102 vs 3103 ms）：对应 `sim/*/README.md`。

**未核实 / 需要你自己确认**：

- **构建墙钟时间**：README 与 §3.1 记的是约 4 分钟（按产物时间戳 23:15:43→23:19:28）；
  不同负载下可能到 7–8 min，按 3–8 min 预算。首次构建多 ~30 s chipdb。
- **`sd_miso` 的上拉没有真正进位流**（fasm 里只有 pad_data 一行 `PULLTYPE.PULLUP`）；XDC 的 `PULLUP` 被忽略。
  遇到 MISO 噪声请按 §7.2 扩展 Makefile 后处理。
- **SD 卡内容/31 个文件名** 是物理卡上的东西，不在仓库里；换卡后条目数会变（上限 64）。
- **显示器兼容性**结论来自 README 记录的对照实验（卖家 Vivado 位流同样不亮），本次未重做。
- 板子上**当前**跑的是哪份位流无法读回；以你烧录时记的 `md5sum build/game.bit` 为准。
