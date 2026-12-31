// Self-checking testbench for dot_matrix_scan.  Run: tools\test_verilog.ps1
// Checks every cycle of two whole pictures, then reset in the middle of a picture.
`timescale 1ns / 1ps

module dot_matrix_scan_tb;
    localparam [63:0] PICTURE0 = 64'h80_40_20_10_08_04_02_01;   // row 0 = 01, row 7 = 80 (diagonal)
    localparam [63:0] PICTURE1 = 64'hF0_E1_D2_C3_B4_A5_96_87;

    reg         clk = 1'b0;
    reg         rst = 1'b1;
    wire [7:0]  rows, cols0, cols1;

    integer failures = 0;
    integer cycle, row, offset;
    reg [63:0] p0, p1;

    dot_matrix_scan dut (
        .clk(clk), .rst(rst), .matrix0_pixels(PICTURE0), .matrix1_pixels(PICTURE1),
        .rows(rows), .cols0(cols0), .cols1(cols1));

    always #5 clk = ~clk;

    task expect_outputs(input [7:0] r, input [7:0] c0, input [7:0] c1);
        begin
            if (rows !== r || cols0 !== c0 || cols1 !== c1) begin
                failures = failures + 1;
                if (failures <= 10)
                    $display("FAIL cycle %0d: rows=%h cols=%h,%h expected %h %h,%h", cycle, rows, cols0, cols1, r, c0, c1);
            end
        end
    endtask

    initial begin
        cycle = -1;
        repeat (3) @(negedge clk);
        expect_outputs(8'hFF, 8'h00, 8'h00);
        rst = 1'b0;

        // the outputs are registered: after edge n they show counter value n
        for (cycle = 0; cycle < 2 * 65536; cycle = cycle + 1) begin
            @(negedge clk);
            row    = (cycle / 8192) % 8;
            offset = cycle % 8192;
            p0 = PICTURE0 >> (8 * row);
            p1 = PICTURE1 >> (8 * row);
            if (offset < 64) expect_outputs(~(8'd1 << row), 8'h00, 8'h00);
            else             expect_outputs(~(8'd1 << row), p0[7:0], p1[7:0]);
        end

        repeat (20000) @(negedge clk);
        rst = 1'b1;
        @(negedge clk) expect_outputs(8'hFF, 8'h00, 8'h00);
        rst = 1'b0;
        @(negedge clk) expect_outputs(8'hFE, 8'h00, 8'h00);   // starts again at row 0, columns blanked

        if (failures == 0) $display("PASS");
        else $display("%0d checks failed", failures);
        $finish;
    end
endmodule
