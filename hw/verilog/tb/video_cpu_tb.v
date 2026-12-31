// Self-checking testbench for the CPU side of the video module (hw/indexed_video.py):
// writing and reading pixel memory, and writing the palette.  Run: tools\test_verilog.ps1
//
// The testbench plays the CPU: it is the Wishbone master.  Addresses are word addresses (byte address / 4).
`timescale 1ns / 1ps

module video_cpu_tb;
    localparam [29:0] LAST_WORD = 15999;           // 320 x 200 pixels = 64000 bytes = 16000 words
    localparam [29:0] PALETTE = 16384;             // byte offset 0x10000

    reg         sys_clk = 0, sys_rst = 1, vga_clk = 0, vga_rst = 1;
    reg  [29:0] wb_adr = 0;
    reg  [31:0] wb_dat_w = 0;
    reg  [3:0]  wb_sel = 0;
    reg         wb_cyc = 0, wb_stb = 0, wb_we = 0;
    wire [31:0] wb_dat_r, frame_count;
    wire        wb_ack, vblank, vga_hsync, vga_vsync, vga_de;
    wire [7:0]  vga_r, vga_g, vga_b;

    indexed_video dut (
        .sys_clk(sys_clk), .sys_rst(sys_rst), .vga_clk(vga_clk), .vga_rst(vga_rst),
        .wb_adr(wb_adr), .wb_dat_w(wb_dat_w), .wb_sel(wb_sel), .wb_cyc(wb_cyc), .wb_stb(wb_stb), .wb_we(wb_we),
        .wb_dat_r(wb_dat_r), .wb_ack(wb_ack),
        .vga_r(vga_r), .vga_g(vga_g), .vga_b(vga_b), .vga_hsync(vga_hsync), .vga_vsync(vga_vsync), .vga_de(vga_de),
        .vblank(vblank), .frame_count(frame_count));

    always #10 sys_clk = ~sys_clk;                 // 50 MHz
    always #19.84 vga_clk = ~vga_clk;              // 25.2 MHz

    integer failures = 0;

    task check(input [31:0] got, input [31:0] expected, input [255:0] step);
        begin
            if (got !== expected) begin
                failures = failures + 1;
                $display("FAIL %0s: got %h, expected %h", step, got, expected);
            end
        end
    endtask

    // one bus cycle: put the request on the bus and hold it until ack
    task bus_cycle(input write, input [29:0] address, input [31:0] data, input [3:0] byte_enable, output [31:0] result);
        begin
            @(negedge sys_clk);
            wb_cyc = 1; wb_stb = 1; wb_we = write; wb_adr = address; wb_dat_w = data; wb_sel = byte_enable;
            @(negedge sys_clk);
            while (!wb_ack) @(negedge sys_clk);
            result = wb_dat_r;
            wb_cyc = 0; wb_stb = 0; wb_we = 0;
        end
    endtask

    reg [31:0] value, ignored;

    task write_word(input [29:0] address, input [31:0] data, input [3:0] byte_enable);
        bus_cycle(1, address, data, byte_enable, ignored);
    endtask

    task read_and_check(input [29:0] address, input [31:0] expected, input [255:0] step);
        begin
            bus_cycle(0, address, 0, 4'hF, value);
            check(value, expected, step);
        end
    endtask

    initial begin
        repeat (5) @(negedge sys_clk);
        sys_rst = 0; vga_rst = 0;

        // 1. a word written can be read back
        write_word(0, 32'h44332211, 4'b1111);
        read_and_check(0, 32'h44332211, "full word");

        // 2. byte enables: one byte = one pixel can be changed alone
        write_word(0, 32'h0000AB00, 4'b0010);
        read_and_check(0, 32'h4433AB11, "one byte");
        write_word(0, 32'hCDEF0000, 4'b1100);
        read_and_check(0, 32'hCDEFAB11, "upper half");

        // 3. the last word of the picture works too
        write_word(LAST_WORD, 32'hDEADBEEF, 4'b1111);
        read_and_check(LAST_WORD, 32'hDEADBEEF, "last word");

        // 4. palette writes must not change pixel memory, and palette reads return 0
        write_word(PALETTE, 32'h00000FFF, 4'b1111);
        read_and_check(0, 32'hCDEFAB11, "pixel 0 after palette write");
        read_and_check(PALETTE, 0, "palette read");

        // 5. writes past the end of the picture are ignored
        write_word(LAST_WORD + 1, 32'h12345678, 4'b1111);
        read_and_check(0, 32'hCDEFAB11, "first word untouched");
        read_and_check(LAST_WORD, 32'hDEADBEEF, "last word untouched");

        if (failures == 0) $display("PASS");
        else $display("%0d checks failed", failures);
        $finish;
    end

    initial begin
        #1_000_000 $display("FAIL: timeout");
        $finish;
    end
endmodule
