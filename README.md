# NES 游戏机 on Colorlight i9+ / XI050AB

把一块 **Colorlight i9+ v6.1 核心板（Xilinx Artix-7 `XC7A50T-FGG484-1`）+ 猪蹄板 XI050AB 底板**
做成一台 NES（FC）主机：HDMI 输出 **1280×720p60** 光栅（画面本身是 **768×672、横纵双精确 3 倍**）
+ 内嵌音频，**USB 键盘操作**（实测），
游戏放 SD 卡里，开机在屏幕上选，选中后载入 **SDRAM 卡带**运行（位流里只留一个兜底 ROM）。

全开源工具链，**不装 Vivado**：

```
rtl/*.v/.sv ──sv2v──▶ Verilog-2005 ──yosys(synth_xilinx)──▶ ──nextpnr-xilinx──▶ ──fpga-as──▶ .bit ──openFPGALoader──▶ 板子
```

**本项目由 [DeepSeek Harness (DSH)](https://github.com/deepseek-ai) 智能体迁移完成**，移植的上游项目是
**[NESTang](https://github.com/nand2mario/nestang)**（GPLv3，nand2mario 的 NES 软核，原本跑 Sipeed
Tang / Gowin 平台）。本仓库保留它的 CPU / PPU / APU / 卡带 mapper，把**板级、时钟、视频输出、存储和
输入**整条链路换成了 Artix-7 + 全开源工具链的实现，并在此基础上补了一整套上游没有的能力
（SD 卡菜单、SDRAM 卡带、USB HID 输入桥、无人值守自动验证）。其中**键盘这条输入路径是唯一在真板子上完整验证过的**，
SNES 手柄和 USB 手柄只有代码/仿真，见下面的状态表。

> 说明：整个移植没有使用 Vivado。原语替换、PLL 配置、TMDS 序列化、SDRAM 时序、SD 卡文件系统、
> 屏幕菜单渲染均为自行编写；各项的验证程度不同，见下面「状态」一节的证据列。

---

## 实测截图

以下均为此板的 HDMI 输出经采集卡抓帧得到（非示意图）。

> 说明：除第一张外，其余截图拍摄于**本轮画质改修之前**（当时是 960 px 宽画面、深灰边框，
> 帧缓存还是单缓冲）。现在版本是 **768×672 精确 3 倍、纯黑边框、三缓冲**——画面内容一样，
> 只是缩放方式、留边和帧缓存结构改了。来龙去脉见「已知限制」第 6 条、
> [docs/porting-notes.md](docs/porting-notes.md) 4.4 与 [docs/scaling-survey.md](docs/scaling-survey.md)。

**开机菜单** —— 列出 SD 卡 `/roms/NES/` 下的游戏，右侧是每个文件的大小，方向键选择、Enter 载入
（当前构图：768×672，横纵都精确 3 倍，纯黑边框）：

![SD 卡游戏菜单（768×672 精确 3 倍构图，纯黑边框）](docs/images/menu-768x672.png)

**超级玛丽 1-1 实际游玩** —— HUD `时间 391` 在倒计时，说明输入与游戏逻辑均正常：

![超级玛丽 1-1 游戏画面](docs/images/smb-gameplay.png)

**1943 / 魂斗罗** —— 不同 mapper 的游戏都能正常载入运行：

![1943 标题画面](docs/images/loaded-1943.png)

![超级魂斗罗标题画面](docs/images/loaded-supercontra.png)

**连续 6 次冷启动验收** —— 每次菜单空闲 10 秒后按键加载，命中 3 个不同游戏（1943 / 240p Test Suite / 兵蜂）：

![连续冷启动验收](docs/images/accept-loads.png)

## 状态：哪些实测过、哪些没有（请按这张表看）

| 验证项 | 结果 | 证据 |
| --- | --- | --- |
| 上板出图 | ✅ 采集卡可见完整 NES 画面（1280×720 里 **768×672 居中、横纵都是精确 3 倍、纯黑边框**，画面 8:7） | **真板实测**（采集卡抓帧） |
| 时钟 | ✅ 2 个 PLL 全部锁定；`clk_pixel` 84.19 MHz（要求 75.00）· `clk_nes` 47.96（要求 21.63）· `clk_sdram` 164.53（要求 64.91），全部 PASS | nextpnr 报告 + 板子实际运行 |
| SD 卡 + 菜单 + 载入 | ✅ 枚举 `/roms/NES`、屏幕菜单（含每个 ROM 大小、可滚动）、iNES 解析、PRG/CHR 载入 SDRAM 卡带 | **真板实测**（31 个游戏全量回归，见 [tools/sweep-results.md](tools/sweep-results.md)） |
| **USB 键盘输入** | ✅ **完整适配并实测**：方向键/WASD、Z/K→B、X/J→A、Enter→START、空格/右Shift→SELECT；长按持续生效；`tools/espkeys.sh` 可无人值守注入按键 | **真板实测** |
| **SNES 手柄输入** | ⚠️ **代码与 testbench 完成，但未经实物验证**（本项目从未接上过 SNES 手柄；相关引脚上拉是为了"不接手柄时不产生幻影按键"才加的） | 仅仿真（`rtl/input/tb_pad_input.v` 通过） |
| **USB 手柄输入** | ⚠️ **未验证**：手柄未能切到 DInput 模式（飞智黑武士 4 Pro 长按 HOME+A 未变成蓝灯），因此 USB HID 手柄这条路一次都没有真正跑过 | 未验证 |
| **HDMI 音频** | ✅ 实测可听到声音（HDMI 内嵌音频） | **用户实机试听** |
| 内核正确性 | ✅ blargg `instr_test-v5` 在独立仿真里跑过 | 仿真 |
| 视频时序 | ✅ 仿真光栅 `cx/cy` 走满 1649/749（即 1650×750），帧周期 16.500 ms = 60.606 Hz | 仿真 |

![NES 标题画面（Verilator 仿真出图，与采集卡实测画面一致）](docs/images/hw_title_screen_720p.png)

> ### ⚠️ 关于显示器兼容性（重要）
>
> **这台 1080p PC 显示器不接受本板的 HDMI 输出**，但**采集卡可以正常显示**。
> 关键证据：烧**卖家自己用 Vivado 编好、随仓库发布的位流**（`ref/vendor_bitstreams/hdmi_tx_top.bit`）
> 到同一块板子上，这台显示器**同样不亮**，而采集卡正常。
> 所以问题在显示器/信号组合，不在本仓库的 RTL 或工具链。
>
> 想直接上显示器的话：换一台显示器/电视，或者用采集卡的 HDMI 环出（很多采集卡带 loop-out）。

**SD 卡加载游戏（新增，已上板验证 ✅）**：现在开机先进入 `NES SD LOADER` 菜单，列出 SD 卡
`/roms/NES/` 目录下的 `.nes` 文件并显示每个文件的大小；选中后把游戏载入 **SDRAM** 卡带再启动，
**换游戏不用重新综合**。卡带容量 **512 KB PRG + 480 KB CHR + 16 KB RAM**，架构、采集卡流程和
踩过的坑见 **[docs/sd-card.md](docs/sd-card.md)**。

---

## 环境与硬件（这一套是实测通过的）

### 硬件

| 部件 | 具体型号 / 说明 |
| --- | --- |
| 核心板 | **Colorlight i9+ v6.1**，FPGA 为 Xilinx Artix-7 **`XC7A50T-FGG484-1`** |
| 底板 | **猪蹄板 XI050AB**（带 SD 卡槽、HDMI 输出、2×34 扩展排针、RJ45 形 LED） |
| 板载 SDRAM | `M12L64322A` 512K×32×4bank = **8 MB**（卡带存储用） |
| 下载探针 | 外置 **CH347F**（`ch347f_jtag`，USB `1a86:55de`，IDCODE `0x0362C093`）—— 底板无板载下载器 |
| 输入桥 MCU | **ESP32-S3**（QFN56 rev v0.2，双核 240 MHz，8 MB PSRAM，Wi-Fi/BLE）；两个 USB-C：`COM` 口是 FT232R 串口、`USB` 口是原生 OTG 做 USB 主机 |
| USB 供电 | 键盘经**自带供电的 USB Hub** 接 ESP32-S3 的 OTG 口（该口 host 模式**不输出 5 V**，直插连键盘灯都不亮） |
| 输入设备 | **USB 键盘**（实测可用）；SNES 兼容手柄与 USB 手柄**未实物验证**（见状态表）。ESP32-S3 的 OTG 口实测能枚举 USB Hub 与键盘 |
| SD 卡 | FAT32，游戏放 `/roms/NES/*.nes`（MBR 分区表和"超级软盘"布局都支持） |
| 显示 | HDMI 采集卡（`/dev/video2`，1280×720@60，UVC）；**2K 显示器可直连**，手头这台 1080p 显示器不收（已用卖家 Vivado 位流交叉验证过，是显示器兼容性问题） |

### 主机环境

- **操作系统**：NixOS
- **工具链**：不在 nixpkgs 里的部分用 `nix develop` 从 `/home/xu/project/fpga_hello` 的 devshell 提供 ——
  `yosys` 0.67、`nextpnr-xilinx`、`fpga-as`、`openFPGALoader`、`verilator` 5.050、`iverilog` 13、
  `sv2v`、`python3`、`gh`
- **ESP32 固件**：ESP-IDF **v5.4**（官方安装脚本 + `nix-ld`，Python 固定 3.12；`idf.py` / `esptool`）
- **全程没有安装 Vivado**，也没有任何私有 bitstream 生成步骤

### 怎么验证的（没有显示器也能自证）

```bash
./tools/cap.sh                      # 采集卡抓一帧，打印整帧颜色数（只用来判“有没有信号”）
./tools/espkeys.sh press enter 200  # 通过 ESP32-S3 的串口控制台"遥控"按键，无人值守
tools/sweep_games.sh                # 自动扫全部游戏并写结果表（约 13 分钟）
```

`tools/cap.sh` + `tools/espkeys.sh` 这套组合可以做到无人值守地迭代：
改 RTL → SRAM 载入（9 秒，当作复位）→ 自动按键 → 抓帧 → 像素/颜色数判定。
本项目里绝大多数 bug 都是这样定位的。详见 **[AGENTS.md](AGENTS.md)**。

---

## 相对上游 NESTang，额外解决了什么

上游 NESTang 面向 Gowin Tang 平台。本仓库除板级适配外，还补齐了下列能力。
每项的验证程度不同（真板实测 / 仅仿真 / 未验证），具体见上文「状态」表；下面只陈述做了什么、为什么这样做。

**一、板级移植**

1. **PLL 闭环反馈**——`PLLE2_ADV` 的 `CLKFBIN` 必须经 BUFG 闭环，且反馈 BUFG 不能驱动逻辑。
   这一条不对，PLL 根本不锁，板子以 ~0.9 MHz 跑：HDMI 全黑、LED 慢 20 倍。
   这是整个移植里最难查的坑（`rtl/board/clk_gen.v`）。
2. **HDMI 发送端重写**——Gowin 的 `OSER10` 换成 `OSERDESE2` master+slave 的 10:1 DDR，
   `ELVDS_OBUF` 换成 `OBUFDS`（`TMDS_33`），并保留 720p/480p 两档。
3. **TMDS 约束细节**——tile 级 `OUT_DIFF` 不能设，否则差分对配错。

**二、存储：改为 SD 卡加载 + SDRAM 卡带**

4. **SDRAM 控制器移植**——`addrX` 是**字节**地址（`[1:0]` 选 32 位字内的字节道），
   而底板的 `DQM[3:0]`/`CS#`/`CKE` 是**硬接线**的，字节掩码用不了。
   于是卡带改成"**一个逻辑字节占一个 32 位字**"，并把时钟精确做成 `3 × clk_nes = 64.9038 MHz`。
5. **SD 卡 + FAT32 全自研 RTL**——SPI 模式 SD 驱动（复用卖家例程并修正分频）、
   MBR 分区表 / 超级软盘双识别、8.3 长名、目录遍历、簇链读取、扇区看门狗重试。
6. **屏幕菜单渲染器**——自研 8×8 字体 + 直接覆盖 256×240 帧缓存，**不占 BRAM**；
   滚动、高亮、显示每个 ROM 的大小。

**三、输入：USB HID 桥与无人值守按键注入**

7. **ESP32-S3 USB HID 桥**——USB 主机 + 复合设备处理 + 12 位按键向量按 60 Hz 打包成 4 字节帧
   从一根 UART 送进 FPGA；FPGA 侧只用了 ~370 LUT，与 MCU 选型无关。
8. **PC 可遥控的按键注入**——ESP 控制台上加了一套命令协议（`press`/`btn`/`seq`/`status`…），
   ACK 保证"帧真的上了线"，于是没有键盘也能自动操作菜单做回归。

**四、只有上板才会暴露的问题（已修复）**

9. FAT32 **必须解析 MBR**——正常工具格的卡 BPB 在分区起点而不是 LBA 0。
10. fat32 的扇区看门狗**在菜单空闲时仍自由计数**，3.1 秒后，下一次加载会在第一个数据周期即超时（0 字节）。这个问题的现象容易误导：
    按键加载必然失败，而自动加载恰好在 3.0 秒触发、落在窗口内，反而成功。
11. 上游 `cart.sv` 把 **CHR-RAM 卡带**的 CHR 地址算错（`chr_mask` 只清高位，mapper 的 bank 位
    存活）→ ¾ 的 CHR 空间别名到前 1KB，酷哥/外星科技那类卡带整个花屏。
12. `joypad_bits2`（第二手柄口）从未初始化 → 上电读到"所有键都按住"，
    **超级玛丽据此锁死错误模式、标题画面不响应按键**。
13. 悬空的 SNES 手柄数据脚会注入幻影按键 —— 而且 **nextpnr 会静默忽略 XDC 的 `PULLUP`**，
    只能在 fasm 后处理里强制打开内部上拉。
14. ESP32-S3 的 OTG 口 host 模式**不供 5V**；复合 HID 键盘多接口 OR 在一起会造成"某个键永久按住"；
    长按只触发一次（HID 只在状态变化时上报 + 固件里的 300 ms 超时）。

**五、可验证性**

15. 每个模块都有独立 testbench（SD 卡 SPI 从机模型、合成 FAT32 镜像、菜单渲染出图、SDRAM 行为模型、
    以及一条完整的 SD→FAT32→loader 全链路仿真），并且**用仿真独立复现了上面第 10 条**：
    修复前 0 字节/报错，修复后 132196 字节、哈希一致。

---

## 快速开始

```bash
cd /home/xu/project/fpga_game
nix develop                                  # 进工具链（和 fpga_hello 同一个 devshell）

make ROM=~/games/xxx.nes                     # -> build/game.bit（默认 1280x720p60）
make flash   CABLE=ch347f_jtag               # 写 SPI Flash，掉电保留（推荐）
make program CABLE=ch347f_jtag               # 只写 SRAM，掉电即失，调试用

make sim                                     # 全设计 Verilator 仿真出 PPM 帧（默认 480p，加 DEFS=-DRES_720P 才是 720p）
make -C sim run                              # 上游 SDRAM 模型那套仿真（CPU/mapper 回归）
make lint                                    # verilator 静态检查
make env-info                                # 工具版本 / 环境变量
```

`ROM=` 不给就用 `roms/game.nes`（仓库自带、由 `sim/make_testrom.py` 生成的极小测试 ROM；
想换兜底画面就 `make ROM=/path/to/xxx.nes`）。
它现在**只是兜底镜像**：`.nes` 被烧进位流，SD 卡缺失/不可读时自动回退到它。正常玩游戏把
`.nes` 放到 SD 卡 `/roms/NES/` 下，开机在菜单里选，**换游戏不用重新综合**。只有改 RTL
才需要重跑综合，**最近一次完整构建约 4 分钟**（yosys/nextpnr 各约 1.5 分钟、`fpga-as` 约 2 分钟；
首次多 ~30 秒生成 chipdb，之后缓存在 `build/chipdb/`）。

**编译开关**（`make DEFS="-D..."`）：

| 开关 | 作用 |
| --- | --- |
| `-DRES_720P` | 1280×720p60（**默认**，硬件已验证） |
| 不加 | 640×480p60，TMDS 位速率只有 1/3 |
| `-DHDMI_DVI_ONLY` | 纯 DVI 信令（去掉 infoframe/音频），兼容性最强 |
| `-DCLK_SELFTEST` | 把 `led[0]/led[1]` 换成时钟自检（两个 1 Hz 闪灯对比 25 MHz 参考 vs `clk_nes`） |
| `-DFILL960` | 画面回退到旧的 960 px 宽窗口（水平 3.75× 非整数、灰边框时代的样子） |
| `-DFULL224` | 纵向回退到 224 行铺满 720 行（垂直 3.214× 非整数，竖滚细横纹会回来） |
| `-DOSD_DBG` | 菜单 footer 变成 5 位十六进制诊断（按键向量 / 加载错误码 + 字节数） |
| `-DAUTO_LOAD` | 菜单出现 3 秒后自动确认第 0 项，无输入跑通整条链路 |
| `-DDBG_TRACE` | 配 `-DOSD_DBG`：footer 轮播 4 页内部状态（分支/耗时、文件枚举、SD 状态机） |

## 硬件接线

> ### ⚠️ SNES 手柄：代码就绪，但**本项目从未接上实物验证过**
>
> `pad_input.v`（SNES 协议解码）与 `tb_pad_input.v`（自检 testbench）都已完成并通过仿真，
> 引脚也已约束好，但**这块板子上一次都没有真正接过 SNES 手柄**。所以下面这张接线表是
> 「按设计应该这么接」，不是「实测可用」。目前唯一在真板子上完整验证过的输入是 **USB 键盘**。
>
> `pad_data`（Y18）的内部上拉是为了**不接手柄时不被噪声解成幻影按键**才加的 —— 这本身也说明
> 手柄那一路一直是"空着"的状态。

| SNES 手柄 | `exter_io1` | FPGA 引脚 |
| --- | --- | --- |
| LATCH / !CS | 第 1 脚 | `P14` |
| CLK | 第 2 脚 | `R14` |
| DATA | 第 3 脚 | `Y18` |
| VCC / GND | 3V3 / GND | — |

键位（设计值）：SNES **A → NES A**，SNES **B 或 Y → NES B**，其余直通。

**板载 4 键当前不可用**（已知限制）：`pad_input.v` 里有 `key[0..3] → START/SELECT/B/A` 的兜底映射，
但 `top.v` 用 `btns_pad & {12{pad_ok}}` 掩掉了这一路，而 `key` 兜底只在 `pad_ok=0` 时生效
（且 `KEY_FALLBACK_ALWAYS = 1'b0`），两者互斥 ⇒ 这 4 个键到不了 NES。

### 也可以用 USB / 蓝牙手柄和键盘（可选）

FPGA 没有 USB 主机，所以由一块 MCU 做 USB（或蓝牙）主机，把按键用 **1 根 3.3 V 串口线**
转发进来 —— FPGA 侧只要 `rtl/input/uart_btn.v`（~370 LUT），**与 MCU 选型无关**：

```
USB 手柄/键盘 ──▶ ESP32-S3 (或 Pico) ──UART 115200──▶ FPGA: uart_btn ──▶ btns[11:0]
```

**ESP32-S3 双 C 口的分工**：`COM` 口供电 + 串口日志，`USB` 口做 USB OTG 主机接手柄。
（⚠ host 模式下 VBUS 5 V 要自己解决，见文档）

| 接哪 | 底板 `exter_io1` | FPGA 引脚 |
| --- | --- | --- |
| 桥接 MCU UART TX | 第 **4** 脚 | **W17** |
| GND | GND | — |

**关键前提：手柄要切到 DInput（标准 USB HID）模式。⚠️ 本项目没做到这一步，所以这条路径未验证。**
下面是社区常见的切换方法（供参考，**我们实测未能成功**：飞智黑武士 4 Pro 长按 HOME+A 没变蓝灯）：

- **飞智黑武士 4 Pro**：背面拨杆拨到 dongle/PC 档，有线接上后长按 **HOME + A**（蓝灯）
- **机械师 G5 Pro / G3 V2**：有线/2.4G 下长按 **`-` + `+` 三秒**循环切到 DInput

这样就避开了 XInput 私有协议。固件两套都在仓库里（ESP-IDF 的 `usb_host_hid` 版 + 
Pico TinyUSB 版），协议、接线、报文 dump、键盘映射、排错全部见
**[docs/input-bridge.md](docs/input-bridge.md)**。

`eth_led[0]`（U7）**亮 = 桥接链路已连上**（收到有效帧），不用显示器就能判断。

**下载探针**：底板无板载下载器，需外置探针。`CABLE=` 支持 `ch347f_jtag`（本板在用）/ `ch347_jtag` /
`dirtyJtag` / `cmsisdap` / `ft2232`。先 `make detect CABLE=ch347f_jtag` 应报 IDCODE `0x0362C093`。

> `make flash` 用的是 `openFPGALoader -f`。**不要**再额外传 `--write-flash`：
> 1.2 版把 `--write-sram` 默认当 true，三种模式互斥，多传一个就直接报
> `Error: --write-flash, --write-sram and --dump-flash are mutually exclusive`。

## 板载 LED（低电平点亮）

| LED | 引脚 | 含义 |
| --- | --- | --- |
| `led[0]` | N14 | ~1 Hz 心跳 —— 设计在跑 |
| `led[1]` | P15 | **PLL LOCKED** —— 所有 NES/视频时钟都由它派生，出问题先看这个 |
| `led[2]` | P16 | 卡带镜像装载完成 |
| `led[3]` | R16 | 装载错误（iNES 头无效/镜像截断） |

`eth_led`（RJ45 旁）：[0] = **串口输入桥已连上**（收到有效按键帧，实测可用）· [1] = SNES 手柄那一路被判为『帧有效』（⚠ 不接手柄时因上拉也可能亮，**不能用它判断是否真的接了手柄**）· [2][3] = 心跳。

---

## 架构

```
              ┌──────────────────── PLLE2_ADV（VCO 1125 MHz）────────────────┐
   clk25 ────▶│  /52 = 21.635 MHz clk_nes    /3  = 375.0 MHz clk5x           │
   (K4 25MHz) │  /15 = 75.0  MHz clk_pixel                                      │
              │  CLKFBOUT ──BUFG──▶ CLKFBIN   ← 闭环反馈（关键！见下）           │
              └─────────────────────────────────────────────────────────────────┘
                                              │
  正常：SD 卡 /roms/NES/*.nes ─SPI─▶ sd_card_top ─▶ fat32 ─▶ boot_ctrl 菜单 ────┐
  兜底：roms/*.nes ─nes2hex─▶ game.hex ─▶ rom_feeder（内置 ROM，卡坏时用） ─────┤
                                                                                ▼
   ┌──────────────────────┐  iNES 字节流  ┌────────────┐  写 PRG/CHR  ┌──────────────────┐
   │ SD 卡 → fat32 → 菜单 │               │ GameLoader │              │ cart_sdram_wide  │
   │ rom_feeder（兜底）   │               │ 解析头     │              │ SDRAM 卡带       │
   └──────────────────────┘               └────────────┘              └─────────┬────────┘
   ┌───────────────────────────────────────────────┐                            │
   │ NES（nes.v: T65 CPU + 2C02 PPU + APU          │◀──── 22 位地址/数据 ───────┘
   │      + cart_top: 全部启用的 mapper）           │
   └──────┬────────────────────────┬───────────────┘
          │ color/scanline/cycle   │ sample(APU)
          ▼                        ▼
   ┌───────────────────────────────────────────────┐
   │ nes2hdmi_out                                  │
   │  256×240 帧缓存×3(BRAM, 跨时钟域) → 3×整数缩放 │
   │  菜单显示时帧缓存写口由 osd_text 接管          │
   │  → 1280×720 → hdmi.sv(hdl-util) → TMDS 编码    │
   │  → serializer(OSERDESE2 10:1 DDR) → OBUFDS     │
   └──────────────────────┬────────────────────────┘
                          ▼
        HDMI：clk W1/Y1 · D0 AA1/AB1 · D1 W2/Y2 · D2 AB3/AB2（TMDS_33）
```

`clk_pixel` 和 `clk5x` 来自同一个 PLL 的整数分频，**`clk_pixel × 5 == clk5x` 严格成立**，
10:1 串行化需要的相位关系由 PLL 硬件保证。

### ⚠ PLL 必须闭环反馈（排查代价最大的一个问题）

第一版把 `CLKFBIN` **漏掉了**（以为 nextpnr 会自动合成内部反馈）。结果：PLL 永远不锁，
VCO 自由振荡，`clk_nes` 只有约 0.9 MHz（心跳慢 20 倍），而像素时钟/5× 位时钟同源全部作废 →
**HDMI 无信号**。同时 nextpnr 因为拿不到 VCO 频率，把每个派生时钟都按 **12 MHz 默认值**去分析，
所以时序报告看起来"都过了"，实际一点意义都没有。

正确写法（来自 openXC7 官方回归测试 `regression/pll-bufg-feedback`，也是 Vivado clocking wizard 的做法）：

```verilog
PLLE2_ADV #( ... ) pll (
    .CLKFBOUT (clkfbout),        // 反馈分频输出
    .CLKFBIN  (clkfb_buf),       // ← 必须接回！
    .CLKIN1   (clk_ibuf),
    .CLKINSEL (1'b1), .DADDR(7'h0), .DCLK(1'b0), .DEN(1'b0), .DI(16'h0), .DWE(1'b0),
    ...
);
BUFG clkf_buf (.I(clkfbout), .O(clkfb_buf));   // 反馈经 BUFG 回到 CLKFBIN
```

注意反馈那个 BUFG **只能喂 `CLKFBIN`，不要挂任何逻辑** —— nextpnr 会把它按 VCO 频率
（1125 MHz）来约束，挂逻辑就会"时序失败"一个物理上只有 25 MHz 的时钟。

## 移植改了什么

| 上游（Gowin / NESTang） | 本仓库 |
| --- | --- |
| `gowin_pll_*.v` + `CLKDIV` | `rtl/board/clk_gen.v`（`PLLE2_ADV`，闭环反馈，纯整数分频） |
| `hdmi2/serializer.sv` 的 `OSER10` 分支 | 同文件重写为 `OSERDESE2` master+slave（仿真时为行为级 DDR 模型） |
| `ELVDS_OBUF` | `OBUFDS`（`TMDS_33`） |
| `sdram_nes.v` + `M12L64322A` | `rtl/sdram/sdram_ctrl.v` + `rtl/sdram/cart_sdram_wide.v`（SDRAM 卡带，接口/延迟严格照 `sdram_sim.v`） |
| `nes2hdmi.sv`（720p @74.25 MHz，Gowin 原语） | `rtl/video/nes2hdmi_out.sv`（720p @75 MHz / 480p 可选，Xilinx 原语） |
| `nestang_top.sv` + `iosys/`（BL616/picorv32 菜单、SD 卡） | `rtl/board/top.v` + `rtl/sdcard/`（FAT32）+ `rtl/osd/`（菜单）+ `rtl/board/boot_ctrl.v`（SD 卡开机菜单，游戏载入 SDRAM 卡带） |
| `game_data.v` | `rtl/board/rom_feeder.v`（只作兜底：路径/大小来自生成的 `rom_config.vh`） |
| `controller_snes.v` / DS2 / USB HID | `rtl/input/pad_input.v`（SNES 手柄 + 板载按键） |

vendored 文件里改过的地方全部带 `PORT PATCH` 注释，理由见
**[docs/porting-notes.md](docs/porting-notes.md)**。

## 资源与时序

```
SLICE_LUTX  15625/32600  47%      RAMB36E1  6/75  (8%)       RAMB18E1 69/150 (46%)
SLICE_FFX    6799/65200  10%      CARRY4     694/8150 (8%)       OSERDESE2 8/250
PLLE2_ADV    2/5 (40%)
clk_pixel   84.19 MHz (要求 75.00) PASS    clk_nes 47.96 MHz (要求 21.63) PASS
clk_sdram  164.53 MHz (要求 64.91) PASS
```

卡带不占 BRAM：游戏在 SD 卡里，运行时载入 SDRAM 卡带（`rtl/sdram/cart_sdram_wide.v`，
512 KB PRG + 480 KB CHR + 16 KB RAM）。BRAM 里只剩视频帧缓存、兜底内置 ROM 和几个小 FIFO，
所以 **卡带大小不再受 BRAM 限制**——BRAM 总量 2700 Kb 只是 BRAM 卡带时代（≤ ~192 KB）的硬上限。

## 已知限制

1. **输入只验证了 USB 键盘**：SNES 手柄（代码+仿真就绪）、USB 手柄（未切到 DInput）、
   板载 4 键（被 `pad_ok` 掩掉，当前不可用）都**没有在真板子上跑通过**。见开头的状态表。
2. **输入桥一次只吃一个 HID 设备**：固件里"只采纳第一个被识别为键盘/手柄的接口"是为了修
   复合键盘卡键的 bug；所以键盘和手柄**不能同时用**（README 早期版本的"可以同时用"是错的）。
3. **这台显示器不收本板 HDMI**（见开头的警告）。采集卡/换显示器可用。
4. **卡带容量上限**：SDRAM 卡带是 **512 KB PRG + 480 KB CHR + 16 KB RAM**（~1012 KB 可用）。
   `boot_ctrl` 仍按老门槛只接受 **PRG ≤ 512 KB / CHR ≤ 256 KB** 的镜像（CHR 空间扩到 480 KB 了，
   门槛没动），所以 CHR 超过 256 KB 的游戏还装不下。BRAM 卡带（`rtl/board/cart_mem.v`，
   ~192 KB 上限）已退役、只作参考；要不要吃满 480 KB CHR 见
   **[docs/sd-card.md](docs/sd-card.md)**（改 `boot_ctrl` 门槛 + 重划 CHR 映射）。
5. **没有 FDS / VRC6 / VRC7**：上游 `cart.sv` 里这些 mapper 的例化本来就是注释掉的。
6. **帧率 60.6 Hz**（不是 60.00）：整数分频下 75.0 MHz 像素时钟是 74.25 的最接近可行值
   （74.25 = 5·M/N 从 25 MHz 取不到精确值）。480p 档是 59.5 Hz。
   另外画面按 **768×672 居中**输出（横纵精确 3 倍、纯黑边框、8:7），所以左右各 256 列、上下各 24 行
   是留边；这是为了让两个方向都没有分数缩放（竖滚横条纹的来源），取舍见
   [docs/scaling-survey.md](docs/scaling-survey.md)。
   帧缓存是**三缓冲**的（每个源帧整块发布，读侧只在帧起点切换），所以源帧率与输出帧率差
   0.067 Hz 不会变成画面撕裂；上游 NESTang 是单缓冲，没有这一条。原理与代价见
   [docs/porting-notes.md](docs/porting-notes.md) 4.4（前后对照见
   [docs/images/tear-ab.png](docs/images/tear-ab.png)、[docs/images/scale-240-vs-224.png](docs/images/scale-240-vs-224.png)）。
7. **A/B 键位**：SNES **A → NES A**、SNES **B 或 Y → NES B**（键盘侧对应 X/J → A、Z/K → B，
   刻意让左右手各管一个）。要改成别的映射改 `rtl/board/top.v` 的 `nes_btn` 一行。
8. 上游 `ppu.v` 有个小 bug：关闭渲染时若 `PPUADDR` 停在调色板区，背景色会取错
   （多数游戏碰不到）。未修改上游代码，记录在此。

## 目录结构

```
Makefile                    综合/布线/位流/下载/仿真入口（默认 720p）
constr/i9plus_game.xdc      引脚 + 参考时钟（派生时钟由 nextpnr 从 PLL 自动推导）
rtl/board/clk_gen.v         PLLE2_ADV 闭环时钟方案（关键文件，注释里记了排查过程）
rtl/board/top.v             板级顶层（u_cart 例化 SDRAM 卡带）
rtl/board/boot_ctrl.v       启动状态机：SD 初始化 → FAT32 扫描 → 菜单 → 载入 → 放开 NES
rtl/board/rom_feeder.v      兜底：把编进 BRAM 的 .nes 字节流喂给 GameLoader
rtl/board/cart_mem.v        旧 BRAM 卡带 + 工作 RAM（已退役，~192 KB 上限，保留作参考）
rtl/board/cart_sdram.v      旧 SDRAM 卡带映射（已退役，SRAM/CHR-RAM 有 2 KB 别名 bug）
rtl/sdram/cart_sdram_wide.v 当前 SDRAM 卡带：512 KB PRG + 480 KB CHR + 16 KB RAM
rtl/sdram/sdram_ctrl.v      M12L64322A 控制器（移植自上游 sdram_nes.v）
rtl/sdram/sdram_clkgen.v    第二个 PLL：clk_nes × 3 = 64.9 MHz + 相位偏移的 DRAM 时钟
rtl/sdcard/                 SD 卡 SPI 驱动（卖家例程）+ 自研 FAT32 只读（MBR + superfloppy）
rtl/osd/osd_text.v          屏幕菜单渲染 + font.hex
rtl/video/nes2hdmi_out.sv   256×240 → 720p/480p 视频通路 + OBUFDS
rtl/input/pad_input.v       SNES 手柄协议 + 板载按键兜底
rtl/input/uart_btn.v        串口输入桥接收端（+ tb_uart_btn.v 自检）
rtl/vendor/nestang/         vendored NESTang 核（GPLv3，见 COPYING）
sim/full/                   全设计 Verilator 仿真（出 PPM 帧，验证到出图）
sim/integration/            SD → FAT32 → boot_ctrl → loader 端到端（看门狗 bug 在这里抓到）
sim/sdcard/                 SD 卡 SPI 从机模型 + 自检
sim/fat32/                  FAT32 镜像生成器 + 多布局自检（MBR / superfloppy）
sim/osd/                    菜单渲染自检（+ 渲染结果 PNG）
sim/sdram/                  SDRAM 控制器 + 1 MB 宽映射自检（tb_cart_wide.v）
sim/                        上游 SDRAM 模型那套仿真（blargg 测试回归）
tools/nes2hex.py            iNES/NES2.0 头解析 → game.hex + rom_config.vh
tools/rom_extra.py          追加 BRAM 地址宽度（按 cart.sv 的 2 的幂取整规则）
tools/cap.sh                采集卡抓帧（上板效果自证）
tools/espkeys.sh            ESP32-S3 控制台按键注入（无人值守调试/回归）
tools/sweep_games.sh        全量回归：把卡上每个游戏都载入一遍并抓帧判定（~13 分钟）
tools/sweep-results.md      上面那个脚本产出的结果表 + 失败游戏分析
ref/vendor_bitstreams/      卖家 Vivado 位流（对照实验用，见开头的显示器警告）
docs/sd-card.md             SD 卡加载：架构、卡带映射、踩过的坑、无人值守调试
docs/porting-notes.md       移植细节、每个 PORT PATCH、时钟调试全过程
docs/input-bridge.md        USB/蓝牙手柄·键盘桥接（接线、协议、固件、排错）
mcu/esp32s3_usb_bridge/     ESP32-S3 桥接固件（ESP-IDF + usb_host_hid；CONSOLE.md 是按键注入命令协议）
mcu/pico_usb_bridge/        Pico + TinyUSB host 桥接固件（等效备选）
docs/pinout-*.md            引脚表（XI050AB 底板 / i9+ 核心板）
docs/pending-rtl-patches.md 四个加固补丁的完整设计与施工记录
docs/images/                截图：采集卡实测 + 画质问题前后对照（撕裂、缩放）
AGENTS.md                   给"别的 agent"看的复现 / 修改指南（工具链、验证闭环、硬件陷阱）
LICENSE                     GPLv3 全文
THIRD-PARTY.md              第三方组件来源与许可证逐项说明
```

## 致谢

这个项目建立在很多人的工作之上：

- **[nand2mario / NESTang](https://github.com/nand2mario/nestang)** —— NES 软核（CPU/PPU/APU/卡带 mapper）。
  本仓库的 `rtl/vendor/nestang/` 是它的衍生作品，整套移植以此为起点，没有它这个项目不存在。
- **[wuxx](https://github.com/wuxx/Colorlight-FPGA-Projects)** —— Colorlight 系列板卡的引脚与工程资料，
  本项目的引脚定义和大量板级事实来自这里。
- **大猪蹄子（[BigPig-Bro](https://github.com/BigPig-Bro/xilinx)）** —— XI050AB 底板及其配套例程。
  SD 卡 SPI 驱动（`rtl/sdcard/` 里那四个文件）来自其例程，SDRAM/引脚资料也参考了它；
  底板硬接线的几处事实（`DQM` 接地、`CS#`/`CKE` 固定）也是从其约束文件里确认的。
- **[ALINX（上海）](https://www.alinx.com/)** —— 上面那段 SD 卡驱动的最初作者（`Copyright (c) 2017, ALINX`）。
- **[hdl-util/hdmi](https://github.com/hdl-util/hdmi)（Sameer Puri）** —— HDMI 发送端（`serializer.sv` 之外的
  TMDS/infoframe 实现），本仓库只把它里面的 Gowin 原语和 `real` 运算换成了 Xilinx/整数实现。
- **[André Fachat](http://www.6502.org/users/andre/t65/index.html)** —— T65 6502 CPU 核。
- **kitrinx** —— `cart.sv` 里多个 mapper 实现的注释与依据出自其工作（文件内保留了署名）。
- **[openXC7](https://github.com/openXC7) 社区** —— yosys、nextpnr-xilinx、prjxray、fpga-as；
  **[openFPGALoader](https://github.com/trabucayre/openFPGALoader)**、**[sv2v](https://github.com/zachjs/sv2v)**。
  没有这些工具，就没有"不用 Vivado"这条路。
- **[blargg](https://github.com/christopherpow/nes-test-roms)** —— NES 测试 ROM（仅本地用于验证，不随仓库分发）。
- **[Mesen2](https://github.com/SourMesen/Mesen2) / [NESdev wiki](https://www.nesdev.org/wiki/)** —— 调试与查证时的参考。
- **Espressif** —— ESP-IDF 与 `usb_host_hid` 组件（USB 输入桥固件）。

如果有遗漏的署名，欢迎指出，会补上。

---

## 许可

**本仓库整体以 [GNU General Public License v3.0](LICENSE) 发布**（`LICENSE` 是 GPLv3 全文）——
因为它包含 **[NESTang](https://github.com/nand2mario/nestang)**（nand2mario，GPLv3）的衍生作品。
本仓库新增的 RTL、固件、脚本、文档同样按 GPLv3 授权。

仓库里第三方组件的来源、许可证、以及我们各自改了什么，逐项列在
**[THIRD-PARTY.md](THIRD-PARTY.md)**，摘要：

| 组件 | 许可证 | 位置 |
| --- | --- | --- |
| NESTang（NES 软核） | **GPL-3.0** | `rtl/vendor/nestang/`（上游副本 `COPYING` 保留） |
| T65（6502 CPU 核） | **BSD 类**（保留声明） | `rtl/vendor/nestang/t65/` |
| hdl-util/hdmi（HDMI 发送端） | 随 NESTang 以 GPLv3 | `rtl/vendor/nestang/hdmi2/` |
| ALINX SD 卡 SPI 驱动 | **ALINX 版权声明式**（保留声明 + 衍生作品保留声明） | `rtl/sdcard/sd_card_{top,cmd,sec_read_write}.v`、`spi_master.v` |
| yosys / nextpnr / prjxray / openFPGALoader / sv2v | ISC / ISC / Apache-2.0 / Apache-2.0 / BSD-3 | 构建期依赖，未 vendored |

⚠️ 注意 ALINX 那段 SD 驱动**不是** GPLv3 授权的：它的条件只是保留文件内的版权声明。
所以如果你只想拿 SD 驱动去用在**非 GPLv3** 的项目里，按 ALINX 的条件做即可，不必受 GPLv3 约束。
文件内的原始版权声明我们都完整保留了。

工具链 [openXC7](https://github.com/openXC7)；板卡资料
[wuxx](https://github.com/wuxx/Colorlight-FPGA-Projects)、
[BigPig-Bro/xilinx](https://github.com/BigPig-Bro/xilinx)。
