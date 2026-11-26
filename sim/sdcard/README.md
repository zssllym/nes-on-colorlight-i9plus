# sim/sdcard —— SD 卡 SPI 驱动 + 行为级卡模型的仿真

验证对象是 [`rtl/sdcard/`](../../rtl/sdcard/) 里的 SD 卡 SPI 驱动
（ALINX 参考设计 vendored 进本仓库，`sd_card_top` 顶层），
对照一个**引脚级**的 SD 卡从机模型 `sd_card_model.v`。

模型只看四根 SD 线（`sd_ncs` / `sd_dclk` / `sd_mosi` / `sd_miso`），
没有别的时钟，所以它检验的正是驱动**在板子上**会遇到的边界对齐问题：
MISO 在哪个 DCLK 边沿发出、主机在哪个边沿采样、字节帧怎么对齐。

```
tb_sdcard  ── sd_card_top (DUT) ──4 根 SD 线── sd_card_model
                                              └─ mem[] 卡内容（64 KiB）
```

---

## 1. 怎么跑

```bash
cd /home/xu/project/fpga_game
nix develop                       # 和综合用的是同一个 devshell

# 一条命令（最省事）:
make -C sim/sdcard              # 编 + 跑
make -C sim/sdcard verbose      # 打印卡收到的每条命令
make -C sim/sdcard lint         # verilator -Wall 检查 DUT 和模型
make -C sim/sdcard clean

# 等价的手工命令（注意只列这四个 RTL 文件）:
cd sim/sdcard
iverilog -g2012 -o tb_sdcard.vvp -s tb_sdcard tb_sdcard.v sd_card_model.v \
    ../../rtl/sdcard/spi_master.v ../../rtl/sdcard/sd_card_cmd.v \
    ../../rtl/sdcard/sd_card_sec_read_write.v ../../rtl/sdcard/sd_card_top.v
vvp tb_sdcard.vvp
```

输出里出现 `RESULT: PASS   (49 checks, 0 failures)` 即通过，**跑一遍约 12 秒**（iverilog 13）；
失败时会打印第一批不一致字节的编号 / 实际值 / 期望值，并给出窗口内最前面几条。

可选参数：

| 参数 | 作用 |
| --- | --- |
| `+SD_VERBOSE=1` | 模型把收到的每条命令（编号 / 参数 / CRC）打印出来 |
| `+SD_IMAGE=<file>` | 用 `$readmemh` 把一张裸卡镜像（hex）装进卡里，testbench 的 golden 也从同一文件装，于是可以对**真实镜像**做逐字节校验 |

```bash
# 拿一张真实镜像跑（xxd -p 出来的 hex，或者 rdl 之类导出的）:
vvp tb_sdcard.vvp +SD_IMAGE=/path/to/card_image.hex
```

---

## 2. 覆盖了什么（49 项检查）

初始化：

* `sd_init_done` 拉高；
* 卡按顺序看到了 **CMD0 → CMD8 → CMD55 → ACMD41 → CMD16**；
* **CMD0 / CMD8 的 CRC7 字节正确**（`crc_err`/`proto_err` 为 0）——这一条同时
  证明 MOSI 的位对齐、命令起始位、CRC 计算全对；
* 初始化期间 DCLK 的半周期 = **2495.99 ns → 200.321 kHz**，
  既落在 SD 规范的 100–400 kHz 里，也和 `clk/((52+2)*2)` 的算式吻合（±1%）；
* `nCS` 高时 MISO 恒为 1（总线空闲值，没有乱驱动）。

读扇区（每个扇区 512 字节**逐字节**比对）：

* 扇区 0 / 1 / 2 / 3 / 4，其中 3、4 是**背靠背**读（两次请求之间不留空）；
* 卡的最后一块（第 127 块）—— 检查 32 位地址通路；
* 扇区 0 再读一次 —— 检查状态机可重入、没有状态污染；
* 扇区 10 —— 内容由 **testbench 用层次化赋值写进模型**（`card.mem[]`），
  这验证了模型的第二种装载方式；
* 每次读都检查 `sd_sec_read_data_valid` 正好 **512 个脉冲**、
  `sd_sec_read_end` 正好 **1 个脉冲**、读之外没有 data_valid；
* 初始化后 DCLK 半周期 = 92.44 ns → **5.409 MHz = clk/4**。

两个"探针"实例（故意用 `SPI_LOW_SPEED_DIV=0`，只为把少见的驱动路径跑快）：

* **卡忙**：模型第一次 ACMD41 回 `R1=0x01`（"还在初始化"）。驱动应当立刻放弃
  这次轮询、回到 CMD55 重来，所以初始化最终仍能完成，卡上看到 **2 次 ACMD41**。
  这验证了驱动的重试路径（顺带证明了"卡忙"只花 16 个 SPI 字节，很便宜）。
* **没插卡**：`card_present=0`，MISO 被钉死在高电平。驱动永远等不到 R1，
  `sd_init_done` 必须一直为 0，MISO 必须一直是高——同时检查驱动的轮询计数器
  在涨（说明它确实在等响应，而不是死锁）。

---

## 3. 实测时钟数（clk = 21.635 MHz，即 720p 档的 `clk_nes`）

| 项目 | 时钟数 | 时间 | 说明 |
| --- | --- | --- | --- |
| 初始化（复位释放 → `sd_init_done`） | **43 251 clk** | **1.999 ms** | 47 个 SPI 字节 @200 kHz |
| `sd_init_done` → 可接受读请求 | **291 clk** | 13.5 µs | CMD16 还在发，见下 |
| 一次 512 字节扇区读 | **18 907 clk** | **0.874 ms** | 525 个 SPI 字节 @5.409 MHz |
| 　其中每个字节 | 36 clk | 1.66 µs | 8 个 SPI 时钟 + ACK/IDLE 握手 |
| 　有效带宽 | — | **0.586 MB/s** | ≈ 1145 扇区/s |
| 初始化 DCLK | 200 321 Hz | — | 期望 21 635 000/108 = 200 324 Hz |
| 传输 DCLK | 5 408 680 Hz | — | 期望 21 635 000/4 = 5 408 750 Hz |

算下来：**200 KB 的卡带镜像约 343 ms 灌完**（含每个字节一次
`sd_sec_read_data_valid`），这就是积分器要的 ROM 装载预算。

> ⚠ `sd_init_done` 是在 **ACMD41 成功**时拉高的，此时 CMD16（SET_BLOCKLEN）
> 还没发完，FSM 要 291 clk 后才回到能收请求的状态。所以不要用
> "`init_done` 后立刻打一个 1 拍 `sd_sec_read` 脉冲"的写法——那个脉冲会被丢掉。
> 两种安全写法：`init_done` 之后再等 ≥300 clk，或者让 `sd_sec_read` 保持高电平
> 直到第一次 `sd_sec_read_end`（注意它是电平语义，见下）。

---

## 4. 接口备忘（`sd_card_top`，时钟域 = 单一时钟 `clk`）

```verilog
module sd_card_top #(parameter SPI_LOW_SPEED_DIV = 52, SPI_HIGH_SPEED_DIV = 0) (
  input        clk,                     // 21.635 MHz, 所有逻辑都在这个域
  input        rst,                     // 异步复位，高有效（不是 resetn！）
  output       SD_nCS, SD_DCLK, SD_MOSI,// 直接接引脚
  input        SD_MISO,
  output       sd_init_done,
  input        sd_sec_read,             // 电平！每次读前打一个脉冲
  input [31:0] sd_sec_read_addr,        // SDHC: 块号；SDSC: 字节地址
  output [7:0] sd_sec_read_data,        // 每个 valid 一拍
  output       sd_sec_read_data_valid,  // 每字节 1 个 1-clk 脉冲，无背压
  output       sd_sec_read_end,         // 每扇区 1 个 1-clk 脉冲
  input        sd_sec_write, ... );     // 本工程不用，接 0
```

* **写通路不用**：`sd_sec_write`/`sd_sec_write_addr`/`sd_sec_write_data` 接 0，
  `sd_sec_write_data_req`/`sd_sec_write_end` 悬空。yosys 会把写状态机大部分剪掉。
* 位序 MSB-first；扇区内数据按地址递增（第一个 valid 是扇区的第 0 字节）。
* 引脚约束（底板）：`sd_ncs L6`、`sd_dclk L5`、`sd_mosi W6`、`sd_miso V7`。

上板提醒：`sd_card_top` 只发 11 个字节（88 个时钟 ≈ 0.44 ms @200 kHz）的
上电序列，SD 规范要求上电后 ≥1 ms 再发 CMD0。所以**复位释放要晚于上电
1–10 ms**（本工程本来就有上电复位延时，确认一下长度即可）；否则个别卡会
初始化失败——那属于时序问题，不是驱动 bug。

---

## 5. 模型能做什么 / 不能做什么

`sd_card_model.v` 实现了：CMD0、CMD8（含 R7 回显）、CMD55+ACMD41、CMD58（OCR）、
CMD16、CMD17（`0xFE` + 512 字节 + 2 字节真 CRC16-CCITT）、空闲 MISO=0xFF、
以及 `card_present=0` 的"没卡"行为。命令按字节帧解码，卡在 **DCLK 下降沿**
发 MISO、在**上升沿**采样 MOSI（SPI mode 3，和驱动一致）。

参数：`MEM_BYTES`（内存大小，2 的幂）、`ACMD41_BUSY`（先回几次"忙"）、
`NAC_BYTES`（R1 与 `0xFE` 之间插几个 0xFF）、`SDHC`（块地址/字节地址）、
`OCR`、`VERBOSE`、`LOAD_IMAGE`。

没做（刻意的）：写块、多块读、CMD13/CMD9、纳米级的命令响应延迟，以及
**一次 `nCS` 拉低里发多条命令**（`sd_card_top` 每条命令都会抬一次 `nCS`，
所以够用；换别的主机要扩展命令帧识别）。

卡内容默认是 `mem[a] = a[7:0]^a[15:8]^a[23:16]`（每个字节都不同，
地址/字节错位立刻暴露），可用 `+SD_IMAGE=` 或 testbench 层次化写替换。
