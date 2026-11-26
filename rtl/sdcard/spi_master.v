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
//  2017/6/19     meisq         1.0         Original
//*************************************************************************/
//##########################################################################
//#  PORTED INTO fpga_game -- ALINX SPI byte-level master, part of
//#  sd_card_top.  Copied verbatim from ref/vendor_sd/ except for the changes
//#  listed at the bottom of this header (marked "PORT PATCH" in the source).
//#
//#  ROLE
//#  ----
//#  Shifts 8 bits out of MOSI and 8 bits in from MISO, MSB first, and toggles
//#  DCLK 8 times.  One call = one byte (wr_req / wr_ack handshake, wr_ack is
//#  a 1-clk pulse at the end of the byte; data_out is valid in that cycle).
//#
//#  TIMING  (measured in sim/sdcard, it is what the sector-read budget in
//#  sd_card_top.v is based on)
//#  ------------------------------------------------------------------
//#  With CPOL = 1 / CPHA = 1 (SPI mode 3) one byte costs
//#
//#      T_byte = 17 * clk_div + 36  clk
//#             = 8 * 2 * (clk_div + 2)  +  (clk_div + 1) + 2 + 1
//#               \______ 8 SPI clocks ___/   last half   ACK  IDLE
//#
//#  i.e. the DCLK period is 2 * (clk_div + 2) clk cycles, which is exactly
//#  the "spi clk = clk / ((DIV + 2) * 2)" formula quoted in sd_card_top.v.
//#  (Verified: clk_div = 1 -> 60 ns DCLK period with a 100 MHz sys_clk.)
//#
//#  EDGE BEHAVIOUR (this is what a card model has to match)
//#  ------------------------------------------------------------------
//#   * DCLK idles HIGH and the first edge of a byte is a FALLING edge.
//#   * MOSI is launched by this module on falling edges (launch #2..8; bit 7
//#     is already valid before the first falling edge).
//#   * MISO is SAMPLED on rising edges, and the shift happens in the same
//#     sys_clk cycle as the rising DCLK edge, so MISO must be stable by then
//#     -- which is why an SD card launches MISO on the falling edge.
//#   * DCLK is driven back to CPOL whenever the state machine is idle.
//#
//#  PORT PATCHes TO THIS FILE
//#  ------------------------------------------------------------------
//#   1. Header (this block) + newline at EOF.
//#   2. `next_state` was assigned with "<=" inside the combinational
//#      always @(*).  Verilator flags that (COMBDLY) and executes it as "=",
//#      which is also what iverilog and yosys end up doing, so replacing "<="
//#      by "=" is a pure no-op for behaviour and removes the warning.
//#   3. No other change.
//##########################################################################
module spi_master
(
	input                       sys_clk,
	input                       rst,
	output                      nCS,       //chip select (SPI mode)
	output                      DCLK,      //spi clock
	output                      MOSI,      //spi data output
	input                       MISO,      //spi input
	input                       CPOL,
	input                       CPHA,
	input                       nCS_ctrl,
	input[15:0]                 clk_div,
	input                       wr_req,
	output                      wr_ack,
	input[7:0]                  data_in,
	output[7:0]                 data_out
);
localparam                   IDLE            = 0;
localparam                   DCLK_EDGE       = 1;
localparam                   DCLK_IDLE       = 2;
localparam                   ACK             = 3;
localparam                   LAST_HALF_CYCLE = 4;
localparam                   ACK_WAIT        = 5;
reg                          DCLK_reg;
reg[7:0]                     MOSI_shift;
reg[7:0]                     MISO_shift;
reg[2:0]                     state;
reg[2:0]                     next_state;
reg [15:0]                   clk_cnt;
reg[4:0]                     clk_edge_cnt;
assign MOSI = MOSI_shift[7];
assign DCLK = DCLK_reg;
assign data_out = MISO_shift;
assign wr_ack = (state == ACK);
assign nCS = nCS_ctrl;
always@(posedge sys_clk or posedge rst)
begin
	if(rst)
		state <= IDLE;
	else
		state <= next_state;
end

always@(*)
begin
	case(state)
		IDLE:
			if(wr_req == 1'b1)
				next_state = DCLK_IDLE;
			else
				next_state = IDLE;
		DCLK_IDLE:
			//half a SPI clock cycle produces a clock edge
			if(clk_cnt == clk_div)
				next_state = DCLK_EDGE;
			else
				next_state = DCLK_IDLE;
		DCLK_EDGE:
			//a SPI byte with a total of 16 clock edges
			if(clk_edge_cnt == 5'd15)
				next_state = LAST_HALF_CYCLE;
			else
				next_state = DCLK_IDLE;
		//this is the last data edge
		LAST_HALF_CYCLE:
			if(clk_cnt == clk_div)
				next_state = ACK;
			else
				next_state = LAST_HALF_CYCLE;
		//send one byte complete
		ACK:
			next_state = ACK_WAIT;
		//wait for one clock cycle, to ensure that the cancel request signal
		ACK_WAIT:
			next_state = IDLE;
		default:
			next_state = IDLE;
	endcase
end

always@(posedge sys_clk or posedge rst)
begin
	if(rst)
		DCLK_reg <= 1'b0;
	else if(state == IDLE)
		DCLK_reg <= CPOL;
	else if(state == DCLK_EDGE)
		DCLK_reg <= ~DCLK_reg;//SPI clock edge
end
//SPI clock wait counter
always@(posedge sys_clk or posedge rst)
begin
	if(rst)
		clk_cnt <= 16'd0;
	else if(state == DCLK_IDLE || state == LAST_HALF_CYCLE)
		clk_cnt <= clk_cnt + 16'd1;
	else
		clk_cnt <= 16'd0;
end
//SPI clock edge counter
always@(posedge sys_clk or posedge rst)
begin
	if(rst)
		clk_edge_cnt <= 5'd0;
	else if(state == DCLK_EDGE)
		clk_edge_cnt <= clk_edge_cnt + 5'd1;
	else if(state == IDLE)
		clk_edge_cnt <= 5'd0;
end
//SPI data output
always@(posedge sys_clk or posedge rst)
begin
	if(rst)
		MOSI_shift <= 8'd0;
	else if(state == IDLE && wr_req)
		MOSI_shift <= data_in;
	else if(state == DCLK_EDGE)
		if(CPHA == 1'b0 && clk_edge_cnt[0] == 1'b1)
			MOSI_shift <= {MOSI_shift[6:0],MOSI_shift[7]};
		else if(CPHA == 1'b1 && (clk_edge_cnt != 5'd0 && clk_edge_cnt[0] == 1'b0))
			MOSI_shift <= {MOSI_shift[6:0],MOSI_shift[7]};
end
//SPI data input
always@(posedge sys_clk or posedge rst)
begin
	if(rst)
		MISO_shift <= 8'd0;
	else if(state == IDLE && wr_req)
		MISO_shift <= 8'h00;
	else if(state == DCLK_EDGE)
		if(CPHA == 1'b0 && clk_edge_cnt[0] == 1'b0)
			MISO_shift <= {MISO_shift[6:0],MISO};
		else if(CPHA == 1'b1 && (clk_edge_cnt[0] == 1'b1))
			MISO_shift <= {MISO_shift[6:0],MISO};
end
endmodule
