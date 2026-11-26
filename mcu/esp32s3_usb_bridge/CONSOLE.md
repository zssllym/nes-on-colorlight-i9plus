# ESP32-S3 桥接：UART0 控制协议（PC → FPGA 按键注入）

给自动化 agent 用的接口说明。**固件仍然完全保留 USB 键盘/手柄功能**，这个协议只是在
同一路 UART 上**额外**叠加的一个命令通道。

```
  PC ──(/dev/ttyUSB0, 115200 8N1)──▶ ESP32-S3 UART0 ──┬─▶ UART1 GPIO17 ──▶ FPGA uart_btn
                                                      └─▶ 日志（同一路串口，文本混在一起）
```

- 主机命令：**一行 ASCII**，`\n` 或 `\r` 结尾，大小写不敏感，token 之间空格/Tab 分隔。
- 开发板回包：**一行** `ACK: <body>`，前面带一个换行，所以总是从行首开始：

  ```
  \n ACK: <body> \n
  ```

  正常：`ACK: PONG` / `ACK: PRESS down 150`；被拒绝：`ACK: ERR <原因>`。
- 日志行（`I (8301) bridge: link --, buttons=0x020, ...`）和回包**共用同一路串口**，
  主机只需要找 `ACK:`，其余全部丢弃。
- 一帧 4 字节仍然按原协议**周期性**发往 FPGA（`CONFIG_FREERTOS_HZ=1000` + `RESEND_MS=16`，实测周期 15.9–16.1 ms ≈ **62.8 Hz**）：
  `0xA5 | vec[7:0] | {4'b0, vec[11:8]} | lo ^ hi ^ 0x5A`。

---

## 一、命令集

| 命令 | 作用 | 固件回包 |
| --- | --- | --- |
| `PING` | 链路检查 | `ACK: PONG` |
| `BTN <hex12>` | 把 12 位按键向量**一直按住直到改变** | `ACK: BTN 0x020` |
| `PRESS <name> [ms]` | 按下再松开，默认 150 ms | `ACK: PRESS down 150` |
| `SEQ <name>[:ms] ...` | 连续按若干次，步骤间隔固定 150 ms | `ACK: SEQ down:150 down:150 start:150` |
| `CLEAR` | 松开所有（合成按键清零） | `ACK: CLEAR` |
| `STATUS` | 当前向量 + 最近 4 帧原始字节 | `ACK: STATUS tx=... hist=...` |
| `HID ON` / `HID OFF` | 开关 USB-HID 输入（默认 ON） | `ACK: HID ON` / `ACK: HID OFF` |

按键名：`up down left right a b select start`，**`enter` 是 `start` 的别名**，
另外还接受 `y x l r`（向量里存在这些位）。回包里的名字永远是规范名，所以
`PRESS enter 200` 会回 `ACK: PRESS start 200`。

### 例

```
PING                       -> ACK: PONG
PRESS down                 -> ACK: PRESS down 150      (菜单下移一格)
PRESS down 120             -> ACK: PRESS down 120
PRESS enter                -> ACK: PRESS start 150     (确认/开始)
SEQ down down enter        -> ACK: SEQ down:150 down:150 start:150
BTN 020                    -> ACK: BTN 0x020           (一直按住 DOWN)
CLEAR                      -> ACK: CLEAR
STATUS                     -> ACK: STATUS tx=0x020 src=0x020 synth=0x020 hid=on frames=1234 hist=A520007A/...
HID OFF                    -> ACK: HID OFF             (自动化运行期间屏蔽人手输入)
```

### 12 位向量（SNES 顺序，与 `rtl/input/uart_btn.v` 完全一致）

| bit | 0 | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10 | 11 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 键 | B | Y | SELECT | START | UP | DOWN | LEFT | RIGHT | A | X | L | R |
| hex | 0x001 | 0x002 | 0x004 | 0x008 | 0x010 | 0x020 | 0x040 | 0x080 | 0x100 | 0x200 | 0x400 | 0x800 |

常用：`BTN 010` = UP，`BTN 020` = DOWN，`BTN 008` = START，`BTN 004` = SELECT，
`BTN 100` = A，`BTN 001` = B，`BTN 000` = 全松（等价于 `CLEAR`）。
组合直接按位或：`BTN 130` = A+UP。

---

## 二、时序语义（主机可以依赖的保证）

1. **`ACK` 是在那 4 字节帧真的发出去之后才回的。** 固件等到周期发送任务发出一帧、
   且该帧里已经带上（或已经清掉）命令要求的位，才打印 `ACK:`。所以主机收到
   `ACK: PRESS down 150` 时，FPGA 侧**一定**已经看到过这次按下，可以直接发下一条命令。
2. **`PRESS` 不会丢**：命令先把位拉高并**等一帧真的带位发出**，然后保持 `ms`，
   再松手并等一帧确实清掉（发送端现在**只对真正的轻点**补一帧，长按松手立即释放）。
   因此一次 `PRESS` 的实测耗时约为 `ms + 100 ms`，150 ms 的 PRESS 约 250 ms 往返。
3. **命令串行执行**：一条命令（尤其是 `PRESS`/`SEQ`）执行期间不会读下一条。
   这期间到达的命令留在 UART 接收环形缓冲（1 KB）里，随后依次执行。所以不要一边跑
   `PRESS 2500` 一边指望 `PING` 秒回。
4. **菜单自动重复**：FPGA `boot_ctrl.v` 在方向键持续按住 400 ms 之后开始自动连发
   （每 120 ms 一格）。`PRESS` 默认 150 ms（连轻点补帧约 215 ms）远低于阈值，**一格就是一格**；
   想快速滚动就用 `BTN 020` 按住再 `CLEAR`。
5. 菜单只认 **UP / DOWN / （START 或 SELECT 或 A）**：
   `PRESS enter`、`PRESS start`、`PRESS a`、`PRESS select` 都能确认。
6. `HID OFF` 只屏蔽 **USB 输入路径的贡献**，USB 主机照常枚举、设备照常打开，
   日志里的 `rpt[...]` 报文行也一起安静下来，方便自动化跑分；`HID ON` 立刻恢复。
   人手用键盘时默认 ON，无需任何操作。
7. `BTN` 按住某个键期间再 `PRESS` **同一个键不会产生新的按下沿**（它本来就是按下的），
   菜单不会多走一格。要重复按同一个方向请用 `SEQ down down` 或连续 `PRESS`。
8. 上电/serial 线上出现杂散字节不会影响后续命令：非打印字符会让固件丢弃这一行，
   而 UART 空闲 100 ms 后会把挂着的半行状态清掉，所以噪声不会吞掉下一条命令。

---

## 三、硬件/固件侧实现要点

| 项 | 值 |
| --- | --- |
| 命令串口 | UART0（"COM" USB-C 口经 FT232R 到 `/dev/ttyUSB0`），115200 8N1 |
| 按键帧串口 | UART1 TX = GPIO17 → FPGA ball W17，115200 8N1，周期重发（`RESEND_MS=16`，实测 15.9–16.1 ms ≈ 62.8 Hz） |
| 轻点补帧 | 只对**真正的轻点**补一帧：位连续高 ≥3 个采样（≈33 ms）视为长按，松手立即释放；只出现 1–2 个采样的轻点补一帧（≈32 ms），保证 NES 每帧一次的采样不会漏掉。长按不再被拉伸，所以跳跃/奔跑手感不再被改变 |
| 接收缓冲 | UART0 驱动 1024 B 环形缓冲；命令行最长 96 B |
| 合并方式 | `merged_buttons() = hid_buttons() \| s_synth_buttons` |
| 命令任务 | `console_task`，优先级 5，栈 4 KB；从不阻塞周期发送任务和 USB 任务 |

同一个 `BTN_*` 枚举（`main/bridge_buttons.h`）既被 HID 解码器使用，也被命令解析器使用，
所以 `PRESS down` 与键盘方向键产生的是**完全相同的位**。

### 帧内容怎么看

常见向量对应的 4 个字节（`0xA5 | lo | hi | lo^hi^0x5A`，方便用逻辑分析仪对波形）：

| 向量 | `BTN` 命令 | 帧 |
| --- | --- | --- |
| 0x000 | `BTN 000` / `CLEAR` | `A5 00 00 5A` |
| 0x008 START | `BTN 008` | `A5 08 00 52` |
| 0x010 UP | `BTN 010` | `A5 10 00 4A` |
| 0x020 DOWN | `BTN 020` | `A5 20 00 7A` |
| 0x100 A | `BTN 100` | `A5 00 01 5B` |
| 0x120 DOWN+A | `BTN 120` | `A5 20 01 7B` |

`STATUS` 回包：

```
ACK: STATUS tx=0x020 src=0x020 synth=0x020 hid=on frames=1234 hist=A520007A/A500005A/A500005A/A500005A
```

- `tx=` 最近发出的一帧的按键位（已经过轻点补帧处理，即 FPGA 真正看到的向量；按住不放时会一直保持非零）
- `src=` 发送任务当前采样的向量（`hid | synth`）
- `synth=` PC 要求的向量（`BTN` 保持位，`PRESS` 期间临时叠加）
- `hid=on|off`
- `frames=` 上电以来发出的帧数（≈ 时间 / 16 ms，可用来判断固件是否在跑）
- `hist=` 最近 4 帧原始字节，**最新在前**，每帧 8 个 hex 字符：
  `A5 lo hi chk`。`A520007A` = 一直按着 DOWN（0x20 在 byte1，chk = 0x20^0x00^0x5A）；
  `A500005A` = 全松。

### 错误回包

| 情况 | 回包 |
| --- | --- |
| 未知命令 | `ACK: ERR unknown command 'FOO'` |
| 参数错 | `ACK: ERR unknown button 'foo'` / `ACK: ERR PRESS: bad duration ...` |
| 行太长（>96 B） | `ACK: ERR line too long (max 96 bytes)` |
| 发送任务卡死 | `ACK: ERR ...: frame not sent (sender stalled?)` |
| 二进制垃圾行 | **不回包**，整行丢弃（不会污染控制台） |

---

## 四、PC 端脚本：`tools/espkeys.sh`

```bash
./tools/espkeys.sh ping
./tools/espkeys.sh press down
./tools/espkeys.sh press enter 200
./tools/espkeys.sh seq down down enter
./tools/espkeys.sh btn 020            # 按住 DOWN，直到改变
./tools/espkeys.sh clear
./tools/espkeys.sh status
./tools/espkeys.sh hid off
./tools/espkeys.sh raw "BTN 010"      # 任意命令行

# 选项可以放在命令前后任意位置：
./tools/espkeys.sh --port /dev/ttyUSB0 --timeout 8 seq down down enter
./tools/espkeys.sh press down --verbose     # 把收到的日志行也打出来
```

- 打开 `/dev/ttyUSB0` 115200 8N1、raw、`clocal`（**不会**用 DTR/RTS 复位开发板）。
- 发命令前先**丢弃已缓冲的输入**（日志 + 上一条的残留回包），再解析 `ACK:` 行，
  其余行全部忽略，所以日志刷屏不会影响解析。
- 收到 `ACK: ERR ...`、或超时（默认 6 s，可 `--timeout`）都以**非 0 退出**。
- 成功时退出码 0，并打印实际往返内容：

  ```
  [espkeys] > PRESS down 150  (/dev/ttyUSB0 @ 115200)
  [espkeys] < ACK: PRESS down 150
  ```

- 只依赖 bash + coreutils（`stty`/`printf`），不需要 python 或额外包。
- 环境变量：`ESPKEYS_PORT`、`ESPKEYS_TIMEOUT`。

### 典型自动化流程

```bash
./tools/espkeys.sh ping                     # 0) 确认固件在跑
./tools/espkeys.sh hid off                  # 1) 屏蔽人手输入，保证确定性
./tools/espkeys.sh seq down down enter      # 2) 选第 3 个 ROM 并确认
./tools/espkeys.sh status                   # 3) 看 tx= 已回 0x000（没有卡键）
./tools/espkeys.sh hid on                   # 4) 人回来时恢复键盘
```

---

## 五、固件自测（无硬件）

命令解析器是纯 C（`main/cmd_parser.c`），可以在 PC 上编译运行：

```bash
cd mcu/esp32s3_usb_bridge && ./host_test/run.sh
# PASSED: 119 passed, 0 failed
```

主机脚本也能在没有板子的情况下端到端测试（用一个 pty 假装成开发板）：

```bash
cd mcu/esp32s3_usb_bridge && ./host_test/test_espkeys.sh
# [test_espkeys] 19 passed, 0 failed
```

---

## 六、排错

| 现象 | 原因 / 处理 |
| --- | --- |
| `espkeys.sh` 报 `no ack from the board` | 固件还是旧版（没烧新固件）；或有别的程序（串口监视器、`cat`）占着 `/dev/ttyUSB0` 抢走了回包；或串口权限不够（需要把用户加进 `plugdev` 组） |
| 回包能收到但内容被截断/夹杂日志 | 日志和 ACK 共用一路串口。`HID OFF` 会关掉报文日志（心跳仍 2 s 一条），显著降低碰撞概率；同时开着的串口监视器请关掉，脚本只认 `ACK:` 行 |
| `ACK: ERR unknown button 'foo'` | 按键名拼错，只有 `up down left right a b select start`（+ `enter`、`y x l r`） |
| `ACK: ERR BTN: bad hex value` | `BTN` 只接受 1–3 位十六进制，如 `BTN 020`、`BTN 0x020` |
| 菜单没动 | 确认烧的是这版固件（`PING` 有 `PONG`）；确认 `STATUS` 里 `tx=` 跟着命令变化；`hid off` 排除人手干扰；菜单只认 UP/DOWN/START/SELECT/A |
| 菜单动了不止一格 | 按太久了：`boot_ctrl.v` 在方向键按住 400 ms 后开始自动连发。`PRESS` 默认 150 ms 是安全的；`BTN` 长时间按住方向键是用来快速滚动的 |
| `press xxx 5000` 超时 | 命令串行执行，一条长 `PRESS` 期间不处理下一条。给脚本加 `--timeout 10` |
| 想热复位开发板 | 不要靠串口 DTR/RTS（本脚本用 `-hupcl clocal` 明确禁掉）。这块板没软复位：按住 BOOT、点一下 RESET、松开 BOOT |

## 长按为什么不会断（2026-11 修复）

固件用 `SET_IDLE(duration=0)` 让键盘**只在状态变化时上报**，所以按住一个键时 USB 上
是"静默"的。以前有一个 300 ms 的报文超时会把这种静默当成掉线、把按键清零，导致
**长按只动一下**。现在 HID 缓存放在 `main/hid_hold.h`，**完全没有计时器**——
按住就不可能过期；只有 USB `DISCONNECTED` 或命令 `HID OFF` 才清除。

验证方法：按住一个方向，反复执行 `./tools/espkeys.sh status`，`tx=` 必须一直是同一个
非零值；松开后回到 `0x000`。
