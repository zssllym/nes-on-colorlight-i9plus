# XI050AB 引脚表（Colorlight i9+ v6.1 核心板 + 猪蹄板底板）

来源：卖家开源例程仓库 <https://github.com/BigPig-Bro/xilinx> 的 `XI050AB/all_test/src/top.xdc`
（SDRAM 与时序见 `XI050AB/sdram_test/src/top.xdc`）。板卡资料页
<https://bigpig.ongridea.com/0ilwui>（XI050AB = 外置 JTAG 版，XI050B = 板载 JTAG 版，例程与引脚定义 AB 通用）。

## 关键说明

- 核心板 Colorlight i9+ v6.1，FPGA = **XC7A50T-FGG484-1**，25 MHz 时钟在 **K4**。
- **按键低电平有效**（按下 = 0），**LED 低电平点亮**（驱动 0 = 亮）。
- 例程里所有引脚统一 `IOSTANDARD LVCMOS33`。
- 本仓库 [keys_led.xdc](../constr/keys_led.xdc) 只用到：K4、4×LED、4×按键、4×RJ45 LED。
- `exter_io1/2` 是底板两侧排针（各 34 个通用 I/O），`LVDS` 差分对按 P/N 相邻排列。

## `i_clk_25m`

| 信号 | 引脚 |
| --- | --- |
| `i_clk_25m` | **K4** |

## `o_led`（4 个）

| 信号 | 引脚 |
| --- | --- |
| `o_led[0]` | **N14** |
| `o_led[1]` | **P15** |
| `o_led[2]` | **P16** |
| `o_led[3]` | **R16** |

## `i_key`（4 个）

| 信号 | 引脚 |
| --- | --- |
| `i_key[0]` | **U17** |
| `i_key[1]` | **P17** |
| `i_key[2]` | **V17** |
| `i_key[3]` | **N17** |

## `o_eth_led`（4 个）

| 信号 | 引脚 |
| --- | --- |
| `o_eth_led[0]` | **U7** |
| `o_eth_led[1]` | **U6** |
| `o_eth_led[2]` | **P5** |
| `o_eth_led[3]` | **T6** |

## `i_uart_rx`

| 信号 | 引脚 |
| --- | --- |
| `i_uart_rx` | **J6** |

## `o_uart_tx`

| 信号 | 引脚 |
| --- | --- |
| `o_uart_tx` | **J5** |

## `sd_ncs`

| 信号 | 引脚 |
| --- | --- |
| `sd_ncs` | **L6** |

## `sd_dclk`

| 信号 | 引脚 |
| --- | --- |
| `sd_dclk` | **L5** |

## `sd_mosi`

| 信号 | 引脚 |
| --- | --- |
| `sd_mosi` | **W6** |

## `sd_miso`

| 信号 | 引脚 |
| --- | --- |
| `sd_miso` | **V7** |

## `o_hdmi_clk_p`

| 信号 | 引脚 |
| --- | --- |
| `o_hdmi_clk_p` | **W1** |

## `o_hdmi_d_p`（3 个）

| 信号 | 引脚 |
| --- | --- |
| `o_hdmi_d_p[0]` | **AA1** |
| `o_hdmi_d_p[1]` | **W2** |
| `o_hdmi_d_p[2]` | **AB3** |

## `o_rgmii0_txc`

| 信号 | 引脚 |
| --- | --- |
| `o_rgmii0_txc` | **M6** |

## `o_rgmii0_txctl`

| 信号 | 引脚 |
| --- | --- |
| `o_rgmii0_txctl` | **N5** |

## `o_rgmii0_txd`（4 个）

| 信号 | 引脚 |
| --- | --- |
| `o_rgmii0_txd[0]` | **M5** |
| `o_rgmii0_txd[1]` | **M2** |
| `o_rgmii0_txd[2]` | **N4** |
| `o_rgmii0_txd[3]` | **P4** |

## `i_rgmii0_rxc`

| 信号 | 引脚 |
| --- | --- |
| `i_rgmii0_rxc` | **L3** |

## `i_rgmii0_rxctl`

| 信号 | 引脚 |
| --- | --- |
| `i_rgmii0_rxctl` | **R1** |

## `i_rgmii0_rxd`（4 个）

| 信号 | 引脚 |
| --- | --- |
| `i_rgmii0_rxd[0]` | **N2** |
| `i_rgmii0_rxd[1]` | **N3** |
| `i_rgmii0_rxd[2]` | **P1** |
| `i_rgmii0_rxd[3]` | **P2** |

## `o_rgmii1_txc`

| 信号 | 引脚 |
| --- | --- |
| `o_rgmii1_txc` | **A1** |

## `o_rgmii1_txctl`

| 信号 | 引脚 |
| --- | --- |
| `o_rgmii1_txctl` | **D1** |

## `o_rgmii1_txd`（4 个）

| 信号 | 引脚 |
| --- | --- |
| `o_rgmii1_txd[0]` | **B2** |
| `o_rgmii1_txd[1]` | **B1** |
| `o_rgmii1_txd[2]` | **C2** |
| `o_rgmii1_txd[3]` | **D2** |

## `i_rgmii1_rxc`

| 信号 | 引脚 |
| --- | --- |
| `i_rgmii1_rxc` | **H4** |

## `i_rgmii1_rxctl`

| 信号 | 引脚 |
| --- | --- |
| `i_rgmii1_rxctl` | **F1** |

## `i_rgmii1_rxd`（4 个）

| 信号 | 引脚 |
| --- | --- |
| `i_rgmii1_rxd[0]` | **E3** |
| `i_rgmii1_rxd[1]` | **E2** |
| `i_rgmii1_rxd[2]` | **E1** |
| `i_rgmii1_rxd[3]` | **F3** |

## `o_eth_rst_n`

| 信号 | 引脚 |
| --- | --- |
| `o_eth_rst_n` | **H2** |

## `o_sdram_clk`

| 信号 | 引脚 |
| --- | --- |
| `o_sdram_clk` | **E14** |

## `o_sdram_ras_n`

| 信号 | 引脚 |
| --- | --- |
| `o_sdram_ras_n` | **A14** |

## `o_sdram_cas_n`

| 信号 | 引脚 |
| --- | --- |
| `o_sdram_cas_n` | **D14** |

## `o_sdram_we_n`

| 信号 | 引脚 |
| --- | --- |
| `o_sdram_we_n` | **D17** |

## `o_sdram_ba`（2 个）

| 信号 | 引脚 |
| --- | --- |
| `o_sdram_ba[0]` | **D19** |
| `o_sdram_ba[1]` | **B13** |

## `o_sdram_addr`（11 个）

| 信号 | 引脚 |
| --- | --- |
| `o_sdram_addr[0]` | **C20** |
| `o_sdram_addr[1]` | **C19** |
| `o_sdram_addr[2]` | **C13** |
| `o_sdram_addr[3]` | **F13** |
| `o_sdram_addr[4]` | **G13** |
| `o_sdram_addr[5]` | **G15** |
| `o_sdram_addr[6]` | **F14** |
| `o_sdram_addr[7]` | **F18** |
| `o_sdram_addr[8]` | **E13** |
| `o_sdram_addr[9]` | **E18** |
| `o_sdram_addr[10]` | **C14** |

## `io_sdram_dq`（32 个）

| 信号 | 引脚 |
| --- | --- |
| `io_sdram_dq[0]` | **F21** |
| `io_sdram_dq[1]` | **E22** |
| `io_sdram_dq[2]` | **F20** |
| `io_sdram_dq[3]` | **E21** |
| `io_sdram_dq[4]` | **F19** |
| `io_sdram_dq[5]` | **D22** |
| `io_sdram_dq[6]` | **E19** |
| `io_sdram_dq[7]` | **D21** |
| `io_sdram_dq[8]` | **K21** |
| `io_sdram_dq[9]` | **L21** |
| `io_sdram_dq[10]` | **K22** |
| `io_sdram_dq[11]` | **M21** |
| `io_sdram_dq[12]` | **L20** |
| `io_sdram_dq[13]` | **M22** |
| `io_sdram_dq[14]` | **N20** |
| `io_sdram_dq[15]` | **M20** |
| `io_sdram_dq[16]` | **B18** |
| `io_sdram_dq[17]` | **D20** |
| `io_sdram_dq[18]` | **A19** |
| `io_sdram_dq[19]` | **A21** |
| `io_sdram_dq[20]` | **A20** |
| `io_sdram_dq[21]` | **B21** |
| `io_sdram_dq[22]` | **C22** |
| `io_sdram_dq[23]` | **B22** |
| `io_sdram_dq[24]` | **G21** |
| `io_sdram_dq[25]` | **G22** |
| `io_sdram_dq[26]` | **H20** |
| `io_sdram_dq[27]` | **H22** |
| `io_sdram_dq[28]` | **J20** |
| `io_sdram_dq[29]` | **J22** |
| `io_sdram_dq[30]` | **G20** |
| `io_sdram_dq[31]` | **J21** |

## `exter_io1`（34 个）

| 信号 | 引脚 |
| --- | --- |
| `exter_io1[0]` | **P14** |
| `exter_io1[1]` | **R14** |
| `exter_io1[2]` | **Y18** |
| `exter_io1[3]` | **W17** |
| `exter_io1[4]` | **W19** |
| `exter_io1[5]` | **AA18** |
| `exter_io1[6]` | **Y19** |
| `exter_io1[7]` | **AB18** |
| `exter_io1[8]` | **V18** |
| `exter_io1[9]` | **AA19** |
| `exter_io1[10]` | **AB20** |
| `exter_io1[11]` | **V19** |
| `exter_io1[12]` | **AA21** |
| `exter_io1[13]` | **AA20** |
| `exter_io1[14]` | **Y21** |
| `exter_io1[15]` | **AB21** |
| `exter_io1[16]` | **W20** |
| `exter_io1[17]` | **AB22** |
| `exter_io1[18]` | **W21** |
| `exter_io1[19]` | **Y22** |
| `exter_io1[20]` | **V20** |
| `exter_io1[21]` | **W22** |
| `exter_io1[22]` | **U21** |
| `exter_io1[23]` | **V22** |
| `exter_io1[24]` | **T20** |
| `exter_io1[25]` | **U20** |
| `exter_io1[26]` | **P20** |
| `exter_io1[27]` | **P19** |
| `exter_io1[28]` | **L19** |
| `exter_io1[29]` | **M18** |
| `exter_io1[30]` | **K16** |
| `exter_io1[31]` | **K19** |
| `exter_io1[32]` | **H19** |
| `exter_io1[33]` | **H18** |

## `exter_io2`（34 个）

| 信号 | 引脚 |
| --- | --- |
| `exter_io2[0]` | **R17** |
| `exter_io2[1]` | **T18** |
| `exter_io2[2]` | **R18** |
| `exter_io2[3]` | **U18** |
| `exter_io2[4]` | **R19** |
| `exter_io2[5]` | **N18** |
| `exter_io2[6]` | **N15** |
| `exter_io2[7]` | **N19** |
| `exter_io2[8]` | **M15** |
| `exter_io2[9]` | **M16** |
| `exter_io2[10]` | **L16** |
| `exter_io2[11]` | **L15** |
| `exter_io2[12]` | **N22** |
| `exter_io2[13]` | **K14** |
| `exter_io2[14]` | **J15** |
| `exter_io2[15]` | **J14** |
| `exter_io2[16]` | **H13** |
| `exter_io2[17]` | **J19** |
| `exter_io2[18]` | **H17** |
| `exter_io2[19]` | **H14** |
| `exter_io2[20]` | **G18** |
| `exter_io2[21]` | **H15** |
| `exter_io2[22]` | **G16** |
| `exter_io2[23]` | **G17** |
| `exter_io2[24]` | **F15** |
| `exter_io2[25]` | **F16** |
| `exter_io2[26]` | **E16** |
| `exter_io2[27]` | **E17** |
| `exter_io2[28]` | **D15** |
| `exter_io2[29]` | **D16** |
| `exter_io2[30]` | **C17** |
| `exter_io2[31]` | **C18** |
| `exter_io2[32]` | **B17** |
| `exter_io2[33]` | **B20** |

