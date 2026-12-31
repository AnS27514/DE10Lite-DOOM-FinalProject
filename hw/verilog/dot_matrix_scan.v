// Row scan for two 8x8 LED dot matrices that share their row lines.
//
// One row is driven at a time.  The matrices light it with their own column outputs, and the eye merges the eight
// rows into one picture.
//
//   pixels   one byte per row (row 0 = bits 7..0), bit = column, 1 = lit
//   rows     active low: the selected row is 0
//   cols     active high
//
// Each row lasts 2^13 = 8192 clk cycles; a picture is 8 rows = 65536 cycles (about 1.1 kHz at 75 MHz).
// The columns stay off for the first 64 cycles of a row, so the previous row's pattern does not leak into the new
// one while the row drivers switch (ghosting).
module dot_matrix_scan (
    input  wire        clk,
    input  wire        rst,
    input  wire [63:0] matrix0_pixels,
    input  wire [63:0] matrix1_pixels,
    output reg  [7:0]  rows  = 8'hFF,
    output reg  [7:0]  cols0 = 8'h00,
    output reg  [7:0]  cols1 = 8'h00
);
    reg [15:0] scan_counter = 16'd0;

    wire [2:0] row        = scan_counter[15:13];
    wire       columns_on = scan_counter[12:6] != 7'd0;

    always @(posedge clk) begin
        if (rst) begin
            scan_counter <= 16'd0;
            rows         <= 8'hFF;
            cols0        <= 8'h00;
            cols1        <= 8'h00;
        end else begin
            scan_counter <= scan_counter + 16'd1;
            rows         <= ~(8'd1 << row);
            cols0        <= columns_on ? matrix0_pixels[{row, 3'b000} +: 8] : 8'h00;
            cols1        <= columns_on ? matrix1_pixels[{row, 3'b000} +: 8] : 8'h00;
        end
    end
endmodule
