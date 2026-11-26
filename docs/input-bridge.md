# 输入桥：USB / 蓝牙手柄·键盘 → FPGA

FPGA 本身**没有 USB 主机控制器**，所以键盘/手柄由一块小 MCU 做 USB（或蓝牙）主机，
把按键状态用 **1 根 3.3 V 串口线**转发给 FPGA。

```
 USB 手柄/键盘 ──▶ ESP32-S3 / Pico ──UART 115200──▶ FPGA
                  (USB host / BLE)   1 根线 + GND    rtl/input/uart_btn.v
                                                              │
                                                    btns[11:0] │ 与 SNES 手柄 OR
                                                              ▼
                                                            NES 内核
```

好处：

1. **FPGA 侧只有 ~370 LUT**（顶层 34 % → 34 %），而且**和 MCU 选型完全解耦** ——
   串口协议固定，换任何 MCU 都不用重新综合。
2. USB 主机的脏活交给成熟栈（ESP-IDF `usb_host_hid` / TinyUSB），不用在 FPGA 里用 GPIO
   硬啃低全速差分信号（那条路只支持 low-speed、没有蓝牙、也读不了 XInput）。
3. 桥接掉线/拔线时 FPGA 侧 **250 ms 超时自动松键**，不会卡键。
   注意这是 `rtl/input/uart_btn.v` 的**串口链路**看门狗（250 ms 收不到有效帧就全松、`link_ok=0`）；
   固件侧的 **HID 按键缓存故意没有任何超时** —— 见坑 #6，那个超时正是"按住方向只走一步"的根因。

---

> ## ⚠️ 先看这个：本文哪些部分是实测的
>
> | 输入路径 | 状态 | 证据 |
> | --- | --- | --- |
> | **USB 键盘 → ESP32-S3 → UART → FPGA** | ✅ **完整实测可用** | 真板抓帧：菜单导航、载入游戏、游戏内长按持续移动、`tools/espkeys.sh` 无人值守注入 |
> | **USB 手柄 → ESP32-S3**（DInput/HID） | ❌ **未验证** | 手柄没能切到 DInput（飞智黑武士 4 Pro 长按 HOME+A 未变蓝灯），这条路一次都没跑通 |
> | **SNES 手柄 → FPGA 直连**（`pad_input.v`） | ⚠️ **代码+testbench 完成，未接实物** | 仅 `rtl/input/tb_pad_input.v` 仿真通过；本板从未插过 SNES 手柄 |
> | HDMI 内嵌音频 | ✅ **实测有声音** | 实机试听（采集卡抓帧不含音频，所以不是靠抓帧验证的） |
>
> 下面手柄相关的几节（DInput 切换、报文布局、映射表）是**按标准 HID 写的实现说明**，
> 不是"实测可用的键位表"。键盘那一节（第六节）才是实测结果。

## 一、先把手柄切到 DInput（关键一步）

**这两只手柄都能切成标准 USB HID 游戏手柄**，于是完全不用碰 XInput 私有协议：

| 手柄 | 操作 |
| --- | --- |
| **飞智黑武士 4 Pro** | 背面拨杆拨到 `dongle/PC` 档 → **USB-C 有线连接** → 长按 **HOME + A** 切到 **DInput**（指示灯**蓝色**）。<br>（HOME + X 是 XInput，白灯 —— 那是 Xbox 私有协议，HID 主机读不了） |
| **机械师 G5 Pro / G3 V2** | 有线或 2.4G 下，**长按 `-` + `+` 三秒**循环切换 XInput / DInput / Switch，指示灯会提示 |

切好后插到电脑验证：`lsusb -t` 里应被 `usbhid` 认成 HID 设备（**不是**被 `xpad` 认成 Xbox 手柄）；
Linux 下 `evtest /dev/input/eventN` 能看到按键事件。

---

## 二、ESP32-S3 方案（推荐，双 C 口正好分工）

```
┌─────────────┐   "COM" USB-C ──▶ 供电 + 串口日志（UART0, 115200）
│ ESP32-S3    │
│  dev board  │   "USB" USB-C ──▶ 原生 USB OTG（GPIO19/20），接手柄
└──────┬──────┘
       │ GPIO17 = UART1 TX  ──▶  底板 exter_io1 第 4 脚（FPGA **W17**）
       └ GND ───────────────▶  底板 GND（必须共地）
```

**为什么用 `COM` 口供电**：`USB` 口当主机时要给手柄供 5 V，不能被反过来供电；
用 `COM` 口供电正好，而且串口日志还能实时看按键报文。

### ⚠ 实测结论：host 模式的 VBUS 确实没电

这块 S3 开发板的 "USB" 口在主机模式下**不输出 5V**（插键盘灯都不亮，日志里
`link --` 一个设备都枚举不上）。本项目用**自带供电的 4 口 USB Hub** 解决 ——
Hub 的 upstream 接 ESP32，键鼠接 Hub。这也是最省事、不用焊接的办法。

### ⚠ 一个必须注意的坑：host 模式的 VBUS

ESP32-S3 在主机模式下要**自己给手柄供 5 V**。大多数 S3 开发板的 `USB` 口是"设备口"，
**5 V 并没有引到该口的 VBUS**。如果手柄插上不亮/枚举不出来，三选一：

1. 中间串一个**自带供电的 USB Hub**（最省事）；
2. 把开发板的 **5V / GND 排针**引到 USB-A 母座的 VBUS / GND 上（注意别反接）；
3. 你的板子若有 OTG VBUS 使能脚，在 `main.c` 里把 `VBUS_EN_GPIO` 设成那个脚。

### 编译烧写（NixOS）

ESP-IDF 不在 nixpkgs，用的是官方安装（`~/esp/esp-idf`）+ `nix-ld`。仓库里
`mcu/esp32s3_usb_bridge/build.sh` 已经把这些坑都包好了：

```bash
cd mcu/esp32s3_usb_bridge
./build.sh build                  # 编译
PORT=/dev/ttyUSB0 ./build.sh flash   # 烧录（COM 口）
```

脚本内部做的事（NixOS 专属，踩过的坑）：

- 用 **`nixpkgs#python312`** 而不是 `python3` —— nix 的 python3 是 3.14，ESP-IDF 5.4 不支持
- 给 `LD_LIBRARY_PATH` 补上 nix 的 `libusb1/libftdi1/libudev-zero`，否则 ESP-IDF 自带的
  openocd 二进制加载失败，会连带把 `idf_tools.py export` 整个卡住（我们用不到 openocd）
- 用 `nix shell nixpkgs#cmake nixpkgs#ninja` 提供构建工具

**先跑 dump 模式**看你这只手柄的报文格式（不同固件版本会不一样）：

```bash
idf.py -DRPT_DUMP=1 build flash monitor
# 逐个按键，对照输出改 main/usb_bridge_main.c 里的 remap_report() 字节索引
```

### 用到的现成组件

| 组件 | 来源 | 说明 |
| --- | --- | --- |
| `usb_host_hid` | ESP 组件仓库 `espressif/esp-usb` | 官方 HID 主机类驱动，`main/idf_component.yml` 里声明，`idf.py` 自动拉取 |
| `usb_host` | ESP-IDF 内置 | USB 主机底层 |

**踩坑记录**：ESP-IDF 自带的 `hid` 例程里写的是
`if (dev_params.proto != HID_PROTOCOL_NONE) { hid_host_device_open(...) }` —— 那只打开了
**boot 协议的键盘和鼠标**。游戏手柄的 `bInterfaceProtocol` 是 **0（NONE）**，会被直接跳过。
但 `usb_host_hid` 组件本身是允许 0 的（`hid_host.c` 里判断 `proto >= HID_PROTOCOL_NONE`），
所以本固件**无条件打开**设备。照抄例程会"手柄插上没反应"。

---

## 三、Pico 方案（等效备选）

如果 ESP-IDF 环境搭起来嫌麻烦，**Pico + Pico-PIO-USB + TinyUSB host** 的 HID 接口只有一个
回调函数，代码量更少：

```bash
export PICO_SDK_PATH=~/pico-sdk
cd mcu/pico_usb_bridge
git clone https://github.com/sekigon-gonnoc/Pico-PIO-USB pio_usb
cmake -B build -DPICO_BOARD=pico && cmake --build build -j
# 把 build/pico_usb_bridge.uf2 拖进 BOOTSEL 盘
# dump 模式：cmake -B build_dump -DPICO_BOARD=pico -DRPT_DUMP=1
```

Pico 用 **GP16/GP17** 当 USB 主机口，**GP0** 是给 FPGA 的 UART TX。

---

## 四、串口协议

4 字节一帧，115200 8N1，桥接端 **≈62.8 Hz 重发**（实测周期 **15.9–16.1 ms**，`RESEND_MS = 16`；
`CONFIG_FREERTOS_HZ = 1000` 之后 `pdMS_TO_TICKS(16)` 真的就是 16 ms —— 以前 100 Hz tick 下它
量化成 10 ms，实际是 **~97 Hz**，这是 2026-11 之前的旧数据）：

```
 0xA5 | buttons[7:0] | {4'b0000, buttons[11:8]} | (byte1 ^ byte2 ^ 0x5A)
```

`buttons` 是**高有效**、SNES 顺序的 12 位向量（与 `pad_input.v` 输出完全同构）：

| bit | 0 | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10 | 11 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 键 | B | Y | SELECT | START | UP | DOWN | LEFT | RIGHT | A | X | L | R |

NES 那边的映射写死在 `rtl/board/top.v` 的 `nes_btn` 里（**不是**"Y 或 A → NES A"）：

| SNES 位 | NES 结果 |
| --- | --- |
| `btns[8]` = **A** | **NES A** |
| `btns[0]` = **B**、`btns[1]` = **Y** | **NES B**（`btns[0] | btns[1]`） |
| `btns[2]` / `btns[3]` = SELECT / START | SELECT / START |
| `btns[4..7]` = UP / DOWN / LEFT / RIGHT | 十字键 |
| `btns[9..11]` = X / L / R | 忽略（NES 只有两个动作键） |

为什么 B 和 Y 都并进 NES B：SNES 手柄上 B 和 Y 是拇指底下并排的两个键，NES 只有 B/A 两个动作键，
把 Y 也算成 B、A 直接当 A，手上就不用换习惯；同时这和键盘（`Z`→bit0、`X`→bit8，见第六节）是
**同一套位**，固件不需要为手柄和键盘各写一套映射。

### 帧里的向量和"你按的"不完全一样（松手拉伸，2026-11 改版）

NES 每帧只读一次 `$4016`（≈16.5 ms），而桥接每 ≈16 ms 发一帧，所以一次极短的轻点有可能正好
落在两次采样之间。固件的处理方式是**只拉伸真正的短按**，长按一点都不动：

- 某一位**连续 3 帧都被采到为高** → 判定为"真的按住"（这种按键的宽度至少 2 个发送周期
  ≈**32 ms**，一定跨过 NES 的一次采样），松手**立刻**反映到下一帧，
  长按**没有任何额外延迟**（超级马里奥这类按帧积分跳跃高度/跑速的游戏因此不再被拉长）；
- 只持续 **1–2 帧** 的轻点（键盘轻敲，或 `PRESS <名字> <ms>` 给得很短）→ 多保持 **1 帧**，
  总共 ≥2 帧 ≈ **32 ms**，保证 NES 每帧一次的采样不会漏掉它；
- 因此**能可靠触发的最短按键 ≈ 32 ms**，更短的合成按键仍会被合并成至少一帧发出去；
- `PRESS <名字> <ms>` 里的 `ms` 现在是 **1 ms 分辨率**（1 kHz tick 下 `pdMS_TO_TICKS()` 就是毫秒；
  以前 100 Hz tick 下会被量化成 10 ms 的整数倍，`PRESS a 5` 实际是 10–20 ms）。

FPGA 侧实现 `rtl/input/uart_btn.v`：
- 分数累加器波特率发生器（任意 `CLK_HZ/BAUD` 都精确）
- 起始位中点采样、校验和、**stop 位必须为高**才收字节
- 帧头自动重同步（前面有杂散字节也不会错位）
- **250 ms 无有效帧 → 全部按键松开**，`link_ok` 拉低

自检：

```bash
cd rtl/input
iverilog -g2012 -o /tmp/tb tb_uart_btn.v uart_btn.v && vvp /tmp/tb
# TEST PASSED: all 7 uart_btn checks passed
```

---

## 五、怎么看桥接有没有通（不用显示器）

| LED | 引脚 | 含义 |
| --- | --- | --- |
| `eth_led[0]` | **U7** | **亮 = 收到有效按键帧**（`link_ok=1`） |
| `eth_led[1]` | U6 | 亮 = SNES 手柄在应答 |

两个都亮 = 两路输入都在工作。桥接固件没跑/线没接好 → `eth_led[0]` 灭。

---

## 六、键盘（已实测可用 ✅）

同一个 ESP32-S3 桥接固件**自动区分键盘和手柄**（读 HID 报告描述符
`05 01 09 06` = 键盘 / `05 01 09 05` = 手柄），不需要改配置、不需要重烧。

### 实测确认的键位

| 键盘 | NES |
| --- | --- |
| **方向键** 或 **W A S D** | 十字键 |
| **Z** 或 **K** | **B**（跑/开火） |
| **X** 或 **J** | **A**（跳） |
| **Enter** | **START**（暂停） |
| **右 Shift** / **空格** / **左 Ctrl** | **SELECT** |

选 Z/X 是为了对应 NES 手柄 B 在左、A 在右的位置。

### ⚠ 另一个真实 bug：悬空的 SNES 手柄引脚会注入幻影按键

这套板子上 SNES 手柄的 `pad_data`（Y18）是开漏线，**只有接上手柄时才有上拉**。
不接手柄时引脚悬空，CMOS 输入会拾取噪声 → `pad_input.v` 把噪声当手柄报文 →
随机注入幻影按键；如果幽灵键恰好和你要按的方向相反（比如 DOWN vs UP），两个方向
同时成立，游戏里表现就是"按了没反应"。

修复（两处，都已进仓库）：
- `Makefile` 的 fasm 后处理里强制 `LIOB33_X0Y23.IOB_Y0.PULLTYPE.PULLUP`
  （**nextpnr 会静默忽略 XDC 的 `PULLUP` 属性**，只能改 fasm）
- `rtl/board/top.v`：`btns = (btns_pad & {12{pad_ok}}) | btns_uart` —— 没手柄时彻底屏蔽该路

### 怎么确认它在工作（不用显示器）

```bash
# 读 COM 口日志
stty -F /dev/ttyUSB0 115200 raw -echo; cat /dev/ttyUSB0
```

正常应该看到（每 2 秒一行心跳）：

```
I (8301) bridge: link up, buttons=0x010, synth=0x000, hid=on, usb_devices=2
```

- `link up` = 有 HID 接口被采纳为输入源；`link --` = 设备没枚举上（多半是 USB 口没供 5V）。
- `buttons=` 是**合并后**的当前向量（HID 缓存 | PC 注入），`synth=` 是 PC 通过 UART0 注入的那部分，
  `hid=on|off` 是控制台 `HID ON/OFF` 的状态，`usb_devices=` 见坑 #3。
- 报文行 `rpt[0/kbd]( 8): 00 00 1A 00 ...` 现在是 **`ESP_LOGD`**，默认**看不到** ——
  它以前是 `ESP_LOGI`，一行 ~60 字节在 115200 下要阻塞收报文的 USB 任务 **~5 ms**，
  等于每收一帧报文就多 5 ms 输入延迟。要看就在 `idf.py monitor` 里提高日志级别，
  或 `esp_log_level_set("bridge", ESP_LOG_DEBUG)`。
- 描述符必须**先 `hid_host_device_open()` 再取**（坑 #2），所以判断类型要看**取完之后**的日志：
  `iface N selected as the input source` = 已判定并接管输入；
  `iface N: kind still unknown (desc=read|NULL ...)` = 真没判出来，会等第一条报文再猜。
  ⚠ 而 `HID iface=... desc=%u bytes -> ...` 这一行是在**取描述符之前**打的（`dlen`/`desc`
  当时还是 0/NULL），所以它永远印 `desc=0 bytes -> UNKNOWN` —— **别拿它判断类型**，
  这是个已知的纯显示问题（改法是把这条 `ESP_LOGI` 挪到 871 行取值之后）。

判断"按键有没有真的跟手"最简单的办法：看心跳里的 `buttons=` 是否在**松开后回到 0x000**。
一直停着某个非零值 = 那个键被粘住了。

### 六个踩过的坑（重要）

1. **官方 `hid` 例程会跳过手柄**：里面有 `if (dev_params.proto != HID_PROTOCOL_NONE)`，
   只打开 boot 键盘/鼠标。手柄的 `bInterfaceProtocol` 是 0，会被直接跳过。本固件无条件打开。
2. **`hid_host_get_report_descriptor()` 必须在 `hid_host_device_open()` 之后调**。
   打开之前它返回 NULL —— 这正是第一版把所有设备都判成 `UNKNOWN` 的原因。
   本固件还加了两个兜底：`sub_class==1 && proto==1` → 键盘；再不行就按报文形态
   （8 字节、第 2 字节为 0、其余是合法 HID 键码）锁定类型。按形态猜现在还要求
   **报文长度 ≥ 8**：复合接收器里的鼠标（3–5 字节）和多媒体接口（2–3 字节）往往最先发报文，
   而这个兜底一旦猜成"手柄"就**没有 UNKNOWN 出口**了，真键盘会被永久判死到重新插拔为止。
3. **`usb_devices` 要会看**：心跳里的 `usb_devices=N` 是 USB 主机枚举到的设备总数。
   Hub + 键盘正常是 **2**。如果显示 1 且 `link --`，说明只认出了 Hub（键盘还在后面没
   枚举完，重插即可）或者口上插的是非 HID 设备（XInput 手柄会这样）。
4. **复合 HID 设备会把某个键"粘住"**（最难查的一个）：一把键盘往往挂着多个 HID 接口
   （键盘 + 多媒体控制键 + 厂商自定义）。如果按"所有接口的按键向量 OR 起来"来做，
   某个被误判成手柄的辅助接口只要发过一条报文，就可能置位一个**永不回零**的比特 ——
   表现为**某个方向键一直处于按下状态**，游戏里再按就没反应（因为它一直按着，方向没变化）。
   修复（`main/hid_hold.h`）：**只采纳一个接口** —— 第一个发来可解码报文的键鼠接口成为唯一
   输入源（`hid_hold_select()`），其它接口的向量**永远不参与**合并，直到它
   `DISCONNECTED`（拔线/设备消失）才释放槽位。**这个问题现在只靠"单接口"这一条结构规则解决，
   不靠任何超时**；以前为它加的 300 ms 报文超时反而是坑 #6 的根因，已经整个删掉。
5. **键鼠报文格式完全不同**：键盘是 `[修饰键][保留][6 个键码]`，手柄是
   `[摇杆…][hat][按键位]`。第一版把键盘报文当手柄解，于是"有反应但完全没规律"
   —— 只有同时按到第 5、6 个键才碰巧触发。现在键盘**只解 8 或 9 字节**的报文
   （9 字节 = 前面多一个 report ID）；NKRO 键盘的位图报文布局完全不同，按 boot 报文硬解会
   "凭空造出按键"，所以其它长度一律**保留上一帧的向量**、不更新。
6. **按住方向只走一步**（用户报的 bug，2026-11 修）。症状：按住左/右，角色只动一格就停住，
   而轻点完全正常，看起来像"按键不跟手"。根因是两件正确的事叠在一起：
   - 固件对键盘发 `SET_IDLE duration = 0`，也就是**只在状态变化时才发报文** —— 所以
     "按住"期间 USB 总线是**彻底安静的**（安静是正常状态，不是掉线）；
   - 旧固件还有一条"**300 ms 没收到报文就把缓存的向量清零**"的规则（`RPT_TIMEOUT_US`）。
   于是**每一次合法的长按都在 300 ms 后自己松开**，NES 看到的就是一次 1 帧的轻点。
   那条规则当初是为了镇住坑 #4 的粘键，但粘键的真正根因是"多接口 OR"，删掉超时并不会把它放回来。
   修复：按键缓存搬到 `main/hid_hold.h`，**里面所有函数都没有时间参数**，所以"按住"在结构上
   **不可能过期**；缓存只在两个**事件**下清掉 —— `HID_HOST_INTERFACE_EVENT_DISCONNECTED`
   （拔线/设备消失）和控制台命令 `HID OFF`。这个"与时间无关"的实现被
   `host_test/test_hid_hold.c` 在 PC 上直接测（`cd mcu/esp32s3_usb_bridge && ./host_test/run.sh`，
   含"采样一百万次仍然按着"和"旧规则确实会崩"两条断言）。
   怎么验证：按住方向键不放，用 `tools/espkeys.sh status` 看 `tx=` **在整个按住期间一直是
   非零**（松手后才回到 `0x000`）；旧固件会看到 `tx=` 在 ~300 ms 后自己变 0。

### 键盘 / 手柄 / PC 注入三者的关系

- **FPGA 侧**两路输入是 OR 的：`btns = (btns_pad & {12{pad_ok}}) | btns_uart`
  —— SNES 手柄和桥接 MCU **可以同时用**，互不干扰。
- **桥接固件侧**同时只有**一个** HID 设备是输入源（坑 #4 的单接口规则）：插两个 HID 设备时，
  先发可解码报文的那一个独占输入，另一个的按键被忽略，直到前者拔掉。
  **不要**指望"键盘和手柄一起按"。
- 固件内部真正被 OR 的是 **HID 缓存 + PC 注入**（`merged_buttons() = hid | synth`）：两者
  走同一条帧发送器、同一套松手拉伸逻辑，所以 `PRESS`/`BTN` 和真人按键对 FPGA 完全一样。

## 七、不推荐的两条路（记录一下）

| 方案 | 为什么不做 |
| --- | --- |
| **FPGA 里软核 USB 主机**（NESTang 的 `usb_hid_host.v`） | 只支持 **low-speed 1.5 Mbps**（现在手柄多是 full-speed，大概率枚举不上）；读不了 XInput；**没有蓝牙**；GPIO 硬啃差分信号没示波器很难调 |
| **FPGA 接 PS/2 键盘** | 技术上最简单（~80 LUT），但需要 PS/2 键盘或支持 PS/2 转接的老键盘 |
