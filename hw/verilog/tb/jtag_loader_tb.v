// Self-checking testbench for the JTAG loader (hw/jtag_loader.py).  Run: tools\test_verilog.ps1
//
// The testbench plays two roles:
//   the PC     shifts bits in and out through the virtual-JTAG signals (slow clock tck)
//   the SDRAM  answers the loader's Wishbone bus (system clock sys_clk)
`timescale 1ns / 1ps

module jtag_loader_tb;
    // instruction codes and fixed values, same as in hw/jtag_loader.py
    localparam [3:0] IR_SETADDR = 1, IR_WRITE = 2, IR_READ = 3, IR_STATUS = 4, IR_CTRL = 5, IR_RDREQ = 6;
    localparam [31:0] MAGIC = 32'h4A4C4431;
    localparam [29:0] BAD_WORD = 30'h3FF;          // the fake SDRAM answers this address with a bus error

    reg         sys_clk = 0, sys_rst = 1, tck = 0;
    reg         tdi = 0, virtual_capture_dr = 0, virtual_shift_dr = 0;
    reg         wb_ack = 0, wb_err = 0;
    reg  [3:0]  ir_in = 0;
    reg  [31:0] wb_dat_r = 0;
    wire        tdo, busy, wb_cyc, wb_stb, wb_we;
    wire [29:0] wb_adr;
    wire [31:0] wb_dat_w;
    wire [3:0]  wb_sel;

    jtag_loader_core dut (
        .sys_clk(sys_clk), .sys_rst(sys_rst), .tck(tck), .tdi(tdi), .tdo(tdo), .ir_in(ir_in),
        .virtual_capture_dr(virtual_capture_dr), .virtual_shift_dr(virtual_shift_dr), .busy(busy),
        .wb_adr(wb_adr), .wb_dat_w(wb_dat_w), .wb_dat_r(wb_dat_r), .wb_sel(wb_sel),
        .wb_cyc(wb_cyc), .wb_stb(wb_stb), .wb_we(wb_we), .wb_ack(wb_ack), .wb_err(wb_err));

    always #10 sys_clk = ~sys_clk;                 // 50 MHz
    always #83 tck = ~tck;                         // about 6 MHz, unrelated to sys_clk

    // ---- fake SDRAM: 1024 words, answers one cycle after the request ----
    reg [31:0] memory [0:1023];
    reg        stall = 0;                          // 1 = do not answer (a busy SDRAM)

    always @(posedge sys_clk) begin
        wb_ack <= 0;
        wb_err <= 0;
        if (wb_cyc && wb_stb && !wb_ack && !wb_err && !stall) begin
            if (wb_adr == BAD_WORD) wb_err <= 1;
            else begin
                wb_ack <= 1;
                if (wb_we) memory[wb_adr[9:0]] <= wb_dat_w;
                else       wb_dat_r <= memory[wb_adr[9:0]];
            end
        end
    end

    integer failures = 0;

    task check(input [31:0] got, input [31:0] expected, input [255:0] step);
        begin
            if (got !== expected) begin
                failures = failures + 1;
                $display("FAIL %0s: got %h, expected %h", step, got, expected);
            end
        end
    endtask

    // ---- the PC side: one scan = select instruction, capture, shift 32-bit words, stop ----
    task begin_scan(input [3:0] instruction);
        begin
            @(negedge tck) ir_in = instruction;
            repeat (3) @(negedge tck);
            virtual_capture_dr = 1;
            @(negedge tck) virtual_capture_dr = 0;
            virtual_shift_dr = 1;
        end
    endtask

    task shift_word(input [31:0] word_in, output [31:0] word_out);
        integer i;
        begin
            for (i = 0; i < 32; i = i + 1) begin   // least significant bit first
                tdi = word_in[i];
                word_out[i] = tdo;
                @(negedge tck);
            end
        end
    endtask

    task end_scan;
        begin
            virtual_shift_dr = 0;
            repeat (3) @(negedge tck);
        end
    endtask

    task send(input [3:0] instruction, input [31:0] value);
        reg [31:0] ignored;
        begin
            begin_scan(instruction);
            shift_word(value, ignored);
            end_scan;
        end
    endtask

    reg [31:0] magic, flags, word_count, crc, address;

    task read_status;
        begin
            begin_scan(IR_STATUS);
            shift_word(0, magic);
            shift_word(0, flags);
            shift_word(0, word_count);
            shift_word(0, crc);
            shift_word(0, address);
            end_scan;
        end
    endtask

    task wait_idle;                                // what the PC tool does: poll until busy is 0
        begin
            read_status;
            while (flags[0]) read_status;
            read_status;                           // read again, now that nothing changes
        end
    endtask

    // ---- reference CRC32 (the one zlib uses), one byte at a time ----
    function [31:0] crc32_byte(input [31:0] state, input [7:0] value);
        integer i;
        begin
            crc32_byte = state ^ value;
            for (i = 0; i < 8; i = i + 1)
                crc32_byte = crc32_byte[0] ? (crc32_byte >> 1) ^ 32'hEDB88320 : crc32_byte >> 1;
        end
    endfunction

    function [31:0] crc32_of_word(input [31:0] state, input [31:0] word);
        crc32_of_word = crc32_byte(crc32_byte(crc32_byte(crc32_byte(state, word[7:0]), word[15:8]), word[23:16]), word[31:24]);
    endfunction

    reg [31:0] sent [0:3];
    reg [31:0] received, expected_crc, ignored;
    integer i;

    initial begin
        sent[0] = 32'h01234567; sent[1] = 32'h89ABCDEF; sent[2] = 32'h00000000; sent[3] = 32'hFFFF0001;
        repeat (5) @(negedge sys_clk);
        sys_rst = 0;

        // 1. the PC can tell the loader is there
        read_status;
        check(magic, MAGIC, "magic number");
        check(flags, 32'h00000100, "flags after reset");      // bits 15:8 = version 1

        // 2. write four words starting at byte address 0x100
        send(IR_CTRL, 3);                                     // clear counters and flags
        send(IR_SETADDR, 32'h100);
        begin_scan(IR_WRITE);
        for (i = 0; i < 4; i = i + 1) shift_word(sent[i], ignored);
        end_scan;
        wait_idle;
        expected_crc = 32'hFFFFFFFF;
        for (i = 0; i < 4; i = i + 1) begin
            check(memory[10'h40 + i], sent[i], "word written to memory");
            expected_crc = crc32_of_word(expected_crc, sent[i]);
        end
        check(word_count, 4, "word count");
        check(crc, ~expected_crc, "CRC32");
        check(address, 32'h110, "address after four words");

        // 3. read them back
        send(IR_SETADDR, 32'h100);
        send(IR_RDREQ, 4);
        wait_idle;
        begin_scan(IR_READ);
        for (i = 0; i < 4; i = i + 1) begin
            shift_word(0, received);
            check(received, sent[i], "word read back");
        end
        end_scan;
        read_status;
        check(flags[3], 0, "no underrun after a normal read");

        // 4. reading without asking first is reported
        begin_scan(IR_READ);
        shift_word(0, received);
        end_scan;
        read_status;
        check(received, 32'hDEADC0DE, "filler word");
        check(flags[3], 1, "underrun flag");

        // 5. a bus error is reported and CTRL clears it
        send(IR_SETADDR, BAD_WORD * 4);
        send(IR_WRITE, 32'h55555555);
        wait_idle;
        check(flags[1], 1, "bus error flag");
        send(IR_CTRL, 3);
        wait_idle;
        check(flags[3:0], 0, "flags cleared");
        check(word_count, 0, "word count cleared");

        // 6. if memory is too slow and the queue fills up, the loss is reported
        stall = 1;
        send(IR_SETADDR, 0);
        begin_scan(IR_WRITE);
        for (i = 0; i < 24; i = i + 1) shift_word(i, ignored);
        end_scan;
        stall = 0;
        wait_idle;
        check(flags[2], 1, "overflow flag");
        check(word_count < 24, 1, "some words were lost");

        if (failures == 0) $display("PASS");
        else $display("%0d checks failed", failures);
        $finish;
    end

    initial begin
        #5_000_000 $display("FAIL: timeout");
        $finish;
    end
endmodule
