// Program memory for one engine: 64 x 32 (v1.0 instructions), one port, reads on the clock (like an SRAM).
//
// Default: built from flip-flops (or FPGA block RAM), but behaving exactly like IHP's SRAM block, so the engine
// never depends on an instant read. With +define+USE_SRAM it is two IHP blocks RM_IHPSG13_1P_64x16_c2 side by side,
// the high half of each instruction in one and the low half in the other. Both are checked against the model.
//
// Each clock: if we, write wdata at addr (read output held); else if re, the word at addr
// appears on rdata just after the clock edge.

`timescale 1ns/1ps
`default_nettype none

module prog_mem (
    input  wire        clk,
    input  wire        we,
    input  wire        re,
    input  wire [5:0]  addr,
    input  wire [31:0] wdata,
    output wire [31:0] rdata
);

`ifdef USE_SRAM
    RM_IHPSG13_1P_64x16_c2 sram_hi (
        .A_CLK(clk), .A_MEN(1'b1), .A_WEN(we), .A_REN(re & ~we), .A_ADDR(addr),
        .A_DIN(wdata[31:16]), .A_DLY(1'b1), .A_DOUT(rdata[31:16]));     // A_DLY must be tied high (IHP)
    RM_IHPSG13_1P_64x16_c2 sram_lo (
        .A_CLK(clk), .A_MEN(1'b1), .A_WEN(we), .A_REN(re & ~we), .A_ADDR(addr),
        .A_DIN(wdata[15:0]), .A_DLY(1'b1), .A_DOUT(rdata[15:0]));
`else
    reg [31:0] mem [0:63];
    reg [31:0] q;
    always @(posedge clk) begin
        if (we)      mem[addr] <= wdata;
        else if (re) q <= mem[addr];
    end
    assign rdata = q;
`endif

endmodule
