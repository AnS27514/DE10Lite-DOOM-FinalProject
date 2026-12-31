// altsyncram_sim.v - Verilator model of the Quartus altsyncram megafunction, only the BIDIR_DUAL_PORT subset used by
// hw/indexed_video.py (port A: clock0, write with byte enables, read; port B: clock1, read only).  Simulation only
// (added by hw/soc.py --sim); the board build uses Quartus' own altsyncram.
//   OUTDATA_REG_x = UNREGISTERED: the address is registered by the port clock and q is the memory content at the registered
//   address, i.e. read data appears one clock after the address (same timing as the M9K and as Migen Memory sync reads).
//   A read in the same cycle as a write to the same address returns the new data here; the M9K gives OLD_DATA/undefined
//   (hw/indexed_video.py never uses read data of a write cycle).
module altsyncram #(
    parameter OPERATION_MODE = "BIDIR_DUAL_PORT",
    parameter WIDTH_A = 16, WIDTHAD_A = 14, NUMWORDS_A = 16384,
    parameter WIDTH_B = 16, WIDTHAD_B = 14, NUMWORDS_B = 16384,
    parameter WIDTH_BYTEENA_A = 2, BYTE_SIZE = 8,
    parameter OUTDATA_REG_A = "UNREGISTERED", OUTDATA_REG_B = "UNREGISTERED",
    parameter ADDRESS_REG_B = "CLOCK1", INDATA_REG_B = "CLOCK1", WRCONTROL_WRADDRESS_REG_B = "CLOCK1",
    parameter RAM_BLOCK_TYPE = "M9K", INTENDED_DEVICE_FAMILY = "MAX 10", LPM_TYPE = "altsyncram",
    parameter POWER_UP_UNINITIALIZED = "FALSE", READ_DURING_WRITE_MODE_MIXED_PORTS = "DONT_CARE"
) (
    input  wire                       clock0,
    input  wire                       clock1,
    input  wire [WIDTHAD_A-1:0]       address_a,
    input  wire [WIDTHAD_B-1:0]       address_b,
    input  wire [WIDTH_BYTEENA_A-1:0] byteena_a,
    input  wire [WIDTH_A-1:0]         data_a,
    input  wire [WIDTH_B-1:0]         data_b,
    input  wire                       wren_a,
    input  wire                       wren_b,
    output wire [WIDTH_A-1:0]         q_a,
    output wire [WIDTH_B-1:0]         q_b
);
    reg [WIDTH_A-1:0] mem [0:NUMWORDS_A-1];
    reg [WIDTHAD_A-1:0] addr_a_r;
    reg [WIDTHAD_B-1:0] addr_b_r;
    integer i;
    initial begin
        for (i = 0; i < NUMWORDS_A; i = i + 1) mem[i] = 0;
    end
    always @(posedge clock0) begin : port_a
        integer b;
        if (wren_a)
            for (b = 0; b < WIDTH_BYTEENA_A; b = b + 1)
                if (byteena_a[b]) mem[address_a][b*BYTE_SIZE +: BYTE_SIZE] <= data_a[b*BYTE_SIZE +: BYTE_SIZE];
        addr_a_r <= address_a;
    end
    always @(posedge clock1) addr_b_r <= address_b;
    assign q_a = mem[addr_a_r];
    assign q_b = mem[addr_b_r];
endmodule
