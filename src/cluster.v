// One cluster: NENG engines (populated slots, 1 to NSLOT) sharing a pin bank, with their setting registers,
// the pin mux ("lowest engine wins"), the 8 shared flags, the FIFO patch between engines, the IRQ mask, the group
// start, and this cluster's slice of the host register file (v1.0: private/isa_v1.md until docs/host_port.md).
// The chip (src/chip.v) holds the host port, the input filter and the ID register and instantiates NCLUSTER of these.
// Checked against model/cluster.py by the whole-chip test (test/tb_chip.v).
//
// Host bus in (one cluster's view, already qualified by the chip with this cluster's number):
//   wr      one-clock pulse: write wdata to (eng, addr)
//   pop     one-clock pulse: the word at (eng, addr) has been sent; for the RX FIFO this pops it
//   eng     slot number 0..7; a slot past the last populated one ignores writes and reads 0
//   rdata   the register at (eng, addr), combinational; 0 for registers this cluster does not hold
// Pins: pins_in is the bank as every engine sees it (NPIN numbers); out_val/out_dir are the bank's
// outputs after arbitration between the engines.

`timescale 1ns/1ps
`default_nettype none

module cluster #(
    parameter NENG     = 3,             // engines populated, 1 to NSLOT
    parameter NSLOT    = 8,             // engine slots the cluster is laid out for (the host's engine field spans 8)
    parameter NPIN     = 32,            // pin numbers in the bank (an engine's pin fields are 5 bits)
    parameter TXDEPTH0 = 64,            // engine 0's TX FIFO depth (the serialiser's buffer); engines 1.. have 4
    parameter SER0     = 1,             // 1: engine 0 has the serialiser (0: SERCFG/SERDIV read 0, MOV ser does nothing)
    parameter CRC      = 1              // 1: every engine has a CRC unit (0: CRCPOLY/CRCINIT/CRC read 0)
) (
    input  wire            clk,
    input  wire            rst_n,
    // host register bus
    input  wire            wr,
    input  wire            pop,
    input  wire [2:0]      eng,
    input  wire [5:0]      addr,
    input  wire [15:0]     wdata,
    output reg  [15:0]     rdata,
    // pin bank
    input  wire [NPIN-1:0] pins_in,
    output reg  [NPIN-1:0] out_val,
    output reg  [NPIN-1:0] out_dir,
    output reg             irq,        // an enabled flag is set, or an enabled engine's RX FIFO holds data / a frame is ready
    // engine 0's receiver: the pin it listens on (the chip latches that pad at the falling edge of clk) and the result
    output wire [4:0]      rx_pin,
    input  wire            rx_fall,
    input  wire            rx_rise
);
    wire eng_ok = (eng < NENG);         // a slot past the last populated engine: writes ignored, reads 0

    // ------------------------------------------------------------ cluster-wide: flags, IRQ mask, group start
    // Any engine number reaches these (like FILTER and ID in the chip).
    reg  [7:0]  flags;
    reg  [15:0] irqen;                  // [7:0] flags that raise IRQ, [15:8] engines whose RX FIFO (or frame) does
    wire        wr_flags = wr && addr == 6'h3D;
    wire        wr_irqen = wr && addr == 6'h3E;
    wire        wr_run   = wr && addr == 6'h3F;
    wire [7:0]  e_fset [0:NENG-1];
    wire [7:0]  e_fclr [0:NENG-1];
    reg  [7:0]  fset_all, fclr_all;

    // ------------------------------------------------------------ the FIFO patch (per destination engine)
    // Engine d with TXSRC on takes words from engine s's RX FIFO: a word moves when s's RX FIFO holds one and d's TX
    // FIFO would take a host push; engines are served in number order, so the lower-numbered of two destinations
    // naming one source takes the word (first come, first served). Decided on the state at the start of the clock.
    wire        p_on   [0:NENG-1];      // the slot's TXSRC: patch on
    wire [2:0]  p_src  [0:NENG-1];      // ... and its source engine
    wire        e_rxne [0:NENG-1];      // the slot's RX FIFO holds a word
    wire        e_txok [0:NENG-1];      // the slot's TX FIFO would take a push
    wire [15:0] e_rxhd [0:NENG-1];      // the slot's RX FIFO head
    reg         mv     [0:NENG-1];      // a word moves into this slot this clock
    reg         pwait  [0:NENG-1];      // this slot is stopped and its source holds a word: the word waits (ERR bit 1)
    wire        e_run  [0:NENG-1];      // the slot's RUN
    reg         taken  [0:NENG-1];      // this slot's RX FIFO head is taken by a mover this clock
    reg         is_src [0:NENG-1];      // some slot names this one as its source
    reg  [15:0] mv_data [0:NENG-1];
    integer d, s2;
    always @(*) begin
        for (s2 = 0; s2 < NENG; s2 = s2 + 1) begin taken[s2] = 1'b0; is_src[s2] = 1'b0; end
        for (d = 0; d < NENG; d = d + 1) begin
            mv[d] = 1'b0; mv_data[d] = 16'd0; pwait[d] = 1'b0;
            if (p_on[d] && {29'd0, p_src[d]} < NENG) begin
                for (s2 = 0; s2 < NENG; s2 = s2 + 1)
                    if ({29'd0, p_src[d]} == s2) begin
                        is_src[s2] = 1'b1;
                        if (!taken[s2] && e_rxne[s2] && e_txok[d]) begin
                            mv[d] = 1'b1; mv_data[d] = e_rxhd[s2]; taken[s2] = 1'b1;
                        end
                        if (e_rxne[s2] && !e_run[d]) pwait[d] = 1'b1;   // a stopped engine takes nothing (e_txok 0)
                    end
            end
        end
    end

    // ------------------------------------------------------------ the engines, each slot with its own registers
    // Each slot keeps its setting registers and its read-back mux beside its engine, so the only wires shared
    // between slots are the host bus (strobes, engine number, address, write data), one 16-bit word back, and the
    // flags and patch wires above.
    wire [NPIN-1:0] e_out_val [0:NENG-1];
    wire [NPIN-1:0] e_out_dir [0:NENG-1];
    wire [15:0]     slot_rdata [0:NENG-1];
    wire            slot_rx    [0:NENG-1];      // the slot's RX FIFO holds data, or a received frame is ready (IRQ)
    wire [4:0]      slot_rxpin [0:NENG-1];
    wire            slot_run   [0:NENG-1];

    // ------------------------------------------------------------ power-on clear of the program stores
    // From the chip's reset, 0 (`jmp 0`: loops in place, drives nothing) is written into all 64 words of every engine's
    // program store, one word a clock: through reset (word 0) and for 64 clocks after it. Each slot's own PADDR does
    // the stepping (it resets to 0, counts 64 and is back at 0 when the clear ends), the high half of the word comes
    // from p_hi (0 from reset) and the low half from the host's data forced to 0 once for all slots, so nothing is
    // added on the way to a store's address and only one OR on its write line. RUN, PDATA and PADDR writes are
    // refused while it runs (a host over SPI cannot send one that soon anyway: a command word and a data word take
    // at least 256 clocks), so nothing can start an engine or load a word into a store being cleared.
    reg  [6:0] clr_cnt;
    wire       clearing = !clr_cnt[6];
    always @(posedge clk) begin
        if (!rst_n)        clr_cnt <= 7'd0;
        else if (clearing) clr_cnt <= clr_cnt + 7'd1;
    end
    wire [15:0] pwdata = clearing ? 16'd0 : wdata;      // the low half of a program word on its way to the stores

    genvar g;
    generate
        for (g = 0; g < NENG; g = g + 1) begin : eng_slot
            wire sel = (eng == g);
            wire wr_s = wr && sel;

            // setting registers for this slot
            reg        run;
            reg [15:0] r_clkdiv;
            reg [7:0]  r_start;                 // START (0x02)
            reg [7:0]  r_fault;                 // FAULT (0x03)
            reg [15:0] r_wrap;                  // WRAP (0x22): [7:0] bottom, [15:8] top
            reg [14:0] r_outcfg;
            reg [13:0] r_misc;                  // [10] LISTEN: the engine drives no pin
            reg [9:0]  r_incfg;
            reg [3:0]  r_txsrc;                 // TXSRC (0x0B): [3] patch on, [2:0] source engine
            reg [5:0]  r_paddr;                 // PADDR (0x00) and the PDATA half-word order
            reg        p_half;                  // 1: the high half has been written, the low half is next
            reg [15:0] p_hi;
            reg [31:0] r_crcpoly;               // CRCPOLY lo/hi (0x2D, 0x2E)
            reg [31:0] r_crcinit;               // CRCINIT lo/hi (0x2F, 0x30)
            reg [12:0] r_sercfg;                // SERCFG (0x2B), engine 0 only
            reg [15:0] r_serdiv;                // SERDIV (0x2C), engine 0 only
            reg [6:0]  r_rxcfg;                 // RXCFG (0x34) [4:0] pin, [5] raw, [6] both edges; engine 0 only
            reg [15:0] r_rxgap;                 // RXGAP (0x35), half-clocks; engine 0 only
            localparam HAS_SER = (g == 0 && SER0) ? 1 : 0;
            wire       pd_wr = wr_s && addr == 6'h01 && !run && !clearing;   // PDATA: only while stopped (and not during the clear)

            always @(posedge clk) begin
                if (!rst_n) begin
                    run <= 1'b0; r_clkdiv <= 0; r_start <= 0; r_fault <= 0; r_wrap <= 0; r_outcfg <= 0; r_misc <= 0;
                    r_incfg <= 0; r_txsrc <= 0; r_paddr <= 0; p_half <= 1'b0; p_hi <= 0;
                    r_crcpoly <= 0; r_crcinit <= 0; r_sercfg <= 0; r_serdiv <= 0;
                    r_rxcfg <= 0; r_rxgap <= 16'd6;     // 6 half-clocks: 10 Mbit/s at 40 MHz
                end else begin
                    if (wr_run && !clearing) run <= wdata[g];        // RUN refused during the power-on clear
                    if (wr_s) case (addr)
                        6'h00: begin r_paddr <= wdata[5:0]; p_half <= 1'b0; end
                        6'h01: if (!run && !clearing) begin
                                   if (!p_half) begin p_hi <= wdata; p_half <= 1'b1; end
                                   else begin p_half <= 1'b0; r_paddr <= r_paddr + 6'd1; end
                               end
                        6'h02: r_start  <= wdata[7:0];
                        6'h03: r_fault  <= wdata[7:0];
                        6'h0B: r_txsrc  <= wdata[3:0];
                        6'h20: if (!clearing) run <= wdata[0];
                        6'h21: r_clkdiv <= wdata;
                        6'h22: r_wrap   <= wdata;
                        6'h23: r_outcfg <= wdata[14:0];
                        6'h24: r_misc   <= wdata[13:0];
                        6'h25: r_incfg  <= wdata[9:0];
                        6'h2B: if (HAS_SER) r_sercfg <= {wdata[12:9], 2'b00, wdata[6:0]};  // [8:7], the mode, is engine state
                        6'h2C: if (HAS_SER) r_serdiv <= wdata;
                        6'h2D: if (CRC) r_crcpoly[15:0]  <= wdata;
                        6'h2E: if (CRC) r_crcpoly[31:16] <= wdata;
                        6'h2F: if (CRC) r_crcinit[15:0]  <= wdata;
                        6'h30: if (CRC) r_crcinit[31:16] <= wdata;
                        6'h34: if (HAS_SER) r_rxcfg <= wdata[6:0];
                        6'h35: if (HAS_SER) r_rxgap <= wdata;
                        default: ;
                    endcase
                    if (clearing) r_paddr <= r_paddr + 6'd1;         // the clear steps PADDR through the store (a PADDR write is refused)
                end
            end

            wire [15:0] pop_data;
            wire [10:0] txl;
            wire [2:0]  rxl;
            wire [5:0]  e_pc;
            wire        e_busy, e_under;
            wire [31:0] e_crc;
            wire [15:0] x_, y_, osr_, isr_, sw_;
            wire [4:0]  oc_, ic_;
            wire [7:0]  dl_;
            wire        swr_;
            wire [15:0] bpop_data, e_rxstat;
            wire        e_bufready, e_rxready;
            wire [1:0]  e_mode;
            wire [10:0] e_rblevel, e_rxwords;
            wire        e_held;
            wire [2:0]  e_err;
            wire        e_txaccept;
            wire _unused_fdx = &{e_rblevel, e_held, dl_, sw_, swr_, 1'b0};   // for the engine-level tests only
            // the mode changes only on a SERCFG write carrying the key 101 in [15:13]: [8:7] the mode asked for
            wire mode_wr = HAS_SER && wr_s && addr == 6'h2B && wdata[15:13] == 3'b101;
            wire rx_arm  = HAS_SER && wr_s && addr == 6'h34 && wdata[7];
            // the patch: this slot's TX FIFO fed from its source; host writes dropped, a source's host reads take nothing
            wire h_push  = wr_s && addr == 6'h26;
            wire h_pop   = pop && sel && addr == 6'h27;
            engine #(.SER(HAS_SER), .TXDEPTH(g == 0 ? TXDEPTH0 : 4), .CRC(CRC)) e (
                .clk(clk), .rst_n(rst_n & run), .por_n(rst_n), .cfg_listen(r_misc[10]),
                .cfg_clkdiv(r_clkdiv),
                .cfg_start(r_start), .cfg_wrap_bottom(r_wrap[7:0]), .cfg_wrap_top(r_wrap[15:8]),
                .cfg_out_base(r_outcfg[4:0]), .cfg_out_count(r_outcfg[9:5]), .cfg_set_base(r_outcfg[14:10]),
                .cfg_set_count(r_misc[2:0]), .cfg_side_base(r_misc[7:3]), .cfg_side_count(r_misc[9:8]),
                .cfg_out_right(r_misc[11]), .cfg_in_right(r_misc[12]), .cfg_side_dir(r_misc[13]),
                .cfg_in_base(r_incfg[4:0]), .cfg_jmp_pin(r_incfg[9:5]), .cfg_fault_addr(r_fault),
                .cfg_sercfg(HAS_SER ? r_sercfg : 13'd0), .cfg_serdiv(HAS_SER ? r_serdiv : 16'd0),
                .cfg_crcpoly(r_crcpoly), .cfg_crcinit(r_crcinit),
                .imem_we(clearing || (pd_wr && p_half)), .imem_addr(r_paddr), .imem_wdata({p_hi, pwdata}),
                .host_push(r_txsrc[3] ? mv[g] : h_push), .host_push_data(r_txsrc[3] ? mv_data[g] : wdata),
                .host_pop(is_src[g] ? taken[g] : h_pop), .host_pop_data(pop_data),
                .tx_level(txl), .rx_level(rxl), .tx_accept(e_txaccept),
                .flags_in(flags), .flag_set(e_fset[g]), .flag_clr(e_fclr[g]),
                .err(e_err), .err_clr((wr_s && addr == 6'h0A) ? wdata[2:0] : 3'd0),
                .err_set({is_src[g] && h_pop, (r_txsrc[3] && h_push) || pwait[g], 1'b0}),
                .pins_in(pins_in), .out_val(e_out_val[g]), .out_dir(e_out_dir[g]),
                .ser_busy(e_busy), .ser_under(e_under), .crc(e_crc),
                .pc(e_pc), .x(x_), .y(y_), .osr(osr_), .osr_count(oc_), .isr(isr_), .isr_count(ic_),
                .delay(dl_), .sw(sw_), .sw_run(swr_),
                .cfg_rx_pin(r_rxcfg[4:0]), .cfg_rx_raw(r_rxcfg[5]), .cfg_rx_both(r_rxcfg[6]), .cfg_rxgap(r_rxgap),
                .rx_fall(HAS_SER ? rx_fall : 1'b0), .rx_rise(HAS_SER ? rx_rise : 1'b0), .mode_wr(mode_wr),
                .mode_val(wdata[8:7]), .rx_arm(rx_arm),
                .host_bpop(pop && sel && ((addr == 6'h26 && e_mode[0]) || addr == 6'h37)), .host_bpop_data(bpop_data),
                .buf_ready(e_bufready), .mode(e_mode), .rb_level(e_rblevel), .rx_held(e_held),
                .rx_ready(e_rxready), .rxstat(e_rxstat), .rx_words(e_rxwords));
            assign p_on[g]   = r_txsrc[3];
            assign p_src[g]  = r_txsrc[2:0];
            assign e_rxne[g] = (rxl != 3'd0);
            assign e_txok[g] = e_txaccept;
            assign e_rxhd[g] = pop_data;
            assign slot_run[g] = run;
            assign e_run[g]    = run;

            // host reads of this slot: the address picks the word here, the cluster then picks the slot
            reg [15:0] rd;
            always @(*) begin
                case (addr)
                    6'h00: rd = {10'd0, r_paddr};
                    6'h02: rd = {8'd0, r_start};
                    6'h03: rd = {8'd0, r_fault};
                    6'h04: rd = {10'd0, e_pc};                                    // the debug window
                    6'h05: rd = x_;
                    6'h06: rd = y_;
                    6'h07: rd = isr_;
                    6'h08: rd = osr_;
                    6'h09: rd = {3'd0, oc_, 3'd0, ic_};
                    6'h0A: rd = {13'd0, e_err};
                    6'h0B: rd = {12'd0, r_txsrc};
                    6'h20: rd = {15'd0, run};
                    6'h21: rd = r_clkdiv;
                    6'h22: rd = r_wrap;
                    6'h23: rd = {1'b0, r_outcfg};
                    6'h24: rd = {2'b0, r_misc};
                    6'h25: rd = {6'd0, r_incfg};
                    6'h26: rd = (e_mode[0] && e_bufready) ? bpop_data : 16'd0;   // receive or capture: the buffer's words
                    6'h27: rd = (rxl != 0 && !is_src[g]) ? pop_data : 16'd0;
                    6'h28: rd = {e_under, e_busy, e_pc[4:0], run, 1'b0, rxl, 1'b0,
                                 (txl > 11'd7) ? 3'd7 : txl[2:0]};               // TX level saturating at 7
                    6'h2B: rd = HAS_SER ? {3'd0, r_sercfg[12:9], e_mode[1], e_mode[0], r_sercfg[6:0]} : 16'd0;   // [8:7]: in force
                    6'h2C: rd = HAS_SER ? r_serdiv : 16'd0;
                    6'h2D: rd = r_crcpoly[15:0];
                    6'h2E: rd = r_crcpoly[31:16];
                    6'h2F: rd = r_crcinit[15:0];
                    6'h30: rd = r_crcinit[31:16];
                    6'h31: rd = e_crc[15:0];
                    6'h32: rd = e_crc[31:16];
                    6'h33: rd = {6'd0, e_under, e_busy, 1'b0, (txl > 11'd127) ? 7'd127 : txl[6:0]};   // SERSTAT: level to 127
                    6'h34: rd = HAS_SER ? {9'd0, r_rxcfg} : 16'd0;
                    6'h35: rd = HAS_SER ? r_rxgap : 16'd0;
                    6'h36: rd = e_rxstat;                                         // RXSTAT (0 off engine 0)
                    6'h37: rd = (e_mode != 2'd0 && e_bufready) ? bpop_data : 16'd0;   // RXDATA: receive, full duplex, capture
                    6'h38: rd = {5'd0, txl};                                      // SERLEVEL: the TX level, unsaturated
                    6'h39: rd = {5'd0, e_rxwords};                                // RXWORDS: words received, unsaturated
                    default: rd = 16'd0;
                endcase
            end
            assign slot_rdata[g] = rd;
            assign slot_rx[g]    = ((rxl != 0) || e_rxready) && irqen[8 + g] && !is_src[g];
            assign slot_rxpin[g] = HAS_SER ? r_rxcfg[4:0] : 5'd0;
        end
    endgenerate

    assign rx_pin = slot_rxpin[0];

    // ------------------------------------------------------------ flags: a set beats a clear; seen from the next clock
    integer k;
    always @(*) begin
        fset_all = wr_flags ? wdata[7:0] : 8'd0;
        fclr_all = wr_flags ? wdata[15:8] : 8'd0;
        for (k = 0; k < NENG; k = k + 1) begin
            fset_all = fset_all | e_fset[k];
            fclr_all = fclr_all | e_fclr[k];
        end
    end
    always @(posedge clk) begin
        if (!rst_n) begin
            flags <= 8'd0; irqen <= 16'hFF00;          // reset: every engine's RX FIFO raises IRQ, no flag does
        end else begin
            flags <= (flags & ~fclr_all) | fset_all;
            if (wr_irqen) irqen <= wdata;
        end
    end

    // ------------------------------------------------------------ host reads: one word from the selected slot
    reg [7:0] runs;
    integer r;
    always @(*) begin
        runs = 8'd0;
        for (r = 0; r < NENG; r = r + 1) runs[r] = slot_run[r];
        case (addr)
            6'h3D:   rdata = {8'd0, flags};
            6'h3E:   rdata = irqen;
            6'h3F:   rdata = {8'd0, runs};
            default: rdata = eng_ok ? slot_rdata[eng] : 16'd0;
        endcase
    end

    // ------------------------------------------------------------ pin bank: the lowest engine driving a pin wins
    integer m;
    always @(*) begin
        out_dir = {NPIN{1'b0}}; out_val = {NPIN{1'b0}}; irq = |(flags & irqen[7:0]);
        for (m = NENG - 1; m >= 0; m = m - 1) begin          // highest first, so the lowest has the last word
            out_dir = out_dir | e_out_dir[m];
            out_val = (e_out_dir[m] & e_out_val[m]) | (~e_out_dir[m] & out_val);
            irq     = irq | slot_rx[m];
        end
    end

    // NSLOT is the layout count; the decode above addresses slots by the 3-bit engine field, and slots
    // NENG..NSLOT-1 are unpopulated (absent to the host). An out-of-range NENG fails elaboration:
    generate if (NENG < 1 || NENG > NSLOT) begin : bad_neng
        cluster_NENG_must_be_1_to_NSLOT not_a_module ();
    end endgenerate

endmodule
