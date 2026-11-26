# 移植笔记：NESTang (Gowin) → Colorlight i9+ (Xilinx Artix-7) / openXC7

这份文档记录**每一个改动点和它为什么必须改**，以及踩到的坑。目标是：以后要动这块代码
（换分辨率、换卡带存储、改板级）时不用重新推一遍。

上游：[nand2mario/nestang](https://github.com/nand2mario/nestang)（GPLv3），
`ref/nestang/` 里留了一份 clone 方便对照。

---

## 1. 总体思路：换掉板级，保留内核

上游 `src/` 里可以分成三类：

| 类别 | 文件 | 处理 |
| --- | --- | --- |
| **内核（完全通用）** | `nes.v` `ppu.v` `apu.v` `cart.sv` `mappers/*` `t65/*` `compat.v` `dpram.v` | **原样 vendored** 到 `rtl/vendor/nestang/`（只有编译/仿真必需的少数 `PORT PATCH`，见第 5 节） |
| **存储（Gowin SDRAM PHY）** | `sdram_nes.v` | **移植**为 `rtl/sdram/sdram_ctrl.v`，卡带用 `rtl/sdram/cart_sdram_wide.v`（SDRAM；早期 BRAM 版 `rtl/board/cart_mem.v` 已退役） |
| **板级 / 菜单 / 视频编码** | `nestang_top.sv` `gowin_pll_*.v` `iosys/*` `game_data.v` `nes2hdmi.sv` | **重写**（`top.v` `clk_gen.v` `boot_ctrl.v` `rom_feeder.v` `nes2hdmi_out.sv`，新增 `rtl/sdcard/`、`rtl/osd/`、`rtl/sdram/`） |

`hdmi2/`（hdl-util/hdmi 的衍生）保留。改动有两类：`serializer.sv` 的后端整份重写（见 4.2），
以及 `real` → `int` 的整数化（`hdmi.sv`、`audio_clock_regeneration_packet.sv`、`packet_picker.sv`）。
vendored 文件里改动过的地方都带 `PORT PATCH` 注释（`mappers/generic.sv` 删掉重复的
`wire prg_allow;` 就是一处）；`serializer.sv` 是整份重写，文件头用 `PORTED FILE` 说明。
板级 / 菜单 / 存储在 `hdmi2/` 之外，是本仓库自己的树：`rtl/board/`、`rtl/sdcard/`、`rtl/osd/`、
`rtl/sdram/`、`rtl/video/`、`rtl/input/`。

之所以敢原样搬内核：`nes.v` / `ppu.v` / `apu.v` / `cart.sv` / `t65/` 里**没有任何原语实例**
（除了 `compat.v` 里的 `MUXCY`/`XORCY` 空壳，本来就是给综合器兜底的），也没有依赖
Gowin 的 BRAM 原语——`dpram.v` 就是一段普通的 `reg [..] mem` 双口推导。

---

## 2. 卡带存储：BRAM 保底阶段（当前是 SDRAM 卡带，见第 9 节）

**注：** 这一节记的是最早那版 BRAM 卡带的经过和结论。后来 SD 卡加载落地，卡带换成了
SDRAM（`rtl/sdram/cart_sdram_wide.v`），`rtl/board/cart_mem.v` 已退役、不再例化；所以下面的
容量结论只对 BRAM 阶段成立，当前的容量/映射见第 9 节和 [sd-card.md](sd-card.md)。

### 2.1 为什么

i9+ 核心板上那颗 `M12L64322A` 的几何是 **512K × 32 bit × 4 bank = 8 MB**，而 NESTang
nano20k 的 `configPackage` 正是 `DATA_WIDTH=32, ROW=11, COL=8, BANK=2`，**两者完全一致**，
所以上游 `sdram_nes.v` 理论上可以直接改引脚就用。

但是：没板子在手，SDRAM PHY（64.4 MHz、多相位、时序余量）没法验证。而 XC7A50T 有
2700 Kb BRAM，塞一个 32K+8K 的 NROM 绰绰有余。所以先做 BRAM 版保底，把 SDRAM 留作后续选项
—— 后来 SD 卡加载把 SDRAM 卡带做了（见第 9 节），BRAM 版退成参考实现。

### 2.2 接口契约：必须和 `sdram_sim.v` 一模一样

这是整份移植里最容易搞错的地方。`nes.v` 里的 CPU/PPU 对内存**不是握手式**的，而是依赖
固定节奏：

- 请求在 `cycle == 1` 的那个时钟沿被服务（`cycle` 由 `clkref` 派生）；
- **端口 B（CPU）优先于端口 A（PPU）**，同一窗口里两个都请求时 PPU 的请求会丢
  —— 但 NES 自己的时序保证不会撞（每个读要占两个 PPU tick，中间必有一个空档）；
- 读数据在请求沿之后**两个时钟沿**出现在 `doutX`；
- 写就在请求沿生效；
- `busy` 恒 0。

上游 `src/verilator/sdram_sim.v` 是这个契约的**参考实现**（它就是拿来调 mapper 的）。
`cart_mem.v` 逐条照抄了它的相位/边沿检测/两拍流水，只是把 `reg [7:0] mem[4MB]` 换成了
按区域分开的小数组。这样仿真里两者行为等价，**仿真的正确性可以直接外推到硬件**。
当前的 SDRAM 卡带 `cart_sdram_wide` 也是照同一个契约做的（端口表、延迟、引脚都不变），
所以这套相位/边沿分析一直用到今天。

### 2.3 地址映射（照 `cart.sv` / 各 mapper / `game_loader.v` 反推）

`cart_top` 输出的 `prg_aout`/`chr_aout` 是 22 位**字节地址**，已经做过 bank mask 折叠，
所以卡带看到的地址是紧凑的：

| 地址 | 用途 | 大小 |
| --- | --- | --- |
| `0x000000` | PRG ROM（`cart.sv` 的 `prg_mask` 折叠后） | ROM 大小 |
| `0x200000` | CHR ROM（`chr_mask` 折叠后） | ROM 大小 |
| `0x300000` | PPU VRAM，`{vram_a10, addr[9:0]}` | 2 KB |
| `0x380000` | CPU 工作 RAM（`$0000-$1FFF` 的镜像） | 2 KB |
| `0x3C0000` | 卡带存档 RAM（`$6000-$7FFF`） | 8 KB |

依据：`game_loader.v` 把 PRG 从 `0x000000` 开始写、CHR 从 `0x200000` 开始写；
`cart.sv` 结尾那三行 `prg_aout = (prg_ain < 'h2000) ? {11'b11_1000_0000_0, ...}`、
`chr_aout = vram_ce ? {11'b11_0000_0000_0, ...}`；mapper 里存档 RAM 是 `{9'b11_1100_000, prg_ain[12:0]}`。

### 2.4 为什么 BRAM 必须「1 读 1 写」

每个数组只给 1 个读口 + 1 个写口（simple dual port），才能推成 RAMB 原语。
两个坑：

1. **不能把多个数组合成一个组合 mux 再打拍** —— `always @(posedge clk) q <= a[i] : b[j]`
   这种 yosys 不会推 BRAM，会炸成 LUT。
   做法：所有数组**无条件**用同一个地址读，读出后再按锁存的地址做 mux。
2. 上游 `sdram_sim.v` 里 `mem_cpu` 同时被两个端口读写（2R2W），这在仿真里无所谓，
   但综合时映射不到 BRAM。所以 `cart_mem` 把两个端口先仲裁成**一个**访问再进存储
   （和真实 SDRAM 控制器物理上做的事一样）。

### 2.5 容量取舍

`tools/rom_extra.py` 按 `cart.sv` 的取整规则（**页数向上取到 2 的幂**，不是字节数）
算地址宽度：48 KB PRG 也要占 64 KB 的位置，因为 `prg_mask` 是 `prgrom<=4 → 3'd2`。

```
PRG + CHR + 2K + 2K + 8K  ≤  2700 Kb
```

所以 BRAM 卡带时代 **PRG+CHR 合计 > ~200 KB 的卡带放不下**：实际做到的 BRAM 版是
128 KB PRG + 64 KB CHR = 192 KB，128+128 需要 78 个 RAMB36 而 XC7A50T 只有 75 个
（详见 [sd-card.md](sd-card.md)）。现在卡带在 SDRAM 里，这条不再是容量上限；当前限制是
`boot_ctrl` 只接受 PRG ≤ 512 KB / CHR ≤ 256 KB 的镜像，见第 9 节。

---

## 3. 时钟：PLLE2_ADV + 闭环反馈（**全篇最重要的一节**）

### 3.1 最终的时钟方案

```
25 MHz (K4) ──IBUF──▶ PLLE2_ADV, VCO = 25 × 45 = 1125 MHz
                        CLKOUT0 /52 = 21.635 MHz   clk_nes    (NES 主时钟, +0.73%)
                        CLKOUT1 /3  = 375.00 MHz   clk5x      (TMDS 位时钟)
                        CLKOUT2 /15 = 75.00  MHz   clk_pixel  (720p 像素时钟, 60.61 Hz)
                        CLKFBOUT ──BUFG──▶ CLKFBIN   ← 闭环反馈
```

`clk5x = clk_pixel × 5` 严格成立（479/… 见下），满足 OSERDESE2 10:1 串行化的相位要求。
480p 档（`make` 不带 `-DRES_720P`）用 `VCO=875 (M=35), /41, /7, /35` → 21.341 / 125.0 / 25.0 MHz。

为什么像素时钟只能取 `5·25MHz·M/N` 这种形式：5× 位时钟必须是 VCO 的**整数**分频，所以
`clk_pixel = VCO/(5N)` 也被锁死了。25.175（480p）和 74.25（720p）都取不到精确值，
最近的可行值分别偏差 0.7 % / 0.17 %。整数分频下 720p 只能到 73.33 或 75.0 MHz
（59.3 / 60.6 Hz），选后者。

### 3.2 血泪教训：`CLKFBIN` 不接 = PLL 永远不锁

第一版用 `MMCME2_BASE`，**没有连 `CLKFBIN`**，指望 nextpnr 自动合成内部反馈。上板现象：

| 现象 | 实际情况 |
| --- | --- |
| `led[0]` 心跳 4~5 秒才翻一次（应该 0.19 s） | `clk_nes` 只有约 **0.9 MHz** |
| HDMI 完全没信号 | 像素时钟 / 5× 位时钟同源，全废 |
| 时序报告"都过了" | **假的**：nextpnr 拿不到 VCO，把每个派生时钟按默认 12 MHz 分析 |

排查过程（也留在了代码里，`make DEFS="-DCLK_SELFTEST"` 可复现）：

1. `led[0]` 用 **25 MHz 原始晶振**驱动 1 Hz 闪灯、`led[1]` 用 `clk_nes` 驱动同样的 1 Hz 闪灯
   —— 一个快一个慢 20 倍，直接定位到"是 MMCM 输出不对"，而不是"设计没跑"。
2. 把 `mmcm_locked` 直接引到 LED → 确认 **不锁**。
3. 换纯整数分频、换 BUFG 喂 CMT、加 PLL 做对照 —— **四种组合全不锁**，说明不是参数/小数编码问题。
4. 翻 openXC7 的 `regression/pll-bufg-feedback` 才看到正确写法，以及 0.9.1 发布说明里的
   "old code tied CLKFBIN→VCC, PLL never locked, design dead"。

**正确写法**（`rtl/board/clk_gen.v`）：

```verilog
PLLE2_ADV #(...) pll (
    .CLKFBOUT (clkfbout),
    .CLKFBIN  (clkfb_buf),      // ← 必须接回，否则永不锁定
    .CLKIN1   (clk_ibuf),
    .CLKINSEL (1'b1), .DADDR(7'h0), .DCLK(1'b0), .DEN(1'b0), .DI(16'h0), .DWE(1'b0),
    ...
);
BUFG clkf_buf (.I(clkfbout), .O(clkfb_buf));
```

两个附带要点：

- 用 **`PLLE2_ADV` 而不是 `PLLE2_BASE`** —— ADV 才把 `CLKFBIN` 暴露成端口。
  同理 `MMCME2_ADV` 而不是 `MMCME2_BASE`。
- 反馈那个 BUFG **不能挂任何逻辑**：nextpnr 会把它按 **VCO 频率**（1125 MHz）来约束，
  挂逻辑就会"时序失败"一个物理上只有 25 MHz 的时钟（报错 `Max frequency for clock
  'clk25_bufg': FAIL at 1126.13 MHz`）。需要 25 MHz 参考就另起一个 BUFG。

### 3.3 顺便纠正两个查到的"上游坑"

- [nextpnr PR #1767](https://github.com/YosysHQ/nextpnr/pull/1767)：MMCM 的环滤波器字曾被写进
  `FILTREG1_RESERVED` 而不是 `TABLE`，导致 `MMCME2_ADV` 在硬件上永不锁定（PLLE2 不受影响）。
  我们的位流里已经是修好的值（`FILTREG1_RESERVED=0x8`、`TABLE` 来自查找表），所以**不是**这次的原因
  —— 但值得知道。
- [nextpnr PR #1766](https://github.com/YosysHQ/nextpnr/pull/1766)：TMDS_33 差分输出**不能**置
  tile 级 `OUT_DIFF`（置了会关掉驱动级）。我们位流里 `OUT_DIFF` 为 0，与 Vivado 一致，是对的。

## 4. 视频：720p/480p 双档，TMDS 用硬核

### 4.1 分辨率为什么降

上游是 1280×720p60 @74.25 MHz，TMDS 位速率 742.5 Mbit/s。这在这块板 + 开源流程上的
问题是：openXC7 的时序模型比较粗，742.5 Mbit/s 的软串行化很难保证。

降到 640×480p60：像素 25.000 MHz、位速率 **250.0 Mbit/s**，是上游的 1/3。
而且——`nextpnr-xilinx` **支持 `OSERDESE2`**（`250` 个 bel），实测能正确绑定到
输出引脚同一个 I/O tile 的 `OLOGIC` 上：

```
Info: binding output SERDES cell 'u_video.u_hdmi.serializer.lane[0].master' to bel 'X113Y119/OLOGIC_X0Y1.OSERDESE2~OSERDESE2'
$ grep TMDS_33.OUT build/game.fasm | ...   → RIOB33_X43Y33/Y35/Y39/Y41
$ grep OLOGIC build/game.fasm               → RIOI3_X43Y33/Y35/Y39/Y41  ✅ 同一 tile
```

所以不像上游那样用「软件移位寄存器 + DDR 输出」，而是直接用硬核串行器。

### 4.2 串行器：为什么重写了 `serializer.sv`

上游那份的三条后端分支都有问题：

- `GW_IDE`（`OSER10`）：Gowin 独有，这里用不了；
- `SYNTHESIS`（Xilinx `OSERDESE2`）：**有 bug** —— `tmds_plus_clock[]` 同时被一个
  `assign` 和 `OSERDESE2.OQ` 驱动（双驱动），而且把 OBUFDS 留给了调用者；
- `else`（软件移位寄存器）：位速率上不去。

重写后的文件保持接口不变（所以 vendored 的 `hdmi.sv` 里串行器的例化一行都不用改；该文件自己的
改动只有第 1 节说的 `real` → `int`），只保留两条路：

- 综合：`OSERDESE2` master+slave，`DATA_WIDTH=10` DDR；master 的 D1-D8 是 bit0-7，
  slave 的 D3-D4 是 bit8-9（UG471 表 3-7，`D1` 先发）；
- 仿真（`ifdef SIMULATION`）：行为级 DDR 移位模型，**输出与硬核完全相同的位流**。

时钟通道用 `10'b0000011111`（先 5 个 1 再 5 个 0），就是像素率的 50 % 方波。

### 4.3 缩放与帧缓存

保持上游结构：256×240×6bit 帧缓存（跨时钟域 BRAM），读侧按分数累加器放大。
帧缓存的**块数**已经不再是 1（现在是三缓冲，见 4.4），但写口/读口和缩放的接口没变：

- 水平：256 → 640（2.5×），`xcnt += 256`，`>= 640` 时 `xx++`；
- 垂直：224 → 480（2.14×），跳过顶部 8 行 overscan，`ycnt += 224`，`>= 480` 时 `yy++`。

**踩到的坑**：上游用 `if (cx == XSTART - 1)` 来提前一拍点亮 `active`。720p 时
`XSTART = (1280-960)/2 = 160`，没问题；480p 下视频填满整宽，`XSTART = 0`，
`XSTART - 1` 在 11 位无符号里下溢成 `2047`，**`active` 永远不亮 → 输出全黑**。
改成 `XSTART_PRE = (XSTART==0) ? 0 : XSTART-1`。

顺带修了对齐：`rdata`（BRAM 读）和 `rgb`（调色板查表）各有一拍延迟，上游用同一拍的
`active` 去闸 `rgb`，图会整体右移 ~2 像素。现在 `rgb` 由延迟两拍的 `active_d[1]` 闸门，
多出来的两拍落在行消隐里（`hdmi.sv` 只在 `cx < 640` 时取 `rgb`），不影响画面。

> **构图已改（`338f67c`）**：默认窗口是 **768×672**（`XSTART=256`、`XSTOP=1024`）、横纵都精确 3 倍、
> 边框纯黑（`BORDER_RGB = 24'h000000`，原来是 `24'h303030`），上下 8+8 行 overscan 涂黑。
> 本节里的 `XSTART=(1280-960)/2=160`、960 宽、4:3 是**旧构图**的历史记录；回退开关 `-DFILL960` /
> `-DFULL224`，取舍见 [docs/scaling-survey.md](scaling-survey.md) 的「落地结果」。

### 4.4 帧缓存：为什么必须三缓冲（消除横向撕裂）

**改动前是什么结构。** 视频通路只有**一块** 256×240×6 bit 帧缓存：PPU 在 `clk_nes` 域写、输出光栅在
`clk_pixel` 域读，中间只有一个分数倍缩放器，两侧**没有任何帧同步**。这块 BRAM 只保证"同一格不会被
同时读写"，不保证"一屏画面来自同一帧"。上游 NESTang（`ref/nestang/src/nes2hdmi.sv`）是同一套单缓冲
结构，所以这里**没有上游修复可以引进**——三缓冲是本仓库相对上游主动多做的一处改动
（`rtl/video/nes2hdmi_out.sv` 头部的 `PORT PATCH (not upstream)`）。

**两边的实际帧率**（不是标称 NTSC 的 60.0988 Hz）：

| 构建 | 源（PPU 光栅） | 输出（HDMI 光栅） |
| --- | --- | --- |
| 720p（默认） | 60.539 Hz = `clk_nes` 21.634615 MHz ÷4 的 dot 时钟，89342 dot/帧 | 60.606 Hz = 75.000 MHz ÷ (1650×750) |
| 480p | 59.719 Hz = `clk_nes` 21.341463 MHz ÷4 | 59.524 Hz = 25.000 MHz ÷ (800×525) |

`clk_nes` 比标称 NES 主时钟高 0.73 %（它是 PLL 的 1125/52，不是 21.477272 MHz），所以源帧率本来就不是
60.0988 Hz。720p 下两者差 0.067 Hz：每一帧的相位差 18.3 µs，**约 14.9 s 漂完一整帧**。于是几乎每个
显示帧都含"上一源帧的上半 + 下一源帧的下半"：画面静止的区域两帧内容相同，看不出来；一有运动就是
一条横贯画面的接缝（也就是"人物移动时出现横带"）。按源帧对齐逐帧比对的采集卡常常看不出这个问题，
显示器上很明显。

**为什么双缓冲不行。** 写侧把一帧填满、发布出去之后**必须立刻**开始写下一帧，而读侧只能在它自己的
`cy == 0` 换 bank——这两个时刻相差一个任意相位 δ（两侧帧率不同，也没有同步）。2 块 bank 时，写侧
要写的那块**恰好**是读侧还在扫的那块，没有第三处可去。用独立协议模型（`sim/tear/`，按上面的实测
速率跑完整漂移周期，原始输出在它的 `results.txt`）量出来：

| 方案 | 撕裂帧（720p / 480p） | 结论 |
| --- | --- | --- |
| 单缓冲（改动前） | 904/904 = 100 % | 基准：几乎每帧都撕裂 |
| 2 bank，每帧无条件翻转 | 98/904 = 10.8 % / 33/306 = 10.8 % | 失败 |
| 2 bank + "目标 bank 忙就不翻转"守卫 | — | 902/903（480p 306/307）个边界被丢弃，画面冻结 |
| 3 bank | 0 / 0 | 通过 |

2 bank 的撕裂不是"偶尔一点点"：模型给出的判据是 δ < max g(L) ≈ 1822 µs（g 是写侧比读侧晚写同一
源行的量），并逐帧核对过——δ 落在窗口内的 98 帧**全部**撕裂、窗口外的 803 帧**全部**干净，所以
约 11 % 是结构性的。守卫那版更糟：2 bank 下"要写的 bank == 正在显示的 bank"按构造几乎恒真
（902/903），而一旦丢弃发布，读侧就永远不会再前进、条件也永远不会变假——这是死锁，不是保守策略。

**三缓冲协议。** `NBANKS = 3`：每块 61440 项 × 6 bit，地址 18 位，bank 基址是 `{bank*15, 12'b0}`
（61440 = 15<<12，地址通路里没有乘法器）。实现在 `rtl/video/nes2hdmi_out.sv`：

- **写侧**（`clk_nes`）填 `wr_bank`。源帧边界（`r_scanline == 511 && scanline == 0`，PPU 的 ClockGen
  每帧恰好产生一拍）把 `wr_bank` 用独热码 `pub_oh` 发布，然后轮转到下一块；新帧的第一个像素已经写进
  新 bank，旧帧不会有一个像素漏进新发布的帧。
- **读侧**（`clk_pixel`）只在 `cy == 0` 采样一次已发布的 bank（`disp_base` 与之一并锁存），整帧只读
  这一块，所以它扫的这一帧里 bank 不会变。
- **握手**：读侧每个 `cy == 0` 翻转 `rd_tgl`，写侧 3 级 FF 同步后做边沿检测得到 `take_evt`/`taken`。
  只有"读侧在上次发布之后取走过一块"时才允许发布，否则跳过这一轮——丢一个源帧（16.5 ms 的重复帧），
  换"绝不写正在显示的 bank"。
- **发布码是独热码**：跨域采到不是恰好独热的值（只可能是新旧混合）时保持当前 bank 不动。少发布一次
  永远安全：写侧在新的一块、读侧在旧的一块，三块里正好错开。
- **菜单（OSD）**：OSD 模式下 NES 核被按在复位里，**没有源帧边界**，所以菜单渲染到"不在显示"的那
  一块，在 `osd_done` 时整帧发布（`flip_pend` 等读侧取走后再发），重绘过程中不会出现半张菜单。
- **上电**：`published_once` 为 0 时强制输出边框色（现在是 `24'h000000` 纯黑，`338f67c` 之前是
  `24'h303030`），避免扫描还没写过的 BRAM；像素域没有复位，bank/valid 寄存器都用上电初值。

**代价。** BRAM 648 Kb → **1458 Kb / 2700 Kb（54 %）**（`RAMB36E1 6/75 + RAMB18E1 69/150`），
LUT 15507 → 15755；时序 `clk_pixel` 90.12 MHz（要求 75.00）、`clk_nes` 44.71（21.63）、
`clk_sdram` 194.25（64.91）全 PASS（以上是三缓冲落地那次构建的数字，取自 `build/game.pnr.log`；
当前 release 构建是 LUT 15625 / `clk_pixel` 84.19 / `clk_nes` 47.96 / `clk_sdram` 164.53，
见 AGENTS.md §3.4），`make DEFS=`（480p）构建同样通过。
（模型当初估计会吃掉约 80 % 的 BRAM，实测 54 %。）

**480p 的速率关系和 720p 相反。** 480p 的输出 59.524 Hz **慢于**源 59.719 Hz，所以"输出总比源快、
写侧永远追不上读侧"这句话是错的。它不影响三缓冲的正确性（模型里 480p 撕裂数同样是 0），但意味着
480p 下"跳过发布"这条路径真的会走：约每 **5.1 s** 丢一个源帧（1/307 ≈ 0.3 % 的帧是重复帧），肉眼
看不出。`sim/tearfix` 默认只跑"输出更快"的方向，`make -C sim/tearfix run480`（`-DTB_FASTSRC`）才是
这个方向。

**验证到哪一步。**

- RTL 级：`sim/tearfix/`（Verilator，真实 DUT + 真实 `hdmi` 光栅，把源帧号写进每个像素）默认 3 bank
  全项 PASS；同一个 bench 用 `-DTB_NBANKS=2` 编（`make -C sim/tearfix run2`）在检查项 [2]/[3] 上
  FAIL，说明这个 bench **确实能检出**这个缺陷；`run480` 覆盖"源比输出快"那一侧并断言丢弃路径真的
  触发过。`make -C sim/tearfix verify` 一次跑完这三种并核对期望。
- 协议级：`sim/tear/` 的独立模型（不例化 DUT，只建模"什么时候写、什么时候读"）还覆盖了假设的
  1080p60、输出只有 30 Hz（写侧比读侧快一倍）、边界只差 0~1 个像素时钟、8 个初始相位等场景，
  三 bank 撕裂数均为 0，双 bank 全部失败。
- 硬件：**前后对比还没有结论性证据**。当时选的测试场景自带滚动接缝（游戏自己的背景滚动），和帧缓存
  的接缝混在一起无法区分；补做的 A/B（单缓冲位流 vs 三缓冲位流、同一场景，用 `tools/cap_burst.sh`
  抓时间序列、`tools/tear_check.py` 判"接缝是否逐帧连贯漂移"）**尚未完成**。所以现在的结论是
  "RTL 级已证明、硬件待确认"，不是"硬件上量过了"。
- 回归：`tools/sweep_games.sh` 连跑两次，31 项仍是 29 出画面 / 1 错误页 / 1 黑屏，与基线一致。

**顺带改掉的过期时钟注释。** `top.v` 里原来写着 25.1786 MHz（`clk_pixel`）/ 21.4939 MHz
（`clk_nes`），那是早期 PLL 参数的值；实际 720p 是 75.000 / 21.634615 MHz、480p 是
25.000 / 21.341463 MHz。同一次改动一起改正了，`nes2hdmi_out.sv` 头里 25.1786 / 251.8 Mbit/s 的
说法也换成了本节的值。

另：README「资源与时序」、本文第 9 节末尾和 AGENTS.md §3.4 里那几张资源表都是三缓冲**之前**某次
构建的快照，彼此本来就不一致（LUT 15578 vs 15589），这次没有跟着改；要比资源/时序，以你自己的
`build/game.pnr.log` 为准。

---

**实测证据（2026-11，同一块板子、同一张 SD 卡、同一组按键序列）**：游戏画面上的撕裂幅度只有「一帧运动」，
约 1 个 NES 像素（720p 下 3.2 输出行），铺在一个 2–6% 宽度的精灵上，低于场景自身的内容噪声，
逐行差分做不出可判定的前后对比（多组场景、上千帧实测为负结果，`tools/tear_check.py`）。
真正能判定的是**菜单重绘**：一次重绘整帧改写 256×240（6 万多个像素），单缓冲下必然与扫描打架。

| 构建 | 抓到的重绘帧 | 出现「两行同时高亮」的帧 | 出现半张高亮条的帧 | 异常率 |
| --- | --- | --- | --- | --- |
| 单缓冲（旧） | 114 | 3 | 1 | **4/114 = 3.5%** |
| 三缓冲（现） | 105 | 0 | 0 | **0/105** |

「两行同时高亮」在不撕裂时不可能出现（旧选中行还没扫完、新选中行已经写进去）。对照图见
`docs/images/tear-ab.png`。这组数字是本修复的**硬件侧结论性证据**；游戏画面那组只能算「未观察到」，
不能当作证据。

## 5. 工具链：一串「yosys/Verilator 说不行」的坑

| 现象 | 原因 | 解法 |
| --- | --- | --- |
| `T65_ALU.v:58 syntax error` | T65 用了 SV `package` + `import t65::*` | 全流程先过 **`sv2v`**，再 `read_verilog` |
| `tri0 ... syntax error` | **yosys 0.67 根本不支持 `tri0`/`tri1` 网类型** | sv2v 产物里 `sed s/\btri[01]\b/tri/g`（`tri0` 的弱下拉在没有 mapper 使能时才有意义，而恰好只有一个 mapper 使能，所以无害） |
| `Y port signal already driven` | `cart.sv` 用一堆 mapper 的 `inout` + `22'hz` 拼同一根总线 | **`proc; tribuf -logic` 必须在 `opt` 之前跑**，把多驱动总线合并成优先级 mux |
| `unexpected TOK_REAL` | hdl-util/hdmi 里 `real'(...)` 转换 | 把 `VIDEO_RATE` / `VIDEO_REFRESH_RATE` 从 `real` 改 `int`（只用于音频 ACR 包整数运算）；`$clog2(real'(x)*1.1)` 改 `$clog2((x*11+9)/10)` |
| Verilator: `Duplicate declaration of signal 'prg_allow'` | `Mapper28` 里 `output prg_allow` 和 `wire prg_allow;` 重复（Verilog-2005 合法，SV 报错） | 删掉那行 `wire` |
| Verilator `--timing` 下时间不走 | **`eval()` 只处理当前时刻的事件**，主循环必须自己推时间轮 | `while (true) { top->eval(); if (!top->eventsPending()) break; ctx->time(top->nextTimeSlot()); }` |
| 仿真时间差 1000 倍 | `VerilatedContext::time()` 的单位是设计里最细的 timeprecision（这里是 **1 ps**），不是 ns | 用 `time()/1e9` 当毫秒 |
| Verilator 报 T65 类型未声明 | 编译顺序：`package` 必须先于使用它的 module | 把 `T65_Pack.v` 排在源文件列表最前面 |
| `mappers/JYCompany.sv:201` 位宽警告 | `2'b011` 截断，上游笔误 | 无害，保留（不偷偷改语义） |

### 5.1 IP 的仿真模型

`SIMULATION` 下 `clk_gen.v` 走行为分支，但 `OBUFDS` 还是被例化，所以
`sim/full/xilinx_sim_models.v` 给了 `OBUFDS` / `BUFG` 的空壳（`O=I, OB=~I`）。

### 5.2 为什么要两套仿真

- `sim/full/`：例化**最终那个 `top`**（`top.v` 全层级：SD/FAT32/菜单 + SDRAM 卡带 +
  视频通路），**验证整个移植** —— 出 PPM 帧、检查 CEA-861 光栅、检查 ROM 装载状态。
  这是「能不能开机」的证据。
- `sim/`：例化 vendored 内核 + **上游 `sdram_sim.v`**，**验证内核本身**
  —— blargg `instr_test-v5` 16 个子测试全过、两轮 355 帧校验和 0 差异。
  这是「CPU/PPU/mapper 对不对」的证据，而且能跑大 ROM（不受 BRAM 限制）。

两者互补：前者证明我的胶水对，后者证明搬来的内核对。

---

## 6. 手输入

SNES 协议：LATCH 拉高 ≥12 µs → 16 个时钟（各 6 µs 高/低）→ 每拍在**下降沿**采样。
位序 `B Y Select Start Up Down Left Right A X L R` + 4 个 1，低电平有效。
详见 [rtl/input/README.md](../rtl/input/README.md)（含 ASCII 接线图和自检 testbench）。

映射到 NES：NES 手柄是 A,B,Select,Start,Up,Down,Left,Right 串行移出，所以

```
nes_btn[0] = SNES Y | SNES A   → NES 的 A
nes_btn[1] = SNES B            → NES 的 B
nes_btn[2..7] = Select,Start,Up,Down,Left,Right
```

上游 NESTang 是 `{joy1[7:2], joy1[1], joy1[0]}`，即 **Y → NES A、B → NES B**。
我保留了 Y→A 的习惯（SNES 上 Y 和 A 的物理位置与 NES 的 A 对应），但把 SNES A 也 OR 进 NES A，
免得按 A 没反应。

关于极性：`nes.v` 的 `joypad1_data[0]` 是 **1 = 按下**（主机侧会把卡带的原始低有效电平反相），
`pad_input.v` 输出也是 1 = 按下，两者一致。

**上板才发现的坑**：`pad_data`（Y18）在真手柄上是开漏线，上拉在 pad 里；nextpnr-xilinx **静默忽略
XDC 的 `PULLUP` 属性**，于是不接手柄时这根线悬空，噪声会被解码成一串幻影按键。`Makefile` 在布线后
对 fasm 做后处理，强制 `LIOB33_X0Y23.IOB_Y0.PULLTYPE.PULLUP`。细节见 [input-bridge.md](input-bridge.md)。

---

## 7. 上板前如果想改点什么

| 想改 | 改哪儿 |
| --- | --- |
| 帧率/分辨率 | `rtl/board/clk_gen.v`（PLLE2 参数）+ `rtl/video/nes2hdmi_out.sv`（`FRAMEWIDTH/FRAMEHEIGHT`、`XSTART/XSTOP`）+ `constr/*.xdc` 的时钟周期 |
| A/B 键位 | `rtl/board/top.v` 的 `nes_btn` |
| 手柄引脚 | `constr/i9plus_game.xdc` 的 `pad_*` |
| 换游戏 | 放到 SD 卡 `/roms/NES/`，开机菜单里选；**不用重新综合**（见第 9 节） |
| 卡带上限 | `boot_ctrl` 的 PRG ≤ 512 KB / CHR ≤ 256 KB 门槛（`loader_flags[10:8]`/`[13:11]`）；SDRAM 卡带容量见 [sd-card.md](sd-card.md) |
| 修上游那个 PPU 背景色 bug | `rtl/vendor/nestang/ppu.v` 的 `pram_addr` 一行（见 README 已知限制 6） |

---

## 8. 上板 bring-up 实录（写给以后调不通的自己）

按这个顺序查，每一步都能把范围砍一半：

1. **JTAG**：`make detect` 应报 `0x362c093`。报 0 devices 先查排线插实和供电
   （这块板子排线没插到底就会这样）。
2. **位流在跑**：`led[0]` 心跳。不闪 = 没配置成功。
3. **PLL 锁了没**：`led[1]`（正式版）直接指示 `LOCKED`。**这一步最容易被跳过** ——
   时钟死掉时，ROM 装载逻辑可能看起来"完成"了（因为复位一直拉着，`loading` 恒 0，
   条件恰好成立），LED 会骗人。
4. **时钟对不对**：`make DEFS="-DRES_720P -DCLK_SELFTEST"`，看 `led[0]`/`led[1]` 两个 1 Hz
   闪灯是否同步。
5. **卡带装载**：SD 正常时开机先出现 `NES SD LOADER` 菜单，选中后 `led[2]` 亮 + `led[3]` 灭；
   没卡/卡读不出会先显示 4 秒 `CARD ERROR`，再回退到内置 ROM（板子不会变砖）。
6. **HDMI**：拿**采集卡**而不是显示器验 —— `./tools/cap.sh` 从 `/dev/video2` 抓一帧到
   `/tmp/fpga_cap.png`，并打印颜色数（≤2 色就是黑屏）。教训是这块 1080p 显示器连卖家 Vivado 位流都不收，
   如果一开始就用采集卡，能省掉好几轮"是不是我们代码错了"的排查。
   `ref/vendor_bitstreams/` 里留了卖家的 Vivado 位流，专门用来做这个对照实验。

另外：`openFPGALoader -f` 不要再额外传 `--write-flash`（1.2 版三个模式互斥，多传一个直接报错）——
`fpga_hello` 里那条 `make flash` 就是因为这个从来没跑通过。

---

## 9. 后续：SD 卡加载与 SDRAM 卡带

游戏不再烧进位流了。板子开机先进屏幕上的 `NES SD LOADER` 菜单，列出 SD 卡 `/roms/NES/*.nes`
（名字 + 右对齐的大小列、可滚动、Up/Down/Enter 选择），选中后把该 ROM 在运行时载入 **SDRAM 卡带**，
**换游戏不用重新综合**。位流里仍留一个小 ROM（`rom_feeder.v` + `roms/game.nes`），只在卡缺失/读不出
时兜底，所以板子不会变砖。也就是说「挑一个 ROM 编进位流再重建」已经不是正常玩游戏的流程
（只剩兜底 ROM 还走这条路）；第 2 节只作为 BRAM 阶段的记录保留。

存储侧：`top.v` 的 `u_cart` 现在是 `rtl/sdram/cart_sdram_wide.v`，卡带就存在核心板那颗 `M12L64322A`
里；控制器 `rtl/sdram/sdram_ctrl.v` 由上游 `sdram_nes.v` 移植而来，`rtl/sdram/sdram_clkgen.v` 是第二个 CMT，
从 `clk_nes` 生成 `clk_sdram = 64.9038 MHz = 3 × clk_nes`（只有整数比才精确 —— 第 3 节那两条经验
「反馈必须闭环」「反馈 BUFG 不挂逻辑」在这里又原样用了一遍）。容量 **512 KB PRG + 480 KB CHR +
16 KB RAM（≈1012 KB 可用）**；不过 `boot_ctrl` 仍按老门槛只接受 PRG ≤ 512 KB / CHR ≤ 256 KB 的镜像，
CHR 的 480 KB 还没吃满。`rtl/board/cart_mem.v`（BRAM 版）和 `rtl/board/cart_sdram.v`（更早的
SDRAM 映射，SRAM 与 CHR-RAM 有 2 KB 别名 bug）**都已退役、不再例化**，只留作参考；BRAM 版的硬上限
就是 2.5 节那个 ~192 KB。

新代码树：`rtl/sdcard/`（卖家 SPI SD 驱动 + 自研 FAT32 只读，支持 MBR 和 superfloppy）、
`rtl/osd/`（`osd_text.v` + `font.hex`，菜单渲染约 440 LUT、不用 BRAM）、`rtl/board/boot_ctrl.v`
（开机状态机：SD 初始化 → FAT32 扫描 → 菜单 → 载入 → 运行，带超时和回退）、`rtl/sdram/`，以及
`sim/{sdcard,fat32,osd,sdram,integration}/`。上板验证的主手段是 `tools/cap.sh`（采集卡抓帧，不用显示器）；
无人值守回归用 `tools/espkeys.sh` 往 UART 按键协议里注入按键（固件在 `mcu/esp32s3_usb_bridge/`，
也能从 PC 驱动）。这条线上后来踩的坑（FAT32 必须有 MBR 解析、扇区看门狗在菜单空闲时仍计数导致
加载必失败等）以及当前卡带映射，都写在 [sd-card.md](sd-card.md)；输入侧的上拉和 ESP32-S3 host 模式
VBUS 两个坑见 [input-bridge.md](input-bridge.md)。

当前构建的资源与时序（720p 默认构建 = 768×672 构图，commit `338f67c`，取自 `build/game.pnr.log`）：
`SLICE_LUTX` 15625/32600（47%）、`SLICE_FFX` 6799/65200（10%）、`CARRY4` 694/8150（8%）、
`RAMB36E1` 6/75、`RAMB18E1` 69/150、`OSERDESE2` 8/250、`PLLE2_ADV` 2/5；`clk_pixel` 84.19 MHz
（要求 75.00）、`clk_nes` 47.96 MHz（要求 21.63）、`clk_sdram` 164.53 MHz（要求 64.91），全部 PASS。
卡带已经不占 BRAM，BRAM 里只剩视频帧缓存、兜底 ROM 和几个小 FIFO。
