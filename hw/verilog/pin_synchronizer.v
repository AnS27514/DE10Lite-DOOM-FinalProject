// Two flip-flops in series that bring asynchronous board pins into the clk domain.
//
// The first flip-flop may go metastable when the pin changes near a clock edge; the second one gives it a full
// cycle to settle.  synced is pins delayed by two cycles.  Bits are synchronised one by one, so bits that change
// together may arrive one cycle apart; the software debounce (sw/port/de10_input.c) covers that for KEY and SW.
//
// No reset: the flip-flops start at 0 and hold real pin values two cycles after configuration.
module pin_synchronizer #(
    parameter WIDTH = 1
) (
    input  wire             clk,
    input  wire [WIDTH-1:0] pins,
    output wire [WIDTH-1:0] synced
);
    reg [WIDTH-1:0] stage0 = {WIDTH{1'b0}};
    reg [WIDTH-1:0] stage1 = {WIDTH{1'b0}};

    always @(posedge clk) begin
        stage0 <= pins;
        stage1 <= stage0;
    end

    assign synced = stage1;
endmodule
