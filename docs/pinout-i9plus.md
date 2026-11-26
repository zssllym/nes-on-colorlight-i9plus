# Colorlight i9+ 引脚表 / pin reference

来源：wuxx 的开源资料 <https://github.com/wuxx/Colorlight-FPGA-Projects>
（`colorlight_i9plus_v6.1.md`、`schematic/i9plus-extboard.pdf`）。

> ⚠️ 这块板子的**底板**是社区复刻 wuxx 设计的版本，并且砍掉了板载下载器。
> 模块本身（FPGA、电源）与底板上的资源引脚应当与 wuxx 原版一致，但动手前
> 请对照你手上底板的丝印/原理图确认一遍。`constr/blinky.xdc` 只用到时钟和 LED。

## 器件

| 项目 | 型号 |
| --- | --- |
| FPGA | Xilinx Artix-7 **XC7A50T-FGG484-1**（FGG484 封装，-1 速度等级） |
| SDRAM | M12L64322A，8 MB（512K × 32 bit × 4 bank） |
| SPI Flash | MX25L128，16 MB |
| 以太网 PHY | Broadcom B50612D × 2（GbE） |
| 扩展 | DDR2 SO-DIMM 200 pin 插槽 |

## 时钟 / LED / 配置

| 信号 | FPGA 引脚 | 说明 |
| --- | --- | --- |
| CLK | **K4** | 25 MHz 板载晶振 |
| LED D2 | **A18** | 板载状态灯（`rtl/blinky.v` 驱动它） |
| JTAG TCK | J5 | 4 线 JTAG 排针 |
| JTAG TMS | J4 |  |
| JTAG TDI | J3 |  |
| JTAG TDO | J2 |  |

> JTAG 排针只引出了 TCK/TMS/TDI/TDO + GND，电平 3.3 V。板载 CH347 下载器被
> 砍掉后，这里就是唯一的下载入口（或者直接用烧录夹写 SPI Flash，见 README）。

## SPI Flash（U12，MX25L128）

| U12 | FPGA 引脚 |
| --- | --- |
| CS | T19 |
| MISO | R22 |
| MOSI | P22 |
| SCK | L12 |

## SDRAM（U6，M12L64322A）

| U6 | FPGA | U6 | FPGA | U6 | FPGA |
| --- | --- | --- | --- | --- | --- |
| CLK | E14 | A0 | C20 | DQ0 | F21 |
| CKE | VCC | A1 | C19 | DQ1 | E22 |
| CS | GND | A2 | C13 | DQ2 | F20 |
| RAS | A14 | A3 | F13 | DQ3 | E21 |
| CAS | D14 | A4 | G13 | DQ4 | F19 |
| WE | D17 | A5 | G15 | DQ5 | D22 |
| DQM0 | GND | A6 | F14 | DQ6 | E19 |
| DQM1 | GND | A7 | F18 | DQ7 | D21 |
| DQM2 | GND | A8 | E13 | DQ8 | K21 |
| DQM3 | GND | A9 | E18 | DQ9 | L21 |
| BA0 | D19 | A10 | C14 | DQ10 | K22 |
| BA1 | B13 |  |  | DQ11 | M21 |
|  |  |  |  | DQ12 | L20 |
|  |  |  |  | DQ13 | M22 |
|  |  |  |  | DQ14 | N20 |
|  |  |  |  | DQ15 | M20 |

`DQ16…DQ31` 接在 FPGA 的 B18/D20/A19/A21/A20/B21/C22/B22（16-23）与
G21/G22/H20/H22/J20/J22/G20/J21（24-31）。

## 以太网 PHY0（U5）/ PHY1（U9）

| 信号 | PHY0 (U5) | PHY1 (U9) |
| --- | --- | --- |
| MDC | G1 | G1 |
| MDIO | G2 | G2 |
| RESET | H2 | H2 |
| GTXCLK | A1 | M6 |
| TXD[0] | B2 | M5 |
| TXD[1] | B1 | M2 |
| TXD[2] | C2 | N4 |
| TXD[3] | D2 | P4 |
| TX_EN | D1 | N5 |
| RXC | H2 / H4 | L3 / H2 |
| RXD[0] | E3 | N2 |
| RXD[1] | E2 | N3 |
| RXD[2] | E1 | P1 |
| RXD[3] | F3 | P2 |
| RX_DV | F1 | R1 |

> 上面这些 PHY 引脚是 **RGMII/MII 的并行侧**，走普通 I/O。PHY 的
> SGMII/1000BASE-X 串行侧走 FPGA 的 GTP 收发器，而开源流程目前**不支持 GTP**，
> 所以在开源工具链下这两颗 PHY 只能作为 RGMII 千兆口使用（甚至更保守：先当
> 百兆 RGMII 用，时序更容易过）。

## DDR2 SO-DIMM 200 pin 扩展口（除以太网差分对外，剩余为普通 I/O）

| 上半 | 引脚 | 引脚 | 下半 |
| --- | --- | --- | --- |
| GND | 1,3,5,7,9,11 | 2,4,6,8,10,12 | 5 V |
| ETH1_1P | 15 | 16 | ETH2_1P |
| ETH1_1N | 17 | 18 | ETH2_1N |
| ETH1_2N | 21 | 22 | ETH2_2N |
| ETH1_2P | 23 | 24 | ETH2_2P |
| ETH1_3P | 27 | 28 | ETH2_3P |
| ETH1_3N | 29 | 30 | ETH2_3N |
| ETH1_4N | 33 | 34 | ETH2_4N |
| ETH1_4P | 35 | 36 | ETH2_4P |
| GND | 39, 55, 105, 107, 157, 199 | 40, 56, 106, 108, 158, 200 | GND |

其余引脚（41–103、109–155、159–197）为 FPGA 普通 I/O，引脚名即 FPGA 引脚名
（如 `R2/P5/P6/T6/R6/U7/T1/U6/T3/U5/T4/V5/U1/…`），完整对照见上游
`colorlight_i9plus_v6.1.md` 的 DDR2-SODIMM-200P 表格。

## 常用引用

- wuxx 的 i9+ 资料与 demo：<https://github.com/wuxx/Colorlight-FPGA-Projects>
- openXC7 工具链：<https://github.com/openXC7>
- 底板原理图：<https://github.com/wuxx/Colorlight-FPGA-Projects/blob/master/schematic/i9plus-extboard.pdf>
