# 缩放方案调研：240 行源 → 720p 输出

本文回答一个问题：**同类项目怎么处理「NES 240/224 行源 → 720p/1080p 输出」而不出现我们遇到的
伪影？** 只收能读到实现或官方文档的源，博客观点不采。文中每条判断都带出处（URL 或 `文件:行`）。

调查时间基准：2026-11-26。硬件侧本轮**没有上板、没有烧写**，所有结论要么来自代码/文档，要么来自
本仓库已有的实测记录。

---

## 落地结果（2026-11-26，commit `338f67c`）

本文写完当天就按「选项 A」落地了，并且把「960 还是 768」定成了 768（8:7）：

* **构图**：1280×720 里 **768×672 画面居中**（`XSTART=256`、`XSTOP=1024`、`XWIN=768`）。水平 256 → 768、
  垂直 224 → 672 **都是精确 3 倍**，两个方向都没有分数相位。
* **上下留边**：240 条扫描线全部参与映射，但源行 0..7 与 232..239（overscan）在扫描时被涂成边框色，
  所以真实画面是 224×3 = 672 行，上下各 24 行边框。
* **边框**：`BORDER_RGB` 由 `24'h303030` 改成 `24'h000000`，左右柱与上下留边同色（纯黑）。
* **宽高比**：768/672 = **8:7**（§6 的 nesdev 推导），像素为方（PAR 1:1）。§0/§6 里「现在这两种模式的
  水平都比 8:7 更宽」只能读作**落地前**（960 宽、PAR 1.25）的状态。
* **水平插值（选项 B）没有做**：它的理由只是水平 3.75× 的非整数相位；改成精确 3× 之后水平没有相位可插，
  做了也是 no-op。
* **回退开关**：`-DFILL960`（回 960 宽 / 4:3 / 水平 3.75×）、`-DFULL224`（回 224 行 / 垂直 3.214×）。
  只在对比旧行为时编译，发布位流不带。

下文 §0 / §1 / §6 里所有「960 宽、4:3、水平 3.75× 非整数」的叙述都按**落地前**读；调研本身的比较与
引用没有改动。

---

## 0. 先纠正一个前提：我们现在的 FULL240 输出，其实就是「整数 3 倍 + 上下留边」

这一点决定了后面所有选项的价值排序，先算清楚。

`rtl/video/nes2hdmi_out.sv` 的 `-DFULL240` 分支：`SRC_H=240`、`Y_OFFSET=0`
（`rtl/video/nes2hdmi_out.sv:104-107`），垂直累加器 `ycnt += 240`、比较 `FRAMEHEIGHT=720`
（`rtl/video/nes2hdmi_out.sv:469,491`），按与 224 模式同一套累加器约定（`yy(L)=floor(14L/45)`，
已在硬件上核过、0/390 不匹配），240 模式下就是 `yy(L) = floor(L*240/720) = floor(L/3)`，每源行
**恰好 3 条输出行**；同时 `rdata_row < 8 || rdata_row >= 232` 的像素被替换成边框色
（`rtl/video/nes2hdmi_out.sv:106-107,562-570`，`BORDER_RGB = 24'h303030` 见 `:555`）。

于是实际画面是：

```
输出行   0.. 23  (24 行)  边框色      ← 源行 0..7  ×3
输出行  24..695  (672 行) 真实画面     ← 源行 8..231 ×3  (224 行)
输出行 696..719  (24 行)  边框色      ← 源行 232..239 ×3
```

而「裁掉上下各 8 行、按 3 倍整数放大、在 720 里居中留边」的方案给出的是
`224×3 = 672` 行画面 + 上下各 `(720-672)/2 = 24` 行边框——**逐行完全相同**。也就是说，
`-DFULL240` 已经不只是「消除了分数缩放」，它输出的就是 MiSTer 整数缩放派、Nt mini 5x 裁剪派
所主张的那个画面（见 §2、§4）。剩下的观感问题（灰边、观感「不太好」、左侧黑条）不是缩放比造成的，
而是**构图与呈现**造成的。这是本文最主要的结论，也是下面选项排序的依据。

顺带记一个此前没写进文档的数字：**水平方向也不是整数**。`XWIN=960`、`SRC_W=256`，所以
`xx = floor(4·cx/15)`，即 256 → 960 = **3.75×**（周期 15 个输出列，宽度按 4,4,4,3 循环，
`rtl/video/nes2hdmi_out.sv:122-124,468-486`）。这一点在 §4 的选项 B 里会用到。
（落地时窗口改成了 768 = 精确 3×，这个 3.75× 的相位已经不存在；见文首「落地结果」。）

---

## 1. 对照表

「垂直缩放方法」一列只写能读到代码或官方手册确认的东西；读不到就写「未公开」。

| 项目 | 输出 | 垂直缩放方法 | 接受的伪影 | overscan / 宽高比处理 | 选项名与默认值 |
| --- | --- | --- | --- | --- | --- |
| **MiSTer（ascal + NES 核）** | 用户可选，默认 `video_mode=0` = 1280×720@60 | 由 HPS 侧 ascal 做任意比例缩放；滤波器可选 Nearest / Bilinear / Sharp Bilinear / Bicubic / **4 抽头 polyphase（水平、垂直各自独立）** | 默认（`vscale_mode=0` + NearestNeighbour）**接受**不均匀行距，官方描述为「垂直滚动时可能出现闪烁」 | NES 核默认裁到 **224 行 / 256 点**；也可选 240 行、显边框、全显；宽高比默认 **8:7 PAR**（DAR 64:49） | `vscale_mode`（默认 0=铺满高度；1=整数；2=0.5 步；3=0.25 步；4/5=改写输出分辨率保整数）；NES 核 `Overscan`（默认 Normal）、`Aspect ratio`（默认 Original）、`Vertical Crop`（默认 Disabled）、`Scale`（默认 Normal） |
| **MiSTer direct_video** | 核心原始速率经 HDMI 口（**非标 HDMI**），外接 DAC 转模拟 15 kHz | 不缩放 | 依赖外部显示器/CRT | 与核心原生一致 | `direct_video=1`；`forced_scandoubler=1` 把 15 kHz 变 31 kHz |
| **Analogue Nt mini Noir** | HDMI 仅 480p/576p/720p/1080p（50/60）；240p/480i 只在模拟口 | 整数倍为主，另有 **4.5× Height（仅 1080p）** 这种非整数档；可开/关 **H、V 插值** 来柔和边缘 | 手册明说非整数倍时最近邻会出现不均匀像素，插值可「消除滚动背景的闪烁」 | 显示全部 **256×240**（PAL 252×239）；`Cropping` 每边 0–32 像素；`Screen Size`：1:1 / Square Pixels / 4:3 for 16:9 / 4:3 for 16:10 / 4× / 4.5× / 5× Height | 手册「Video」子菜单；5× 垂直 = 256×216 |
| **MiST NES 核（mist-devel/nes）** | 512×240 画面、262/312 行 = **240p 15 kHz** 原生速率；框架可 scandoubler 到 31 kHz | 不缩放（水平 2×、垂直 1×） | 交给显示器 | `Hide overscan` 选项裁掉 6 上 / 10 下 / 左右 20、16 点；**默认关** | `O7,Hide overscan,OFF,ON;`（默认 OFF） |
| **fpganes（strigeus）** | VGA 682×524 光栅、**512×480** 画面 | 水平 2×、垂直 2×（纯整数） | 无缩放伪影 | 不裁；`border` 信号可画 1 px 白框 | 无（`vga.v` 里写死） |
| **NESTang 上游（本仓库的起点）** | 1280×720p60 | 224 → 720（3.214×）分数最近邻 | 就是我们原来的条纹问题 | 跳过顶部 8 行；按 4:3 处理 | 无选项（写死） |
| **本项目 224 行模式（旧）** | 1280×720p60，窗口 x=160..1119 | 224 → 720（3.214×，`yy=floor(14L/45)`） | 行高 3/4 交替 → 竖向滚动时横条纹爬行 | 跳过顶部 8 行；4:3 窗口填满 | 无选项 |
| **本项目 FULL240（落地前的中间方案）** | 同上 | 240 → 720（**精确 3×**），8+8 行涂边框色 | 无缩放伪影；代价是上下各 24 行边框 + 丢 16 行内容 | 不裁；4:3 窗口填满，PAR=1.25 | `-DFULL240` |
| **本项目（落地后，当前默认）** | 1280×720，画面 768×672 居中 | 240 → 720（**精确 3×**），上下各 8 行涂黑 | 无缩放伪影；代价是左右各 256 列 + 上下各 24 行留边 | 768×672，8:7，PAR=1.0，纯黑边框 | 默认；`-DFILL960` / `-DFULL224` 回退 |

---

## 2. MiSTer：默认到底做了什么

MiSTer 把「源帧」和「输出」彻底解耦：核心只输出原生速率并上报一条宽高比（`VIDEO_ARX/ARY`），
由 ARM 侧 HPS 决定输出模式和缩放参数，实际缩放发生在 FPGA 里的 `ascal`（Avalon Scaler，
TEMLIB 2018-2020）。

**vscale_mode 的语义**（`Main_MiSTer/MiSTer.ini:12-17`，commit `f739cc4`）：

```
vscale_mode=0   ; 0 - scale to fit the screen height.
                ; 1 - use integer scale only.
                ; 2 - use 0.5 steps of scale.
                ; 3 - use 0.25 steps of scale.
                ; 4 - integer resolution scaling, use core aspect ratio
                ; 5 - integer resolution scaling, maintain display aspect ratio
```

默认值是 **0**：全局 `cfg_t cfg` 零初始化（`Main_MiSTer/cfg.cpp:616`），`VSCALE_MODE` 声明为
`UINT8, 0, 5`（`cfg.cpp:64`，min 0 / max 5），没有别处赋默认值 → 0。0 的官方描述里直接写了我们
遇到的症状：**「Some possible shimmering during vertical scrolling」**（`MiSTer-devel/Scripts_MiSTer`
的 `ini_settings.sh:92`）；wiki 对应条目见
<https://github.com/MiSTer-devel/Wiki_MiSTer/wiki/Configuration-Files>
（`vscale_mode=0` scale to fit the screen height，`=1` integer only）。

模式 4/5 值得单独记一笔，因为它是「**不改缩放比，改输出分辨率**」这条路：`video_resolution_adjust()`
（`Main_MiSTer/video.cpp:3010-3090`）在 `vscale_mode>=4` 时用核心帧高算出一个整数倍，重新
`video_calculate_cvt()` 出一套 CVT 时序并重设 PLL——即输出 1344p 而不是 1440p，让垂直比例变成精确整数，
剩下的交给显示器。这正是我们在 720p 上做不到的事（720/224 不是整数，而 720 是不可改的固定输出）。

**默认滤波器是最近邻**。`cfg` 零初始化 → `scaler_flt[0].mode = 0`
（`Main_MiSTer/video.cpp:686-700` 的 `loadScalerCfg()`，以及 `:600` 的 `spi8(scaler_flt[0].mode)`），
而 ascal 的 `MODE[2:0] = 000` 就是 Nearest（`Template_MiSTer/sys/ascal.vhd:83-100`，commit `d6324f2`）。
官方文档也这么写：「By default "Video Filter:" is set to "NearNeighbour"」
（<https://mister-devel.github.io/MkDocs_MiSTer/basics/video/>）。

**所以 MiSTer 的默认体验就是我们在 224 行模式下遇到的那一类问题**：任意分数垂直缩放 + 最近邻。
它没有偷偷替用户做主，只是把选择权交出来，并且把「整数」「半步」「四分之一步」做成了全局开关。

### 非整数模式下会做 polyphase / 双线性吗

会，而且**垂直方向是独立的一路**。ascal 有 `o_h_poly_mem` / `o_v_poly_mem` / `o_a_poly_mem` 三组
系数存储器（`ascal.vhd:1020-1022`），水平在 `HSCAL`、垂直在 `VSCAL` 里各有一份
`Apply Polyphase` 流水（`ascal.vhd:2696`、`:2980`）。系数结构是：

* **4 个抽头**，每个 **10 bit 有符号**：`poly_tdw : unsigned(39 DOWNTO 0)`
  （`ascal.vhd:1039`），写入时按 `9+10*(3-i) DOWNTO 10*(3-i)` 拆成 t0..t3（`ascal.vhd:2514-2520`），
  记录类型 `poly_phase_t` 是 `t0,t1,t2,t3 : signed(9 DOWNTO 0)`（`ascal.vhd:1005-1010`）。
* 相位表深度 `2**FRAC`，`FRAC` 泛型范围 4..8、**默认 4**（`ascal.vhd:127`），即默认 16 个相位；
  HPS 侧固定按 256 相位管理并做 `scale_phases()` 复制（`Main_MiSTer/video.cpp:387-420` 的
  `N_PHASES=256` 与 `FilterPhase{t[4]}`），核心若声明高精度支持则按 10 bit 全 256 相下发
  （`video.cpp` 的 `send_phases()`，`full_precision` 时 `skip=1`）。
* 乘法代价：`poly_calc()` 上方注释写 **「6 DSP 18*18 + 18*18」**（`ascal.vhd:1052`），每一步处理
  R、G、B 三个通道各 4 抽头。
* 官方 wiki 的定位：「The commercial VIP scaler implements a generic 4 tap, 16 phase polyphase filter.
  The open source ASCAL scaler that MiSTer uses now implements the same type of filter」
  （<https://github.com/MiSTer-devel/Wiki_MiSTer/wiki/HDMI-Scaler-Custom-Filter-Coefficients>）。
  同一页给了完整的 16 行系数示例（T0..T3，范围 −128..128）。

关键取舍在这里：**垂直滤波器默认跟随水平滤波器**。`set_vfilter()` 里
`if (scaler_flt[VFILTER_VERT].mode) vert_flt = VFILTER_VERT; else vert_flt = VFILTER_HORZ;`
然后 `send_video_filters(horiz, vert_flt, ...)`（`Main_MiSTer/video.cpp:600-609`）。也就是说，
用户一旦选了「Interpolation (Sharp)」这类系数文件，**水平和垂直同时**被 4 抽头滤波，非整数垂直
缩放的硬台阶就变成平滑过渡；想只做水平、垂直保持最近邻，要用名字带 `NN` 的系数集或单独设
`vfilter_vertical_default`（同一 wiki 页：「Some people set MiSTer to scale to do integer scaling for
the vertical upscaling (by setting vscale_mode=1)... you can use the "NN" filters that only enable
interpolation for horizontal scaling」）。

### NES 核的选项与默认值

`NES_MiSTer/NES.sv`（commit `cf7fe6c`）的 `CONF_STR`：

| 选项 | 定义（`NES.sv`） | 条目 | 默认 |
| --- | --- | --- | --- |
| Overscan | `status[68:67]` | `P1O[68:67],Overscan,Normal,Vertical Overscan,Borders,Everything` (`:104`) | **Normal**（第一项） |
| Aspect ratio | `status[19:18]` | `P1OIJ,Aspect ratio,Original,Full Screen,[ARC1],[ARC2]` (`:94`) | **Original** |
| Vertical Crop | `status[5]` | `d6P1O5,Vertical Crop,Disabled,216p(5x)` (`:101`) | **Disabled** |
| Crop Offset | `status[38:35]` | `d6P1o36,Crop Offset,0,2,4,8,10,12,-12,...` (`:102`) | 0 |
| Scale | `status[40:39]` | `P1o78,Scale,Normal,V-Integer,Narrower HV-Integer,Wider HV-Integer` (`:103`) | **Normal** |

`Overscan` 四档的实际含义在 `rtl/video.sv:205-226` 写得很直白：

```
2'b00: // Normal, trim to 224 lines, 256 dots
2'b01: // "full" trim to 240 lines, 256 dots
2'b10: // show border trim to 240 lines, 282 dots
default: // Just show everything for the masochists
```

即 **默认裁掉上下各 8 行，只出 224 行、256 点**。「Scale」是核心主动声明整数缩放偏好
（`sys/video_freak.sv` 的 `SCALE` 输入，语义见
<https://github.com/MiSTer-devel/Wiki_MiSTer/wiki/sys---video_freak>：0 normal、1 V-integer、
2 HV-Integer-、3 HV-Integer+、4 HV-Integer）。

---

## 3. 原生速率（不缩放）这条路

三种做法，结论不同：

**（a）MiSTer direct_video：把原生速率从 HDMI 口硬发出去，接 DAC。** 官方文档明说这**不是标准
HDMI**，「MiSTer will not work with your HD TV or monitor while this mode is enabled」
（<https://mister-devel.github.io/MkDocs_MiSTer/advanced/directvideo/>）。RetroRGB 的解释是
「super resolution 240p」：水平信号加宽到足以让 HDMI 芯片识别，垂直仍是 15 kHz（举例 1174×253）
（<https://retrorgb.com/mister-240p-over-hdmi.html>）。要点：这条路是**为了外接 DAC 去 CRT**，
不是给普通 HDMI 显示器用的；它靠的是 HDMI 发送芯片不检查垂直时序。

**（b）核心直接出 240p/480p 给 CRT 或外部倍线器。** MiST NES 核就是这一类：画面 512×240
（水平 2×、垂直 1×）、262/312 行 = 15 kHz（`mist-nes/src/video.sv:175-178`，commit `c276b36`），
框架可选 scandoubler 变 31 kHz；fpganes 更进一步，直接固定 682×524 光栅、512×480 画面
（`fpganes/src/vga.v:15-23`，commit `bb36b11`），垂直 2× 整数。

**（c）HDMI 最低只到 480p。** Analogue Nt mini Noir 的手册：HDMI 口「480p, 720p, or 1080p modes
with a refresh rate of either 50 or 60Hz」，240p/480i 只能走模拟口（要求显示设备支持 15 kHz
行频）——所以它在 HDMI 上**根本不给 240p 选项**（`Analogue Nt mini Noir Reference Manual 3.1`，
<https://assets.analogue.co/pdf/43f6ded449cb3a8c04419ae0f36b32d0/Analogue+Nt+mini+Noir+Manual+3.1.pdf>）。

**对我们的意义。** 我们的像素时钟被锁在 75.000 MHz（`rtl/board/clk_gen.v:24-34,106-109`：
VCO 1125 MHz，CLKOUT1/3=375 MHz 作 5×，CLKOUT2/15=75 MHz），输出光栅 1650×750，几何上就是
720p；采集卡与目标显示器也只会锁 1280×720。要走原生速率，得另外造 15 kHz 时序（6.14 MHz 级像素
时钟，CEA-861 不认，普通 HDMI sink 多半不锁），并且等于放弃现有采集验证链路。这条路在本项目上
不可行，只能作为「将来若接 CRT / 换 DAC」的方向记一笔。

---

## 4. 用小型 FIR/polyphase 解决非整数垂直缩放：有没有现成实现

**有，而且就一个够用的：MiSTer ascal 的垂直 polyphase。** 参数（上一节已列，此处只归纳成本）：

| 项 | 值 | 出处 |
| --- | --- | --- |
| 抽头数 | 4 | `ascal.vhd:1005-1010`、`:2514-2520` |
| 系数位宽 | 10 bit 有符号 | 同上（`signed(9 DOWNTO 0)`） |
| 相位数 | `2**FRAC`，`FRAC` 4..8，默认 4（16 相）；HPS 侧按 256 相管理 | `ascal.vhd:127`、`Main_MiSTer/video.cpp:387-420` |
| 乘加代价 | 每轴「6 DSP 18*18 + 18*18」（R/G/B 各 4 抽头） | `ascal.vhd:1052` |
| 系数来源 | 外部（HPS 经 SPI 写 `o_v_poly_mem`），可在运行时换 | `ascal.vhd:232-240,2509-2536` |
| 行缓冲 | ascal 在输出侧有 4 条 `OHRES` 宽的行缓冲（`o_line0..3`），帧缓存放在外部 SDRAM/DDR | `ascal.vhd` `OLBUF` 段（`o_line0(o_wadl MOD OHRESL)` 等） |

**直接照搬到我们的约束上，代价比 MiSTer 小得多**，因为我们的两个比例的分母都很小：

* 垂直 224 → 720 = **45/14**。相位只在 `k/45`（k=0..44）上取值，也就是**只需要 45 组垂直系数**
  （45×4×10 bit = 1800 bit，一个 45×40 的分布式 RAM 就够）。
* 水平 256 → 960 = **15/4**，相位 15 种（15×4×10 bit）。
* 而我们需要的行缓冲只有 256 像素宽（源域，不是 960 宽的输出域）：若在 6 bit 索引域做混合，
  一条行缓冲 256×6 bit = 1.5 Kb；若在 RGB 域做，256×24 bit = 6 Kb。四条也就 24 Kb 量级，
  相对当前 1458 Kb 已用 / 2700 Kb 总量（`build/game.pnr.log:389-390`：`RAMB36E1 6/75`、
  `RAMB18E1 69/150`，即 6×36+69×18 = 1458 Kb）可以忽略。

**它是否真能消掉「爬行条纹」这种知觉？证据都说「减轻、不是消除」。**

* Analogue 手册对同类选项的描述：「These options are useful with horizontal and vertical pixel sizes
  which are not an integer multiple of 256 and 240, respectively. These modes subtly blend the edges
  of pixels to make uneven nearest-neighbor scaled pixels less noticeable. It can also eliminate
  shimmer in scrolling backgrounds on LCD displays.」（同一 PDF，`Disable H and V Interpolation` 条目）
* MiSTer 官方把「非整数 + 插值」当作可用但不最优的组合：`vscale_mode=2/3` 的描述是
  「greatly reduces shimmering issues (although not all of it)」
  （<https://mister-devel.github.io/MkDocs_MiSTer/advanced/videoscaling/>）。
* 社区实践普遍仍推荐整数：`vscale_mode=1` 的官方一句话是
  「No shimmering during vertical scrolling, optimal for scanlines」（`ini_settings.sh:93`）。
* 另有旁证说明「非整数混叠」不是靠滤波就能完全消除的物理现象：MiSTer 论坛
  <https://misterfpga.org/viewtopic.php?t=1495> 里 deepthaw 的说法是「Integer scaling is fantastic to
  prevent shimmering on vertical scrolling in all games」，而 aberu 把机制算给了出来：多出来的像素
  必须被摊到整屏，因此「you will see not only a weird effect when moving vertically, but you will
  also see unevenly sized scanlines」。

顺带一条常被忽略的同源问题：**即使垂直整数，水平非整数也会闪**。MiSTer 论坛
<https://misterfpga.org/viewtopic.php?t=8754>：「Some systems, such as the SNES, use non-square pixels.
So even with vertical integer scaling, you'll have non-integer scaling on the horizontal axis. ...
select Interpolation Only. This will soften the pixels slightly, but will fix any shimmering.」
我们的水平正好是 3.75×（§0），这条直接适用。

**没有找到的**：除 ascal 之外，没有找到第二个可以直接拿来用的开源「垂直 polyphase 视频缩放器」实现。
检索到的其它东西性质不同：`freecores/video_stream_scaler` 只有 bilinear / nearest
（<https://github.com/freecores/video_stream_scaler>）；10xEngineers 的
「Polyphase Video Scaler」（4–12 抽头、64 相、AXI4-Stream）是商业 IP，不可直接用
（<https://10xengineers.ai/polyphase-video-scaler/>）。所以真要抄，抄 ascal 的结构。

---

## 5. overscan：别人怎么处理 0..7 / 232..239

事实基线（第一次被写进 wiki 的地方）：NES PPU 始终产生 256×240，但「very few NTSC TVs display much
if any of the picture outside the center 256x224 pixels」，所以厂商把 256×224 当 action safe，
把 224×192 当 title safe（<https://www.nesdev.org/wiki/Overscan>，经
<https://web.archive.org/web/2023/https://www.nesdev.org/wiki/Overscan> 读取）。

社区共识是**默认裁 8/8，但给开关**，不是「一律裁」也不是「一律不裁」：

| 实现 | 默认 | 可选 | 出处 |
| --- | --- | --- | --- |
| MiSTer NES 核 | **裁到 224 行 / 256 点** | 240 行、显左右边框（282 点）、全显 | `NES_MiSTer/NES.sv:104`；`rtl/video.sv:205-226` |
| MiST 的 NES 核 | **不裁**（默认 `OFF`） | `Hide overscan` 裁 6 上/10 下/左右 20、16 点 | `mist-nes/mist/NES_mist.sv:169`；`src/video.sv:198-203` |
| Analogue Nt mini Noir | **全显 256×240** | `Cropping` 每边 0–32 像素（手动） | 手册 Video 子菜单 |
| 我们（旧） | 跳过顶部 8 行 | 无 | `ref/nestang/src/nes2hdmi.sv:36-37`；`rtl/video/nes2hdmi_out.sv:109-110` |
| 我们（FULL240） | 全 240 行参与缩放，8+8 行涂边框色 | 无 | `rtl/video/nes2hdmi_out.sv:94-111,562-573` |

注意 MiSTer 的两个细节，和我们当前形态直接可比：

1. 它的「裁到 224」是**通过收缩 vblank 窗口**实现的（`vblank_start/end`，`video.sv:205-226`），
   裁掉的 16 行既不进缩放器也不占输出行——等价于我们 FULL240 里「涂边框色」的效果，
   但实现更干净（不用在像素通路上加比较器）。
2. 1080p 上它还有一个反向取舍：**为了整数缩放，宁可裁掉 24 行**。`Vertical Crop` 的
   `216p(5x)` 选项（`NES.sv:101`，`CROP_SIZE=216` 见 `:48`）就是 `1080/5 = 216`；官方教程
   「You will see just a few lines off the top and bottom get cut off. This is okay, original CRT's
   cut off about the same amount from the top and bottom anyways.」
   （<https://mister-devel.github.io/MkDocs_MiSTer/basics/video/>）。

也就是说：**「为了整数倍而丢行」在 MiSTer 上是官方推荐做法**，不是我们发明的妥协。

---

## 6. 宽高比：8:7、4:3、1.25 各是什么

* NES 的真正像素宽高比是 **8:7**（≈1.143:1）。推导（nesdev）：每行 280 个像素位置里 PPU 只填
  256 + 左右边框，`240/280 × 4/3 = 8/7`；作为对比，256×240 若是方形像素则 DAR 只有 1.067。
* MiSTer NES 核默认就按 8:7 走，并且**随可见行数改变 DAR**（`NES_MiSTer/NES.sv:46-47`）：
  * 默认（224 行，`hide_overscan=0`）：`ARX=64, ARY=49` → DAR = 64/49 = **1.3061**，正是
    `8/7 × 256/224`（我按定义式复核过，与源码数值一致）；
  * 240 行（`hide_overscan=1`）：`ARX=128, ARY=105` → 1.2190 = `8/7 × 256/240`；
  * 显示左右边框（`hide_overscan` 的 bit1 置位）：`ARX=4, ARY=3` → **4:3**。
* Analogue 的取向是「给预设，让用户选」：`1:1`、`Square Pixels`、`4:3 for 16:9`、
  `4:3 for 16:10`、`4x/4.5x/5x Height`（手册 `Screen Size`）。它把「方形像素」和「4:3 画面」
  明确当成两个不同的选项。
* libretro 这边的历史争论也印证了没有唯一答案：core-provided 默认 4:3，有人改成 5:4 认为更接近
  CRT 可见区域（<https://forums.libretro.com/t/scaled-resolution-for-nes/6209>）。

**我们落地前是什么。** 固定 4:3 窗口（`XSTART=160`、`XWIN=960`、`FRAMEHEIGHT=720`，
`rtl/video/nes2hdmi_out.sv:120-124`），两种模式都填满这个窗口（下表是**落地前**的两种模式；落地后只有
768×672、PAR 1.0、DAR 8:7 一种，见文首「落地结果」）：

| 模式 | 垂直倍率 | 水平倍率 | PAR = 水平/垂直 | DAR |
| --- | --- | --- | --- | --- |
| 224 行 | 720/224 = 3.214 | 960/256 = 3.75 | **1.1667**（7:6） | 4:3 |
| 240 行（FULL240） | 720/240 = 3.0 | 3.75 | **1.25**（5:4） | 4:3 |

所以两种模式的 **DAR 都是 4:3**，差别只在像素形状：1.1667 已经比真实 NES 的 1.143 略宽，
1.25 更宽（画面因此更「扁」）。若按 MiSTer 的 8:7 口径，224 行画面应该画成 768 像素宽
（`224 × 8/7 × 3 = 768`），而不是 960——即**我们现在这两种模式的水平都比 8:7 更宽**。
这解释了为什么用户会觉得 FULL240 的观感和以前不一样：不是缩放比错了，是像素比从 1.1667 变成 1.25，
物体变得更扁平了一点。真要说「哪个更对」，8:7 是唯一有推导依据的那个（nesdev），4:3 是「按当年电视机
可见区域倒推」的那个（MiSTer 的 border 模式、libretro 的旧默认）。

---

## 7. 命中我们症状的原始表述（最有价值的一节）

我们的症状是「竖向滚动时出现细横条纹爬行，来源是 3/4 行交替」。以下是措辞最接近的原始材料：

1. **MiSTer 官方脚本里的选项描述**（`MiSTer-devel/Scripts_MiSTer/ini_settings.sh:92`）：
   > `0|Scale to fit the screen height|Some possible shimmering during vertical scrolling, not optimal for scanlines`
   对照 `1|Use integer scale only|No shimmering during vertical scrolling, optimal for scanlines`。
   这是官方把「非整数垂直缩放 = 垂直滚动时闪烁」写进用户可见文案的地方。

2. **MiSTer 官方文档**（<https://mister-devel.github.io/MkDocs_MiSTer/advanced/videoscaling/>）：
   > `vscale_mode=0` ... 224 doesn't divide evenly into 1080 ... So some of the pixels may not be scaled
   > evenly. ... **You may see some shimmering pixels**

3. **MiSTer TurboGrafx16 仓库 issue #119 「Weird Band in the Scanlines」**
   （<https://github.com/MiSTer-devel/TurboGrafx16_MiSTer/issues/119>），birdybro 把算术摊开：
   > Unless you are using integer scaling ... the scanlines will always be occasionally bloated.
   > **People call this "shimmering" when you move**, I prefer just saying uneven scanlines and uneven
   > pixels behind it. ... 1080/224 = 4.821428. So 4x224=896. 1080-896=184. Now, if you are going full
   > screen, they have to distribute 184 pixels vertically as extra, to fit everything.
   把 1080/224 换成 720/224 = 3.214、4x 换成 3x、余量 184 换成 48（=720−3×224），就是我们的场景：
   「多出来的行被摊到整屏，所以每行高度不一样」。

4. **Analogue Nt mini Noir 手册**（同 §3 链接，`Disable H and V Interpolation`）：
   > It can also eliminate shimmer in scrolling backgrounds on LCD displays.
   这是唯一一份把「滚动背景闪烁」写进厂商手册、且给出「混一点边」作为解法的资料。

5. **libretro 论坛**（<https://forums.libretro.com/t/scaled-resolution-for-nes/6209>），hunterk：
   > Horizontal (or vertical, for that matter) shimmering shouldn't occur as long as you're using
   > integer scaling. If you want to use non-integer scales, you'll need to use either bilinear
   > filtering or one of the shaders that anti-aliases pixels at fractional scale factors

6. **240→720 = 3× 在 720p 上被视为「天然干净」的配置**（<https://forums.libretro.com/t/correct-geometry-aspect-ratio-for-different-systems/1502>）：
   > 240 x 3 = 720, a perfect integer multiple. There will be no black border at the top/bottom unless
   > this is included as part of the NES output frame. ... With 720p you get perfect integer scaling on
   > the y axis
   以及 OSSC Pro 讨论帖里对 240p 行三倍+插扫描线的描述：「This is true integer scaling, so no artifacts
   when scrolling vertical or horizontal」（<https://shmups.system11.org/viewtopic.php?t=65892&start=300>）。

没有找到任何项目**同时**满足「用分数垂直缩放填满 720 行」且「宣称没有滚动伪影」。所有资料都指向
同一个结论：要么接受伪影（分数），要么牺牲画面高度（整数 + 留边），要么花 FIR 把台阶抹平（减轻不消除）。

---

## 8. 我们可以做的选项（按性价比排序）

前提约束（固定）：`clk_pixel = 75.000 MHz`、1650×750 光栅（`rtl/video/nes2hdmi_out.sv:163-166`）、720 活动行、720/224 与 720/240 之外没有
别的整数比可用；`clk_pixel` 调研时那次构建的时序余量 **90.12 MHz vs 要求 75 MHz**（`build/game.pnr.log:2790`，
只有 20% 余量，任何进像素通路的组合逻辑都要打拍；落地后那次构建是 84.19 MHz，见 AGENTS.md 3.4）；
BRAM 已用 1458/2700 Kb（`build/game.pnr.log:389-390`）。

### 选项 A（推荐）：保留精确 3× 整数倍，只修「构图与呈现」

* **改什么**：不改缩放结构。把 `BORDER_RGB`（`rtl/video/nes2hdmi_out.sv:555`，现在是 `24'h303030`）
  按场景统一成纯黑或与左右柱一致；上下留边与左右留边用同一个颜色常量；把「上下 24 行留边」和
  「左右 160 像素柱」当成一套构图来定（现在一个是边框色、一个也是边框色，但视觉上被当成两种东西）。
  若要更贴近真实 NES，把水平窗口从 960 改成 `224×8/7×3 = 768`、`XSTART=(1280-768)/2=256`，
  让 PAR 回到 8:7（nesdev 的推导见 §6）。
* **代价/伪影**：0。仍然没有条纹；代价依旧是「上下各 24 行不显示内容」+ 水平宽度需要二选一
  （4:3 的 960 或 8:7 的 768）。
* **工作量**：小（常量与一个 `localparam`）。
* **风险**：不碰时序、不碰 BRAM，风险最低。唯一的风险是**猜错用户想要哪一种**——所以最好是做成
  一个编译期开关（或 OSD 选项），而不是再赌一次默认值。

### 选项 B（推荐，可与 A 叠加）：只给水平方向加插值，垂直保持整数

* **改什么**：`rtl/video/nes2hdmi_out.sv` 的读侧（`:454-505`）里，把 `xx` 的分数部分
  （`xcnt` 溢出量，15 种取值）当作相位，对相邻两个源像素做 2 抽头线性和，或 4 抽头
  polyphase（15 组系数，见 §4 的算术）。垂直通路一行不动。
* **代价/伪影**：水平轻微柔化（这正是 MiSTer/社区对非方像素的一致建议）；不会重新引入条纹。
* **工作量**：小到中。系数表 15×4×10 bit；因为 `xx` 每 3~4 个输出时钟才前进一格（§0），
  可以在寄存器里预取两个相邻像素，**不必增加 BRAM 读带宽**（现结构每输出像素 1 次读；双抽头
  若直接读就是 960×2 = 1920 次读/行，超过一行 1650 个 `clk_pixel` 的预算，见
  `rtl/video/nes2hdmi_out.sv:468-486` 与 1650×750 光栅）。
* **风险**：低。乘加要打拍（20% 余量）；不改变分辨率、不影响采集链路。

### 选项 C（用户坚持要「填满 720 行」时才做）：恢复 224 行 + 垂直 4 抽头 polyphase

* **改什么**：把 `SRC_H` 改回 224（`-DFULL240` 关掉），在垂直方向按 `ycnt` 相位查 45 组系数
  （§4），对 `yy-1..yy+2` 四行做加权；需要把「按行读 BRAM」改成「先缓存几条源行再合成」，
  相当于在现有 BRAM 读口后面加一级行缓冲。
* **代价/伪影**：条纹从「硬台阶」变成「软过渡」，按引用资料的措辞是
  「make uneven nearest-neighbor scaled pixels less noticeable / can also eliminate shimmer」，
  不是数学上消除。能重新看到上下各 8 行之外的构图（画面填满 720），且 PAR 回到 1.1667。
* **工作量**：中到大（读侧流水、行缓冲、相位表、RGB 域乘加）。
* **风险**：中。像素通路里出现 3 通道 × 4 抽头的乘加，`clk_pixel` 只有 20% 余量，必须流水化；
  行缓冲 4×256×24 bit ≈ 24 Kb，BRAM 不是问题。**收益不确定**：这类「多花逻辑换柔和」的方案，
  在 MiSTer 上仍是「不如整数」的次选（§4 的引用），所以不建议作为默认。

### 选项 D（选项 C 的便宜版）：垂直 2 抽头线性混合

* **改什么**：只把相邻两行按相位线性混合（等价 ascal 的 `MODE=001 Bilinear`，
  `ascal.vhd:83-100`），不需要 4 组系数：垂直相位只有 45 种取值（6 bit），权重是 `1-a` 与 `a`，
  两组系数其实就是互补的一对数。
* **代价/伪影**：比 C 更糊一点，但代码量小一个数量级；同样能消掉「硬台阶」这个知觉来源。
* **工作量**：中。**风险**：低到中（1 个乘法器 ×3 通道，打拍即可）。

### 选项 E（已被排除，但要写清楚为什么）

* **换 1080p 输出**：1080/240 = 4.5、1080/216 = 5（正是 MiSTer/Nt mini 的 216p/5× 路线）。但
  148.5 MHz 像素时钟 / 742.5 MHz 5× 时钟在本板的整数 PLL 计划里**不可达**：VCO 只能是
  25×M（`rtl/board/clk_gen.v:24-34,106-109` 记录了 875 / 1125 MHz 两个方案），
  148.5×5 = 742.5 要求 VCO ≥ 742.5 且能被整数除出，742.5/25 = 29.7 非整数。排除。
* **换 480p 输出**：480/240 = 2、480/224 = 2.143。480p 构建已存在（`make DEFS=` 不带 `-DRES_720P`），
  但用户侧目标就是 720p，且 `docs/porting-notes.md` 记录 480p 下输出比源慢、需要丢帧守卫
  （`rtl/video/nes2hdmi_out.sv:349-358`）。不作主方案。
* **原生速率 240p/480p 走 HDMI**：见 §3，CEA-861 不认、普通 sink 与现有采集卡都不会锁，
  且要另造 15 kHz 时序。排除。
* **MiSTer `vscale_mode=4` 式「改输出分辨率保整数」**：它的本质是把输出行数降到 `224×3 = 672`
  再让显示器补边。我们**已经是**这个画面（§0），只是把补边放在 FPGA 里做了——没有新增收益。

### 选项 F（与上面正交，值得做）：把「填满 / 留边」变成用户可选

* **改什么**：学 MiSTer（`vscale_mode`）和 Nt mini（`Screen Size`），在 OSD 里加一个
  「垂直：铺满（3.214×，有条纹）/ 整数（3.0×，留边）」的开关，或者干脆做成两个位流。
* **代价**：两套行为都要维护；`ycnt` 的步进与 `SRC_H` 已经参数化（`rtl/video/nes2hdmi_out.sv:94-111`），
  改造成本不高。
* **工作量**：小到中。**风险**：低。这条的真正价值是**停止在默认值上反复试错**——本文引到的所有
  项目最后都给了开关，而不是替用户选。

---

## 9. 建议

**建议先做 A（构图与边框统一，含「960 还是 768」的宽高比决定），再视用户反馈决定是否加 B；
把 C/D 作为「用户明确要求填满 720 行」时的备选，不要再把默认值改回分数缩放。**

理由按证据强度排：

1. 所有能读到的实现都接受「整数 + 留边」这个代价，包括最讲究的 MiSTer（1080p 上宁可裁到 216 行）
   和 Nt mini（手册原文承认 CRT 本来就裁掉差不多一样多）。见 §5 的两条引用与
   <https://mister-devel.github.io/MkDocs_MiSTer/basics/video/> 的「5x Vertical Crop」一节。
2. 我们的 FULL240 输出**已经等价于**「224 行 ×3 + 上下各 24 行留边」（§0），也就是说画面部分
   已经站在这些项目推荐的那一侧；剩下的观感问题不可能由「换回分数缩放」解决——那只会把
   已被用户否定的条纹换回来。
3. 用户说的「整体观感不太好」有一个可量化、可解释的候选原因：像素比从 1.1667 变成 1.25（§6），
   而真实 NES 是 8:7 = 1.143。这属于选项 A 的范围，不需要动缩放结构。
4. 「水平 3.75× 非整数」是被 MiSTer 社区明确指出的另一类闪烁源（§4 末），而我们恰好从未处理过；
   处理它（选项 B）成本低、风险低、不会与垂直整数缩放冲突。

关于左侧黑条：本轮**不构成结论**。可以核对到的只有：窗口按构造是对称的
（`XSTART=160`、`XSTOP=1120`，`rtl/video/nes2hdmi_out.sv:122-124`），左右柱同为 `BORDER_RGB`，
且既有记录称采集卡上两侧都是 35,35,35。本文比较的所有项目都是「画面居中」，没有一个是左偏的，
所以这更像 sink 侧（显示器对 1280×720 的宽高比处理、或采集卡的 pillar/letterbox 策略）或
构图感知问题，而不是缩放器结构问题。需要一次新的采集（含 `cap.sh` 的原始帧，不是转码后的 PNG）
才能继续。

---

## 10. 未能核实的事

1. **ascal 在 720p 下的实际资源占用**：仓库里只有代码注释（`ascal.vhd:1052` 的
   「6 DSP 18*18 + 18*18」），没有综合报告；而且 ascal 的帧缓存放在外部 DDR、行缓冲在输出域，
   与我们的 BRAM 帧缓存结构不同，不能直接换算。
2. **垂直 polyphase 对「爬行条纹」的主观效果**：所有引用都是「减少/使其不明显」
   （§4、§7），没有一份资料给出「加 4 抽头后条纹完全不可见」的对照实验。本轮无硬件，我们也没法自己验。
3. **Analogue Nt mini Noir 的内部实现**：闭源，只能引手册文字；它到底是 FIR 还是 2 抽头混合、
   有没有垂直滤波，手册没有说。
4. **MiSTer 论坛原帖正文**：`misterfpga.org` 与 `nesdev.org` 在本机直连时被 Cloudflare 挡
   （HTTP 403），论坛内容引的是搜索引擎返回的快照；nesdev 的 Overscan 页是经
   `web.archive.org` 的快照读到的，引用位置可能与该页当前版本有差异。
5. **MiSTer `vscale_mode` 的取值范围**：代码里是 0..5（`cfg.cpp:64`），论坛帖提到过「4, 5, 6」
   （<https://misterfpga.org/viewtopic.php?t=4928>），本仓库 checkout 的版本没有 6，
   差异原因未查（可能是版本漂移）。
6. **左侧纯黑条的真实成因**：见 §9 末。
7. **`fpganes` 的 512×480 在真实显示器上的表现**：只读了 `vga.v` 的计数器，没有该板的实测资料。

---

## 11. 来源清单

**本地（本仓库）**

* `rtl/video/nes2hdmi_out.sv:94-124`（FULL240 参数与 720p 窗口）、`:349-358`（480p 丢帧守卫）、
  `:454-505`（read 侧分数累加器）、`:555-573`（边框色与 overscan 涂色）
* `rtl/board/clk_gen.v:24-34,102-129`（PLL 整数计划）
* `build/game.pnr.log:389-390`（BRAM 占用）、`:2790-2792`（三路时钟余量）
* `docs/porting-notes.md:215-235`（缩放与帧缓存的既有记述）
* `ref/nestang/src/nes2hdmi.sv:36-37`（上游「256×224 可见、按 4:3 缩放」的注释）、`:39-45`（720p 参数）

**外部仓库（本地 clone 的 commit，供复核；行号以该 commit 为准）**

* MiSTer-devel/Main_MiSTer `f739cc4`：`MiSTer.ini:12-17`、`cfg.cpp:64,616`、`video.cpp:387-420,
  470-540,600-609,686-726,3010-3090`、`user_io.h:49,65`
* MiSTer-devel/Template_MiSTer `d6324f2`：`sys/ascal.vhd:83-127,232-240,1005-1056,2509-2536,2696-2720,
  2980-3030`、`sys/video_freak.sv:1-120`
* MiSTer-devel/NES_MiSTer `cf7fe6c`：`NES.sv:22-50,94-104,176`、`rtl/video.sv:205-226`、
  `rtl/composite_crop.sv:1-40`
* mist-devel/nes `c276b36`：`src/video.sv:175-203`、`mist/NES_mist.sv:169`
* strigeus/fpganes `bb36b11`：`src/vga.v:15-23`、`README.md`

**外部链接**

* MiSTer.ini 官方模板 <https://github.com/MiSTer-devel/Main_MiSTer/blob/master/MiSTer.ini>
* MiSTer 文档·视频缩放 <https://mister-devel.github.io/MkDocs_MiSTer/advanced/videoscaling/>
* MiSTer 文档·视频配置（NearestNeighbour 默认 / 5x Vertical Crop）
  <https://mister-devel.github.io/MkDocs_MiSTer/basics/video/>
* MiSTer 文档·Direct Video <https://mister-devel.github.io/MkDocs_MiSTer/advanced/directvideo/>
* MiSTer wiki·vscale_mode <https://github.com/MiSTer-devel/Wiki_MiSTer/wiki/Configuration-Files>
* MiSTer wiki·自定义滤波系数（4 tap / 16 phase / 系数文件格式）
  <https://github.com/MiSTer-devel/Wiki_MiSTer/wiki/HDMI-Scaler-Custom-Filter-Coefficients>
* MiSTer wiki·video_freak（SCALE 语义）
  <https://github.com/MiSTer-devel/Wiki_MiSTer/wiki/sys---video_freak>
* MiSTer 脚本·vscale_mode 的官方一句话描述
  <https://github.com/MiSTer-devel/Scripts_MiSTer/blob/master/ini_settings.sh>
* MiSTer 论坛·vscale 0/1/2/3 讨论 <https://misterfpga.org/viewtopic.php?t=1495>
* MiSTer 论坛·非方像素导致的水平闪烁（integer 垂直 + 水平插值）
  <https://misterfpga.org/viewtopic.php?t=8754>
* MiSTer 论坛·「Scanlines while scrolling」（非整数 4.5× 与 5x 裁剪）
  <https://misterfpga.org/viewtopic.php?t=4241>
* MiSTer-devel/TurboGrafx16_MiSTer issue #119「Weird Band in the Scanlines」
  <https://github.com/MiSTer-devel/TurboGrafx16_MiSTer/issues/119>
* RetroRGB·MiSTer 240p over HDMI（direct_video 的 1174×253 说法）
  <https://retrorgb.com/mister-240p-over-hdmi.html>
* Analogue Nt mini Noir 参考手册（480p/576p/720p/1080p、5x=256×216、H/V 插值、Cropping）
  <https://assets.analogue.co/pdf/43f6ded449cb3a8c04419ae0f36b32d0/Analogue+Nt+mini+Noir+Manual+3.1.pdf>
* NESdev wiki·Overscan（256×224 action safe、8:7 PAR 的推导）
  <https://www.nesdev.org/wiki/Overscan>（读取用快照：
  <https://web.archive.org/web/2023/https://www.nesdev.org/wiki/Overscan>）
* libretro 论坛·NES 缩放与宽高比 <https://forums.libretro.com/t/scaled-resolution-for-nes/6209>
* libretro 论坛·「256×240 到 720p 是精确 3 倍」
  <https://forums.libretro.com/t/correct-geometry-aspect-ratio-for-different-systems/1502>
* shmups 论坛·OSSC Pro 讨论（240p 行三倍 + 插扫描线的「无滚动伪影」说法）
  <https://shmups.system11.org/viewtopic.php?t=65892&start=300>
* freecores/video_stream_scaler（bilinear / nearest，非 polyphase）
  <https://github.com/freecores/video_stream_scaler>
* 10xEngineers Polyphase Video Scaler（商业 IP，4–12 抽头 / 64 相，仅作参数参考）
  <https://10xengineers.ai/polyphase-video-scaler/>
