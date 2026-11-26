# 第三方组件与许可证

本仓库整体以 **GNU General Public License v3.0**（见 [LICENSE](LICENSE)）发布 —— 因为它包含
**NESTang** 的衍生作品，而 NESTang 是 GPLv3。下面逐项列出仓库里每一块第三方来源、其许可证，
以及我们是否改过它、改在哪。

> 一句话：**整个仓库可以按 GPLv3 使用与再分发**；但如果你只想取其中某一块，请按该块自己的
> 许可证处理（下表逐一说明）。所有要求保留版权声明的文件，其原始声明都**完整保留在文件里**。

---

## 1. NESTang —— NES 软核（主体）

| 项 | 内容 |
| --- | --- |
| 上游 | **[nand2mario/nestang](https://github.com/nand2mario/nestang)**（作者 nand2mario） |
| 许可证 | **GPL-3.0**（全文见 [LICENSE](LICENSE)，上游副本见 `rtl/vendor/nestang/COPYING`） |
| 在本仓库中的位置 | `rtl/vendor/nestang/`（CPU/PPU/APU/mapper 全套）；`rtl/sdram/sdram_ctrl.v` 由它的 `sdram_nes.v` 移植 |
| 我们做了什么 | 板级、时钟、视频输出、存储、输入、菜单全部重写；vendored 内核只做了**少量必要修改**，每处都带 `// PORT PATCH:` 注释并记在 [docs/porting-notes.md](docs/porting-notes.md) |

## 2. T65 —— 6502 CPU 核（随 NESTang 引入）

| 项 | 内容 |
| --- | --- |
| 上游 | **T65** by André Fachat（`http://www.6502.org/users/andre/t65/index.html`），版本 315 / 2020-04 |
| 许可证 | **BSD 类**（保留版权声明、二进制/综合形式需复现声明），与 GPLv3 兼容 |
| 位置 | `rtl/vendor/nestang/t65/` |
| 改动 | **未改动**；原文件头里的版权与许可段落完整保留 |

## 3. hdl-util/hdmi —— HDMI 发送端（随 NESTang 引入）

| 项 | 内容 |
| --- | --- |
| 上游 | **[hdl-util/hdmi](https://github.com/hdl-util/hdmi)**（作者 Sameer Puri） |
| 许可证 | 随 NESTang 以 GPLv3 分发 |
| 位置 | `rtl/vendor/nestang/hdmi2/` |
| 改动 | `serializer.sv` **整份重写**（Gowin `OSER10` → Xilinx `OSERDESE2`，文件头标 `PORTED FILE`）；`hdmi.sv`、`audio_clock_regeneration_packet.sv`、`packet_picker.sv` 的 SystemVerilog `real` 改成整数运算（带 `PORT PATCH`）；`mappers/generic.sv` 删掉重复的 `wire prg_allow;` |

## 4. ALINX SD 卡 SPI 驱动（卖家 XI050AB 例程）

| 项 | 内容 |
| --- | --- |
| 来源 | **ALINX（上海）Technology Co.,Ltd**，`Copyright (c) 2017`；经 [BigPig-Bro/xilinx](https://github.com/BigPig-Bro/xilinx) 的 `XI050AB/all_test/src/sd_card/` 取得 |
| 许可证 | **ALINX 版权声明式**：允许使用与修改，条件是**不得删除文件内的版权声明**，且**衍生作品必须包含原始版权声明** |
| 位置 | `rtl/sdcard/sd_card_top.v`、`sd_card_cmd.v`、`sd_card_sec_read_write.v`、`spi_master.v` |
| 改动 | 保留全部原始版权声明；改了 SPI 初始化分频（248 → 52，原值在 21.6 MHz 下只有 43 kHz，低于 SD 规范下限）、补了文件头注释、`spi_master.v` 里一处组合逻辑 `<=` 改 `=`。每处都标了 `PORT PATCH` |
| 注意 | 这段代码**不是** GPLv3 授权的，是按 ALINX 的声明式许可使用的。若你要在**非 GPLv3** 的项目里复用它，请遵守 ALINX 的条件（保留声明） |

## 5. openXC7 工具链（构建期依赖，未 vendored）

| 项 | 内容 |
| --- | --- |
| 组件 | [yosys](https://github.com/YosysHQ/yosys)、[nextpnr-xilinx](https://github.com/gatecat/nextpnr-xilinx) / [openXC7](https://github.com/openXC7)、[prjxray](https://github.com/f4pga/prjxray)、[fpga-tool-perf / fpga-as](https://github.com/openXC7)、[openFPGALoader](https://github.com/trabucayre/openFPGALoader)、[sv2v](https://github.com/zachjs/sv2v) |
| 许可证 | yosys: **ISC**；nextpnr: **ISC**；prjxray: **Apache-2.0**（数据集部分 CC0）；openFPGALoader: **Apache-2.0**；sv2v: **BSD-3-Clause** |
| 位置 | 不在仓库里，通过 `nix develop` 的 devshell 提供 |

## 6. 板卡与器件资料

- **Colorlight i9+** 引脚资料：[wuxx/Colorlight-FPGA-Projects](https://github.com/wuxx/Colorlight-FPGA-Projects)
- **XI050AB** 底板引脚资料：卖家随例程提供（本项目整理为 [docs/pinout-xi050ab.md](docs/pinout-xi050ab.md)）
- 器件规格：Xilinx Artix-7 `XC7A50T` 数据手册、`M12L64322A` SDRAM 数据手册（引脚/时序事实来源）

## 7. 测试 ROM（**不在仓库里**）

`roms/` 下只保留**本项目自己生成**的测试 ROM（`sim/make_testrom.py` 产出：`game.nes`、
`helloworld.nes`、`joypad_test.nes`）。第三方测试 ROM（blargg 的 `instr_test-v5` 等）和
任何商业游戏 ROM 都被 `.gitignore` 排除，**不随仓库分发** —— 使用者需自行准备合法来源的 ROM。

## 8. 截图

`docs/images/` 里的图都是**本项目自己拍的**（这块板子的 HDMI 输出经采集卡抓帧，或本项目仿真的输出），
不含第三方素材。

---

## 如果你要引用/再分发这个项目

- **整仓库**：按 GPLv3（`LICENSE`）即可，请保留 `rtl/vendor/nestang/COPYING` 与各文件内的版权声明。
- **只想用 SD 卡驱动**（`rtl/sdcard/sd_card_*.v`、`spi_master.v`）：按 ALINX 的声明式许可，
  必须保留文件内的 ALINX 版权声明。
- **只想用 6502 核**（`rtl/vendor/nestang/t65/`）：按 T65 的 BSD 类许可，保留版权声明。
