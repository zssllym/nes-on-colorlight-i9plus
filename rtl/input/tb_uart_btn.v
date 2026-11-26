// Self-checking test bench for uart_btn.v.
//
//   iverilog -g2012 -o /tmp/tb_uart_btn tb_uart_btn.v uart_btn.v && vvp /tmp/tb_uart_btn
//
// Uses a 100 MHz / 1 Mbaud setting so a bit is exactly 100 clocks and the whole
// test (including the 5 ms link timeout) simulates in well under a second.
`timescale 1ns / 1ps

module tb_uart_btn;

    localparam integer CLK_HZ    = 100_000_000;
    localparam integer BAUD      = 1_000_000;
    localparam integer BIT_CLKS  = CLK_HZ / BAUD;      // 100
    localparam integer TIMEOUT_MS = 5;

    reg         clk = 1'b0;
    reg         resetn = 1'b0;
    reg         rx = 1'b1;
    wire [11:0] btns;
    wire        link_ok;

    integer errors = 0;
    integer checks = 0;

    uart_btn #(
        .CLK_HZ          (CLK_HZ),
        .BAUD            (BAUD),
        .LINK_TIMEOUT_MS (TIMEOUT_MS)
    ) dut (
        .clk     (clk),
        .resetn  (resetn),
        .rx      (rx),
        .btns    (btns),
        .link_ok (link_ok)
    );

    always #5 clk = ~clk;   // 100 MHz

    // ---- UART transmitter model ------------------------------------------
    task send_byte(input [7:0] b);
        integer i;
        begin
            rx = 1'b0;                       // start
            repeat (BIT_CLKS) @(posedge clk);
            for (i = 0; i < 8; i = i + 1) begin
                rx = b[i];                   // LSB first
                repeat (BIT_CLKS) @(posedge clk);
            end
            rx = 1'b1;                       // stop
            repeat (BIT_CLKS) @(posedge clk);
        end
    endtask

    task send_frame(input [11:0] b, input [7:0] chk_delta);
        reg [7:0] lo, hi, chk;
        begin
            lo  = b[7:0];
            hi  = {4'b0000, b[11:8]};
            chk = lo ^ hi ^ 8'h5A ^ chk_delta;
            send_byte(8'hA5);
            send_byte(lo);
            send_byte(hi);
            send_byte(chk);
        end
    endtask

    task check(input [11:0] want_btns, input want_ok, input [127:0] what);
        begin
            checks = checks + 1;
            if (btns !== want_btns || link_ok !== want_ok) begin
                errors = errors + 1;
                $display("FAIL %0s: btns=%03x (want %03x) link_ok=%b (want %b)",
                         what, btns, want_btns, link_ok, want_ok);
            end else begin
                $display("PASS %0s: btns=%03x link_ok=%b", what, btns, link_ok);
            end
        end
    endtask

    initial begin
        // hold reset for a few clocks
        repeat (10) @(posedge clk);
        resetn = 1'b1;
        repeat (5) @(posedge clk);
        check(12'h000, 1'b0, "after reset");

        // 1) a good frame sets the buttons
        send_frame(12'h123, 8'h00);
        repeat (5) @(posedge clk);
        check(12'h123, 1'b1, "good frame A");

        // 2) a second frame updates them
        send_frame(12'hF01, 8'h00);
        repeat (5) @(posedge clk);
        check(12'hF01, 1'b1, "good frame B");

        // 3) a corrupted frame must be ignored (state stays at frame B)
        send_frame(12'h456, 8'h01);
        repeat (5) @(posedge clk);
        check(12'hF01, 1'b1, "bad checksum ignored");

        // 4) garbage before the header must not desynchronise it
        send_byte(8'h00);
        send_byte(8'hFF);
        send_frame(12'h00F, 8'h00);
        repeat (5) @(posedge clk);
        check(12'h00F, 1'b1, "resync after garbage");

        // 5) stop sending: after the link timeout everything must be released
        repeat ((TIMEOUT_MS + 2) * (CLK_HZ / 1000)) @(posedge clk);
        check(12'h000, 1'b0, "timeout releases buttons");

        // 6) and a frame recovers it
        send_frame(12'h555, 8'h00);
        repeat (5) @(posedge clk);
        check(12'h555, 1'b1, "recovers after timeout");

        $display("");
        if (errors == 0) $display("TEST PASSED: all %0d uart_btn checks passed", checks);
        else             $display("TEST FAILED: %0d of %0d checks failed", errors, checks);
        $finish;
    end

    initial begin
        #20_000_000;
        $display("FAIL: global timeout");
        $finish;
    end

endmodule
