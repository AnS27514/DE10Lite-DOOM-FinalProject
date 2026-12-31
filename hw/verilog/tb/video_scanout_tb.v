// Self-checking testbench for the scan-out side of the video module (hw/indexed_video.py):
// VGA 640x480@60 timing, 2x2 enlargement, black borders, vblank and frame counter.  Run: tools\test_verilog.ps1
//
// The testbench fills the palette and the whole pixel memory with a known pattern, records one frame from the
// VGA outputs, and compares every one of the 640 x 480 pixels with what should be there.
`timescale 1ns / 1ps

module video_scanout_tb;
    localparam [29:0] PALETTE = 16384;

    reg         sys_clk = 0, sys_rst = 1, vga_clk = 0, vga_rst = 1;
    reg  [29:0] wb_adr = 0;
    reg  [31:0] wb_dat_w = 0;
    reg  [3:0]  wb_sel = 4'hF;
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
                if (failures <= 10) $display("FAIL %0s: got %0d, expected %0d", step, got, expected);
            end
        end
    endtask

    task write_word(input [29:0] address, input [31:0] data);
        begin
            @(negedge sys_clk);
            wb_cyc = 1; wb_stb = 1; wb_we = 1; wb_adr = address; wb_dat_w = data;
            @(negedge sys_clk);
            wb_cyc = 0; wb_stb = 0; wb_we = 0;
        end
    endtask

    // ---- the pattern: colour number of source pixel n, and the 12-bit colour of each number ----
    function [7:0] pixel_index(input integer n);
        pixel_index = n * 7 + n / 320;             // neighbours and rows all differ
    endfunction

    function [11:0] palette_color(input [7:0] index);
        palette_color = {index[3:0], index[7:4], index[3:0] ^ 4'h5};
    endfunction

    function [23:0] expected_pixel(input integer x, input integer y);
        reg [11:0] color;
        begin
            if (y < 40 || y >= 440) expected_pixel = 24'h000000;      // black borders
            else begin
                color = palette_color(pixel_index(((y - 40) / 2) * 320 + x / 2));
                expected_pixel = {color[11:8], color[11:8], color[7:4], color[7:4], color[3:0], color[3:0]};
            end
        end
    endfunction

    // ---- timing measurement, in vga clocks ----
    integer clocks = 0, hsync_start = 0, hsync_width = 0, line_length = 0;
    integer vsync_start = 0, vsync_width = 0, frame_length = 0;
    reg hsync_before = 0, vsync_before = 0;

    always @(negedge vga_clk) begin
        clocks = clocks + 1;
        if (vga_hsync === 1 && hsync_before === 0) begin line_length = clocks - hsync_start; hsync_start = clocks; end
        if (vga_hsync === 0 && hsync_before === 1) hsync_width = clocks - hsync_start;
        if (vga_vsync === 1 && vsync_before === 0) begin frame_length = clocks - vsync_start; vsync_start = clocks; end
        if (vga_vsync === 0 && vsync_before === 1) vsync_width = clocks - vsync_start;
        hsync_before = vga_hsync;
        vsync_before = vga_vsync;
    end

    integer i, x, y;
    reg [31:0] frames_before;

    initial begin
        repeat (5) @(negedge sys_clk);
        sys_rst = 0; vga_rst = 0;

        for (i = 0; i < 256; i = i + 1) write_word(PALETTE + i, palette_color(i));
        for (i = 0; i < 16000; i = i + 1)          // four pixels per word, first pixel in the low byte
            write_word(i, {pixel_index(4*i + 3), pixel_index(4*i + 2), pixel_index(4*i + 1), pixel_index(4*i)});

        // record the frame that starts after the next vertical sync
        @(posedge vga_vsync);
        frames_before = frame_count;
        for (y = 0; y < 480; y = y + 1) begin
            @(negedge vga_clk);
            while (vga_de !== 1) @(negedge vga_clk);
            for (x = 0; x < 640; x = x + 1) begin
                check(vga_de, 1, "line shorter than 640 pixels");
                check({vga_r, vga_g, vga_b}, expected_pixel(x, y), "pixel colour (RGB as a number)");
                if (x < 639) @(negedge vga_clk);
            end
            @(negedge vga_clk) check(vga_de, 0, "line longer than 640 pixels");
            if (y == 240) check(vblank, 0, "vblank in the middle of the picture");
        end

        @(posedge vga_vsync);
        repeat (10) @(negedge vga_clk);
        check(vblank, 1, "vblank during vertical sync");
        check(frame_count - frames_before, 1, "frame counter per frame");
        check(line_length, 800, "clocks per line");
        check(hsync_width, 96, "hsync width");
        check(frame_length, 800 * 525, "clocks per frame");
        check(vsync_width, 800 * 2, "vsync width");

        if (failures == 0) $display("PASS");
        else $display("%0d checks failed", failures);
        $finish;
    end

    initial begin
        #100_000_000 $display("FAIL: timeout");
        $finish;
    end
endmodule
