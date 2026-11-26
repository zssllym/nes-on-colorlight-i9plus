//////////////////////////////////////////////////////////////////////////////////
//                                                                              //
//                                                                              //
//  Author: meisq                                                               //
//          msq@qq.com                                                          //
//          ALINX(shanghai) Technology Co.,Ltd                                  //
//          heijin                                                              //
//     WEB: http://www.alinx.cn/                                                //
//     BBS: http://www.heijin.org/                                              //
//                                                                              //
//////////////////////////////////////////////////////////////////////////////////
//                                                                              //
// Copyright (c) 2017,ALINX(shanghai) Technology Co.,Ltd                        //
//                    All rights reserved                                       //
//                                                                              //
// This source file may be used and distributed without restriction provided    //
// that this copyright statement is not removed from the file and that any      //
// derivative work contains the original copyright notice and the associated    //
// disclaimer.                                                                  //
//                                                                              //
//////////////////////////////////////////////////////////////////////////////////

//==========================================================================
//  Revision History:
//  Date          By            Revision    Change Description
//--------------------------------------------------------------------------
//  2017/6/21    meisq         1.0         Original
//*************************************************************************/
//##########################################################################
//#  PORTED INTO fpga_game (NES on Colorlight i9+ / Artix-7, openXC7 flow).
//#
//#  This is the ALINX "SD card SPI mode" reference design, copied verbatim
//#  from ref/vendor_sd/ except for the changes listed at the bottom of this
//#  header (all of them marked "PORT PATCH" in the source).
//#
//#  ------------------------------------------------------------------
//#  WHAT IT IS
//#  ------------------------------------------------------------------
//#  A raw 512-byte-sector SD card driver, SPI mode, single FPGA clock.
//#
//#    clk  ──▶ [ this file: sd_card_sec_read_write + sd_card_cmd + spi_master ]
//#                      │
//#                      └─▶ SD_nCS / SD_DCLK / SD_MOSI / SD_MISO  (4-wire SPI)
//#
//#  ------------------------------------------------------------------
//#  CLOCK DOMAIN  (important)
//#  ------------------------------------------------------------------
//#  Everything, including the SPI clock generator, is synchronous to `clk`.
//#  There is exactly ONE clock domain.  SD_DCLK is *generated* by dividing
//#  `clk` (see DIV below), it is not an input, so there is no CDC anywhere in
//#  this block and no constraint besides a normal period constraint on `clk`.
//#
//#  Design point for this project:  clk = clk_nes = 21.635 MHz  (PLLE2_ADV
//#  1125 MHz VCO / 52, see rtl/board/clk_gen.v).  The module does NOT care
//#  what the actual frequency is as long as you set the two divider
//#  parameters for it (the arithmetic is in the parameter comments below).
//#
//#  ------------------------------------------------------------------
//#  SPI PROTOCOL (as measured with sim/sdcard/tb_sdcard.v)
//#  ------------------------------------------------------------------
//#  SPI mode 3: CPOL = 1 (DCLK idles HIGH), CPHA = 1 (data is launched by the
//#  card on the FALLING edge of DCLK and sampled by the host on the RISING
//#  edge).  MSB first, on all four wires/sectors.  The card drives MISO high
//#  (0xFF) when it has nothing to send.
//#
//#  ------------------------------------------------------------------
//#  SECTOR READ TIMING
//#  ------------------------------------------------------------------
//#  One SPI byte costs  17*(DIV+2) + 32  clk  (16 DCLK half-periods of
//#  DIV+2 clk, plus the ACK/IDLE handshake; = 36 clk for DIV = 0).
//#
//#  A sector read transaction is 525 SPI bytes:
//#      1 preamble 0xFF (nCS high) + 6 command + 1 R1 + 2 NAC + 1 data token
//#    + 512 data + 2 CRC                                          = 525
//#
//#  At clk = 21.635 MHz, SPI_HIGH_SPEED_DIV = 0  (DCLK = 5.408 MHz):
//#      525 * 36  = 18 900 clk  =  0.873 ms   (~586 kB/s, ~1145 sector/s)
//#  MEASURED (sim/sdcard, 21.635 MHz): 18 907 clk = 0.874 ms per sector.
//#
//#  So a 200 KB cartridge image takes ~343 ms to stream, one byte per
//#  `sd_sec_read_data_valid` pulse, i.e. one byte every 36 `clk`.
//#
//#  Initialisation costs 47 SPI bytes at the 200 kHz init clock (11-byte
//#  power-up burst + CMD0 8 + CMD8 12 + CMD55 8 + ACMD41 8), i.e.
//#      47 * 920 = 43 240 clk = 1.999 ms   MEASURED: 43 251 clk
//#  and sd_init_done then comes up ONE COMMAND BEFORE CMD16 (the 512-byte
//#  block length) has been sent: the FSM only accepts a read request
//#  291 clk later (MEASURED, 13.5 us).  Wait for that, not for init_done --
//#  see the sd_init_done port description below.
//#
//#  ------------------------------------------------------------------
//#  PARAMETERS  --  DCLK = clk / ((DIV + 2) * 2)
//#  ------------------------------------------------------------------
//#  SPI_LOW_SPEED_DIV  = 52   (default, tuned for clk = 21.635 MHz)
//#        21 635 000 / ((52 + 2) * 2) = 21 635 000 / 108 = 200 324 Hz
//#        = 200.3 kHz, i.e. inside the SD spec's 100 kHz .. 400 kHz
//#        initialisation window (SD Physical Spec 6.6.2 / "4.7.3 Clock").
//#        Legal range for this clk:  26 <= DIV <= 106  gives 100..400 kHz.
//#        Why not the vendor default 248?  248 was picked for a 100 MHz clk
//#        (100e6/500 = 200 kHz); at 21.635 MHz it gives 43.3 kHz, which is
//#        BELOW the 100 kHz minimum -- i.e. the vendor default is simply
//#        wrong for this board's clock.  See "PORT PATCH 2".
//#  SPI_HIGH_SPEED_DIV = 0    ->  21 635 000 / 4 = 5 408 750 Hz = 5.41 MHz
//#        (SD SPI mode allows up to 25 MHz; 5.4 MHz keeps nextpnr timing and
//#        the board's unshielded wiring happy.  Do not exceed DIV = 9, i.e.
//#        21.635/22 = 983 kHz, if you care about <= 1 MHz.)
//#
//#  ------------------------------------------------------------------
//#  PORTS
//#  ------------------------------------------------------------------
//#   clk                     in   system clock, 21.635 MHz.  ALL logic here.
//#   rst                     in   async, ACTIVE HIGH (not resetn!)
//#   SD_nCS                  out  card select, active low.  Idles high; it is
//#                                toggled per command, so a 1-byte 0xFF
//#                                preamble is sent with nCS high before each
//#                                command (that is the required "8 clocks
//#                                with CS high" between commands).
//#   SD_DCLK                 out  SPI clock, idles HIGH (CPOL=1)
//#   SD_MOSI                 out  host -> card
//#   SD_MISO                 in   card -> host.  Should have a pull-up on the
//#                                board; with no card it reads 1 and init
//#                                never completes (init_done stays 0).
//#   sd_init_done            out  async cleared by rst, set when the card is
//#                                in transfer state (after ACMD41).  It is
//#                                raised *before* CMD16 (SET_BLOCKLEN) has been
//#                                sent: the FSM accepts a read request only
//#                                291 clk (measured) after this rises, so if
//#                                you gate the first request on init_done,
//#                                either add >= 300 clk of slack or hold
//#                                sd_sec_read until it is taken.
//#   sd_sec_read             in   LEVEL, not a strobe: the FSM re-enters its
//#                                idle state after each read and re-reads while
//#                                this is still high.  Pulse it for >= 1 clk
//#                                (while init_done=1) for exactly one sector.
//#   sd_sec_read_addr[31:0]  in   512-byte block address, passed verbatim as
//#                                the CMD17 argument.  For an SDHC/SDXC card
//#                                (CCS=1, the common case) that IS the block
//#                                number.  For an old SDSC card you must pass
//#                                byte addresses instead (addr << 9).
//#   sd_sec_read_data[7:0]   out  data byte, MSB-first order of arrival, i.e.
//#                                byte 0 of the sector first.
//#   sd_sec_read_data_valid  out  1-clk pulse per byte, 512 pulses per read,
//#                                one every 36 clk at the fast divider.  There
//#                                is NO backpressure: latch on this pulse.
//#   sd_sec_read_end         out  1-clk pulse when the sector is complete.
//#   sd_sec_write*           ---  UNUSED in this project (the NES cartridge is
//#                                read-only).  Tie sd_sec_write=0,
//#                                sd_sec_write_addr=0, sd_sec_write_data=0 and
//#                                leave the outputs open; yosys then prunes the
//#                                write half of sd_card_cmd.  Kept so the file
//#                                stays drop-in compatible with the vendor RTL.
//#
//#  ------------------------------------------------------------------
//#  PORT PATCHes TO THIS FILE
//#  ------------------------------------------------------------------
//#   1. Header (this block) + newline at EOF (verilator -Wall EOFNEWLINE).
//#   2. SPI_LOW_SPEED_DIV default 248 -> 52 for clk = 21.635 MHz, so the
//#      init clock is inside the SD spec's 100..400 kHz.  Behaviour of the
//#      logic itself is untouched -- only the default value changes.
//#      (948 would be needed for a 21.635 MHz board if you wanted the vendor's
//#      11.4 kHz... which is out of spec, hence the change.)
//#   3. No other change to this file.
//##########################################################################
module sd_card_top
#(
	parameter  SPI_LOW_SPEED_DIV = 52,          // SD card low speed mode frequency division parameter,spi clk speed = clk speed /((SPI_LOW_SPEED_DIV + 2) * 2 )
	parameter  SPI_HIGH_SPEED_DIV = 0           // SD card high speed mode frequency division parameter,spi clk speed = clk speed /((SPI_HIGH_SPEED_DIV + 2) * 2 )
)
(
	input            clk,
	input            rst,
	output           SD_nCS,                    //SD card chip select (SPI mode)
	output           SD_DCLK,                   //SD card clock
	output           SD_MOSI,                   //SD card controller data output
	input            SD_MISO,                   //SD card controller data input
	output           sd_init_done,              //SD card initialization is complete
	input            sd_sec_read,               //SD card sector read
	input[31:0]      sd_sec_read_addr,          //SD card sector read address
	output[7:0]      sd_sec_read_data,          //SD card sector read data
	output           sd_sec_read_data_valid,    //SD card sector read data valid
	output           sd_sec_read_end,           //SD card sector read end
	input            sd_sec_write,              //SD card sector write
	input[31:0]      sd_sec_write_addr,         //SD card sector write address
	input[7:0]       sd_sec_write_data,         //SD card sector write data
	output           sd_sec_write_data_req,     //SD card sector write data next clock is valid
	output           sd_sec_write_end,          //SD card sector write end

	// ---- debug trace (DBG_TRACE builds only, pruned otherwise) ----------
	// {rw_state[4:0], cmd_state[3:0], cmd_req_error, block_read_req,
	//  block_read_valid, sd_init_done}  -- see rtl/board/boot_ctrl.v
	output wire[15:0] dbg_sd
);
wire[15:0]           spi_clk_div;               //SPI module clock division parameter
wire                 cmd_req;                   //SD card command request
wire                 cmd_req_ack;               //SD card command request response
wire                 cmd_req_error;             //SD card command request error
wire[47:0]           cmd;                       //SD card command
wire[7:0]            cmd_r1;                    //SD card expect response
wire[15:0]           cmd_data_len;              //SD card command read data length
wire                 block_read_req;            //SD card sector data read request
wire                 block_read_valid;          //SD card sector data read data valid
wire[7:0]            block_read_data;           //SD card sector data read data
wire                 block_read_req_ack;        //SD card sector data read response
wire                 block_write_req;           //SD card sector data write request
wire[7:0]            block_write_data;          //SD card sector data write data next clock is valid
wire                 block_write_data_rd;       //SD card sector data write data
wire                 block_write_req_ack;       //SD card sector data write response

wire[4:0]            dbg_rw_state;               //debug: read/write FSM state
wire[3:0]            dbg_cmd_state;              //debug: command FSM state
wire                 dbg_cmd_req_error;          //debug: last command failed
wire                 dbg_block_read_req;         //debug: data pump requested
wire                 dbg_block_read_valid;       //debug: data byte strobe

wire                 nCS_ctrl;                  //SPI module chip select control
wire                 spi_wr_req;                //SPI module data sending request
wire                 spi_wr_ack;                //SPI module data request response
wire[7:0]            spi_data_in;               //SPI module send data
wire[7:0]            spi_data_out;              //SPI module data returned
wire[15:0]           clk_div;
sd_card_sec_read_write
#(
	.SPI_LOW_SPEED_DIV(SPI_LOW_SPEED_DIV),
	.SPI_HIGH_SPEED_DIV(SPI_HIGH_SPEED_DIV)
)
sd_card_sec_read_write_m0(
	.clk                            (clk                    ),
	.rst                            (rst                    ),
	.sd_init_done                   (sd_init_done           ),
	.sd_sec_read                    (sd_sec_read            ),
	.sd_sec_read_addr               (sd_sec_read_addr       ),
	.sd_sec_read_data               (sd_sec_read_data       ),
	.sd_sec_read_data_valid         (sd_sec_read_data_valid ),
	.sd_sec_read_end                (sd_sec_read_end        ),
	.sd_sec_write                   (sd_sec_write           ),
	.sd_sec_write_addr              (sd_sec_write_addr      ),
	.sd_sec_write_data              (sd_sec_write_data      ),
	.sd_sec_write_data_req          (sd_sec_write_data_req  ),
	.sd_sec_write_end               (sd_sec_write_end       ),
	.spi_clk_div                    (spi_clk_div            ),
	.cmd_req                        (cmd_req                ),
	.cmd_req_ack                    (cmd_req_ack            ),
	.cmd_req_error                  (cmd_req_error          ),
	.cmd                            (cmd                    ),
	.cmd_r1                         (cmd_r1                 ),
	.cmd_data_len                   (cmd_data_len           ),
	.block_read_req                 (block_read_req         ),
	.block_read_valid               (block_read_valid       ),
	.block_read_data                (block_read_data        ),
	.block_read_req_ack             (block_read_req_ack     ),
	.block_write_req                (block_write_req        ),
	.block_write_data               (block_write_data       ),
	.block_write_data_rd            (block_write_data_rd    ),
	.block_write_req_ack            (block_write_req_ack    ),
	.dbg_state                      (dbg_rw_state           ),
	.dbg_block_read_req             (dbg_block_read_req     )
);

sd_card_cmd sd_card_cmd_m0(
	.sys_clk                        (clk                    ),
	.rst                            (rst                    ),
	.spi_clk_div                    (spi_clk_div            ),
	.cmd_req                        (cmd_req                ),
	.cmd_req_ack                    (cmd_req_ack            ),
	.cmd_req_error                  (cmd_req_error          ),
	.cmd                            (cmd                    ),
	.cmd_r1                         (cmd_r1                 ),
	.cmd_data_len                   (cmd_data_len           ),
	.block_read_req                 (block_read_req         ),
	.block_read_req_ack             (block_read_req_ack     ),
	.block_read_data                (block_read_data        ),
	.block_read_valid               (block_read_valid       ),
	.block_write_req                (block_write_req        ),
	.block_write_data               (block_write_data       ),
	.block_write_data_rd            (block_write_data_rd    ),
	.block_write_req_ack            (block_write_req_ack    ),
	.nCS_ctrl                       (nCS_ctrl               ),
	.clk_div                        (clk_div                ),
	.spi_wr_req                     (spi_wr_req             ),
	.spi_wr_ack                     (spi_wr_ack             ),
	.spi_data_in                    (spi_data_in            ),
	.spi_data_out                   (spi_data_out           ),
	.dbg_state                      (dbg_cmd_state          ),
	.dbg_cmd_req_error              (dbg_cmd_req_error      ),
	.dbg_block_read_valid           (dbg_block_read_valid   )
);

spi_master spi_master_m0(
	.sys_clk                        (clk                    ),
	.rst                            (rst                    ),
	.nCS                            (SD_nCS                 ),
	.DCLK                           (SD_DCLK                ),
	.MOSI                           (SD_MOSI                ),
	.MISO                           (SD_MISO                ),
	.clk_div                        (clk_div                ),
	.CPOL                           (1'b1                   ),
	.CPHA                           (1'b1                   ),
	.nCS_ctrl                       (nCS_ctrl               ),
	.wr_req                         (spi_wr_req             ),
	.wr_ack                         (spi_wr_ack             ),
	.data_in                        (spi_data_in            ),
	.data_out                       (spi_data_out           )
);

// [15:11] rw FSM state, [10:7] command FSM state, [6] cmd_req_error,
// [5] block_read_req, [4] block_read_valid, [3] sd_init_done, [2:0] zero
assign dbg_sd = {dbg_rw_state, dbg_cmd_state, dbg_cmd_req_error,
                 dbg_block_read_req, dbg_block_read_valid, sd_init_done, 3'b000};
endmodule
