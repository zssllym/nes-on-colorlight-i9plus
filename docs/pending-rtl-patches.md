# 四个 RTL 补丁（设计 + 落地记录）

> ## ✅ 状态（2026-11-26，落地完成）
>
> **四个补丁全部落地并上板验证，板子最终停在 release 位流（`make`，无额外 DEFS）
> md5 `6e454cd7216f6f85f5f70bba8b452ede`，已写 SPI flash 并 verify，停在菜单。**
>
> | 补丁 | 状态 | 说明 |
> | --- | --- | --- |
> | 1 等 `loader_done` 再放 NES | **已落地（按设计）** | 成功路径零延时；截断镜像 → 错误页 6（未造截断文件，见 §1.5） |
> | 2 mapper 位图 | **已落地（按设计）** | 落地前**重新跑了 §2.2 的 grep**：仍是 114 个号，位图逐位 round-trip 一致；entry 10（mapper 23）由黑屏变错误页 7，entry 17（mapper 19 在表里）行为不变 |
> | 3 输入闸门 | **已落地 + 一处偏离（§3.4b）** | 偏离原因有实测证据：按原文（"上电以来见过全松"）**闸门在真板上是死代码** |
> | 4 P2 寄存器装载 | **已落地（按设计，`8'h00`）** | 极性按 §4.2 复核（1 = 按下）；**实测：这是 SMB（entry 4）从"标题不响应"变成可玩的原因** |
>
> 本轮改动只碰了 `rtl/board/boot_ctrl.v` 和 `rtl/board/top.v`（+本文件）；
> `rtl/vendor/**`、`rtl/osd/**`、`rtl/sdram/**`、`mcu/**`、`sim/**` 一字未动。
> 每个文件改之前备份在 `/tmp/patch_backup/`。
>
> **构建数据（nextpnr，release 720p）**
>
> | 构建 | SLICE_LUTX | SLICE_FFX | CARRY4 | clk_nes | clk_pixel | clk_sdram |
> | --- | --- | --- | --- | --- | --- | --- |
> | 补丁前 | 15461 (47%) | 6721 | 689 | 45.24 MHz | 91.41 MHz | 161.81 MHz |
> | +补丁 1+2+3 | 15499 | 6757 | 697 | 44.98 | 95.04 | 155.88 |
> | +补丁 4 +偏离 | 15578 | 6766 | 700 | 42.01 | 94.57 | 162.44 |
>
> 三个时钟全部 PASS（要求 21.63 / 75.00 / 64.91 MHz）。LUT 增减在几十的量级
> （ABC 的优化结果对微小改动敏感，别把单看 LUT 的差值当精确成本；FF 更稳定：
> 1+2+3 = **+36 FF**，4+偏离 = **+9 FF**）。隔离测试里**只加补丁 4** 反而少 67 LUT
> （`joypad_bits2` 恒 0 装载后整条移位链被常量折叠）。
>
> **Task B 实测结论（详见 §4.6）**：SMB = 补丁 4 修好了；Twinbee = 仍未证实响应，
> 证据指向 ROM/attract demo（"inconclusive"）。

> **Task C 全量回归（`tools/sweep_games.sh`，2026-11-26）**：31 项 / 12 min 49 s，
> **29 画面 / 1 黑 / 1 错误页 / 0 回菜单 / 0 loading**。唯一 verdict 变化是 entry 10
> （Contra，mapper 23）`black → error screen`（红字高亮 + footer `CARD ERROR`），
> 这正是补丁 2 的预期；entry 17（mapper 19，在表里）**仍是黑屏、没有错误页**，与补丁前一致。
> 其余 29 项 verdict 全部不变（个别动画标题的色数不同只是抓帧相位不同）。
> 明细见 `tools/sweep-results.md`。
>
> **最终板子状态**：release 位流 `6e454cd7216f6f85f5f70bba8b452ede`（`make`，无额外 DEFS），
> SPI flash 已写并 `--verify` 通过；SRAM 再载同一份位流使其立即生效；停在 `NES SD LOADER`
> 菜单（抓帧 12 色），`./tools/espkeys.sh status` = `tx=0x000 src=0x000 synth=0x000 hid=on`。

下面保留原始设计文本，只把落地时发现的问题补在各节末尾（`> 落地记录`）和 §3/§4.6。

---

原始设计文本（行号对应 `rtl/board/top.v` 2026-11-26 06:46、`rtl/vendor/nestang/*.sv`
2026-11-25、`rtl/board/boot_ctrl.v` 2026-11-26 08:25（558 行）的快照）。
落地时的实际树：`boot_ctrl.v` 已经被另一个 agent 删掉了 `OSD_FLAGS_DUMP`
（510 行），所以补丁 1 片段里那层 `ifdef OSD_FLAGS_DUMP ... `else ... `endif` 已按提示去掉。

> ⚠ `boot_ctrl.v` 正在被另一个 agent 改：本文件写作过程中它在 08:25 新增了
> `-DOSD_FLAGS_DUMP` 这个临时 bring-up 开关（`boot_ctrl.v:187-215` 的页计数器 +
> `:437-450` 的"成功也停在错误页"分支 + `:512-527` 的 footer 页选择），行号因此整体
> 后移了 ~26 行。**本文件里的行号都是这一版**；如果它又被改过，按下面的锚点重新定位：
>
> ```bash
> grep -n "if (file_done) begin"              rtl/board/boot_ctrl.v   # 补丁 1/2 的主战场
> grep -n "if ((cfm_press | confirm)"         rtl/board/boot_ctrl.v   # 补丁 3 的菜单确认
> grep -n "if (loader_done)"                  rtl/board/top.v         # mapper_flags 锁存
> grep -n "joypad_bits2"                      rtl/board/top.v         # 补丁 4
> ```
>
> 补丁 1 的片段已经按**新版**（含 `OSD_FLAGS_DUMP` 分支）写好；如果那个开关将来被删掉，
> 把片段里 `ifdef OSD_FLAGS_DUMP ... `else ... `endif` 那一层去掉即可。

---

## 0. 共同前提

### 0.1 时钟与预算

| 量 | 值 |
| --- | --- |
| `clk_nes` | ≈ **21.635 MHz**（720p 构建），1 个时钟 ≈ **46.2 ns** |
| 4096 个时钟 | ≈ **189 µs** |
| 65536 个时钟（16 bit `ms_cnt` 一圈） | ≈ **3.03 ms** |
| NES 一帧 | ∼ 29 780 个 `clk_nes`（≈16.5 ms） |

### 0.2 `err_code` 编号已用满 0–5，6/7 空着

`rtl/board/boot_ctrl.v:136-141` 现在是：

```verilog
136:     localparam [3:0] ERR_NONE   = 4'd0,
137:                      ERR_FILE   = 4'd1,  // fat32 reported file_error
138:                      ERR_SHORT  = 4'd2,  // stream ended with too few bytes
139:                      ERR_BIG    = 4'd3,  // PRG/CHR bigger than the cartridge
140:                      ERR_BADROM = 4'd4,  // GameLoader rejected the header
141:                      ERR_TIMEOUT= 4'd5;
```

本文件用掉最后两个：**`ERR_INCOMPLETE = 4'd6`**（补丁 1）、**`ERR_MAPPER = 4'd7`**（补丁 2）。
`err_code` 是 **4 bit，7 就是最后一个**了 —— 以后再加错误类型得先把它加宽（`dbg_p3`/`osd_dbg`
的拼接宽度也要跟着改）。
`err_code` 会显示在错误页上（`boot_ctrl.v:480`，`-DOSD_DBG` 下的 footer 也一样），所以落地后
`docs/sd-card.md` 里那张错误码表要补两行 —— **本文件不改它**：文档必须描述"现在的代码"，
补丁没落地之前写 6/7 就是假的。

### 0.3 落地顺序

```
补丁 1  ──▶  补丁 3      （3 需要 1 引入的"等一拍"状态，见 §3）
补丁 2  ──┘（和 1 改同一个 block，但只是插一个 else-if，可与 1 同批落地）
补丁 4  独立，随时
```

§5 给出了 1+2+3 合并后的**完整代码块**，落地时直接整块替换，不要逐条拼。

### 0.4 验证梯度（每个补丁都走同一条）

```bash
make lint                      # verilator --lint-only 全设计 + iverilog：最便宜的一道关
make                           # yosys + nextpnr：看时序/资源有没有变化
openFPGALoader -c ch347f_jtag -b colorlight-i9+ build/game.bit   # ~9 s，只写 SRAM，等于一次复位
./tools/cap.sh                 # 抓一帧看画面（≤2 色 = 黑屏）
./tools/espkeys.sh ...         # 注入按键
./tools/sweep_games.sh         # 全量回归（31 项，12–13 分钟）
```

> ⚠ 这套流程要独占板子。写这份文档的会话**没有**碰过硬件（没编译、没烧写、没跑
> `espkeys`/`cap`/`sweep`），所以下面所有"验证方法"都是给落地 agent 的操作步骤，不是已经
> 跑过的结果。

---

## 1. 补丁 1：加载成功必须被校验（等 `loader_done`，别抢跑）

### 1.1 现在到底怎么错的

`boot_ctrl` 一看到 `file_done` 就放 NES 出复位，只要"收到 ≥1024 字节 + PRG/CHR 尺寸档合法"：

`rtl/board/boot_ctrl.v:416-450`（原文，2026-11-26 08:25 版）：

```verilog
416:                 if (file_done) begin
417:                     // The cartridge provides 480 KB of CHR space and 512 KB of PRG,
...
424:                     if (ld_bytes < 24'd1024 ||
425:                         loader_flags[10:8] > 3'd5 || loader_flags[13:11] > 3'd5) begin
426:                         err_code <= file_error      ? ERR_FILE  :
427:                                     (ld_bytes < 24'd1024) ? ERR_SHORT : ERR_BIG;
...
436:             ld_bytes       <= 24'd0;
437:                     end else begin
438:                         downloading <= 1'b0;
439: `ifdef OSD_FLAGS_DUMP
440:                         // bring-up aid: keep the OSD (and therefore the debug
441:                         // footer) on screen instead of starting the NES
442:                         state          <= S_LOADERR;
...
446: `else
447:                         running     <= 1'b1;
448:                         state       <= S_RUN;
449: `endif
450:                     end
451:                 end else if (file_error || loader_fail ||
```

它**从头到尾没有看过 `loader_done`**（`boot_ctrl` 连这个端口都没有：端口表
`boot_ctrl.v:40-59` 只有 `loader_fail` 和 `loader_flags`）。

`top.v` 那边，mapper 信息是 `loader_done` 的**上升沿**才锁存的
（`rtl/board/top.v:386-387`）：

```verilog
386:         if (loader_done)
387:             mapper_flags <= loader_flags;
```

后果：镜像被截断 / 流没送完（例如 FAT 链坏、SD 读超时、文件比 iNES 头声明的短）时，
`GameLoader` 永远停在 `S_LOADPRG/S_LOADCHR` 等剩下的字节 → `loader_done` 不响 →
`mapper_flags` 保持配置后的初值 **0**。于是 `cart.sv` 里 `me[0]=1`，选中的是
Mapper 0/NROM，而 `flags[10:8]=0` 让 `prg_mask = 7'd0`、`flags[13:11]=0` 让 `chr_mask = 7'd0`
（`cart.sv:1857-1880`）—— **每一拍 PRG 地址的 A[20:14] 都被清零，所有 PRG 读都别名到前 16 KB**，
CHR 同理别名到前 8 KB。表现出来就是：**黑屏或满屏垃圾，没有任何错误提示**，只能靠猜。
（若上一局加载成功过，`mapper_flags` 还是**上一局**的 mapper，症状更像"新游戏用旧 mapper 跑"。）

### 1.2 时序关系：到底要留几拍余量

三条线：

- `loader_done`（`game_loader.v:162-165`）：最后一个**被吃掉**的字节之后 **2 拍**拉高，而且
  **是高电平、一直保持**（`S_LOADCHR` 里每拍都 `done <= 1`，只有 reset 清它）。
- `mapper_flags`（`top.v:386-387`）：`loader_done` 那一拍的**下一个沿**更新。
- `file_done`（`fat32.v:1128-1133`）：`S_FILE_END` 里置位 → 1 拍脉冲。

关键事实（这是本条最容易搞错的地方）：**`file_done` 永远排在 `loader_done` 后面，不是前面。**
因为 `sd_sec_read_end` 和 `sd_sec_read_data_valid` 互斥
（`sd_card_sec_read_write.v:143-145`：`data_valid = (state==S_READ) && ...`、
`read_end = (state==S_READ_END)`），所以最后一个数据字节之后 SD 驱动还要走
`S_READ → S_READ_ACK → S_READ_END`（还要吃掉扇区末尾那 2 个 CRC 字节），fat32 才进
`S_FILE_END` 再打一拍 `file_done`。

最紧的情况（最后一个字节正好是扇区第 512 字节，且 ack 背靠背）用周期表示：

| 周期 | fat32 / SD | boot_ctrl | GameLoader | top.v |
| --- | --- | --- | --- | --- |
| C | `file_valid=1`（末字节 = 扇区 byte 511） | 锁 `ld_data/ld_valid` | — | — |
| C+1 | CRC 字节在读，`sec_valid=0` | `ld_valid=1`、`ld_bytes++` | 吃下末字节，`bytes_left→0` | — |
| C+2 | " | " | **`done=1`** | 锁 `mapper_flags` |
| C+3 | " | " | `done` 保持 | **`mapper_flags` 有效** |
| C+4…C+5 | `S_READ_ACK → S_READ_END` | " | " | " |
| C+6 | `sec_end` → `S_FILE_END` | " | " | " |
| C+7 | **`file_done=1`** | 看见 `file_done`（**今天的代码在这里就放 NES**） | " | " |
| C+8 | — | `downloading→0` → `loading=0` | — | — |
| C+9 | — | — | — | **`reset_nes=0`**（NES 出复位） |

（真实 SPI 是 5.4 MHz，一个字节 ≈32 个 `clk_nes`，所以 C+1 到 C+7 之间实际是 **≈100 拍**
而不是 6 拍；上表是最小值。）

**结论（补丁注释里要写的数字）：**

- 成功路径上 `loader_done` 比 `file_done` 早 **≥4 个时钟**（典型 ≈100 拍），所以**今天的代码在
  成功路径上余量 ≈6 拍（典型 ≈100 拍）是够的** —— 这也正是为什么这个 bug 只在**截断 / 流中断**
  时出现：那才是 `loader_done` 永远不来的情况。
- 补丁必须保证的底线只有 **1 个时钟**：`mapper_flags` 在 `loader_done` 那一拍的下一拍才有效，
  而 `reset_nes` 又是在 `loading` 落下后的一拍才松开。所以 **`downloading` 只能在看见
  `loader_done`（或错误/超时）之后清，绝不能提前**；按 §1.3 的写法（看见那一拍就清）自然
  满足，而且和今天的次序完全一致。
- 截断文件的等待必须是**有界**的：`GameLoader` 永远不响 `done`，所以用 12 bit 计数器
  （4095 拍 ≈ 190 µs）兜底 —— 正常路径 0 拍就出去了（条件在第一拍就成立），这个超时只用于
  区分"截断"和"还在写"。

### 1.3 Drop-in 片段

**(a) 端口**（`boot_ctrl.v:50` 旁边加一行）：

```verilog
    input  wire        loader_done,      // GameLoader finished the image (LEVEL, not a pulse)
```

**(b) 声明**（`boot_ctrl.v:132-141` 附近；`err_code` 列表末尾加 6）：

```verilog
    // A stream can end with the size class accepted but the loader still working:
    // file_done only says "fat32 sent its last byte".  GameLoader needs one more
    // clock to notice bytes_left==0, so the release must wait for its verdict.
    reg         stream_end;              // file_done seen and size class accepted
    reg  [11:0] finish_wait;             // clocks spent waiting for loader_done
    localparam [11:0] FINISH_WAIT_MAX = 12'd4095;   // ~190 us @ 21.635 MHz

    localparam [3:0] ERR_NONE   = 4'd0,
                     ...
                     ERR_TIMEOUT    = 4'd5,
                     ERR_INCOMPLETE = 4'd6;  // stream ended, loader never finished
```

**(c) 复位值**（`boot_ctrl.v:265-266` 附近）：

```verilog
            ld_bytes       <= 24'd0;
            err_code       <= 4'd0;
            stream_end     <= 1'b0;
            finish_wait    <= 12'd0;
```

**(d) 主体**：把 `boot_ctrl.v:416-450` 换成

```verilog
                // ---- wait for GameLoader's verdict (patch 1) --------------------
                if (stream_end) begin
                    // The bytes are all in and the size class is legal, but the
                    // cartridge does not know its mapper yet: top.v latches
                    // mapper_flags on loader_done.  Releasing the CPU before that
                    // runs the game against mapper 0 with an all-zero PRG/CHR mask
                    // (every read aliases the first 16 KB), i.e. a black screen.
                    if (loader_done && !loader_fail) begin
                        downloading <= 1'b0;   // top.v drops reset_nes one clock
                        running     <= 1'b1;   // later, after mapper_flags is valid
                        state       <= S_RUN;
                    end else if (loader_fail) begin
                        // Bad iNES header: GameLoader asserted done AND error together.
                        downloading    <= 1'b0;
                        err_code       <= ERR_BADROM;
                        state          <= S_LOADERR;
                        osd_state      <= 2'd3;
                        render_pending <= 1'b1;
                        fb_ms          <= 16'd0;
`ifdef DBG_TRACE
                        err_ms         <= ms_cnt - t0;
`endif
                    end else if (finish_wait != FINISH_WAIT_MAX) begin
                        finish_wait <= finish_wait + 12'd1;
                    end else begin
                        // 4095 clocks (~190 us) of silence: the image declares more
                        // bytes than the stream delivered -> it is truncated.
                        downloading    <= 1'b0;
                        err_code       <= ERR_INCOMPLETE;
                        state          <= S_LOADERR;
                        osd_state      <= 2'd3;
                        render_pending <= 1'b1;
                        fb_ms          <= 16'd0;
`ifdef DBG_TRACE
                        err_ms         <= ms_cnt - t0;
`endif
                    end
                end else if (file_done) begin
                    // ... keep the existing size-class gate verbatim (lines 391-399) ...
                    if (ld_bytes < 24'd1024 ||
                        loader_flags[10:8] > 3'd5 || loader_flags[13:11] > 3'd5) begin
                        err_code <= file_error      ? ERR_FILE  :
                                    (ld_bytes < 24'd1024) ? ERR_SHORT : ERR_BIG;
                        downloading    <= 1'b0;
                        state          <= S_LOADERR;
                        osd_state      <= 2'd3;
                        render_pending <= 1'b1;
                        fb_ms          <= 16'd0;
`ifdef DBG_TRACE
                        err_ms         <= ms_cnt - t0;
`endif
                    end else begin
`ifdef OSD_FLAGS_DUMP
                        // keep the bring-up aid working: it deliberately parks a
                        // *successful* load on the error page to read the header
                        // bytes off the screen, so it must not release the NES
                        state          <= S_LOADERR;
                        osd_state      <= 2'd3;
                        render_pending <= 1'b1;
                        fb_ms          <= 16'd0;
`else
                        stream_end  <= 1'b1;   // do NOT release yet: see above
                        finish_wait <= 12'd0;
`endif
                    end
                end else if (file_error || loader_fail ||
```

**(e) `top.v` 接线**（`top.v:312` 旁边）：

```verilog
        .loader_fail(loader_fail),
        .loader_done(loader_done),   // <-- 补丁 1 新增
        .loader_flags(loader_flags),
```

`wire loader_done;` 已经存在（`top.v:344`）。它在文件里位于实例（292 行）之后，但
`loader_fail` 现在也是这么用的（声明在 346、用在 312），`make lint` 两个工具都不抱怨，
所以照着现有风格加即可；要洁癖就把 340-346 那组 `wire` 声明整体挪到 `u_boot` 之前。

**(f) 顺手修掉的一个计数 bug**：`boot_ctrl.v:436` 在错误分支里 `ld_bytes <= 24'd0;`，
而错误页 `boot_ctrl.v:480` 正想显示 `ld_bytes[7:0]`（"流了多少字节"）→ 永远是 00。
更麻烦的是 `ld_bytes` 只有两个地方清零（436 和菜单翻页 351），所以**超时/file_error 之后再
选同一个游戏重试，`ld_bytes` 是上一局的残值**，这会让 400 行的"没开始就重发 file_start"逻辑
（条件是 `ld_bytes == 24'd0`）直接失效。补丁里把它挪到**进入 S_LOAD 时**清：

`boot_ctrl.v:382-390`（S_MENU 的确认分支）加两行：

```verilog
                    downloading    <= 1'b1;      // rising edge resets GameLoader
                    ld_bytes       <= 24'd0;     // fresh byte counter for this attempt
                    stream_end     <= 1'b0;      // (patch 1) new attempt
                    t0             <= ms_cnt;
```

并**删掉** 436 行那句 `ld_bytes <= 24'd0;`。

### 1.4 风险

- **中等偏低**。改动集中在"最后一拍"的时序，最容易踩的坑是"等太久"：如果用拍数
  （比如等满 1024 拍）而不是"等 `loader_done` 或超时"，整个加载会慢下来；本片段在第一拍
  条件就成立（正常路径不增加任何延迟）。
- **必须保持的次序**：`downloading` 只能在看见 `loader_done`（或超时/错误）之后才清。
  提前一拍清就会让 `reset_nes` 早于 `mapper_flags` 有效（后者在 `loader_done` 那一拍的下一拍
  才更新），正好踩回本补丁要避免的窗口。
- `GameLoader` 的 `error` **不被 reset 清**（`game_loader.v:103-112` 清 `done/busy` 但没清
  `error`，只有下一次的第一个 header 字节在 118 行清它）。所以 `loader_fail` 只能在
  "确认收到 ≥1 个 header 字节"之后当回事 —— 片段里先过尺寸档（`ld_bytes < 1024` 先报
  ERR_SHORT），正好满足这个次序，但**不要**把 `loader_fail` 的判断提到尺寸检查前面。
- 端口新增一个信号，`boot_ctrl` 的任何**外部**实例都要接：见 §6 的
  `sim/integration/tb_integration.v:258` 那一行。

### 1.5 落地后怎么验证

1. `make lint`（新端口 + 新分支；Verilator 会报 UNUSEDSIGNAL 之类的话看一眼）。
2. **正常路径不回归**：`./tools/sweep_games.sh` 全量 → 仍然 **29 画面 / 2 黑 / 0 错误页**。
   这是最关键的一条：补丁 1 任何一个"等错拍"都会在这里变成大片错误页。
3. **截断文件必须报错**：在 SD 卡 `/roms/NES/` 放一个"头完整、PRG/CHR 缺一大截"的 `.nes`
   （比如取一个 128 KB PRG 的游戏，`head -c 40000` 保留前 40 KB，文件名 8.3）。加载它：
   - 补丁前：黑屏、无提示；
   - 补丁后：出现**错误页**（不是黑屏），`./tools/cap.sh` 抓到的不是黑帧；
     用 `make DEFS="-DRES_720P -DOSD_DBG"` 的位流看 footer 第一位应为 **6**
     （`docs/sd-card.md` 那张表：`{err_code, ld_bytes[7:0], file_size_kb[7:0]}`）。
4. **坏 header 仍走 4**：拿一个 `NES\x1a` 魔数被改坏的文件 → 错误码应为 **4**（没被新逻辑吃掉）。
5. **多出的字节不算错**：给一个正常 ROM 尾部追加几十字节 → 仍应正常进入游戏
   （`loader_done` 已经在 `file_done` 之前就响了）。
6. **超时路径**：把卡拔掉一半/用坏卡触发 `CARD ERROR`，确认 20 s 的 `LOAD_TIMEOUT_MS`
   行为没变（`file_error || loader_fail || timeout` 那个分支原样保留）。

> **落地记录（2026-11-26）**：按 §5 的合并块整块落地，唯一删减是 `OSD_FLAGS_DUMP` 那层
> `ifdef`（这棵树里该开关已被另一个 agent 删掉）；`top.v` 加了 `.loader_done(loader_done)`。
>
> - **正常路径不回归**：entry 0（1943）加载后 8 s 抓帧 **102 色**（与补丁前 sweep 记录的
>   102 色一致）；entry 4/2/20 都能进入游戏。全量 sweep 见 §2 的落地记录。
> - **截断路径（错误码 6）没有实测**：SD 卡在板子里，本会话没有往 `/roms/NES/` 放文件的
>   手段（不拆卡、没有卡座），所以 §1.5 第 3 条做不了。代码上按 §1.2 的时序复核过：
>   `downloading` 只在看见 `loader_done`（或 `loader_fail`/超时）之后才清，`mapper_flags`
>   的一拍余量保持成立；`make lint` 通过。
> - `ld_bytes` 的清零按 §1.3(f) 挪到 `S_LOAD` 入口，错误分支里那句删掉 —— 错误页的
>   `ld_bytes[7:0]` 因此能显示真实字节数。

---

## 2. 补丁 2：不支持的 mapper 要报错，不能静默挂死

### 2.1 现在怎么错的

没有任何地方校验 mapper 号。`cart.sv` 的 mapper 输出是 tri-state 默认值
（`cart.sv:59-62`）：

```verilog
59: tri0 prg_allow_b, vram_a10_b, vram_ce_b, chr_allow_b, irq_b;
60: tri0 [21:0] prg_addr_b, chr_addr_b;
61: tri0 [15:0] flags_out_b, audio_out_b;
62: tri1 [7:0] prg_dout_b, chr_dout_b;
```

没有任何 mapper 被 `me[...]` enabled 时：`prg_dout_b` 浮到 `tri1` = **8'hFF（开路总线）**，
`prg_addr_b` 是 0，`vram_ce_b` 是 0（PPU 的 nametable 访问不会被重定向到 VRAM）。于是 CPU
读到的是开路总线、PPU 拿不到有效的 name table，游戏**静默挂死**：没有 `CARD ERROR`，只是黑屏
（实测例子：`tools/sweep-results.md` 的 entry 10 = Contra = mapper 23）。

### 2.2 `cart.sv` 实际启用了哪些 mapper（可复查的抽取规则）

**抽取规则**：取 `cart.sv` 里**所有未被注释掉的** `me[N]` 字面量，只保留 `N < 256`。
`me` 是 1024 bit，下标是 `{submapper[1:0], mapper[7:0]}`（`cart.sv:1853-1854`
`me[{flags[18:17],flags[7:0]}] = 1'b1;`，其中 `flags[18:17]` 来自 `mapper_flags[18:17]` =
NES 2.0 submapper 低两位），所以 `N < 256` 就是"submapper 0 的 mapper N"，也正是 iNES 1.0
ROM 会命中的那一格。排除 `MMC0`（`cart.sv:68-71`，`.enable(1'b0)`，永远不生效）和只做混音的
`snd_*` 模块（它们的 enable 只是音频使能，映射用的还是同一个 `me[]`，不会引入表外的号）。

一条命令就能复现（**结果：114 个**）：

```bash
grep -vE '^[[:space:]]*//' rtl/vendor/nestang/cart.sv \
  | grep -oE 'me\[[0-9]+\]' | grep -oE '[0-9]+' \
  | awk '$1<256' | sort -n | uniq | wc -l          # -> 114
```

114 个号码（按组，组名就是 `cart.sv` 里的注释头）：

| 模块（`cart.sv` 里的名字） | mapper |
| --- | --- |
| MMC1 | 1, 155, 171 |
| Mapper28 "Tepples" | 0, 2, 3, 7, 28, 94, 97, 180, 185 |
| Mapper30 / 32 | 30 / 32 |
| MMC2 / MMC4 / MMC5 | 9 / 10 / 5 |
| MMC3（`mmc3_en`） | 4, 33, 37, 47, 48, 74, 76, 80, 82, 88, 95, 112, 118, 119, 154, 191, 192, 194, 195, 206, 207 |
| Mapper13 / 15 / 16 / 18 | 13 / 15 / 16, 153, 159 / 18 |
| Mapper34 / 41 / 42 / 65 | 34 / 41 / 42 / 65 |
| Mapper66（`mapper66_en`） | 11, 38, 46, 66, 86, 87, 101, 140, 145, 149 |
| Mapper67 / 68 / 69 | 67, 190 / 68 / 69 |
| Mapper71 / 72 / 77 / 78 / 79 | 71, 232 / 72, 92 / 77 / 70, 78, 152 / 79, 113, 133, 146, 148 |
| Mapper83 / 89 / 91 | 83 / 89, 93, 184 / 91 |
| Mapper107 / 111 / 165 | 107 / 111 / 165 |
| Mapper218 / 228 / 234 | 218 / 228 / 234 |
| RAMBO1 / NesEvent | 64, 158 / 105 |
| Namco 163（N163） | **19**, 210 |
| Mapper162 / Nanjing163 / Mapper164 | 162 / 163 / 164 |
| Sachen8259 / SachenJV001 / SachenNROM | 137, 138, 139, 141, 150, 243 / 136, 147, 132, 173, 172, 36 / 143 |
| JYCompany / Mapper225 | 90, 209, 211, 35 / 225, 255 |
| NSF player | 31（`me[31]`，音频混音也用到） |

**反向来看**：`cart.sv` 里**被注释掉**的整族是 VRC1(75)、VRC3(73)、VRC2/4(21/22/23/25/27)、
VRC6(24/26)、VRC7(85)、FDS(20)（`cart.sv:1219 / 1250 / 1281 / 1312 / 1343 / 1699` 全是注释）。
它们和"从来没实现过"的 mapper 一样，落到补丁 2 的"不支持"里。纯从 0..255 数字看：
**114 个支持，142 个不支持**。

### 2.3 Drop-in 片段

**(a) 声明**（放在 `boot_ctrl.v` 的 `localparam` 区，`:141` 之后）：

```verilog
    // ---- mapper support table (patch 2) --------------------------------------
    // One bit per mapper number 0..255: 1 = rtl/vendor/nestang/cart.sv actually
    // enables it.  Regenerate with:
    //   grep -vE '^[[:space:]]*//' rtl/vendor/nestang/cart.sv \
    //     | grep -oE 'me\[[0-9]+\]' | grep -oE '[0-9]+' | awk '$1<256' \
    //     | sort -n | uniq
    // then set bit N for every N in that list (114 numbers, 2026-11 tree).
    // A packed bitmap beats a 114-entry case: this is ~6-10 LUT6 for the whole
    // table, a case/priority chain on 8 bits costs tens of LUTs and 114 lines to
    // keep in sync by hand.
    localparam [63:0] MAPPER_BITS_0 = 64'h0001C67FD00DAEBF;  //  0.. 63
    localparam [63:0] MAPPER_BITS_1 = 64'h00C38A22FFCDF5FF;  // 64..127
    localparam [63:0] MAPPER_BITS_2 = 64'hC310383CCF7EBF30;  //128..191
    localparam [63:0] MAPPER_BITS_3 = 64'h80080512040EC00D;  //192..255

    function automatic mapper_supported;
        input [7:0] m;
        begin
            case (m[7:6])
            2'd0:    mapper_supported = MAPPER_BITS_0[m[5:0]];
            2'd1:    mapper_supported = MAPPER_BITS_1[m[5:0]];
            2'd2:    mapper_supported = MAPPER_BITS_2[m[5:0]];
            default: mapper_supported = MAPPER_BITS_3[m[5:0]];
            endcase
        end
    endfunction

    localparam [3:0] ERR_MAPPER = 4'd7;  // mapper not enabled in cart.sv
```

**(b) 主体**：在补丁 1 的 `file_done` 尺寸检查**之后**插一个 `else if`
（单独落地时就是 `boot_ctrl.v:437` 的 `end else begin` 之前）：

```verilog
                    end else if (!mapper_supported(loader_flags[7:0])) begin
                        // cart.sv only wires up the mappers in the table above.  For
                        // anything else its tri-state pulls leave PRG reads on open
                        // bus (prg_dout_b = tri1) and never assert vram_ce, so the
                        // game hangs on a black screen with no message at all.
                        // Refusing it here turns a silent hang into an error page.
                        downloading    <= 1'b0;
                        err_code       <= ERR_MAPPER;
                        state          <= S_LOADERR;
                        osd_state      <= 2'd3;
                        render_pending <= 1'b1;
                        fb_ms          <= 16'd0;
`ifdef DBG_TRACE
                        err_ms         <= ms_cnt - t0;
`endif
                    end else begin
                        ...  // patch 1: stream_end <= 1'b1;
                    end
```

> 可选加速：整个文件要先流完（最大 769 KB）才发现 mapper 不支持，白等 ~1 s。
> 想提前退出就在 `ld_bytes == 24'd16` 那一拍锁一个
> `mapper_bad <= ~mapper_supported(loader_flags[7:0]);`（header 收满 16 字节后
> `ines[]`/`loader_flags` 就稳定了），然后在 `file_valid` 分支里看到 `mapper_bad` 就跳
> `S_LOADERR`。代价是多一个寄存器 + 另一条出口，比上面这版更容易写错，建议先上简单版。

### 2.4 LUT 成本（老实估计）

| 方案 | 估计 | 维护性 |
| --- | --- | --- |
| 4 × 64 bit bitmap + 2 bit 选择（**推荐**） | **≈ 6–10 LUT6**：256×1 的查表在 XC7A50T 上是 4 个 LUT6（每个 64 项）+ 2 个选择 LUT | 一条命令重算，改一行常量 |
| `case (m) 0,1,2,...: ok=1; default: ok=0;`（114 项） | **≈ 40–120 LUT6**（yosys 会摊成平衡树），而且每次 `cart.sv` 变都要手抄 | 114 行容易漏 |

`top` 目前占 34 %（~17 k LUT），所以两者都放得下；但 bitmap 是"零维护"的那一侧，
而且它只花掉一个 64 bit 常量块的面积，值得。

### 2.5 风险

- **本来能跑的游戏被误判**：如果 bitmap 抄错一位，某个支持的 mapper 会被拒绝 —— 这类错误
  在 sweep 里**会表现为"多了一个错误页"**，比黑屏好查。落地前用 2.2 的命令重新生成
  bitmap 并逐位对一遍（把第 3 列数字和 `python`/`bc` 的结果 diff）。
- **用户可见的行为改变**：Contra 这类 VRC 游戏从"黑屏"变成"错误页"。这是**有意的**
  （错误比静默挂死好），但它会让 `tools/sweep-results.md` 里 entry 10 的 verdict 从
  `black` 变成 `error`，那份文件归别人维护，需要重跑 sweep 并更新。
- 只检查 `loader_flags[7:0]`：iNES 1.0 的 mapper 就是 8 位；iNES 2.0 的高 4 位
  `ines[8]` 被 `game_loader.v:68` 丢掉了，所以 >255 的 mapper 在这里本来就等于 0 附近的值，
  维持现状即可（不扩大改动面）。

### 2.6 落地后怎么验证

1. `./tools/sweep_games.sh --from 10 --to 10`：Contra 应出现**错误页**而不是黑屏
   （`./tools/cap.sh` 抓到的不是黑帧；`-DOSD_DBG` 位流里 footer 第一位 = **7**）。
2. `./tools/sweep_games.sh --from 17 --to 17`：mapper 19 在表里，**行为必须和以前一模一样**
   （黑屏、无错误页）—— 这一条专门防止 bitmap 漏掉 `me[19]`。
3. 抽查几个在表里的：entry 0（mapper 2）、entry 4/20（mapper 0）、entry 24（mapper 3）、
   entry 21（mapper 4）→ 都应正常出画面。
4. `./tools/sweep_games.sh` 全量 → 应该是 **29 画面 / 2 黑 / 0 错误页**，唯一的差别是
   entry 10（Contra，mapper 23）从 `black` 变成 `error`：**预期 29 画面 / 1 黑 / 1 错误页**。
5. 资源：`make` 后对比 nextpnr 的 LUT 数，预期 +10 LUT 左右（34 % 不变）。

> **落地记录（2026-11-26）**：落地**之前**重新跑了 §2.2 的抽取命令（`cart.sv` 已被另一个
> agent 打了 CHR-RAM 的 `PORT PATCH`）：仍然 **114 个**号，而且用 python 把列表反解成
> `MAPPER_BITS_0..3` 再 round-trip 回来 —— 与 §2.3 的四个常量**逐位一致**
> （missing = extra = 空集），说明那条 CHR-RAM 改动没有动任何 `me[]` 下标。
>
> 上板反证：entry 10（`HUN_DO-1.NES` = Contra = mapper 23，VRC2/4 在 `cart.sv` 里是注释）
> 由**黑屏变错误页**；entry 17（mapper 19 在表里）**行为不变**（仍黑屏、不出错误页）；
> entry 0/4/20/21/24 照常出画面。

---

## 3. 补丁 3：复位后的输入闸门（先把按钮全松开，再交给游戏）

### 3.1 两个症状，一个根因

1. **游戏第一帧就看到按住的键**：`reset_nes` 一放，NES 第 1 帧就 `$4016` 采样。如果加载期间
   玩家一直按着 START（或键盘 Enter），某些游戏会**以暂停状态开机**，或者直接吃掉第一次输入。
2. **菜单确认是电平触发**：`boot_ctrl.v:125` 的 `confirm` 是电平，`:382` 的触发条件是
   `(cfm_press | confirm) & menu_armed | auto_confirm`，其中 `menu_armed` 默认恒为 1
   （`MENU_ARM_MS` 不定义时是 `16'd0 <= menu_ms`）。所以**上电就按着 START/SELECT/A**，
   菜单一出现就立刻自动确认，把第一个游戏加载了 —— 玩家根本没选。

### 3.2 现有关键代码

`rtl/board/boot_ctrl.v:123-127`：

```verilog
123:     // Confirm on Start, Select or A so any of the obvious keys works:
124:     //   Enter / 右Shift / 空格 on a keyboard, Start or A on a pad.
125:     wire        confirm    = (btns[3] | btns[2] | btns[8]);
126:     reg  [1:0]  cfm_sync;
127:     wire        cfm_press  = cfm_sync[0] & ~cfm_sync[1];
```

`rtl/board/boot_ctrl.v:378-382`：

```verilog
378:                 // Fire on the edge *or* while the key is held.  A menu only
379:                 // needs one trigger and the state leaves S_MENU immediately, so
380:                 // accepting the level as well makes it immune to an edge that
381:                 // was consumed before the menu appeared.
382:                 if ((cfm_press | confirm) & menu_armed | auto_confirm) begin
```

`rtl/board/boot_ctrl.v:437-450`（放 NES 的那一拍，补丁 1 之后变成 `stream_end` 分支）见 §1。

### 3.3 两个候选方案，选哪个

| 方案 | 做法 | 优点 | 缺点 |
| --- | --- | --- | --- |
| A 时间闸门 | `reset_nes` 松开后 **~30 帧（≈500 ms）** 内把合并向量清零 | 简单、绝对有界 | **会吞掉真实输入**：自动化脚本在 `running` 起来后几十 ms 就发 `PRESS`（`tools/espkeys.sh` 收完 ACK 立刻下一条），正好落在窗口里 → 回归会变 flaky；而且它**修不了**菜单自动确认（菜单读的是 boot_ctrl 的 `btns`，不是 `nes_btn`） |
| B 全松条件 | 只有在**所有键都松开过**之后才允许确认菜单 / 才允许把 `running` 抬起来 | 不吞任何真实输入；两个症状一起修；零延时（玩家松手的那一拍就放行） | 需要**有界逃生**，否则一个物理卡住的键会让板子永远开不了机 |

**推荐 B（全松条件），放在 `boot_ctrl` 里**，理由：

1. 它卡住的是"有害的那一次状态转换"，而不是任意一段时间窗；
2. 只有 `boot_ctrl` 能同时修两个症状 —— `top.v` 里 `nes_btn` 的闸门管不到菜单确认、
   也管不到 `fallback` 路径的 `running`（`use_builtin` 那条路根本不经过 `running`）；
3. `boot_ctrl` 已经有 ms 时基（`ms_cnt`），做"2 s 逃生"不用新计数器；
4. 配套措施清楚：`HID OFF`（`CONSOLE.md`）可以把 USB 那一路的粘键屏蔽掉，SNES 手柄卡键则
   拔手柄 —— 两条都是现有、已在文档里的手段。

具体两处：

- **菜单确认**：`confirm` 电平必须加一个"上电后见过全松"的锁存（`btn_armed`）。卡住的键会让
  菜单无法确认，但**翻页仍然可用**（`up_press/down_press` 是边沿），所以不会真的变砖。
- **交给游戏**：`running` 抬起来之前要求 `btns == 12'd0`，**外加 2 s 逃生**：2 s 内一直有键
  按着就直接放行（宁可"游戏第一帧看到按住的键"，也不能因为桥接的粘位而永远不开机）。

### 3.4 Drop-in 片段

**(a) 声明**（`boot_ctrl.v:126` 附近）：

```verilog
    // "Every button has been seen released at least once since power-on."  A key
    // held while the menu appears must not count as a press: `confirm` is a level
    // and the menu confirms on it, so without this a START held at power-on loads
    // the first game by itself.
    reg         btn_armed;
    reg  [15:0] gate_t0;                 // ms stamp: when the release gate armed
    localparam [15:0] GATE_ESCAPE_MS = 16'd2000;   // stuck key must not brick boot
```

**(b) 每拍更新**（放在 `boot_ctrl.v:288` 那组 `cfm_sync <= ...` 旁边）：

```verilog
            if (btns == 12'd0)
                btn_armed <= 1'b1;
```

复位分支（`boot_ctrl.v:263-266` 附近）加 `btn_armed <= 1'b0;` 和 `gate_t0 <= 16'd0;`。

**(c) 菜单确认**（`boot_ctrl.v:382`）：

```verilog
                // `btn_armed` gates the LEVEL form of the confirm: a key that was
                // already down when the menu appeared (or a stuck bridge bit) no
                // longer confirms by itself, but an edge still works the moment
                // every key has been up once.
                if (((cfm_press | confirm) & menu_armed & btn_armed) | auto_confirm) begin
```

**(d) 交给游戏**（补丁 1 的 `loader_done` 分支里）：

```verilog
                    if (loader_done && !loader_fail) begin
                        // Do not hand the console over while a button is still
                        // down: the NES polls $4016 on its very first frame, so a
                        // START held through the load boots some games paused.
                        // Bounded by 2 s so a jammed pad key or a stuck bridge bit
                        // cannot keep the console from ever starting.
                        if (btns == 12'd0 ||
                            (ms_cnt - gate_t0) > GATE_ESCAPE_MS) begin
                            downloading <= 1'b0;
                            running     <= 1'b1;
                            state       <= S_RUN;
                        end
                    end else if (loader_fail) begin
```

`gate_t0` 在 `file_done` 被接受的那一拍（`stream_end <= 1'b1;` 旁边）打上
`gate_t0 <= ms_cnt;`。—— 不要用 `t0`：那是 S_LOAD 入口的时戳，大文件加载本身就可能超过 2 s，
逃生会立刻触发，等于没有闸门。

### 3.5 风险

- **卡键导致不能确认**（方案 B 的固有代价）：START/SELECT/A 之一物理卡住时，菜单可以滚动
  但按 Enter 不响应。处置：`HID OFF`（USB 侧）或拔手柄；这也是为什么**翻页不走这条闸门**。
  如果 lead 觉得这个代价不可接受，可以把 `btn_armed` 的确认路径再放宽成
  `(cfm_press | (confirm & (btn_armed | (menu_ms > 16'd3000))))`（3 s 后无脑接受），
  代价是"上电按着 START"会晚 3 s 自动加载。
- **多等最多 2 s 才开机**（桥接/手柄有粘位时）。日志/画面上看是"加载完停在最后一帧画面"，
  容易被误当成卡死 —— 建议 `-DOSD_DBG` 位流的 footer 里能看到按键向量 `{4'd0, btns, 4'd0}`，
  有非零就说明是闸门在等松手。
- **`btns` 包含 4 个板载按键**（`pad_input.v` 的 `KEY_FALLBACK_ALWAYS` 分支），按住板载键
  也会等，最长 2 s。
- **残留缺口（已知，不在本补丁内）**：`use_builtin` 回退路径不经过 `running`，
  `reset_nes` 是由 `top.v:515-526` 的 `~loading & loading_r` 放的，所以**内置 ROM 那条路
  仍然可能第一帧就看到按住的键**。要一起修就得把闸门挪到 `top.v` 的 `nes_btn` 附近，但那
  还要在 `top.v` 里再做一个 ms 时基（现有 `hb_cnt` 是 24 bit/21.6 MHz ≈ 0.78 s 就翻一圈），
  而且 `btns` 在 `top.v` 里声明在 `always` 块**之后**（540 行 vs 515 行），要挪声明。
  收益（只有 SD 坏掉回退时才遇到）不值这个改动面，所以留作已知限制。

### 3.6 落地后怎么验证

1. **菜单不再自动确认**：SRAM 重载位流后**立刻** `./tools/espkeys.sh btn 008`（按住 START），
   用 `./tools/cap.sh` 等到菜单出现，**再等 3 s 仍然停在菜单上**（补丁前会立刻开始加载，
   画面变成 loading/游戏）。然后 `./tools/espkeys.sh clear` + `press enter` → 正常加载。
2. **第一帧不再"带键开机"**：选一个 START 会暂停的游戏（entry 20 Battle City 可以：
   START = 开始/暂停菜单）。流程：`btn 008`（按住 START）→ `press a`（用 A 确认，避免和
   START 冲突）→ 等加载完 → `clear` → `./tools/cap.sh`。补丁前会看到"暂停/开始菜单"画面，
   补丁后应直接进正常游戏画面。
3. **输入没被吞**：紧接着 `./tools/espkeys.sh press down`（游戏里能上下移动菜单/坦克），
   确认立刻生效 —— 这同时验证了方案 A 会引入的"窗口期吞键"问题不存在。
4. **全量回归**：`./tools/sweep_games.sh` 必须仍然是 **29 画面 / 2 黑 / 0 错误页**。
   sweep 的每一步都是"按一下松一下"，`btn_armed` 早已为 1，所以不该有任何差异 ——
   有差异就说明闸门写错了（比如用 `btns` 的某一拍采样去卡 `press`）。
5. `make lint`（`btns == 12'd0` 的位宽要匹配）。

> **落地记录（2026-11-26，含一处偏离）**：按 §3.4 落地，释放闸门（§3.4(d)）一字不动；
> **但 (b) 的 `btn_armed` 改成"只在菜单期间有效"**：
>
> ```verilog
> if (state != S_MENU)  btn_armed <= 1'b0;   // 偏离：原文是"上电以来"语义
> else if (btns == 12'd0) btn_armed <= 1'b1;
> ```
>
> **偏离原因（实测，不是口味问题）**：按原文"上电以来见过一次全松"在真板上是**死代码**。
> 所有输入通路在复位后都有一个 `btns == 0` 的窗口（`uart_btn` 要等第一帧 UART，~16 ms；
> `pad_input` 要等第一次扫描），而 `boot_ctrl` 出复位比这早得多，所以 `btn_armed` 在菜单
> 出现前早就是 1。实测（§3.6 第 1 条的做法）：SRAM 重载**前**就 `btn 008` 按住 START，
> 菜单出现后仍然自动确认进游戏 —— 抓帧 **103 色 = 1943 画面**，不是菜单的 12 色。
> 改成"菜单期间"语义后同一实验：菜单**停住**（12 色，OCR 仍读出 `NES SD LOADER` 和选中项
> `1943_Z-1.NES`），`clear` 之后 `press enter` 正常加载。这样 §3.6 第 1 条才真正成立。
>
> **释放闸门实测**：菜单上按住 B（`btn 001`，不触发导航）→ `press a` 确认 →
> 加载完成后 NES **不松复位**：确认后 ~2 s 抓帧仍是菜单 + `LOADING...`（12 色，OCR 读到
> `LOADING...`），约 2 s 后（逃生窗口到期）才变 1943 画面（96 色）。对照组（不按键）在
> 同一时刻抓帧已经是 1943 画面（27 色）→ 闸门确实在等松手，而且没有吞掉真实输入。
>
> **代价**（§3.5 已列）：START/SELECT/A 卡住时菜单不能确认（翻页仍可用）；`uart_btn` 有
> 250 ms 链路超时会把粘位清成 0，所以桥接粘键不会真的锁死菜单。

---

## 4. 补丁 4：P2 手柄寄存器从不装载 —— **⚠ 与本任务书给的一行不一致，先看 4.2**

### 4.1 现状

`rtl/board/top.v:584-600`（原文）：

```verilog
584:     wire joypad_strobe = joypad_out[0];
585:     reg  [7:0] joypad_bits;
586:     reg  [7:0] joypad_bits2;
587:     reg  [1:0] last_joypad_clock;
588:
589:     always @(posedge clk_nes) begin
590:         if (joypad_strobe)
591:             joypad_bits <= nes_btn;
592:         if (!joypad_clock[0] && last_joypad_clock[0])
593:             joypad_bits <= {1'b1, joypad_bits[7:1]};
594:         if (!joypad_clock[1] && last_joypad_clock[1])
595:             joypad_bits2 <= {1'b1, joypad_bits2[7:1]};
596:         last_joypad_clock <= joypad_clock;
597:     end
598:
599:     assign joypad1_data = {4'b0, joypad_bits[0]};
600:     assign joypad2_data = {4'b0, joypad_bits2[0]};
```

`joypad_bits2`（= `$4017`，2P）**只在 595 行被移位，从来没有被装载**。

### 4.2 ⚠ 极性核对：这棵树里 **1 = 按下**，所以正确的一行是 `8'h00` 而不是 `8'hFF`

任务书说"Xilinx FF 上电为 0 → 前 ~8 次读 `$4017` 读到 A 按下，之后稳定到全松开"，
并给出补丁 `joypad_bits2 <= 8'hFF;`。**这个描述和代码里的约定是反的。** 依据（全在树里，
可以复核）：

1. 595/593 行移位时**补 1**：`{1'b1, ...}` —— 如果 1 表示"松开"，那么第 9 次及以后的读
   会读到"全部松开"，这正是真实 4021 的行为（串行输入接高）；如果 1 表示"按下"，
   就是"全部按下"。两种解释都说得通，所以要看装载值 ↓
2. 591 行装载的 `nes_btn` 是从 `btns` 直接拼出来的（`top.v:573-582`），而 `btns` 是
   **高有效 1 = 按下**：`rtl/input/pad_input.v:131` 明确写着
   `output reg [11:0] btns, // SNES-order button vector, active HIGH (1 = pressed)`，
   `uart_btn`/`pad_input` 的输出同构，`bridge_buttons.h` 的 `BTN_*` 也是 1 = 按下。
   所以 **P1 的向量里 1 = 按下**，这就是 CPU 看到的约定。
3. 硬件实测反证：如果这个 core 约定为 0 = 按下，那么"没按任何键"（`nes_btn = 0`）会被游戏
   理解成"八个键全按住"，任何游戏都不可能正常显示标题画面。而 `tools/sweep-results.md`
   记录 entry 20（Battle City）**能用 START 开始、能用方向键开**，entry 2（Twinbee）
   "忽略 START/DOWN" —— 都只在 1 = 按下时成立。

**按这个约定重算 `joypad_bits2` 的实际行为**：

| 时刻 | `joypad_bits2` | `$4017` bit0 | 游戏看到的 |
| --- | --- | --- | --- |
| 上电（FF 初值 0） | `8'h00` | 0 | 全松开 ✅（碰巧正确） |
| 第 1 帧的第 9 次及以后读 | `8'hFF`（补足了 1） | 1 | **全按下** ❌ |
| 第 2 帧起（**从不重装**） | `8'hFF` | 1 | **全按下，永久** ❌ |

也就是说真正的 bug 比任务书写得**更严重**：不是"上电前 8 次读错"，而是**从第二帧开始，
2P 永远是"全部按键按下"**，因为 `joypad_bits2` 只会一直补 1、永远不会被重新装载。
（`joypad_bits`/P1 不受影响：每一帧的 strobe 都会用 `nes_btn` 重新装载。）

**因此：**

- 按本树约定，正确的一行是 `joypad_bits2 <= 8'h00;` —— "没有插 2P 手柄"时 P1 那条路装载的
  就是 `nes_btn = 0`，让 P2 保持一致（同样 0 = 全松开），并且每帧重新装载，消掉"第 9 次读
  及以后全是 1"的残留。
- 任务书给的 `8'hFF` 只在"1 = 松开"的极性下成立。**在本树里贴 `8'hFF` 会把 P2 从第 1 次读
  就变成"全按下"，等于把这个补丁变成反效果。**
- 如果 lead 有别的证据坚持 `8'hFF`（例如认为 CPU 侧还有一层取反），那就**先别贴这个补丁**，
  先把极性钉死：在游戏里用 `./tools/espkeys.sh press down` 验证 1P 的方向键是否生效
  （生效 ⇒ 1 = 按下 ⇒ 用 `8'h00`）；再做一版把 `nes_btn` 取反的临时位流，看方向键是否反过来
  （反了 ⇒ 1 = 按下的结论二次确认）。

### 4.3 Drop-in 片段

```verilog
    always @(posedge clk_nes) begin
        if (joypad_strobe) begin
            joypad_bits  <= nes_btn;
            // P2 has no pad wired: reload it on the same strobe like the hardware
            // does, instead of letting it shift in 1s forever.  With no pad the
            // vector is "all released", which in this path is 0 (nes_btn for P1 is
            // built from btns, active HIGH 1 = pressed) -- NOT 8'hFF.  Without
            // this reload, $4017 reads "every button pressed" from the second
            // frame on, which fools games that probe port 2 (4-player adapters,
            // 2P mode checks).
            joypad_bits2 <= 8'h00;
        end
        if (!joypad_clock[0] && last_joypad_clock[0])
            joypad_bits <= {1'b1, joypad_bits[7:1]};
        if (!joypad_clock[1] && last_joypad_clock[1])
            joypad_bits2 <= {1'b1, joypad_bits2[7:1]};
        last_joypad_clock <= joypad_clock;
    end
```

（可以写成 `joypad_bits2 <= 8'h00;` 一行，紧跟在 591 行后面；`begin/end` 只是为了一眼看出
"strobe 同时装两个寄存器"。）

### 4.4 风险

- **极低**。读 1..8 的行为没变（本来就是全松开），只有"第 9 次读及以后"和"第二帧起"
  从全按下变成全松开。1P 游戏完全不受影响；2P/4P 探测类游戏只会变正常。
- 唯一需要留意的是**极性判断本身**（见 4.2）。贴之前花 2 分钟按 4.2 的三条依据复核一遍，
  这是本补丁唯一可能的坑。
- 另一个"不改"的取舍：真实硬件上**没插手柄**的端口读到的是 **1**（开路总线拉高），
  这棵树 P1 没手柄时读到的是 **0**（`nes_btn = 0`）。要"像真机"就得把两条端口都改，
  而这个补丁的目标只是"P2 别乱报按键"，所以选择与 P1 保持一致。

### 4.5 落地后怎么验证

1. `make lint` + `make`；位流里 LUT 数应完全不变（只是多了一个 8 bit 装载口）。
2. 全量回归 `./tools/sweep_games.sh` → 29 画面 / 2 黑 / 0 错误页，与打补丁前**逐项一致**
   （这个补丁不该改变任何现有游戏的画面）。
3. 直接读 `$4017` 的 ROM 不在卡上，所以没有"看一眼就确认"的硬件测试。想真正验证：
   - 在 `sim/full`（Verilator 全设计）里跑一次，抓 `$4017` 的读数据（`nes.v:548` 的
     `raw_data_bus`），确认第 9 次读以后 bit0 = 0；或
   - 用 `iverilog` 单独搭一个只包含 `top.v` 里这段寄存器的 20 行 tb（不现实，这段逻辑住
     在顶层，抽出成本比收益高）。
   折中：**以回归不变为准**，并在 `docs/` 里把它记为"逻辑修正，无可见回归"。

> **落地记录（2026-11-26）**：极性按 §4.2 复核后确认 **1 = 按下**，所以装载值取 **`8'h00`**
> （不是任务书原文的 `8'hFF`）。证据：`rtl/input/pad_input.v` 明确写 `btns` active HIGH
> (1 = pressed)，`nes_btn` 由它直连 `joypad_bits`（无反相），`nes.v:546` 把
> `joypad1_data[0]` 直接拼进 `$4016` 的 bit0；真机上"不按键 → 0"的游戏行为正常（1943 能
> 完整出标题、SMB 能暂停/继续、方向键有效）—— 若 0 是"按下"，不按键时所有游戏都会看到
> 八个键全按住。
>
> ### 4.6 硬件 A/B：这条补丁把 SMB 修好了（Twinbee 仍 inconclusive）
>
> **判据**：SMB 的标题/attract demo 的 HUD 只画 `时间` 两个字、**不带计时数字**；真正进
> 游戏后 HUD 才有会跳的 3 位计时。用"计时区（x 1005..1105, y 20..75）白色像素数"判定：
> **标题/attract = 328，游戏中 = 570~633**（对着已知的游戏中画面 391/328 校准过）。
>
> | 位流 | 说明 | entry 4 连按 START 4 次后的计时区 |
> | --- | --- | --- |
> | 补丁前（从备份源码重建，`0b201a09…`，LUT 15461 = 基线） | 四个补丁都没上 | 328 / 328 / 328 / 328 → **始终没进游戏** |
> | **只加补丁 4**（同一棵补丁前树 + 一行 `joypad_bits2 <= 8'h00`，`0ad26c0e…`） | 其余三个补丁都没上 | 328 → **580 → 598** → 进游戏 |
> | 全补丁（`6e454cd7…`） | 最终 release | 进游戏 |
>
> **只加补丁 4 就能从"标题不响应"变可玩**，而且进游戏后：START 能暂停（两次抓帧逐字节
> 相同 = 画面冻结）、再按一次计时恢复；按住 RIGHT 马里奥前进、镜头滚动、计时从 391 往下走。
> 任务书的假设（游戏通过 `$4017` 探测 2P/外设，读到"全按下"后锁进错误模式）**在 SMB 上
> 成立**。
>
> **Twinbee（entry 2）= inconclusive，没有证据说补丁修好了它。** 事实：标题
> （`兵蜂` / `Konami` / `玩家选择` / `1 人玩家`）渲染正确，随后自动进入 attract demo
> （海岛 + 蜜蜂飞机 + 敌人，逐帧在动）；但**没法把"输入是否被接受"和 attract demo 分开**：
> - 标题/DOWN/START 之后抓到的画面既可能是 demo、也可能是游戏，因为标题和 demo 是自动循环的；
> - 按住 LEFT 时飞机 x 有一次朝左的对应（433 vs RIGHT 时 945），但按住 UP 时飞机**没有**
>   到屏幕顶部，不能证明受控；
> - 补丁前 / 只加补丁 4 / 全补丁 三个位流上，Twinbee 的画面行为看不出差别。
>
> 要定论需要能可靠读出游戏内状态（暂停/命数/得分）的手段，本会话没有做到。**注意这和
> SMB 不同：SMB 有一条硬判据（计时数字）把"标题/attract"和"游戏中"区分开，Twinbee 没有。**

---

## 5. 合并后的完整代码块（1 + 2 + 3 一起落地时用这块）

`boot_ctrl.v` 的声明区（替换 `:132-141`）：

```verilog
    reg  [23:0] ld_bytes;                // bytes actually streamed into GameLoader
    reg  [3:0]  err_code;                // why the last load failed
    reg  [15:0] start_wait;              // ms since file_start with no data
    reg  [2:0]  start_retry;             // how many times we re-asked for the stream

    // ---- patches 1/3: wait for the loader, then for the player's fingers ----
    reg         stream_end;              // file_done seen and size class accepted
    reg  [11:0] finish_wait;             // clocks spent waiting for loader_done
    reg  [15:0] gate_t0;                 // ms stamp for the release gate's escape
    reg         btn_armed;               // every button has been up at least once
    localparam [11:0] FINISH_WAIT_MAX = 12'd4095;  // ~190 us @ 21.635 MHz
    localparam [15:0] GATE_ESCAPE_MS  = 16'd2000;  // a stuck key must not brick boot

    localparam [3:0] ERR_NONE   = 4'd0,
                     ERR_FILE   = 4'd1,  // fat32 reported file_error
                     ERR_SHORT  = 4'd2,  // stream ended with too few bytes
                     ERR_BIG    = 4'd3,  // PRG/CHR bigger than the cartridge
                     ERR_BADROM = 4'd4,  // GameLoader rejected the header
                     ERR_TIMEOUT= 4'd5,
                     ERR_INCOMPLETE = 4'd6,  // patch 1: loader never finished
                     ERR_MAPPER     = 4'd7;  // patch 2: mapper not in cart.sv
```

复位分支（`:265-266` 附近）补：

```verilog
            ld_bytes       <= 24'd0;
            err_code       <= 4'd0;
            stream_end     <= 1'b0;
            finish_wait    <= 12'd0;
            gate_t0        <= 16'd0;
            btn_armed      <= 1'b0;
```

每拍更新（`:288` 旁边）：

```verilog
            if (btns == 12'd0)
                btn_armed <= 1'b1;
```

`S_MENU` 的确认分支（替换 `:382-390`）：

```verilog
                // `btn_armed` gates the LEVEL form of confirm: a key already down
                // when the menu appears (or a stuck bridge bit) must not load a
                // game by itself.  The edge form still works immediately.
                if (((cfm_press | confirm) & menu_armed & btn_armed) | auto_confirm) begin
                    state          <= S_LOAD;
                    osd_state      <= 2'd2;
                    render_pending <= 1'b1;
                    file_sel       <= sel;
                    file_start     <= 1'b1;
                    downloading    <= 1'b1;      // rising edge resets GameLoader
                    ld_bytes       <= 24'd0;     // fresh counter for this attempt
                    stream_end     <= 1'b0;
                    t0             <= ms_cnt;
                end
```

`S_LOAD` 里 `file_valid` 之后到分支结束（替换 `:416-466`）：

```verilog
                if (stream_end) begin
                    // Bytes are all in; now wait for GameLoader's own verdict.  The
                    // cartridge only learns its mapper when top.v latches
                    // mapper_flags on loader_done, so releasing earlier would run
                    // the game with mapper 0 and a zero PRG/CHR mask (black screen).
                    if (loader_done && !loader_fail) begin
                        // ... and only with every button up: the NES samples $4016
                        // on its very first frame, so a START held through the load
                        // boots some games paused.  2 s escape so a jammed key or a
                        // stuck bridge bit cannot stop the console from starting.
                        if (btns == 12'd0 ||
                            (ms_cnt - gate_t0) > GATE_ESCAPE_MS) begin
                            downloading <= 1'b0;
                            running     <= 1'b1;
                            state       <= S_RUN;
                        end
                    end else if (loader_fail) begin
                        downloading    <= 1'b0;
                        err_code       <= ERR_BADROM;
                        state          <= S_LOADERR;
                        osd_state      <= 2'd3;
                        render_pending <= 1'b1;
                        fb_ms          <= 16'd0;
`ifdef DBG_TRACE
                        err_ms         <= ms_cnt - t0;
`endif
                    end else if (finish_wait != FINISH_WAIT_MAX) begin
                        finish_wait <= finish_wait + 12'd1;
                    end else begin
                        // No verdict within ~190 us: the image declares more bytes
                        // than the stream delivered -> truncated.
                        downloading    <= 1'b0;
                        err_code       <= ERR_INCOMPLETE;
                        state          <= S_LOADERR;
                        osd_state      <= 2'd3;
                        render_pending <= 1'b1;
                        fb_ms          <= 16'd0;
`ifdef DBG_TRACE
                        err_ms         <= ms_cnt - t0;
`endif
                    end
                end else if (file_done) begin
                    // The cartridge provides 480 KB of CHR space and 512 KB of PRG,
                    // but the accepted-image limit kept here is still the familiar
                    // 256 KB CHR class (and 512 KB PRG) ...
                    if (ld_bytes < 24'd1024 ||
                        loader_flags[10:8] > 3'd5 || loader_flags[13:11] > 3'd5) begin
                        err_code <= file_error      ? ERR_FILE  :
                                    (ld_bytes < 24'd1024) ? ERR_SHORT : ERR_BIG;
                        downloading    <= 1'b0;
                        state          <= S_LOADERR;
                        osd_state      <= 2'd3;
                        render_pending <= 1'b1;
                        fb_ms          <= 16'd0;
`ifdef DBG_TRACE
                        err_ms         <= ms_cnt - t0;
`endif
                    end else if (!mapper_supported(loader_flags[7:0])) begin
                        // patch 2: refuse instead of hanging on open bus
                        downloading    <= 1'b0;
                        err_code       <= ERR_MAPPER;
                        state          <= S_LOADERR;
                        osd_state      <= 2'd3;
                        render_pending <= 1'b1;
                        fb_ms          <= 16'd0;
`ifdef DBG_TRACE
                        err_ms         <= ms_cnt - t0;
`endif
                    end else begin
`ifdef OSD_FLAGS_DUMP
                        // the bring-up aid parks a successful load on the error
                        // page on purpose; it must never start the NES
                        state          <= S_LOADERR;
                        osd_state      <= 2'd3;
                        render_pending <= 1'b1;
                        fb_ms          <= 16'd0;
`else
                        stream_end  <= 1'b1;    // patch 1: release is deferred
                        finish_wait <= 12'd0;
                        gate_t0     <= ms_cnt;  // patch 3: start the escape timer
`endif
                    end
                end else if (file_error || loader_fail ||
                             (ms_cnt - t0 > LOAD_TIMEOUT_MS)) begin
                    // unchanged
                    downloading    <= 1'b0;
                    state          <= S_LOADERR;
                    osd_state      <= 2'd3;
                    render_pending <= 1'b1;
                    fb_ms          <= 16'd0;
`ifdef DBG_TRACE
                    err_ms         <= ms_cnt - t0;
`endif
                    err_code       <= file_error  ? ERR_FILE :
                                      loader_fail ? ERR_BADROM : ERR_TIMEOUT;
                end
```

`top.v` 的两处：`.loader_done(loader_done)`（`:312` 后）和 P2 装载（§4.3）。
`boot_ctrl` 端口新增 `loader_done`，声明见 §1.3(a)，bitmap + 函数见 §2.3(a)。

---

## 6. 落地面-checklist

| # | 项 | 谁/哪里 |
| --- | --- | --- |
| 1 | `boot_ctrl` 的新端口 `loader_done`：`sim/integration/tb_integration.v:258` 只接了 `.loader_fail(1'b0)`。如果按 `sim/integration/Makefile` 的 `RTL=` 选项对着**活树**重建这个 bench，必须补 `.loader_done(1'b1)`（或建个模型），否则 tb 会永远等不到 `loader_done` 而超时。默认用的是冻结快照 `rtl_snapshot/`，不受影响。**`sim/**` 不在本文件的改动范围**，留给落地 agent。 | `sim/integration/tb_integration.v` |
| 2 | `docs/sd-card.md` 的 `-DOSD_DBG` 错误码表（1–5）要补 **6 = 流提前结束 / 7 = 不支持的 mapper** —— 补丁已经落地（2026-11-26），但 `docs/sd-card.md` 不在本轮可写范围，**仍然待办**。 | `docs/sd-card.md` |
| 3 | 落了补丁 2 之后，`tools/sweep-results.md` 的 entry 10 verdict 会从 `black` 变成 `error`，需要重跑 `tools/sweep_games.sh` 更新（那份文件归别人）。 | `tools/sweep-results.md` |
| 4 | 落了补丁 1 之后，"已知限制"里可以加一句"截断/坏镜像现在会显示错误页而不是黑屏"（本文件不改 `docs/sd-card.md` 的现有结论，因为现在还没落地）。 | `docs/sd-card.md` |
| 5 | `CONSOLE.md` 里"3. 松手拉伸 `HOLD_MS = 50 ms`"是**旧固件**的说法（`mcu/esp32s3_usb_bridge/CONSOLE.md:101` 及 `:21,:71,:100,:128` 的 60 Hz），与当前固件（~62.8 Hz、只拉伸 tap、没有 `HOLD_MS`）不一致；这份文件不在本次可写范围（只能写 `docs/**`），留给 lead 指派。 | `mcu/esp32s3_usb_bridge/CONSOLE.md` |

---

## 7. 核对过、但**没有**改的不一致（供 lead 决策）

1. **任务书说"截断镜像会让卡带没有任何 mapper 使能"** —— 实测代码里 `mapper_flags` 上电初值
   是 0，所以 `me[0] = 1`，选中的是 **Mapper 0 + 全零 PRG/CHR mask**（`cart.sv:1857-1880`），
   而不是"一个都没使能"。用户可见结果一样（黑屏/垃圾、无错误提示），补丁 1 的动机不受影响，
   本文件按代码的准确说法写（§1.1）。
2. **任务书说"枚举日志已挪到取描述符之后"** —— 代码里没有：`usb_bridge_main.c:845` 那条
   `HID iface=... desc=%u bytes -> ...` 仍在 `hid_host_get_report_descriptor()`（`:871`）**之前**，
   `dlen/desc` 还是初值，所以它**永远**打印 `desc=0 bytes -> UNKNOWN`。真正在取完之后打印的是
   `:885` 的 `kind still unknown (desc=read|NULL ...)` 警告。`docs/input-bridge.md` 已按实际
   情况写（并注明这是个纯显示问题、改法是把它挪到 871 行之后），**没有**改固件（不在可写范围）。
3. **任务书补丁 4 的 `8'hFF`** —— 见 §4.2：本树是 1 = 按下，正确值是 `8'h00`；`8'hFF` 会变成反效果。
   **落地时按 `8'h00` 实施，并用 A/B 位流证明这一行就是 SMB 的修复点**（见 §4.6）。
4. **`boot_ctrl.v:436` 在错误分支清 `ld_bytes`** —— 这让错误页的"已收字节数"永远是 00，
   并且使"超时后再加载"时 `ld_bytes` 带着上一局的残值（还会让 400 行的重发逻辑失效）。
   属于要改 RTL 的事，本文件把它并进补丁 1（§1.3(f)）；如果补丁 1 不落地，这条作为独立小 bug 记录。
5. **`boot_ctrl.v:57-59` 的 `/* verilator lint_off UNUSEDSIGNAL */` 包着 `loader_flags`** ——
   但 `loader_flags` 在 `:424-425` 明明被用了，这个 pragma 是陈旧的。纯 lint 洁癖，没动。
6. **`GameLoader` 的 `error` 不被 reset 清**（`game_loader.v:103-112` 清了 `done/busy` 但没清
   `error`，只有下一个 header 的首字节在 `:118` 清）—— 补丁 1 的判断次序已经照顾到（先过
   `ld_bytes < 1024`），但这是将来改动时容易踩的坑，记在这里。
7. **`tools/sweep-results.md` 的 `black` 判定是"≤4 种颜色"**，而 `tools/cap.sh` 的文档说
   "≤2 色 = 空/黑"。两个阈值不同（sweep 把 4:3 黑边算进去了）。两份文件都不归我改，
   只在 `docs/sd-card.md` 里引用 sweep 的口径。
