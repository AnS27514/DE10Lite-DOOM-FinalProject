// Self-checking testbench for pin_synchronizer.  Run: tools\test_verilog.ps1
`timescale 1ns / 1ps

module pin_synchronizer_tb;
    reg        clk = 1'b0;
    reg  [3:0] pins = 4'h0;
    wire [3:0] synced;

    integer failures = 0;

    pin_synchronizer #(.WIDTH(4)) dut (.clk(clk), .pins(pins), .synced(synced));

    always #5 clk = ~clk;

    task expect_value(input [3:0] expected, input [255:0] step);
        begin
            if (synced !== expected) begin
                failures = failures + 1;
                $display("FAIL %0s: synced=%h expected=%h", step, synced, expected);
            end
        end
    endtask

    initial begin
        #1 expect_value(4'h0, "power-up value");

        @(negedge clk) pins = 4'hA;
        @(negedge clk) expect_value(4'h0, "after one edge");
        @(negedge clk) expect_value(4'hA, "after two edges");

        pins = 4'h5;
        @(negedge clk) expect_value(4'hA, "new value, one edge");
        @(negedge clk) expect_value(4'h5, "new value, two edges");

        // a pulse between two rising edges is never sampled
        #1 pins = 4'hF;
        #2 pins = 4'h5;
        repeat (3) @(negedge clk) expect_value(4'h5, "glitch between edges");

        if (failures == 0) $display("PASS");
        else $display("%0d checks failed", failures);
        $finish;
    end
endmodule
